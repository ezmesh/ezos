-- Global menu dialog. Pushed by ezui.screen.handle_input when the
-- user hits Alt+Shift+M on a screen whose definition exposes a
-- menu() function.
--
-- Each item is a table: { title, subtitle?, on_press, disabled?, key? }.
-- `key` names the item's bare-letter shortcut on the calling screen; it
-- is shown on the right of the row so the menu doubles as a cheat sheet
-- (tools/tests/screen_shortcuts.py checks every letter shortcut has one).
-- on_press runs in the usual screen-push context (main loop); if the
-- action needs to yield, wrap in spawn() inside the handler.

local ui    = require("ezui")
local sheet = require("screens.dialog.sheet")

-- Drawn as a sheet over the caller (screens.dialog.sheet).
local Menu = { title = "Menu", fullscreen = true, back_hint = false, no_restore = true }

function Menu.initial_state(items, caller_title)
    return {
        items = items or {},
        caller_title = caller_title or "",
    }
end

function Menu:build(state)
    local rows = {
        ui.padding({ 0, 0, 6, 0 }, ui.text_widget("ACTIONS", {
            font = "mono", color = "ACCENT" })),
    }
    if #state.items == 0 then
        rows[#rows + 1] = ui.text_widget("No actions on this screen", {
            font = "ark10", color = "TEXT_MUTED" })
    else
        local screen_mod = require("ezui.screen")
        for _, item in ipairs(state.items) do
            rows[#rows + 1] = ui.list_item({
                title    = item.title or "",
                subtitle = item.subtitle,
                icon     = item.icon,
                disabled = item.disabled,
                trailing = item.trailing
                    or (type(item.key) == "string" and item.key:upper() or nil),
                on_press = function()
                    -- Close the menu before invoking: most actions work
                    -- on the caller screen, which is on top once popped.
                    screen_mod.pop()
                    if item.on_press then item.on_press() end
                end,
            })
        end
    end
    -- The sheet caps the content at the free height; long menus scroll.
    return sheet.wrap(ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, rows)),
        { { "enter", "select" }, { "back", "close" } })
end

function Menu:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return Menu
