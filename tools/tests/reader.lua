-- Host test for the SD reader: section cuts, back paging, saved
-- positions, text sizes and ASCII sanitising. Run: lua tools/tests/reader.lua
package.path = 'lua/?.lua;' .. package.path
local rt = require('util.reader_text')

-- Pure helpers ---------------------------------------------------------
assert(rt.cut('abc\ndef', true) == 7)
assert(rt.cut('aaaa\nbb', false) == 5)               -- after last newline
assert(rt.cut('aaaa bbb', false) == 5)               -- else after a space
local em = '\226\128\148'                            -- U+2014, 3 bytes
assert(rt.cut('aaaaaa' .. em:sub(1, 2), false) == 6) -- no split character
assert(rt.skip_partial('\128\129x') == 2)
assert(rt.prev_start('xx\nyy', 10) == 13)
assert(rt.prev_start('xxyy', 0) == 0)
assert(rt.sanitize('a' .. em .. 'b\r\n\tc\226\128\156q\226\128\157 \195\169') ==
    'a--b\n    c"q" e')
assert(rt.clamp(500, 100) == 99 and rt.clamp(5, 0) == 0)
assert(rt.percent(50, 200) == 25)
local rows = {}
for i = 1, 12 do rows = rt.remember(rows, '/sd/' .. i, i, 0) end
assert(#rows == rt.MAX_BOOKS and rows[1].path == '/sd/12')
rows = rt.remember(rows, '/sd/9', 7, 3)
assert(#rows == rt.MAX_BOOKS and rows[1].offset == 7)
local o, s = rt.find_position(rows, '/sd/9'); assert(o == 7 and s == 3)
assert(rt.find_position({ 'junk', { path = '/x', offset = 'bad' } }, '/x') == 0)
assert(rt.size_index('xlarge') == 3 and rt.size_index('?') == 1)

-- Screen with stubbed ezui / storage -------------------------------------
local prefs, reads = {}, {}
local line = string.rep('word ', 15) .. '\n'
local data = string.rep(line, 1000) .. em .. '\255'   -- ~80 KB
local ui = {}
function ui.scroll(opts, child) opts.children = {child}; return opts end
function ui.padding(_, child) return child end
function ui.text_widget(text, opts) return {text = text, opts = opts} end
function ui.markdown(text, opts) return {text = text, opts = opts} end
function ui.vbox(_, children) return {children = children} end
function ui.hint_bar() return {} end
package.loaded.ezui = ui
package.loaded['ezui.screen'] = {invalidate = function() end}
local json = {}
ez = {storage = {
    get_pref = function(k, d) return prefs[k] or d end,
    set_pref = function(k, v) prefs[k] = v; return true end,
    json_decode = function(s) return json[s] or {} end,
    json_encode = function(v) local key = tostring(v); json[key] = v; return key end,
    file_size = function() return #data end,
    read_bytes = function(_, offset, n)
        reads[#reads + 1] = n
        return data:sub(offset + 1, offset + n)
    end,
}}
local Reader = require('screens.tools.reader')
local function instance(path)
    local r = setmetatable({_state = {path = path}}, {__index = Reader})
    function r:set_state(update)
        for k, v in pairs(update) do self._state[k] = v end
        self:build(self._state)
        self.body._view_h, self.body._content_h = 160, 2000
    end
    r:on_enter()
    return r
end

local r = instance('/sd/book.txt')
assert(r.offset == 0 and r._state.text:sub(-1) == '\n')
assert(#r._state.text <= rt.CHUNK)
-- Down at the bottom of a section moves on to the next one.
r.body.scroll_offset = 1840
r:handle_key({special = 'DOWN'})
local second = r.offset
assert(second > 0 and second % #line == 0)              -- line aligned
-- Up at the top goes back to a section ending exactly at `second`.
r:handle_key({special = 'UP'})
assert(r.next_offset == second and r.body.scroll_offset == 1000000)
r:handle_key({special = 'LEFT'})                         -- page scroll
r:on_exit()
r = instance('/sd/book.txt')
assert(r.offset == 0 and r.body.scroll_offset > 0)        -- position restored
-- Walk to the end: never reads more than CHUNK, text stays ASCII.
for _ = 1, 100 do r.body.scroll_offset = 1840; r:handle_key({special = 'DOWN'}) end
assert(r.next_offset == #data)
assert(not r._state.text:find('[\128-\255]') and r._state.text:find('-%?$'))
for _, n in ipairs(reads) do assert(n <= rt.CHUNK) end
-- Text size cycles and persists; markdown gets the font too.
r:handle_key({character = 'z'})
assert(prefs.reader_size == 'large')
r = instance('/sd/notes.md')
assert(r.body.children[1].opts.font == 'ark16')
assert(r:handle_key({special = 'BACKSPACE'}) == 'pop')
-- Irregular line lengths: going back from a later section must end the
-- previous section exactly where the current one starts (no overlap).
local parts = {}
for i = 1, 3000 do parts[#parts + 1] = string.rep('x', (i * 37) % 113) .. '\n' end
data = table.concat(parts)
r = instance('/sd/prose.txt')
for _ = 1, 3 do r.body.scroll_offset = 1840; r:handle_key({special = 'DOWN'}) end
for _ = 1, 3 do
    local cur = r.offset
    r.body.scroll_offset = 0
    r:handle_key({special = 'UP'})
    assert(r.next_offset == cur and r.offset < cur)
end
-- Empty and unreadable files.
data = ''
r = instance('/sd/empty.txt'); assert(r.loaded and r._state.text == '')
data = 'x'
ez.storage.read_bytes = function() return nil end
r = instance('/sd/missing.txt'); assert(r._state.error)
print('reader tests passed')
