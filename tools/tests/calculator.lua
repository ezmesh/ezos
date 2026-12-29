-- Run from repository root: lua tools/tests/calculator.lua
package.path = 'lua/?.lua;lua/?/init.lua;' .. package.path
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
-- Degree mode: whole quarter turns are exact, other angles convert.
assert(c.evaluate('sin(90)', 0, {degrees=true}) == 1)
assert(c.evaluate('cos(180)', 0, {degrees=true}) == -1)
assert(c.format(c.evaluate('sin(180)', 0, {degrees=true})) == '0')
assert(c.format(c.evaluate('tan(-360)', 0, {degrees=true})) == '0')
assert(c.evaluate('tan(90)', 0, {degrees=true}) == nil)
assert(math.abs(c.evaluate('sin(30)', 0, {degrees=true}) - 0.5) < 1e-6)
assert(math.abs(c.evaluate('sin(pi/2)', 0, {degrees=false}) - 1) < 1e-6)
print('calculator parser tests passed')

-- Use real ezui constructors, measurement, lifecycle and focus routing.
-- Only hardware and sound effects are stubbed.
ez = {
    storage = { get_pref = function(_, default) return default end },
    system = { millis = function() return 0 end },
    display = {
        text_width = function(value) assert(type(value) == 'string'); return #value * 6 end,
        get_font_height = function() return 12 end,
        get_font_width = function() return 6 end,
        set_font_size = function() end, set_font_style = function() end,
    },
}
package.loaded['services.ui_sounds'] = { play = function() end }
local ui = require('ezui')
local focus = ui.focus
local screen = require('screens.apps.calculator')
local inst = ui.screen.create(screen, screen.initial_state())
ui.screen.push(inst)
assert(#focus.chain == 20)
local function key_index(label)
    for i, n in ipairs(focus.chain) do if n.label == label then return i end end
end
-- Grid order: C ( ) / | 7 8 9 * | 4 5 6 - | 1 2 3 + | 0 . <- =
assert(key_index('C') == 1 and key_index('/') == 4 and key_index('7') == 5)
assert(key_index('0') == 17 and key_index('<-') == 19 and key_index('=') == 20)
local function press(label)
    focus.index = key_index(label)
    assert(focus.handle_key({special='ENTER'}, inst) == 'handled')
end
-- Keypad entry: 12*(3+4)= 84.
for _, k in ipairs({'1', '2', '*', '(', '3', '+', '4', ')', '='}) do press(k) end
assert(inst._state.ans == 84 and inst._state.input == '')
assert(inst._state.result == '84' and inst._state.top == '12*(3+4) =')
-- Keypad presses keep the focus on the pressed key; typing selects '='.
press('7')
assert(focus.index == key_index('7'))
focus.handle_key({character='w'}, inst)
assert(focus.index == key_index('=') and inst._state.input == '71')
inst._state.input, inst._state.just_evaluated = '', true
-- An operator after a result continues from ans.
press('+'); press('1'); press('=')
assert(inst._state.ans == 85)
-- Bare letter keys type their symbol-layer character (e -> 2), Alt types
-- the letter, and characters without a letter mapping pass through.
assert(focus.handle_key({character='e'}, inst) == 'handled')
focus.handle_key({character='+3'}, inst)
assert(inst._state.input == '2+3')
focus.handle_key({special='ENTER'}, inst)
assert(inst._state.ans == 5 and inst._state.input == '')
inst:insert('draft')
focus.handle_key({special='UP', alt=true}, inst)
assert(inst._state.input == '2+3')
focus.handle_key({special='DOWN', alt=true}, inst)
assert(inst._state.input == 'draft')
-- Trackball: Up/Down move a row, Left/Right a key; edges stop.
focus.index = 1
focus.handle_key({special='DOWN'}, inst)
assert(focus.index == 5)
focus.handle_key({special='RIGHT'}, inst)
assert(focus.index == 6)
focus.handle_key({special='UP'}, inst)
focus.handle_key({special='UP'}, inst)
assert(focus.index == 2)
focus.handle_key({special='LEFT'}, inst)
focus.handle_key({special='LEFT'}, inst)
assert(focus.index == 1)
-- <- deletes, C clears.
inst._state.input = '12'
press('<-')
assert(inst._state.input == '1')
press('C')
assert(inst._state.input == '' and inst._state.result == '0')
inst._state.input = ''
focus.handle_key({character='s', alt=true}, inst)
focus.handle_key({character='4', alt=true}, inst)
assert(inst._state.input == 'ss')
-- Errors keep the expression and leave ans alone.
inst._state.input = '1/0'
press('=')
assert(inst._state.input == '1/0' and inst._state.ans == 5 and inst._state.error)
-- Alt+M is left to the screen manager's actions menu.
assert(screen.handle_key(inst, {character='m', alt=true}) == nil)
local items = screen.menu(inst)
local titles = {}
for _, it in ipairs(items) do titles[#titles + 1] = it.title end
assert(table.concat(titles, '|') == 'Insert ^|Insert %|Insert ans|Use degrees|History')
inst._state.input = '2'
items[1].on_press(); assert(inst._state.input == '2^')
items[2].on_press(); assert(inst._state.input == '2^%')
items[4].on_press(); assert(inst._state.degrees)
inst._state.input = 'sin(90)'
press('=')
assert(inst._state.ans == 1)
-- Backspace deletes when there is input and exits when empty.
inst._state.input = '1/'
focus.handle_key({special='BACKSPACE'}, inst)
assert(inst._state.input == '1')
focus.handle_key({special='BACKSPACE'}, inst)
assert(focus.handle_key({special='BACKSPACE'}, inst) == 'pop')
assert(#screen.initial_state().history == 0)
print('calculator screen tests passed')
