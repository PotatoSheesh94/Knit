local Knit = require(game:GetService("ReplicatedStorage").Test.Knit)

local controllerInitOrder = {}
local controllerErrors = {}
local controllerStateEvents = {}
local DependencyController = Knit.CreateController({
	Name = "DependencyController",
})
function DependencyController:KnitInit()
	table.insert(controllerInitOrder, "DependencyController")
end

local BrokenController = Knit.CreateController({
	Name = "BrokenController",
})
function BrokenController:KnitInit()
	error("Intentional controller initialization isolation test")
end
function BrokenController:KnitStart()
	error("Intentional controller start isolation test")
end

local dependentControllerInitRan = false
local DependentOnBrokenController = Knit.CreateController({
	Name = "DependentOnBrokenController",
	Dependencies = { "BrokenController" },
})
function DependentOnBrokenController:KnitInit()
	dependentControllerInitRan = true
end
function DependentOnBrokenController:KnitStart()
	error("A controller with a failed dependency must not start")
end

local HealthyStartController = Knit.CreateController({
	Name = "HealthyStartController",
})
function HealthyStartController:KnitStart()
	table.insert(controllerInitOrder, "HealthyStartController")
end

local MyController = Knit.CreateController({
	Name = "MyController",
	Dependencies = { "DependencyController" },
})

function MyController:KnitInit()
	assert(table.find(controllerInitOrder, "DependencyController") ~= nil, "Controller dependencies must initialize first")
	table.insert(controllerInitOrder, "MyController")
	local MyService = Knit.GetService("MyService")
	MyService.TestEvent:Connect(function(msg)
		print("Got event from server:", msg)
	end)
	MyService.TestEvent:Fire("Hello")
	MyService:TestMethod("Hello world from client"):andThen(function(result)
		print("Result from server:", result)
	end)
	MyService.TestProperty:Observe(function(value)
		print("TestProperty value:", value)
	end)
end

assert(not pcall(function()
	Knit.CreateController({ Name = "MyController" })
end), "Duplicate controller registration should fail")

Knit.Start({
	ServicePromises = true,
	OnControllerError = function(stage, controllerName, _err)
		table.insert(controllerErrors, stage .. ":" .. controllerName)
	end,
	OnControllerStateChanged = function(controllerName, state, previousState, _error)
		table.insert(controllerStateEvents, controllerName .. ":" .. state .. ":" .. tostring(previousState))
	end,
})
	:andThen(function()
		print("KnitClient started")
		task.wait(0.1)
		assert(table.find(controllerInitOrder, "MyController") ~= nil, "Dependent controller should initialize")
		assert(table.find(controllerInitOrder, "HealthyStartController") ~= nil, "Healthy controller should start")
		assert(table.find(controllerErrors, "KnitInit:BrokenController") ~= nil, "Controller KnitInit errors should be isolated")
		assert(table.find(controllerErrors, "KnitInitSkipped:DependentOnBrokenController") ~= nil, "Dependent controller initialization should be skipped")
		assert(table.find(controllerErrors, "KnitStartSkipped:DependentOnBrokenController") ~= nil, "Dependent controller start should be skipped")
		assert(not dependentControllerInitRan, "Dependent controller must not initialize after its dependency fails")
		assert(table.find(controllerErrors, "KnitStartSkipped:BrokenController") ~= nil, "A controller with failed initialization must not start")
		assert(Knit.GetControllerState("MyController").State == "started", "Healthy controllers should expose the started state")
		assert(Knit.GetControllerState("BrokenController").State == "failed", "KnitInit failures should expose failed controller state")
		assert(
			Knit.GetControllerState("DependentOnBrokenController").State == "blocked",
			"Controllers with failed dependencies should expose blocked state"
		)
		assert(Knit.GetControllerStates().HealthyStartController.State == "started", "GetControllerStates should return all controller snapshots")
		assert(
			table.find(controllerStateEvents, "BrokenController:failed:initializing") ~= nil,
			"Controller state callbacks should report failure transitions"
		)
		assert(
			table.find(controllerStateEvents, "DependentOnBrokenController:blocked:initializing") ~= nil,
			"Controller state callbacks should report dependency blocking"
		)

		-- Bypass Knit.GetService and invoke the underlying Roblox remotes directly.
		local servicesFolder = game:GetService("ReplicatedStorage").Test.Knit:WaitForChild("Services")
		local function findRemote(remoteName, className)
			for _ = 1, 100 do
				for _, descendant in servicesFolder:GetDescendants() do
					if descendant.Name == remoteName and descendant:IsA(className) then
						return descendant
					end
				end
				task.wait(0.05)
			end
			error("Could not find direct remote " .. remoteName)
		end

		local adminAction = findRemote("AdminAction", "RemoteFunction")
		local invokeOk, result = pcall(function()
			return adminAction:InvokeServer("unauthorized")
		end)
		assert(invokeOk, "Rejected direct RemoteFunction invocation should fail safely")
		assert(result == nil, "Unauthorized direct RemoteFunction invocation must return no data")

		local adminSignal = findRemote("AdminSignal", "RemoteEvent")
		assert(pcall(function()
			adminSignal:FireServer("unauthorized")
		end), "Direct RemoteEvent invocation should be safely dropped")

		local adminUnreliableSignal = findRemote("AdminUnreliableSignal", "UnreliableRemoteEvent")
		assert(pcall(function()
			adminUnreliableSignal:FireServer("unauthorized")
		end), "Direct UnreliableRemoteEvent invocation should be safely dropped")

		local adminProperty = findRemote("AdminProperty", "RemoteEvent")
		assert(pcall(function()
			adminProperty:FireServer()
		end), "Direct RemoteProperty request should be safely rejected")

		local slowAction = findRemote("SlowAction", "RemoteFunction")
		local firstResult = slowAction:InvokeServer()
		assert(firstResult == nil, "RemoteFunction should return at its configured timeout")
		local secondResult = slowAction:InvokeServer()
		assert(secondResult == nil, "Timed-out work must continue consuming its concurrency slot")

		local payloadProbe = findRemote("PayloadProbe", "RemoteFunction")
		assert(payloadProbe:InvokeServer(string.rep("x", 20000)) == nil, "Oversized payload should be rejected")
		local spamProbe = findRemote("SpamProbe", "RemoteFunction")
		assert(spamProbe:InvokeServer() == "accepted", "First request should pass the token bucket")
		assert(spamProbe:InvokeServer() == nil, "Second immediate request should be rate limited")
		print("[KnitSecurity] Direct hostile-client invocations sent")
	end)
	:catch(warn)
