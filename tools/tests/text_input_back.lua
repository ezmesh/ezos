-- Host test: BACKSPACE in an empty text_input that is in edit mode must
-- leave edit mode and go back ("pop"); the physical back-arrow key sends
-- BACKSPACE and the T-Deck has no Esc. In a non-empty field it still
-- deletes. Run: lua tools/tests/text_input_back.lua
package.path = 'lua/?.lua;' .. package.path
ez = setmetatable({}, { __index = function() return setmetatable({}, {
    __index = function() return function() end end }) end })
package.preload['ezui.theme'] = function()
    return setmetatable({ M = {} }, { __index = function() return function() return 0 end end })
end
package.preload['ezui.text'] = function() return {} end
package.preload['ezui.async'] = function() return {} end
package.preload['services.ui_sounds'] = function() return { play = function() end } end
package.preload['ezui.screen'] = function() return { invalidate = function() end } end

local node = require('ezui.node')
local focus = require('ezui.focus')
require('ezui.widgets')

local function setup(value)
    local n = { type = 'text_input', value = value }
    focus.chain = { n }; focus.index = 1
    focus.enter_edit()
    return n
end

-- Non-empty: BACKSPACE deletes and stays in edit mode.
local n = setup('ab')
assert(focus.handle_key({ special = 'BACKSPACE' }, nil) == 'handled')
assert(n.value == 'a' and focus.editing)

-- Empty, no override: leaves edit mode and pops the screen.
n = setup('')
assert(focus.handle_key({ special = 'BACKSPACE' }, nil) == 'pop')
assert(not focus.editing)

-- Empty with on_empty_backspace override: the screen's result wins.
n = setup('')
n.on_empty_backspace = function() return 'handled' end
assert(focus.handle_key({ special = 'BACKSPACE' }, nil) == 'handled')

-- ESCAPE still only exits edit mode.
n = setup('x')
assert(focus.handle_key({ special = 'ESCAPE' }, nil) == 'handled')
assert(not focus.editing)
print('text_input back tests passed')
