# Use services and Lua modules

Lua code on ezOS has two layers to call. The firmware bindings are global
tables under `ez.` (`ez.display`, `ez.storage`, `ez.mesh`, ...), written in
C++. Everything else is a Lua module that you load with `require()`:

| Prefix | Contents | Reference |
|--------|----------|-----------|
| `ezui` | The UI framework | [ezui framework](../api/ezui/) |
| `services.*` | Shared state that boot starts once: contacts, channels, direct messages, notifications, packages | [Services](../api/services/) |
| `engine.*` | Audio and game helpers | [Engines](../api/engine/) |
| `util.*` | Parsing, formatting and other helpers | [Utilities](../api/util/) |

[Build screens with ezui](ezui.md) covers the first row. This page covers
the rest, and the rules that apply to all Lua code on the device.

## Call a service

Boot starts every service once. Require the module and call its functions;
do not call `init()` again and do not read a service's files or prefs
directly.

```lua
local contacts = require("services.contacts")
local notifications = require("services.notifications")

notifications.post({
    title = "Contacts",
    body = contacts.count() .. " saved contacts",
    source = "system",
})
```

This shows a toast and adds an entry to the notification list.

Tables that a service returns are its own data. Treat them as read-only
unless the reference says otherwise. Check return values: a function that
queues a message returns before the message is delivered.

## Listen on the message bus

Services announce changes on the message bus. A subscriber gets the topic
and a payload:

```lua
local token = ez.bus.subscribe("contacts/changed", function(topic, payload)
    -- refresh what you show
end)

-- when your screen exits:
ez.bus.unsubscribe(token)
```

Subscribe in `on_enter` when `resumed` is false and unsubscribe in
`on_exit`. A subscription that outlives its screen keeps the screen in
memory and keeps running its callback.

`mesh/packet` carries every received packet before any signature or MAC
check. Use it to display or count packets only. To act on a message, use
the events of the service that verified it, such as the direct message and
channel services.

The [message bus reference](../api/_messages/) lists the topics and their
payloads.

## Do slow work in the background

The UI runs on one Lua state. A function that reads a large file or waits
for the network blocks every screen until it returns. Run such work in a
coroutine with `ezui.async`:

```lua
local async = require("ezui.async")
local notifications = require("services.notifications")

async.task(function()
    local text = async.await(async.read("/sd/scripts/counter.lua"))
    async.await(async.sleep(500))
    notifications.post({
        title = "Read done",
        body = (text and #text or 0) .. " bytes",
        source = "system",
    })
end)
```

`async.task(fn)` runs `fn` as a coroutine and shows the spinner in the top
bar until it ends. `async.read`, `async.write`, `async.json_read` and
`async.sleep` return promises; `async.await` waits for one and is only
valid inside a coroutine. For a loop that never ends, use the global
`spawn(fn)`, which does not show the spinner.

Do not do file or network work in `build` or `update`. Both run often.

Reference: [ezui.async](../api/ezui/async/).

## Handle failure

Most functions report failure by returning `nil` and a reason. They do not
raise an error.

```lua
local data, err = ez.storage.read_file("/fs/notes.txt")
if not data then
    print("cannot read: " .. err)   -- cannot read: File not found
    return
end
```

An error that does escape from `build`, a key handler or a callback does
not crash the device. ezOS replaces the screen content with "This screen
hit an error" and the message, and Back closes the screen.

## Memory

The Lua heap is in the 8 MB of PSRAM, shared with the display buffer and
the firmware. The main loop collects garbage in small steps, so you
rarely need to. Two habits keep a screen light:

- Build strings with `table.concat` when you join many parts in a loop.
  Each `..` makes a new string.
- Release what you no longer show. A screen instance and everything its
  callbacks reference stay alive until the screen is popped and its
  timers and subscriptions are gone.

`collectgarbage("count")` returns the Lua heap size in KB, and
`ez.system.gc()` runs a full collection.

## Colours and coordinates

The display is 320 x 240 pixels with (0, 0) at the top left. Ask
`ez.display.get_width()` and `get_height()` when you need the size: the
simulator can run other panel sizes.

Colours are 16-bit RGB565 numbers. `ez.display.rgb(r, g, b)` packs three
0-255 values, and `ez.display.colors` has named constants:

```lua
local red = ez.display.colors.RED             -- 63488
local violet = ez.display.rgb(128, 64, 255)   -- 33311
```

In a screen, prefer `require("ezui.theme").color("ACCENT")` and the other
theme names, so the colour follows the user's theme.

## Random numbers

`math.random` is fine for games. Do not use it for a value that another
node could try to predict, such as an id or a nonce in a packet. Use
`ez.crypto.random_int(lo, hi)` or `ez.crypto.random_bytes(n)`, which come
from the hardware random number generator.

## Test-only modules

`ez.debug` and `ez.bench` exist for the project's test suite. They are in
the reference for completeness, they can change without notice, and an
app must not call them.

## Document a module

The reference pages for `ezui`, `services`, `engine` and `util` are
generated from comments in the Lua source. A public function has a block
of `---` lines directly above it with a `@function name(args)` line, and
`@param` and `@return` lines where they help:

```lua
--- Merge partial state, rebuild the tree and schedule redraw.
--- @function instance:set_state(partial)
--- @param partial Table of fields to merge; omitted fields remain unchanged
```

Module-level blocks use `@bus` (with `@payload`) for an event the module
posts, `@pref` for a pref it owns and `@field` for an exported table or
constant. `@example` through `@end` encloses a Lua example. Functions
without a block are left out of the reference. Regenerate the site with
`python tools/generate_lua_docs.py`.
