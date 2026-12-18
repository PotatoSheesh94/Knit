---
sidebar_position: 10
---

# Testing Knit

Knit includes server and client integration smoke tests in the `test` directory.

## Build the test place

From the repository root:

```sh
rokit install
cd src
wally install
cd ..
rojo build test.project.json -o KnitTest.rbxlx
```

Open `KnitTest.rbxlx` in Roblox Studio and start a local server with at least one player.

## Expected checks

The server and client test scripts run automatically.

- The server checks that signal and property markers are frozen.
- The server creates a sample service with a remote signal, remote property, and remote method.
- The client creates a controller and connects to the sample service.
- The client exercises the remote signal, remote method, and property observation.
- Both sides verify that `Knit.Start(options)` does not inject default fields into the caller-owned options table.

Check the server and client Output windows for `KnitServer started` and `KnitClient started`, along with the sample remote call messages.

## Automated CI checks

GitHub Actions installs the pinned toolchain and Wally dependencies, verifies both lockfiles, builds the test place, distributable package, publish place, and upload project, and uses Lune to validate the place and model structures. It also checks the `rojo upload` CLI is available.

CI runs Selene and StyLua as well. It uploads the generated test place and model files as the `knit-studio-test-build` workflow artifact for manual Studio testing. These checks validate source quality and project structure. They do not execute Roblox engine networking or replace the Studio integration run above.
