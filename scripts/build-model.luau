local fs = require("@lune/fs")
local roblox = require("@lune/roblox")

local placePath = "Knit.rbxl"
local modelPath = "Knit.rbxm"

assert(fs.isFile(placePath), `Missing Rojo publish place: {placePath}`)

local place = roblox.deserializePlace(fs.readFile(placePath))
local replicatedStorage = place:FindFirstChildOfClass("ReplicatedStorage")
assert(replicatedStorage, "Publish place is missing ReplicatedStorage")

local packages = replicatedStorage:FindFirstChild("Packages")
assert(packages, "Publish place is missing ReplicatedStorage.Packages")

local knit = packages:FindFirstChild("Knit")
assert(knit and knit:IsA("ModuleScript"), "Publish package is missing the Knit ModuleScript")

local nestedPackages = knit:FindFirstChild("Packages")
assert(nestedPackages and nestedPackages:IsA("Folder"), "Knit package is missing its nested Wally Packages folder")
nestedPackages:Destroy()

fs.writeFile(modelPath, roblox.serializeModel({ packages }))

local verifiedModel = roblox.deserializeModel(fs.readFile(modelPath))
assert(#verifiedModel == 1, "Serialized Knit package should contain exactly one root instance")

local verifiedPackages = verifiedModel[1]
assert(verifiedPackages.Name == "Packages", "Serialized model root must be named Packages")

for _, dependencyName in { "Knit", "Comm", "Promise" } do
	assert(verifiedPackages:FindFirstChild(dependencyName), `Serialized model is missing {dependencyName}`)
end

local verifiedKnit = verifiedPackages:FindFirstChild("Knit")
assert(verifiedKnit:IsA("ModuleScript"), "Serialized Knit entrypoint must be a ModuleScript")
assert(not verifiedKnit:FindFirstChild("Packages"), "Nested Wally packages must not be duplicated inside Knit")

print("Knit model serialized and verified successfully")
