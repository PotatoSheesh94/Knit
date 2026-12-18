--[=[
	@interface Middleware
	.Inbound ServerMiddleware?
	.Outbound ServerMiddleware?
	@within KnitServer
]=]
type Middleware = {
	Inbound: ServerMiddleware?,
	Outbound: ServerMiddleware?,
}

--[=[
	@type ServerMiddlewareFn (player: Player, args: {any}) -> (shouldContinue: boolean, ...: any)
	@within KnitServer

	For more info, see [ServerComm](https://sleitnick.github.io/RbxUtil/api/ServerComm/) documentation.
]=]
type ServerMiddlewareFn = (player: Player, args: { any }) -> (boolean, ...any)

--[=[
	@type ServerMiddleware {ServerMiddlewareFn}
	@within KnitServer
	An array of server middleware functions.
]=]
type ServerMiddleware = { ServerMiddlewareFn }

--[=[
	@interface ServiceDef
	.Name string
	.Client table?
	.Middleware Middleware?
	.Security table?
	.Dependencies {string}?
	.Dependencies {string}?
	.[any] any
	@within KnitServer
	Used to define a service when creating it in `CreateService`. Dependencies are initialized before the service that declares them.

	The middleware tables provided will be used instead of the Knit-level
	middleware (if any). This allows fine-tuning each service's middleware.
	These can also be left out or `nil` to not include middleware.
]=]
type ServiceDef = {
	Name: string,
	Client: { [any]: any }?,
	Middleware: Middleware?,
	Security: any?,
	Dependencies: { string }?,
	[any]: any,
}

--[=[
	@interface Service
	.Name string
	.Client ServiceClient
	.KnitComm Comm
	.[any] any
	@within KnitServer
]=]
type Service = {
	Name: string,
	Client: ServiceClient,
	KnitComm: any,
	[any]: any,
}

--[=[
	@interface ServiceClient
	.Server Service
	.[any] any
	@within KnitServer
]=]
type ServiceClient = {
	Server: Service,
	[any]: any,
}

--[=[
	@interface KnitOptions
	.Middleware Middleware?
	.Security table?
	.OnServiceError ((stage: string, serviceName: string, error: any) -> ())?
	.OnServiceStateChanged ((serviceName: string, state: string, previousState: string?, error: string?) -> ())?
	@within KnitServer

	- Middleware will apply to all services _except_ ones that define
	their own middleware.
	- Security applies server-side validation, throttling, and authorization hooks.
	- OnServiceError receives (stage, serviceName, error) for isolated lifecycle failures.
	- OnServiceStateChanged observes registered, initializing, initialized, starting, started, blocked, and failed transitions.
]=]
type KnitOptions = {
	Middleware: Middleware?,
	Security: any?,
	OnServiceError: ((string, string, any) -> ())?,
	OnServiceStateChanged: ((string, string, string?, string?) -> ())?,
}

local defaultOptions: KnitOptions = {
	Middleware = nil,
	Security = {},
	OnServiceError = nil,
}

local selectedOptions = nil

--[=[
	@class KnitServer
	@server
	Knit server-side lets developers create services and expose methods and signals
	to the clients.

	```lua
	local Knit = require(somewhere.Knit)

	-- Load service modules within some folder:
	Knit.AddServices(somewhere.Services)

	-- Start Knit:
	Knit.Start():andThen(function()
		print("Knit started")
	end):catch(warn)
	```
]=]
local KnitServer = {}

--[=[
	@prop Util Folder
	@within KnitServer
	@readonly
	References the Util folder. Should only be accessed when using Knit as
	a standalone module. If using Knit from Wally, modules should just be
	pulled in via Wally instead of relying on Knit's Util folder, as this
	folder only contains what is necessary for Knit to run in Wally mode.
]=]
KnitServer.Util = (script.Parent :: Instance).Parent

local SIGNAL_MARKER = newproxy(true)
getmetatable(SIGNAL_MARKER).__tostring = function()
	return "SIGNAL_MARKER"
end

local UNRELIABLE_SIGNAL_MARKER = newproxy(true)
getmetatable(UNRELIABLE_SIGNAL_MARKER).__tostring = function()
	return "UNRELIABLE_SIGNAL_MARKER"
end

local PROPERTY_MARKER = newproxy(true)
getmetatable(PROPERTY_MARKER).__tostring = function()
	return "PROPERTY_MARKER"
end

local Players = game:GetService("Players")

local knitRepServiceFolder = Instance.new("Folder")
knitRepServiceFolder.Name = "Services"

local Promise = require(KnitServer.Util.Promise)
local Comm = require(KnitServer.Util.Comm)
local ServerComm = Comm.ServerComm
local KnitSecurity = require(script.Parent.Security)

local services: { [string]: Service } = {}
local serviceStates = {}
local started = false
local startedComplete = false
local onStartedComplete = Instance.new("BindableEvent")

local function SetServiceState(service: Service, state: string, err: any?)
	local previous = serviceStates[service.Name]
	local previousState = if previous then previous.State else nil
	local errorMessage = if err ~= nil then tostring(err) else nil
	if previous and previous.State == state and previous.Error == errorMessage then
		return
	end
	serviceStates[service.Name] = {
		State = state,
		PreviousState = previousState,
		Error = errorMessage,
		ChangedAt = os.clock(),
	}

	local callback = selectedOptions and selectedOptions.OnServiceStateChanged
	if type(callback) == "function" then
		local ok, callbackError = pcall(callback, service.Name, state, previousState, errorMessage)
		if not ok then
			warn("[KnitLifecycle] OnServiceStateChanged callback failed:", callbackError)
		end
	end
end

--[=[
	Returns a snapshot of a service's lifecycle state. States include
	registered, initializing, initialized, starting, started, blocked, and failed.
	Failed hooks are not automatically retried because user hooks may not be idempotent.
]=]
function KnitServer.GetServiceState(serviceName: string)
	assert(type(serviceName) == "string", "ServiceName must be a string")
	local state = serviceStates[serviceName]
	assert(state ~= nil, `Could not find service state for "{serviceName}"`)
	return table.clone(state)
end

--[=[
	Returns snapshots of all registered service lifecycle states.
]=]
function KnitServer.GetServiceStates()
	local result = {}
	for serviceName, state in serviceStates do
		result[serviceName] = table.clone(state)
	end
	return result
end

local function GetSecurityOptions(service: Service)
	local config = selectedOptions.Security
	if service.Security == false then
		return false
	elseif type(service.Security) == "table" then
		local merged = table.clone(if type(config) == "table" then config else {})
		for key, value in service.Security do
			if key == "Methods" and type(value) == "table" then
				local methods = table.clone(merged.Methods or {})
				for methodName, methodConfig in value do
					methods[methodName] = methodConfig
				end
				merged.Methods = methods
			else
				merged[key] = value
			end
		end
		config = merged
	end
	return config
end

local function GetRemoteSecurityOptions(service: Service, remoteName: string)
	local config = GetSecurityOptions(service)
	if type(config) ~= "table" then
		return config
	end
	local options = table.clone(config)
	local methodOptions = type(options.Methods) == "table" and options.Methods[remoteName] or nil
	if type(methodOptions) == "table" then
		for key, value in methodOptions do
			options[key] = value
		end
	end
	return options
end

local function GetInboundMiddleware(service: Service, remoteName: string, middleware: ServerMiddleware?)
	local config = GetSecurityOptions(service)
	local securityMiddleware = KnitSecurity.CreateInboundMiddleware(config, service.Name, remoteName)
	if not securityMiddleware then
		return middleware
	end

	local combined = { securityMiddleware }
	for _, middlewareFunction in middleware or {} do
		table.insert(combined, middlewareFunction)
	end
	return combined
end

local function GetOutboundMiddleware(service: Service, remoteName: string, middleware: ServerMiddleware?)
	local config = GetRemoteSecurityOptions(service, remoteName)
	local securityMiddleware = KnitSecurity.CreateOutboundMiddleware(config, service.Name, remoteName)
	if not securityMiddleware then
		return middleware
	end

	local combined = { securityMiddleware }
	for _, middlewareFunction in middleware or {} do
		table.insert(combined, middlewareFunction)
	end
	return combined
end

local trackedConnections = {}
local playerRemovingConnection = nil
local closeConnectionRegistered = false

local function disconnectList(connections)
	for _, connection in connections do
		if connection.Connected then
			connection:Disconnect()
		end
	end
	table.clear(connections)
end

local function cleanupPlayerConnections(player)
	for _, record in trackedConnections do
		local connections = record.Players[player]
		if connections then
			disconnectList(connections)
			record.Players[player] = nil
		end
	end
end

local function cleanupAllTrackedConnections()
	for service, record in trackedConnections do
		disconnectList(record.Global)
		for player, connections in record.Players do
			disconnectList(connections)
			record.Players[player] = nil
		end
		trackedConnections[service] = nil
	end
end

local function ensureConnectionCleanup()
	if not playerRemovingConnection then
		playerRemovingConnection = Players.PlayerRemoving:Connect(cleanupPlayerConnections)
	end
	if not closeConnectionRegistered then
		closeConnectionRegistered = true
		game:BindToClose(cleanupAllTrackedConnections)
	end
end

local function DoesServiceExist(serviceName: string): boolean
	local service: Service? = services[serviceName]
	return service ~= nil
end

local function GetServiceOrder(): { Service }
	local ordered = {}
	local states = {}

	local function visit(serviceName: string)
		local state = states[serviceName]
		assert(state ~= 1, `Circular service dependency detected at "{serviceName}"`)
		if state == 2 then
			return
		end

		local service = services[serviceName]
		assert(service ~= nil, `Unknown service dependency "{serviceName}"`)
		states[serviceName] = 1

		local dependencies = service.Dependencies or {}
		assert(type(dependencies) == "table", `Service "{serviceName}" Dependencies must be an array`)
		for _, dependencyName in dependencies do
			assert(
				type(dependencyName) == "string" and #dependencyName > 0,
				`Service "{serviceName}" has an invalid dependency name`
			)
			assert(dependencyName ~= serviceName, `Service "{serviceName}" cannot depend on itself`)
			visit(dependencyName)
		end

		states[serviceName] = 2
		table.insert(ordered, service)
	end

	for serviceName in services do
		visit(serviceName)
	end

	return ordered
end

local function ReportServiceError(stage: string, service: Service, err: any)
	warn(`[KnitLifecycle] {stage} failed for service "{service.Name}": {tostring(err)}`)
	if stage == "KnitInit" or stage == "KnitStart" then
		local ok, cleanupError = pcall(KnitServer.CleanupConnections, service)
		if not ok then
			warn("[KnitLifecycle] Failed to clean service connections:", cleanupError)
		end
	end
	local callback = selectedOptions and selectedOptions.OnServiceError
	if type(callback) == "function" then
		local ok, callbackError = pcall(callback, stage, service.Name, err)
		if not ok then
			warn("[KnitLifecycle] OnServiceError callback failed:", callbackError)
		end
	end
end

--[=[
	Constructs a new service.

	:::caution
	Services must be created _before_ calling `Knit.Start()`.
	:::
	```lua
	-- Create a service
	local MyService = Knit.CreateService {
		Name = "MyService",
		Client = {},
	}

	-- Expose a ToAllCaps remote function to the clients
	function MyService.Client:ToAllCaps(player, msg)
		return msg:upper()
	end

	-- Knit will call KnitStart after all services have been initialized
	function MyService:KnitStart()
		print("MyService started")
	end

	-- Knit will call KnitInit when Knit is first started
	function MyService:KnitInit()
		print("MyService initialize")
	end
	```
]=]
function KnitServer.CreateService(serviceDef: ServiceDef): Service
	assert(type(serviceDef) == "table", `Service must be a table; got {type(serviceDef)}`)
	assert(type(serviceDef.Name) == "string", `Service.Name must be a string; got {type(serviceDef.Name)}`)
	assert(#serviceDef.Name > 0, "Service.Name must be a non-empty string")
	assert(not DoesServiceExist(serviceDef.Name), `Service "{serviceDef.Name}" already exists`)
	assert(not started, `Services cannot be created after calling "Knit.Start()"`)

	local service = serviceDef
	if service.Dependencies ~= nil then
		assert(type(service.Dependencies) == "table", "Service.Dependencies must be an array")
		local seenDependencies = {}
		for _, dependencyName in service.Dependencies do
			assert(
				type(dependencyName) == "string" and #dependencyName > 0,
				"Service dependencies must be non-empty service names"
			)
			assert(
				not seenDependencies[dependencyName],
				`Duplicate dependency "{dependencyName}" in service "{service.Name}"`
			)
			seenDependencies[dependencyName] = true
		end
	end

	if service.Client == nil then
		service.Client = {}
	else
		assert(type(service.Client) == "table", "Service.Client must be a table")
	end
	assert(
		service.Client.Server == nil or service.Client.Server == service,
		"Service.Client.Server is reserved for Knit"
	)
	service.Client.Server = service

	-- Client is an explicit remote surface. Reject accidental data exposure and
	-- reserved-key collisions before allocating Comm instances.
	for remoteName, remoteDefinition in service.Client do
		if remoteName == "Server" then
			continue
		end
		assert(type(remoteName) == "string" and #remoteName > 0, "Client remote names must be non-empty strings")
		assert(
			type(remoteDefinition) == "function"
				or remoteDefinition == SIGNAL_MARKER
				or remoteDefinition == UNRELIABLE_SIGNAL_MARKER
				or (type(remoteDefinition) == "table" and remoteDefinition[1] == PROPERTY_MARKER),
			`Unsupported Client entry "{remoteName}" in service "{service.Name}"; only methods, signals, and properties are exposed`
		)
	end

	service.KnitComm = ServerComm.new(knitRepServiceFolder, serviceDef.Name)

	services[service.Name] = service
	SetServiceState(service, "registered")

	return service
end

--[=[
	Requires all the modules that are children of the given parent. This is an easy
	way to quickly load all services that might be in a folder.
	```lua
	Knit.AddServices(somewhere.Services)
	```
]=]
function KnitServer.AddServices(parent: Instance): { Service }
	assert(not started, `Services cannot be added after calling "Knit.Start()"`)

	local addedServices = {}
	for _, v in parent:GetChildren() do
		if not v:IsA("ModuleScript") then
			continue
		end

		table.insert(addedServices, require(v))
	end

	return addedServices
end

--[=[
	Requires all the modules that are descendants of the given parent.
]=]
function KnitServer.AddServicesDeep(parent: Instance): { Service }
	assert(not started, `Services cannot be added after calling "Knit.Start()"`)

	local addedServices = {}
	for _, v in parent:GetDescendants() do
		if not v:IsA("ModuleScript") then
			continue
		end

		table.insert(addedServices, require(v))
	end

	return addedServices
end

--[=[
	Gets the service by name. Throws an error if the service is not found.
]=]
function KnitServer.GetService(serviceName: string): Service
	assert(started, "Cannot call GetService until Knit has been started")
	assert(type(serviceName) == "string", `ServiceName must be a string; got {type(serviceName)}`)

	return assert(services[serviceName], `Could not find service "{serviceName}"`) :: Service
end

--[=[
	Gets a table of all services.
]=]
--[=[
	Returns the cooperative cancellation context for the currently executing
	client-callable service method, or nil when called outside a remote method.
	Methods with RequestTimeout can check IsCancelled() after yielding and use
	GetRemainingTime() to bound their own work.
]=]
function KnitServer.GetRequestContext()
	return KnitSecurity.GetCurrentRequestContext()
end

function KnitServer.GetServices(): { [string]: Service }
	assert(started, "Cannot call GetServices until Knit has been started")

	return services
end

--[=[
	Tracks a service-owned connection so Knit can disconnect it during explicit
	cleanup or server shutdown. Pass a player to scope the connection to that
	player; it is disconnected automatically when that player leaves.
	@return RBXScriptConnection
]=]
function KnitServer.TrackConnection(service: Service, connection: RBXScriptConnection, player: Player?)
	assert(
		type(service) == "table" and services[service.Name] == service,
		"TrackConnection requires a registered Knit service"
	)
	assert(typeof(connection) == "RBXScriptConnection", "TrackConnection requires an RBXScriptConnection")
	assert(player == nil or (typeof(player) == "Instance" and player:IsA("Player")), "Player must be a Player or nil")

	ensureConnectionCleanup()
	local record = trackedConnections[service]
	if not record then
		record = { Global = {}, Players = {} }
		trackedConnections[service] = record
	end

	if player then
		if player.Parent ~= Players then
			connection:Disconnect()
			return connection
		end
		local connections = record.Players[player]
		if not connections then
			connections = {}
			record.Players[player] = connections
		end
		table.insert(connections, connection)
	else
		table.insert(record.Global, connection)
	end

	return connection
end

--[=[
	Disconnects tracked connections for a service. When a player is supplied,
	only that player's connections are disconnected; otherwise all tracked
	connections owned by the service are disconnected.
]=]
function KnitServer.CleanupConnections(service: Service, player: Player?)
	assert(
		type(service) == "table" and services[service.Name] == service,
		"CleanupConnections requires a registered Knit service"
	)
	assert(player == nil or (typeof(player) == "Instance" and player:IsA("Player")), "Player must be a Player or nil")

	local record = trackedConnections[service]
	if not record then
		return
	end

	if player then
		local connections = record.Players[player]
		if connections then
			disconnectList(connections)
			record.Players[player] = nil
		end
	else
		disconnectList(record.Global)
		for trackedPlayer, connections in record.Players do
			disconnectList(connections)
			record.Players[trackedPlayer] = nil
		end
		trackedConnections[service] = nil
	end
end

--[=[
	@return SIGNAL_MARKER
	Returns a marker that will transform the current key into
	a RemoteSignal once the service is created. Should only
	be called within the Client table of a service.

	See [RemoteSignal](https://sleitnick.github.io/RbxUtil/api/RemoteSignal)
	documentation for more info.
	```lua
	local MyService = Knit.CreateService {
		Name = "MyService",
		Client = {
			-- Create the signal marker, which will turn into a
			-- RemoteSignal when Knit.Start() is called:
			MySignal = Knit.CreateSignal(),
		},
	}

	function MyService:KnitInit()
		-- Connect to the signal:
		self.Client.MySignal:Connect(function(player, ...) end)
	end
	```
]=]
function KnitServer.CreateSignal()
	return SIGNAL_MARKER
end

--[=[
	@return UNRELIABLE_SIGNAL_MARKER

	Returns a marker that will transform the current key into
	an unreliable RemoteSignal once the service is created. Should
	only be called within the Client table of a service.

	See [RemoteSignal](https://sleitnick.github.io/RbxUtil/api/RemoteSignal)
	documentation for more info.

	:::info Unreliable Events
	Internally, this uses UnreliableRemoteEvents, which allows for
	network communication that is unreliable and unordered. This is
	useful for events that are not crucial for gameplay, since the
	delivery of the events may occur out of order or not at all.

	See  the documentation for [UnreliableRemoteEvents](https://create.roblox.com/docs/reference/engine/classes/UnreliableRemoteEvent)
	for more info.
]=]
function KnitServer.CreateUnreliableSignal()
	return UNRELIABLE_SIGNAL_MARKER
end

--[=[
	@return PROPERTY_MARKER
	Returns a marker that will transform the current key into
	a RemoteProperty once the service is created. Should only
	be called within the Client table of a service. An initial
	value can be passed along as well.

	RemoteProperties are great for replicating data to all of
	the clients. Different data can also be set per client.

	See [RemoteProperty](https://sleitnick.github.io/RbxUtil/api/RemoteProperty)
	documentation for more info.

	```lua
	local MyService = Knit.CreateService {
		Name = "MyService",
		Client = {
			-- Create the property marker, which will turn into a
			-- RemoteProperty when Knit.Start() is called:
			MyProperty = Knit.CreateProperty("HelloWorld"),
		},
	}

	function MyService:KnitInit()
		-- Change the value of the property:
		self.Client.MyProperty:Set("HelloWorldAgain")
	end
	```
]=]
function KnitServer.CreateProperty(initialValue: any)
	return { PROPERTY_MARKER, initialValue }
end

--[=[
	@return Promise
	Starts Knit. Should only be called once.

	Optionally, `KnitOptions` can be passed in order to set
	Knit's custom configurations.

	:::caution
	Be sure that all services have been created _before_
	calling `Start`. Services cannot be added later.
	:::

	```lua
	Knit.Start():andThen(function()
		print("Knit started!")
	end):catch(warn)
	```
	
	Example of Knit started with options:
	```lua
	Knit.Start({
		Middleware = {
			Inbound = {
				function(player, args)
					print("Player is giving following args to server:", args)
					return true
				end
			},
		},
	}):andThen(function()
		print("Knit started!")
	end):catch(warn)
	```
]=]
function KnitServer.Start(options: KnitOptions?)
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
		selectedOptions.Security == false or type(selectedOptions.Security) == "table",
		"KnitOptions.Security must be a table or false"
	)
	assert(
		selectedOptions.Middleware == nil or type(selectedOptions.Middleware) == "table",
		"KnitOptions.Middleware must be a table"
	)
	assert(
		selectedOptions.OnServiceError == nil or type(selectedOptions.OnServiceError) == "function",
		"KnitOptions.OnServiceError must be a function"
	)
	assert(
		selectedOptions.OnServiceStateChanged == nil or type(selectedOptions.OnServiceStateChanged) == "function",
		"KnitOptions.OnServiceStateChanged must be a function"
	)

	local serviceOrder = GetServiceOrder()
	local serviceInitSucceeded = {}
	started = true
	table.freeze(services)

	return Promise.new(function(resolve)
		local knitMiddleware = if selectedOptions.Middleware ~= nil then selectedOptions.Middleware else {}

		-- Bind only explicitly declared remote methods, signals, and properties.
		for _, service in serviceOrder do
			local middleware = if service.Middleware ~= nil then service.Middleware else {}
			local inbound = if middleware.Inbound ~= nil then middleware.Inbound else knitMiddleware.Inbound
			local outbound = if middleware.Outbound ~= nil then middleware.Outbound else knitMiddleware.Outbound

			service.Middleware = nil

			for k, v in service.Client do
				if type(v) == "function" then
					local method = v
					local securityOptions = GetSecurityOptions(service)
					local requestGuard = KnitSecurity.CreateRequestGuard(securityOptions, service.Name, k)
					local remoteSecurityOptions = GetRemoteSecurityOptions(service, k)
					service.Client[k] = function(self, player, ...)
						if requestGuard and not requestGuard(player) then
							return nil
						end

						local packedArgs = table.pack(...)
						local requestTimeout = if type(remoteSecurityOptions) == "table"
							then remoteSecurityOptions.RequestTimeout or 0
							else 0
						local requestContext = KnitSecurity.CreateRequestContext(requestTimeout)
						local function invoke()
							local previousContext = KnitSecurity.SetCurrentRequestContext(requestContext)
							local results = table.pack(
								xpcall(method, debug.traceback, self, player, table.unpack(packedArgs, 1, packedArgs.n))
							)
							KnitSecurity.SetCurrentRequestContext(previousContext)
							KnitSecurity.ReleaseRequest(player, service.Name, k)
							return results
						end

						local results
						if requestTimeout > 0 then
							local completionEvent = Instance.new("BindableEvent")
							local eventReference = completionEvent
							local workerFinished = false
							local timedOut = false

							task.spawn(function()
								results = invoke()
								workerFinished = true
								if timedOut and not results[1] then
									warn(
										"[KnitSecurity] Timed-out remote method later failed: "
											.. service.Name
											.. "."
											.. k
											.. "\n"
											.. tostring(results[2])
									)
								end
								if eventReference then
									eventReference:Fire()
								end
							end)

							task.delay(requestTimeout, function()
								if not workerFinished then
									timedOut = true
									requestContext:_Cancel()
									if eventReference then
										eventReference:Fire()
										eventReference:Destroy()
										eventReference = nil
									end
									local callback = remoteSecurityOptions.OnTimeout
									if type(callback) == "function" then
										task.spawn(function()
											local ok, callbackError =
												pcall(callback, player, service.Name, k, requestTimeout)
											if not ok then
												warn("[KnitSecurity] OnTimeout callback failed:", callbackError)
											end
										end)
									end
								end
							end)

							if not workerFinished and not timedOut then
								completionEvent.Event:Wait()
							end
							if timedOut then
								warn(
									"[KnitSecurity] Remote method exceeded its response timeout: "
										.. service.Name
										.. "."
										.. k
								)
								return nil
							end
							completionEvent:Destroy()
							eventReference = nil
						else
							results = invoke()
						end

						if not results[1] then
							if
								type(remoteSecurityOptions) == "table"
								and remoteSecurityOptions.SanitizeErrors == false
							then
								error(results[2], 0)
							end
							warn(
								"[KnitSecurity] Remote method failed: "
									.. service.Name
									.. "."
									.. k
									.. "\n"
									.. tostring(results[2])
							)
							return nil
						end
						return table.unpack(results, 2, results.n)
					end
					service.KnitComm:WrapMethod(
						service.Client,
						k,
						GetInboundMiddleware(service, k, inbound),
						GetOutboundMiddleware(service, k, outbound)
					)
				elseif v == SIGNAL_MARKER then
					service.Client[k] = service.KnitComm:CreateSignal(
						k,
						false,
						GetInboundMiddleware(service, k, inbound),
						GetOutboundMiddleware(service, k, outbound)
					)
				elseif v == UNRELIABLE_SIGNAL_MARKER then
					service.Client[k] = service.KnitComm:CreateSignal(
						k,
						true,
						GetInboundMiddleware(service, k, inbound),
						GetOutboundMiddleware(service, k, outbound)
					)
				elseif type(v) == "table" and v[1] == PROPERTY_MARKER then
					service.Client[k] = service.KnitComm:CreateProperty(
						k,
						v[2],
						GetInboundMiddleware(service, k, inbound),
						GetOutboundMiddleware(service, k, outbound)
					)
				end
			end
		end

		-- Initialize independent services concurrently while respecting declared
		-- dependencies. Each failure is reported without rejecting other hooks.
		local initPromises = {}
		local allInitPromises = {}
		for _, service in serviceOrder do
			local dependencyPromises = {}
			for _, dependencyName in service.Dependencies or {} do
				table.insert(dependencyPromises, initPromises[dependencyName])
			end

			local initPromise = Promise.all(dependencyPromises):andThen(function()
				SetServiceState(service, "initializing")
				for _, dependencyName in service.Dependencies or {} do
					if serviceInitSucceeded[dependencyName] == false then
						serviceInitSucceeded[service.Name] = false
						SetServiceState(service, "blocked", "A service dependency failed to initialize")
						ReportServiceError("KnitInitSkipped", service, "A service dependency failed to initialize")
						return
					end
				end

				if type(service.KnitInit) == "function" then
					debug.setmemorycategory(service.Name)
					local ok, err = xpcall(function()
						service:KnitInit()
					end, debug.traceback)
					serviceInitSucceeded[service.Name] = ok
					if not ok then
						ReportServiceError("KnitInit", service, err)
						SetServiceState(service, "failed", err)
					else
						SetServiceState(service, "initialized")
					end
				else
					serviceInitSucceeded[service.Name] = true
					SetServiceState(service, "initialized")
				end
			end)
			initPromises[service.Name] = initPromise
			table.insert(allInitPromises, initPromise)
		end

		resolve(Promise.all(allInitPromises))
	end):andThen(function()
		-- Run start hooks independently so yielding or failing in one service
		-- cannot block unrelated services.
		for _, service in serviceOrder do
			if serviceInitSucceeded[service.Name] == false then
				if serviceStates[service.Name].State ~= "failed" then
					SetServiceState(service, "blocked", "Service initialization or a dependency failed")
				end
				ReportServiceError("KnitStartSkipped", service, "Service initialization or a dependency failed")
			elseif type(service.KnitStart) == "function" then
				SetServiceState(service, "starting")
				task.spawn(function()
					debug.setmemorycategory(service.Name)
					local ok, err = xpcall(function()
						service:KnitStart()
					end, debug.traceback)
					if not ok then
						ReportServiceError("KnitStart", service, err)
						SetServiceState(service, "failed", err)
					else
						SetServiceState(service, "started")
					end
				end)
			else
				SetServiceState(service, "started")
			end
		end

		startedComplete = true
		onStartedComplete:Fire()

		task.defer(function()
			onStartedComplete:Destroy()
		end)

		-- Expose service remotes to everyone:
		knitRepServiceFolder.Parent = script.Parent
	end)
end

--[=[
	@return Promise
	Returns a promise that is resolved once Knit has started. This is useful
	for any code that needs to tie into Knit services but is not the script
	that called `Start`.
	```lua
	Knit.OnStart():andThen(function()
		local MyService = Knit.Services.MyService
		MyService:DoSomething()
	end):catch(warn)
	```
]=]
function KnitServer.OnStart()
	if startedComplete then
		return Promise.resolve()
	else
		return Promise.fromEvent(onStartedComplete.Event)
	end
end

return KnitServer
