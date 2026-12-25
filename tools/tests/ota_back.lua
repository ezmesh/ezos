-- Run from the repository root: lua tools/tests/ota_back.lua
--
-- Issue #443: Back on the firmware update screen during an install must
-- not leave update mode, the "ota" wakelock or paused Bluetooth behind.
-- Drives the real screens/settings/firmware_update.lua and
-- services/update_mode.lua against stubbed ez.* / ezui modules.
package.path = 'lua/?.lua;' .. package.path

local any
local amt = { __index = function() return any end, __call = function() return any end }
any = setmetatable({}, amt)
local function permissive(t) return setmetatable(t, { __index = function() return any end }) end

-- Bus with synchronous publish so ota/progress can be simulated.
local subs, next_sub = {}, 0
local function publish(topic, data)
    local list = {}
    for id, s in pairs(subs) do if s.topic == topic then list[#list + 1] = { id, s.fn } end end
    for _, e in ipairs(list) do if subs[e[1]] then e[2](topic, data) end end
end
local confirm_calls = {}
_G.ez = permissive({
    bus = { subscribe = function(t, fn) next_sub = next_sub + 1; subs[next_sub] = { topic = t, fn = fn }; return next_sub end,
            unsubscribe = function(id) subs[id] = nil end },
    system = permissive({ get_free_heap = function() return 1000 end, millis = function() return 0 end }),
    display = permissive({ flush_stats = function() return { dma = false } end }),
    ota = permissive({ pending_partition = function() return nil end,
                       confirm_system_write = function(c) confirm_calls[#confirm_calls + 1] = c; return { ok = true } end }),
    storage = permissive({ get_pref = function(_, d) return d end }),
    log = function() end,
})

local wakelocks, ble_paused, wifi_holds = {}, false, {}
package.loaded["ezui.screen"] = permissive({
    stack = {},
    acquire_wakelock = function(t) wakelocks[t] = true end,
    release_wakelock = function(t) wakelocks[t] = nil end,
})
package.loaded["services.ble_companion"] = {
    pause = function() if ble_paused then return false end; ble_paused = true; return true end,
    resume = function() ble_paused = false end,
}
package.loaded["services.wifi_power"] = {
    need = function(t) wifi_holds[t] = true end, release = function(t) wifi_holds[t] = nil end,
}
package.loaded["ezui"] = any
package.loaded["ezui.dialog"] = any
package.loaded["screens.settings.whats_new"] = any
package.loaded["engine.audio_engine"] = { stop = function() end }
package.loaded["services.update_check"] = permissive({ CHANNELS = { { tag = "main", label = "main" } } })

local update_mode = require("services.update_mode")
local FW = require("screens.settings.firmware_update")

local failures = 0
local function check(c, m) if not c then failures = failures + 1; print("FAIL: " .. m) end end

local function new_screen(state)
    local inst = setmetatable({ _state = state }, { __index = FW })
    inst.set_state = function(self, t) for k, v in pairs(t) do self._state[k] = v end end
    inst.get_state = function(self) return self._state end
    return inst
end
local BACK = { special = "BACKSPACE" }

-- Busy download: Back is refused and nothing is released.
local s = new_screen({ manifest = {}, installing = true, progress_phase = "write" })
s:on_enter()
update_mode.enter(s)
check(s:handle_key(BACK) == "handled", "Back refused while writing")
check(s._state.back_blocked == true, "refusal is shown")
check(update_mode.is_active() and wakelocks.ota and ble_paused and wifi_holds.fw_screen,
    "update mode, wakelock, BLE pause and WiFi hold kept while busy")

-- Screen closed anyway (fault / exit) mid-download: cleanup waits for the end.
s:on_exit()
check(update_mode.is_active() and wakelocks.ota and ble_paused and wifi_holds.fw_screen,
    "forced exit mid-download keeps the download's resources")
publish("ota/progress", { phase = "error", error = "x" })
check(not update_mode.is_active() and not wakelocks.ota, "error ends update mode, wakelock released")
check(not ble_paused and not wifi_holds.fw_screen, "deferred BLE resume and WiFi release ran")

-- Successful download then Back: wakelock released on leaving the screen.
s = new_screen({ manifest = {}, installing = true, progress_phase = "write" })
s:on_enter(); update_mode.enter(s)
publish("ota/progress", { phase = "end", bytes = 10 })
check(not wakelocks.ota, "end releases the wakelock")
check(s:handle_key(BACK) == "pop", "Back allowed after end")
s:on_exit()
check(not update_mode.is_active() and not ble_paused and not wifi_holds.fw_screen, "clean after end + Back")

-- Back at the confirm prompt cancels it and leaves update mode.
confirm_calls = {}
s = new_screen({ manifest = {}, installing = true, progress_phase = "write" })
s:on_enter(); update_mode.enter(s)
publish("ota/progress", { phase = "confirm", bootloader_differs = true })
check(update_mode.is_active(), "confirm keeps update mode")
check(s:handle_key(BACK) == "pop" and confirm_calls[1] == "cancel", "Back at confirm cancels")
s:on_exit()
check(not update_mode.is_active() and not wakelocks.ota and not ble_paused, "clean after confirm + Back")

-- Idle screen: Back pops and leaves nothing behind.
s = new_screen({ manifest = {} })
s:on_enter()
check(s:handle_key(BACK) == "pop", "Back pops when idle")
s:on_exit()
check(not ble_paused and not wifi_holds.fw_screen and next(subs) == nil, "idle exit is clean")

if failures > 0 then print(failures .. " failure(s)"); os.exit(1) end
print("ota_back: all tests passed")
