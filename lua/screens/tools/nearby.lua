-- Nearby (issue #336): ezOS devices in WiFi range over the ESP-NOW local
-- link. While this screen is open the radio listens and beacons, and
-- sessions from non-contacts are accepted so two people can swap
-- contacts. Both screens show the session's 6-digit code; the contact
-- is only added after the user checks it and confirms.
--
-- App 1 (link.APP_NEARBY) payloads: [op:1] then
--   CARD 1  [name_len:1][name]   "add me"; the pubkey is the session's
--   ADDED 2                      the peer added us
-- The pubkey is never taken from the payload: it is the one the session
-- key exchange proved.

local ui, dialog = require("ezui"), require("ezui.dialog")
local link = require("services.local_link")
local contacts = require("services.contacts")

local OP_CARD, OP_ADDED = 1, 2
local S = { title = "Swap contacts" }
local active = nil   -- the open screen instance

local function clean(s) return (s or ""):gsub("[^\32-\126]", "?"):sub(1, 32) end

local function my_card()
    local name = clean(ez.mesh.get_node_name and ez.mesh.get_node_name() or "")
    return string.char(OP_CARD, #name) .. name
end

local function set_status(msg)
    if active then active:set_state({ status = msg }) end
end

local function on_card(peer, payload, sess)
    if not active then return end   -- cards are only handled while open
    local op = payload:byte(1)
    if op == OP_ADDED then
        set_status("Peer added you (code " .. sess.code .. ")")
        return
    end
    if op ~= OP_CARD or #payload < 2 then return end
    local name = clean(payload:sub(3, 2 + payload:byte(2)))
    if name == "" then name = peer:sub(1, 8) end
    if contacts.is_contact(peer) then
        link.send(peer, link.APP_NEARBY, string.char(OP_ADDED))
        set_status(name .. " is already a contact")
        return
    end
    dialog.confirm({
        title = "Add " .. name .. "?",
        message = "Check that both screens show code " .. sess.code
            .. " before adding.",
        ok_label = "Add contact",
    }, function()
        if contacts.add(peer, name) then
            link.send(peer, link.APP_NEARBY, string.char(OP_ADDED))
            -- Answer with our own card so the exchange is mutual.
            link.send(peer, link.APP_NEARBY, my_card())
            set_status("Added " .. name)
        else
            set_status("Could not save contact")
        end
    end)
end

link.register_app(link.APP_NEARBY, on_card)

function S:on_enter()
    active = self
    if not link.hold("nearby", { discoverable = true }) then
        self:set_state({ status = "Wi-Fi radio unavailable" })
    end
    self._t = ez.system.set_interval(1000, function() self:set_state({}) end)
end

function S:on_leave()
    if self._t then ez.system.cancel_timer(self._t); self._t = nil end
end

function S:on_exit()
    self:on_leave()
    active = nil
    link.release("nearby")
end

local function exchange(self, d)
    self:set_state({ status = "Connecting to " .. d.name .. "..." })
    link.connect(d.pub_key_hex, function(sess, err)
        if not sess then
            set_status("No answer: " .. tostring(err))
            return
        end
        link.send(d.pub_key_hex, link.APP_NEARBY, my_card())
        set_status("Sent card. Code " .. sess.code .. " -- check the other screen")
    end)
end

function S:build(state)
    local rows = {}
    local st = link.status()
    rows[#rows + 1] = ui.paragraph(state.status or
        ("Listening on channel " .. tostring(st.channel)
         .. ". Open Swap contacts on the other device."), { color = "MUTED" })
    local list = link.nearby()
    if #list == 0 then
        rows[#rows + 1] = ui.empty_state({ icon = "wifi", title = "No devices yet",
            body = "Devices show up here when they are in range.", h = 120 })
    end
    for _, d in ipairs(list) do
        local this = self
        rows[#rows + 1] = ui.list_item({
            title = d.name ~= "" and d.name or d.pub_key_hex:sub(1, 8),
            subtitle = (d.contact and "Contact" or "Not a contact")
                .. " | " .. tostring(d.rssi) .. " dBm",
            on_press = function() exchange(this, d) end,
        })
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Swap contacts", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 2 }, rows)),
        ui.hint_bar({ { "enter", "send contact" }, { "back", "back" } }),
    })
end

function S:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
end

return S
