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
	MaxPayloadDepth = 12,
	MaxPayloadNodes = 1000,
	MaxStringLength = 16384,
	MaxPayloadBytes = 65536,
	MaxTableEntries = 200,
	MaxConcurrentRequests = 8,
	SanitizeErrors = true,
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
}

local buckets = {}
local activeRequests = {}
local playerRemovingConnection

local function merge(base, override)
	local result = table.clone(base)
	if type(override) == "table" then
		for key, value in override do
			result[key] = value
		end
	end
	return result
end

local function reject(options, player, serviceName, remoteName, reason)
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
	assert(options.Authorize == nil or type(options.Authorize) == "function", "Security.Authorize must be a function")
	assert(
		options.OnRejected == nil or type(options.OnRejected) == "function",
		"Security.OnRejected must be a function"
	)

	local rate = options.RequestsPerSecond
	local burst = options.Burst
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
	assert(
		type(burst) == "number" and burst >= 1 and burst < math.huge,
		"Security.Burst must be finite and at least 1"
	)
	for name, value in limits do
		assert(
			type(value) == "number" and value >= 1 and value % 1 == 0,
			"Security." .. name .. " must be a positive integer"
		)
	end
	if not playerRemovingConnection then
		playerRemovingConnection = Players.PlayerRemoving:Connect(function(player)
			buckets[player] = nil
			activeRequests[player] = nil
		end)
	end

	return function(player, args)
		if type(args) ~= "table" then
			return reject(options, player, serviceName, remoteName, "invalid_arguments")
		end

		if not allowRequest(player, serviceName .. "." .. remoteName, os.clock(), rate, burst) then
			return reject(options, player, serviceName, remoteName, "rate_limited")
		end

		local valid, reason = validateArguments(args, limits)
		if not valid then
			return reject(options, player, serviceName, remoteName, reason)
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
	local maxConcurrent = options.MaxConcurrentRequests
	assert(
		type(maxConcurrent) == "number" and maxConcurrent >= 1 and maxConcurrent % 1 == 0,
		"Security.MaxConcurrentRequests must be a positive integer"
	)

	return function(player)
		local playerRequests = activeRequests[player]
		if not playerRequests then
			playerRequests = {}
			activeRequests[player] = playerRequests
		end
		local key = serviceName .. "." .. remoteName
		local active = playerRequests[key] or 0
		if active >= maxConcurrent then
			return reject(options, player, serviceName, remoteName, "concurrency_limit")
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
