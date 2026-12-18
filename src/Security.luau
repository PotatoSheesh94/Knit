--[=[
	@class KnitSecurity
	Server-side validation and abuse protection for client-originated Knit remotes.
]=]

local Players = game:GetService("Players")

local Security = {}

local DEFAULTS = {
	Enabled = true,
	RequestsPerSecond = 30,
	Burst = 60,
	Cooldown = 0,
	RequestTimeout = 0,
	GlobalRequestsPerSecond = 0,
	GlobalBurst = 0,
	MaxRejectedRequests = 0,
	RejectedWindow = 10,
	MaxPayloadDepth = 12,
	MaxPayloadNodes = 1000,
	MaxStringLength = 16384,
	MaxPayloadBytes = 65536,
	MaxTableEntries = 200,
	MaxConcurrentRequests = 8,
	MaxQueuedRequests = 0,
	QueueTimeout = 5,
	SanitizeErrors = true,
	RequireAuthorization = false,
	-- Per-remote policy:
	-- Methods = {
	--   Purchase = {
	--     RequestsPerSecond = 2,
	--     Burst = 3,
	--     Validate = function(player, args) return true end,
	--     Authorize = function(player, args) return player:GetAttribute("CanPurchase") == true end,
	--   },
	-- }
	Methods = {},
	OnRejected = nil,
	AbuseEscalation = nil,
	OnEscalation = nil,
}

local buckets = {}
local globalBuckets = {}
local activeRequests = {}
local requestQueues = {}
local cooldowns = {}
local rejectedRequests = {}
local abuseStates = {}
local playerRemovingConnection

local function cleanupPlayer(player)
	buckets[player] = nil
	activeRequests[player] = nil
	local playerQueues = requestQueues[player]
	if playerQueues then
		for _, queue in playerQueues do
			for index = queue.head, queue.tail do
				local waiter = queue.items[index]
				if waiter and waiter.status == "queued" then
					waiter.status = "cancelled"
					waiter.event:Fire()
				end
			end
		end
	end
	requestQueues[player] = nil
	cooldowns[player] = nil
	rejectedRequests[player] = nil
	abuseStates[player] = nil
end

-- Exposed for deterministic regression tests; production cleanup is driven by
-- Players.PlayerRemoving.
Security._CleanupPlayer = cleanupPlayer

local function merge(base, override)
	local result = table.clone(base)
	if type(override) == "table" then
		for key, value in override do
			result[key] = value
		end
	end
	return result
end

local DEFAULT_ABUSE_REASONS = {
	rate_limited = true,
	global_rate_limited = true,
	concurrency_limit = true,
	queue_full = true,
}

local function reportEscalation(options, player, serviceName, remoteName, action, state, reason)
	warn(
		"[KnitSecurity] Abuse escalation:",
		action,
		player,
		serviceName .. "." .. remoteName,
		"score",
		state.score,
		"reason",
		reason
	)
	local callback = options.OnEscalation
	if type(callback) == "function" then
		local ok, err = pcall(callback, player, serviceName, remoteName, action, state.score, reason)
		if not ok then
			warn("[KnitSecurity] OnEscalation callback failed:", err)
		end
	end
end

local function recordAbuse(options, player, serviceName, remoteName, reason, now)
	local policy = options.AbuseEscalation
	if type(policy) ~= "table" then
		return
	end
	local countReasons = policy.CountReasons or DEFAULT_ABUSE_REASONS
	if countReasons[reason] ~= true then
		return
	end

	local playerStates = abuseStates[player]
	if not playerStates then
		playerStates = {}
		abuseStates[player] = playerStates
	end
	local key = serviceName .. "." .. remoteName
	local state = playerStates[key]
	if not state or now - state.windowStart >= policy.Window then
		state = {
			score = 0,
			windowStart = now,
			throttleUntil = 0,
			warned = false,
			throttled = false,
			kicked = false,
		}
		playerStates[key] = state
	end
	state.score += 1

	if policy.WarningThreshold > 0 and state.score >= policy.WarningThreshold and not state.warned then
		state.warned = true
		reportEscalation(options, player, serviceName, remoteName, "warning", state, reason)
	end
	if policy.ThrottleThreshold > 0 and state.score >= policy.ThrottleThreshold and not state.throttled then
		state.throttled = true
		state.throttleUntil = now + policy.ThrottleDuration
		if policy.ThrottleScope == "player" then
			playerStates.__PlayerThrottleUntil = math.max(playerStates.__PlayerThrottleUntil or 0, state.throttleUntil)
		end
		reportEscalation(options, player, serviceName, remoteName, "throttle", state, reason)
	end
	if policy.KickThreshold > 0 and state.score >= policy.KickThreshold and not state.kicked then
		state.kicked = true
		reportEscalation(options, player, serviceName, remoteName, "kick", state, reason)
		if policy.KickEnabled == true and type(player.Kick) == "function" then
			local ok, err = pcall(player.Kick, player, policy.KickMessage)
			if not ok then
				warn("[KnitSecurity] Failed to kick abusive player:", err)
			end
		end
	end
end

local function normalizeAbuseEscalation(options)
	local escalation = options.AbuseEscalation
	if escalation == nil then
		return
	end
	assert(type(escalation) == "table", "Security.AbuseEscalation must be a table")
	for _, name in { "WarningThreshold", "ThrottleThreshold", "KickThreshold" } do
		local value = escalation[name] or 0
		assert(
			type(value) == "number" and value >= 0 and value % 1 == 0,
			"Security.AbuseEscalation." .. name .. " must be a non-negative integer"
		)
	end
	local window = escalation.Window or 30
	local duration = escalation.ThrottleDuration or 5
	assert(
		type(window) == "number" and window > 0 and window < math.huge,
		"Security.AbuseEscalation.Window must be finite and positive"
	)
	assert(
		type(duration) == "number" and duration >= 0 and duration < math.huge,
		"Security.AbuseEscalation.ThrottleDuration must be finite and non-negative"
	)
	assert(
		escalation.KickEnabled == nil or type(escalation.KickEnabled) == "boolean",
		"Security.AbuseEscalation.KickEnabled must be a boolean"
	)
	assert(
		escalation.CountReasons == nil or type(escalation.CountReasons) == "table",
		"Security.AbuseEscalation.CountReasons must be a table"
	)
	assert(
		escalation.KickMessage == nil or type(escalation.KickMessage) == "string",
		"Security.AbuseEscalation.KickMessage must be a string"
	)
	assert(
		escalation.ThrottleScope == nil or escalation.ThrottleScope == "remote" or escalation.ThrottleScope == "player",
		"Security.AbuseEscalation.ThrottleScope must be 'remote' or 'player'"
	)
	options.AbuseEscalation = merge({
		WarningThreshold = 0,
		ThrottleThreshold = 0,
		KickThreshold = 0,
		Window = 30,
		ThrottleDuration = 5,
		ThrottleScope = "remote",
		KickEnabled = false,
		KickMessage = "Disconnected for repeated remote abuse.",
		CountReasons = DEFAULT_ABUSE_REASONS,
	}, escalation)
end

local function reject(options, player, serviceName, remoteName, reason)
	local now = os.clock()
	local maxRejected = options.MaxRejectedRequests
	if type(maxRejected) == "number" and maxRejected > 0 then
		local playerRejections = rejectedRequests[player]
		if not playerRejections then
			playerRejections = {}
			rejectedRequests[player] = playerRejections
		end
		local key = serviceName .. "." .. remoteName
		local state = playerRejections[key]
		if not state or now - state.windowStart >= options.RejectedWindow then
			state = { count = 0, windowStart = now }
			playerRejections[key] = state
		end
		state.count += 1
		if state.count == maxRejected then
			local abuseCallback = options.OnAbuse
			if type(abuseCallback) == "function" then
				local ok, err = pcall(abuseCallback, player, serviceName, remoteName, state.count)
				if not ok then
					warn("[KnitSecurity] OnAbuse callback failed:", err)
				end
			end
		end
	end

	recordAbuse(options, player, serviceName, remoteName, reason, now)

	local callback = options.OnRejected
	if type(callback) == "function" then
		local ok, err = pcall(callback, player, serviceName, remoteName, reason)
		if not ok then
			warn("[KnitSecurity] OnRejected callback failed:", err)
		end
	end
	return false
end

local ROBLOX_VALUE_TYPES = {
	Vector2 = true,
	Vector3 = true,
	Vector2int16 = true,
	Vector3int16 = true,
	CFrame = true,
	Color3 = true,
	BrickColor = true,
	UDim = true,
	UDim2 = true,
	Rect = true,
	Ray = true,
	Region3 = true,
	Region3int16 = true,
	NumberRange = true,
	NumberSequence = true,
	ColorSequence = true,
	PhysicalProperties = true,
	EnumItem = true,
	DateTime = true,
	Font = true,
	Axes = true,
	Faces = true,
}

local function validateValue(value, limits, state, depth)
	state.nodes += 1
	if state.nodes > limits.MaxPayloadNodes then
		return false, "payload_node_limit"
	end
	if depth > limits.MaxPayloadDepth then
		return false, "payload_depth_limit"
	end

	local valueType = typeof(value)
	if valueType == "nil" or valueType == "boolean" or valueType == "number" then
		if valueType == "number" and (value ~= value or value == math.huge or value == -math.huge) then
			return false, "non_finite_number"
		end
		return true
	elseif valueType == "string" then
		if #value > limits.MaxStringLength then
			return false, "string_too_large"
		end
		state.bytes += #value
		return state.bytes <= limits.MaxPayloadBytes, "payload_too_large"
	elseif valueType == "buffer" then
		state.bytes += buffer.len(value)
		return state.bytes <= limits.MaxPayloadBytes, "payload_too_large"
	elseif valueType == "Instance" then
		return true
	elseif valueType ~= "table" then
		-- Roblox datatypes (Vector3, CFrame, Color3, EnumItem, etc.) are
		-- accepted; executable/runtime values are rejected.
		return ROBLOX_VALUE_TYPES[valueType] == true, "unsupported_value_type"
	end

	if state.seen[value] then
		return false, "cyclic_table"
	end
	state.seen[value] = true

	local entries = 0
	for key, child in value do
		entries += 1
		if entries > limits.MaxTableEntries then
			state.seen[value] = nil
			return false, "table_entry_limit"
		end
		local keyType = typeof(key)
		if keyType ~= "string" and keyType ~= "number" then
			state.seen[value] = nil
			return false, "invalid_table_key"
		end
		if keyType == "string" then
			if #key > limits.MaxStringLength then
				state.seen[value] = nil
				return false, "table_key_too_large"
			end
			state.bytes += #key
			if state.bytes > limits.MaxPayloadBytes then
				state.seen[value] = nil
				return false, "payload_too_large"
			end
		elseif key ~= key or key == math.huge or key == -math.huge then
			state.seen[value] = nil
			return false, "invalid_table_key"
		end
		local ok, reason = validateValue(child, limits, state, depth + 1)
		if not ok then
			state.seen[value] = nil
			return false, reason
		end
	end

	state.seen[value] = nil
	return true
end

local function validateArguments(args, limits)
	local ok, reason = validateValue(args, limits, {
		nodes = 0,
		bytes = 0,
		seen = {},
	}, 0)
	return ok, reason
end

local function schemaTypeMatches(value, expectedType)
	if expectedType == "integer" then
		return type(value) == "number" and value % 1 == 0
	end
	if expectedType == "number" then
		return type(value) == "number" and value == value and value > -math.huge and value < math.huge
	end
	if expectedType == "nil" then
		return value == nil
	end
	return typeof(value) == expectedType
end

local function validateSchemaValue(value, descriptor, depth)
	if depth > DEFAULTS.MaxPayloadDepth then
		return false, "schema_depth_limit"
	end
	if type(descriptor) == "string" then
		return schemaTypeMatches(value, descriptor), "schema_type_mismatch"
	end
	if type(descriptor) ~= "table" or type(descriptor.Type) ~= "string" then
		return false, "invalid_schema"
	end
	if value == nil then
		return descriptor.Optional == true, if descriptor.Optional == true then nil else "schema_required_value_missing"
	end
	if not schemaTypeMatches(value, descriptor.Type) then
		return false, "schema_type_mismatch"
	end

	if type(value) == "number" then
		if descriptor.Min ~= nil and value < descriptor.Min then
			return false, "schema_number_below_minimum"
		end
		if descriptor.Max ~= nil and value > descriptor.Max then
			return false, "schema_number_above_maximum"
		end
	end
	if type(value) == "string" then
		if descriptor.MinLength ~= nil and #value < descriptor.MinLength then
			return false, "schema_string_too_short"
		end
		if descriptor.MaxLength ~= nil and #value > descriptor.MaxLength then
			return false, "schema_string_too_long"
		end
	end
	if type(value) == "table" then
		local fields = descriptor.Fields
		if fields ~= nil then
			if type(fields) ~= "table" then
				return false, "invalid_schema"
			end
			for key, fieldDescriptor in fields do
				local valid, reason = validateSchemaValue(value[key], fieldDescriptor, depth + 1)
				if not valid then
					return false, reason
				end
			end
			if descriptor.AllowUnknownFields ~= true then
				for key in value do
					if fields[key] == nil then
						return false, "schema_unknown_field"
					end
				end
			end
		end
		if descriptor.Element ~= nil then
			local count = 0
			local maxIndex = 0
			for key, item in value do
				if type(key) ~= "number" or key % 1 ~= 0 or key < 1 then
					return false, "schema_array_key_invalid"
				end
				count += 1
				maxIndex = math.max(maxIndex, key)
				local valid, reason = validateSchemaValue(item, descriptor.Element, depth + 1)
				if not valid then
					return false, reason
				end
			end
			if maxIndex ~= count then
				return false, "schema_array_not_dense"
			end
			if descriptor.MinItems ~= nil and count < descriptor.MinItems then
				return false, "schema_array_too_short"
			end
			if descriptor.MaxItems ~= nil and count > descriptor.MaxItems then
				return false, "schema_array_too_large"
			end
		end
	end
	return true
end

local function validateSchema(args, schema)
	if schema == nil then
		return true
	end
	if type(schema) ~= "table" then
		return false, "invalid_schema"
	end
	local expectedCount = #schema
	for key in schema do
		if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > expectedCount then
			return false, "invalid_schema"
		end
	end
	local actualCount = args.n or #args
	if actualCount > expectedCount then
		return false, "schema_too_many_arguments"
	end
	for index = 1, expectedCount do
		local descriptor = schema[index]
		if descriptor == nil then
			return false, "invalid_schema"
		end
		local valid, reason = validateSchemaValue(args[index], descriptor, 0)
		if not valid then
			return false, reason
		end
	end
	return true
end

-- Validate values returned by a client-callable RemoteFunction. This is
-- opt-in because applications may intentionally return custom Roblox values.
function Security.ValidateResponse(config, player, serviceName, remoteName, results)
	if config == false or type(config) ~= "table" or config.Enabled == false then
		return true
	end

	local validator = config.ValidateResponse
	if validator == nil then
		return true
	end

	local reason = nil
	if type(validator) ~= "function" then
		reason = "invalid_response_validator"
	else
		local limits = {
			MaxPayloadDepth = config.MaxPayloadDepth or DEFAULTS.MaxPayloadDepth,
			MaxPayloadNodes = config.MaxPayloadNodes or DEFAULTS.MaxPayloadNodes,
			MaxStringLength = config.MaxStringLength or DEFAULTS.MaxStringLength,
			MaxPayloadBytes = config.MaxPayloadBytes or DEFAULTS.MaxPayloadBytes,
			MaxTableEntries = config.MaxTableEntries or DEFAULTS.MaxTableEntries,
		}
		local valid, validationReason = validateArguments(results, limits)
		if not valid then
			reason = validationReason
		else
			local ok, accepted = pcall(validator, player, results)
			if not ok or accepted ~= true then
				reason = "response_validation_failed"
			end
		end
	end

	if reason then
		warn("[KnitSecurity] Rejected response from " .. serviceName .. "." .. remoteName .. ": " .. reason)
		local callback = config.OnResponseRejected
		if type(callback) == "function" then
			local ok, err = pcall(callback, player, serviceName, remoteName, reason)
			if not ok then
				warn("[KnitSecurity] OnResponseRejected callback failed:", err)
			end
		end
		return false
	end

	return true
end

local currentRequestContexts = {}

function Security.CreateOutboundMiddleware(config, serviceName, remoteName)
	if config == false or type(config) ~= "table" or config.Enabled == false then
		return nil
	end
	if config.ValidateResponse == nil then
		return nil
	end

	return function(player, args)
		if type(args) ~= "table" then
			return false
		end
		return Security.ValidateResponse(config, player, serviceName, remoteName, args)
	end
end

function Security.CreateRequestContext(timeoutSeconds)
	local deadline = if timeoutSeconds and timeoutSeconds > 0 then os.clock() + timeoutSeconds else nil
	local cancelled = false
	local context = {}

	function context:IsCancelled()
		return cancelled
	end

	function context:GetRemainingTime()
		if not deadline then
			return nil
		end
		return math.max(0, deadline - os.clock())
	end

	function context:_Cancel()
		cancelled = true
	end

	return context
end

function Security.SetCurrentRequestContext(context)
	local thread = coroutine.running()
	local previous = currentRequestContexts[thread]
	currentRequestContexts[thread] = context
	return previous
end

function Security.GetCurrentRequestContext()
	return currentRequestContexts[coroutine.running()]
end

local function allowRequest(player, key, now, rate, burst)
	local playerBuckets = buckets[player]
	if not playerBuckets then
		playerBuckets = {}
		buckets[player] = playerBuckets
	end

	local bucket = playerBuckets[key]
	if not bucket then
		bucket = { tokens = burst, updatedAt = now }
		playerBuckets[key] = bucket
	end

	local elapsed = math.max(0, now - bucket.updatedAt)
	bucket.tokens = math.min(burst, bucket.tokens + elapsed * rate)
	bucket.updatedAt = now
	if bucket.tokens < 1 then
		return false
	end
	bucket.tokens -= 1
	return true
end

function Security.CreateInboundMiddleware(config, serviceName, remoteName)
	if config == false then
		return nil
	end
	assert(config == nil or type(config) == "table", "Knit Security options must be a table or false")
	local options = merge(DEFAULTS, config)
	assert(type(options.Enabled) == "boolean", "Security.Enabled must be a boolean")
	assert(type(options.SanitizeErrors) == "boolean", "Security.SanitizeErrors must be a boolean")
	assert(type(options.RequireAuthorization) == "boolean", "Security.RequireAuthorization must be a boolean")
	if options.Enabled == false then
		return nil
	end

	assert(type(options.Methods) == "table", "Security.Methods must be a table")
	local methodOptions = options.Methods[remoteName]
	assert(
		methodOptions == nil or type(methodOptions) == "table",
		"Security.Methods." .. remoteName .. " must be a table"
	)
	if type(methodOptions) == "table" then
		options = merge(options, methodOptions)
	end

	assert(options.Validate == nil or type(options.Validate) == "function", "Security.Validate must be a function")
	assert(
		options.Schema == nil or type(options.Schema) == "table",
		"Security.Schema must be an array of argument descriptors"
	)
	assert(options.Authorize == nil or type(options.Authorize) == "function", "Security.Authorize must be a function")
	assert(
		options.OnRejected == nil or type(options.OnRejected) == "function",
		"Security.OnRejected must be a function"
	)
	assert(options.OnAbuse == nil or type(options.OnAbuse) == "function", "Security.OnAbuse must be a function")
	assert(
		options.OnEscalation == nil or type(options.OnEscalation) == "function",
		"Security.OnEscalation must be a function"
	)
	assert(options.OnTimeout == nil or type(options.OnTimeout) == "function", "Security.OnTimeout must be a function")
	normalizeAbuseEscalation(options)

	local rate = options.RequestsPerSecond
	local burst = options.Burst
	local cooldown = options.Cooldown
	local requestTimeout = options.RequestTimeout
	local globalRate = options.GlobalRequestsPerSecond
	local globalBurst = options.GlobalBurst
	local limits = {
		MaxPayloadDepth = options.MaxPayloadDepth,
		MaxPayloadNodes = options.MaxPayloadNodes,
		MaxStringLength = options.MaxStringLength,
		MaxPayloadBytes = options.MaxPayloadBytes,
		MaxTableEntries = options.MaxTableEntries,
	}

	assert(
		type(rate) == "number" and rate > 0 and rate < math.huge,
		"Security.RequestsPerSecond must be finite and positive"
	)
	assert(type(burst) == "number" and burst >= 1 and burst < math.huge, "Security.Burst must be finite and at least 1")
	assert(
		type(cooldown) == "number" and cooldown >= 0 and cooldown < math.huge,
		"Security.Cooldown must be finite and non-negative"
	)
	assert(
		type(requestTimeout) == "number" and requestTimeout >= 0 and requestTimeout < math.huge,
		"Security.RequestTimeout must be finite and non-negative"
	)
	assert(
		type(globalRate) == "number" and globalRate >= 0 and globalRate < math.huge,
		"Security.GlobalRequestsPerSecond must be finite and non-negative"
	)
	assert(
		type(globalBurst) == "number" and globalBurst >= 0 and globalBurst < math.huge,
		"Security.GlobalBurst must be finite and non-negative"
	)
	assert(
		(globalRate == 0 and globalBurst == 0) or (globalRate > 0 and globalBurst >= 1),
		"Security.GlobalRequestsPerSecond and GlobalBurst must both be enabled together"
	)
	assert(
		type(options.MaxRejectedRequests) == "number"
			and options.MaxRejectedRequests >= 0
			and options.MaxRejectedRequests % 1 == 0,
		"Security.MaxRejectedRequests must be a non-negative integer"
	)
	assert(
		type(options.RejectedWindow) == "number" and options.RejectedWindow > 0 and options.RejectedWindow < math.huge,
		"Security.RejectedWindow must be finite and positive"
	)
	for name, value in limits do
		assert(
			type(value) == "number" and value >= 1 and value % 1 == 0,
			"Security." .. name .. " must be a positive integer"
		)
	end
	if not playerRemovingConnection then
		playerRemovingConnection = Players.PlayerRemoving:Connect(cleanupPlayer)
	end

	return function(player, args)
		local playerStates = abuseStates[player]
		local abuseState = playerStates and playerStates[serviceName .. "." .. remoteName]
		local now = os.clock()
		local playerThrottleUntil = playerStates and playerStates.__PlayerThrottleUntil or 0
		if (abuseState and now < abuseState.throttleUntil) or now < playerThrottleUntil then
			return reject(options, player, serviceName, remoteName, "temporarily_throttled")
		end

		if type(args) ~= "table" then
			return reject(options, player, serviceName, remoteName, "invalid_arguments")
		end

		local key = serviceName .. "." .. remoteName
		if cooldown > 0 then
			local playerCooldowns = cooldowns[player]
			if not playerCooldowns then
				playerCooldowns = {}
				cooldowns[player] = playerCooldowns
			end
			local previous = playerCooldowns[key]
			if previous and now - previous < cooldown then
				return reject(options, player, serviceName, remoteName, "cooldown")
			end
		end

		if not allowRequest(player, key, now, rate, burst) then
			return reject(options, player, serviceName, remoteName, "rate_limited")
		end
		if globalRate > 0 and globalBurst > 0 then
			local bucket = globalBuckets[key]
			if not bucket then
				bucket = { tokens = globalBurst, updatedAt = now }
				globalBuckets[key] = bucket
			end
			local elapsed = math.max(0, now - bucket.updatedAt)
			bucket.tokens = math.min(globalBurst, bucket.tokens + elapsed * globalRate)
			bucket.updatedAt = now
			if bucket.tokens < 1 then
				return reject(options, player, serviceName, remoteName, "global_rate_limited")
			end
			bucket.tokens -= 1
		end

		local valid, reason = validateArguments(args, limits)
		if not valid then
			return reject(options, player, serviceName, remoteName, reason)
		end

		local schemaValid, schemaReason = validateSchema(args, options.Schema)
		if not schemaValid then
			return reject(options, player, serviceName, remoteName, schemaReason)
		end

		local validator = options.Validate
		if type(validator) == "function" then
			local ok, accepted = pcall(validator, player, args)
			if not ok or accepted ~= true then
				return reject(options, player, serviceName, remoteName, "validation_failed")
			end
		end

		local authorize = options.Authorize
		if type(authorize) == "function" then
			local ok, authorized = pcall(authorize, player, args)
			if not ok or authorized ~= true then
				return reject(options, player, serviceName, remoteName, "unauthorized")
			end
		elseif options.RequireAuthorization == true then
			return reject(options, player, serviceName, remoteName, "authorization_policy_missing")
		end

		if cooldown > 0 then
			local playerCooldowns = cooldowns[player]
			if not playerCooldowns then
				playerCooldowns = {}
				cooldowns[player] = playerCooldowns
			end
			playerCooldowns[key] = now
		end
		return true
	end
end

function Security.CreateRequestGuard(config, serviceName, remoteName)
	if config == false then
		return nil
	end
	local options = merge(DEFAULTS, config)
	if options.Enabled == false then
		return nil
	end
	assert(type(options.Methods) == "table", "Security.Methods must be a table")
	local methodOptions = options.Methods[remoteName]
	assert(
		methodOptions == nil or type(methodOptions) == "table",
		"Security.Methods." .. remoteName .. " must be a table"
	)
	if type(methodOptions) == "table" then
		options = merge(options, methodOptions)
	end
	normalizeAbuseEscalation(options)
	local maxConcurrent = options.MaxConcurrentRequests
	local maxQueued = options.MaxQueuedRequests
	local queueTimeout = options.QueueTimeout
	assert(
		type(maxConcurrent) == "number" and maxConcurrent >= 1 and maxConcurrent % 1 == 0,
		"Security.MaxConcurrentRequests must be a positive integer"
	)
	assert(
		type(maxQueued) == "number" and maxQueued >= 0 and maxQueued % 1 == 0,
		"Security.MaxQueuedRequests must be a non-negative integer"
	)
	assert(
		type(queueTimeout) == "number" and queueTimeout > 0 and queueTimeout < math.huge,
		"Security.QueueTimeout must be finite and positive"
	)

	return function(player)
		local playerRequests = activeRequests[player]
		if not playerRequests then
			playerRequests = {}
			activeRequests[player] = playerRequests
		end
		local key = serviceName .. "." .. remoteName
		local active = playerRequests[key] or 0
		local playerQueues = requestQueues[player]
		local queue = playerQueues and playerQueues[key]
		if active >= maxConcurrent or (queue ~= nil and queue.count > 0) then
			if maxQueued == 0 then
				return reject(options, player, serviceName, remoteName, "concurrency_limit")
			end
			if not playerQueues then
				playerQueues = {}
				requestQueues[player] = playerQueues
			end
			if not queue then
				queue = { items = {}, head = 1, tail = 0, count = 0 }
				playerQueues[key] = queue
			end
			if queue.count >= maxQueued then
				return reject(options, player, serviceName, remoteName, "queue_full")
			end

			local waiter = {
				event = Instance.new("BindableEvent"),
				status = "queued",
			}
			queue.tail += 1
			queue.items[queue.tail] = waiter
			queue.count += 1

			task.delay(queueTimeout, function()
				if waiter.status == "queued" then
					waiter.status = "timed_out"
					queue.count -= 1
					waiter.event:Fire()
					if queue.count == 0 and playerQueues[key] == queue then
						queue.items = {}
						queue.head = 1
						queue.tail = 0
						playerQueues[key] = nil
					end
				end
			end)

			waiter.event.Event:Wait()
			waiter.event:Destroy()
			if waiter.status == "granted" then
				return true
			elseif waiter.status == "cancelled" then
				return false
			end
			return reject(options, player, serviceName, remoteName, "queue_timeout")
		end

		playerRequests[key] = active + 1
		return true
	end
end

function Security.ReleaseRequest(player, serviceName, remoteName)
	local playerRequests = activeRequests[player]
	if not playerRequests then
		return
	end
	local key = serviceName .. "." .. remoteName
	local playerQueues = requestQueues[player]
	local queue = playerQueues and playerQueues[key]
	if queue then
		while queue.head <= queue.tail do
			local waiter = queue.items[queue.head]
			queue.items[queue.head] = nil
			queue.head += 1
			if waiter and waiter.status == "queued" then
				waiter.status = "granted"
				queue.count -= 1
				waiter.event:Fire()
				return
			end
		end
		if queue.count == 0 then
			playerQueues[key] = nil
		end
	end

	local active = playerRequests[key]
	if active then
		if active <= 1 then
			playerRequests[key] = nil
		else
			playerRequests[key] = active - 1
		end
	end
end

return Security
