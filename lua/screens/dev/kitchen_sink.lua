-- Widget kitchen sink.
-- One screen that exposes every reusable widget so changes to ezui can be
-- smoke-tested without jumping between production screens. State is kept
-- local to the screen so closing and re-opening resets everything.

local ui    = require("ezui")


-- granular_scroll: plain UP/DOWN pixel-scrolls the viewport (12 px per
-- press) instead of jumping between focusable widgets. Alt+UP/DOWN
-- still runs the linear focus nav, so buttons/toggles/etc. are
-- reachable via the modifier when you want to press them.
local Kitchen = { title = "Widgets", granular_scroll = true }

function Kitchen.initial_state()
    return {
        toggle_a = false,
        toggle_b = true,
        input    = "",
        input_pw = "",
        slider   = 80,
        progress = 0.4,
        dropdown = 2,
    }
end

local function section(label)
    return ui.padding({ 10, 10, 2, 10 },
        ui.text_widget(label, { color = "ACCENT", font = "ark12" }))
end

function Kitchen:build(state)
    local items = { ui.title_bar("Widgets", { back = true }) }
    local content = {}

    -- Fonts catalogue: every font the firmware ships, by set_font_size
    -- name, each in regular and bold. All fonts are 1-bit bitmaps.
    local SAMPLE = "The quick brown fox 0123"
    local FONTS = {
        { "ark10", "Ark Pixel 10" },
        { "ark12", "Ark Pixel 12" },
        { "ark16", "Ark Pixel 16" },
        { "mono",  "Cozette 6x13" },
        { "tiny",  "Spleen 6x12" },
        { "small", "Spleen 8x16" },
        { "large", "Spleen 16x32" },
    }
    content[#content + 1] = section("Fonts")
    for _, f in ipairs(FONTS) do
        local sample = f[1] == "large" and "Abc 0123" or SAMPLE
        content[#content + 1] = ui.padding({ 3, 10, 0, 10 },
            ui.text_widget(f[2], { font = "ark10", color = "TEXT_MUTED" }))
        content[#content + 1] = ui.padding({ 0, 10, 0, 10 },
            ui.text_widget(sample, { font = f[1] }))
        content[#content + 1] = ui.padding({ 0, 10, 1, 10 },
            ui.text_widget(sample .. " (bold)", { font = f[1], style = "bold" }))
    end

    -- Text
    content[#content + 1] = section("Text")
    content[#content + 1] = ui.padding({ 4, 10, 2, 10 },
        ui.text_widget("Regular body text - the quick brown fox.", {
            font = "ark12", wrap = true,
        }))
    content[#content + 1] = ui.padding({ 2, 10, 4, 10 },
        ui.text_widget("Muted secondary line.", {
            font = "ark12", color = "TEXT_MUTED",
        }))

    -- Button
    content[#content + 1] = section("Button")
    content[#content + 1] = ui.padding({ 4, 10, 4, 10 },
        ui.button("Press me", {
            on_press = function()
                ez.log("[kitchen] button pressed")
            end,
        }))

    -- Toggle
    content[#content + 1] = section("Toggle")
    content[#content + 1] = ui.padding({ 2, 10, 2, 10 },
        ui.toggle("First switch", state.toggle_a, {
            on_change = function(v) state.toggle_a = v end,
        }))
    content[#content + 1] = ui.padding({ 2, 10, 4, 10 },
        ui.toggle("Second (pre-on)", state.toggle_b, {
            on_change = function(v) state.toggle_b = v end,
        }))

    -- Text input
    content[#content + 1] = section("Text input")
    content[#content + 1] = ui.padding({ 4, 10, 2, 10 },
        ui.text_input({
            placeholder = "Normal field",
            value = state.input,
            on_change = function(v) state.input = v end,
        }))
    content[#content + 1] = ui.padding({ 2, 10, 4, 10 },
        ui.text_input({
            placeholder = "Password",
            value = state.input_pw,
            password = true,
            on_change = function(v) state.input_pw = v end,
        }))

    -- Dropdown
    content[#content + 1] = section("Dropdown")
    content[#content + 1] = ui.padding({ 4, 10, 4, 10 },
        ui.dropdown({ "Alpha", "Beta", "Gamma", "Delta" }, {
            value = state.dropdown,
            on_change = function(idx) state.dropdown = idx end,
        }))

    -- Slider
    content[#content + 1] = section("Slider")
    content[#content + 1] = ui.padding({ 4, 10, 4, 10 },
        ui.slider({
            label = "Level",
            value = state.slider, min = 0, max = 255, step = 5,
            on_change = function(v) state.slider = v end,
        }))

    -- Progress
    content[#content + 1] = section("Progress")
    content[#content + 1] = ui.padding({ 4, 10, 2, 10 },
        ui.progress(state.progress, { height = 8 }))
    content[#content + 1] = ui.padding({ 2, 10, 4, 10 },
        ui.text_widget(string.format("%d%%", math.floor(state.progress * 100)),
            { font = "ark12", color = "TEXT_MUTED" }))

    -- Spinner
    content[#content + 1] = section("Spinner")
    content[#content + 1] = ui.padding({ 4, 10, 4, 10 },
        ui.hbox({ gap = 10 }, {
            { type = "spinner", size = 16 },
            ui.text_widget("Loading...", { font = "ark12", color = "TEXT_SEC" }),
        }))

    -- List items (regular, compact, icon, disabled)
    content[#content + 1] = section("List items")
    content[#content + 1] = ui.list_item({
        title = "Regular item",
        subtitle = "With a subtitle",
        icon = "msg",
        on_press = function() ez.log("[kitchen] regular item") end,
    })
    content[#content + 1] = ui.list_item({
        title = "Compact item",
        compact = true,
        on_press = function() ez.log("[kitchen] compact item") end,
    })
    content[#content + 1] = ui.list_item({
        title = "Disabled item",
        subtitle = "Can't press this",
        icon = "folder",
        disabled = true,
        on_press = function() ez.log("[kitchen] should not fire") end,
    })
    content[#content + 1] = ui.list_item({
        title = "Trailing text",
        trailing = "99+",
        icon = "msg",
        on_press = function() ez.log("[kitchen] trailing") end,
    })

    items[#items + 1] = ui.scroll({ grow = 1,
        scroll_offset = state.scroll or 0,
    }, ui.vbox({ gap = 0 }, content))
    return ui.vbox({ gap = 0, bg = "BG" }, items)
end

function Kitchen:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return Kitchen
