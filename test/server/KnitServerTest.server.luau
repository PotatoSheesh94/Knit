local Knit = require(game:GetService("ReplicatedStorage").Packages.Knit)

assert(table.isfrozen(Knit.CreateSignal()), "Signal markers must be immutable")
assert(table.isfrozen(Knit.CreateUnreliableSignal()), "Unreliable signal markers must be immutable")
assert(table.isfrozen(Knit.CreateProperty("test")[1]), "Property markers must be immutable")

local MyService = Knit.CreateService({
	Name = "MyService",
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
	self.Client.TestEvent:Connect(function(player, msg)
		print("Got message from client event:", player, msg)
		self.Client.TestEvent:Fire(player, msg:lower())
	end)
end

function MyService.Client:TestMethod(player, msg)
	print("TestMethod from client:", player, msg)
	return msg:upper()
end

local startOptions = {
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
}

Knit.Start(startOptions)
	:andThen(function()
		assert(startOptions.Middleware ~= nil, "Knit must preserve caller middleware")
		assert(
			startOptions.Middleware ~= nil and startOptions.PerServiceMiddleware == nil,
			"Knit must not inject defaults into caller options"
		)
		print("KnitServer started")
	end)
	:catch(warn)
