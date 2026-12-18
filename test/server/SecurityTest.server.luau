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

-- Explicit opt-out is supported.
assert(create(false, "SecurityTest", "Disabled") == nil)

print("[KnitSecurity] All security middleware tests passed.")
