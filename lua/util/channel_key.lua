-- Channel key helpers shared by the channels service, the join screen
-- and the host test (tools/tests/channel_key.lua). Pure Lua, no ez.*.
--
-- Stock MeshCore (companion apps, meshcore-cli, meshcore_py) shares a
-- private channel as its raw 128-bit AES key written as 32 hex digits
-- (meshcore_py prints `channel_secret.hex()`, lowercase, and parses
-- with `bytes.fromhex`). A "#name" hashtag channel uses
-- key = SHA-256("#name")[0..16], which is what ezOS already derives
-- when a channel is joined with its own name as the password.

local M = {}

M.KEY_LEN = 16
M.HEX_LEN = 32

--- Parse a user-typed raw channel key. Accepts exactly 32 hex digits
--- (either case); spaces, ':' and '-' between digits are ignored so a
--- key copied in groups still parses. Returns the 16-byte key, or nil
--- when the input is not a raw key (it is then a password).
--- @function parse_hex(s)
function M.parse_hex(s)
    if type(s) ~= "string" then return nil end
    local hex = s:gsub("[%s:%-]", "")
    if #hex ~= M.HEX_LEN or hex:find("[^0-9a-fA-F]") then return nil end
    return (hex:gsub("..", function(b) return string.char(tonumber(b, 16)) end))
end

--- True when the input would be taken as a raw key by parse_hex.
--- @function is_hex_key(s)
function M.is_hex_key(s)
    return M.parse_hex(s) ~= nil
end

--- Format a 16-byte key as the 32 lowercase hex digits stock MeshCore
--- uses. Returns nil for anything that is not 16 bytes.
--- @function to_hex(key)
function M.to_hex(key)
    if type(key) ~= "string" or #key ~= M.KEY_LEN then return nil end
    return (key:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

--- Split a 32-digit hex key into four groups of eight for display on
--- the narrow screen ("0011aabb ccddeeff ...").
--- @function grouped(hex)
function M.grouped(hex)
    if type(hex) ~= "string" then return "" end
    return (hex:gsub("(%x%x%x%x%x%x%x%x)", "%1 "):gsub(" $", ""))
end

return M
