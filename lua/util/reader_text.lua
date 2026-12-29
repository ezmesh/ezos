-- Pure text helpers for the SD reader (screens/tools/reader.lua): section
-- boundaries inside a byte stream, the saved-position list and display
-- sanitising. No ez.* calls, so tools/tests/reader.lua runs them on the host.
--
-- A "section" is the run of bytes the reader keeps in RAM at once. It
-- starts at a byte offset and ends at the last line break of a CHUNK-sized
-- read, so a section never splits a line, a Markdown block line or a UTF-8
-- character. Offsets are bytes, so they stay valid when the font changes.

local charset = require("util.charset")

local M = {}

M.CHUNK = 4096        -- bytes read per section; far below read_bytes caps
M.MAX_BOOKS = 8       -- remembered positions (newest first)

local function is_cont(b) return b and b >= 0x80 and b <= 0xBF end

--- Length of the prefix of `data` that forms a section. `at_eof` says the
--- read reached the end of the file, in which case all of it is used.
--- Otherwise the cut is after the last "\n" in the second half, else after
--- the last space, else before any trailing partial UTF-8 character.
--- @function cut(data, at_eof)
function M.cut(data, at_eof)
    local n = #data
    if at_eof or n == 0 then return n end
    local half = n // 2
    for i = n, half, -1 do
        if data:byte(i) == 10 then return i end
    end
    for i = n, half, -1 do
        if data:byte(i) == 32 then return i end
    end
    -- Back off over continuation bytes and the lead byte they belong to.
    local i = n
    while i > 1 and is_cont(data:byte(i)) do i = i - 1 end
    if data:byte(i) >= 0xC0 then return i - 1 end
    return n
end

--- Number of leading UTF-8 continuation bytes in `data`. A saved offset in
--- a file that changed may land mid-character; those bytes are skipped.
--- @function skip_partial(data)
function M.skip_partial(data)
    local i = 0
    while i < 3 and is_cont(data:byte(i + 1)) do i = i + 1 end
    return i
end

--- Start offset of the section before `offset`, given `window`, the bytes
--- of the file from `window_start` up to `offset`. The section begins just
--- after the first line break in the window, so it ends exactly at `offset`;
--- a window starting at 0 or with no line break starts at `window_start`.
--- @function prev_start(window, window_start)
function M.prev_start(window, window_start)
    if window_start <= 0 then return 0 end
    local nl = window:find("\n", 1, true)
    if nl and nl < #window then return window_start + nl end
    return window_start + M.skip_partial(window)
end

-- Latin-1 letters U+00C0..U+00FF folded to ASCII (one entry per code
-- point; "x" and "/" are the multiplication and division signs). Books in
-- Dutch, German, French or Spanish stay readable instead of showing "?".
local LATIN1 = "AAAAAAACEEEEIIIIDNOOOOOxOUUUUYTsaaaaaaaceeeeiiiidnooooo/ouuuuyty"
local FOLD = { ["\195\134"] = "AE", ["\195\166"] = "ae", ["\195\159"] = "ss",
               ["\197\146"] = "OE", ["\197\147"] = "oe" }
for i = 0, 63 do
    local seq = "\195" .. string.char(0x80 + i)
    FOLD[seq] = FOLD[seq] or LATIN1:sub(i + 1, i + 1)
end

--- Text safe for the bitmap fonts: CR dropped, tab -> four spaces, Latin-1
--- accented letters folded to their base letter, every line then passed
--- through util.charset (typographic characters mapped to ASCII, other
--- non-ASCII to "?"). Line breaks are kept.
--- @function sanitize(s)
function M.sanitize(s)
    s = s:gsub("\r", ""):gsub("\t", "    ")
    s = s:gsub("[\195\197][\128-\191]", FOLD)
    return (s:gsub("[^\n]+", charset.ascii))
end

--- Find the saved position for `path` in the decoded list `rows`.
--- Returns offset, scroll (both 0 when unknown or malformed).
--- @function find_position(rows, path)
function M.find_position(rows, path)
    if type(rows) ~= "table" then return 0, 0 end
    for _, row in ipairs(rows) do
        if type(row) == "table" and row.path == path then
            return math.max(0, math.floor(tonumber(row.offset) or 0)),
                   math.max(0, math.floor(tonumber(row.scroll) or 0))
        end
    end
    return 0, 0
end

--- New position list with `path` first and at most MAX_BOOKS entries.
--- @function remember(rows, path, offset, scroll)
function M.remember(rows, path, offset, scroll)
    local out = { { path = path, offset = offset, scroll = scroll } }
    if type(rows) == "table" then
        for _, row in ipairs(rows) do
            if #out >= M.MAX_BOOKS then break end
            if type(row) == "table" and type(row.path) == "string"
                and row.path ~= path then
                out[#out + 1] = row
            end
        end
    end
    return out
end

--- Clamp a saved offset to a file of `size` bytes.
--- @function clamp(offset, size)
function M.clamp(offset, size)
    if size <= 0 then return 0 end
    return math.max(0, math.min(offset, size - 1))
end

--- Whole percentage of the file before `offset`.
--- @function percent(offset, size)
function M.percent(offset, size)
    if size <= 0 then return 100 end
    return math.floor(offset * 100 / size)
end

-- Reader text sizes: id -> body font and scroll step for one line.
M.SIZES = {
    { id = "normal", label = "Normal",      font = "ark12", line = 14 },
    { id = "large",  label = "Large",       font = "ark16", line = 18 },
    { id = "xlarge", label = "Extra large", font = "large", line = 26 },
}

--- Index into SIZES for a stored id (1 when unknown).
--- @function size_index(id)
function M.size_index(id)
    for i, s in ipairs(M.SIZES) do if s.id == id then return i end end
    return 1
end

return M
