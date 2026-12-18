local Knit = require(game:GetService("ReplicatedStorage").Test.Knit)

local initializationOrder = {}
local lifecycleErrors = {}
local serviceStateEvents = {}
local DependencyService = Knit.CreateService({
	Name = "DependencyService",
})
function DependencyService:KnitInit()
	table.insert(initializationOrder, "DependencyService")
end

local BrokenInitService = Knit.CreateService({
	Name = "BrokenInitService",
	Dependencies = { "DependencyService" },
})
function BrokenInitService:KnitInit()
	error("Intentional lifecycle isolation test")
end

local dependentInitRan = false
local DependentOnBrokenService = Knit.CreateService({
	Name = "DependentOnBrokenService",
	Dependencies = { "BrokenInitService" },
})
function DependentOnBrokenService:KnitInit()
	dependentInitRan = true
end
function DependentOnBrokenService:KnitStart()
	error("A service with a failed dependency must not start")
end

local BrokenStartService = Knit.CreateService({
	Name = "BrokenStartService",
})
local failedStartConnectionEvent = Instance.new("BindableEvent")
local failedStartConnection = failedStartConnectionEvent.Event:Connect(function() end)
Knit.TrackConnection(BrokenStartService, failedStartConnection)
function BrokenStartService:KnitStart()
	error("Intentional KnitStart isolation test")
end

local HealthyStartService = Knit.CreateService({
	Name = "HealthyStartService",
})
function HealthyStartService:KnitStart()
	table.insert(initializationOrder, "HealthyStartService")
end

local protectedActionExecuted = false
local protectedSignalExecuted = false
local slowActionStarted = 0
local slowActionCompleted = false
local slowActionTimeouts = 0
local slowActionObservedCancellation = false
local payloadProbeExecuted = false
local spamProbeExecutions = 0
local propertyRequestRejections = 0
local unreliableSignalRejections = 0
local ProtectedService = Knit.CreateService({
	Name = "ProtectedService",
	Security = {
		RequireAuthorization = true,
		OnRejected = function(_player, _serviceName, remoteName, reason)
			if reason == "unauthorized" and remoteName == "AdminProperty" then
				propertyRequestRejections += 1
			elseif reason == "unauthorized" and remoteName == "AdminUnreliableSignal" then
				unreliableSignalRejections += 1
			end
		end,
		OnTimeout = function(_player, _serviceName, remoteName, _timeout)
			if remoteName == "SlowAction" then
				slowActionTimeouts += 1
			end
		end,
		Methods = {
			SlowAction = {
				RequestTimeout = 0.05,
				MaxConcurrentRequests = 1,
				Authorize = function()
					return true
				end,
			},
			PayloadProbe = {
				Authorize = function()
					return true
				end,
			},
			SpamProbe = {
				RequestsPerSecond = 1,
				Burst = 1,
				Authorize = function()
					return true
				end,
			},
			AdminAction = {
				Validate = function(_, args)
					return type(args[1]) == "string"
				end,
				Authorize = function()
					return false
				end,
			},
			AdminSignal = {
				Authorize = function()
					return false
				end,
			},
			AdminUnreliableSignal = {
				Authorize = function()
					return false
				end,
			},
			AdminProperty = {
				Authorize = function()
					return false
				end,
			},
		},
	},
	Client = {
		AdminSignal = Knit.CreateSignal(),
		AdminUnreliableSignal = Knit.CreateUnreliableSignal(),
		AdminProperty = Knit.CreateProperty("server-only-value"),
	},
})
function ProtectedService.Client:AdminAction(_player, _reason)
	protectedActionExecuted = true
	return "executed"
end
function ProtectedService.Client:SlowAction(_player)
	slowActionStarted += 1
	local context = Knit.GetRequestContext()
	task.wait(0.2)
	slowActionObservedCancellation = context ~= nil and context:IsCancelled()
	slowActionCompleted = true
	return "finished"
end
function ProtectedService.Client:PayloadProbe(_player, _payload)
	payloadProbeExecuted = true
	return "accepted"
end
function ProtectedService.Client:SpamProbe(_player)
	spamProbeExecutions += 1
	return "accepted"
end
function ProtectedService:KnitInit()
	self.Client.AdminSignal:Connect(function()
		protectedSignalExecuted = true
	end)
end

local MyService = Knit.CreateService({
	Name = "MyService",
	Dependencies = { "DependencyService" },
	Client = {
		TestEvent = Knit.CreateSignal(),
		TestProperty = Knit.CreateProperty("Hello"),
	},
	Middleware = {
		Inbound = {
			function(player, args)
				print("MyService Inbound", player, args)
				return true
			end,
		},
		Outbound = {
			function(player, args)
				print("MyService Outbound", player, args)
				return true
			end,
		},
	},
})

function MyService:KnitInit()
	assert(table.find(initializationOrder, "DependencyService") ~= nil, "Dependencies must initialize first")
	table.insert(initializationOrder, "MyService")
	self.Client.TestEvent:Connect(function(player, msg)
		print("Got message from client event:", player, msg)
		self.Client.TestEvent:Fire(player, msg:lower())
	end)
end

function MyService.Client:TestMethod(player, msg)
	print("TestMethod from client:", player, msg)
	return msg:upper()
end

assert(not pcall(function()
	Knit.CreateService({ Name = "MyService" })
end), "Duplicate service registration should fail")
assert(not pcall(function()
	Knit.CreateService({ Name = "InvalidExposureService", Client = { PrivateData = { Secret = true } } })
end), "Unsupported client data should not be exposed")

local connectionProbe = Instance.new("BindableEvent")
local trackedConnection = connectionProbe.Event:Connect(function() end)
assert(Knit.TrackConnection(MyService, trackedConnection) == trackedConnection, "TrackConnection should return the connection")

Knit.Start({
	OnServiceError = function(stage, serviceName, err)
		table.insert(lifecycleErrors, stage .. ":" .. serviceName)
	end,
	OnServiceStateChanged = function(serviceName, state, previousState, _error)
		table.insert(serviceStateEvents, serviceName .. ":" .. state .. ":" .. tostring(previousState))
	end,
	Middleware = {
		Inbound = {
			function(player, ...)
				print("INBOUND", player, ...)
				return true
			end,
		},
		Outbound = {
			function(player, ...)
				print("OUTBOUND", player, ...)
				return true
			end,
		},
	},
})
	:andThen(function()
		print("KnitServer started")
		Knit.CleanupConnections(MyService)
		assert(not trackedConnection.Connected, "CleanupConnections should disconnect tracked service connections")
		connectionProbe:Destroy()
		task.wait(0.1)
		assert(table.find(initializationOrder, "MyService") ~= nil, "Healthy service should initialize after its dependency")
		assert(table.find(initializationOrder, "HealthyStartService") ~= nil, "Healthy KnitStart should run")
		assert(table.find(lifecycleErrors, "KnitInit:BrokenInitService") ~= nil, "KnitInit errors should be isolated and reported")
		assert(table.find(lifecycleErrors, "KnitInitSkipped:DependentOnBrokenService") ~= nil, "Services with failed dependencies should skip initialization")
		assert(table.find(lifecycleErrors, "KnitStartSkipped:DependentOnBrokenService") ~= nil, "Services with failed dependencies should skip KnitStart")
		assert(not dependentInitRan, "Dependent service must not initialize after its dependency fails")
		assert(table.find(lifecycleErrors, "KnitStart:BrokenStartService") ~= nil, "KnitStart errors should be isolated and reported")
		assert(Knit.GetServiceState("MyService").State == "started", "Healthy services should expose the started state")
		assert(Knit.GetServiceState("BrokenInitService").State == "failed", "KnitInit failures should expose failed state")
		assert(Knit.GetServiceState("DependentOnBrokenService").State == "blocked", "Services with failed dependencies should expose blocked state")
		assert(Knit.GetServiceState("BrokenStartService").State == "failed", "KnitStart failures should expose failed state")
		assert(Knit.GetServiceStates().HealthyStartService.State == "started", "GetServiceStates should return a snapshot of all services")
		assert(
			table.find(serviceStateEvents, "BrokenInitService:failed:initializing") ~= nil,
			"Service state callbacks should report failure transitions"
		)
		assert(
			table.find(serviceStateEvents, "DependentOnBrokenService:blocked:initializing") ~= nil,
			"Service state callbacks should report dependency blocking"
		)
			assert(not failedStartConnection.Connected, "Failed KnitStart should clean tracked service connections")
			failedStartConnectionEvent:Destroy()
		task.delay(1, function()
			assert(not protectedActionExecuted, "Unauthorized direct RemoteFunction call must not execute")
			assert(not protectedSignalExecuted, "Unauthorized direct RemoteEvent call must not execute")
			assert(slowActionStarted == 1, "Timed-out request must remain concurrency-limited until work completes")
			assert(slowActionCompleted, "A timed-out handler is not forcibly cancelled")
			assert(slowActionObservedCancellation, "Timed-out handlers should observe cooperative cancellation")
			assert(slowActionTimeouts == 1, "Request timeout telemetry should fire once")
			assert(propertyRequestRejections == 1, "Unauthorized RemoteProperty requests must be rejected")
			assert(unreliableSignalRejections == 1, "Unauthorized unreliable signals must be rejected")
			assert(not payloadProbeExecuted, "Oversized direct payload must be rejected before method execution")
			assert(spamProbeExecutions == 1, "Direct remote spam must be rate limited")
			print("[KnitSecurity] Hostile-client remote regression tests passed")
		end)
		print("[KnitLifecycle] Lifecycle regression tests passed")
	end)
	:catch(warn)
