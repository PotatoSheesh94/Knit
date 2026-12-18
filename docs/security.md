---
sidebar_position: 9
---

# Security

Knit's server applies a defensive baseline to every client-to-server remote (methods, signals, and remote properties). The client is untrusted: client-side validation is never an authorization boundary.

## Default protections

Unless disabled, each remote gets an independent per-player token bucket and bounded payload validation:

| Setting | Default | Purpose |
| --- | ---: | --- |
| `RequestsPerSecond` | 30 | Token refill rate |
| `Burst` | 60 | Initial and maximum token balance |
| `MaxPayloadDepth` | 12 | Maximum nested table depth |
| `MaxPayloadNodes` | 1,000 | Maximum values visited |
| `MaxStringLength` | 16,384 bytes | Maximum individual string/key length |
| `MaxPayloadBytes` | 65,536 bytes | Aggregate string and table-key budget per request |
| `MaxTableEntries` | 200 | Maximum entries in one table |
| `MaxConcurrentRequests` | 8 | Concurrent executions per player and remote method |
| `SanitizeErrors` | `true` | Prevent remote method stack traces from being returned to clients |

Malformed values, cyclic tables, non-finite numbers, unsupported runtime values, and requests over the limits are rejected before user middleware or service methods run. Rate-limit state is removed when a player leaves.

RemoteFunction rejections short-circuit with no return values; rejected RemoteSignal requests are dropped. Use `OnRejected` for server-side telemetry. Do not send stack traces or internal details back to clients.

## Global configuration

Pass `Security` to the server's `Knit.Start`:

```lua
Knit.Start({
    Security = {
        RequestsPerSecond = 20,
        Burst = 40,
        MaxPayloadDepth = 8,
        MaxPayloadNodes = 500,
        MaxStringLength = 8192,
        MaxPayloadBytes = 32768,
        MaxTableEntries = 100,

        OnRejected = function(player, serviceName, remoteName, reason)
            warn("Rejected remote request", player.UserId, serviceName, remoteName, reason)
        end,
    },
}):catch(warn)
```

Security runs before existing server inbound middleware. Existing middleware remains supported and is called only after the security checks pass.

To disable the baseline globally (not recommended), use `Security = false`. A service can opt out with `Security = false` in its service definition, or override the global configuration with a service-level table.

## Per-remote validation and authorization

Use `Methods` to apply policy to a specific client-exposed method or signal. Validators receive the player and the packed argument array. They must return exactly `true` to accept a request. Authorization callbacks must independently verify server-owned state and permissions.

```lua
local PurchaseService = Knit.CreateService({
    Name = "PurchaseService",
    Security = {
        Methods = {
            Purchase = {
                RequestsPerSecond = 2,
                Burst = 3,

                Validate = function(player, args)
                    local itemId = args[1]
                    return type(itemId) == "string" and #itemId <= 64
                end,

                Authorize = function(player, args)
                    -- Check permissions and all relevant state on the server.
                    return player:GetAttribute("CanPurchase") == true
                end,
            },
        },
    },
    Client = {},
})

function PurchaseService.Client:Purchase(player, itemId)
    -- Still validate game rules here. Middleware is defense in depth.
    return self.Server:Purchase(player, itemId)
end
```

A method without an `Authorize` callback is not automatically privileged; developers must define authorization for sensitive operations. Never accept a client-supplied user ID, price, balance, ownership flag, permission, or reward amount as authoritative. Derive the player from the `player` argument supplied by Knit and load authoritative values on the server.

Per-method options support `RequestsPerSecond`, `Burst`, `MaxConcurrentRequests`, `Validate`, and `Authorize`. Global payload limits and `OnRejected` can also be overridden per service or per method. Remote method errors are logged on the server and return `nil` to the caller by default; set `SanitizeErrors = false` only when you explicitly accept the information-disclosure risk.

## Important limitations

- The rate limit is per player and remote endpoint, not a global server-wide budget.
- Payload checks bound table depth, node count, individual and aggregate string sizes, and entry counts; they are not a byte-exact measurement of Roblox's network serialization.
- Middleware callbacks are synchronous. Do not perform DataStore calls or expensive work inside `Validate` or `Authorize`.
- Knit does not forcibly cancel a running RemoteFunction handler. `MaxConcurrentRequests` bounds simultaneous work per player and method, but it is not a hard execution timeout. Apply timeouts to yieldable operations inside your service (for example, external requests or Promise chains) and make sure timed-out work cannot later commit stale state.
- Knit cannot make an unsafe service implementation secure automatically. Re-check ownership, distance, cooldowns, currency, inventory, and game-specific rules inside server-side business logic immediately before changing state.
- These controls reduce abuse; they do not replace Roblox platform security, server-side game validation, monitoring, or load testing.
