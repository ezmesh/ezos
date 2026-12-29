-- Title index for offline reference dumps (.ezwiki), used by
-- screens/tools/wiki.lua. Pure: every read goes through a `read(offset,
-- length)` callback, so tools/tests/wiki.lua runs it on the host.
--
-- File layout (written by tools/wiki/build_wiki.py): fixed 128-byte
-- records, each ending in "\n", so a record is found by multiplication
-- and the index is never loaded whole.
--   record 0  "EZWIKI1 <count> <body file name>" padded with spaces
--   record i  [title:96][" "][offset:15 digits][" "][length:14 digits]["\n"]
-- Titles are printable ASCII, space padded, sorted by lowercased bytes.
-- offset/length locate the article (Markdown) inside the body file, which
-- sits in the same directory as the index.

local M = {}

M.REC = 128
M.TITLE = 96
M.MAGIC = "EZWIKI1"

--- Parse the header record. Returns { count, body } or nil, error.
--- @function parse_header(rec)
function M.parse_header(rec)
    if type(rec) ~= "string" or #rec < M.REC then return nil, "Not a wiki index" end
    local magic, count, body = rec:match("^(%S+) (%d+) ([%w%._%-]+)")
    if magic ~= M.MAGIC then return nil, "Not a wiki index" end
    return { count = tonumber(count), body = body }
end

--- Parse an entry record into { title, offset, length } or nil.
--- @function parse_entry(rec)
function M.parse_entry(rec)
    if type(rec) ~= "string" or #rec < M.REC then return nil end
    local off, len = rec:sub(M.TITLE + 1):match("^ (%d+) (%d+)\n")
    if not off then return nil end
    local title = rec:sub(1, M.TITLE):gsub(" +$", ""):gsub("[^\32-\126]", "?")
    return { title = title, offset = tonumber(off), length = tonumber(len) }
end

-- Search key of record i (1-based), lowercased title; nil on read error.
local function key_at(read, i)
    local rec = read(i * M.REC, M.TITLE)
    if not rec then return nil end
    return (rec:gsub(" +$", "")):lower()
end

--- Entries whose title starts with `prefix` (case-insensitive), at most
--- `max`, found by binary search: about log2(count) small reads plus
--- one read for the result block. Returns list, more (bool) or nil, err.
--- @function search(read, count, prefix, max)
function M.search(read, count, prefix, max)
    prefix = (prefix or ""):lower()
    local lo, hi = 1, count + 1
    while lo < hi do
        local mid = (lo + hi) // 2
        local k = key_at(read, mid)
        if not k then return nil, "Read error" end
        if k < prefix then lo = mid + 1 else hi = mid end
    end
    local out = {}
    local n = math.min(max + 1, count - lo + 1)
    if n <= 0 then return out, false end
    local block = read(lo * M.REC, n * M.REC)
    if not block then return nil, "Read error" end
    for j = 0, n - 1 do
        local e = M.parse_entry(block:sub(j * M.REC + 1, (j + 1) * M.REC))
        if not e or e.title:lower():sub(1, #prefix) ~= prefix then break end
        out[#out + 1] = e
    end
    local more = #out > max
    if more then out[#out] = nil end
    return out, more
end

return M
