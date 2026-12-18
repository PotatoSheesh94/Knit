# Roblox API Compatibility

This repository is a community-maintained fork of Sleitnick/Knit.

## Compatibility policy

- Target the current stable Roblox engine and Luau runtime.
- Prefer supported Roblox engine APIs and current Luau standard-library features.
- Do not add deprecated engine APIs or undocumented engine internals.
- Keep server-only and client-only APIs on their correct execution side.
- Preserve the existing Knit service, controller, middleware, signal, property, and Promise-facing APIs unless a breaking change is explicitly documented.
- Treat Roblox release notes and Creator Hub API reference pages as the source of truth for API status.

## Current API audit

The core runtime uses supported APIs including `game:GetService`, `RunService:IsServer`, `RunService:IsRunning`, `Players.LocalPlayer`, `Instance.new`, `WaitForChild`, `GetChildren`, `GetDescendants`, `task.spawn`, `task.defer`, `Promise`, and Luau table helpers.

The runtime's memory-category tagging uses the documented `debug.setmemorycategory` API. This API remains documented by Roblox and is not treated as deprecated. The legacy Lua `newproxy` marker mechanism has been removed in favor of frozen Luau tables.

## Toolchain baseline

- Rokit: 1.2.0 toolchain manager
- Rojo: 7.8.0
- Selene: 0.33.0
- StyLua: 2.7.0
- Wally: 0.3.2 stable
- Lune: 0.11.2
- Comm: 1.0.1
- Promise: 4.0.0
- Option: 1.0.5
- Signal: 2.0.3

The runtime dependencies and optional bundle dependencies are pinned in `src/wally.toml`, `src/wally.lock`, and `src/wally_bundle.lock`. CI verifies that both lockfiles remain unchanged after installation.

The primary Wally manifest still uses the upstream `sleitnick/knit` package identity. That dependency name resolves to the original package, not this fork. A separate Wally owner namespace must be registered and configured through the repository variable `WALLY_PACKAGE_OWNER` before publishing this fork. The release workflow also requires the `WALLY_AUTH` secret.

## Roblox asset publishing

The release workflow builds the place with Rojo, uses Lune to remove duplicated nested dependencies and serialize the distributable RBXM model, then uploads the model to the existing asset ID with `rojo upload`.

Rojo 7.8.0 uses Roblox's modern Assets API endpoints for uploads and supports cookie authentication. The workflow currently uses the `RBX_AUTH` GitHub secret. A Roblox Open Cloud API key can also be used with `asset:read` and `asset:write` permissions for model uploads.

## Maintenance notes

Roblox platform APIs evolve continuously. A framework release cannot truthfully guarantee compatibility with every future engine build. Each change should be checked against the current Creator Hub API reference and release notes, then validated in Studio and CI.

Useful references:

- [Roblox Creator Hub API reference](https://create.roblox.com/docs/reference/engine)
- [Roblox Creator Hub release notes](https://create.roblox.com/docs/release-notes)
- [Roblox Assets API usage guide](https://create.roblox.com/docs/cloud/guides/usage-assets)
- [Rojo 7.8.0 release notes](https://github.com/rojo-rbx/rojo/releases/tag/v7.8.0)
- [Luau documentation](https://luau.org/)
- [Knit upstream archival note](https://github.com/Sleitnick/Knit/blob/main/ARCHIVAL.md)

## Validation status

CI installs tools through Rokit, installs and verifies both Wally lockfiles, builds the test, package, publish, and upload Rojo projects, deserializes and validates the test place and distributable model with Lune, and runs Selene and StyLua. These checks do not replace Roblox Studio runtime tests. Server/client integration tests should be run in a current Studio build before publishing a release.
