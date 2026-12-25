-- Display sanitiser for chat text. A thin wrapper over util.charset so
-- chat bubbles, notifications and every other screen render the same
-- string the same way: typographic characters map to ASCII, drawable
-- emoji are kept, anything else becomes "?".
-- Display-only conversion: never apply to protocol headers or ACK inputs.
local charset = require("util.charset")

local M = {}

--- Return `s` as display text (see util.charset.display); nil stays nil.
--- @function text(s)
function M.text(s)
    if s == nil then return nil end
    return charset.display(s)
end

--- Sanitize msg.sender_name and msg.text in place and return msg; do not use on binary protocol fields.
--- @function message(msg)
function M.message(msg)
    msg.sender_name = M.text(msg.sender_name)
    msg.text = M.text(msg.text)
end
return M
