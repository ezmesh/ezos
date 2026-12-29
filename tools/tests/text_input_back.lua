-- Host test for text_input key routing in edit mode:
--  * BACKSPACE deletes; on an empty field a fresh press leaves edit mode
--    and goes back ("pop"), but an auto-repeat of a held key does not
--    (issue #487).
--  * Alt+M leaves edit mode and falls through (nil) so the global screen
--    menu opens; UP leaves edit mode and moves focus to the previous
--    node (issue #490).
-- Run: lua tools/tests/text_input_back.lua
package.path = 'lua/?.lua;' .. package.path
local now = 0
ez = setmetatable({ system = { millis = function() return now end } },
    { __index = function() return setmetatable({}, {
        __index = function() return function() end end }) end })
package.preload['ezui.theme'] = function()
    return setmetatable({ M = {} }, { __index = function() return function() return 0 end end })
end
package.preload['ezui.text'] = function() return {} end
package.preload['ezui.async'] = function() return {} end
package.preload['services.ui_sounds'] = function() return { play = function() end } end
package.preload['ezui.screen'] = function() return { invalidate = function() end } end

local focus = require('ezui.focus')
require('ezui.widgets')

local function setup(value, before)
    local n = { type = 'text_input', value = value }
    focus.chain = before and { before, n } or { n }
    focus.index = #focus.chain
    focus.enter_edit()
    return n
end
local BS = { special = 'BACKSPACE' }

-- Non-empty: BACKSPACE deletes and stays in edit mode.
local n = setup('ab')
now = 10000
assert(focus.handle_key(BS, nil) == 'handled')
assert(n.value == 'a' and focus.editing)

-- Empty, fresh press: leaves edit mode and pops the screen.
n = setup('')
now = 20000
assert(focus.handle_key(BS, nil) == 'pop')
assert(not focus.editing)

-- Held Back erasing a message: the repeats that reach the empty field
-- must not pop. A fresh press after a pause does.
n = setup('abc')
now = 30000
for _ = 1, 3 do
    assert(focus.handle_key(BS, nil) == 'handled'); now = now + 80
end
assert(n.value == '')
for _ = 1, 10 do
    assert(focus.handle_key(BS, nil) == 'handled'); now = now + 80
end
assert(focus.editing)
now = now + 1000
assert(focus.handle_key(BS, nil) == 'pop')

-- Empty with on_empty_backspace override: the screen's result wins.
n = setup('')
now = now + 5000
n.on_empty_backspace = function() return 'handled' end
assert(focus.handle_key(BS, nil) == 'handled')

-- ESCAPE still only exits edit mode.
n = setup('x')
assert(focus.handle_key({ special = 'ESCAPE' }, nil) == 'handled')
assert(not focus.editing)

-- Alt+M is not typed; it leaves edit mode and is left unhandled.
n = setup('hi')
assert(focus.handle_key({ character = 'm', alt = true }, nil) == nil)
assert(n.value == 'hi' and not focus.editing)

-- Plain m is still typed.
n = setup('hi')
assert(focus.handle_key({ character = 'm' }, nil) == 'handled')
assert(n.value == 'him')

-- UP from the field moves focus to the node above and leaves edit mode.
local bubble = { type = 'container' }
n = setup('hi', bubble)
assert(focus.handle_key({ special = 'UP' }, nil) == 'handled')
assert(focus.index == 1 and not focus.editing)

-- UP with nothing above stays in the field.
n = setup('hi')
assert(focus.handle_key({ special = 'UP' }, nil) == 'handled')
assert(focus.editing)
print('text_input back tests passed')
