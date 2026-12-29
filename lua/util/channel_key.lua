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

local function url_decode(s)
    s = s:gsub("+", " ")
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function url_encode(s)
    return (s:gsub("[^A-Za-z0-9_.~-]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

--- Parse the stock MeshCore channel share URL (the text in the
--- MeshCore app's channel QR code, see MeshCore docs/qr_codes.md):
--- `meshcore://channel/add?name=<urlenc>&secret=<32 hex>[&region_scope=<urlenc>]`.
--- Surrounding whitespace is ignored. Returns name, 16-byte key and
--- region scope (nil when absent), or nil when s is not such a URL or
--- its secret is not 32 hex digits.
--- @function parse_url(s)
function M.parse_url(s)
    if type(s) ~= "string" then return nil end
    s = s:match("^%s*(.-)%s*$")
    local query = s:match("^[Mm][Ee][Ss][Hh][Cc][Oo][Rr][Ee]://channel/add%?(.*)$")
    if not query then return nil end
    local params = {}
    for k, v in query:gmatch("([^&=]+)=([^&]*)") do params[k] = url_decode(v) end
    local secret = params.secret
    if not secret or #secret ~= M.HEX_LEN then return nil end
    local key = M.parse_hex(secret)
    if not key then return nil end
    local scope = params.region_scope
    if scope == "" then scope = nil end
    return params.name or "", key, scope
end

--- Build the stock MeshCore channel share URL for a channel name and
--- its 32-digit hex key, adding region_scope when scope is a region
--- name (not "" or "*"). Returns nil for a malformed key.
--- @function to_url(name, hex, scope)
function M.to_url(name, hex, scope)
    if type(hex) ~= "string" or not M.parse_hex(hex) or #hex ~= M.HEX_LEN then return nil end
    return "meshcore://channel/add?name=" .. url_encode(name or "")
        .. "&secret=" .. hex:lower()
        .. ((type(scope) == "string" and scope ~= "" and scope ~= "*")
            and ("&region_scope=" .. url_encode(scope)) or "")
end

return M
