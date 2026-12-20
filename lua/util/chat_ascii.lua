-- Display-only conversion: never apply to protocol headers or ACK inputs.
local M = {}
function M.text(s)
    if s == nil then return nil end
    return (s:gsub("[^ -~]", "?"))
end
function M.message(msg)
    msg.sender_name = M.text(msg.sender_name)
    msg.text = M.text(msg.text)
end
return M
