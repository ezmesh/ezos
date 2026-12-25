-- Run: lua tools/tests/log_tail.lua
-- Checks services.log_persist.read_tail against a naive split, and that it
-- reads only the tail of the history (issue #525).
package.path = 'lua/?.lua;' .. package.path
local files, bytes_read = {}, 0
ez = {
    storage = {
        read_file = function(p) return files[p] end,
        file_size = function(p) return files[p] and #files[p] or nil end,
        read_bytes = function(p, off, len)
            local f = files[p]
            if not f or off >= #f then return nil end
            local s = f:sub(off + 1, off + len)
            bytes_read = bytes_read + #s
            return s
        end,
    },
    system = {},
}
local lp = require('services.log_persist')
local cur, old = lp.get_paths()

local function naive(all, n)
    local lines = {}
    for l in (all .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = l end
    if all:sub(-1) == "\n" then lines[#lines] = nil end
    local out = {}
    for i = math.max(1, #lines - n + 1), #lines do out[#out + 1] = lines[i] end
    return table.concat(out, "\n")
end

local function mk(prefix, count)
    local t = {}
    for i = 1, count do t[#t + 1] = string.format("%s line %d %s\n", prefix, i, ("x"):rep(i % 90)) end
    return table.concat(t)
end

local cases = {
    { old = nil, cur = nil },
    { old = nil, cur = "single" },
    { old = nil, cur = "a\nb\n" },
    { old = "o1\no2\n", cur = "" },
    { old = mk("old", 900), cur = mk("cur", 20) },
    { old = mk("old", 900), cur = mk("cur", 1200) .. "partial" },
    { old = "no newline at all", cur = "x\n" },
    { old = "\n\n\n", cur = "\n" },
}
for ci, c in ipairs(cases) do
    files = { [old] = c.old, [cur] = c.cur }
    local all = (c.old or "") .. (c.cur or "")
    for _, n in ipairs({ 1, 2, 5, 50, 600, 5000 }) do
        local got, want = lp.read_tail(n), naive(all, n)
        assert(got == want, string.format("case %d n=%d: %q vs %q", ci, n, got:sub(-80), want:sub(-80)))
    end
    assert(lp.read_tail(0) == all)
end

-- 600 lines from a full 64 KiB current file must not read the whole history.
files = { [old] = mk("old", 1500), [cur] = mk("cur", 1500) }
bytes_read = 0
lp.read_tail(600)
assert(bytes_read < 64 * 1024, "read " .. bytes_read .. " bytes for a 600-line tail")
assert(lp.signature() == "0:0")
-- One read for a typical 600-line request when the current file holds it.
local calls = 0
local rb = ez.storage.read_bytes
ez.storage.read_bytes = function(...) calls = calls + 1; return rb(...) end
lp.read_tail(600)
assert(calls == 1, "read_bytes calls: " .. calls)

-- append_lines: feeding a history in arbitrary pieces gives the same
-- lines as a one-shot split, including a partial line completed later.
local function split(all)
    local t = {}
    if all == "" then return t end
    if all:sub(-1) == "\n" then all = all:sub(1, -2) end
    for l in (all .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end
local text = mk("a", 40) .. "tail-without-nl" .. "-continued\n" .. mk("b", 30) .. "open"
for _, step in ipairs({ 1, 3, 7, 64, 1000 }) do
    for _, cap in ipairs({ 5, 50, 1000 }) do
        local lines, open_tail = {}, false
        for i = 1, #text, step do
            open_tail = lp.append_lines(lines, text:sub(i, i + step - 1), open_tail, cap)
        end
        local want = split(text)
        assert(open_tail == true)
        local first = math.max(1, #want - cap + 1)
        assert(#lines == #want - first + 1, ("step %d cap %d: %d lines"):format(step, cap, #lines))
        for i = first, #want do assert(lines[i - first + 1] == want[i], ("step %d cap %d line %d"):format(step, cap, i)) end
    end
end

-- read_tail reports an unterminated last line; read_current returns only
-- bytes past the offset.
files = { [cur] = "x\ny" }
local body, open_tail = lp.read_tail(10)
assert(body == "x\ny" and open_tail == true)
files = { [cur] = "x\ny\n" }
body, open_tail = lp.read_tail(10)
assert(body == "x\ny" and open_tail == false)

-- read_current serves appends from memory, without file reads.
files = {}
ez.storage.mkdir = function() end
ez.storage.append_file = function(p, c) files[p] = (files[p] or "") .. c; return true end
ez.storage.write_file = function(p, c) files[p] = c; return true end
ez.storage.remove = function(p) files[p] = nil end
local chunks = { "one\n", "two\nthr" }
ez.system.drain_logs = function() return table.remove(chunks, 1) end
lp.clear()
local _, base = lp.position()
lp.flush()
local before = bytes_read
assert(lp.read_current(base) == "one\ntwo\nthr")
assert(bytes_read == before, "read_current hit the file")
print("log_tail OK")
