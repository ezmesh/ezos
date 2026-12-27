-- services.accessibility: input fallbacks for defective hardware, plus
-- the input-side accessibility options (issue #215).
--
-- Owns these prefs (all <= 15 chars, all in the lua_storage namespace so
-- the browser flasher can pre-seed them):
--
--   touch_off    int8   1 = ignore the touchscreen (dead / ghost touches)
--   tb_off       int8   1 = ignore trackball movement and click
--   nav_keys     string "auto" | "off" | "wasd" | "ijkl"
--                       Letter keys that stand in for the trackball
--                       outside text entry. "auto" = "wasd" while the
--                       trackball is off, otherwise off.
--   key_map      string Remap surviving keys, e.g. "v1 $=ENTER 0=BACK z=SYM".
--                       See parse_key_map() for the grammar. Targets that
--                       are a character, ENTER, BACK, SHIFT, ALT or SYM
--                       are applied in C++ by physical key position,
--                       before layer translation (ez.keyboard.set_key_map);
--                       the navigation targets are applied in Lua.
--   sticky_mods  int8   1 = one-shot Shift / Alt / Sym (C++ latch)
--   input_guard  int8   1 = ignore chattering keys, stop repeat of stuck keys
--                       (C++ filter in Keyboard::scanMatrix)
--   osk_on       int8   1 = on-screen action palette is available
--                       (Shift+Alt+O, the PALETTE key_map target, and
--                       Settings -> Accessibility)
--   toast_secs   int32  -1 = default 4 s / 8 s, 0 = until dismissed,
--                       N = N seconds
--
-- High contrast (`hi_contrast`) and strong focus (`focus_strong`) are
-- read by ezui.theme itself; this module only writes them.
--
-- apply() runs early in boot.lua, before the touch bridge subscribes and
-- before the first screen is pushed, so a pre-seeded device never sees a
-- ghost touch or trackball event.

local M = {}

M.PREF_TOUCH_OFF = "touch_off"
M.PREF_TB_OFF    = "tb_off"
M.PREF_NAV_KEYS  = "nav_keys"
M.PREF_KEY_MAP   = "key_map"
M.PREF_STICKY    = "sticky_mods"
M.PREF_TOAST     = "toast_secs"
M.PREF_GUARD     = "input_guard"
M.PREF_OSK       = "osk_on"
M.PREF_DETAIL    = "focus_detail"
M.PREF_CONTRAST  = "hi_contrast"
M.PREF_FOCUS     = "focus_strong"

M.NAV_OPTIONS = { "auto", "off", "wasd", "ijkl" }

-- Navigation presets. NEXT / PREV move focus linearly even when the
-- focused widget (slider, grid) would swallow arrow keys.
M.NAV_PRESETS = {
    wasd = { w = "UP", a = "LEFT", s = "DOWN", d = "RIGHT", e = "NEXT", q = "PREV" },
    ijkl = { i = "UP", j = "LEFT", k = "DOWN", l = "RIGHT", o = "NEXT", u = "PREV" },
}

-- Logical targets a key_map entry may name, besides a single character.
local TARGETS = {
    ENTER = true, BACK = true, UP = true, DOWN = true, LEFT = true,
    RIGHT = true, SPACE = true, ALT = true, SHIFT = true, SYM = true,
    MENU = true, NEXT = true, PREV = true, PALETTE = true,
}
M.KEY_MAP_TARGETS = { "ENTER", "BACK", "UP", "DOWN", "LEFT", "RIGHT",
                      "SPACE", "ALT", "SHIFT", "SYM", "MENU", "NEXT", "PREV", "PALETTE" }
-- Targets the C++ matrix scan resolves by physical position. Everything
-- else (arrows, menu, focus next/prev) is a post-translation Lua target.
local NATIVE_TARGETS = { ENTER = true, BACK = true, ALT = true,
                         SHIFT = true, SYM = true }
M.KEY_MAP_MAX_ENTRIES = 32
M.KEY_MAP_MAX_LEN     = 200

local cfg = {
    touch_off = false,
    tb_off    = false,
    nav       = "auto",
    key_map   = {},   -- Lua-side (navigation) targets only
    sticky    = false,
    guard     = false,
    osk       = false,
    detail    = false,
    toast     = -1,
}

-- Trip count last reported to the user by poll_guard().
local guard_trips = 0

local function pref_on(key)
    local v = ez.storage.get_pref(key, 0)
    return v == true or tonumber(v) == 1
end

--- Parse a key_map string. Grammar (whitespace-separated tokens):
---   [v1] <src>=<dst> ...
--- <src> is one printable ASCII character (the key that still works).
--- <dst> is one printable ASCII character, or a target name from
--- KEY_MAP_TARGETS (case-insensitive). A letter <src> matches both cases.
--- Returns (map, nil) or (nil, error_string). An empty or nil string
--- yields an empty map.
--- @function parse_key_map(s)
function M.parse_key_map(s)
    local map = {}
    if s == nil or s == "" then return map end
    if type(s) ~= "string" then return nil, "not a string" end
    if #s > M.KEY_MAP_MAX_LEN then return nil, "too long" end
    local n = 0
    local first = true
    for tok in s:gmatch("%S+") do
        if first and tok:lower() == "v1" then
            -- version tag; only v1 exists
        else
            local src, eq, dst = tok:sub(1, 1), tok:sub(2, 2), tok:sub(3)
            if eq ~= "=" or dst == "" then
                return nil, "bad entry '" .. tok .. "'"
            end
            local b = src:byte()
            if not b or b < 0x21 or b > 0x7E then
                return nil, "bad key in '" .. tok .. "'"
            end
            local target
            if #dst == 1 then
                local db = dst:byte()
                if db < 0x21 or db > 0x7E then
                    return nil, "bad target in '" .. tok .. "'"
                end
                target = dst
            else
                target = dst:upper()
                if not TARGETS[target] then
                    return nil, "unknown target '" .. dst .. "'"
                end
            end
            n = n + 1
            if n > M.KEY_MAP_MAX_ENTRIES then return nil, "too many entries" end
            map[src] = target
        end
        first = false
    end
    return map
end

--- Re-read every pref and push the hardware-facing ones into C++.
--- @function apply()
function M.apply()
    cfg.touch_off = pref_on(M.PREF_TOUCH_OFF)
    cfg.tb_off    = pref_on(M.PREF_TB_OFF)
    cfg.sticky    = pref_on(M.PREF_STICKY)
    cfg.guard     = pref_on(M.PREF_GUARD)
    cfg.osk       = pref_on(M.PREF_OSK)
    cfg.detail    = pref_on(M.PREF_DETAIL)

    local nav = ez.storage.get_pref(M.PREF_NAV_KEYS, "auto")
    if nav ~= "off" and not M.NAV_PRESETS[nav] then nav = "auto" end
    cfg.nav = nav

    local map, err = M.parse_key_map(ez.storage.get_pref(M.PREF_KEY_MAP, ""))
    if not map then
        ez.log("[Access] ignoring key_map: " .. tostring(err))
        map = {}
    end

    -- Split the map: character / ENTER / BACK / modifier targets go to
    -- the C++ scan (position based, before layer translation); the rest
    -- stays here and is applied to the translated key.
    local native, lua_map = {}, {}
    for src, dst in pairs(map) do
        if #dst == 1 or NATIVE_TARGETS[dst] then
            native[#native + 1] = { src = src, dst = dst }
        else
            lua_map[src] = dst
        end
    end
    cfg.key_map = lua_map
    if ez.keyboard.set_key_map then
        local accepted = ez.keyboard.set_key_map(native)
        if accepted < #native then
            ez.log(string.format("[Access] key_map: %d of %d entries name no usable key",
                accepted, #native))
        end
    end

    cfg.toast = tonumber(ez.storage.get_pref(M.PREF_TOAST, -1)) or -1

    if ez.touch and ez.touch.set_enabled then
        ez.touch.set_enabled(not cfg.touch_off)
    end
    if cfg.touch_off then
        local ok, ti = pcall(require, "ezui.touch_input")
        if ok and ti.reset_gesture then ti.reset_gesture() end
    end
    if ez.keyboard.set_trackball_enabled then
        ez.keyboard.set_trackball_enabled(not cfg.tb_off)
    end
    if ez.keyboard.set_sticky_modifiers then
        ez.keyboard.set_sticky_modifiers(cfg.sticky)
    end
    if ez.keyboard.set_input_guard then
        ez.keyboard.set_input_guard(cfg.guard)
    end
    guard_trips = 0
end

--- Persist one pref and re-apply. Booleans are stored as integer 0/1,
--- the same shape the flasher seeds. The key is removed first so a value
--- of a different NVS type (the flasher writes int8, set_pref writes
--- int32) can't survive alongside the new one.
--- @function set(key, value)
function M.set(key, value)
    if type(value) == "boolean" then value = value and 1 or 0 end
    if ez.storage.remove_pref then ez.storage.remove_pref(key) end
    ez.storage.set_pref(key, value)
    M.apply()
end

--- Return whether touch input is disabled in the applied configuration.
--- @function touch_off()
function M.touch_off()  return cfg.touch_off end
--- Return whether physical trackball input is disabled.
--- @function trackball_off()
function M.trackball_off() return cfg.tb_off end
--- Return whether the on-screen action palette is enabled.
--- @function osk_on()
function M.osk_on() return cfg.osk end
--- Return whether the enlarged focused-control readout is enabled.
--- @function focus_detail()
function M.focus_detail() return cfg.detail end
--- Return whether the keyboard fault filter is enabled.
--- @function guard_on()
function M.guard_on() return cfg.guard end

--- Per-frame check of the keyboard fault filter: posts one notification
--- each time it starts ignoring a key. Cheap when the guard is off.
--- @function poll_guard()
function M.poll_guard()
    if not cfg.guard or not ez.keyboard.get_input_guard then return end
    local g = ez.keyboard.get_input_guard()
    if g.trips > guard_trips then
        guard_trips = g.trips
        require("services.notifications").post({
            title = "Faulty key ignored",
            body = "Keys: " .. (g.keys ~= "" and g.keys or "?")
                .. ". Reset under Settings > Accessibility.",
            source = "system",
        })
    elseif g.trips < guard_trips then
        guard_trips = g.trips
    end
end

--- Return whether one-shot hardware modifiers are enabled.
--- @function sticky()
function M.sticky() return cfg.sticky end
--- Return the saved navigation mode: auto, off, wasd or ijkl.
--- @function nav_setting()
function M.nav_setting() return cfg.nav end
--- Return the configured toast duration in seconds (-1 default, 0 persistent).
--- @function toast_secs()
function M.toast_secs() return cfg.toast end

--- Name of the navigation preset in effect, or nil.
--- @function nav_preset()
function M.nav_preset()
    if cfg.nav == "auto" then
        return cfg.tb_off and "wasd" or nil
    end
    if M.NAV_PRESETS[cfg.nav] then return cfg.nav end
    return nil
end

-- Copy a key event so translation never mutates the table C++ handed us.
local function copy_key(key)
    return {
        valid = true, character = key.character, special = key.special,
        shift = key.shift, ctrl = key.ctrl, alt = key.alt, fn = key.fn,
        ["repeat"] = key["repeat"],
    }
end

local SPECIAL_FOR = {
    ENTER = "ENTER", BACK = "BACKSPACE", UP = "UP", DOWN = "DOWN",
    LEFT = "LEFT", RIGHT = "RIGHT",
    NEXT = "FOCUS_NEXT", PREV = "FOCUS_PREV", PALETTE = "PALETTE",
}

-- Turn `key` into the event `target` names, keeping modifier flags.
local function retarget(key, target)
    local k = copy_key(key)
    if SPECIAL_FOR[target] then
        k.character = nil
        k.special = SPECIAL_FOR[target]
    elseif target == "SPACE" then
        k.character, k.special = " ", nil
    else  -- MENU
        k.character, k.special, k.alt, k.shift = "m", nil, true, false
    end
    return k
end

--- First input stage, applied to every key straight after
--- ez.keyboard.read(): the Lua-side key_map targets (arrows, space, menu,
--- focus next/previous). Character / ENTER / BACK / modifier targets were
--- already resolved by position in the C++ matrix scan.
--- @function translate_raw(key)
function M.translate_raw(key)
    if key.character and next(cfg.key_map) then
        local ch = key.character
        local target = cfg.key_map[ch]
        if not target and ch:match("%a") then
            target = cfg.key_map[ch:lower()] or cfg.key_map[ch:upper()]
        end
        if target then return retarget(key, target) end
    end
    return key
end

--- Second stage, applied just before focus routing: navigation keys.
--- Only bare (unmodified) letters are translated, and never while a text
--- field is being edited or on screens that declare `text_entry = true`
--- (raw-typing screens such as the text editor and terminal).
--- @function translate_nav(key, inst)
function M.translate_nav(key, inst)
    local preset = M.nav_preset()
    if not preset or not key.character or key.alt or key.ctrl or key.shift then
        return key
    end
    local focus = require("ezui.focus")
    if focus.editing then return key end
    if inst and inst._def and inst._def.text_entry then return key end
    local target = M.NAV_PRESETS[preset][key.character]
    if not target then return key end
    return retarget(key, target)
end

--- Short status-bar tag: "nav" while a navigation preset is active, plus
--- the letters of any latched modifier (A = Alt, S = Shift, Y = Sym).
--- Returns nil when there is nothing to show.
--- @function status_tag()
function M.status_tag()
    local parts = ""
    if M.nav_preset() then parts = "nav" end
    local a, s, y = false, false, false
    if ez.keyboard.get_latched_modifiers then
        local m = ez.keyboard.get_latched_modifiers()
        a, s, y = m.alt, m.shift, m.sym
    end
    local mods = (s and "S" or "") .. (a and "A" or "") .. (y and "Y" or "")
    if mods ~= "" then
        parts = (parts ~= "" and (parts .. " ") or "") .. "+" .. mods
    end
    if parts == "" then return nil end
    return parts
end


--- @pref touch_off
--- Integer 0/1, default 0: disable touchscreen.

--- @pref tb_off
--- Integer 0/1, default 0: disable trackball.

--- @pref nav_keys
--- auto (default), off, wasd or ijkl navigation preset.

--- @pref key_map
--- Remap grammar v1 SRC=DST tokens; default empty.

--- @pref input_guard
--- Integer 0/1, default 0: ignore chattering keys.

--- @pref osk_on
--- Integer 0/1, default 0: on-screen action palette.

--- @pref focus_detail
--- Integer 0/1, default 0: enlarged focused-control readout.

--- @pref sticky_mods
--- Integer 0/1, default 0: one-shot hardware modifiers.

--- @pref toast_secs
--- Integer seconds: -1 default, 0 persistent, positive timeout.

return M
