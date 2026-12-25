-- Per-channel settings sheet. Reachable from the channel chat's
-- Alt+M menu. Lets the user tune history retention, notification
-- mode, and visibility, plus leave non-Public channels.

local ui            = require("ezui")
local screen_mod    = require("ezui.screen")
local channels_svc  = require("services.channels")

local ChannelSettings = { title = "Channel settings" }

local HISTORY_LABELS = { "Keep no messages", "Keep last 50 messages", "Keep last 200 messages",
    "Keep last 500 messages", "Keep last 1000 messages" }
local HISTORY_VALUES = { 0,      50,    200,   500,   1000 }

local NOTIFY_LABELS  = { "All messages", "Mentions only", "None" }
local NOTIFY_VALUES  = { "all",          "mentions",      "none" }

local function index_of(list, value)
    for i, v in ipairs(list) do
        if v == value then return i end
    end
    return 1
end

function ChannelSettings.initial_state(channel_name)
    local hist  = channels_svc.get_history_limit(channel_name)
    local mode  = channels_svc.get_notify_mode(channel_name)
    local info  = channels_svc.get_info(channel_name) or {}
    return {
        channel    = channel_name,
        hist_idx   = index_of(HISTORY_VALUES, hist),
        notify_idx = index_of(NOTIFY_VALUES,  mode),
        hidden     = info.hidden and true or false,
        saved      = channels_svc.is_history_saved(channel_name),
        scope      = channels_svc.get_scope(channel_name),
    }
end

function ChannelSettings:build(state)
    local channel = state.channel or "#Public"
    local is_public = (channel == "#Public")
    local content = {}

    content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget(channel, { color = "TEXT", font = "ark12" }))

    -- ---- History ----
    content[#content + 1] = ui.section_label("History")
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(HISTORY_LABELS, {
            value = state.hist_idx,
            on_change = function(idx)
                local v = HISTORY_VALUES[idx]
                channels_svc.set_history_limit(channel, v)
                state.hist_idx = idx
            end,
        }))
    content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(
            "Number of messages to keep for this channel. "
            .. "Older messages are dropped.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" }))
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.toggle("Save history", state.saved, {
            on_change = function(v)
                if not channels_svc.set_history_saved(channel, v) then
                    v = false
                end
                self:set_state({ saved = v })
            end,
        }))
    content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(
            "Keep messages after a reboot, encrypted on the device "
            .. "(and on the SD card when one is inserted). Off: "
            .. "messages are lost at reboot.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" }))
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.button("Clear history", {
            on_press = function()
                require("ezui.dialog").confirm({
                    title = "Clear history?",
                    message = "Delete all messages of " .. channel .. "?",
                    ok_label = "Delete",
                }, function() channels_svc.clear_history(channel) end)
            end,
        }))

    -- ---- Notifications ----
    content[#content + 1] = ui.section_label("Notifications")
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(NOTIFY_LABELS, {
            value = state.notify_idx,
            on_change = function(idx)
                local v = NOTIFY_VALUES[idx]
                channels_svc.set_notify_mode(channel, v)
                state.notify_idx = idx
            end,
        }))
    content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(
            "Mentions match your node name (or any trigger word "
            .. "from Settings -> Notifications) as a substring of "
            .. "the message text.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" }))

    -- ---- Scope (MeshCore region) ----
    local scope_label
    if state.scope == "" then
        local rp = require("services.radio_params").get()
        scope_label = "Default (" .. (rp.region ~= "" and rp.region or "none") .. ")"
    elseif state.scope == "*" then
        scope_label = "None (unscoped)"
    else
        scope_label = state.scope
    end
    content[#content + 1] = ui.section_label("Scope")
    content[#content + 1] = ui.list_item({
        title = "Region scope",
        subtitle = scope_label,
        on_press = function()
            require("ezui.dialog").prompt({
                title = "Region scope",
                message = "Region for this channel, e.g. nl-zh. Empty = default "
                    .. "region, * = unscoped.",
                value = state.scope,
            }, function(v)
                v = (v or ""):gsub("^%s+", ""):gsub("%s+$", "")
                if channels_svc.set_scope(channel, v) then
                    state.scope = channels_svc.get_scope(channel)
                    self:set_state({})
                end
            end)
        end,
    })
    content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(
            "Repeaters only forward messages for regions they carry. "
            .. "Agree the scope with your local community.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" }))

    -- ---- Key ----
    -- The raw 128-bit key in the 32-hex-digit form stock MeshCore apps
    -- and meshcore-cli use, so other apps can join an ezOS channel.
    local key_hex = channels_svc.get_key_hex(channel)
    if key_hex then
        local info = channels_svc.get_info(channel) or {}
        content[#content + 1] = ui.section_label("Channel key")
        content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
            ui.text_widget(require("util.channel_key").grouped(key_hex),
                { color = "TEXT", font = "mono" }))
        content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
            ui.text_widget(
                (info.raw_key and "Joined by key. " or "Derived from the password. ")
                .. "Enter these 32 hex digits as the channel key in the "
                .. "MeshCore app or on another ezOS device to join.",
                { wrap = true, color = "TEXT_MUTED", font = "ark10" }))
        -- Same QR the MeshCore app shows for a channel, so a phone can
        -- scan it instead of typing the key.
        local url = require("util.channel_key").to_url(channel, key_hex,
            channels_svc.get_scope(channel))
        if url then
            content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
                ui.button("Show share QR", {
                    on_press = function()
                        require("screens.chat.contact_qr").open_url(url, "Channel QR")
                    end,
                }))
        end
    end

    -- ---- Hide ----
    content[#content + 1] = ui.padding({ 8, 6, 2, 6 },
        ui.toggle("Hide channel", state.hidden, {
            on_change = function(on)
                channels_svc.set_hidden(channel, on)
                state.hidden = on
            end,
        }))

    -- ---- Leave (not Public) ----
    if not is_public then
        content[#content + 1] = ui.padding({ 12, 8, 8, 8 },
            ui.button("Leave channel", {
                on_press = function()
                    channels_svc.leave(channel)
                    -- Pop the settings sheet AND the now-empty
                    -- channel chat behind it, returning the user to
                    -- the channel list.
                    screen_mod.pop()
                    screen_mod.pop()
                end,
            }))
    end

    return ui.vbox({ gap = 0, bg = "INK" }, {
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function ChannelSettings:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return ChannelSettings
