--[=[
	@interface Middleware
	.Inbound ClientMiddleware?
	.Outbound ClientMiddleware?
	@within KnitClient
]=]
type Middleware = {
	Inbound: ClientMiddleware?,
	Outbound: ClientMiddleware?,
}

--[=[
	@type ClientMiddlewareFn (args: {any}) -> (shouldContinue: boolean, ...: any)
	@within KnitClient

	For more info, see [ClientComm](https://sleitnick.github.io/RbxUtil/api/ClientComm/) documentation.
]=]
type ClientMiddlewareFn = (args: { any }) -> (boolean, ...any)

--[=[
	@type ClientMiddleware {ClientMiddlewareFn}
	@within KnitClient
	An array of client middleware functions.
]=]
type ClientMiddleware = { ClientMiddlewareFn }

--[=[
	@type PerServiceMiddleware {[string]: Middleware}
	@within KnitClient
]=]
type PerServiceMiddleware = { [string]: Middleware }

--[=[
	@interface ControllerDef
	.Name string
	.Dependencies {string}?
	.[any] any
	@within KnitClient
	Used to define a controller when creating it in `CreateController`.
]=]
type ControllerDef = {
	Name: string,
	Dependencies: { string }?,
	[any]: any,
}

--[=[
	@interface Controller
	.Name string
	.[any] any
	@within KnitClient
]=]
type Controller = {
	Name: string,
	[any]: any,
}

--[=[
	@interface Service
	.[any] any
	@within KnitClient
]=]
type Service = {
	[any]: any,
}

--[=[
	@interface KnitOptions
	.ServicePromises boolean?
	.Middleware Middleware?
	.PerServiceMiddleware PerServiceMiddleware?
	.OnControllerError ((stage: string, controllerName: string, error: any) -> ())?
	.OnControllerStateChanged ((controllerName: string, state: string, previousState: string?, error: string?) -> ())?
	@within KnitClient

	- `ServicePromises` defaults to `true` and indicates if service methods use promises.
	- Each service will go through the defined middleware, unless the service
	has middleware defined in `PerServiceMiddleware`.
]=]
type KnitOptions = {
	ServicePromises: boolean,
	Middleware: Middleware?,
	PerServiceMiddleware: PerServiceMiddleware?,
	OnControllerError: ((string, string, any) -> ())?,
	OnControllerStateChanged: ((string, string, string?, string?) -> ())?,
}

local defaultOptions: KnitOptions = {
	ServicePromises = true,
	Middleware = nil,
	PerServiceMiddleware = {},
}

local selectedOptions = nil

--[=[
	@class KnitClient
	@client
]=]
local KnitClient = {}

--[=[
	@prop Player Player
	@within KnitClient
	@readonly
	Reference to the LocalPlayer.
]=]
KnitClient.Player = game:GetService("Players").LocalPlayer

--[=[
	@prop Util Folder
	@within KnitClient
	@readonly
	References the Util folder. Should only be accessed when using Knit as
	a standalone module. If using Knit from Wally, modules should just be
	pulled in via Wally instead of relying on Knit's Util folder, as this
	folder only contains what is necessary for Knit to run in Wally mode.
]=]
KnitClient.Util = (script.Parent :: Instance).Parent

local Promise = require(KnitClient.Util.Promise)
local Comm = require(KnitClient.Util.Comm)
local ClientComm = Comm.ClientComm

local controllers: { [string]: Controller } = {}
local controllerStates = {}
local services: { [string]: Service } = {}
local servicesFolder = nil

local started = false
local startedComplete = false
local onStartedComplete = Instance.new("BindableEvent")

local function SetControllerState(controller: Controller, state: string, err: any?)
	local previous = controllerStates[controller.Name]
	local previousState = if previous then previous.State else nil
	local errorMessage = if err ~= nil then tostring(err) else nil
	controllerStates[controller.Name] = {
		State = state,
		PreviousState = previousState,
		Error = errorMessage,
		ChangedAt = os.clock(),
	}

	local callback = selectedOptions and selectedOptions.OnControllerStateChanged
	if type(callback) == "function" then
		local ok, callbackError = pcall(callback, controller.Name, state, previousState, errorMessage)
		if not ok then
			warn("[KnitLifecycle] OnControllerStateChanged callback failed:", callbackError)
		end
	end
end

--[=[
	Returns a snapshot of a controller's lifecycle state. States include
	registered, initializing, initialized, starting, started, blocked, and failed.
	Failed hooks are not automatically retried because user hooks may not be idempotent.
]=]
function KnitClient.GetControllerState(controllerName: string)
	assert(type(controllerName) == "string", "ControllerName must be a string")
	local state = controllerStates[controllerName]
	assert(state ~= nil, `Could not find controller state for "{controllerName}"`)
	return table.clone(state)
end

--[=[
	Returns snapshots of all registered controller lifecycle states.
]=]
function KnitClient.GetControllerStates()
	local result = {}
	for controllerName, state in controllerStates do
		result[controllerName] = table.clone(state)
	end
	return result
end

local function DoesControllerExist(controllerName: string): boolean
	local controller: Controller? = controllers[controllerName]
	return controller ~= nil
end

local function GetControllerOrder(): { Controller }
	local ordered = {}
	local states = {}

	local function visit(controllerName: string)
		local state = states[controllerName]
		assert(state ~= 1, `Circular controller dependency detected at "{controllerName}"`)
		if state == 2 then
			return
		end
		local controller = controllers[controllerName]
		assert(controller ~= nil, `Unknown controller dependency "{controllerName}"`)
		states[controllerName] = 1
		local dependencies = controller.Dependencies or {}
		assert(type(dependencies) == "table", `Controller "{controllerName}" Dependencies must be an array`)
		for _, dependencyName in dependencies do
			assert(
				type(dependencyName) == "string" and #dependencyName > 0,
				`Controller "{controllerName}" has an invalid dependency name`
			)
			visit(dependencyName)
		end
		states[controllerName] = 2
		table.insert(ordered, controller)
	end

	for controllerName in controllers do
		visit(controllerName)
	end
	return ordered
end

local function ReportControllerError(stage: string, controller: Controller, err: any)
	warn(`[KnitLifecycle] {stage} failed for controller "{controller.Name}": {tostring(err)}`)
	local callback = selectedOptions and selectedOptions.OnControllerError
	if type(callback) == "function" then
		local ok, callbackError = pcall(callback, stage, controller.Name, err)
		if not ok then
			warn("[KnitLifecycle] OnControllerError callback failed:", callbackError)
		end
	end
end

local function GetServicesFolder()
	if not servicesFolder then
		servicesFolder = (script.Parent :: Instance):WaitForChild("Services")
	end

	return servicesFolder
end

local function GetMiddlewareForService(serviceName: string)
	local knitMiddleware = if selectedOptions.Middleware ~= nil then selectedOptions.Middleware else {}
	local serviceMiddleware = selectedOptions.PerServiceMiddleware[serviceName]

	return if serviceMiddleware ~= nil then serviceMiddleware else knitMiddleware
end

local function BuildService(serviceName: string)
	local folder = GetServicesFolder()
	local middleware = GetMiddlewareForService(serviceName)
	local clientComm = ClientComm.new(folder, selectedOptions.ServicePromises, serviceName)
	local service = clientComm:BuildObject(middleware.Inbound, middleware.Outbound)

	services[serviceName] = service

	return service
end

--[=[
	Creates a new controller.

	:::caution
	Controllers must be created _before_ calling `Knit.Start()`.
	:::
	```lua
	-- Create a controller
	local MyController = Knit.CreateController {
		Name = "MyController",
	}

	function MyController:KnitStart()
		print("MyController started")
	end

	function MyController:KnitInit()
		print("MyController initialized")
	end
	```
]=]
function KnitClient.CreateController(controllerDef: ControllerDef): Controller
	assert(type(controllerDef) == "table", `Controller must be a table; got {type(controllerDef)}`)
	assert(type(controllerDef.Name) == "string", `Controller.Name must be a string; got {type(controllerDef.Name)}`)
	assert(#controllerDef.Name > 0, "Controller.Name must be a non-empty string")
	assert(not DoesControllerExist(controllerDef.Name), `Controller {controllerDef.Name} already exists`)
	assert(not started, `Controllers cannot be created after calling "Knit.Start()"`)

	local controller = controllerDef :: Controller
	if controller.Dependencies ~= nil then
		assert(type(controller.Dependencies) == "table", "Controller.Dependencies must be an array")
		local seenDependencies = {}
		for _, dependencyName in controller.Dependencies do
			assert(
				type(dependencyName) == "string" and #dependencyName > 0,
				"Controller dependencies must be non-empty controller names"
			)
			assert(
				not seenDependencies[dependencyName],
				`Duplicate dependency "{dependencyName}" in controller "{controller.Name}"`
			)
			seenDependencies[dependencyName] = true
		end
	end
	controllers[controller.Name] = controller
	SetControllerState(controller, "registered")

	return controller
end

--[=[
	Requires all the modules that are children of the given parent. This is an easy
	way to quickly load all controllers that might be in a folder.
	```lua
	Knit.AddControllers(somewhere.Controllers)
	```
]=]
function KnitClient.AddControllers(parent: Instance): { Controller }
	assert(not started, `Controllers cannot be added after calling "Knit.Start()"`)

	local addedControllers = {}
	for _, v in parent:GetChildren() do
		if not v:IsA("ModuleScript") then
			continue
		end

		table.insert(addedControllers, require(v))
	end

	return addedControllers
end

--[=[
	Requires all the modules that are descendants of the given parent.
]=]
function KnitClient.AddControllersDeep(parent: Instance): { Controller }
	assert(not started, `Controllers cannot be added after calling "Knit.Start()"`)

	local addedControllers = {}
	for _, v in parent:GetDescendants() do
		if not v:IsA("ModuleScript") then
			continue
		end

		table.insert(addedControllers, require(v))
	end

	return addedControllers
end

--[=[
	Returns a Service object which is a reflection of the remote objects
	within the Client table of the given service. Throws an error if the
	service is not found.

	If a service's Client table contains RemoteSignals and/or RemoteProperties,
	these values are reflected as
	[ClientRemoteSignals](https://sleitnick.github.io/RbxUtil/api/ClientRemoteSignal) and
	[ClientRemoteProperties](https://sleitnick.github.io/RbxUtil/api/ClientRemoteProperty).

	```lua
	-- Server-side service creation:
	local MyService = Knit.CreateService {
		Name = "MyService",
		Client = {
			MySignal = Knit.CreateSignal(),
			MyProperty = Knit.CreateProperty("Hello"),
		},
	}
	function MyService:AddOne(player, number)
		return number + 1
	end

	-------------------------------------------------

	-- Client-side service reflection:
	local MyService = Knit.GetService("MyService")

	-- Call a method:
	local num = MyService:AddOne(5) --> 6

	-- Fire a signal to the server:
	MyService.MySignal:Fire("Hello")

	-- Listen for signals from the server:
	MyService.MySignal:Connect(function(message)
		print(message)
	end)

	-- Observe the initial value and changes to properties:
	MyService.MyProperty:Observe(function(value)
		print(value)
	end)
	```

	:::caution
	Services are only exposed to the client if the service has remote-based
	content in the Client table. If not, the service will not be visible
	to the client. `KnitClient.GetService` will only work on services that
	expose remote-based content on their Client tables.
	:::
]=]
function KnitClient.GetService(serviceName: string): Service
	local service = services[serviceName]
	if service then
		return service
	end

	assert(started, "Cannot call GetService until Knit has been started")
	assert(type(serviceName) == "string", `ServiceName must be a string; got {type(serviceName)}`)

	return BuildService(serviceName)
end

--[=[
	Gets the controller by name. Throws an error if the controller
	is not found.
]=]
function KnitClient.GetController(controllerName: string): Controller
	local controller = controllers[controllerName]
	if controller then
		return controller
	end

	assert(started, "Cannot call GetController until Knit has been started")
	assert(type(controllerName) == "string", `ControllerName must be a string; got {type(controllerName)}`)
	error(`Could not find controller "{controllerName}". Check to verify a controller with this name exists.`, 2)
end

--[=[
	Gets a table of all controllers.
]=]
function KnitClient.GetControllers(): { [string]: Controller }
	assert(started, "Cannot call GetControllers until Knit has been started")

	return controllers
end

--[=[
	@return Promise
	Starts Knit. Should only be called once per client.
	```lua
	Knit.Start():andThen(function()
		print("Knit started!")
	end):catch(warn)
	```

	By default, service methods exposed to the client will return promises.
	To change this behavior, set the `ServicePromises` option to `false`:
	```lua
	Knit.Start({ServicePromises = false}):andThen(function()
		print("Knit started!")
	end):catch(warn)
	```
]=]
function KnitClient.Start(options: KnitOptions?)
	if started then
		return Promise.reject("Knit already started")
	end

	assert(options == nil or typeof(options) == "table", `KnitOptions should be a table or nil; got {typeof(options)}`)
	selectedOptions = if options == nil then table.clone(defaultOptions) else table.clone(options)
	for key, value in defaultOptions do
		if selectedOptions[key] == nil then
			selectedOptions[key] = value
		end
	end
	assert(
		selectedOptions.OnControllerError == nil or type(selectedOptions.OnControllerError) == "function",
		"KnitOptions.OnControllerError must be a function"
	)
	assert(
		selectedOptions.OnControllerStateChanged == nil or type(selectedOptions.OnControllerStateChanged) == "function",
		"KnitOptions.OnControllerStateChanged must be a function"
	)
	assert(
		selectedOptions.Middleware == nil or type(selectedOptions.Middleware) == "table",
		"KnitOptions.Middleware must be a table"
	)
	if type(selectedOptions.PerServiceMiddleware) ~= "table" then
		selectedOptions.PerServiceMiddleware = {}
	end

	local controllerOrder = GetControllerOrder()
	local controllerInitSucceeded = {}
	started = true
	table.freeze(controllers)

	return Promise.new(function(resolve)
		-- Initialize independent controllers concurrently while respecting
		-- dependencies. A failure is reported without blocking unrelated hooks.
		local initPromises = {}
		local allInitPromises = {}
		for _, controller in controllerOrder do
			local dependencyPromises = {}
			for _, dependencyName in controller.Dependencies or {} do
				table.insert(dependencyPromises, initPromises[dependencyName])
			end

			local initPromise = Promise.all(dependencyPromises):andThen(function()
				SetControllerState(controller, "initializing")
				for _, dependencyName in controller.Dependencies or {} do
					if controllerInitSucceeded[dependencyName] == false then
						controllerInitSucceeded[controller.Name] = false
						SetControllerState(controller, "blocked", "A controller dependency failed to initialize")
						ReportControllerError(
							"KnitInitSkipped",
							controller,
							"A controller dependency failed to initialize"
						)
						return
					end
				end

				if type(controller.KnitInit) == "function" then
					debug.setmemorycategory(controller.Name)
					local ok, err = xpcall(function()
						controller:KnitInit()
					end, debug.traceback)
					controllerInitSucceeded[controller.Name] = ok
					if not ok then
						ReportControllerError("KnitInit", controller, err)
						SetControllerState(controller, "failed", err)
					else
						SetControllerState(controller, "initialized")
					end
				else
					controllerInitSucceeded[controller.Name] = true
					SetControllerState(controller, "initialized")
				end
			end)
			initPromises[controller.Name] = initPromise
			table.insert(allInitPromises, initPromise)
		end
		resolve(Promise.all(allInitPromises))
	end):andThen(function()
		-- Run start hooks independently so yielding or failing in one controller
		-- cannot block unrelated controllers.
		for _, controller in controllerOrder do
			if controllerInitSucceeded[controller.Name] == false then
				if controllerStates[controller.Name].State ~= "failed" then
					SetControllerState(controller, "blocked", "Controller initialization or a dependency failed")
				end
				ReportControllerError(
					"KnitStartSkipped",
					controller,
					"Controller initialization or a dependency failed"
				)
			elseif type(controller.KnitStart) == "function" then
				SetControllerState(controller, "starting")
				task.spawn(function()
					debug.setmemorycategory(controller.Name)
					local ok, err = xpcall(function()
						controller:KnitStart()
					end, debug.traceback)
					if not ok then
						ReportControllerError("KnitStart", controller, err)
						SetControllerState(controller, "failed", err)
					else
						SetControllerState(controller, "started")
					end
				end)
			else
				SetControllerState(controller, "started")
			end
		end

		startedComplete = true
		onStartedComplete:Fire()

		task.defer(function()
			onStartedComplete:Destroy()
		end)
	end)
end

--[=[
	@return Promise
	Returns a promise that is resolved once Knit has started. This is useful
	for any code that needs to tie into Knit controllers but is not the script
	that called `Start`.
	```lua
	Knit.OnStart():andThen(function()
		local MyController = Knit.GetController("MyController")
		MyController:DoSomething()
	end):catch(warn)
	```
]=]
function KnitClient.OnStart()
	if startedComplete then
		return Promise.resolve()
	else
		return Promise.fromEvent(onStartedComplete.Event)
	end
end

return KnitClient
