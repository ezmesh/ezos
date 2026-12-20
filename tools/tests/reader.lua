package.path = 'lua/?.lua;' .. package.path
local saved = {}
local data = string.rep('Text\n', 1000) .. '\255'
local ui = {}
function ui.scroll(opts, child) opts.children = {child}; return opts end
function ui.padding(_, child) return child end
function ui.text_widget(text) return {text=text} end
function ui.markdown(text) return {text=text} end
function ui.vbox(_, children) return {children=children} end
function ui.hint_bar() return {} end
package.loaded.ezui = ui
package.loaded['ezui.screen'] = {invalidate=function() end}
ez = {storage={
    get_pref=function() return '' end,
    json_decode=function() return saved end,
    json_encode=function(value) saved=value; return '' end,
    set_pref=function() return true end,
    file_size=function() return #data end,
    read_bytes=function(_, offset, n) return data:sub(offset+1, offset+n) end,
}}
local Reader = require('screens.tools.reader')
local function instance(path)
    local r = setmetatable({_state={path=path}}, {__index=Reader})
    function r:set_state(update)
        for k,v in pairs(update) do self._state[k]=v end
        self:build(self._state)
    end
    r:on_enter()
    return r
end
local r = instance('/sd/test.txt')
assert(#r._state.text == 2048)
r:handle_key({special='RIGHT'})
assert(r.offset == 2048)
r:handle_key({special='DOWN'})
r:on_exit()
r = instance('/sd/test.txt')
assert(r.offset == 2048 and r.body.scroll_offset == 160)
r:handle_key({special='RIGHT'})
assert(not r._state.text:find('[\128-\255]'))
assert(r:handle_key({special='BACKSPACE'}) == 'pop')
data = 'short'
r = instance('/sd/test.txt')
assert(r.offset == 0)
for i=1,12 do instance('/sd/'..i..'.md'):on_exit() end
assert(#saved == 8)
data = ''
r = instance('/sd/empty.txt')
assert(r.loaded and r._state.text == '')
data = 'unreadable'
ez.storage.read_bytes=function() return nil end
r = instance('/sd/missing.txt')
assert(r._state.error)
print('reader tests passed')
