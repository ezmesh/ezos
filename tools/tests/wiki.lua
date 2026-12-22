-- Host test for the offline wiki index (util.wiki_index) and the Reader's
-- byte-range mode. Run: lua tools/tests/wiki.lua
package.path = 'lua/?.lua;' .. package.path
local wi = require('util.wiki_index')

-- Build an index the way tools/wiki/build_wiki.py does.
local titles = {}
for i = 1, 500 do titles[#titles + 1] = string.format('Place %03d', i) end
for _, t in ipairs({'amsterdam', 'Amstelveen', 'Arnhem', 'Zwolle', 'Utrecht'}) do
    titles[#titles + 1] = t
end
table.sort(titles, function(a, b) return a:lower() < b:lower() end)
local recs = {('EZWIKI1 ' .. #titles .. ' x.wiki.md'):rep(1) ..
    string.rep(' ', 127 - #('EZWIKI1 ' .. #titles .. ' x.wiki.md')) .. '\n'}
for i, t in ipairs(titles) do
    recs[#recs + 1] = t .. string.rep(' ', 96 - #t) ..
        string.format(' %015d %014d\n', i * 100, 50 + i)
end
local index = table.concat(recs)
assert(#index == (#titles + 1) * 128)
local reads = 0
local function read(o, n) reads = reads + 1; return index:sub(o + 1, o + n) end

local h = wi.parse_header(read(0, 128))
assert(h and h.count == #titles and h.body == 'x.wiki.md')
assert(not wi.parse_header(('junk'):rep(40)))

reads = 0
local r, more = wi.search(read, h.count, 'AMS', 20)
assert(#r == 2 and not more and r[1].title == 'Amstelveen' and r[2].title == 'amsterdam')
assert(reads <= 12)                                    -- log2(505) + 1
r, more = wi.search(read, h.count, 'place 1', 20)
assert(#r == 20 and more and r[1].title == 'Place 100')
r = wi.search(read, h.count, 'zwolle', 20); assert(#r == 1 and r[1].offset > 0)
r = wi.search(read, h.count, 'zz', 20); assert(#r == 0)
r = wi.search(read, h.count, '', 3); assert(#r == 3 and r[1].title == 'Amstelveen')
assert(not wi.search(function() return nil end, h.count, 'a', 5))

-- Reader limited to a byte range of a larger file -----------------------
local data = string.rep('before\n', 2000) ..
    '# Title\n\n' .. string.rep('inside line \195\169\n', 900) .. string.rep('after\n', 2000)
local start = #string.rep('before\n', 2000)
local stop = #data - #string.rep('after\n', 2000)
local prefs = {}
local ui = {}
function ui.scroll(opts, child) opts.children = {child}; return opts end
function ui.padding(_, child) return child end
function ui.text_widget(text, opts) return {text = text, opts = opts} end
function ui.markdown(text, opts) return {text = text, opts = opts, md = true} end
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
    read_bytes = function(_, o, n)
        assert(o >= start and o + n <= stop, 'read outside the article')
        return data:sub(o + 1, o + n)
    end,
}}
local Reader = require('screens.tools.reader')
local function instance()
    local rd = setmetatable({_state = {path = '/sd/w.wiki.md', start = start,
        stop = stop, md = true, name = 'Title'}}, {__index = Reader})
    function rd:set_state(u)
        for k, v in pairs(u) do self._state[k] = v end
        self:build(self._state)
        self.body._view_h, self.body._content_h = 160, 2000
    end
    rd:on_enter()
    return rd
end
local rd = instance()
assert(rd.offset == start and rd.title == 'Title' and rd.body.children[1].md)
assert(rd._state.text:find('^# Title') and rd._state.text:find('inside line e'))
for _ = 1, 50 do rd.body.scroll_offset = 1840; rd:handle_key({special = 'DOWN'}) end
assert(rd.next_offset == stop and not rd._state.text:find('after'))
for _ = 1, 50 do rd.body.scroll_offset = 0; rd:handle_key({special = 'UP'}) end
assert(rd.offset == start)
rd:handle_key({special = 'DOWN'}); rd.body.scroll_offset = 1840
rd:handle_key({special = 'DOWN'})
local saved = rd.offset
rd:on_exit()
rd = instance()
assert(rd.offset == saved and saved > start)          -- per-article position
print('wiki tests passed')
