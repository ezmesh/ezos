-- Channel conversation screen
-- Shows messages for a specific channel with live updates and a
-- compose input.  Pass channel name via initial state: { channel = "#Public" }

local ui = require("ezui")
local channels_svc = require("services.channels")
local sharing_svc = require("services.sharing")
local time_share = require("screens.chat.time_share")
local gps_share = require("screens.chat.gps_share")
local gps_svc = require("services.gps")
local cal_share = require("screens.chat.cal_share")
local chat = require("screens.chat.chat_common")  -- registers chat_bubble

-- Pin the scroll viewport to the most recent message after a rebuild.
-- ezui persists scroll_offset across rebuilds, which would otherwise
-- override the build()-time `scroll_offset = 99999` -- so we reach in
-- after the rebuild and set the live node directly. Mirrors what
-- dm_conversation.lua does; keep the two screens in sync.
local function find_scroll(node)
    if not node then return nil end
    if node.type == "scroll" then return node end
    if node.children then
        for _, c in ipairs(node.children) do
            local s = find_scroll(c)
            if s then return s end
        end
    end
    return nil
end

local function stick_to_bottom(inst)
    local s = find_scroll(inst._tree)
    if s then s.scroll_offset = 99999 end
    require("ezui.screen").invalidate()
end

local screen_mod = require("ezui.screen")

-- Sender actions for a channel bubble (issue #394): Reply (prefill
-- "@name " in the compose box), Message (open the DM conversation) and
-- Add to contacts. A channel message names its sender only by display
-- name, so Message / Add appear only when that name belongs to exactly
-- one known key (util.sender_match).
local function add_sender_actions(actions, chat_inst, sender_name)
    if sender_name == "" or sender_name == "Unknown" then return end
    local contacts_svc = require("services.contacts")
    actions[#actions + 1] = ui.list_item({
        title = "Reply",
        subtitle = "Start a message with @[" .. sender_name .. "]",
        on_press = function()
            -- MeshCore mention format, so other clients highlight it too.
            chat_inst._state.input = "@[" .. sender_name .. "] "
            screen_mod.pop()
        end,
    })
    local match = require("util.sender_match").resolve(sender_name,
        contacts_svc.get_all(), ez.mesh.get_nodes and ez.mesh.get_nodes() or {})
    if match.kind == "contact" or match.kind == "node" then
        actions[#actions + 1] = ui.list_item({
            title = "Message " .. sender_name,
            subtitle = "Open a private conversation",
            on_press = function()
                screen_mod.pop()
                local DMConv = require("screens.chat.dm_conversation")
                screen_mod.push(screen_mod.create(DMConv, { contact_key = match.key }))
            end,
        })
    end
    if match.kind == "node" then
        actions[#actions + 1] = ui.list_item({
            title = "Add " .. sender_name .. " to contacts",
            subtitle = "Node " .. match.key:sub(1, 8),
            on_press = function()
                contacts_svc.add(match.key, sender_name, "")
                screen_mod.pop()
            end,
        })
    elseif match.kind == "ambiguous" then
        actions[#actions + 1] = ui.list_item({
            title = match.count .. " nodes use this name",
            subtitle = "Pick the right one in Contacts",
            disabled = true,
        })
    elseif match.kind == "none" then
        actions[#actions + 1] = ui.list_item({
            title = "Sender not heard yet",
            subtitle = "Message / Add appear once their advert arrives",
            disabled = true,
        })
    end
end

-- Spam rule actions for a received channel message: block the sender's
-- name (exactly, or as "<prefix> + digits" for rotating names) or a
-- phrase from the text. Rules live in services.spam_filter and apply to
-- every channel; matching messages are dropped from then on.
local function add_spam_actions(actions, msg)
    local spam = require("services.spam_filter")
    local notifications = require("services.notifications")
    local function added(ok, err, what)
        notifications.post({ title = ok and ("Blocking " .. what) or ("Not added: " .. tostring(err)),
            source = "system" })
    end
    if msg.blocked then
        actions[#actions + 1] = ui.list_item({ title = "Blocked by a spam rule",
            subtitle = "Shown because Show blocked is on", disabled = true })
    end
    for _, sug in ipairs(spam.name_suggestions(msg.sender_name)) do
        actions[#actions + 1] = ui.list_item({
            title = "Block sender: " .. sug.label,
            subtitle = "Hide their channel messages (rule " .. sug.rule .. ")",
            on_press = function()
                screen_mod.pop()
                local ok, err = spam.add_rule("name", sug.rule)
                added(ok, err, sug.rule)
            end,
        })
    end
    actions[#actions + 1] = ui.list_item({
        title = "Block messages containing...",
        subtitle = "Edit the phrase first; * = any, \"word\" = whole word",
        on_press = function()
            screen_mod.pop()
            require("ezui.dialog").prompt({
                title = "Block messages containing",
                message = "Phrase (2-32 chars):",
                value = spam.text_suggestion(msg.text),
            }, function(phrase)
                phrase = (phrase or ""):gsub("^%s+", ""):gsub("%s+$", "")
                if phrase == "" then return end
                local ok, err = spam.add_rule("text", phrase)
                added(ok, err, '"' .. phrase .. '"')
            end)
        end,
    })
end

-- Read-only list of the transmissions of a folded re-send.
local function show_copies(msg)
    local Def = { title = "Copies" }
    function Def:build()
        local rows = {}
        for _, r in ipairs(require("util.chat_time").copy_rows(msg, os.time())) do
            -- Disabled rows still take focus, so the trackball scrolls.
            rows[#rows + 1] = ui.list_item({ title = r.title, subtitle = r.subtitle, disabled = true })
        end
        return ui.vbox({ gap = 0, bg = "INK" }, {
            ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, rows)),
            ui.hint_bar({ { "back", "back" } }),
        })
    end
    function Def:handle_key(k)
        if k.special == "ESCAPE" or k.special == "BACKSPACE" then return "pop" end
        return nil
    end
    screen_mod.push(screen_mod.create(Def, {}))
end

-- Context menu for a channel message bubble
local function show_context_menu(self, channel, msg, msgs, msg_index)
    local self_chat = self
    local MenuDef = { title = "Message" }

    function MenuDef:build(state)
        local items = {}
        local preview = msg.text or ""
        if #preview > 30 then preview = preview:sub(1, 27) .. "..." end

        local actions = {}

        -- Time share actions (before generic actions)
        for _, item in ipairs(time_share.build_actions(msg)) do
            actions[#actions + 1] = item
        end

        -- GPS share actions. Channel GPS shares are cleartext so we
        -- don't need a sender pubkey to decode them.
        for _, item in ipairs(gps_share.build_actions(msg, nil)) do
            actions[#actions + 1] = item
        end

        -- Event (cal/v1) share actions
        for _, item in ipairs(cal_share.build_actions(msg)) do
            actions[#actions + 1] = item
        end

        -- `@[Name]` mentions: jump to that sender's previous message,
        -- or open a DM with them.
        local my_name = ez.mesh.get_node_name and ez.mesh.get_node_name()
        chat.mention_actions(actions, msg, {
            inst = self_chat, msgs = msgs, index = msg_index,
            sender_of = function(m)
                if m.is_self then return my_name end
                return m.sender_name
            end,
        })

        if not msg.is_self then
            local sender_name = msg.sender_name or "?"
            local count = msg.count or 1
            actions[#actions + 1] = ui.list_item({
                title = "From: " .. sender_name
                    .. (count > 1 and (" (heard " .. count .. "x)") or ""),
                disabled = true,
            })
            for _, row in ipairs(chat.detail_rows(msg)) do
                actions[#actions + 1] = ui.list_item({
                    title = row.title, subtitle = row.subtitle, disabled = true,
                })
            end
            -- Range rows for a rolled-up bubble (only values we saw).
            if count > 1 and msg.rssi_min and msg.rssi_max then
                actions[#actions + 1] = ui.list_item({
                    title = string.format("RSSI: %d..%d dBm",
                        math.floor(msg.rssi_min), math.floor(msg.rssi_max)),
                    disabled = true,
                })
            end
            if count > 1 and msg.hops_min and msg.hops_max then
                actions[#actions + 1] = ui.list_item({
                    title = string.format("Hops: %d..%d", msg.hops_min, msg.hops_max),
                    disabled = true,
                })
            end
            if count > 1 and msg.snr_min and msg.snr_max then
                actions[#actions + 1] = ui.list_item({
                    title = string.format("SNR: %.1f..%.1f dB", msg.snr_min, msg.snr_max),
                    disabled = true,
                })
            end
            if (msg.sent or 1) > 1 and msg.copies then
                actions[#actions + 1] = ui.list_item({
                    title = "Show copies",
                    subtitle = "Sent " .. msg.sent .. "x, re-sent by the sender",
                    on_press = function() show_copies(msg) end,
                })
            end
            add_sender_actions(actions, self_chat, sender_name)
            add_spam_actions(actions, msg)
        end

        if msg.is_self then
            for _, row in ipairs(chat.detail_rows(msg)) do
                actions[#actions + 1] = ui.list_item({
                    title = row.title, subtitle = row.subtitle, disabled = true,
                })
            end
            actions[#actions + 1] = ui.list_item({
                title = "Status: sent",
                disabled = true,
            })

            actions[#actions + 1] = ui.list_item({
                title = "Repeat Send",
                subtitle = "Send this text again",
                on_press = function()
                    channels_svc.send(channel, msg.text)
                    screen_mod.pop()
                end,
            })
        end

        local content = ui.vbox({ gap = 0 }, actions)
        items[#items + 1] = ui.scroll({ grow = 1 }, content)

        items[#items + 1] = ui.hint_bar({ { "enter", "select" }, { "back", "back" } })
        return ui.vbox({ gap = 0, bg = "INK" }, items)
    end

    function MenuDef:handle_key(k)
        -- BACKSPACE is the on-device back-arrow; ESCAPE is the
        -- remote-tool synonym. Without BACKSPACE the user has no way
        -- to dismiss this menu on the T-Deck (no Esc key exists).
        if k.special == "ESCAPE" or k.special == "BACKSPACE" then
            return "pop"
        end
        return nil
    end

    local inst = screen_mod.create(MenuDef, {})
    screen_mod.push(inst)
end

local ChannelChat = { title = "Channel" }

function ChannelChat:build(state)
    local channel = state.channel or "#Public"
    local items = {}

    -- The global top bar shows the instance title: the channel name.
    self.title = chat.ascii_title(channel)

    local msgs = channels_svc.get_history(channel)
    local content_items = {}

    if #msgs == 0 then
        content_items[#content_items + 1] = chat.empty({
            icon = "hash", title = "No messages yet",
            body = "Type below to post to this channel",
        })
    else
        content_items[#content_items + 1] = { type = "spacer", h = 2, grow = 0 }
        local nodes = chat.message_nodes(msgs, function(msg, i)
            return {
                type = "chat_bubble",
                -- Kept by "Show blocked": marked in the text, the stored
                -- message is left as received.
                msg = msg.blocked and setmetatable({ text = "[blocked] " .. (msg.text or "") },
                    { __index = msg }) or msg,
                share = time_share.card_for_message(msg)
                    or gps_share.card_for_message(msg, nil)
                    or cal_share.card_for_message(msg),
                on_press = function()
                    show_context_menu(self, channel, msg, msgs, i)
                end,
            }
        end, { channel = true })
        for _, nd in ipairs(nodes) do content_items[#content_items + 1] = nd end
    end

    local content = ui.vbox({ gap = 0 }, content_items)
    items[#items + 1] = ui.scroll({ grow = 1, scroll_offset = state.scroll or 99999,
        hide_partial_top = true }, content)

    -- Compose bar at bottom. on_submit blanks the input via
    -- self:set_state, then snaps to the latest bubble so the user's
    -- own message is visible immediately.
    items[#items + 1] = ui.divider()
    items[#items + 1] = ui.padding({ 2, 4, 2, 4 },
        ui.text_input({
            value = state.input or "",
            -- "Message #Public": the destination stays visible (#499).
            -- Reach suffix ("| nl" or "| everywhere") keeps the flood
            -- scope in view without taking a row (Alt+M -> Reach).
            placeholder = "Message " .. chat.ascii_title(channel)
                .. " | " .. chat.reach_tag(channels_svc.get_scope(channel)),
            on_change = function(val)
                state.input = val
            end,
            on_submit = function(val)
                if val and #val > 0 then
                    channels_svc.send(channel, val)
                    self:set_state({ input = "" })
                    stick_to_bottom(self)
                end
            end,
        })
    )
    items[#items + 1] = chat.hints()

    return ui.vbox({ gap = 0, bg = "INK" }, items)
end

function ChannelChat:menu()
    local channel = self._state.channel or "#Public"
    return {
        chat.emoji_menu_item(self),
        {
            title = "Reach: " .. require("screens.chat.scope_picker").label(
                channels_svc.get_scope(channel)),
            subtitle = "Which repeaters carry this channel",
            on_press = function()
                require("screens.chat.scope_picker").open(
                    channels_svc.get_scope(channel),
                    function(v) return channels_svc.set_scope(channel, v) end,
                    function() self:set_state({}) end)
            end,
        },
        {
            title = "Channel settings",
            subtitle = "History, notifications, hide / leave",
            on_press = function()
                local screen   = require("ezui.screen")
                local Settings = require("screens.chat.channel_settings")
                screen.push(screen.create(Settings,
                    Settings.initial_state(channel)))
            end,
        },
        {
            title = "Share time",
            subtitle = "Send your current clock to the channel",
            on_press = function()
                local url, err = sharing_svc.encode_time()
                if url then
                    channels_svc.send(channel, url)
                end
            end,
        },
        {
            -- Location share. Channel shares are plaintext: anyone with
            -- the channel key already sees every message and decoding
            -- the URL adds no privacy. Falls back to broadcast-home if
            -- there's no live fix -- the user already accepted that
            -- point as public via the Map screen's home setter.
            title = "Share my location",
            subtitle = "Post current GPS fix to the channel (visible to all members)",
            on_press = function()
                local lat, lon, why
                local loc = gps_svc.get_location()
                if loc and loc.valid then
                    lat, lon = loc.lat, loc.lon
                elseif gps_svc.is_enabled() and not gps_svc.holding("share") then
                    -- The receiver sleeps until something needs it (#327): wake it
                    -- for up to 2 min rather than silently sending the home point.
                    -- A retry while it is still searching falls back to home.
                    gps_svc.request_fix("share")
                    why = "GPS is starting, try again when it has a fix"
                else
                    local hlat = tonumber(ez.storage.get_pref("adv_home_lat", ""))
                    local hlon = tonumber(ez.storage.get_pref("adv_home_lon", ""))
                    if hlat and hlon then
                        lat, lon = hlat / 1e6, hlon / 1e6
                    else
                        why = "no GPS fix and no broadcast home set"
                    end
                end
                if why then
                    require("services.notifications").post({
                        title = "Location share failed",
                        body  = why,
                        source = "system",
                    })
                    return
                end
                local url, err = sharing_svc.encode_gps_channel(lat, lon, nil)
                if url then
                    channels_svc.send(channel, url)
                end
            end,
        },
        {
            title = "Attach event...",
            subtitle = "Build a cal/v1 meetup invite",
            on_press = function()
                local Compose = require("screens.chat.event_compose")
                local inst = screen_mod.create(Compose,
                    Compose.initial_state({
                        on_submit = function(url)
                            channels_svc.send(channel, url)
                        end,
                    }))
                screen_mod.push(inst)
            end,
        },
    }
end

-- UI restore hooks (services.ui_restore, issue #384): the unsent
-- draft. Draft hooks keep it in RTC memory only, never in flash.
function ChannelChat.save_draft(inst)
    local d = inst._state and inst._state.input
    if type(d) == "string" and d ~= "" then return { input = d:sub(1, 400) } end
    return nil
end

function ChannelChat.restore_draft(inst, t)
    if type(t.input) == "string" then inst:set_state({ input = t.input }) end
end

function ChannelChat:on_enter()
    local channel = self._state.channel or "#Public"
    channels_svc.mark_read(channel)

    -- Land focus on the compose box and enter edit mode immediately so
    -- typing a reply needs zero setup keystrokes. screen.push runs
    -- on_enter before the first _rebuild, so force one now to populate
    -- the focus chain. See dm_conversation.lua for the same pattern.
    self:_rebuild()
    -- Returning from "Go to last message from <Name>" in a bubble
    -- menu: land on that bubble instead of the compose box.
    if not chat.apply_jump(self) then
        local focus_mod = require("ezui.focus")
        if #focus_mod.chain > 0 then
            focus_mod.index = #focus_mod.chain
            focus_mod._update_marks()
            focus_mod.enter_edit()
        end
        stick_to_bottom(self)
    end

    -- Force-rebuild (not set_state) so a new message shows up even
    -- while the compose box is in edit mode. Same reasoning as
    -- dm_conversation -- see the comment there. Text input cursor +
    -- value survive via _PERSISTENT_FIELDS and the state.input
    -- round-trip.
    local screen = require("ezui.screen")
    self._sub = ez.bus.subscribe("channel/message", function(topic, msg)
        if msg.channel == (self._state.channel or "#Public") then
            self:_rebuild()
            stick_to_bottom(self)
            screen.invalidate()
        end
    end)
end

function ChannelChat:on_leave()
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
end

function ChannelChat:on_exit()
    self:on_leave()
end

function ChannelChat:handle_key(key)
    local focus_mod = require("ezui.focus")
    if not focus_mod.editing then
        if key.special == "BACKSPACE" or key.special == "ESCAPE" then
            return "pop"
        end
        -- Typing while a bubble (or the idle compose box) is focused
        -- jumps back into the compose box and types the character, so
        -- moving UP to a bubble never costs the user a keystroke
        -- (issue #490). The compose box is the last focusable node.
        if key.character and not key.alt and #focus_mod.chain > 0 then
            local input = focus_mod.chain[#focus_mod.chain]
            if input.type == "text_input" then
                focus_mod.index = #focus_mod.chain
                focus_mod._update_marks()
                focus_mod.enter_edit()
                input._cursor = #(input.value or "")
                local handler = require("ezui.node").handler("text_input")
                handler.on_key(input, key)
                require("ezui.screen").invalidate()
                return "handled"
            end
        end
    end
    return nil
end

return ChannelChat
