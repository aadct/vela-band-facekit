-- Default style entrypoint: HR / SpO2 / Steps (clean Frutiger Aero HP + native tap targets)
local dir = SCRIPT_PATH or ""
local ok, runCore = pcall(dofile, dir .. "aero_core.lua")
if not ok or type(runCore) ~= "function" then
    if package and type(package.path) == "string" then
        package.path = dir .. "?.lua;" .. package.path
    end
    package.loaded["aero_core"] = nil
    runCore = require("aero_core")
end
runCore({ "hr", "spo2", "steps" })
