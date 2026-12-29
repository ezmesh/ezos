-- Contacts list screen, in the Messages board's style: segmented tabs
-- "Added" (saved contacts) and "Heard" (discovered mesh nodes), rows
-- with a 3-character node-ID tile, name, key or signal, and a hint bar.
-- Press Enter on a contact for actions (DM, Remove).
-- Press Enter on a nearby node to add as contact.

local ui = require("ezui")
local contacts_svc = require("services.contacts")
local screen_mod = require("ezui.screen")
local theme = require("ezui.theme")
local chat = require("screens.chat.chat_common")  -- registers "msg_row"

-- Context menu for a saved contact
local function show_contact_menu(self, contact)
    local MenuDef = { title = chat.ascii_title(contact.name) }

    function MenuDef:build(state)
        local items = {}

        local actions = {}

        actions[#actions + 1] = ui.list_item({
            title = "Send message",
            subtitle = "Open the conversation",
            icon = "msg",
            on_press = function()
                screen_mod.pop()  -- pop menu
                local DMConv = require("screens.chat.dm_conversation")
                local inst = screen_mod.create(DMConv, { contact_key = contact.pub_key_hex })
                screen_mod.push(inst)
            end,
        })

        -- Navigate to the position from the contact's last signed ADVERT,
        -- if the node store has one (repeaters and GPS clients publish it).
        local nav = require("services.navigation")
        for _, n in ipairs(ez.mesh.get_nodes() or {}) do
            if n.pub_key_hex == contact.pub_key_hex and n.has_location and nav.valid(n)
                    and not (n.lat == 0 and n.lon == 0) then
                local age = n.age_seconds and require("util.geo").format_duration(n.age_seconds)
                actions[#actions + 1] = ui.list_item({
                    title = "Navigate to",
                    subtitle = "Last known position" .. (age and (", " .. age .. " old") or ""),
                    icon = "map",
                    on_press = function()
                        screen_mod.pop()  -- pop menu
                        require("screens.tools.navigation").open(
                            { lat = n.lat, lon = n.lon, name = contact.name })
                    end,
                })
                break
            end
        end

        actions[#actions + 1] = ui.list_item({
            title = "Key " .. contact.pub_key_hex:sub(1, 16) .. "...",
            disabled = true, compact = true,
        })

        if contact.ack_enabled then
            actions[#actions + 1] = ui.list_item({
                title = "ACK: enabled",
                subtitle = "Device confirms message delivery",
                disabled = true,
            })
        end

        actions[#actions + 1] = ui.list_item({
            title = "Relay filter...",
            subtitle = "Block or allow when repeating",
            on_press = function()
                local Spam = require("screens.settings.spam_settings")
                local MenuDialog = require("screens.dialog.menu")
                screen_mod.push(screen_mod.create(MenuDialog, MenuDialog.initial_state(
                    Spam.node_actions(contact.pub_key_hex, chat.ascii_title(contact.name)), "Relay filter")))
            end,
        })

        actions[#actions + 1] = ui.list_item({
            title = "Remove contact",
            subtitle = "Delete from the contact list",
            icon = "trash",
            destructive = true,
            on_press = function()
                contacts_svc.remove(contact.pub_key_hex)
                screen_mod.pop()
            end,
        })

        local content = ui.vbox({ gap = 0 }, actions)
        items[#items + 1] = ui.scroll({ grow = 1 }, content)
        items[#items + 1] = ui.hint_bar({ { "enter", "select" }, { "back", "back" } })
        return ui.vbox({ gap = 0, bg = "INK" }, items)
    end

    function MenuDef:handle_key(k)
        if k.special == "BACKSPACE" or k.special == "ESCAPE" then
            return "pop"
        end
        return nil
    end

    screen_mod.push(screen_mod.create(MenuDef, {}))
end

-- Heard-tab subtitle: role, how long ago and how many hops, e.g.
-- "Repeater | 5 min ago | 2 hops". The hint bar already says Enter adds.
-- Nodes restored from the node store have no packet stats yet (rssi 0,
-- hops 0), so the hop count is left out for them.
local ROLE_NAMES = { [1] = "Chat", [2] = "Repeater", [3] = "Room" }
local function heard_subtitle(node, already)
    local parts = {}
    if already then parts[#parts + 1] = "Contact" end
    local role = ROLE_NAMES[node.role]
    if role then parts[#parts + 1] = role end
    if node.age_seconds then
        parts[#parts + 1] = require("util.geo").format_duration(node.age_seconds) .. " ago"
    end
    if node.hops and node.rssi and node.rssi ~= 0 then
        parts[#parts + 1] = node.hops == 0 and "direct"
            or (node.hops .. (node.hops == 1 and " hop" or " hops"))
    end
    return table.concat(parts, " | ")
end

local Contacts = { title = "Contacts" }

function Contacts:build(state)
    local tab = state.tab or 1  -- 1 = Added, 2 = Heard
    local items = {}

    local n_added = #contacts_svc.get_all()
    items[#items + 1] = ui.tabs({
        { label = "Added", count = n_added, quiet = true },
        { label = "Heard" },
    }, {
        value = tab,
        on_change = function(i) self:set_state({ tab = i, scroll = 0 }) end,
    })

    local content_items = {}

    if tab == 1 then
        -- Added contacts
        local contact_list = contacts_svc.get_all()

        if #contact_list == 0 then
            content_items[#content_items + 1] = chat.empty({
                icon = "ppl", title = "No contacts yet",
                body = "Add nodes from the Heard tab",
            })
        else
            for _, c in ipairs(contact_list) do
                content_items[#content_items + 1] = {
                    type = "msg_row",
                    node_id = c.pub_key_hex:sub(1, 3),
                    title = c.name,
                    preview = c.pub_key_hex:sub(1, 12) .. "...",
                    spam_key = c.pub_key_hex, spam_name = c.name,
                    on_press = function()
                        show_contact_menu(self, c)
                    end,
                }
            end
        end
    else
        -- Nearby mesh nodes
        local nodes = {}
        if ez.mesh.is_initialized() then
            nodes = ez.mesh.get_nodes() or {}
        end

        local eligible = {}
        for _, node in ipairs(nodes) do
            if node.pub_key_hex and #node.pub_key_hex == 64 then
                eligible[#eligible + 1] = node
            end
        end

        if #eligible == 0 then
            content_items[#content_items + 1] = chat.empty({
                icon = "radio", title = "No nodes heard",
                body = "Mesh nodes you hear appear here",
            })
        else
            content_items[#content_items + 1] = ui.section_label("Heard", { count = #eligible })
            for _, node in ipairs(eligible) do
                local already = contacts_svc.is_contact(node.pub_key_hex)
                content_items[#content_items + 1] = {
                    type = "msg_row",
                    node_id = node.pub_key_hex:sub(1, 3),
                    title = node.name or "Unknown",
                    preview = heard_subtitle(node, already),
                    spam_key = node.pub_key_hex, spam_name = node.name or "Unknown",
                    -- 0 dBm means "not measured" (restored node): "--".
                    trailing = require("util.chat_time").rssi_label(node.rssi),
                    on_press = function()
                        if already then
                            local c = contacts_svc.get(node.pub_key_hex)
                            if c then show_contact_menu(self, c) end
                        else
                            contacts_svc.add(node.pub_key_hex, node.name or "Unknown", "")
                            self:set_state({})
                        end
                    end,
                }
            end
        end
    end

    local content = ui.vbox({ gap = 0 }, content_items)
    items[#items + 1] = ui.scroll({ grow = 1, scroll_offset = state.scroll or 0 }, content)
    items[#items + 1] = ui.hint_bar({ { "enter", tab == 1 and "open" or "add" }, { "lr", "tabs" }, { "Alt+M", "actions" } })

    return ui.vbox({ gap = 0, bg = "INK" }, items)
end

function Contacts:on_enter()
    self._sub = ez.bus.subscribe("contacts/changed", function()
        self:set_state({})
    end)
    self._last_refresh = 0
end

function Contacts:on_leave()
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
end

function Contacts:on_exit()
    self:on_leave()
end

-- Nearby tab shows a snapshot of ez.mesh.get_nodes(), but the mesh
-- stack doesn't post an event when that list changes. Poll the list
-- at ~1 Hz while the Nearby tab is active and rebuild only when the
-- node count or ordering actually changes -- avoids needless rebuilds
-- that would reset focus or clobber the user's scroll.
local function nearby_fingerprint()
    if not ez.mesh.is_initialized() then return "nomesh" end
    local nodes = ez.mesh.get_nodes() or {}
    local parts = { #nodes }
    for _, n in ipairs(nodes) do
        parts[#parts + 1] = (n.pub_key_hex or ""):sub(1, 8)
    end
    return table.concat(parts, "|")
end

function Contacts:update()
    if (self._state.tab or 1) ~= 2 then return end
    local now = ez.system.millis()
    if now - (self._last_refresh or 0) < 1000 then return end
    self._last_refresh = now

    local fp = nearby_fingerprint()
    if fp ~= self._nearby_fp then
        self._nearby_fp = fp
        self:set_state({})
    end
end

function Contacts:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    -- Tab switching with left/right at screen level
    local focus_mod = require("ezui.focus")
    local function play_tap()
        local ok, sounds = pcall(require, "services.ui_sounds")
        if ok and sounds and sounds.play then sounds.play("tap") end
    end
    if not focus_mod.editing then
        if key.special == "LEFT" then
            if (self._state.tab or 1) ~= 1 then
                play_tap()
                self:set_state({ tab = 1, scroll = 0 })
                return "handled"
            end
        elseif key.special == "RIGHT" then
            if (self._state.tab or 1) ~= 2 then
                play_tap()
                self:set_state({ tab = 2, scroll = 0 })
                return "handled"
            end
        end
    end
    return nil
end

function Contacts.menu(inst)
    local items = {
        { title = "Add from heard nodes", on_press = function()
            if inst then inst:set_state({ tab = 2, scroll = 0 }) end
        end },
        { title = "Swap contacts nearby", on_press = function()
            local sm = require("ezui.screen")
            sm.push(sm.create(require("screens.tools.nearby"), {}))
        end },
        { title = "Show my QR", on_press = function()
            require("screens.chat.contact_qr").open()
        end },
    }
    -- Relay filter actions for the focused contact or heard node.
    local f = require("ezui.focus").current()
    if f and f.spam_key then
        local name = chat.ascii_title(f.spam_name or "?")
        for _, it in ipairs(require("screens.settings.spam_settings").node_actions(f.spam_key, name)) do
            it.title = it.title .. ": " .. name
            items[#items + 1] = it
        end
    end
    return items
end

return Contacts
