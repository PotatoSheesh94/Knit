local Knit = require(game:GetService("ReplicatedStorage").Packages.Knit)

local MyController = Knit.CreateController({
	Name = "MyController",
})

function MyController:KnitInit()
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

local startOptions = { ServicePromises = true }

Knit.Start(startOptions)
	:andThen(function()
		assert(startOptions.PerServiceMiddleware == nil, "Knit must not inject defaults into caller options")
		print("KnitClient started")
	end)
	:catch(warn)
