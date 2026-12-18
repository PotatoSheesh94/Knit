local fs = require("@lune/fs")
local roblox = require("@lune/roblox")

local buildPath = "build/KnitTest.rbxlx"
assert(fs.isFile(buildPath), `Missing Rojo test build: {buildPath}`)

local place = roblox.deserializePlace(fs.readFile(buildPath))
local replicatedStorage = place:FindFirstChildOfClass("ReplicatedStorage")
assert(replicatedStorage, "Rojo test build is missing ReplicatedStorage")

local packages = replicatedStorage:FindFirstChild("Packages")
assert(packages, "Rojo test build is missing ReplicatedStorage.Packages")

local knitModule = packages:FindFirstChild("Knit")
assert(
	knitModule and knitModule:IsA("ModuleScript"),
	"Knit entrypoint is not mapped as ReplicatedStorage.Packages.Knit"
)
assert(packages:FindFirstChild("Comm"), "Wally Comm dependency is missing")
assert(packages:FindFirstChild("Promise"), "Wally Promise dependency is missing")

local serverScriptService = place:FindFirstChildOfClass("ServerScriptService")
assert(serverScriptService, "Rojo test build is missing ServerScriptService")
local serverTests = serverScriptService:FindFirstChild("Test")
assert(serverTests and serverTests:FindFirstChild("KnitServerTest"), "Server test script is missing")

local starterPlayer = place:FindFirstChildOfClass("StarterPlayer")
assert(starterPlayer, "Rojo test build is missing StarterPlayer")
local starterPlayerScripts = starterPlayer:FindFirstChild("StarterPlayerScripts")
assert(starterPlayerScripts, "Rojo test build is missing StarterPlayerScripts")
local clientTests = starterPlayerScripts:FindFirstChild("Test")
assert(clientTests and clientTests:FindFirstChild("KnitClientTest"), "Client test script is missing")

print("Knit Rojo project structure validated successfully")
