-- Security middleware regression tests. Run with the Knit test place.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Security = require(ReplicatedStorage.Test.src.Security)

local player = {}

local function create(config, serviceName, remoteName)
	return Security.CreateInboundMiddleware(config, serviceName, remoteName)
end

-- Valid payloads pass.
assert(create({}, "SecurityTest", "Valid")(player, table.pack("hello", 42, { enabled = true })) == true)

-- Oversized strings and deeply nested/oversized tables are rejected.
assert(create({ MaxStringLength = 8 }, "SecurityTest", "LongString")(player, table.pack(string.rep("x", 9))) == false)
assert(create({ MaxPayloadBytes = 8 }, "SecurityTest", "PayloadBytes")(player, table.pack("12345", "67890")) == false)
assert(create({ MaxPayloadDepth = 2 }, "SecurityTest", "Deep")(player, table.pack({ { { value = true } } })) == false)
assert(
	create({ MaxTableEntries = 2 }, "SecurityTest", "ManyEntries")(player, table.pack({ a = 1, b = 2, c = 3 })) == false
)

-- Cyclic and non-finite payloads are rejected.
local cyclic = {}
cyclic.self = cyclic
assert(create({}, "SecurityTest", "Cycle")(player, table.pack(cyclic)) == false)
assert(create({}, "SecurityTest", "Infinity")(player, table.pack(math.huge)) == false)

-- Method-specific validation and authorization are enforced.
assert(create({
	Methods = {
		Restricted = {
			Validate = function(_, args)
				return type(args[1]) == "number"
			end,
			Authorize = function()
				return false
			end,
		},
	},
}, "SecurityTest", "Restricted")(player, table.pack(123)) == false)

assert(create({
	Methods = {
		Invalid = {
			Validate = function()
				return false
			end,
		},
	},
}, "SecurityTest", "Invalid")(player, table.pack("no")) == false)

-- Token bucket permits the initial burst and rejects immediate excess.
local rateLimited = create({
	RequestsPerSecond = 0.001,
	Burst = 1,
}, "SecurityTest", "RateLimited")
assert(rateLimited(player, table.pack("first")) == true)
assert(rateLimited(player, table.pack("second")) == false)

-- Concurrent method calls are bounded and slots are released.
local guard = Security.CreateRequestGuard({
	MaxConcurrentRequests = 1,
}, "SecurityTest", "Concurrent")
assert(guard(player) == true)
assert(guard(player) == false)
Security.ReleaseRequest(player, "SecurityTest", "Concurrent")
assert(guard(player) == true)
Security.ReleaseRequest(player, "SecurityTest", "Concurrent")

-- Bounded queues preserve FIFO order and reject overflow explicitly.
local queuePlayer = {}
local queueRejectedReason = nil
local queueGuard = Security.CreateRequestGuard({
	MaxConcurrentRequests = 1,
	MaxQueuedRequests = 2,
	QueueTimeout = 1,
	OnRejected = function(_, _, _, reason)
		queueRejectedReason = reason
	end,
}, "SecurityTest", "Queued")
assert(queueGuard(queuePlayer) == true)
local firstQueuedStarted = false
local firstQueuedResult = nil
task.spawn(function()
	firstQueuedStarted = true
	firstQueuedResult = queueGuard(queuePlayer)
end)
repeat
	task.wait()
until firstQueuedStarted
task.wait()
local secondQueuedStarted = false
local secondQueuedResult = nil
task.spawn(function()
	secondQueuedStarted = true
	secondQueuedResult = queueGuard(queuePlayer)
end)
repeat
	task.wait()
until secondQueuedStarted
task.wait()
local overflowGuard = Security.CreateRequestGuard({
	MaxConcurrentRequests = 1,
	MaxQueuedRequests = 2,
	QueueTimeout = 1,
	OnRejected = function(_, _, _, reason)
		queueRejectedReason = reason
	end,
}, "SecurityTest", "Queued")
assert(overflowGuard(queuePlayer) == false)
assert(queueRejectedReason == "queue_full", "Requests beyond the bounded queue must be rejected")
Security.ReleaseRequest(queuePlayer, "SecurityTest", "Queued")
repeat
	task.wait()
until firstQueuedResult ~= nil
assert(firstQueuedResult == true, "The first queued request should receive the released slot")
Security.ReleaseRequest(queuePlayer, "SecurityTest", "Queued")
repeat
	task.wait()
until secondQueuedResult ~= nil
assert(secondQueuedResult == true, "The second queued request should receive the next slot in FIFO order")
Security.ReleaseRequest(queuePlayer, "SecurityTest", "Queued")
Security._CleanupPlayer(queuePlayer)

-- Queued requests time out and do not consume concurrency slots.
local timeoutPlayer = {}
local timeoutReason = nil
local timeoutGuard = Security.CreateRequestGuard({
	MaxConcurrentRequests = 1,
	MaxQueuedRequests = 1,
	QueueTimeout = 0.05,
	OnRejected = function(_, _, _, reason)
		timeoutReason = reason
	end,
}, "SecurityTest", "QueueTimeout")
assert(timeoutGuard(timeoutPlayer) == true)
local timeoutQueuedStarted = false
local timeoutQueuedResult = nil
task.spawn(function()
	timeoutQueuedStarted = true
	timeoutQueuedResult = timeoutGuard(timeoutPlayer)
end)
repeat
	task.wait()
until timeoutQueuedStarted
task.wait()
repeat
	task.wait()
until timeoutQueuedResult ~= nil
assert(timeoutQueuedResult == false)
assert(timeoutReason == "queue_timeout", "Expired queue entries should be rejected with queue_timeout")
Security.ReleaseRequest(timeoutPlayer, "SecurityTest", "QueueTimeout")
Security._CleanupPlayer(timeoutPlayer)

-- Player removal wakes queued requests without waiting for their timeout.
local removedPlayer = {}
local removedQueuedStarted = false
local removedQueuedResult = nil
local removedGuard = Security.CreateRequestGuard({
	MaxConcurrentRequests = 1,
	MaxQueuedRequests = 1,
	QueueTimeout = 5,
}, "SecurityTest", "QueuePlayerRemoval")
assert(removedGuard(removedPlayer) == true)
task.spawn(function()
	removedQueuedStarted = true
	removedQueuedResult = removedGuard(removedPlayer)
end)
repeat
	task.wait()
until removedQueuedStarted
task.wait()
Security._CleanupPlayer(removedPlayer)
repeat
	task.wait()
until removedQueuedResult ~= nil
assert(removedQueuedResult == false, "Player cleanup should cancel queued waiters")

-- Response validation rejects oversized or policy-disallowed server results.
local responseRejected = false
local responsePolicy = {
	ValidateResponse = function(_, results)
		return type(results[1]) == "table" and results[1].Public == true
	end,
	OnResponseRejected = function(rejectedPlayer, serviceName, remoteName, reason)
		responseRejected = rejectedPlayer == player
			and serviceName == "SecurityTest"
			and remoteName == "Response"
			and reason == "response_validation_failed"
	end,
}
assert(Security.ValidateResponse(responsePolicy, player, "SecurityTest", "Response", table.pack({ Public = true })) == true)
assert(Security.ValidateResponse(responsePolicy, player, "SecurityTest", "Response", table.pack({ Private = true })) == false)
assert(responseRejected)
assert(Security.ValidateResponse({ ValidateResponse = function() return true end, MaxStringLength = 4 }, player, "SecurityTest", "BoundedResponse", table.pack("oversized")) == false)

-- The outbound middleware factory enforces the same response policy on remote payloads.
local outboundPolicy = Security.CreateOutboundMiddleware(responsePolicy, "SecurityTest", "OutboundResponse")
assert(outboundPolicy ~= nil)
assert(outboundPolicy(player, table.pack({ Public = true })) == true)
responseRejected = false
assert(outboundPolicy(player, table.pack({ Private = true })) == false)
assert(responseRejected, "Outbound middleware should report rejected responses")
assert(
	Security.CreateOutboundMiddleware({ Enabled = false, ValidateResponse = function() return false end }, "SecurityTest", "DisabledResponse")
		== nil,
	"Disabled security should not create outbound middleware"
)

-- Explicit opt-out is supported.
assert(create(false, "SecurityTest", "Disabled") == nil)

-- Dedicated cooldown rejects otherwise-valid requests inside the cooldown window.
local cooled = create({
	RequestsPerSecond = 100,
	Burst = 10,
	Cooldown = 60,
}, "SecurityTest", "Cooldown")
assert(cooled(player, table.pack("first")) == true)
assert(cooled(player, table.pack("second")) == false)

-- A server-wide budget is shared across players for the same remote.
local secondPlayer = {}
local globalLimited = create({
	RequestsPerSecond = 100,
	Burst = 10,
	GlobalRequestsPerSecond = 0.001,
	GlobalBurst = 1,
}, "SecurityTest", "GlobalLimit")
assert(globalLimited(player, table.pack("first")) == true)
assert(globalLimited(secondPlayer, table.pack("second")) == false)

-- Repeated rejection telemetry fires at the configured threshold.
local abuseDetected = false
local abuseLimited = create({
	MaxRejectedRequests = 1,
	OnAbuse = function(rejectedPlayer, serviceName, remoteName, count)
		abuseDetected = rejectedPlayer == player and serviceName == "SecurityTest" and remoteName == "Abuse" and count == 1
	end,
	Methods = {
		Abuse = {
			Validate = function()
				return false
			end,
		},
	},
}, "SecurityTest", "Abuse")
assert(abuseLimited(player, table.pack("bad")) == false)
assert(abuseDetected)


-- RequireAuthorization fails closed when no per-remote policy is supplied.
local requireAuthorization = create({
	RequireAuthorization = true,
}, "SecurityTest", "MissingAuthorization")
assert(requireAuthorization(player, table.pack("request")) == false)




-- Rejection telemetry is isolated per player and remote endpoint.
local rejectionTelemetryCount = 0
local telemetryPlayer = {}
local function makeTelemetryRemote(remoteName)
	return create({
		MaxRejectedRequests = 1,
		Validate = function()
			return false
		end,
		OnAbuse = function()
			rejectionTelemetryCount += 1
		end,
	}, "SecurityTelemetry", remoteName)
end
assert(makeTelemetryRemote("RemoteOne")(telemetryPlayer, table.pack("invalid")) == false)
assert(makeTelemetryRemote("RemoteTwo")(telemetryPlayer, table.pack("invalid")) == false)
assert(rejectionTelemetryCount == 2, "Each remote should maintain its own rejection threshold")
Security._CleanupPlayer(telemetryPlayer)

-- Player cleanup resets per-player rate, cooldown, rejection, and concurrency state.
local cleanupRate = create({
	RequestsPerSecond = 0.001,
	Burst = 1,
}, "SecurityTest", "PlayerCleanup")
assert(cleanupRate(player, table.pack("first")) == true)
assert(cleanupRate(player, table.pack("second")) == false)
local cleanupGuard = Security.CreateRequestGuard({
	MaxConcurrentRequests = 1,
}, "SecurityTest", "PlayerCleanup")
assert(cleanupGuard(player) == true)
Security._CleanupPlayer(player)
assert(cleanupRate(player, table.pack("after_cleanup")) == true)
assert(cleanupGuard(player) == true)
Security.ReleaseRequest(player, "SecurityTest", "PlayerCleanup")

local cleanupCooldown = create({
	Cooldown = 60,
}, "SecurityTest", "PlayerCooldownCleanup")
assert(cleanupCooldown(player, table.pack("first")) == true)
assert(cleanupCooldown(player, table.pack("second")) == false)

local abuseCallbacks = 0
local cleanupRejections = create({
	MaxRejectedRequests = 1,
	OnAbuse = function()
		abuseCallbacks += 1
	end,
	Methods = {
		PlayerCleanupRejected = {
			Validate = function()
				return false
			end,
		},
	},
}, "SecurityTest", "PlayerCleanupRejected")
assert(cleanupRejections(player, table.pack("bad")) == false)
Security._CleanupPlayer(player)
assert(cleanupCooldown(player, table.pack("after_cleanup")) == true)
assert(cleanupRejections(player, table.pack("bad_again")) == false)
assert(abuseCallbacks == 2, "Player removal must clear rejection counters")




-- Declarative schemas validate positional types, bounds, nested fields, and exact arity.
local schemaGuard = create({
	Schema = {
		"string",
		{ Type = "integer", Min = 1, Max = 10 },
		{
			Type = "table",
			Fields = {
				ItemId = { Type = "string", MinLength = 1, MaxLength = 32 },
				Quantity = { Type = "integer", Min = 1, Max = 5 },
				Note = { Type = "string", Optional = true, MaxLength = 64 },
			},
		},
	},
}, "SecurityTest", "Schema")
assert(schemaGuard(player, table.pack("purchase", 3, { ItemId = "potion", Quantity = 2 })) == true)
assert(schemaGuard(player, table.pack("purchase", 3, { ItemId = "potion", Quantity = 2, Extra = true })) == false)
assert(schemaGuard(player, table.pack("purchase", "three", { ItemId = "potion", Quantity = 2 })) == false)
assert(schemaGuard(player, table.pack("purchase", 11, { ItemId = "potion", Quantity = 2 })) == false)
assert(schemaGuard(player, table.pack("purchase", 3, { ItemId = "potion", Quantity = 0 })) == false)
assert(schemaGuard(player, table.pack("purchase", 3)) == false)
assert(schemaGuard(player, table.pack("purchase", 3, { ItemId = "potion", Quantity = 2 }, "unexpected")) == false)

local arraySchema = create({
	Schema = {
		{
			Type = "table",
			Element = { Type = "integer", Min = 1 },
			MinItems = 1,
			MaxItems = 3,
		},
	},
}, "SecurityTest", "ArraySchema")
assert(arraySchema(player, table.pack({ 1, 2, 3 })) == true)
assert(arraySchema(player, table.pack({ 1, 0 })) == false)
local sparseArray = { [1] = 1, [3] = 3 }
assert(arraySchema(player, table.pack(sparseArray)) == false)

local optionalSchema = create({
	Schema = {
		"string",
		{ Type = "string", Optional = true, MaxLength = 8 },
	},
}, "SecurityTest", "OptionalSchema")
assert(optionalSchema(player, table.pack("hello")) == true)
assert(optionalSchema(player, table.pack("hello", "world")) == true)
assert(optionalSchema(player, table.pack("hello", "too-long-value")) == false)


-- Escalation counts repeated traffic pressure, not ordinary schema mistakes.
local escalationActions = {}
local escalationPlayer = {
	Kick = function()
		error("Kicking must remain opt-in")
	end,
}
local escalationPolicy = {
	WarningThreshold = 1,
	ThrottleThreshold = 0,
	KickThreshold = 3,
	Window = 30,
	ThrottleDuration = 0,
	KickEnabled = false,
}
local function escalationCallback(_, _, _, action, score)
	table.insert(escalationActions, action .. ":" .. score)
end
local escalationMiddleware = create({
	RequestsPerSecond = 0.001,
	Burst = 1,
	AbuseEscalation = escalationPolicy,
	OnEscalation = escalationCallback,
}, "SecurityEscalation", "RepeatedRate")
assert(escalationMiddleware(escalationPlayer, table.pack("first")) == true)
assert(escalationMiddleware(escalationPlayer, table.pack("second")) == false)
assert(escalationMiddleware(escalationPlayer, table.pack("third")) == false)
assert(escalationMiddleware(escalationPlayer, table.pack("fourth")) == false)
assert(table.find(escalationActions, "warning:1") ~= nil, "Warning threshold should be reported once")
assert(table.find(escalationActions, "kick:3") ~= nil, "Kick threshold should be reported even when kicking is disabled")

local schemaEscalationReported = false
local schemaEscalationPlayer = {}
local schemaMistake = create({
	Schema = { "number" },
	AbuseEscalation = { WarningThreshold = 1 },
	OnEscalation = function()
		schemaEscalationReported = true
	end,
}, "SecurityEscalation", "SchemaMistake")
assert(schemaMistake(schemaEscalationPlayer, table.pack("not a number")) == false)
assert(not schemaEscalationReported, "Ordinary schema mistakes must not trigger abuse escalation")

local invalidRequestWarnings = 0
local invalidRequestPlayer = {}
local warningOnlyInvalidRequests = create({
	Schema = { "string" },
	AbuseEscalation = {
		CountReasons = {
			schema_type_mismatch = true,
		},
		WarningThreshold = 2,
	},
	OnEscalation = function(_, _, _, action)
		if action == "warning" then
			invalidRequestWarnings += 1
		end
	end,
}, "SecurityEscalation", "WarningOnlyInvalid")
assert(warningOnlyInvalidRequests(invalidRequestPlayer, table.pack(123)) == false)
assert(warningOnlyInvalidRequests(invalidRequestPlayer, table.pack(456)) == false)
assert(invalidRequestWarnings == 1, "Repeated malformed requests should be observable without punitive thresholds")
Security._CleanupPlayer(invalidRequestPlayer)

local kickCount = 0
local kickPlayer = {
	Kick = function(_, message)
		kickCount += 1
		assert(message == "Repeated remote abuse")
	end,
}
local kickPolicy = create({
	RequestsPerSecond = 0.001,
	Burst = 1,
	AbuseEscalation = {
		KickThreshold = 1,
		KickEnabled = true,
		KickMessage = "Repeated remote abuse",
	},
}, "SecurityEscalation", "OptInKick")
assert(kickPolicy(kickPlayer, table.pack("first")) == true)
assert(kickPolicy(kickPlayer, table.pack("second")) == false)
assert(kickCount == 1, "Configured kick policy should disconnect only when explicitly enabled")
Security._CleanupPlayer(kickPlayer)


local throttledPlayer = {}
local throttleRejectionReason = nil
local throttleEscalationAction = nil
local throttlePolicy = {
	ThrottleThreshold = 1,
	ThrottleDuration = 30,
}
local throttleSource = create({
	RequestsPerSecond = 0.001,
	Burst = 1,
	AbuseEscalation = throttlePolicy,
	OnRejected = function(_, _, _, reason)
		throttleRejectionReason = reason
	end,
	OnEscalation = function(_, _, _, action)
		throttleEscalationAction = action
	end,
}, "SecurityEscalation", "ThrottleSource")
assert(throttleSource(throttledPlayer, table.pack("first")) == true)
assert(throttleSource(throttledPlayer, table.pack("second")) == false)
assert(throttleSource(throttledPlayer, table.pack("third")) == false)
assert(throttleRejectionReason == "temporarily_throttled", "Throttle threshold should block subsequent calls to the abusive remote")
assert(throttleEscalationAction == "throttle", "Throttle threshold should emit an escalation event")
local unaffectedRemote = create({
	AbuseEscalation = throttlePolicy,
}, "SecurityEscalation", "UnaffectedRemote")
assert(unaffectedRemote(throttledPlayer, table.pack("request")) == true, "Abuse throttling should be isolated to the affected remote")
Security._CleanupPlayer(throttledPlayer)

local playerWideThrottlePlayer = {}
local playerWideThrottleReason = nil
local playerWideSource = create({
	RequestsPerSecond = 0.001,
	Burst = 1,
	AbuseEscalation = {
		ThrottleThreshold = 1,
		ThrottleDuration = 30,
		ThrottleScope = "player",
	},
}, "SecurityEscalation", "PlayerThrottleSource")
assert(playerWideSource(playerWideThrottlePlayer, table.pack("first")) == true)
assert(playerWideSource(playerWideThrottlePlayer, table.pack("second")) == false)
local playerWideTarget = create({
	OnRejected = function(_, _, _, reason)
		playerWideThrottleReason = reason
	end,
}, "SecurityEscalation", "PlayerThrottleTarget")
assert(playerWideTarget(playerWideThrottlePlayer, table.pack("request")) == false)
assert(playerWideThrottleReason == "temporarily_throttled", "Player-wide throttle should apply across remotes")
Security._CleanupPlayer(playerWideThrottlePlayer)

local guardEscalations = {}
local guardEscalationPlayer = {}
local escalationGuard = Security.CreateRequestGuard({
	MaxConcurrentRequests = 1,
	AbuseEscalation = {
		WarningThreshold = 1,
	},
	OnEscalation = function(_, _, _, action)
		table.insert(guardEscalations, action)
	end,
}, "SecurityEscalation", "Concurrency")
assert(escalationGuard(guardEscalationPlayer) == true)
assert(escalationGuard(guardEscalationPlayer) == false)
assert(guardEscalations[1] == "warning", "Concurrency guard should share abuse escalation policy")
Security.ReleaseRequest(guardEscalationPlayer, "SecurityEscalation", "Concurrency")
Security._CleanupPlayer(escalationPlayer)
Security._CleanupPlayer(schemaEscalationPlayer)
Security._CleanupPlayer(guardEscalationPlayer)

print("[KnitSecurity] All security middleware tests passed.")
