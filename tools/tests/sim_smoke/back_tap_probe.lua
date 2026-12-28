-- Run by back_tap.sh: for each case, push a screen, then tap the top-bar
-- back chevron (touch/down + touch/up through the real touch bridge) and
-- check the screen was popped. Covers a normal pushed screen, the
-- fullscreen Menu (which draws its own top bar), a settings page opened
-- on top of the Menu, and a tap a thumb width right of the chevron.
-- Prints SIM_BACKTAP_OK or SIM_BACKTAP_FAIL=<what>.
local ui = require('ezui')
local scr = require('ezui.screen')
local theme = require('ezui.theme')
local size = SIM_BACKTAP_SIZE or 'normal'
theme.apply_text_size(size, true)

local function push_mod(name)
    local def = require(name)
    scr.push(scr.create(def, def.initial_state and def.initial_state() or {}))
end

local cases = {
    { 'contacts', function() push_mod('screens.chat.contacts') end, 10 },
    { 'menu', function() ui.push_cached('$screens/menu.lua') end, 10 },
    { 'menu>display', function()
        ui.push_cached('$screens/menu.lua')
        push_mod('screens.settings.display_settings')
    end, 10 },
    { 'menu-thumb', function() ui.push_cached('$screens/menu.lua') end, 80 },
}
local fails = {}
local i = 0
local function step()
    i = i + 1
    local c = cases[i]
    if not c then
        if #fails == 0 then print('SIM_BACKTAP_OK')
        else print('SIM_BACKTAP_FAIL=' .. table.concat(fails, ', ')) end
        return
    end
    while #scr.stack > 1 do scr.pop() end
    local ok, err = pcall(c[2])
    if not ok then fails[#fails + 1] = c[1] .. ':' .. tostring(err); return step() end
    ez.system.set_timer(700, function()
        local depth = #scr.stack
        local top = scr.peek()
        local want = top and top.title
        local y = theme.M.TOP_H // 2
        ez.bus.post('touch/down', { id = 0, x = c[3], y = y, size = 20 })
        ez.system.set_timer(80, function()
            ez.bus.post('touch/up', { id = 0, x = c[3], y = y, size = 20 })
            ez.system.set_timer(500, function()
                local now = scr.peek()
                if #scr.stack ~= depth - 1 or now == top then
                    fails[#fails + 1] = c[1] .. ' (' .. tostring(want) .. ') depth '
                        .. depth .. '->' .. #scr.stack
                end
                step()
            end)
        end)
    end)
end
step()
