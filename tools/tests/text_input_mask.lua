-- Host test: secret text inputs (text_input with password = true, and
-- the dialog prompt with password = true) must hand draw_text only '*'
-- characters, so neither the panel, a screenshot nor the remote tool's
-- --text capture can contain the value. Alt+Enter reveals until the
-- node is rebuilt. Run: lua tools/tests/text_input_mask.lua
package.path = 'lua/?.lua;' .. package.path
ez = setmetatable({}, { __index = function() return setmetatable({}, {
    __index = function() return function() return 0 end end }) end })
package.preload['ezui.theme'] = function()
    return setmetatable({ M = {} }, { __index = function() return function() return 0 end end })
end
package.preload['ezui.text'] = function() return {} end
package.preload['ezui.async'] = function() return {} end
package.preload['services.ui_sounds'] = function() return { play = function() end } end
package.preload['ezui.screen'] = function() return { invalidate = function() end, pop = function() end } end
local stub = setmetatable({}, { __index = function() return function() return 0 end end })
package.preload['ezui.dl'] = function() return stub end
package.preload['screens.dialog.sheet'] = function()
    return { wrap = function(c, h) return { content = c, hints = h } end }
end
package.preload['ezui'] = function() return {
    text_widget = function() return {} end,
    padding = function(_, c) return c end,
    vbox = function(_, items) return items end } end

local node = require('ezui.node')
local focus = require('ezui.focus')
require('ezui.widgets')

local drawn
local d = setmetatable({ draw_text = function(_, _, s) drawn[#drawn + 1] = s end },
    { __index = function() return function() end end })
local function draw(n)
    drawn = {}
    node.handler(n.type).draw(n, d, 0, 0, 200, 26)
    return table.concat(drawn, '|')
end

local SECRET = 'hunter2?'
local n = { type = 'text_input', value = SECRET, password = true }
assert(draw(n) == string.rep('*', #SECRET), draw(n))

-- Typing while masked: still only stars.
focus.chain = { n }; focus.index = 1; n._focused = true
focus.enter_edit()
assert(focus.handle_key({ character = '!' }, nil) == 'handled')
assert(n.value == SECRET .. '!')
assert(not draw(n):find('[^*]'), draw(n))

-- Alt+Enter toggles reveal and stays in edit mode; plain Enter submits.
assert(focus.handle_key({ special = 'ENTER', alt = true }, nil) == 'handled')
assert(focus.editing and draw(n) == SECRET .. '!')
assert(focus.handle_key({ special = 'ENTER', alt = true }, nil) == 'handled')
assert(not draw(n):find('[^*]'))

-- mask = true is a synonym; non-secret fields are unaffected.
assert(draw({ type = 'text_input', value = 'abc', mask = true }) == '***')
assert(draw({ type = 'text_input', value = 'abc' }) == 'abc')

-- Dialog prompt.
local Prompt = require('screens.dialog.prompt')
local inst = { _state = { value = SECRET, password = true } }
function inst:set_state(t) for k, v in pairs(t) do self._state[k] = v end end
local tree = Prompt.build(inst, inst._state)
local input = tree.content[#tree.content]
assert(draw(input) == string.rep('*', #SECRET), draw(input))
Prompt.handle_key(inst, { special = 'ENTER', alt = true })
assert(inst._state.reveal == true)
input = Prompt.build(inst, inst._state).content[#tree.content]
assert(draw(input) == SECRET)
print('text_input mask tests passed')
