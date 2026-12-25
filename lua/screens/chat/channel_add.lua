-- Add/Edit channel screen
-- Form with channel name and password fields. The password field also
-- takes a raw channel key: exactly 32 hex digits (the format stock
-- MeshCore apps share) join with that key as-is instead of deriving
-- one from a password. A stock meshcore://channel/add share link in
-- either field fills in the name, key and region scope.

local ui = require("ezui")
local channels_svc = require("services.channels")
local channel_key = require("util.channel_key")

local ChannelAdd = { title = "Add channel" }

function ChannelAdd:build(state)
    local items = {}


    local form_items = {}

    form_items[#form_items + 1] = ui.padding({ 4, 0, 2, 0 },
        ui.section_label("Channel name")
    )
    form_items[#form_items + 1] = ui.padding({ 0, 8, 8, 8 },
        ui.text_input({
            value = state.name or "",
            placeholder = "e.g. Hiking Group",
            on_change = function(val)
                state.name = val
            end,
        })
    )

    form_items[#form_items + 1] = ui.padding({ 4, 0, 2, 0 },
        ui.section_label("Password or key (optional)")
    )
    form_items[#form_items + 1] = ui.padding({ 0, 8, 8, 8 },
        ui.text_input({
            value = state.password or "",
            password = true,
            placeholder = "Leave empty to use name",
            on_change = function(val)
                state.password = val
            end,
        })
    )

    form_items[#form_items + 1] = ui.padding({ 4, 8, 4, 8 },
        ui.text_widget("All members must use the same name and password. "
            .. "32 hex digits, or a meshcore://channel/add link, "
            .. "are used as the channel key itself, as shared by "
            .. "the MeshCore app.", {
            font = "ark10",
            color = "TEXT_MUTED",
            wrap = true,
        })
    )

    -- Error message
    if state.error then
        form_items[#form_items + 1] = ui.padding({ 4, 8, 4, 8 },
            ui.text_widget(state.error, { font = "ark12", color = "ERROR" })
        )
    end

    form_items[#form_items + 1] = ui.padding({ 8, 8, 8, 8 },
        ui.button("Join channel", {
            on_press = function()
                local name = state.name or ""
                local password = state.password or ""

                -- A stock MeshCore share link (meshcore://channel/add?...)
                -- pasted into either field carries name, key and scope.
                local url_name, url_key, url_scope =
                    channel_key.parse_url(password)
                if not url_key then
                    url_name, url_key, url_scope = channel_key.parse_url(name)
                    if url_key then name = "" end
                end
                if url_key then
                    if name == "" then name = url_name end
                    password = ""
                end

                if name == "" then
                    self:set_state({ error = "Enter a channel name" })
                    return
                end

                -- Prefix with # if not present
                if name:sub(1, 1) ~= "#" then
                    name = "#" .. name
                end

                if channels_svc.is_joined(name) then
                    self:set_state({ error = "Already joined this channel" })
                    return
                end

                local raw = url_key or channel_key.parse_hex(password)
                if raw then
                    channels_svc.join_with_key(name, raw)
                    if url_scope and channels_svc.set_scope then
                        channels_svc.set_scope(name, url_scope)
                    end
                    require("ezui.screen").pop()
                    require("screens.chat.ask_save_history").ask(name)
                    return
                end

                -- Use channel name as password if none provided. This
                -- gives key = SHA-256("#name")[0..16], the same key
                -- stock MeshCore uses for "#name" hashtag channels.
                if password == "" then
                    password = name
                end

                channels_svc.join(name, password)
                local screen = require("ezui.screen")
                screen.pop()
                require("screens.chat.ask_save_history").ask(name)
            end,
        })
    )

    local content = ui.vbox({ gap = 0 }, form_items)
    items[#items + 1] = ui.scroll({ grow = 1 }, content)
    items[#items + 1] = ui.hint_bar({ { "enter", "edit" }, { "back", "back" } })

    return ui.vbox({ gap = 0, bg = "INK" }, items)
end

function ChannelAdd:handle_key(key)
    -- Only pop on explicit back when not editing a text field
    local focus_mod = require("ezui.focus")
    if not focus_mod.editing then
        if key.special == "BACKSPACE" or key.special == "ESCAPE" then
            return "pop"
        end
    end
    return nil
end

return ChannelAdd
