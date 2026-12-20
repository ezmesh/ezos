-- Run from repository root: lua tools/tests/calculator.lua
package.path = 'lua/?.lua;' .. package.path
local c = require('util.calculator')
local single = (1.0 + 1e-8 == 1.0)
local tolerance = single and 1e-6 or 1e-12
local cases = {
    {'12.5*(3+4)/2', 43.75}, {'2+3*4', 14}, {'2^3^2', 512},
    {'-2^2', -4}, {'(-2)^2', 4}, {'2^-2', 0.25}, {'---2', -2},
    {'10%3', 1}, {'-10%3', 2}, {'ans*2', 14}, {'pi', math.pi},
    {'e', math.exp(1)}, {'sqrt(9)+abs(-4)', 7}, {'round(-2.5)', -3},
    {'round(2.5)', 3}, {'floor(2.9)+ceil(2.1)', 5},
    {'sin(pi/2)+cos(0)+tan(0)', 2}, {'log(100)+ln(e)', 3},
    {' .5 + 1. + 2e-2 ', 1.52}, {'1E3', 1000}, {'0', 0},
    {'9223372036854775807*2', 18446744073709551614.0},
}
for _, case in ipairs(cases) do
    local value, err = c.evaluate(case[1], 7)
    assert(value, case[1] .. ': ' .. tostring(err))
    assert(math.abs(value - case[2]) <= tolerance * math.max(1, math.abs(case[2])), case[1])
end
for _, input in ipairs({'', ' ', '1/0', '1%0', '(1+2', '1+2)', 'sqrt(-1)',
    'log(0)', 'ln(-2)', '1e999', '10^999', '(-1)^.5', '2pi', '2(3)',
    'math.sin(1)', 'os.exit()', '1;2', '1..2', '1e', '.', 'sin 1',
    '1,2', 'foo', string.rep('(', 40)..'1'..string.rep(')', 40),
    string.rep('-', 40)..'1', string.rep('1', 257)}) do
    local value, err = c.evaluate(input)
    assert(value == nil and type(err) == 'string', input)
end
assert(#c.format(1/3) <= 14)
if not single then assert(c.format(1/3) == '0.333333333333') end
assert(c.format(1e20):find('e%+20$'))
assert(c.format(-0.0) == '0')
print('calculator parser tests passed')

-- Exercise screen state transitions and its focus routing without hardware.
local handlers = { button = { measure = function() end, draw = function() end,
    on_activate = function(n) n.on_press(); return 'handled' end } }
package.loaded['ezui.node'] = { handler = function(k) return handlers[k] end,
    register = function(k, v) handlers[k] = v end }
package.loaded['ezui'] = { text_widget = function(t) assert(type(t) == 'string'); return {value=t} end,
    vbox = function(_, children) return {children=children} end,
    hbox = function(_, children) return {children=children} end }
package.loaded['ezui.screen'] = { invalidate = function() end }
package.loaded['services.ui_sounds'] = { play = function() end }
local focus = require('ezui.focus')
local screen = require('screens.apps.calculator')
local inst = setmetatable({_state=screen.initial_state()}, {__index=screen})
function inst:set_state() end
local tree = inst:build(inst._state)
focus.chain = {}
for _, row in ipairs(tree.children[4].children) do
    for _, key in ipairs(row.children) do focus.chain[#focus.chain+1] = key end
end
focus.index = 1
assert(focus.handle_key({character='2', alt=true}, inst) == 'handled')
focus.handle_key({character='+3'}, inst)
focus.handle_key({special='ENTER'}, inst)
assert(inst._state.ans == 5 and inst._state.input == '')
inst:insert('draft')
focus.handle_key({special='UP'}, inst)
assert(inst._state.input == '2+3')
focus.handle_key({special='DOWN'}, inst)
assert(inst._state.input == 'draft')
inst._state.input = '1/0'
focus.handle_key({special='ENTER'}, inst)
assert(inst._state.input == '1/0' and inst._state.ans == 5)
focus.handle_key({special='BACKSPACE'}, inst)
assert(inst._state.input == '1/')
inst._state.input = ''
focus.handle_key({special='RIGHT'}, inst)
focus.handle_key({special='ENTER'}, inst)
assert(inst._state.input == '+')
focus.handle_key({special='BACKSPACE'}, inst)
assert(focus.handle_key({special='BACKSPACE'}, inst) == 'pop')
assert(#screen.initial_state().history == 0)
print('calculator screen tests passed')
