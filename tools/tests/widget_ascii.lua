-- Host test (issue #481): text and list_item widgets draw printable ASCII
-- only, whatever string a screen hands them (peer names, map labels).
-- Run: lua tools/tests/widget_ascii.lua
package.path = 'lua/?.lua;' .. package.path

local any
local amt = {}
amt.__index = function() return any end
amt.__call = function() return any end
for _, op in ipairs({ '__add', '__sub', '__mul', '__div', '__mod', '__unm',
                      '__idiv', '__concat', '__lt', '__le' }) do
    amt[op] = function() return 0 end
end
any = setmetatable({}, amt)
ez = setmetatable({ log = function() end }, { __index = function() return any end })

local theme = setmetatable({
    set_font = function() end,
    font_height = function() return 12 end,
    text_width = function(s) return #s * 6 end,
    color = function() return 0 end,
    M = { ROW_H = 28, ROW2_H = 34, TILE = 20 },
}, { __index = function() return any end })
package.loaded['ezui.theme'] = theme
package.loaded['ezui.text'] = {
    truncate = function(s) return s end,
    wrap = function(s) return { s } end,
}
local real_require = require
require = function(name)
    if package.loaded[name] then return package.loaded[name] end
    if name == 'ezui.widgets' or name == 'ezui.node' or name == 'util.charset' then
        return real_require(name)
    end
    return any
end

local node = require('ezui.node')
require('ezui.widgets')

local fails = 0
local function check(cond, msg)
    if not cond then fails = fails + 1; print('FAIL: ' .. msg) else print('ok   ' .. msg) end
end

local drawn = {}
local d = setmetatable({ draw_text = function(_, _, s) drawn[#drawn + 1] = s end },
    { __index = function() return function() end end })

local text = node.handler('text')
local n = { type = 'text', value = 'Caf\xC3\xA9 \xE2\x80\x94 \xF0\x9F\x98\x80' }
text.measure(n, 300, 100)
text.draw(n, d, 0, 0, 300, 12)
check(drawn[1] == 'Caf? -- ?', 'text node draws ASCII, got ' .. tostring(drawn[1]))
check(not drawn[1]:find('[^\32-\126]'), 'no byte outside printable ASCII')

n.value = 'Plain'
text.measure(n, 300, 100); drawn = {}
text.draw(n, d, 0, 0, 300, 12)
check(drawn[1] == 'Plain', 'a changed value is re-sanitised')

local row = { type = 'list_item', title = 'N\xC3\xB8de\x01', subtitle = '\xE2\x80\x9Chi\xE2\x80\x9D' }
node.handler('list_item').measure(row, 300, 100)
check(row.title == 'N?de?', 'list_item title sanitised, got ' .. row.title)
check(row.subtitle == '"hi"', 'list_item subtitle maps curly quotes, got ' .. row.subtitle)

if fails > 0 then print(fails .. ' failure(s)'); os.exit(1) end
print('all passed')
