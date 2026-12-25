-- On-screen action palette (accessibility `osk_on`, issue #215).
--
-- A bottom sheet listing the input actions of the physical keyboard, so a
-- device with dead keys can still select, go back, delete, move focus,
-- open the actions menu or type a character using only the inputs that
-- still work (trackball, touch, or navigation letters). Opened with
-- Shift+Alt+O, a key mapped to PALETTE, or from Settings -> Accessibility.
--
-- Every action closes the palette first and then queues a synthetic key
-- through screen.inject_key(), so the screen underneath handles it exactly
-- like a real key press. Back and Delete are separate rows: on the device
-- both are the same physical Backspace key, which is what makes a dead key
-- so costly in text fields.

local ui     = require("ezui")
local sheet  = require("screens.dialog.sheet")
local focus  = require("ezui.focus")

local Palette = { title = "Actions", fullscreen = true, back_hint = false, text_entry = true,
                   restore_caller_focus = true }

function Palette.initial_state()
    -- The editing flag is global and survives pushing this screen. Capture
    -- it to offer "Done editing", then clear it so the palette's own rows
    -- are navigable; actions that feed the caller's text field put it back.
    local editing = focus.editing
    require("ezui.screen").caller_editing = editing
    focus.exit_edit()
    return { editing = editing }
end

-- Close the palette and queue `key` for the screen underneath. pop()
-- restores the caller's focus and edit mode (screen.caller_editing).
local function send(state, key, after)
    local screen = require("ezui.screen")
    screen.pop()
    screen.inject_key(key, after)
end

local function actions(state)
    local screen = require("ezui.screen")
    local list = {}
    local function add(title, subtitle, fn)
        list[#list + 1] = { title = title, subtitle = subtitle, fn = fn }
    end
    if state.editing then
        add("Done editing", "Leave the text field", function()
            screen.caller_editing = false
            screen.pop()
            screen.dirty = true
        end)
    end
    add("Select", "Same as Enter", function() send(state, { special = "ENTER" }) end)
    add("Back", "Close or go back", function()
        screen.caller_editing = false
        screen.pop()
        screen.inject_key({ special = "BACKSPACE" })
    end)
    add("Delete character", "Backspace inside a text field",
        function() send(state, { special = "BACKSPACE" }) end)
    add("Next control", nil, function() send(state, { special = "FOCUS_NEXT" }) end)
    add("Previous control", nil, function() send(state, { special = "FOCUS_PREV" }) end)
    add("Move up", nil, function() send(state, { special = "UP" }) end)
    add("Move down", nil, function() send(state, { special = "DOWN" }) end)
    add("Move left", nil, function() send(state, { special = "LEFT" }) end)
    add("Move right", nil, function() send(state, { special = "RIGHT" }) end)
    add("Space", nil, function() send(state, { character = " " }) end)
    add("Type a character...", "Letters, digits and symbols", function()
        screen.pop()
        require("screens.dialog.osk_chars").open()
    end)
    add("Actions menu", "Same as Alt+M",
        function() send(state, { character = "m", alt = true }) end)
    add("Notification action", "Same as Alt+Enter",
        function() send(state, { special = "ENTER", alt = true }) end)
    add("Accessibility settings", nil, function()
        screen.pop()
        local def = require("screens.settings.accessibility_settings")
        screen.push(screen.create(def, def.initial_state()))
    end)
    return list
end

function Palette:build(state)
    local rows = {
        ui.padding({ 0, 0, 6, 0 }, ui.text_widget("ACTIONS", {
            font = "mono", color = "ACCENT" })),
    }
    for _, a in ipairs(actions(state)) do
        rows[#rows + 1] = ui.list_item({
            title = a.title, subtitle = a.subtitle, on_press = a.fn,
        })
    end
    return sheet.wrap(ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, rows)),
        { { "enter", "select" }, { "back", "close" } })
end

function Palette:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return Palette
