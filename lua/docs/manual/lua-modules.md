# Using Lua modules

The Lua API has two layers: firmware bindings under `ez.*` and modules
loaded with `require()`. The website reference groups Lua modules into
UI framework (`ezui`), services, engines and utilities. See the
[ezui getting-started guide](ezui.md) for screens, lists and dialogs.

## Services

Boot starts shared services once. Apps should use their public methods,
not call `init()` again or write their private storage formats. Returned
live tables are read-only to callers unless a method says otherwise.
Check return values: a queued message is not a delivery confirmation.

```lua
local contacts = require("services.contacts")
local notifications = require("services.notifications")
local count = contacts.count()
notifications.post({
    title = "Contacts",
    body = tostring(count) .. " saved contacts",
    source = "system",
})
```

Subscribe only while needed and unsubscribe when leaving the owning
screen or stopping the service. Bus callbacks receive `(topic, payload)`.
A raw `mesh/packet` event is not authenticated. Use a service's verified
message events for application behavior.

```lua
local token = ez.bus.subscribe("contacts/changed", function(topic, key)
    -- Refresh the screen's contact list here.
end)
-- In the matching cleanup path:
ez.bus.unsubscribe(token)
```

## Engines and utilities

Engines own shared playback or game state. Utilities provide parsing,
formatting and other helpers; some, such as map preferences and timezones,
also persist settings. The API pages list their owned preferences.

```lua
local calculator = require("util.calculator")
local value, err = calculator.evaluate("sqrt(81) + 2", 0)
local text = value and calculator.format(value) or err
```

Functions that may yield must run inside `spawn()` or an ezui async task
when their API requires it. Never call blocking work every render frame.
Use the ASCII helpers for displayed text, never for binary protocol data.

## Documentation comments

Public Lua functions use contiguous `---` comments with an explicit
`@function name(args)` line. `@param` and `@return` explain inputs and
results. Module-level `@bus`, `@pref` and `@field` blocks document emitted
events, owned preferences and exported tables/constants. Each block has
one declaration. `@payload` describes the event data. `@example` through
`@end` encloses a Lua example. Private/local helpers are not exported by
the documentation generator unless explicitly annotated.
