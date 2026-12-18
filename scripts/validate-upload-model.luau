local fs = require("@lune/fs")
local roblox = require("@lune/roblox")

local modelPath = "build/KnitUpload.rbxm"
assert(fs.isFile(modelPath), `Missing Rojo upload model: {modelPath}`)

local models = roblox.deserializeModel(fs.readFile(modelPath))
assert(#models == 1, "Rojo upload project must contain exactly one root model")

local packages = models[1]
assert(packages.Name == "Packages", "Rojo upload root must be named Packages")

for _, dependencyName in { "Knit", "Comm", "Promise" } do
	assert(packages:FindFirstChild(dependencyName), `Rojo upload model is missing {dependencyName}`)
end

local knit = packages:FindFirstChild("Knit")
assert(knit and knit:IsA("ModuleScript"), "Rojo upload model is missing the Knit ModuleScript")
assert(not knit:FindFirstChild("Packages"), "Rojo upload model contains duplicated nested dependencies")

print("Rojo upload model validated successfully")
