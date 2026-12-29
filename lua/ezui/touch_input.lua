-- ezui.touch_input -- global touch -> widget bridge.
--
-- Hooked once at boot from boot.lua. Subscribes to the touch/down,
-- touch/move, and touch/up bus topics and turns single-finger taps
-- into widget activations on whichever focusable node sits under the
-- down point. With this loaded, every list_item / button across the
-- entire OS becomes tappable at no per-screen cost.
--
-- Behaviour:
--   * touch/down  -- cache (x, y, ms). Walk the active screen's focus
--                    chain to find the focusable node whose layout
--                    rectangle contains the point. If we find one,
--                    move focus there immediately so the highlight
--                    follows the finger (mirrors how a press on a
--                    real button looks).
--   * touch/move  -- cancel the tap if the finger has moved further
--                    than TAP_SLOP pixels from the down point. The
--                    user is probably scrolling / dragging, not
--                    tapping. (Vertical drag-to-scroll is handled
--                    here too, walking up to the nearest scroll
--                    ancestor of the down-target.)
--   * touch/up    -- if the down was on a focusable, the finger
--                    didn't drift, and the lift happened within
--                    TAP_HOLD_MS, fire the node's on_activate.
--
-- Screens that need finer-grained touch (Paint canvas, Editor, the
-- map widget) bypass this helper by subscribing to the bus topics
-- directly. The helper only consumes events when it can resolve them
-- to a focusable widget, so per-screen subscribers still see every
-- event.

local node_mod = require("ezui.node")
local focus    = require("ezui.focus")

local M = {}

-- Pixel slack before a tap becomes a drag. Capacitive panels jitter a
-- few pixels even when the user thinks the finger is still, so 0 is
-- too tight; 12 is comfortable without making intentional drags feel
-- sticky.
local TAP_SLOP    = 12
-- Maximum down-to-up window for an activation. Beyond this we assume
-- the user changed their mind and don't fire.
local TAP_HOLD_MS = 600
-- One-finger drag inside a scroll container moves the offset by this
-- multiplier of the y-delta. 1.0 keeps content under the finger.
local DRAG_SCALE  = 1.0

-- Touch-mode minimum target height (in px). Widgets that participate
-- in tap activation (list_item, button, ...) consult this from their
-- measure() so each row is large enough to land a finger on without
-- guessing. Lives here rather than in theme.lua so the bridge and the
-- widgets agree on a single number; widgets read it as
-- `require("ezui.touch_input").MIN_TARGET_H`.
local MIN_TARGET_H = 32

-- Pending tap state. Kept module-local because the device is single
-- user; only one finger can have an in-flight tap at a time.
local _pending = nil

-- Contacts currently down, keyed by GT911 track id ({ x, y }), and
-- their count. Lets the bridge tell a second finger from a new
-- gesture: before this, a second touch/down replaced _pending and its
-- lift fired a tap. Reset whenever a touch/down starts a fresh
-- gesture (_pending == nil), so a contact whose touch/up was never
-- posted (touch disabled mid-gesture, swallowed by lock) cannot make
-- later single touches look like multi-touch.
local _points = {}
local _point_count = 0

local function track_id(data)
    return data.id or 0
end

-- Snapshot of the current contacts as an array sorted by track id, so
-- the "first two fingers" a widget sees are stable across events.
local function points_list()
    local ids = {}
    for id in pairs(_points) do ids[#ids + 1] = id end
    table.sort(ids)
    local out = {}
    for i, id in ipairs(ids) do
        local p = _points[id]
        out[i] = { id = id, x = p.x, y = p.y }
    end
    return out
end

-- Route a multi-touch update to the widget that owns the gesture.
-- Widgets opt in by defining on_touch_multi(node, points); points is
-- empty on the final lift. Widgets without it simply stop receiving
-- events once a second finger lands (the gesture is cancelled).
local function dispatch_multi(p)
    if not (p and p.owns_touch and p.node) then return end
    local h = node_mod.handler(p.node.type)
    if h and h.on_touch_multi then
        h.on_touch_multi(p.node, points_list())
        require("ezui.screen").invalidate()
    end
end

local kinetic = require("util.kinetic")

-- Running fling after a drag-to-scroll, or nil. Fields: get / set /
-- max (offset accessors for the scrolled thing), v (px/ms, positive =
-- offset grows), ms (last advance), inst (screen instance it belongs
-- to; a screen change stops it).
local _fling = nil

-- Pref `scroll_fling` ("0" turns momentum off), read once at load and
-- refreshed by set_fling_enabled() so the per-frame path reads no NVS.
local _fling_on = not (ez and ez.storage and ez.storage.get_pref
    and tostring(ez.storage.get_pref("scroll_fling", "1")) == "0")

--- Stop a running fling at its current offset. Called on every
--- touch/down and every key or trackball event (screen.handle_input).
--- @function stop_fling()
function M.stop_fling()
    _fling = nil
end

--- Start a fling with release velocity `v` (px/ms). `get()` returns the
--- current offset, `set(off)` applies one, `max()` returns the largest
--- allowed offset (the smallest is 0). Screens with their own drag code
--- (the menu tab strip) use this; the bridge's scroll containers go
--- through it too. Ignored when momentum is off or `v` is 0.
--- @function start_fling(v, get, set, max)
function M.start_fling(v, get, set, max)
    if not _fling_on or not v or v == 0 then return end
    local scr = require("ezui.screen")
    _fling = { v = v, ms = ez.system.millis(), inst = scr.peek(),
               get = get, set = set, max = max }
    scr.invalidate()
end

--- True while a fling is running.
--- @function fling_active()
function M.fling_active()
    return _fling ~= nil
end

--- Turn momentum scrolling on or off and persist it as `scroll_fling`.
--- @function set_fling_enabled(on)
function M.set_fling_enabled(on)
    _fling_on = on and true or false
    if not _fling_on then _fling = nil end
    if ez and ez.storage and ez.storage.set_pref then
        ez.storage.set_pref("scroll_fling", _fling_on and "1" or "0")
    end
end

--- True when momentum scrolling is enabled.
--- @function fling_enabled()
function M.fling_enabled()
    return _fling_on
end

--- Advance the running fling to `now` (ms). Called by screen.update()
--- once per pass; invalidates the screen while the content moves.
--- Returns true while the fling continues, so the caller keeps frames
--- coming; false once it has stopped (and the loop may idle again).
--- @function tick_fling(now)
function M.tick_fling(now)
    local f = _fling
    if not f then return false end
    local scr = require("ezui.screen")
    if scr.peek() ~= f.inst then _fling = nil; return false end
    local cur = f.get()
    local off, v, running = kinetic.step(cur, f.v, now - f.ms,
        0, math.max(0, f.max()))
    f.v, f.ms = v, now
    off = math.floor(off + 0.5)
    if off ~= cur then
        f.set(off)
        scr.invalidate()
    end
    if not running then _fling = nil end
    return running
end

-- Trackball-active touch deadzone at the screen bottom.
--
-- The trackball ball sits directly below the touchscreen. While the
-- user is scrolling with the trackball, the same thumb sometimes
-- slips off the ball onto the bottom strip of the panel mid-gesture;
-- that slip lands as a real touch/down and yanks focus to whatever
-- widget sat at the bottom of the screen. Drop any touch/down whose
-- y falls inside the bottom DEADZONE_PX while the trackball has been
-- active within the last DEADZONE_WINDOW_MS. After the window
-- expires the strip becomes tappable again, so screens that legit
-- use the bottom edge for actions still work outside of trackball
-- gestures.
local DEADZONE_PX        = 24
local DEADZONE_WINDOW_MS = 1500

-- ---------------------------------------------------------------------------
-- Mouse mode
-- ---------------------------------------------------------------------------
-- An optional global mode that turns the touch panel into a relative
-- pointing device, like a laptop trackpad. A crosshair cursor is drawn
-- on top of every screen at (M.cursor_x, M.cursor_y); a touch + drag
-- moves the cursor by the same delta the finger travelled, and a tap
-- (touch + lift without significant movement) fires a click at the
-- cursor's CURRENT position rather than where the finger landed. Use
-- it to hit small targets that are hard to land a finger on directly,
-- or for users who find absolute touch confusing.
--
-- Tradeoff: in this mode finger-drag-driven gestures (slider scrub,
-- paint canvas freehand, scroll-by-drag) no longer work because the
-- panel is interpreted as relative. Single-tap activations and the
-- keyboard / trackball interactions are unaffected.
local _mouse_pending  = nil
local _theme          = nil
local function theme()
    -- Lazy require: this module is required from boot.lua before the
    -- theme has had a chance to settle, and we only need theme at
    -- render time.
    if not _theme then _theme = require("ezui.theme") end
    return _theme
end

M.mouse_mode = false
M.cursor_x   = 160   -- screen centre, updated on enable + during drag
M.cursor_y   = 120

local function rect_contains(n, x, y)
    if not n._x or not n._y then return false end
    return x >= n._x and x < n._x + (n._aw or 0)
       and y >= n._y and y < n._y + (n._ah or 0)
end

-- True when (x, y) lies inside the visible part of every scroll
-- viewport that contains `n`. Rows scrolled out of a list keep live
-- layout rects (they are drawn under the clip rect), which can overlap
-- the status bar, the hint bar or other widgets; without this check a
-- tap there fired the hidden row (issue #457). The rects themselves are
-- already in scrolled screen coordinates (the scroll draws its content
-- at y - offset), so only the clip needs checking here.
local function inside_viewports(n, x, y)
    local s = n._scroll_parent
    while s do
        if not rect_contains(s, x, y) then return false end
        if s._clip_top and y < s._y + s._clip_top then return false end
        s = s._outer_scroll
    end
    return true
end


local function walk_focus_chain_for_point(x, y)
    -- The focus module already collected every focusable in the
    -- active screen tree, with each node's layout rect (_x/_y/_aw/_ah)
    -- recorded by the most recent draw pass. Walk in reverse so the
    -- topmost (most-recently drawn) candidate wins on overlap, which
    -- matches what the user sees.
    local chain = focus.chain
    if not chain then return nil end
    for i = #chain, 1, -1 do
        local n = chain[i]
        if rect_contains(n, x, y) and inside_viewports(n, x, y) then return n, i end
    end
    return nil
end
M._hit_test = walk_focus_chain_for_point  -- host tests (tools/tests/touch_scroll_hit.lua)

-- Find a scroll container whose drawn rectangle contains the point.
-- Used when the down event landed on a non-focusable area (padding
-- between rows, a section header) so we still know which scroll to
-- drag. The focus chain stores `_scroll_parent` for every focusable;
-- we collect those into a unique set so we don't have to walk the
-- whole tree on every touch.
local function scroll_under_point(x, y)
    local chain = focus.chain
    if not chain then return nil end
    local seen = {}
    for _, n in ipairs(chain) do
        local s = n._scroll_parent
        if s and not seen[s] then
            seen[s] = true
            if rect_contains(s, x, y) then return s end
        end
    end
    return nil
end

local function set_focus_to(idx)
    if not idx or idx == focus.index then return end
    focus.index = idx
    if focus._update_marks then focus._update_marks() end
    require("ezui.screen").invalidate()
end

local function fire_activate(n)
    local h = node_mod.handler(n.type)
    if not h or not h.on_activate then return false end
    -- on_activate is normally called with a synthetic key=ENTER. The
    -- list_item / button handlers don't read key fields beyond the
    -- presence check, so an empty table is enough.
    h.on_activate(n, { special = "ENTER", source = "touch" })
    require("ezui.screen").invalidate()
    return true
end

-- Synthesise a tap at (sx, sy) using the same focus-chain + activate
-- path the direct-mode tap does. Used by mouse mode on touch/up to
-- click at the current cursor position rather than the finger
-- position.
local function tap_at(sx, sy)
    local hit, idx = walk_focus_chain_for_point(sx, sy)
    if hit and idx then
        set_focus_to(idx)
        fire_activate(hit)
    end
end

-- Long-press threshold. A touch held this long with little drift
-- before being released fires touch/long_press instead of touch/tap.
-- 450 ms is roughly the system standard (Android, iOS) -- short
-- enough that holding feels intentional, long enough to avoid
-- triggering on a hesitant tap.
local LONG_PRESS_MS = 450

-- Post the high-level tap / long-press events on the bus. Games and
-- custom-drawn screens (sudoku, paint canvas, map view) subscribe
-- to these instead of the raw touch/down/move/up topics so the
-- code path is identical in direct mode and mouse mode -- the
-- coordinates always reflect the user's intended click point.
local function fire_tap_event(sx, sy, duration_ms)
    local topic = (duration_ms >= LONG_PRESS_MS)
        and "touch/long_press" or "touch/tap"
    ez.bus.post(topic, { x = sx, y = sy, duration_ms = duration_ms })
end

-- Reset the idle timer + check the screensaver gate. Returns true
-- when the gesture should be swallowed (screensaver was active and
-- has just been dismissed -- the touch only served to wake the
-- device, it must not also activate whatever sat under the overlay).
--
-- Also stamps M._wake_until_ms forward so per-screen touch
-- subscribers (e.g. menu.lua's tab-strip drag, game tap-to-play
-- handlers) can call M.is_wake_event() and skip the activation
-- branch -- the bus broadcasts to every subscriber, so the bridge
-- can't suppress them on its own.
local _WAKE_GUARD_MS = 250
local function screensaver_swallow()
    local ok, screen = pcall(require, "ezui.screen")
    if not ok or not screen.notify_input then return false end
    if screen.notify_input() then
        M._wake_until_ms = ez.system.millis() + _WAKE_GUARD_MS
        return true
    end
    return false
end

M._wake_until_ms = 0

--- Did a recent touch event just wake the device from the
--- screensaver? Per-screen `touch/*` subscribers should check this
--- and bail before treating the event as a real interaction.
--- @function is_wake_event()
function M.is_wake_event()
    return ez.system.millis() < M._wake_until_ms
end

--- True when the global input lock is engaged. The touch bridge has
--- to consult this on every touch/* event because the input lock is
--- meant to swallow taps and drags too, not just keypresses; without
--- this, a locked device in a pocket would still let stray finger
--- presses scroll lists or activate buttons.
--- Exported as M.is_locked so every direct `touch/down`/`touch/move`/
--- `touch/up` subscriber on a screen can opt in to the same gate --
--- the bus broadcasts to every subscriber, so this bridge can't
--- suppress them on its own. Mirrors how is_wake_event opt-in works
--- for the screensaver wake gate (see CLAUDE.md "Touch input and
--- the screensaver wake gate"). `touch/tap` and `touch/long_press`
--- are synthesised inside the bridge's own on_up, which already
--- returns early while locked, so they're covered transitively
--- without per-subscriber changes.
--- @function is_locked()
function M.is_locked()
    local ok, lock_svc = pcall(require, "services.input_lock")
    if ok and lock_svc.is_locked() then return true end
    -- Session lockscreen (PIN / passphrase) gates touch the same way
    -- the input lock does. Without this, a screen beneath the
    -- lockscreen overlay with a direct touch/* subscriber would still
    -- fire while the device is locked because the bus broadcasts to
    -- every subscriber regardless of screen stack depth.
    local lk_ok, lk = pcall(require, "services.lockscreen")
    return lk_ok and lk.is_locked() or false
end

local locked_swallow = M.is_locked

--- True when `inst` is the top screen. The bus delivers touch/* to
--- every subscriber, including screens covered by a dialog, menu sheet
--- or lockscreen, so a direct subscriber must check this before acting
--- on the event (issue #456).
--- @function is_top(inst)
function M.is_top(inst)
    return require("ezui.screen").peek() == inst
end

--- One guard for direct touch/* (and touch/tap, touch/long_press)
--- subscribers on a screen: true when the event must be ignored
--- because input is locked, the touch just woke the display, or
--- `inst` is not the top screen.
--- @function blocked(inst)
function M.blocked(inst)
    return M.is_locked() or M.is_wake_event() or not M.is_top(inst)
end

-- Back tap target. The top bar is only TOP_H (20/26 px) tall and sits at
-- the panel edge, where a thumb lands imprecisely, so the target reaches
-- BACK_EXTRA_H px below the bar and is at least BACK_MIN_W wide. A press
-- there may last up to BACK_HOLD_MS and drift BACK_SLOP px before it no
-- longer counts as a tap.
local BACK_MIN_W    = 96
local BACK_EXTRA_H  = 14
-- Fullscreen screens that draw their own top bar (the Menu's
-- dl_top_bar) usually have a touch-owning widget right under it, so
-- their target stays inside the bar but is at least BACK_MIN_H tall
-- when the bar's own height allows less.
local BACK_MIN_H    = 24
local BACK_HOLD_MS  = 1200
local BACK_SLOP     = 20

-- True when (x, y) is on the back chevron / title of the global top bar
-- (or just below it, see BACK_EXTRA_H).
local function back_hit(x, y)
    local scr = require("ezui.screen")
    if #(scr.stack or {}) <= 1 then return false end
    local inst = scr.peek()
    if not inst then return false end
    if scr.back_allowed and not scr.back_allowed(inst) then return false end
    local th = theme()
    local bottom
    if inst._def and inst._def.fullscreen then
        -- No global bar. Only a top bar the screen drew itself with a
        -- back chevron (ezui.dl dl_top_bar, recorded in render) counts.
        if not scr.back_hit_w then return false end
        bottom = math.max(scr.back_hit_h or th.STATUS_H or 20, BACK_MIN_H)
    else
        bottom = (th.STATUS_H or 20) + BACK_EXTRA_H
    end
    if y < 0 or y >= bottom then return false end
    local w = math.max(BACK_MIN_W, scr.back_hit_w or 0)
    return x >= 0 and x < w
end

-- Fullscreen screens (games, Pixel Fix) draw no top bar, so there is no
-- back chevron to tap. Instead, holding a finger in the top-left corner
-- for FS_BACK_HOLD_MS acts as Backspace (issue #458). The hold is longer
-- than LONG_PRESS_MS so a game's own long-press (Minesweeper flag) on a
-- corner cell still works when released sooner.
local FS_BACK_SIZE = 32
local FS_BACK_HOLD_MS = 1000

local function fullscreen_back_hit(x, y)
    local scr = require("ezui.screen")
    if #(scr.stack or {}) <= 1 then return false end
    local inst = scr.peek()
    if not (inst and inst._def and inst._def.fullscreen) then return false end
    return x >= 0 and x < FS_BACK_SIZE and y >= 0 and y < FS_BACK_SIZE
end
-- Tap on the top bar's "more" icon (drawn when the screen defines an
-- actions menu): opens the menu, same as Alt+M (issue #548).
local function more_hit(x, y)
    local scr = require("ezui.screen")
    local mx = scr.more_hit_x
    if not mx then return false end
    local inst = scr.peek()
    if not scr.has_menu(inst) or inst._def.fullscreen then return false end
    return y >= 0 and y < (theme().STATUS_H or 20) and x >= mx
end

-- Hint bar keycaps are tappable: dl.draw_hint_bar records each hint's
-- rectangle, and a tap on one injects that key (issue #547). Hints whose
-- key is a direction pair ("ud", "lr") have no single key to send and
-- are skipped.
local HINT_SPECIALS = {
    enter = "ENTER", back = "BACKSPACE", left = "LEFT", right = "RIGHT",
    up = "UP", down = "DOWN", space = nil,
}
local function hint_key(name)
    if type(name) ~= "string" then return nil end
    local lower = name:lower()
    if HINT_SPECIALS[lower] then return { special = HINT_SPECIALS[lower] } end
    if lower == "space" then return { character = " " } end
    local alt = lower:match("^alt%+(.)$")
    if alt then return { character = alt, alt = true } end
    local shift = lower:match("^shift%+(.)$")
    if shift then return { character = shift:upper(), shift = true } end
    if #name == 1 then return { character = lower } end
    return nil
end
M._hint_key = hint_key

local function hint_hit(x, y)
    local dl = package.loaded["ezui.dl"]
    local hits = dl and dl._hint_hits
    if not hits then return nil end
    for _, r in ipairs(hits) do
        if x >= r.x0 and x < r.x1 and y >= r.y0 and y < r.y1 then
            return hint_key(r.key)
        end
    end
    return nil
end
M._more_hit = more_hit
M._hint_hit = hint_hit
-- Fullscreen screens with an actions menu: holding the top-right corner
-- for FS_BACK_HOLD_MS opens it (Alt+M), mirroring the top-left Back
-- hold, since there is no top bar to carry the "more" icon (#548).
local function fullscreen_more_hit(x, y)
    local scr = require("ezui.screen")
    local inst = scr.peek()
    if not (inst and inst._def and inst._def.fullscreen) then return false end
    if not scr.has_menu(inst) then return false end
    local sw = theme().SCREEN_W or 320
    return x >= sw - FS_BACK_SIZE and x < sw and y >= 0 and y < FS_BACK_SIZE
end
M._fullscreen_more_hit = fullscreen_more_hit
M._fullscreen_back_hit = fullscreen_back_hit

-- The corner hold is invisible, so the first touch on a fullscreen
-- screen shows a small back tab over the corner for FS_HINT_MS. The tab
-- is only a hint: a tap on it still goes to the screen (the hold is the
-- one way out). Making the tab tappable would turn a quick second tap on
-- a game's corner cell (Minesweeper, Sudoku) into an accidental exit,
-- and the first touch must reach the game unchanged anyway. Shown once
-- per screen instance; screens opt out with `back_hint = false`
-- (bottom-sheet dialogs, whose dimmed corner is not their content).
local FS_HINT_MS = 2000
M.FS_HINT_MS = FS_HINT_MS
local _hint_inst, _hint_until = nil, 0

local function note_fullscreen_touch()
    local scr = require("ezui.screen")
    if #(scr.stack or {}) <= 1 then return end
    local inst = scr.peek()
    local def = inst and inst._def
    if not (def and def.fullscreen) or def.back_hint == false then return end
    -- A screen with its own tappable back chevron needs no hold tab.
    if scr.back_hit_w then return end
    if inst._fs_back_hinted then return end
    inst._fs_back_hinted = true
    _hint_inst = inst
    _hint_until = ez.system.millis() + FS_HINT_MS
    scr.invalidate()
end
M._note_fullscreen_touch = note_fullscreen_touch

--- True while the fullscreen back tab is on screen.
--- @function back_hint_visible()
function M.back_hint_visible()
    if not _hint_inst then return false end
    local scr = require("ezui.screen")
    return scr.peek() == _hint_inst and ez.system.millis() < _hint_until
end

--- Draw the fullscreen back tab (called by ezui.screen after the screen
--- content). Keeps requesting frames while visible and one more when it
--- expires so the corner is repainted without it.
--- @function render_back_hint(d)
function M.render_back_hint(d)
    if not _hint_inst then return end
    local scr = require("ezui.screen")
    if not M.back_hint_visible() then
        _hint_inst = nil
        scr.invalidate()
        return
    end
    local dl = require("ezui.dl")
    local th = theme()
    -- Tab inside the FS_BACK_SIZE hit square: chevron over "Hold".
    local s = FS_BACK_SIZE
    dl.ring(d, 0, 0, s, s, 2, dl.c("ACCENT"), dl.c("S2"), 1)
    dl.back_chevron(d, (s - 6) // 2, 4, dl.c("ACCENT"))
    th.set_font("ark10")
    local label = "Hold"
    local tw = th.text_width(label)
    d.draw_text((s - tw) // 2, 15, label, dl.c("TEXT"))
    scr.invalidate()
end
M._back_hit = back_hit
M.BACK_MIN_W = BACK_MIN_W
M.FS_BACK_HOLD_MS = FS_BACK_HOLD_MS

local function on_down(_topic, data)
    if type(data) ~= "table" or not data.x or not data.y then return end
    -- Any touch catches a running fling, even one that is swallowed
    -- below (lock, wake): the content stops under the finger.
    _fling = nil

    if locked_swallow() then
        _pending = nil
        _mouse_pending = nil
        return
    end

    -- Second (third...) finger joining a gesture in progress: never a
    -- new tap. Cancel the pending tap / long-press / scroll and hand
    -- the contact set to the owning widget (map pinch).
    if _pending and not M.mouse_mode then
        _points[track_id(data)] = { x = data.x, y = data.y }
        _point_count = _point_count + 1
        _pending.cancelled = true
        _pending.scrolling = false
        _pending.scroll = nil
        _pending.multi = true
        dispatch_multi(_pending)
        return
    end
    _points = { [track_id(data)] = { x = data.x, y = data.y } }
    _point_count = 1

    if screensaver_swallow() then
        -- Drop any in-flight gesture so the matching touch/up
        -- doesn't fire an activation when the screen wakes.
        _pending = nil
        _mouse_pending = nil
        return
    end

    -- Trackball-active bottom deadzone. See DEADZONE_PX comment above.
    -- Only consults the kbd binding when it's actually present so the
    -- helper still works on hosts where ez.keyboard is stubbed.
    if ez and ez.keyboard and ez.keyboard.get_last_trackball_ms then
        local th = theme()
        local sh = th.SCREEN_H or 240
        if data.y >= sh - DEADZONE_PX then
            local last_tb = ez.keyboard.get_last_trackball_ms() or 0
            if last_tb > 0
                    and (ez.system.millis() - last_tb) < DEADZONE_WINDOW_MS then
                _pending = nil
                _mouse_pending = nil
                return
            end
        end
    end

    note_fullscreen_touch()

    if M.mouse_mode then
        -- Capture the start of the drag and the cursor position
        -- before this gesture so on_move can offset by the same
        -- delta the finger travels.
        _mouse_pending = {
            start_x        = data.x,
            start_y        = data.y,
            cursor_start_x = M.cursor_x,
            cursor_start_y = M.cursor_y,
            ms0            = ez.system.millis(),
            moved          = false,
        }
        return
    end

    -- Tap on a toast: runs its action (or dismisses it) on release.
    -- Checked first because the toast is drawn over everything else.
    local scr = require("ezui.screen")
    if scr.toast_hit and scr.toast_hit(data.x, data.y) then
        _pending = { x0 = data.x, y0 = data.y, ms0 = ez.system.millis(),
                     toast = true }
        return
    end

    -- Tap on the top bar's back chevron / title: acts as Backspace on
    -- release (see on_up). Only on pushed, non-fullscreen screens, where
    -- the global top bar draws the chevron.
    local hit, idx = walk_focus_chain_for_point(data.x, data.y)
    -- The strip just below the bar only counts as Back when no widget
    -- sits under the finger, so the first row stays tappable.
    local in_bar = data.y < (theme().STATUS_H or 20)
    if back_hit(data.x, data.y) and (in_bar or not hit) then
        _pending = { x0 = data.x, y0 = data.y, ms0 = ez.system.millis(),
                     back = true }
        return
    end
    if more_hit(data.x, data.y) then
        _pending = { x0 = data.x, y0 = data.y, ms0 = ez.system.millis(),
                     inject = { character = "m", alt = true } }
        return
    end
    local hk = not hit and hint_hit(data.x, data.y)
    if hk then
        _pending = { x0 = data.x, y0 = data.y, ms0 = ez.system.millis(),
                     inject = hk }
        return
    end
    -- Resolve the scroll ancestor. If the finger came down on a
    -- focusable inside the list, that focusable's _scroll_parent is
    -- authoritative. Otherwise (padding, section header, raw scroll
    -- background) probe the tree's scroll containers directly so a
    -- drag in the gutter still scrolls.
    local scroll_node = hit and hit._scroll_parent or scroll_under_point(data.x, data.y)

    -- Some widgets (slider thumb, color picker, scrubbers) want to
    -- handle the touch directly without going through the activate
    -- path. They expose `on_touch_down` / `on_touch_drag` on their
    -- node handler; we call those instead of routing to a scroll
    -- container or firing fire_activate on lift.
    local hit_handler = hit and node_mod.handler(hit.type) or nil
    local owns_touch = hit_handler and hit_handler.on_touch_down ~= nil

    _pending = {
        id   = track_id(data),
        x0   = data.x,
        y0   = data.y,
        ms0  = ez.system.millis(),
        node = hit,
        idx  = idx,
        owns_touch = owns_touch,
        -- Skip the scroll fallback when the widget is claiming the
        -- touch -- a drag inside a slider must not also nudge the
        -- enclosing scroll container.
        scroll = (not owns_touch) and scroll_node or nil,
        scroll_start_off = nil,
    }
    if _pending.scroll then
        _pending.scroll_start_off = _pending.scroll.scroll_offset or 0
        _pending.track = kinetic.tracker()
    end
    if hit and idx then
        set_focus_to(idx)
    end
    if owns_touch then
        hit_handler.on_touch_down(hit, data.x, data.y)
        require("ezui.screen").invalidate()
    end
end

local function on_move(_topic, data)
    if locked_swallow() then
        _pending = nil
        _mouse_pending = nil
        return
    end

    -- Keep the idle timer warm during long drags (paint, slider scrub,
    -- map pan) so the screensaver doesn't pop while the user is
    -- actively interacting. Also catches the rare case where on_down
    -- was missed but on_move arrives with the screensaver still up.
    if screensaver_swallow() then
        _pending = nil
        _mouse_pending = nil
        return
    end

    if M.mouse_mode then
        if not _mouse_pending or type(data) ~= "table" then return end
        local dx = data.x - _mouse_pending.start_x
        local dy = data.y - _mouse_pending.start_y
        local th = theme()
        local sw = th.SCREEN_W or 320
        local sh = th.SCREEN_H or 240
        local cx = _mouse_pending.cursor_start_x + dx
        local cy = _mouse_pending.cursor_start_y + dy
        if cx < 0 then cx = 0 end
        if cx > sw - 1 then cx = sw - 1 end
        if cy < 0 then cy = 0 end
        if cy > sh - 1 then cy = sh - 1 end
        if cx ~= M.cursor_x or cy ~= M.cursor_y then
            M.cursor_x = cx
            M.cursor_y = cy
            require("ezui.screen").invalidate()
        end
        if math.abs(dx) > TAP_SLOP or math.abs(dy) > TAP_SLOP then
            _mouse_pending.moved = true
        end
        return
    end

    if not _pending or type(data) ~= "table" then return end

    local pt = _points[track_id(data)]
    if pt then pt.x, pt.y = data.x, data.y end
    if _pending.multi then
        dispatch_multi(_pending)
        return
    end
    -- A move from a contact that is not the gesture's first finger
    -- (stale id) must not drive the primary drag.
    if _pending.id ~= nil and track_id(data) ~= _pending.id then return end

    if _pending.back or _pending.inject or _pending.toast then
        if math.abs(data.x - _pending.x0) > BACK_SLOP
                or math.abs(data.y - _pending.y0) > BACK_SLOP then
            _pending.cancelled = true
        end
        return
    end

    local dx = data.x - _pending.x0
    local dy = data.y - _pending.y0

    -- Widget-owned touch (slider, scrubber). Stream every move event
    -- to the node so it can update its value continuously. The
    -- bridge stops doing anything else (no scroll, no tap) for the
    -- rest of this gesture.
    if _pending.owns_touch and _pending.node then
        local h = node_mod.handler(_pending.node.type)
        if h and h.on_touch_drag then
            h.on_touch_drag(_pending.node, data.x, data.y, dx, dy)
            require("ezui.screen").invalidate()
        end
        _pending.cancelled = true
        return
    end

    -- One-finger scroll: only kicks in once the finger has actually
    -- moved past the slop. Drag content with the finger so a swipe
    -- up reveals lower entries (matches every other touch UI).
    if math.abs(dy) > TAP_SLOP and _pending.scroll then
        local s = _pending.scroll
        local viewport_h = s._ah or 0
        local content_h  = s._content_h or viewport_h
        local max_off    = math.max(0, content_h - viewport_h)
        local new_off    = _pending.scroll_start_off - dy * DRAG_SCALE
        if new_off < 0 then new_off = 0 end
        if new_off > max_off then new_off = max_off end
        if new_off ~= s.scroll_offset then
            s.scroll_offset = new_off
            require("ezui.screen").invalidate()
        end
        -- Track the unclamped finger position so a drag pinned at an
        -- edge still yields a release velocity (step() clamps again).
        kinetic.add(_pending.track, ez.system.millis(),
            _pending.scroll_start_off - dy * DRAG_SCALE)
        -- A drag-to-scroll cancels the tap; the user isn't selecting
        -- the row their finger started on.
        if not _pending.scrolling and (math.abs(dy) > TAP_SLOP) then
            _pending.scrolling = true
        end
    end

    if (math.abs(dx) > TAP_SLOP or math.abs(dy) > TAP_SLOP)
            and not _pending.scrolling then
        -- Moved off the down target without engaging a scroll --
        -- treat the gesture as a non-tap so a release won't fire.
        _pending.cancelled = true
    end
end

local function on_up(_topic, data)
    if locked_swallow() then
        _pending = nil
        _mouse_pending = nil
        return
    end

    if screensaver_swallow() then
        _pending = nil
        _mouse_pending = nil
        return
    end

    if M.mouse_mode then
        local p = _mouse_pending
        _mouse_pending = nil
        if not p then return end
        if p.moved then return end
        local dur = ez.system.millis() - p.ms0
        -- High-level event for games / custom views. The coords are
        -- the cursor position because mouse mode users aim with the
        -- crosshair, not the finger.
        fire_tap_event(M.cursor_x, M.cursor_y, dur)
        -- Focus-chain activate, but only for short taps. A long
        -- press is a "different kind of click" -- list_item activate
        -- isn't the right thing.
        if dur < LONG_PRESS_MS then
            tap_at(M.cursor_x, M.cursor_y)
        end
        return
    end

    if not _pending then return end
    if type(data) == "table" and _points[track_id(data)] then
        _points[track_id(data)] = nil
        _point_count = _point_count - 1
    end
    if _pending.multi then
        -- Multi-touch gestures end when the last finger lifts; until
        -- then the widget sees the shrinking contact set (one finger
        -- left = it may keep panning). Never a tap.
        dispatch_multi(_pending)
        if _point_count <= 0 then _pending = nil end
        return
    end
    if _pending.id ~= nil and type(data) == "table" and track_id(data) ~= _pending.id then
        return
    end
    local p = _pending
    _pending = nil

    -- Back tap: inject Backspace so the screen's own back handling
    -- (leave edit mode, confirm discard, pop) decides what happens.
    if p.inject then
        if not p.cancelled and ez.system.millis() - p.ms0 <= BACK_HOLD_MS then
            require("ezui.screen").inject_key(p.inject)
        end
        return
    end
    if p.toast then
        if not p.cancelled and ez.system.millis() - p.ms0 <= BACK_HOLD_MS then
            require("ezui.screen").activate_toast()
        end
        return
    end
    if p.back then
        if not p.cancelled and ez.system.millis() - p.ms0 <= BACK_HOLD_MS then
            require("ezui.screen").inject_key({ special = "BACKSPACE" })
        end
        return
    end

    -- Owned-touch widgets (map_view, sliders, scrubbers) get a final
    -- on_touch_up so they can decide tap-vs-drag with the total
    -- displacement they accumulated. Runs even when p.cancelled is
    -- set, since the cancel was set by on_move to keep the bridge
    -- from also firing fire_tap_event on lift -- the widget still
    -- needs to see the lift.
    if p.owns_touch and p.node and type(data) == "table" then
        local h = node_mod.handler(p.node.type)
        if h and h.on_touch_up then
            local tdx = data.x - p.x0
            local tdy = data.y - p.y0
            h.on_touch_up(p.node, data.x, data.y, tdx, tdy)
            require("ezui.screen").invalidate()
        end
    end

    if p.scrolling then
        -- Momentum: keep scrolling with the release velocity of the
        -- last ~90 ms of drag samples; a pause before lifting gives 0.
        if _fling_on and p.scroll and p.track then
            local now = ez.system.millis()
            local s = p.scroll
            M.start_fling(kinetic.release(p.track, now),
                function() return s.scroll_offset or 0 end,
                function(off) s.scroll_offset = off end,
                function() return (s._content_h or s._ah or 0) - (s._ah or 0) end)
        end
        return
    end
    if p.cancelled then return end
    local dur = ez.system.millis() - p.ms0

    if dur >= FS_BACK_HOLD_MS and fullscreen_back_hit(p.x0, p.y0) then
        require("ezui.screen").inject_key({ special = "BACKSPACE" })
        return
    end
    if dur >= FS_BACK_HOLD_MS and fullscreen_more_hit(p.x0, p.y0) then
        require("ezui.screen").inject_key({ character = "m", alt = true })
        return
    end

    -- Always synthesise the high-level event when the gesture didn't
    -- become a scroll / drag, regardless of whether the down landed
    -- on a focusable. Games subscribe to this to handle taps anywhere
    -- on their custom view.
    fire_tap_event(p.x0, p.y0, dur)

    -- Direct-mode focus-chain activation: the original behaviour.
    if not p.node then return end
    -- Nodes that declare an on_long_press callback (file manager rows
    -- and tiles, for example) get it when the finger was held at least
    -- LONG_PRESS_MS; shorter holds still activate them as a tap. Nodes
    -- without one keep the older, longer TAP_HOLD_MS tap window.
    if type(p.node.on_long_press) == "function" and dur >= LONG_PRESS_MS then
        p.node.on_long_press(p.node)
        require("ezui.screen").invalidate()
        return
    end
    if dur > TAP_HOLD_MS then return end

    fire_activate(p.node)
end

--- Claim the in-flight gesture. Cancels any pending tap so the global
--- bridge won't fire on touch/up. Screens that own a custom gesture
--- (tab-strip drag, paint canvas, map pan) should call this from
--- their own touch/down subscriber once they decide to handle the
--- touch. Safe to call when there is no pending gesture.
--- @function claim()
function M.claim()
    if _pending then _pending.cancelled = true end
end

-- Minimum hit-target size in pixels. Widgets read this from their
-- measure() to enforce a layout floor when the touch panel is in
-- use; a 22 px row is reachable with a trackball but easy to miss
-- with a finger.
M.MIN_TARGET_H = MIN_TARGET_H
M.TAP_SLOP     = TAP_SLOP

--- True if the touch panel is initialised and the user has not turned
--- touch off (Settings -> Accessibility, pref `touch_off`). Hardware
--- presence is cached because it can't change after boot; the user
--- switch is a cheap C call, re-read each time so layouts drop their
--- touch-sized row floors as soon as touch is disabled.
--- @function touch_enabled()
function M.touch_enabled()
    if M._touch_cached == nil then
        M._touch_cached = (ez and ez.touch and ez.touch.is_initialized
                           and ez.touch.is_initialized()) or false
    end
    if not M._touch_cached then return false end
    if ez.touch.is_enabled and not ez.touch.is_enabled() then return false end
    return true
end

--- Forget any half-finished tap, long-press or mouse-mode gesture.
--- Called when touch is disabled so a contact that was in progress
--- can never complete as an activation later.
--- @function reset_gesture()
function M.reset_gesture()
    _pending = nil
    _mouse_pending = nil
    _points = {}
    _point_count = 0
end

--- Init.
--- @function init()
function M.init()
    if M._initialised then return end
    M._initialised = true
    ez.bus.subscribe("touch/down", on_down)
    ez.bus.subscribe("touch/move", on_move)
    ez.bus.subscribe("touch/up",   on_up)

    -- Restore the mouse-mode pref from NVS so the user's last choice
    -- survives reboots. Pref is a string ("0" / "1") to dodge the
    -- bool round-trip quirk in ez.storage.
    if ez and ez.storage and ez.storage.get_pref then
        local v = ez.storage.get_pref("touch_mode", "direct")
        if v == "mouse" or v == "1" then M.set_mouse_mode(true) end
    end
end

--- Toggle the relative-cursor mode. Persists the choice to NVS so it
--- survives reboots; pass nil for the second arg to suppress the
--- write (useful if a screen wants to flip the mode without touching
--- the saved preference).
--- @function set_mouse_mode(enabled, persist)
function M.set_mouse_mode(enabled, persist)
    enabled = enabled and true or false
    M.mouse_mode = enabled
    -- Reset the cursor to centre when entering mouse mode so it's
    -- always findable (otherwise it could still be at a stale
    -- position from a previous session, possibly off-screen if the
    -- screen rotation changed under us).
    if enabled then
        local th = theme()
        M.cursor_x = math.floor((th.SCREEN_W or 320) / 2)
        M.cursor_y = math.floor((th.SCREEN_H or 240) / 2)
    end
    _mouse_pending = nil
    if persist ~= false and ez and ez.storage and ez.storage.set_pref then
        ez.storage.set_pref("touch_mode", enabled and "mouse" or "direct")
    end
    require("ezui.screen").invalidate()
end

--- Toggle mouse mode.
--- @function toggle_mouse_mode()
function M.toggle_mouse_mode()
    M.set_mouse_mode(not M.mouse_mode)
end

-- Classic Windows arrow-cursor shape, scaled down to ~12 x 16 px so
-- it doesn't dominate the 320 x 240 panel. Hot spot is at (0, 0) --
-- the top-left tip of the arrow -- so the click coords match the
-- pixel under the tip rather than the bounding-box centre. 'B' =
-- black outline, 'W' = white fill, '.' = transparent.
local CURSOR_SHAPE = {
    "BB..........",
    "BWB.........",
    "BWWB........",
    "BWWWB.......",
    "BWWWWB......",
    "BWWWWWB.....",
    "BWWWWWWB....",
    "BWWWWWWWB...",
    "BWWWWWWWWB..",
    "BWWWWWWWWWB.",
    "BWWWWWBBBBBB",
    "BWWWBWB.....",
    "BWWBBWB.....",
    "BWB..BWB....",
    "BB...BWB....",
    "......BB....",
}

--- Render the mouse cursor on top of the active screen. Called from
--- screen.render() after the toast pass so it sits above everything.
--- No-op when mouse mode is off.
--- @function render_cursor(d)
function M.render_cursor(d)
    if not M.mouse_mode then return end
    local cx, cy = M.cursor_x, M.cursor_y
    -- Cache the packed RGB565 values so we don't repack them on
    -- every pixel. ez.display.rgb is cheap but called ~100 times
    -- per frame the savings add up.
    local white = ez.display.rgb(255, 255, 255)
    local black = ez.display.rgb(0,   0,   0)
    for ry = 1, #CURSOR_SHAPE do
        local row = CURSOR_SHAPE[ry]
        for col = 1, #row do
            local ch = row:byte(col)
            -- 'B' = 66, 'W' = 87, '.' = 46.
            if ch == 66 then
                d.fill_rect(cx + col - 1, cy + ry - 1, 1, 1, black)
            elseif ch == 87 then
                d.fill_rect(cx + col - 1, cy + ry - 1, 1, 1, white)
            end
        end
    end
end

return M
