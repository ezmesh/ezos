-- Run: lua tools/tests/ota_confirm.lua
-- services.ota_confirm marks the image valid only after both the
-- services-ready call and a frame with the Desktop at the stack root.
package.path = 'lua/?.lua;' .. package.path
local calls, state = 0, "pending_verify"
ez = {
    ota = {
        mark_valid = function() calls = calls + 1; state = "valid"; return true end,
        image_state = function() return state end,
    },
    log = function() end,
}
local function fresh()
    package.loaded['services.ota_confirm'] = nil
    calls, state = 0, "pending_verify"
    return require('services.ota_confirm')
end
local Desktop, Other = {}, {}

-- Frame first, then services.
local oc = fresh(); oc.set_desktop(Desktop)
oc.on_frame({ { _def = Other } }); assert(calls == 0)
oc.on_frame({ { _def = Desktop }, { _def = Other } }); assert(calls == 0)
oc.services_ready(); assert(calls == 1 and oc.confirmed())
oc.on_frame({ { _def = Desktop } }); oc.services_ready(); assert(calls == 1)

-- Services first, then frame.
oc = fresh(); oc.set_desktop(Desktop)
oc.services_ready(); assert(calls == 0 and not oc.confirmed())
oc.on_frame({}); oc.on_frame(nil); assert(calls == 0)
oc.on_frame({ { _def = Desktop } }); assert(calls == 1)

-- Desktop never registered: never confirms (rolls back on reset).
oc = fresh(); oc.services_ready(); oc.on_frame({ { _def = Desktop } })
assert(calls == 0)

-- Missing ez.ota (host / older firmware): no error.
oc = fresh(); oc.set_desktop(Desktop); ez.ota = nil
oc.services_ready(); oc.on_frame({ { _def = Desktop } }); assert(oc.confirmed())
print("ota_confirm: ok")
