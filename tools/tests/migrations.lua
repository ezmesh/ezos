-- Run from the repository root: lua tools/tests/migrations.lua
--
-- Drives lua/services/migrations.lua with an in-memory prefs stub and a
-- caller-supplied migration list (issue #471): a failed migration must not
-- be stamped as done, later migrations wait for it, and it is retried on
-- the next boot.
package.path = 'lua/?.lua;' .. package.path

local prefs, fw = {}, "0.0.50"
_G.ez = {
    log = function() end,
    system = { get_firmware_info = function() return { version = fw } end },
    storage = {
        get_pref = function(k, d) local v = prefs[k]; if v == nil then return d end; return v end,
        set_pref = function(k, v) prefs[k] = v; return true end,
    },
}
local mig = require("services.migrations")

local failures = 0
local function check(cond, msg)
    if not cond then failures = failures + 1; print("FAIL: " .. msg) end
end

local calls, broken = {}, true
local list = {
    { version = "0.0.10", run = function() calls[#calls + 1] = "a" end },
    { version = "0.0.20", run = function() calls[#calls + 1] = "b"; if broken then error("boom") end end },
    { version = "0.0.30", run = function() calls[#calls + 1] = "c" end },
}

-- Fresh device: the empty list stamps the current version.
local r = mig.run({})
check(r.ran == 0 and not r.failed and prefs.migrated_ver == "0.0.50", "empty list stamps current")

-- Upgrade from 0.0.5: b fails, c does not run, stamp stops below b.
prefs.migrated_ver = "0.0.5"
r = mig.run(list)
check(r.failed and r.failed.version == "0.0.20" and r.failed.error:find("boom"), "failure reported")
check(r.ran == 1 and table.concat(calls) == "ab", "stops at failure: " .. table.concat(calls))
check(prefs.migrated_ver == "0.0.10", "stamp below failed version, got " .. tostring(prefs.migrated_ver))

-- Next boot, still broken: a is skipped, b retried.
calls = {}
r = mig.run(list)
check(table.concat(calls) == "b" and prefs.migrated_ver == "0.0.10", "retry only the failed one")

-- Fixed: b and c run, stamp moves to the firmware version.
calls, broken = {}, false
r = mig.run(list)
check(not r.failed and r.ran == 2 and table.concat(calls) == "bc", "retry succeeds")
check(prefs.migrated_ver == "0.0.50", "stamped current after success")

-- Nothing runs once stamped.
calls = {}
mig.run(list)
check(#calls == 0, "no rerun after stamp")

-- First migration failing on a device with no stamp leaves it unstamped.
prefs, calls, broken = {}, {}, true
r = mig.run({ list[2], list[3] })
check(r.failed and prefs.migrated_ver == nil, "no stamp when the first migration fails")

-- Two migrations sharing the failed version are both retried.
prefs, calls = { migrated_ver = "0.0.5" }, {}
r = mig.run({ list[1], { version = "0.0.20", run = function() calls[#calls + 1] = "x" end }, list[2] })
check(prefs.migrated_ver == "0.0.10", "same-version sibling not stamped")

check(mig._version_lt("0.0.9", "0.0.10") and not mig._version_lt("0.1", "0.1.0"), "version_lt")

if failures > 0 then print(failures .. " failure(s)"); os.exit(1) end
print("migrations: all tests passed")
