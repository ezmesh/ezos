-- Display-only conversion: never apply to protocol headers or ACK inputs.
local M = {}
--- Replace each byte outside printable ASCII with ?; nil becomes an empty string. Only use on display text.
--- @function text(s)
function M.text(s)
    if s == nil then return nil end
    return (s:gsub("[^ -~]", "?"))
end
--- Sanitize msg.sender_name and msg.text in place and return msg; do not use on binary protocol fields.
--- @function message(msg)
function M.message(msg)
    msg.sender_name = M.text(msg.sender_name)
    msg.text = M.text(msg.text)
end
return M
