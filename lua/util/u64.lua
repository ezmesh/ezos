-- Unsigned 64-bit integers for wire fields that must not depend on the
-- width of lua_Integer. The firmware runs Lua with 32-bit integers
-- (LUA_32BITS), so a value such as a millisecond unix timestamp does not
-- fit, and string.pack/unpack("<I8") truncates or raises. A u64 here is
-- a table { hi, lo } holding the two 32-bit halves as bit patterns (each
-- half may read as negative on a 32-bit build; only its low 32 bits
-- matter). Works the same on 64-bit Lua. Treat values as immutable.

local M = {}

local MASK = 0xFFFFFFFF   -- -1 on 32-bit Lua, 2^32-1 on 64-bit; both keep 32 bits

local function norm(x) return x & MASK end

--- Builds a u64 from two 32-bit halves.
--- @function new(hi, lo)
function M.new(hi, lo) return { hi = norm(hi or 0), lo = norm(lo or 0) } end

M.ZERO = M.new(0, 0)

--- Interprets a Lua integer's low 32 bits as unsigned.
--- @function from_u32(x)
function M.from_u32(x) return M.new(0, x) end

--- Compares two u64: -1, 0 or 1.
--- @function cmp(a, b)
function M.cmp(a, b)
    if a.hi ~= b.hi then return math.ult(a.hi, b.hi) and -1 or 1 end
    if a.lo ~= b.lo then return math.ult(a.lo, b.lo) and -1 or 1 end
    return 0
end

--- Largest of the given u64 values; nil arguments after the first are skipped.
--- @function max(a, ...)
function M.max(a, ...)
    for i = 1, select("#", ...) do
        local b = select(i, ...)
        if b and M.cmp(b, a) > 0 then a = b end
    end
    return a
end

--- a + n, where 0 <= n < 2^31. Wraps at 2^64.
--- @function add_small(a, n)
function M.add_small(a, n)
    local lo = norm(a.lo + n)
    local hi = a.hi
    if math.ult(lo, a.lo) then hi = hi + 1 end   -- carry out of the low half
    return M.new(hi, lo)
end

--- Unsigned 32-bit x times m (0 <= m < 2^15) as a u64.
--- @function mul_u32(x, m)
function M.mul_u32(x, m)
    x = norm(x)
    local a, b = (x >> 16) & 0xFFFF, x & 0xFFFF   -- x = a * 2^16 + b
    local am = a * m                               -- < 2^31
    local r = M.new(am >> 16, (am << 16) & MASK)
    return M.add_small(r, b * m)                   -- b * m < 2^31
end

--- 16 lowercase hex digits, most significant first.
--- @function to_hex(a)
function M.to_hex(a)
    return string.format("%08x%08x", a.hi, a.lo)
end

--- Parses up to 16 hex digits; nil if malformed.
--- @function from_hex(s)
function M.from_hex(s)
    if type(s) ~= "string" or not s:match("^%x+$") or #s > 16 then return nil end
    s = string.rep("0", 16 - #s) .. s
    return M.new(tonumber(s:sub(1, 8), 16), tonumber(s:sub(9, 16), 16))
end

--- 8 bytes little-endian (the "<I8" wire layout).
--- @function pack_le(a)
function M.pack_le(a)
    return string.pack("<I4I4", a.lo, a.hi)
end

--- Reads 8 bytes little-endian at `pos` (default 1).
--- @function unpack_le(s, pos)
function M.unpack_le(s, pos)
    local lo, hi = string.unpack("<I4I4", s, pos)
    return M.new(hi, lo)
end

return M
