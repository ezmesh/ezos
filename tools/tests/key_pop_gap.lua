-- Run from the repository root: lua tools/tests/key_pop_gap.lua
--
-- Issue #669: two quick Back presses must pop two screens. Only events
-- synthesised by key repeat (key["repeat"]) are held to the long pop
-- cooldown; separate presses need just the short bounce gap.
package.path = 'lua/?.lua;' .. package.path

local any
local amt = { __index = function() return any end, __call = function() return any end }
any = setmetatable({}, amt)
local function permissive(t) return setmetatable(t, { __index = function() return any end }) end

_G.ez = permissive({
    system = permissive({ millis = function() return 0 end }),
    storage = permissive({ get_pref = function(_, d) return d end }),
    log = function() end,
})
for _, m in ipairs({ "ezui.node", "ezui.focus", "ezui.theme", "ezui.dl" }) do
    package.loaded[m] = any
end

local screen = require("ezui.screen")

local failures = 0
local function check(c, m) if not c then failures = failures + 1; print("FAIL: " .. m) end end

local BACK = { special = "BACKSPACE", valid = true }
local HELD = { special = "BACKSPACE", valid = true, ["repeat"] = true }

screen.last_pop_time = 1000
check(not screen._pop_too_soon(BACK, 1000 + 120), "second tap 120 ms later pops")
check(screen._pop_too_soon(BACK, 1000 + 20), "bounce 20 ms later is ignored")
check(screen._pop_too_soon(HELD, 1000 + 120), "held-key repeat 120 ms later is ignored")
check(not screen._pop_too_soon(HELD, 1000 + screen.pop_cooldown_ms), "repeat after the cooldown pops")
check(not screen._pop_too_soon(nil, 1000 + 120), "nil key uses the short gap")

if failures > 0 then
    print(failures .. " failure(s)")
    os.exit(1)
end
print("key_pop_gap: ok")
