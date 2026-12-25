-- UI restore after an unexpected reset (issue #384).
--
-- ezui.screen tells this service when the stack changes (push, pop,
-- replace) and when a screen's state may have changed (set_state, key
-- input). After a debounce the service stores two things, each only
-- when its bytes changed:
--   * flash, /fs/ui_state.txt (util.atomic_file): the stack above the
--     Desktop and non-sensitive per-screen state. Survives power loss.
--   * RTC memory (ez.system.rtc_stash_*): drafts and other typed text
--     from save_draft hooks, plus the crash-loop flag. Never in flash;
--     survives crashes and watchdog resets, gone after power loss.
--
-- Snapshot entry per screen above the root (Desktop):
--   m  module name for require(), or p = path for load_module()
--   a  the start state the screen was created with (copied in
--      screen.create, only when it is plain data and small)
--   s  optional save_state(inst) result (must not hold typed text)
--   f  focus index
-- A screen whose module can't be found, whose start state holds
-- functions, or whose def sets no_restore, ends the list there.
--
-- Opt-in hooks on a screen def:
--   save_state(inst) -> table   plain, non-sensitive data (flash)
--   restore_state(inst, t)      called after the screen was pushed
--   save_draft(inst) -> table   typed text (RTC memory only)
--   restore_draft(inst, t)      called after restore_state
--   no_restore = true           never restore this screen (or above it)
--
-- Boot (check_boot):
--   * crash resets (CRASH: panic, watchdogs, CPU lockup, brownout,
--     power glitch): restore at once, with drafts.
--   * power_on / external / usb (power switch, reset button, host
--     reset, power loss):
--     stay on the Desktop, which shows a "Resume: A > B" card. Opening
--     it restores the screens (without drafts). The offer is dropped,
--     and the snapshot cleared, when the user opens another screen or
--     after RESUME_MS.
--   * anything else (menu restart, OTA, Power off, first boot after a
--     flash): clear everything.
-- The flash snapshot carries ez.system.firmware_id(); the RTC stash is
-- checked for firmware, length and CRC in C++.
--
-- Crash-loop guard: restore() sets r = 1 in the RTC stash before it
-- pushes anything and clears it once the restored top screen has drawn
-- a frame and GUARD_MS have passed. r = 1 at a crash boot means skip.
--
-- Flash wear: the file is under 1 KB, written 0.5 s after a push/pop or
-- 3 s after a state change, only when it changed. Typing only touches
-- RTC memory. A heavy day is a few hundred small writes.

local M = {}

M.FILE      = "/fs/ui_state.txt"
M.OLD_MARK  = "/fs/ui_restoring"   -- marker file of an earlier build
M.PREF      = "ui_restore"          -- "1" (default) / "0"
M.VERSION   = 1
M.GUARD_MS  = 10000
M.RESUME_MS = 10 * 60 * 1000
M.STACK_DEBOUNCE_MS = 500
M.STATE_DEBOUNCE_MS = 3000
M.MAX_ARGS_BYTES  = 768
M.MAX_STATE_BYTES = 1024
M.MAX_DRAFT_BYTES = 512
M.STASH_CAP = 1536
M.MAX_DEPTH = 8

M.CRASH = {
    panic = true, int_wdt = true, task_wdt = true, wdt = true,
    brownout = true, power_glitch = true, cpu_lockup = true,
}
-- "usb" is a reset over the USB-Serial/JTAG port (esptool / RTS), which
-- is also what the reset line looks like on the T-Deck when driven by a
-- host. Treated like the reset button: offer, don't restore. A reset
-- right after flashing fails the firmware check instead.
M.POWER = { power_on = true, external = true, usb = true }

-- ---------------------------------------------------------------------
-- Plain-data encoder / decoder (Lua table literal)
-- ---------------------------------------------------------------------

local function enc(v, out, depth)
    local t = type(v)
    if t == "string" then
        out[#out + 1] = string.format("%q", v)
    elseif t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return false end
        if math.type and math.type(v) == "integer" then
            out[#out + 1] = string.format("%d", v)
        else
            out[#out + 1] = string.format("%.17g", v)
        end
    elseif t == "boolean" then
        out[#out + 1] = v and "true" or "false"
    elseif t == "table" then
        if depth > 6 then return false end
        out[#out + 1] = "{"
        -- Sort keys so equal tables encode to equal strings and the
        -- "changed since last write" check is reliable.
        local keys = {}
        for k in pairs(v) do
            local kt = type(k)
            if kt ~= "string" and kt ~= "number" then return false end
            keys[#keys + 1] = k
        end
        table.sort(keys, function(a, b)
            local ta, tb = type(a), type(b)
            if ta ~= tb then return ta == "number" end
            return a < b
        end)
        for _, k in ipairs(keys) do
            out[#out + 1] = "["
            if not enc(k, out, depth + 1) then return false end
            out[#out + 1] = "]="
            if not enc(v[k], out, depth + 1) then return false end
            out[#out + 1] = ","
        end
        out[#out + 1] = "}"
    else
        return false
    end
    return true
end

--- Encode plain data (strings, finite numbers, booleans, nested tables
--- with string/number keys) as a Lua literal. Returns nil for anything
--- else, or when the result is longer than max_bytes.
--- @function encode(v, max_bytes)
function M.encode(v, max_bytes)
    local out = {}
    if not enc(v, out, 0) then return nil end
    local s = table.concat(out)
    if max_bytes and #s > max_bytes then return nil end
    return s
end

-- Data-only parser for exactly what enc() writes: %q strings, integers,
-- %.17g numbers, true/false and {[k]=v,...} tables. No code is compiled
-- or run, so a damaged or hand-edited state file can only fail to parse.
local ESCAPES = { a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t",
                  v = "\v", ["\\"] = "\\", ['"'] = '"', ["'"] = "'", ["\n"] = "\n" }

local function parse_string(s, i)
    -- s:sub(i, i) == '"'
    local out = {}
    i = i + 1
    while true do
        local j = s:find('[\\"]', i)
        if not j then return nil end
        out[#out + 1] = s:sub(i, j - 1)
        if s:sub(j, j) == '"' then return table.concat(out), j + 1 end
        local c = s:sub(j + 1, j + 1)
        if ESCAPES[c] then
            out[#out + 1] = ESCAPES[c]
            i = j + 2
        elseif c == "\r" then
            out[#out + 1] = "\n"
            i = j + 2
            if s:sub(i, i) == "\n" then i = i + 1 end
        elseif c:match("%d") then
            local digits = s:match("^%d%d?%d?", j + 1)
            local n = tonumber(digits)
            if n > 255 then return nil end
            out[#out + 1] = string.char(n)
            i = j + 1 + #digits
        elseif c == "x" then
            local hex = s:match("^%x%x", j + 2)
            if not hex then return nil end
            out[#out + 1] = string.char(tonumber(hex, 16))
            i = j + 4
        else
            return nil
        end
    end
end

local parse_value

local function parse_table(s, i, depth)
    if depth > 7 then return nil end
    local t = {}
    i = i + 1
    while true do
        local c = s:sub(i, i)
        if c == "}" then return t, i + 1 end
        if c ~= "[" then return nil end
        local k, v
        k, i = parse_value(s, i + 1, depth + 1)
        if k == nil or (type(k) ~= "string" and type(k) ~= "number") then return nil end
        if s:sub(i, i + 1) ~= "]=" then return nil end
        v, i = parse_value(s, i + 2, depth + 1)
        if v == nil then return nil end
        t[k] = v
        if s:sub(i, i) ~= "," then return nil end
        i = i + 1
    end
end

parse_value = function(s, i, depth)
    local c = s:sub(i, i)
    if c == '"' then return parse_string(s, i) end
    if c == "{" then return parse_table(s, i, depth) end
    if s:sub(i, i + 3) == "true" then return true, i + 4 end
    if s:sub(i, i + 4) == "false" then return false, i + 5 end
    local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
    if num and num ~= "" and num ~= "-" then
        local v = math.tointeger(tonumber(num)) or tonumber(num)
        if v == nil then return nil end
        return v, i + #num
    end
    return nil
end

--- Decode a literal produced by encode(). Parses data only; returns nil
--- for anything encode() would not have written.
--- @function decode(s)
function M.decode(s)
    if type(s) ~= "string" or s == "" then return nil end
    local ok, v, nxt = pcall(parse_value, s, 1, 0)
    if not ok or v == nil or nxt ~= #s + 1 then return nil end
    return v
end

-- ---------------------------------------------------------------------
-- Snapshot
-- ---------------------------------------------------------------------

-- Screen defs -> module name. Weak keys so unloaded modules can go.
local _names = setmetatable({}, { __mode = "k" })

--- Find the require() name of a screen def by searching package.loaded.
--- @function module_name(def)
function M.module_name(def)
    if type(def) ~= "table" then return nil end
    local n = _names[def]
    if n ~= nil then return n or nil end
    for name, v in pairs(package.loaded) do
        if v == def and type(name) == "string" then
            _names[def] = name
            return name
        end
    end
    _names[def] = false
    return nil
end

--- Called by screen.create: copy of the start state as encoded text,
--- or false when it can't be restored.
--- @function capture_args(initial)
function M.capture_args(initial)
    if initial == nil then return "{}" end
    return M.encode(initial, M.MAX_ARGS_BYTES) or false
end

--- Build the snapshot for a stack (array of screen instances).
--- Returns the entry list and a parallel table of encoded drafts.
--- @function snapshot(stack, top_focus)
function M.snapshot(stack, top_focus)
    local list, drafts = {}, {}
    for i = 2, math.min(#stack, M.MAX_DEPTH + 1) do
        local inst = stack[i]
        local def = inst._def or {}
        if def.no_restore or def.restore_caller_focus then break end
        local e = {}
        if inst._src_path then
            e.p = inst._src_path
        else
            e.m = M.module_name(def)
        end
        if not (e.m or e.p) then break end
        if inst._args_enc == false then break end
        e.a = inst._args_enc or "{}"
        if def.save_state then
            local ok, t = pcall(def.save_state, inst)
            if ok and t ~= nil then e.s = M.encode(t, M.MAX_STATE_BYTES) end
        end
        if def.save_draft then
            local ok, t = pcall(def.save_draft, inst)
            if ok and t ~= nil then drafts[#list + 1] = M.encode(t, M.MAX_DRAFT_BYTES) end
        end
        local f = (i == #stack) and top_focus or inst._saved_focus
        if type(f) == "number" and f > 0 then e.f = f end
        e.t = type(inst.title) == "string" and inst.title:sub(1, 24) or nil
        list[#list + 1] = e
    end
    return list, drafts
end

--- Flash text for an entry list.
--- @function serialise(list, fw)
function M.serialise(list, fw)
    return M.encode({ v = M.VERSION, fw = fw or "", st = list })
end

--- RTC text: drafts plus the crash-loop flag. Drops drafts from the
--- top until it fits the stash.
--- @function serialise_rtc(drafts, restoring)
function M.serialise_rtc(drafts, restoring)
    local d = {}
    for k, v in pairs(drafts or {}) do d[k] = v end
    while true do
        local text = M.encode({ v = M.VERSION, r = restoring and 1 or nil, d = d })
        if text and #text <= M.STASH_CAP then return text end
        local top = 0
        for k in pairs(d) do if k > top then top = k end end
        if top == 0 then return nil end
        d[top] = nil
    end
end

--- Parse a flash snapshot. Returns the table or nil.
--- @function parse(text)
function M.parse(text)
    local t = M.decode(text)
    if type(t) ~= "table" or t.v ~= M.VERSION or type(t.st) ~= "table" then
        return nil
    end
    return t
end

local function parse_rtc(text)
    local t = M.decode(text)
    if type(t) ~= "table" or t.v ~= M.VERSION then return nil end
    if type(t.d) ~= "table" then t.d = {} end
    return t
end

--- Pure boot decision. Returns ("restore" | "offer" | nil, why).
--- @function decide(o)
function M.decide(o)
    if o.pref == "0" then return nil, "disabled" end
    local crash, power = M.CRASH[o.reason or ""], M.POWER[o.reason or ""]
    if not (crash or power) then return nil, "reset " .. tostring(o.reason) end
    if o.onboarding then return nil, "onboarding" end
    local t = o.saved
    if not t then return nil, "no snapshot" end
    if t.fw ~= (o.fw or "") then return nil, "firmware changed" end
    if #t.st == 0 then return nil, "empty" end
    if crash then
        if o.rtc and o.rtc.r then return nil, "crash loop" end
        return "restore", "crash"
    end
    return "offer", "power"
end

--- Text for the Desktop resume card, e.g. "Resume: Menu > #Public".
--- @function label(list)
function M.label(list)
    local names = {}
    for _, e in ipairs(list or {}) do
        local t = (e.t or e.m or e.p or "?"):gsub("[^\32-\126]", "")
        names[#names + 1] = t
    end
    local s = table.concat(names, " > ")
    if #s > 34 then s = "..." .. s:sub(-31) end
    return "Resume: " .. s
end

-- ---------------------------------------------------------------------
-- Writer (driven by ezui.screen)
-- ---------------------------------------------------------------------

local _due = nil          -- millis() when the next write is due
local _last_flash = nil   -- bytes of the last flash write
local _last_rtc = nil     -- bytes of the last RTC write
local _paused = false     -- set while restore() pushes screens
local _guard = nil        -- crash-loop guard { at = millis, drawn = bool }
local _offer = nil        -- { saved = t, until_ms = n } while the card shows
local _fw = nil
local _stack, _focus = nil, nil

local function fw_id()
    if _fw == nil then
        _fw = (ez.system.firmware_id and ez.system.firmware_id()) or ""
    end
    return _fw
end

local function enabled()
    return ez.storage.get_pref(M.PREF, "1") ~= "0"
end

local function schedule(delay)
    if _paused then return end
    local at = ez.system.millis() + delay
    if not _due or at < _due then _due = at end
end

local function rtc_write(text)
    if not text or text == _last_rtc then return false end
    if not ez.system.rtc_stash_set(text) then return false end
    _last_rtc = text
    return true
end

local function flash_write(text)
    if not text or text == _last_flash then return false end
    if not require("util.atomic_file").write(M.FILE, text) then return false end
    _last_flash = text
    return true
end

--- Drop the resume offer and everything saved.
--- @function clear()
function M.clear()
    _due = nil
    _offer = nil
    _last_flash, _last_rtc = nil, nil
    ez.system.rtc_stash_clear()
    for _, f in ipairs({ M.FILE, M.FILE .. ".tmp", M.OLD_MARK }) do
        if ez.storage.exists(f) then ez.storage.remove(f) end
    end
end

--- The stack changed (push / pop / replace). `inst` is a pushed screen.
--- @function note_stack(inst)
function M.note_stack(inst)
    -- Opening anything else while the resume card is up drops the offer.
    if _offer and inst and not (inst._def and inst._def.no_restore) then
        ez.log("[UIRestore] resume offer dropped (other screen opened)")
        M.clear()
    end
    schedule(M.STACK_DEBOUNCE_MS)
end

--- Some screen state may have changed (set_state, key input).
--- @function note_state()
function M.note_state()
    if _due then return end
    schedule(M.STATE_DEBOUNCE_MS)
end

--- Store the snapshot now; each store is written only when it changed.
--- @function write_now(stack, top_focus)
function M.write_now(stack, top_focus)
    _due = nil
    if not enabled() or _offer then return false end
    local list, drafts = M.snapshot(stack, top_focus)
    local a = flash_write(M.serialise(list, fw_id()))
    local b = rtc_write(M.serialise_rtc(drafts, _guard ~= nil))
    return a or b
end

--- Called every main-loop pass by ezui.screen. Cheap when idle.
--- @function tick(now, stack, top_focus)
function M.tick(now, stack, top_focus)
    _stack, _focus = stack, top_focus
    if _offer and now >= _offer.until_ms then
        ez.log("[UIRestore] resume offer expired")
        M.clear()
        local s = package.loaded["ezui.screen"]
        if s and s.invalidate then s.invalidate() end
    end
    -- The guard can expire on an idle screen that draws no more frames.
    if _guard and _guard.drawn then M.on_frame(now) end
    if not _due or _paused or now < _due then return end
    local ok, err = pcall(M.write_now, stack, top_focus)
    if not ok then ez.log("[UIRestore] write failed: " .. tostring(err)) end
end

-- ---------------------------------------------------------------------
-- Restore
-- ---------------------------------------------------------------------

--- Called by ezui.screen after each flushed frame.
--- @function on_frame(now)
function M.on_frame(now)
    if not _guard then return end
    if not _guard.drawn then _guard.drawn = true; _guard.at = now end
    if now - _guard.at >= M.GUARD_MS then
        _guard = nil
        if _stack then pcall(M.write_now, _stack, _focus) end
        ez.log("[UIRestore] restored stack is stable")
    end
end

--- @function guard_active()
function M.guard_active() return _guard ~= nil end

--- Read what was saved and decide. Returns (saved, mode, why) where
--- mode is "restore" (do it now) or "offer" (resume card); nil clears.
--- @function check_boot(opts)
function M.check_boot(opts)
    opts = opts or {}
    if ez.storage.exists(M.OLD_MARK) then ez.storage.remove(M.OLD_MARK) end
    local raw = require("util.atomic_file").read(M.FILE)
    local saved = raw and M.parse(raw) or nil
    local rraw = ez.system.rtc_stash_get()
    local rtc = rraw and parse_rtc(rraw) or nil
    local mode, why = M.decide({
        pref = ez.storage.get_pref(M.PREF, "1"),
        reason = ez.system.get_reset_reason and ez.system.get_reset_reason() or "unknown",
        onboarding = opts.onboarding,
        saved = saved,
        rtc = rtc,
        fw = fw_id(),
    })
    if not mode then
        M.clear()
        return nil, nil, why
    end
    _last_flash = raw
    if mode == "restore" then
        saved.drafts = rtc and rtc.d or {}
    else
        -- Power was lost: RTC content is not trustworthy and drafts are gone.
        ez.system.rtc_stash_clear()
        saved.drafts = {}
        _offer = { saved = saved, until_ms = ez.system.millis() + M.RESUME_MS }
    end
    return saved, mode, why
end

--- Resume card text, or nil when there is no offer.
--- @function offer_label()
function M.offer_label()
    return _offer and M.label(_offer.saved.st) or nil
end

--- Open the offered screens (Desktop resume card). Returns the count.
--- @function resume()
function M.resume()
    if not _offer then return 0 end
    local saved = _offer.saved
    _offer = nil
    return M.restore(saved)
end

local function load_def(e)
    if e.p then return load_module(e.p) end
    return require(e.m)
end

--- Push the screens from a snapshot. Must run in a coroutine when any
--- entry was opened by path. Stops at the first screen that fails.
--- @function restore(saved)
function M.restore(saved)
    local screen = require("ezui.screen")
    local focus = require("ezui.focus")
    local drafts = saved.drafts or {}
    _guard = { at = ez.system.millis(), drawn = false }
    rtc_write(M.serialise_rtc(drafts, true))
    _paused = true
    screen._quiet = true
    local count = 0
    for i, e in ipairs(saved.st) do
        local ok, err = pcall(function()
            local def = load_def(e)
            if type(def) ~= "table" or def.no_restore then error("not restorable") end
            local args = M.decode(e.a or "{}")
            if type(args) ~= "table" then error("bad args") end
            local inst = screen.create(def, args)
            inst._src_path = e.p
            screen.push(inst)
            if e.s and def.restore_state then
                local st = M.decode(e.s)
                if type(st) == "table" then def.restore_state(inst, st) end
            end
            if drafts[i] and def.restore_draft then
                local st = M.decode(drafts[i])
                if type(st) == "table" then def.restore_draft(inst, st) end
            end
            if e.f and #focus.chain > 0 then
                focus.index = math.max(1, math.min(e.f, #focus.chain))
                focus._update_marks()
            end
        end)
        if not ok then
            ez.log("[UIRestore] stop at " .. tostring(e.m or e.p) .. ": " .. tostring(err))
            break
        end
        count = count + 1
    end
    _paused = false
    screen._quiet = false
    schedule(M.STACK_DEBOUNCE_MS)
    ez.log("[UIRestore] restored " .. count .. " screen(s)")
    return count
end

return M
