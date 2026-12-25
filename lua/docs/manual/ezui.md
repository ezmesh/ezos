# Building an ezui screen

Require `ezui` for constructors and stack operations. Nodes are plain Lua
 tables; build a fresh tree in `build(state)`. Use printable ASCII text.

## Minimal screen

```lua
local ui = require("ezui")
local Screen = { title = "Example" }
function Screen:build(state)
    return ui.vbox({ gap = 4 }, {
        ui.text_widget(state.message or "Hello"),
        ui.button("Change", { on_press = function()
            self:set_state({ message = "Changed" })
        end }),
    })
end
function Screen:handle_key(key)
    if key.special == "BACKSPACE" then ui.pop(); return true end
end
ui.push(ui.create_screen(Screen, {}))
```

`set_state(partial)` merges fields and immediately rebuilds and invalidates
 rendering. `get_state()` returns the live table. `on_enter(resumed)` runs
 when the screen is pushed (`resumed` is false) and again each time a
 dialog, menu, lockscreen or child screen on top of it is popped
 (`resumed` is true). `on_leave()` runs when covered; `on_exit()` runs
 when popped. Start timers and subscriptions only when `resumed` is
 false, or guard them with `if not self._timer`, and free them in
 `on_exit`; a timer stopped in `on_leave` is restarted on resume. A game
 must not start a new round on resume.
 `handle_key(key)` handles keys not consumed by focus. Use Alt shortcuts;
 the physical keyboard has no Ctrl or Escape. Backspace must always exit.
 `ui.replace(instance)` replaces the top screen; `ui.pop()` returns to its
 parent. `ui.push_screen(path)` asynchronously loads a screen definition.

The main loop sleeps when nothing happens, so a screen is only redrawn
when something asks for it: `set_state()`, a handled key, or
`screen.invalidate()` from a timer or bus callback. An optional
`update()` method is polled about every frame (33 ms); set
`update_ms = 250` in the definition to poll it less often. A game whose
`update()` advances one step per call sets `continuous = true`, which
keeps the loop running at full speed while it is on top. For animation,
prefer `ez.system.set_interval` plus `screen.invalidate()`.

## List screen

Replace the build method above with:

```lua
function Screen:build(state)
    local rows = {}
    for _, label in ipairs({ "One", "Two", "Three" }) do
        rows[#rows + 1] = ui.button(label, { on_press = function()
            self:set_state({ message = label })
        end })
    end
    return ui.scroll({ grow = 1 }, ui.vbox({ gap = 4 }, rows))
end
```

Focusable nodes follow tree order. The focus module handles navigation,
 activation and scrolling focused rows into view. Give stateful widgets
 stable IDs when rebuilding. Layout constructors take properties and
 children: vbox stacks vertically, hbox horizontally, zstack overlays.
 padding wraps one child; spacer consumes space; divider draws a rule.
 Constructors modify the supplied properties table: do not share it.
 Widget callbacks include `on_press` for buttons. Text uses `value`, buttons
 use `label`. `ui.text_widget` is the exported text constructor.

## Dialog

```lua
require("ezui.dialog").confirm({
    title = "Continue?", message = "Apply this choice?",
    ok_label = "Apply", cancel_label = "Cancel",
}, function() self:set_state({ message = "Applied" }) end)
```

Call this inside a screen method or callback where `self` is the instance.
 Confirm and prompt are sheets on the screen stack. Confirm callbacks run
 after the sheet pops. `dialog.prompt(opts, on_submit, on_cancel)` accepts
 title, message, value and placeholder; submit receives the entered string.
 Menu sheets use `screens.dialog.menu`: call
 `initial_state(items, caller_title)`, with items containing title, optional
 subtitle, on_press and disabled. Do not trigger destructive actions on a tap
 without a confirmation or action menu.

## Theme and custom drawing

Use `require("ezui.theme").color(name)` with INK, S1, S2, LINE, TEXT,
 MUTED, AMBER, RED, ACCENT, ACCENT_DEEP and ACCENT_INK. Read `theme.M`
 at build/draw time: TOP_H, HINT_H, ROW_H, ROW2_H, BTN_H, FIELD_H,
 COUNTER_H and TILE follow text size, and `theme.SP` holds the spacing
 tokens `s`, `m` and `l` (small, medium, large padding) for the same size.
 Avoid cached pixel constants. Long labels should be cut with
 `ezui.text.truncate` or wrapped, never drawn past the row. Games, the map,
 the terminal and the diagnostics charts keep fixed layouts.
 `ezui.dl` draws boxes, rings, focus boxes, the dialog backdrop dim, shadows, gradients, icons, badges
 and bars through the display argument. `dl.icon(d, name, x, y, color)`
 uses generated pixel icons; add artwork to tools/icons and regenerate.

## Touch, background work and state

The bus delivers touch events to every subscriber, including screens
 covered by a dialog. Every direct touch/down, touch/move, touch/up,
 touch/tap or touch/long_press subscriber on a screen must return early
 when `ezui.touch_input.blocked(self)` is true: input is locked, the touch
 woke the display, or the screen is not on top (`is_top(self)`).
 Pair `screen.acquire_wakelock(tag)` with `release_wakelock(tag)` so a
 long operation keeps the display awake without changing preferences.

`ezui.async.task(fn)` runs a coroutine with spinner bookkeeping, including
 error cleanup. Use plain spawn for endless background loops. `async.fn`
 returns a Promise-producing wrapper; `async.await` belongs in a coroutine.
 `async.all` waits for functions; `async.Promise.all` waits for promises.

`ezui.transient.save(key, table)` stores a reference for this boot only.
 `load(key, default)` returns it; mutations remain visible. `ezui.persist`
 stores JSON in /fs/state and survives reboot. Choose a unique stable key;
 sanitization can map different names to the same file. Persist only fields
 that should survive, and handle save failures. Neither helper automatically
 saves screen state.

After a crash, services.ui_restore reopens the screen stack; after a
 power cut the Desktop offers a Resume card (Settings -- Privacy can turn
 both off). A screen comes back with the state table it was created with,
 if that is plain data (no functions) and under 768 bytes, and if its def
 can be found with require() or was opened with ui.push_screen(path). Set
 `no_restore = true` on a def that must never reopen by itself (dialogs,
 onboarding, firmware update); it and everything above it are left out.
 `save_state(inst)` / `restore_state(inst, t)` add small, non-sensitive
 state, stored in flash. Typed text goes through `save_draft(inst)` /
 `restore_draft(inst, t)` instead: kept in RTC memory only, so it comes
 back after a crash but not after a power cut. The focused control is
 restored for you.
