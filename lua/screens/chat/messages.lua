-- Messages screen with Private and Channels tabs (design board
-- "Screen-Messages"): a segmented tab strip whose counters show unread
-- private messages (accent) and unread channel messages (grey), then
-- two-line conversation rows: a 3-character node-ID tile, the name, a
-- preview line, the time since the last message (22m / 1h / 3h / 1d) and
-- an unread counter. Key hints at the bottom: Enter open, N new, M actions.

local ui = require("ezui")
local theme = require("ezui.theme")
local node_mod = require("ezui.node")
local dl = require("ezui.dl")
local channels_svc = require("services.channels")
local dm_svc = require("services.direct_messages")
local contacts_svc = require("services.contacts")

local Messages = { title = "Messages" }

-- NVS pref controlling the Private-tab filter. When set, DM conversations
-- whose sender isn't in the contact list are hidden — handy for ignoring
-- noise from nodes the user hasn't explicitly adopted yet.
local PREF_DM_KNOWN_ONLY = "msg_known_only"

function Messages.initial_state()
    -- Pref values come back as strings or nil; normalise to a bool.
    local raw = ez.storage.get_pref(PREF_DM_KNOWN_ONLY, nil)
    local known_only = raw == true or raw == 1 or raw == "1" or raw == "true"
    return {
        tab        = 1,
        scroll     = 0,
        known_only = known_only,
    }
end

local chat = require("screens.chat.chat_common")
local age_label = chat.age_label

local function play(name)
    local ok, sounds = pcall(require, "services.ui_sounds")
    if ok and sounds and sounds.play then sounds.play(name) end
end

local function push(module, state)
    local screen_mod = require("ezui.screen")
    screen_mod.push(screen_mod.create(require(module), state or {}))
end

-- Unread totals for the tab counters.
local function unread_totals()
    local dm_total, ch_total = 0, 0
    for _, c in ipairs(dm_svc.get_conversations()) do dm_total = dm_total + (c.unread or 0) end
    for _, ch in ipairs(channels_svc.get_list()) do
        if not ch.hidden then ch_total = ch_total + (ch.unread or 0) end
    end
    return dm_total, ch_total
end

local HINTS = { { "enter", "open" }, { "N", "new" }, { "Alt+M", "actions" } }

function Messages:build(state)
    local items = {}
    local active_tab = state.tab or 1
    local dm_unread, ch_unread = unread_totals()

    items[#items + 1] = ui.tabs({
        { label = "Private", count = dm_unread },
        { label = "Channels", count = ch_unread, quiet = true },
    }, {
        value = active_tab,
        on_change = function(i) self:set_state({ tab = i, scroll = 0 }) end,
    })

    local content_items = {}

    if active_tab == 1 then
        local all_convos = dm_svc.get_conversations()

        -- Partition into known/unknown so the filter row can say how many
        -- senders it hides. get_conversations() exposes pub_key_hex, which
        -- is exactly what contacts_svc.is_contact wants.
        local known_convos, unknown_count = {}, 0
        for _, c in ipairs(all_convos) do
            if contacts_svc.is_contact(c.pub_key_hex) then
                known_convos[#known_convos + 1] = c
            else
                unknown_count = unknown_count + 1
            end
        end
        local convos = state.known_only and known_convos or all_convos

        -- The "Known contacts only" filter lives in the Alt+M menu; when
        -- it hides anything, say so in one muted line instead.
        if state.known_only and unknown_count > 0 and #convos > 0 then
            content_items[#content_items + 1] = ui.padding({ 4, 8, 2, 8 },
                ui.text_widget("Contacts only | " .. unknown_count .. " hidden (Alt+M)", {
                    color = "TEXT_MUTED", font = "ark10",
                }))
        end

        if #convos == 0 then
            local title, body
            if state.known_only and unknown_count > 0 then
                title = "No messages from contacts"
                body = "Alt+M > Show all senders to see " .. unknown_count .. " more"
            else
                title = "No conversations yet"
                body = "Press N to pick a contact"
            end
            content_items[#content_items + 1] = chat.empty({
                icon = "msg", title = title, body = body,
            })
        else
            for _, conv in ipairs(convos) do
                local preview = "No messages"
                if conv.last_msg then
                    preview = (conv.last_msg.is_self and "You: " or "")
                        .. (conv.last_msg.text or "")
                end
                content_items[#content_items + 1] = {
                    type = "msg_row",
                    node_id = (conv.pub_key_hex or "???"):sub(1, 3),
                    title = conv.name,
                    preview = preview,
                    age = conv.last_msg and age_label(conv.last_msg.timestamp),
                    unread = conv.unread,
                    on_press = function()
                        push("screens.chat.dm_conversation", { contact_key = conv.pub_key_hex })
                    end,
                }
            end
        end

        -- Undecryptable DMs, grouped by the one src_hash byte the envelope
        -- exposes. Informational until the sender's ADVERT arrives.
        local pending_summary = dm_svc.get_pending_summary()
        if #pending_summary > 0 then
            content_items[#content_items + 1] = ui.section_label("Awaiting advert",
                { count = #pending_summary })
            for _, b in ipairs(pending_summary) do
                content_items[#content_items + 1] = {
                    type = "msg_row",
                    node_id = string.format("%02X", b.src_hash),
                    title = "Unknown sender",
                    preview = b.count .. " unreadable message" .. (b.count == 1 and "" or "s"),
                    disabled = true,
                }
            end
        end
    else
        local shown = 0
        local hidden_rows = {}
        for _, ch in ipairs(channels_svc.get_list()) do
            if ch.hidden and state.show_hidden then
                -- Listed after the visible channels. Pressing one asks
                -- whether to show it in the list again.
                local name = ch.name
                hidden_rows[#hidden_rows + 1] = {
                    type = "msg_row",
                    icon = "hash",
                    title = name,
                    preview = "Hidden. Enter to show it again",
                    quiet = true,
                    on_press = function()
                        require("ezui.dialog").confirm({
                            title        = "Show " .. name .. "?",
                            message      = "The channel returns to the list.",
                            ok_label     = "Show",
                            cancel_label = "Back",
                        }, function()
                            channels_svc.set_hidden(name, false)
                            self:set_state({})
                        end)
                    end,
                }
            end
            if not ch.hidden then
                shown = shown + 1
                local preview = "No messages"
                if ch.last_msg then
                    preview = (ch.last_msg.sender_name or "?") .. ": " .. (ch.last_msg.text or "")
                end
                content_items[#content_items + 1] = {
                    type = "msg_row",
                    icon = "hash",
                    title = ch.name,
                    preview = preview,
                    age = ch.last_msg and age_label(ch.last_msg.timestamp),
                    unread = ch.unread,
                    quiet = true,
                    on_press = function()
                        push("screens.chat.channel_chat", { channel = ch.name })
                    end,
                }
            end
        end
        if #hidden_rows > 0 then
            content_items[#content_items + 1] = ui.section_label("Hidden",
                { count = #hidden_rows })
            for _, row in ipairs(hidden_rows) do
                content_items[#content_items + 1] = row
            end
        elseif shown == 0 then
            content_items[#content_items + 1] = chat.empty({
                icon = "hash", title = "No channels", body = "Press N to join one",
            })
        end
        content_items[#content_items + 1] = ui.list_item({
            title = "Add channel",
            subtitle = "Join with a shared password",
            icon = "hash",
            on_press = function() push("screens.chat.channel_add") end,
        })
    end

    local content = ui.vbox({ gap = 0 }, content_items)
    items[#items + 1] = ui.scroll({ grow = 1, scroll_offset = state.scroll or 0 }, content)
    items[#items + 1] = ui.hint_bar(HINTS)

    return ui.vbox({ gap = 0, bg = "INK" }, items)
end

-- Alt+M (or M) actions.
function Messages.menu(inst)
    local tab = (inst._state and inst._state.tab) or 1
    local list = {
        -- N is the shortcut for whichever of these matches the open tab.
        -- menu-keys: n
        { title = "New message", subtitle = "Pick a contact",
          key = tab == 1 and "n" or nil,
          on_press = function() push("screens.chat.contacts") end },
        { title = "Join channel", key = tab == 2 and "n" or nil,
          on_press = function() push("screens.chat.channel_add") end },
    }
    if tab == 1 then
        list[#list + 1] = {
            title = inst._state.known_only and "Show all senders" or "Known contacts only",
            on_press = function()
                local v = not inst._state.known_only
                ez.storage.set_pref(PREF_DM_KNOWN_ONLY, v and "1" or "0")
                inst:set_state({ known_only = v, scroll = 0 })
            end,
        }
    end
    if tab == 2 then
        local n_hidden = 0
        for _, ch in ipairs(channels_svc.get_list()) do
            if ch.hidden then n_hidden = n_hidden + 1 end
        end
        if n_hidden > 0 or inst._state.show_hidden then
            list[#list + 1] = {
                title = inst._state.show_hidden and "Hide hidden channels"
                        or "Show hidden channels",
                subtitle = n_hidden .. " hidden",
                on_press = function()
                    inst:set_state({ show_hidden = not inst._state.show_hidden })
                end,
            }
        end
    end
    return list
end

function Messages:on_enter()
    -- Subscribe to channel list changes and new messages to refresh the view
    self._sub_list = ez.bus.subscribe("channel/list_changed", function()
        self:set_state({})
    end)
    self._sub_msg = ez.bus.subscribe("channel/message", function()
        if self._state.tab == 2 then
            self:set_state({})
        end
    end)
    self._sub_dm = ez.bus.subscribe("dm/message", function()
        if (self._state.tab or 1) == 1 then
            self:set_state({})
        end
    end)
    -- Pending buffer changes (arrival of an undecryptable DM, or a
    -- retroactive promotion) also affect the Private tab.
    self._sub_pending = ez.bus.subscribe("dm/pending", function()
        if (self._state.tab or 1) == 1 then
            self:set_state({})
        end
    end)
end

function Messages:on_leave()
    if self._sub_list then ez.bus.unsubscribe(self._sub_list); self._sub_list = nil end
    if self._sub_msg then ez.bus.unsubscribe(self._sub_msg); self._sub_msg = nil end
    if self._sub_dm then ez.bus.unsubscribe(self._sub_dm); self._sub_dm = nil end
    if self._sub_pending then ez.bus.unsubscribe(self._sub_pending); self._sub_pending = nil end
end

function Messages:on_exit()
    self:on_leave()
end

function Messages:handle_key(key)
    -- LEFT/RIGHT switch tabs from anywhere in the list.
    if key.special == "LEFT" or key.special == "RIGHT" then
        local new_tab = (self._state.tab or 1) == 1 and 2 or 1
        play("tap")
        self:set_state({ tab = new_tab, scroll = 0 })
        return "handled"
    end
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    local c = key.character and key.character:lower()
    if c == "n" and not key.alt then
        if (self._state.tab or 1) == 1 then push("screens.chat.contacts")
        else push("screens.chat.channel_add") end
        return "handled"
    end
    if c == "m" and not key.alt then
        local MenuDialog = require("screens.dialog.menu")
        local screen_mod = require("ezui.screen")
        screen_mod.push(screen_mod.create(MenuDialog,
            MenuDialog.initial_state(Messages.menu(self), self.title)))
        return "handled"
    end
    return nil
end

return Messages
