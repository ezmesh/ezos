-- UI restore after an unexpected reset (issue #384).
--
-- ezui.screen tells this service when the stack changes (push, pop,
-- replace) and when a screen's state may have changed (set_state, key
-- input). The service then writes a small snapshot of the stack to
-- LittleFS, at most once per debounce window and only when the bytes
-- differ from the last write. At boot, after a crash, brownout,
-- watchdog or power cut, boot.lua calls restore() to push the saved
-- screens back above the Desktop.
--
-- Snapshot, per screen above the root (Desktop):
--   m  module name for require(), or p = path for load_module()
--   a  the initial state the screen was created with (a deep copy taken
--      in screen.create, only when it is plain data and small)
--   s  optional result of the def's save_state(inst) hook
--   f  focus index
-- A screen whose module can't be found, whose start state holds
-- functions or userdata, or whose def sets no_restore, is left out,
-- along with every screen above it: those usually depend on the one
-- below (a dialog over its caller).
--
-- Opt-in hooks on a screen def:
--   save_state(inst) -> table   plain data, kept small
--   restore_state(inst, t)      called after the screen was pushed
--   no_restore = true           never restore this screen (or above it)
--
-- Boot decision (should_restore): restore only for reset reasons that
-- mean "the user didn't ask for this" (see UNEXPECTED), only when the
-- snapshot came from the same firmware image (ez.system.firmware_id),
-- only when the pref is on, and never when the crash-loop marker is
-- still present. Deliberate restarts (menu, OTA, terminal) are reset
-- reason "software" and power off is "deepsleep", so both skip. Any
-- boot that does not restore deletes the snapshot.
--
-- Crash-loop guard: restore() creates MARK_FILE before it pushes
-- anything. It is removed once the restored top screen has drawn a
-- frame and GUARD_MS have passed. A reset inside that window leaves the
-- marker, so the next boot skips restoring and lands on the Desktop.
--
-- Flash wear: the file is a few hundred bytes. Stack changes are
-- written STACK_DEBOUNCE_MS after the last change, state changes
-- STATE_DEBOUNCE_MS after, and a write happens only when the encoded
-- snapshot changed. A heavy day of 300 screen changes plus 300 edits
-- is about 600 writes of < 1 KB, well inside what LittleFS's wear
-- levelling spreads over the 1.5 MB data partition.

local M = {}

M.FILE      = "/fs/ui_state.txt"
M.MARK_FILE = "/fs/ui_restoring"
M.PREF      = "ui_restore"      -- "1" (default) / "0"
M.VERSION   = 1
M.GUARD_MS  = 10000
M.STACK_DEBOUNCE_MS = 500
M.STATE_DEBOUNCE_MS = 3000
M.MAX_ARGS_BYTES  = 768
M.MAX_STATE_BYTES = 1024
M.MAX_DEPTH = 8

M.UNEXPECTED = {
    power_on = true, external = true, panic = true, int_wdt = true,
    task_wdt = true, wdt = true, brownout = true, power_glitch = true,
    cpu_lockup = true,
}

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
function M.encode(v, max_bytes)
    local out = {}
    if not enc(v, out, 0) then return nil end
    local s = table.concat(out)
    if max_bytes and #s > max_bytes then return nil end
    return s
end

--- Decode a literal produced by encode(). Runs in an empty environment,
--- so the text can only build tables.
function M.decode(s)
    if type(s) ~= "string" or s == "" then return nil end
    local fn = load("return " .. s, "=ui_state", "t", {})
    if not fn then return nil end
    local ok, v = pcall(fn)
    if not ok then return nil end
    return v
end

-- ---------------------------------------------------------------------
-- Snapshot
-- ---------------------------------------------------------------------

-- Screen defs -> module name. Weak keys so unloaded modules can go.
local _names = setmetatable({}, { __mode = "k" })

--- Find the require() name of a screen def by searching package.loaded.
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
function M.capture_args(initial)
    if initial == nil then return "{}" end
    return M.encode(initial, M.MAX_ARGS_BYTES) or false
end

--- Build the snapshot table for a stack (array of screen instances).
--- `top_focus` is the focus index of the top screen.
function M.snapshot(stack, top_focus)
    local list = {}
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
        local f = (i == #stack) and top_focus or inst._saved_focus
        if type(f) == "number" and f > 0 then e.f = f end
        list[#list + 1] = e
    end
    return list
end

--- Serialise a snapshot list with the firmware id.
function M.serialise(list, fw)
    return M.encode({ v = M.VERSION, fw = fw or "", st = list })
end

--- Parse a snapshot file. Returns the table or nil.
function M.parse(text)
    local t = M.decode(text)
    if type(t) ~= "table" or t.v ~= M.VERSION or type(t.st) ~= "table" then
        return nil
    end
    return t
end

--- Pure boot decision. Returns (bool, why).
function M.should_restore(o)
    if o.pref == "0" then return false, "disabled" end
    if o.marker then return false, "crash loop" end
    if not M.UNEXPECTED[o.reason or ""] then return false, "reset " .. tostring(o.reason) end
    if o.locked_onboarding then return false, "onboarding" end
    local t = o.saved
    if not t then return false, "no snapshot" end
    if t.fw ~= (o.fw or "") then return false, "firmware changed" end
    if #t.st == 0 then return false, "empty" end
    return true, "ok"
end

-- ---------------------------------------------------------------------
-- Writer (driven by ezui.screen)
-- ---------------------------------------------------------------------

local _due = nil          -- millis() when the next write is due
local _last_written = nil -- bytes of the last write (or file content)
local _paused = false     -- set while restore() pushes screens
local _fw = nil
local _guard = nil        -- crash-loop guard { at = millis, drawn = bool }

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

--- The stack changed (push / pop / replace).
function M.note_stack() schedule(M.STACK_DEBOUNCE_MS) end

--- Some screen state may have changed (set_state, key input).
function M.note_state()
    if _due then return end
    schedule(M.STATE_DEBOUNCE_MS)
end

--- Write the snapshot now if it differs from the last one.
function M.write_now(stack, top_focus)
    _due = nil
    if not enabled() then return false end
    local text = M.serialise(M.snapshot(stack, top_focus), fw_id())
    if not text or text == _last_written then return false end
    local tmp = M.FILE .. ".tmp"
    if not ez.storage.write_file(tmp, text) then return false end
    if ez.storage.exists(M.FILE) then ez.storage.remove(M.FILE) end
    if not ez.storage.rename(tmp, M.FILE) then return false end
    _last_written = text
    return true
end

--- Called every main-loop pass by ezui.screen. Cheap when idle.
function M.tick(now, stack, top_focus)
    -- The guard can expire on an idle screen that draws no more frames.
    if _guard and _guard.drawn then M.on_frame(now) end
    if not _due or _paused or now < _due then return end
    local ok, err = pcall(M.write_now, stack, top_focus)
    if not ok then ez.log("[UIRestore] write failed: " .. tostring(err)) end
end

--- Delete the snapshot (clean shutdown, disabled, or not restoring).
function M.clear()
    _due = nil
    _last_written = nil
    if ez.storage.exists(M.FILE) then ez.storage.remove(M.FILE) end
end

-- ---------------------------------------------------------------------
-- Restore (boot)
-- ---------------------------------------------------------------------

--- Called by ezui.screen after each flushed frame.
function M.on_frame(now)
    if not _guard then return end
    if not _guard.drawn then _guard.drawn = true; _guard.at = now end
    if now - _guard.at >= M.GUARD_MS then
        _guard = nil
        if ez.storage.exists(M.MARK_FILE) then ez.storage.remove(M.MARK_FILE) end
        ez.log("[UIRestore] restored stack is stable")
    end
end

function M.guard_active() return _guard ~= nil end

--- Read the snapshot and decide. Removes the file and marker whenever
--- the answer is no, so the next boot starts clean.
function M.check_boot(opts)
    opts = opts or {}
    local marker = ez.storage.exists(M.MARK_FILE)
    local raw = ez.storage.exists(M.FILE) and ez.storage.read_file(M.FILE) or nil
    local saved = raw and M.parse(raw) or nil
    local ok, why = M.should_restore({
        pref = ez.storage.get_pref(M.PREF, "1"),
        marker = marker,
        reason = ez.system.get_reset_reason and ez.system.get_reset_reason() or "unknown",
        locked_onboarding = opts.onboarding,
        saved = saved,
        fw = fw_id(),
    })
    if not ok then
        if marker then ez.storage.remove(M.MARK_FILE) end
        M.clear()
        return nil, why
    end
    _last_written = raw
    return saved, why
end

local function load_def(e)
    if e.p then return load_module(e.p) end
    return require(e.m)
end

--- Push the screens from a snapshot. Must run in a coroutine when any
--- entry was opened by path. Stops at the first screen that fails.
function M.restore(saved)
    local screen = require("ezui.screen")
    local focus = require("ezui.focus")
    ez.storage.write_file(M.MARK_FILE, "1")
    _guard = { at = ez.system.millis(), drawn = false }
    _paused = true
    screen._quiet = true
    local count = 0
    for _, e in ipairs(saved.st) do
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
