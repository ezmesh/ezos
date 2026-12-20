-- Settings -> Accessibility: hardware-defect input fallbacks (touch off,
-- trackball off, letter-key navigation, key remapping, sticky modifiers)
-- and visual / timing options (high contrast, strong focus, toast time).
--
-- Reachable from the Settings menu, from Search, and from anywhere via
-- the global Shift+Alt+A chord, so it can be opened without the input
-- that is broken. All prefs are owned by services.accessibility.

local ui    = require("ezui")
local theme = require("ezui.theme")
local acc   = require("services.accessibility")

local Acc = { title = "Accessibility" }

local NAV_LABELS = {
    "Auto (WASD when trackball off)",
    "Off",
    "W A S D  (E next, Q prev)",
    "I J K L  (O next, U prev)",
}

local TOAST_OPTIONS = {
    { label = "Default (4 s / 8 s)", value = -1 },
    { label = "10 seconds",          value = 10 },
    { label = "30 seconds",          value = 30 },
    { label = "Until dismissed",     value = 0 },
}

-- Order matches theme.TEXT_STEPS (0, 1, 2).
local TEXT_SIZES  = { "normal", "large", "xlarge" }
local TEXT_LABELS = { "Normal", "Large", "Extra large" }

local function index_of_text_size()
    for i, v in ipairs(TEXT_SIZES) do
        if v == theme.user_text_size then return i end
    end
    return 1
end

local function index_of_nav(v)
    for i, opt in ipairs(acc.NAV_OPTIONS) do
        if opt == v then return i end
    end
    return 1
end

local function index_of_toast(v)
    for i, opt in ipairs(TOAST_OPTIONS) do
        if opt.value == v then return i end
    end
    return 1
end

local function pref_on(key)
    local v = ez.storage.get_pref(key, 0)
    return v == true or tonumber(v) == 1
end

function Acc.initial_state()
    return {
        touch_off   = acc.touch_off(),
        tb_off      = acc.trackball_off(),
        nav         = index_of_nav(acc.nav_setting()),
        sticky      = acc.sticky(),
        key_map     = ez.storage.get_pref(acc.PREF_KEY_MAP, "") or "",
        map_msg     = nil,
        hi_contrast = pref_on(acc.PREF_CONTRAST),
        focus       = pref_on(acc.PREF_FOCUS),
        toast       = index_of_toast(acc.toast_secs()),
        text_size   = index_of_text_size(),
    }
end

local function section(content, label, top)
    content[#content + 1] = ui.section_label(label)
end

local function hint(content, text)
    content[#content + 1] = ui.padding({ 2, 8, 6, 8 },
        ui.text_widget(text, { wrap = true, color = "TEXT_MUTED", font = "ark10" }))
end

local function toggle(content, label, value, on_change)
    content[#content + 1] = ui.padding({ 0, 0, 0, 0 },
        ui.toggle(label, value, { on_change = on_change }))
end

function Acc:build(state)
    local content = {}
    local has_touch = ez.touch and ez.touch.is_initialized
                      and ez.touch.is_initialized()

    section(content, "Broken hardware", 8)
    toggle(content, "Ignore touchscreen", state.touch_off, function(val)
        state.touch_off = val
        acc.set(acc.PREF_TOUCH_OFF, val)
    end)
    if not has_touch then
        hint(content, "No touch controller was detected at boot.")
    end
    toggle(content, "Ignore trackball", state.tb_off, function(val)
        state.tb_off = val
        acc.set(acc.PREF_TB_OFF, val)
    end)
    hint(content, "Ignored inputs produce no events and don't wake the "
        .. "screen. Shift+Alt+A reopens this page from anywhere.")

    section(content, "Keyboard navigation")
    content[#content + 1] = ui.padding({ 0, 0, 0, 0 },
        ui.dropdown(NAV_LABELS, {
            value = state.nav,
            on_change = function(idx)
                state.nav = idx
                acc.set(acc.PREF_NAV_KEYS, acc.NAV_OPTIONS[idx])
            end,
        }))
    hint(content, "Letter keys act as the trackball outside text fields. "
        .. "Enter edits a text field; Enter again leaves it. The status "
        .. "bar shows 'nav' while active.")
    toggle(content, "Sticky Shift / Alt / Sym", state.sticky, function(val)
        state.sticky = val
        acc.set(acc.PREF_STICKY, val)
    end)
    hint(content, "Tap a modifier, then the key, instead of holding both. "
        .. "Tap the modifier again to cancel.")

    section(content, "Remap keys")
    content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
        ui.text_input({
            value = state.key_map,
            placeholder = "e.g. $=ENTER 0=BACK",
            max_length = acc.KEY_MAP_MAX_LEN,
            on_change = function(v) state.key_map = v end,
            on_submit = function(v)
                local map, err = acc.parse_key_map(v)
                if not map then
                    state.map_msg = "Not saved: " .. err
                else
                    acc.set(acc.PREF_KEY_MAP, v)
                    state.map_msg = (v == "") and "Remapping cleared" or "Saved"
                end
                self:set_state({})
            end,
        }))
    if state.map_msg then
        content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
            ui.text_widget(state.map_msg, { color = "TEXT", font = "ark10" }))
    end
    hint(content, "Space-separated key=target pairs. Target is a character "
        .. "or one of: " .. table.concat(acc.KEY_MAP_TARGETS, " ")
        .. ". ALT / SHIFT latch for the next key. Press Enter to save.")

    section(content, "Visibility")
    content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
        ui.text_widget("Text size", { color = "TEXT_SEC", font = "ark10" }))
    content[#content + 1] = ui.padding({ 0, 0, 4, 0 },
        ui.dropdown(TEXT_LABELS, {
            value = state.text_size,
            on_change = function(idx)
                state.text_size = idx
                -- Persists, switches the fonts and rebuilds every screen
                -- on the stack, this page included.
                theme.set_text_size(TEXT_SIZES[idx])
            end,
        }))
    hint(content, "Larger fonts and rows everywhere except games, the map "
        .. "and the terminal, which keep their size.")
    toggle(content, "High contrast", state.hi_contrast, function(val)
        state.hi_contrast = val
        acc.set(acc.PREF_CONTRAST, val)
        theme.init(theme.name)
    end)
    toggle(content, "Strong focus outline", state.focus, function(val)
        state.focus = val
        acc.set(acc.PREF_FOCUS, val)
        theme.init(theme.name)
    end)

    section(content, "Timing")
    content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
        ui.text_widget("Notification popups", { color = "TEXT_SEC", font = "ark10" }))
    content[#content + 1] = ui.padding({ 0, 0, 4, 0 },
        ui.dropdown((function()
            local labels = {}
            for i, o in ipairs(TOAST_OPTIONS) do labels[i] = o.label end
            return labels
        end)(), {
            value = state.toast,
            on_change = function(idx)
                state.toast = idx
                acc.set(acc.PREF_TOAST, TOAST_OPTIONS[idx].value)
            end,
        }))

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Accessibility", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        { type = "dl_hint_bar", hints = { { "ud", "move" }, { "enter", "select" }, { "back", "back" } } },
    })
end

function Acc:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return Acc
