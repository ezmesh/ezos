# Build screens with ezui

ezui is the UI framework every ezOS screen uses. You describe a screen as
a function from state to a tree of nodes, and ezui does layout, focus,
drawing and touch. This guide continues from
[Your first app](first-app.md) and builds a small Notes screen; the
complete file is at the end. Run each version with
`ez_remote.py -f notes.lua` as in the tutorial.

Text on the device is limited to printable ASCII. Other characters are not
drawn.

## The screen definition

A screen definition is a plain table. ezui reads these fields:

| Field | Purpose |
|-------|---------|
| `title` | Shown in the top bar. |
| `build(self, state)` | Returns the node tree for the current state. Required. |
| `initial_state()` | Returns the first state table. Used by the Menu and the package launcher. |
| `handle_key(self, key)` | Gets keys that the focused node did not use. |
| `menu(self)` | Returns the items of the Alt+M actions menu. |
| `on_enter(self, resumed)`, `on_leave(self)`, `on_exit(self)` | Lifecycle, see below. |
| `update(self)` | Polled about every 33 ms while the screen is on top. |
| `text_entry = true` | The screen reads letter keys as text. Stops letter-key navigation from taking them. |

`ui.create_screen(def, state)` makes an instance and `ui.push(instance)`
puts it on top of the screen stack. `ui.pop()` removes the top screen and
`ui.replace(instance)` swaps it.

```lua
local ui = require("ezui")

local Notes = { title = "Notes" }

function Notes.initial_state()
    return { items = { "milk", "batteries" } }
end

function Notes:build(state)
    return ui.vbox({ gap = 4, padding = 8 }, {
        ui.text_widget(#state.items .. " notes"),
    })
end

ui.push(ui.create_screen(Notes, Notes.initial_state()))
```

Reference: [ezui](../api/ezui/entry/) and
[ezui.screen](../api/ezui/screen/).

## State

`self:set_state(partial)` merges the fields of `partial` into the state
table, calls `build` again and redraws. `self:get_state()` returns the
state table itself, not a copy.

Build a new tree on every call to `build`. Do not keep nodes between
calls, and do not reuse one properties table for two nodes: the
constructors write into the table you pass.

Scroll position, the cursor in a text field and the focused node survive a
rebuild.

## Layout

Containers take a properties table and a list of children:

```lua
ui.vbox({ gap = 4, padding = 8 }, { child, child })   -- top to bottom
ui.hbox({ gap = 8 }, { child, child })                -- left to right
ui.zstack({}, { below, above })                       -- on top of each other
ui.padding(8, child)                                  -- space around one child
ui.scroll({ grow = 1 }, child)                        -- scrolls one tall child
ui.spacer({ grow = 1 })                               -- takes the free space
ui.divider()                                          -- 1 px rule
```

`padding` is one number, `{ vertical, horizontal }` or
`{ top, right, bottom, left }`. A child with `grow = 1` takes the space
its siblings leave. Give the scroll container `grow = 1` so the list fills
the rest of the screen.

The widgets you will use most:

| Constructor | Shows |
|-------------|-------|
| `ui.text_widget(value, props)` | A line of text. `props.color` is a theme colour name. |
| `ui.button(label, { on_press })` | A focusable button. |
| `ui.list_item({ title, subtitle, on_press })` | A focusable row. |
| `ui.toggle(label, value, { on_change })` | An on/off switch. |
| `ui.text_input({ value, placeholder, on_change })` | A one-line text field. |
| `ui.dropdown(options, { value, on_change })` | A choice from a list. |
| `ui.info_row({ title, subtitle })` | A row that cannot be focused. |
| `ui.section_label(text)` | A small heading between rows. |

Reference: [ezui.layout](../api/ezui/layout/) and
[ezui.widgets](../api/ezui/widgets/).

## A list

Make one node per item and put the list in a scroll container. This
replaces `Notes:build`:

```lua
function Notes:build(state)
    local rows = {}
    for i, text in ipairs(state.items) do
        rows[#rows + 1] = ui.list_item({
            title = text,
            subtitle = "Note " .. i,
            on_press = function() self:remove(i) end,
        })
    end
    if #rows == 0 then
        rows[1] = ui.padding(8, ui.text_widget("No notes yet.", { color = "MUTED" }))
    end
    return ui.vbox({ gap = 4 }, {
        ui.padding(8, ui.button("Add", { on_press = function() self:add() end })),
        ui.divider(),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, rows)),
    })
end
```

`self:add` and `self:remove` come in the next sections.

## Focus and keys

Focusable nodes are visited in tree order. Up and Down (the trackball)
move the focus, Enter activates the focused node, and a tap on a node
does both. ezui scrolls the focused row into view.

Back (the back-arrow key) closes the screen. Keys that the focused node
does not use go to `handle_key(self, key)`:

```lua
function Notes:handle_key(key)
    if key.alt and key.character == "n" then
        self:add()
        return "handled"
    end
end
```

`key.character` is the typed character, or `key.special` is a name such as
`"ENTER"`, `"BACKSPACE"`, `"UP"`, `"DOWN"`, `"LEFT"` or `"RIGHT"`.
`key.alt` and `key.shift` are the modifiers. Return `"handled"` when you
used the key, `"pop"` to close the screen, and nothing to let ezui apply
its default.

Rules that come from the T-Deck keyboard:

- There is no Ctrl and no Esc key. Use Alt+letter for shortcuts. The
  remote tool can send `ctrl` and `ESCAPE`; a person holding the device
  cannot.
- Back arrives as `key.special == "BACKSPACE"`. If your screen handles
  Back itself, it must still offer a way out.
- Do not bind a bare letter on a screen where the user types text.
- Alt+Shift combinations are reserved for system shortcuts.

For actions without their own key, define `menu(self)`. Alt+M opens the
list as a sheet, and the top bar shows a "more" icon:

```lua
function Notes:menu()
    return {
        { title = "Delete all", on_press = function()
            self:set_state({ items = {} })
        end },
    }
end
```

## Dialogs

`dialog.prompt` asks for a line of text and `dialog.confirm` asks yes or
no. Both open as a sheet over your screen and call you back after the
sheet has closed.

```lua
local dialog = require("ezui.dialog")

function Notes:add()
    dialog.prompt({ title = "New note", placeholder = "Text" }, function(text)
        if text == "" then return end
        local items = self:get_state().items
        items[#items + 1] = text
        self:set_state({ items = items })
    end)
end

function Notes:remove(i)
    local items = self:get_state().items
    dialog.confirm({
        title = "Delete note?",
        message = items[i],
        ok_label = "Delete",
    }, function()
        table.remove(items, i)
        self:set_state({ items = items })
    end)
end
```

The OK button is red and Cancel has the focus when `ok_label` starts with
a destructive verb such as Delete, Forget or Discard. Ask before you
delete or send anything: a tap on a row is an accident more often than on
a larger screen.

Reference: [ezui.dialog](../api/ezui/dialog/).

## Lifecycle and timers

| Method | Called when |
|--------|-------------|
| `on_enter(self, resumed)` | The screen is pushed (`resumed` is false), and again each time a screen or dialog on top of it closes (`resumed` is true). |
| `on_leave(self)` | Another screen or dialog covers it. |
| `on_exit(self)` | The screen is popped. |

Start timers and bus subscriptions in `on_enter` only when `resumed` is
false, and stop them in `on_exit`. Otherwise every dialog you open starts
a second timer.

```lua
function Notes:on_enter(resumed)
    if resumed then return end
    self._timer = ez.system.set_interval(1000, function()
        self:set_state({ ticks = (self:get_state().ticks or 0) + 1 })
    end)
end

function Notes:on_exit()
    if self._timer then ez.system.cancel_timer(self._timer) end
end
```

The main loop sleeps when nothing happens, and a screen is redrawn only
when something asks for it: `set_state`, a handled key, or
`require("ezui.screen").invalidate()` from a timer or bus callback. For
animation, use `ez.system.set_interval` with `invalidate()`. A game whose
`update` advances one step per call sets `continuous = true` in its
definition, which keeps the loop running while the screen is on top. Set
`update_ms = 250` to have `update` polled less often than every frame.

A long operation that must keep the display on calls
`screen.acquire_wakelock(tag)` and later `screen.release_wakelock(tag)`
with the same tag.

## Keep data

State lives as long as the screen instance. To keep it longer:

- `ezui.persist` stores a table as JSON in internal storage. It survives a
  reboot. `persist.save(key, table)`, `persist.load(key, default)`,
  `persist.clear(key)`. Pick a key that no other app uses.
- `ezui.transient` keeps a table in memory until the next reboot:
  `transient.save(key, table)` and `transient.load(key, default)`.
- `ez.storage.set_pref(key, value)` stores one small setting. Keys are at
  most 15 characters; a longer key is not saved.

Neither helper saves screen state by itself. Call `persist.save` when the
data changes, as the complete example does.

Reference: [ezui.persist](../api/ezui/persist/),
[ezui.transient](../api/ezui/transient/) and
[ez.storage](../api/storage/).

## Theme and sizes

Take colours and sizes from the theme, so your screen follows dark mode,
the accent colour and the Large text setting.

```lua
local theme = require("ezui.theme")
local accent = theme.color("ACCENT")   -- RGB565 value
local row_h  = theme.M.ROW_H           -- 28, or 34 with Large text
local pad    = theme.SP.m              -- medium spacing for the text size
```

Colour names: `INK` (background), `S1` and `S2` (surfaces), `LINE`,
`TEXT`, `MUTED`, `AMBER` (warning), `RED` (destructive), `ACCENT`,
`ACCENT_DEEP` and `ACCENT_INK` (text drawn on the accent). Widget
properties such as `color = "MUTED"` take the name.

Read `theme.M` and `theme.SP` inside `build` or a draw function, not once
at file level: they change when the user switches text size. Cut long
labels with `require("ezui.text").truncate(str, max_width)` or wrap them
with `text.wrap`.

For drawing outside the widgets (boxes, rings, pixel icons, badges), see
[ezui.dl](../api/ezui/dl/) and [ezui.theme](../api/ezui/theme/).

## Touch

Buttons, rows and other focusable nodes react to taps without extra code.
A screen that subscribes to `touch/down`, `touch/move` or `touch/up` on
the bus itself (a drawing canvas, a game) must ignore events that are not
meant for it:

```lua
ez.bus.subscribe("touch/down", function(_, data)
    if require("ezui.touch_input").blocked(self) then return end
    -- handle the touch
end)
```

`blocked(self)` is true while Key lock is on, for the tap that woke the
display, and while another screen or dialog covers yours. The bus delivers
touch events to every subscriber, so each one has to check.

Reference: [ezui.touch_input](../api/ezui/touch_input/).

## After a crash or power cut

ezOS reopens the screen stack after a crash, and the Desktop offers to
resume after a power cut. A screen comes back with the state table it was
created with when that table is plain data under 768 bytes and its
definition can be found again with `require()` or was opened with
`ui.push_screen(path)`. A screen started with `ez_remote.py -f` or the
Editor's Run is not restored.

Set `no_restore = true` on a definition that must never reopen by itself.
`save_state(inst)` and `restore_state(inst, t)` add small state that is
stored in flash; `save_draft(inst)` and `restore_draft(inst, t)` do the
same for typed text, which is kept in memory that survives a crash but not
a power cut.

## Complete example

```lua
local ui = require("ezui")
local dialog = require("ezui.dialog")
local persist = require("ezui.persist")

local Notes = { title = "Notes" }

function Notes.initial_state()
    return { items = persist.load("notes_demo", {}), ticks = 0 }
end

function Notes:build(state)
    local rows = {}
    for i, text in ipairs(state.items) do
        rows[#rows + 1] = ui.list_item({
            title = text,
            subtitle = "Note " .. i,
            on_press = function() self:remove(i) end,
        })
    end
    if #rows == 0 then
        rows[1] = ui.padding(8, ui.text_widget("No notes yet.", { color = "MUTED" }))
    end
    return ui.vbox({ gap = 4 }, {
        ui.padding(8, ui.hbox({ gap = 8 }, {
            ui.button("Add", { on_press = function() self:add() end }),
            ui.text_widget("Open for " .. state.ticks .. " s"),
        })),
        ui.divider(),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, rows)),
    })
end

function Notes:add()
    dialog.prompt({ title = "New note", placeholder = "Text" }, function(text)
        if text == "" then return end
        local items = self:get_state().items
        items[#items + 1] = text
        persist.save("notes_demo", items)
        self:set_state({ items = items })
    end)
end

function Notes:remove(i)
    local items = self:get_state().items
    dialog.confirm({
        title = "Delete note?",
        message = items[i],
        ok_label = "Delete",
    }, function()
        table.remove(items, i)
        persist.save("notes_demo", items)
        self:set_state({ items = items })
    end)
end

function Notes:on_enter(resumed)
    if resumed then return end
    self._timer = ez.system.set_interval(1000, function()
        self:set_state({ ticks = self:get_state().ticks + 1 })
    end)
end

function Notes:on_exit()
    if self._timer then ez.system.cancel_timer(self._timer) end
end

function Notes:menu()
    return {
        { title = "Delete all", on_press = function()
            persist.clear("notes_demo")
            self:set_state({ items = {} })
        end },
    }
end

function Notes:handle_key(key)
    if key.alt and key.character == "n" then
        self:add()
        return "handled"
    end
end

ui.push(ui.create_screen(Notes, Notes.initial_state()))
```

To ship it as an app with a Menu entry, replace the last line with
`return Notes` and follow
[Build and publish a package](packages.md).
