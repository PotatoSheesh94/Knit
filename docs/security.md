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
| `Cooldown` | 0 seconds | Optional minimum interval between accepted calls to a remote |
| `GlobalRequestsPerSecond` / `GlobalBurst` | disabled | Optional server-wide token bucket per remote endpoint |
| `MaxRejectedRequests` | 0 (disabled) | Optional rejected-request threshold per player/remote/window for abuse telemetry |
| `MaxPayloadDepth` | 12 | Maximum nested table depth |
| `MaxPayloadNodes` | 1,000 | Maximum values visited |
| `MaxStringLength` | 16,384 bytes | Maximum individual string/key length |
| `MaxPayloadBytes` | 65,536 bytes | Aggregate string and table-key budget per request |
| `MaxTableEntries` | 200 | Maximum entries in one table |
| `MaxConcurrentRequests` | 8 | Concurrent executions per player and remote method |
| `MaxQueuedRequests` | 0 (disabled) | Maximum FIFO waiters per player and remote method |
| `QueueTimeout` | 5 seconds | Maximum time a queued method call waits for an execution slot |
| `RequestTimeout` | 0 (disabled) | Optional response deadline for a remote method |
| `SanitizeErrors` | `true` | Prevent remote method stack traces from being returned to clients |

Malformed values, cyclic tables, non-finite numbers, unsupported runtime values, and requests over the limits are rejected before user middleware or service methods run. Per-player rate, cooldown, rejection, and concurrency state is removed when a player leaves. Knit cannot automatically disconnect arbitrary game-owned `RBXScriptConnection` objects; services should disconnect their own player-scoped connections in `Players.PlayerRemoving` or their own teardown path.

RemoteFunction rejections short-circuit with no return values; rejected RemoteSignal requests are dropped. Remote method calls over `MaxConcurrentRequests` are rejected immediately by default. To enable bounded FIFO waiting, set `MaxQueuedRequests` to a positive integer; each player/remote pair has its own queue. Calls beyond that bound are rejected with `queue_full`, and queued calls that exceed `QueueTimeout` are rejected with `queue_timeout`. Player removal cancels queued waiters. The default queue size of `0` preserves immediate-rejection behavior and prevents an implicit backlog. Request queues apply to client-callable methods (RemoteFunctions), not signals or properties. Use `OnRejected` for server-side telemetry. Do not send stack traces or internal details back to clients.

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
        RequireAuthorization = true,
        OnTimeout = function(player, serviceName, remoteName, timeoutSeconds)
            warn("Remote timed out", player.UserId, serviceName, remoteName, timeoutSeconds)
        end,

        OnRejected = function(player, serviceName, remoteName, reason)
            warn("Rejected remote request", player.UserId, serviceName, remoteName, reason)
        end,
    },
}):catch(warn)
```

Security runs before existing server inbound middleware. Existing middleware remains supported and is called only after the security checks pass.

To disable the baseline globally (not recommended), use `Security = false`. A service can opt out with `Security = false` in its service definition, or override the global configuration with a service-level table.

## Declarative argument schemas

A remote can define a positional `Schema` to reject malformed arguments before custom validation and authorization callbacks run. A descriptor can be a type name such as `"string"` or a table with a `Type` and optional constraints.

Supported constraints include:

- `Optional = true` for an argument or table field that may be nil.
- `Min` and `Max` for numeric values.
- `MinLength` and `MaxLength` for strings.
- `Fields` for nested table shapes. Unknown fields are rejected unless `AllowUnknownFields = true`.
- `Element`, `MinItems`, and `MaxItems` for array-like tables.
- `"integer"` for finite whole-number values. Other Roblox types can use their `typeof` name, such as `"Vector3"` or `"Instance"`.

The schema must describe the complete argument list. Extra arguments are rejected. Optional descriptors should be used for arguments that may be omitted.

```lua
Security = {
    Methods = {
        Purchase = {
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
            Authorize = function(player)
                return player:GetAttribute("CanPurchase") == true
            end,
        },
    },
}
```

Schemas complement rather than replace game-specific validation. Continue checking ownership, prices, inventory, distance, and other authoritative state inside the server-side operation.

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

A method without an `Authorize` callback is allowed by default for backwards compatibility, so developers must define authorization for sensitive operations. Set `RequireAuthorization = true` globally or on a service/method to fail closed: any client remote without its own `Authorize` callback is rejected. Never accept a client-supplied user ID, price, balance, ownership flag, permission, or reward amount as authoritative. Derive the player from the `player` argument supplied by Knit and load authoritative values on the server.

Per-method options support `RequestsPerSecond`, `Burst`, `Cooldown`, `RequestTimeout`, `MaxConcurrentRequests`, `MaxQueuedRequests`, `QueueTimeout`, `Schema`, `Validate`, and `Authorize`. Global settings also support `GlobalRequestsPerSecond`, `GlobalBurst`, `MaxRejectedRequests`, `RejectedWindow`, and `OnAbuse(player, serviceName, remoteName, rejectedCount)` telemetry. `MaxRejectedRequests` observes all rejection reasons; configurable escalation counts only selected reasons by default so ordinary validation and schema mistakes do not automatically trigger punishment. Global payload limits and callbacks can also be overridden per service or per method. Remote method errors are logged on the server and return `nil` to the caller by default; set `SanitizeErrors = false` only when you explicitly accept the information-disclosure risk.

## Important limitations

- The default token bucket is per player and remote endpoint. An optional server-wide token bucket can be enabled per endpoint with `GlobalRequestsPerSecond` and `GlobalBurst`.
- Payload checks bound table depth, node count, individual and aggregate string sizes, and entry counts; they are not a byte-exact measurement of Roblox's network serialization.
- Middleware callbacks are synchronous. Do not perform DataStore calls or expensive work inside `Validate` or `Authorize`.
- `RequestTimeout` bounds how long the remote caller waits, but Knit cannot forcibly cancel a running RemoteFunction handler. A timed-out handler continues in the background and retains its concurrency slot until it finishes. `Knit.GetRequestContext()` exposes `IsCancelled()` and `GetRemainingTime()` to let handlers cooperatively stop after yields; handlers must check the context and ensure timed-out work cannot later commit stale state.
- Knit cannot make an unsafe service implementation secure automatically. Re-check ownership, distance, cooldowns, currency, inventory, and game-specific rules inside server-side business logic immediately before changing state.
- These controls reduce abuse; they do not replace Roblox platform security, server-side game validation, monitoring, or load testing.


## Cooldowns, global budgets, and abuse telemetry

Token buckets provide burst control. Use a dedicated cooldown when a gameplay action must have a minimum interval even if the token bucket still has capacity:

```lua
Security = {
    Methods = {
        ClaimDailyReward = {
            RequestsPerSecond = 1,
            Burst = 1,
            Cooldown = 60,
            Authorize = function(player)
                return player:GetAttribute("CanClaimDailyReward") == true
            end,
        },
    },
}
```

For expensive endpoints, configure a server-wide budget in addition to the per-player budget. Set both `GlobalRequestsPerSecond` and `GlobalBurst` to positive values to enable it. Configure `MaxRejectedRequests` and `RejectedWindow` with `OnAbuse` to observe repeated rejected calls per player and remote endpoint. Do not automatically punish based on a single malformed request; correlate telemetry and apply game-specific policy.


## Abuse detection and escalation

Repeated traffic pressure is tracked independently for each player and remote endpoint with `AbuseEscalation`. By default, only repeated rate-limit, global-budget, and concurrency-limit rejections contribute to that endpoint's score. Invalid schemas, failed game validation, and authorization denials are intentionally excluded unless you explicitly add their reason keys to `CountReasons`.

```lua
Knit.Start({
    Security = {
        AbuseEscalation = {
            Window = 30,
            WarningThreshold = 5,
            ThrottleThreshold = 10,
            ThrottleDuration = 5,
            ThrottleScope = "remote", -- Use "player" to throttle all remotes for that player.
            KickThreshold = 20,
            KickEnabled = false, -- Kicking is always opt-in.
        },
        OnEscalation = function(player, serviceName, remoteName, action, score, reason)
            warn("Remote abuse escalation", player.UserId, serviceName, remoteName, action, score, reason)
        end,
    },
}):catch(warn)
```

Actions are reported once per player/remote endpoint and scoring window as each threshold is crossed. A temporary throttle applies to that endpoint, not every remote in the game. A throttle temporarily rejects requests while its timer is active. `ThrottleScope` defaults to `"remote"`; set it to `"player"` to temporarily block every Knit remote for that player. `KickThreshold` reports the kick-level event, but the player is only disconnected when `KickEnabled = true`; kicking is disabled by default. The optional `CountReasons` table replaces the defaults, for example `{ rate_limited = true, unauthorized = true }`. For warning-only monitoring of malformed or unauthorized attempts, set `CountReasons` to those reason keys and leave `ThrottleThreshold` and `KickThreshold` at `0`; for example, `{ CountReasons = { schema_type_mismatch = true, unauthorized = true }, WarningThreshold = 5 }`. Keep thresholds conservative, monitor false positives, and avoid punitive policies for ordinary client mistakes.

## Request timeouts

Set `RequestTimeout` per method to bound how long the remote caller waits for a response. When the deadline expires, Knit returns `nil` and invokes `OnTimeout(player, serviceName, remoteName, timeoutSeconds)` when configured. **This is not forced cancellation:** Roblox does not provide a safe way for Knit to terminate an arbitrary running Luau handler. The handler continues in the background, and its concurrency slot remains occupied until it actually finishes. This prevents timed-out work from silently becoming unbounded. Service code must still use cooperative cancellation/deadlines for external requests and must not commit stale results after a timeout.

## Lifecycle state observability and recovery

Services and controllers expose read-only lifecycle snapshots:

- Server: `Knit.GetServiceState(name)` and `Knit.GetServiceStates()`.
- Client: `Knit.GetControllerState(name)` and `Knit.GetControllerStates()`.

Each snapshot contains `State`, `PreviousState`, `Error`, and `ChangedAt`. States are `registered`, `initializing`, `initialized`, `starting`, `started`, `blocked`, or `failed`. The initial `registered` state is available from the getter before startup; state-change callbacks begin reporting transitions when `Knit.Start` runs. A dependency failure marks dependent services/controllers as `blocked`; a hook failure marks its owner as `failed`. `Knit.OnStart()` resolves after start hooks have been scheduled, not necessarily after every yielding `KnitStart` hook has finished, so a state may still be `starting` when `OnStart` resolves.

The server's `Knit.Start` options accept `OnServiceStateChanged(serviceName, state, previousState, error)`; the client's `Knit.Start` options accept `OnControllerStateChanged(controllerName, state, previousState, error)`. These callbacks are protected with `pcall`, so callback errors do not interrupt lifecycle execution. State getters return snapshots rather than the internal state records.

Knit does not automatically rerun failed `KnitInit` or `KnitStart` hooks. Those hooks can have non-idempotent side effects, so automatic retries could duplicate connections, purchases, data writes, or other work. On server hook failure, Knit cleans up connections registered through `Knit.TrackConnection`; dependent services are blocked. Use the state callback to observe failures and perform game-specific recovery. Recreate or repair application-owned resources explicitly; do not assume a failed hook will be retried.

## Service lifecycle hardening

Services may declare dependencies to guarantee deterministic initialization order:

```lua
local InventoryService = Knit.CreateService({
    Name = "InventoryService",
    Dependencies = { "DataService", "ProfileService" },
})
```

Knit validates dependency names, rejects missing dependencies and dependency cycles before startup, and initializes dependencies before dependents. Independent initialization hooks run concurrently; if a dependency fails, dependent services are skipped while unrelated services continue. Duplicate service names are rejected. The `Client` table is an explicit remote API surface: only functions, Knit signals, and Knit properties are accepted; arbitrary tables or values are rejected so private service data cannot be accidentally published.

Knit isolates `KnitInit` and `KnitStart` errors per service. A failing hook is reported through `OnServiceError(stage, serviceName, error)` and does not prevent unrelated services from receiving their lifecycle hooks. A failed hook can still leave that particular service partially initialized; game code should keep initialization transactional and avoid committing partial state before it succeeds.


## Outbound response validation

Inbound request checks cannot determine whether a service accidentally returns private data. Add an explicit outbound policy for client-facing methods, signals, and properties that carry player-specific or otherwise sensitive values. The callback receives the player and the outbound argument array (RemoteFunction return values for methods, or the values being sent for signals/properties) and must return exactly `true`. Outgoing payloads that fail the structural payload limits or the policy are withheld from the client and reported through `OnResponseRejected`.

```lua
Security = {
    Methods = {
        GetProfile = {
            ValidateResponse = function(player, args)
                local profile = args[1]
                return type(profile) == "table"
                    and profile.UserId == player.UserId
                    and profile.PrivateNotes == nil
            end,
            OnResponseRejected = function(player, serviceName, remoteName, reason)
                warn("Blocked unsafe response", player.UserId, serviceName, remoteName, reason)
            end,
        },
    },
}
```

Response validation is opt-in and applies to outgoing RemoteFunction return values, RemoteSignal payloads, and RemoteProperty updates. It is not automatic secret detection or redaction: the service author must define what is safe to disclose.


## Tracked service connections

Knit cannot discover arbitrary connections created by game code. Services can opt in to managed cleanup by registering connections with `Knit.TrackConnection`. Player-scoped connections are disconnected automatically when that player leaves; service-wide connections can be explicitly disconnected with `Knit.CleanupConnections` or are disconnected during server shutdown.

```lua
local Players = game:GetService("Players")

function MyService:KnitStart()
    local connection = Players.PlayerAdded:Connect(function(player)
        local characterConnection = player.CharacterAdded:Connect(function(character)
            print(player.Name, "spawned", character)
        end)

        Knit.TrackConnection(self, characterConnection, player)
    end)

    Knit.TrackConnection(self, connection)
end

-- Optional manual teardown:
Knit.CleanupConnections(MyService)
```

Register each connection that Knit should manage. Untracked connections remain the service's responsibility. Calling `CleanupConnections(service, player)` disconnects only that player's tracked connections; omitting the player disconnects all tracked connections for the service. Knit also cleans up tracked connections automatically when a service's `KnitInit` or `KnitStart` hook fails.


### Cooperative cancellation in timed-out methods

Knit cannot kill a running Luau coroutine safely. Instead, a method can retrieve its request context and check it after every yield or before committing state:

```lua
function ProfileService.Client:Refresh(player)
    local context = Knit.GetRequestContext()

    local result = self.Server:LoadRemoteProfile(player)
    if context and context:IsCancelled() then
        return nil
    end

    -- Do not commit results from a request whose caller timed out.
    self.Server:ApplyProfile(player, result)
    return result
end
```

`GetRequestContext()` returns `nil` outside a client-callable service method. `GetRemainingTime()` returns the remaining seconds for a configured deadline, or `nil` when no request timeout is configured. Cancellation is cooperative: code must check the context after yielding and before side effects.
