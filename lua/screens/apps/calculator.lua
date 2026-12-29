local ui = require('ezui')
local node = require('ezui.node')
local focus = require('ezui.focus')
local theme = require('ezui.theme')
local dl = require('ezui.dl')
local calc = require('util.calculator')
local Calculator = { title = 'Calculator', text_entry = true }

-- Traditional 4x5 keypad. The focus chain follows this order, so key i
-- sits at row (i-1)//COLS, column (i-1)%COLS.
local COLS = 4
-- Columns the keypad is actually laid out in. COLS on the T-Deck; short
-- panels (Cardputer 240x135) rewrap the same key order into 5 or 10
-- columns so each key stays taller than its label. Set by build().
local grid_cols = COLS
local KEYS = {
    'C', '(', ')', '/',
    '7', '8', '9', '*',
    '4', '5', '6', '-',
    '1', '2', '3', '+',
    '0', '.', '<-', '=',
}
local EQUALS_INDEX = #KEYS
local OPERATORS = { ['/'] = true, ['*'] = true, ['-'] = true, ['+'] = true,
    ['^'] = true, ['%'] = true }

-- The calculator swaps the keyboard's layers: a bare key types its
-- symbol-layer character (w -> 1, z -> 7, o -> +) and Alt types the
-- letter, so numbers need no modifier while sin/sqrt/pi stay reachable.
-- Mirrors kb_matrix::BASE / SYM in src/hardware/keyboard_matrix.h.
local TO_SYM = {
    q = '#', w = '1', a = '*', e = '2', s = '4', d = '5', p = '@',
    x = '8', z = '7', r = '3', g = '/', t = '(', v = '?', c = '9',
    f = '6', u = '_', h = ':', y = ')', b = '!', n = ',', j = ';',
    o = '+', l = '"', i = '-', m = '.', k = "'",
}
local TO_LETTER = {}
for letter, sym in pairs(TO_SYM) do TO_LETTER[sym] = letter end

local function swap_layers(key)
    local c = key.character
    if not c then return nil end
    if key.alt then return TO_LETTER[c] or c end
    return TO_SYM[c] or c
end

-- Fit text into width w by dropping characters from the left, so the
-- end of a long expression (where the user is typing) stays visible.
local function fit_left(text, w)
    if theme.text_width(text) <= w then return text end
    for i = 2, #text do
        local cut = '...' .. text:sub(i)
        if theme.text_width(cut) <= w then return cut end
    end
    return ''
end

-- Fonts for the result line and the key labels per text size. The word
-- fonts already move one rung up under Large text, but ark16 stays ark16
-- and ark12 only reaches ark16, so the digits barely grew (issue #585).
-- Large and Extra large switch to the Spleen 12x24 / 16x32 faces
-- ("medium" / "large"), which ignore the text step, instead. Every size
-- uses Spleen mono faces so digits line up between the expression and
-- the result (issue #513: numbers in mono, labels in the word font).
local BIG_FONTS = {
    normal = { main = { 'medium' },        key = { 'small' } },
    large  = { main = { 'medium' },        key = { 'medium' } },
    xlarge = { main = { 'large' },         key = { 'medium' } },
}

local function set_big_font(role)
    local f = (BIG_FONTS[theme.text_size] or BIG_FONTS.normal)[role]
    theme.set_font(f[1], f[2])
end

-- Display panel: the expression (or error) small on top, the current
-- entry or result large below it, both right-aligned.
node.register('calculator_display', {
    measure = function(n, max_w)
        theme.set_font('mono')
        local small = theme.font_height()
        set_big_font('main')
        return max_w, small + theme.font_height() + 14
    end,
    draw = function(n, d, x, y, w, h)
        dl.ring(d, x, y, w, h, 2, dl.c('LINE'), dl.c('S1'), 1)
        local pad = 6
        theme.set_font('mono')
        local small_h = theme.font_height()
        local top = fit_left(n.top or '', w - 2 * pad)
        d.draw_text(x + w - pad - theme.text_width(top), y + 5, top,
            dl.c(n.error and 'RED' or 'MUTED'))
        set_big_font('main')
        local main = fit_left(n.main or '', w - 2 * pad)
        d.draw_text(x + w - pad - theme.text_width(main),
            y + 5 + small_h + 3, main, dl.c('TEXT'))
        if n.mode then
            theme.set_font('ark10')
            d.draw_text(x + pad, y + 5, n.mode, dl.c('MUTED'))
        end
    end,
})

local button = node.handler('button')
node.register('calculator_key', {
    focusable = true,
    -- Keys are sized by the grid (grow), so the natural size is minimal.
    measure = function(n, max_w) return 8, 8 end,
    draw = function(n, d, x, y, w, h)
        if n.label == '=' then return button.draw(n, d, x, y, w, h) end
        if n._focused then
            dl.focus_box(d, x, y, w, h, 2)
        else
            dl.ring(d, x, y, w, h, 2, dl.c('LINE'), dl.c('S1'), 1)
        end
        local fg = dl.c('TEXT')
        if n.label == 'C' then fg = dl.c('RED')
        elseif OPERATORS[n.label] or n.label == '(' or n.label == ')'
            or n.label == '<-' then fg = dl.c('ACCENT') end
        set_big_font('key')
        local tw = theme.text_width(n.label)
        d.draw_text(x + (w - tw) // 2, y + (h - theme.font_height()) // 2, n.label, fg)
    end,
    on_activate = button.on_activate,
    -- Trackball: Left/Right step through keys (wrapping across rows),
    -- Up/Down move one row and stop at the edges.
    on_key = function(n, key)
        local sp = key.special
        if sp ~= 'UP' and sp ~= 'DOWN' and sp ~= 'LEFT' and sp ~= 'RIGHT' then return end
        if key.alt and (sp == 'UP' or sp == 'DOWN') then
            n.recall(sp == 'UP' and -1 or 1)
            return 'handled'
        end
        local step = ({ UP = -grid_cols, DOWN = grid_cols, LEFT = -1, RIGHT = 1 })[sp]
        local target = focus.index + step
        if target >= 1 and target <= #focus.chain then
            focus.index = target
            focus._update_marks()
        end
        require('ezui.screen').invalidate()
        return 'handled'
    end,
})

function Calculator.initial_state()
    return { input = '', result = '0', top = '', error = false, ans = 0,
        degrees = false, just_evaluated = false,
        history = {}, history_idx = 1, draft = '' }
end

-- Append text to the entry. An operator typed right after a result
-- continues from it (84 then + gives ans+), like a pocket calculator.
-- Keyboard typing passes typed = true to select '=' so Enter evaluates;
-- keypad presses leave the trackball focus where it is.
function Calculator:insert(text, typed)
    local s = self._state
    if s.just_evaluated and s.input == '' and OPERATORS[text:sub(1, 1)] then
        text = 'ans' .. text
    end
    s.just_evaluated = false
    if #s.input + #text <= calc.MAX_INPUT then s.input = s.input .. text end
    if typed then focus.index = EQUALS_INDEX end
    self:set_state({})
end
function Calculator:delete()
    local s = self._state
    s.input = s.input:sub(1, -2)
    self:set_state({})
end
function Calculator:clear()
    local s = self._state
    s.input, s.top, s.error, s.result, s.just_evaluated = '', '', false, '0', false
    self:set_state({})
end
function Calculator:recall(delta)
    local s = self._state
    if s.history_idx == #s.history + 1 then s.draft = s.input end
    s.history_idx = math.max(1, math.min(#s.history + 1, s.history_idx + delta))
    s.input = s.history[s.history_idx] or s.draft
    s.just_evaluated = false
    self:set_state({})
end
function Calculator:evaluate()
    local s = self._state
    if s.input == '' then return end
    local value, err = calc.evaluate(s.input, s.ans, { degrees = s.degrees })
    if value == nil then
        s.top, s.error = err, true
    else
        s.ans = value
        s.result = calc.format(value)
        s.top, s.error = s.input .. ' =', false
        if s.history[#s.history] ~= s.input then
            s.history[#s.history + 1] = s.input
            if #s.history > 50 then table.remove(s.history, 1) end
        end
        s.input, s.draft = '', ''
        s.history_idx = #s.history + 1
        s.just_evaluated = true
    end
    self:set_state({})
end
function Calculator:press(label)
    if label == '=' then self:evaluate()
    elseif label == '<-' then self:delete()
    elseif label == 'C' then self:clear()
    else self:insert(label) end
end

-- Pick the fewest columns (4, 5 or 10; each divides the 20 keys) whose
-- rows are at least as tall as the key label plus a 6 px margin, given
-- the height left under the display panel.
-- The T-Deck (size class "normal") keeps its 4-column grid at every
-- text size.
local function pick_grid_cols()
    if theme.size_class() == 'normal' then return COLS end
    theme.set_font('mono')
    local small = theme.font_height()
    set_big_font('main')
    local display_h = small + theme.font_height() + 14
    set_big_font('key')
    local need = theme.font_height() + 6
    local avail = theme.SCREEN_H - theme.M.TOP_H - theme.M.HINT_H - 8 - display_h - 3
    for _, cols in ipairs({ COLS, 5, 10 }) do
        local rows = #KEYS // cols
        if (avail - 3 * (rows - 1)) // rows >= need then return cols end
    end
    return 10
end

function Calculator:build(s)
    grid_cols = pick_grid_cols()
    local rows = {}
    for row = 1, #KEYS // grid_cols do
        local children = {}
        for col = 1, grid_cols do
            local label = KEYS[(row - 1) * grid_cols + col]
            children[col] = { type = 'calculator_key', label = label, grow = 1,
                primary = label == '=',
                recall = function(delta) self:recall(delta) end,
                on_press = function() self:press(label) end }
        end
        rows[row] = ui.hbox({ gap = 3, grow = 1 }, children)
    end
    return ui.vbox({ gap = 0 }, {
        ui.vbox({ gap = 3, padding = 4, grow = 1 }, {
            { type = 'calculator_display', top = s.top, error = s.error,
              main = s.input ~= '' and s.input or s.result,
              mode = s.degrees and 'DEG' or 'RAD' },
            ui.vbox({ gap = 3, grow = 1 }, rows),
        }),
        ui.hint_bar({ { 'enter', 'press' }, { 'Alt+M', 'more' }, { 'back', 'del/back' } }),
    })
end

function Calculator.menu(inst)
    local s = inst._state
    local items = {
        { title = 'Insert ^', subtitle = 'Power, 2^3 = 8', on_press = function() inst:insert('^') end },
        { title = 'Insert %', subtitle = 'Modulo, 10%3 = 1', on_press = function() inst:insert('%') end },
        { title = 'Insert ans', subtitle = 'Last result: ' .. calc.format(s.ans),
          on_press = function() inst:insert('ans') end },
        { title = s.degrees and 'Use radians' or 'Use degrees',
          subtitle = 'Trigonometry is in ' .. (s.degrees and 'degrees' or 'radians'),
          on_press = function() s.degrees = not s.degrees; inst:set_state({}) end },
    }
    if #s.history > 0 then
        items[#items + 1] = { title = 'History', subtitle = #s.history .. ' expressions',
            on_press = function() inst:show_history() end }
    end
    return items
end

function Calculator:show_history()
    local s = self._state
    local items = {}
    for i = #s.history, 1, -1 do
        local expr = s.history[i]
        items[#items + 1] = { title = expr, on_press = function()
            s.input, s.just_evaluated = expr, false
            s.history_idx = #s.history + 1
            focus.index = EQUALS_INDEX
            self:set_state({})
        end }
    end
    local screen_mod = require('ezui.screen')
    local MenuDef = require('screens.dialog.menu')
    screen_mod.push(screen_mod.create(MenuDef, MenuDef.initial_state(items, 'History')))
end

function Calculator:handle_key(key)
    local s = self._state
    if key.special == 'BACKSPACE' then
        if s.input == '' then return 'pop' end
        self:delete()
        return 'handled'
    elseif key.alt and (key.character == 'm' or key.character == 'M') then
        return nil -- Alt+M opens the actions menu in ezui.screen
    elseif key.character then
        local text = swap_layers(key)
        if text:match('^[ -~]+$') then self:insert(text, true) end
        return 'handled'
    end
end

function Calculator:on_enter()
    -- Start on '=' so Enter after typing evaluates.
    if focus.index ~= EQUALS_INDEX and #focus.chain == #KEYS then
        focus.index = EQUALS_INDEX
        focus._update_marks()
    end
end
return Calculator
