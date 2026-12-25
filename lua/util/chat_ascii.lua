-- Display-only conversion: never apply to protocol headers or ACK inputs.
local M = {}

-- Common typographic characters (UTF-8 byte sequences) and their ASCII
-- stand-ins. Applied before the catch-all so "a -- b" survives instead of
-- turning into "a ??? b". Same set as settings/whats_new.
local TYPOGRAPHIC = {
    {"\xE2\x80\x94", "--"}, -- em-dash
    {"\xE2\x80\x93", "-"},  -- en-dash
    {"\xE2\x80\xA6", "..."},-- ellipsis
    {"\xE2\x80\x98", "'"},  -- left single quote
    {"\xE2\x80\x99", "'"},  -- right single quote
    {"\xE2\x80\x9C", '"'},  -- left double quote
    {"\xE2\x80\x9D", '"'},  -- right double quote
    {"\xE2\x80\xA2", "*"},  -- bullet
    {"\xC2\xB7", "*"},       -- middle dot
}
--- Map common typographic characters to ASCII, then replace each remaining byte outside printable ASCII with ?, keeping emoji the display can draw; nil stays nil. Only use on display text.
--- @function text(s)
local function ascii_run(s)
    for _, r in ipairs(TYPOGRAPHIC) do s = s:gsub(r[1], r[2]) end
    return (s:gsub("[^ -~]", "?"))
end

function M.text(s)
    if s == nil then return nil end
    -- Emoji the display can draw are kept (util.charset); the rest of the
    -- string gets the byte-wise ASCII treatment above.
    return require("util.charset").map_non_emoji(s, ascii_run)
end
--- Sanitize msg.sender_name and msg.text in place and return msg; do not use on binary protocol fields.
--- @function message(msg)
function M.message(msg)
    msg.sender_name = M.text(msg.sender_name)
    msg.text = M.text(msg.text)
end
return M
