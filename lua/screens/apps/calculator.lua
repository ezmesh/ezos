local ui = require('ezui')
local node = require('ezui.node')
local focus = require('ezui.focus')
local calc = require('util.calculator')
local Calculator = { title = 'Calculator', text_entry = true }

-- Keep standard button drawing/touch handling, but reserve vertical
-- trackball movement for history and horizontal movement for the keypad.
local button = node.handler('button')
node.register('calculator_key', {
    focusable = true, measure = button.measure, draw = button.draw,
    on_activate = button.on_activate,
    on_key = function(n, key)
        if key.special == 'UP' or key.special == 'DOWN' then
            n.recall(key.special == 'UP' and -1 or 1)
        elseif key.special == 'LEFT' then focus.prev()
        elseif key.special == 'RIGHT' then focus.next()
        else return end
        require('ezui.screen').invalidate()
        return 'handled'
    end,
})

function Calculator.initial_state()
    return { input = '', output = 'ans = 0 | radians', ans = 0,
        history = {}, history_idx = 1, draft = '' }
end
function Calculator:insert(text)
    local s = self._state
    if #s.input + #text <= calc.MAX_INPUT then s.input = s.input .. text end
    focus.index = 1 -- typing then Enter always evaluates
    self:set_state({})
end
function Calculator:recall(delta)
    local s = self._state
    if s.history_idx == #s.history + 1 then s.draft = s.input end
    s.history_idx = math.max(1, math.min(#s.history + 1, s.history_idx + delta))
    s.input = s.history[s.history_idx] or s.draft
    focus.index = 1
    self:set_state({})
end
function Calculator:evaluate()
    local s = self._state
    local value, err = calc.evaluate(s.input, s.ans)
    if value == nil then
        s.output = err
    else
        s.ans = value
        s.output = '= ' .. calc.format(value)
        if s.history[#s.history] ~= s.input then
            s.history[#s.history + 1] = s.input
            if #s.history > 50 then table.remove(s.history, 1) end
        end
        s.input, s.draft = '', ''
        s.history_idx = #s.history + 1
    end
    focus.index = 1
    self:set_state({})
end
function Calculator:build(s)
    local keys = { '=', '+', '-', '*', '/', '(', ')', '.', '^', '%', 'ans', 'Del' }
    local rows = {}
    for row = 1, 2 do
        local children = {}
        for col = 1, 6 do
            local label = keys[(row - 1) * 6 + col]
            children[#children + 1] = { type = 'calculator_key', label = label, grow = 1,
                recall = function(delta) self:recall(delta) end,
                on_press = function()
                    if label == '=' then self:evaluate()
                    elseif label == 'Del' then
                        s.input = s.input:sub(1, -2); self:set_state({})
                    else self:insert(label) end
                end }
        end
        rows[#rows + 1] = ui.hbox({ gap = 2 }, children)
    end
    return ui.vbox({ gap = 4, padding = 4 }, {
        ui.text_widget({ text = '> ' .. (#s.input > 36 and ('...' .. s.input:sub(-33)) or s.input) }),
        ui.text_widget({ text = s.output, color = 'ACCENT' }),
        ui.text_widget({ text = 'Up/Down: history | Left/Right: keys', font = 'tiny' }),
        ui.vbox({ gap = 4 }, rows),
        ui.text_widget({ text = 'Enter: selected key | Back: delete/exit', font = 'tiny' }),
    })
end
function Calculator:handle_key(key)
    local s = self._state
    if key.special == 'BACKSPACE' then
        if s.input == '' then return 'pop' end
        s.input = s.input:sub(1, -2); focus.index = 1; self:set_state({})
        return 'handled'
    elseif key.character then
        local text = key.character
        if text:match('^[ -~]+$') then self:insert(text) end
        return 'handled'
    end
end
return Calculator
