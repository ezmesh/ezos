-- Network screen (issue #130).
--
-- Lists every node we've heard via ADVERTs grouped by role:
-- Repeaters, Room servers, Other clients. Contacts and the user's
-- own node are filtered out -- they have their own surfaces.
--
-- Tap a row to open an info pane with the node's pubkey hash, last
-- advert time, hop count, advertised location (if any), and a
-- per-role action set:
--
--   Chat clients : "Add as contact"
--   Room servers : "Join channel" (prefills the channel-add form)
--   Repeaters    : info only
--
-- The list polls ez.mesh.get_nodes() at ~1 Hz while the screen is
-- focused (the mesh stack does not emit a "nodes changed" bus event
-- yet), rebuilding only when the fingerprint actually changes so the
-- user's focus and scroll survive across refreshes. Mirrors the
-- approach used by screens/chat/contacts.lua's Nearby tab.

-- millis() of the last ADVERT sent with P; nil until the first one.
local last_manual_advert = nil
local ui            = require("ezui")
local dl            = require("ezui.dl")
local theme         = require("ezui.theme")
local node_mod      = require("ezui.node")
local screen_mod    = require("ezui.screen")
local contacts_svc  = require("services.contacts")

local Network = { title = "Network" }

-- Role ids mirrored from src/mesh/meshcore.h:
--   0 = ROLE_UNKNOWN, 1 = CLIENT, 2 = REPEATER, 3 = ROUTER (room),
--   4 = SENSOR, 5 = GATEWAY.
local ROLE_CLIENT   = 1
local ROLE_REPEATER = 2
local ROLE_ROUTER   = 3

-- Sanitize peer-originated strings to printable ASCII so the bitmap
-- font's missing-glyph boxes don't appear in titles. Mirrors the
-- sanitisation used elsewhere on ADVERT-derived names.
local function ascii_safe(s)
    if type(s) ~= "string" or s == "" then return s end
    local out = {}
    for i = 1, #s do
        local b = s:byte(i)
        out[#out + 1] = string.char((b >= 0x20 and b <= 0x7E) and b or 0x3F)
    end
    return table.concat(out)
end

-- Format the time-since-last-advert in a fixed-width-ish way so the
-- subtitle column visually aligns across rows. ASCII only -- this
-- string lands in draw_text on the device.
local function format_age(age_seconds)
    if type(age_seconds) ~= "number" or age_seconds < 0 then
        return "?"
    end
    if age_seconds < 60         then return tostring(math.floor(age_seconds)) .. "s" end
    if age_seconds < 60 * 60    then return tostring(math.floor(age_seconds / 60)) .. "m" end
    if age_seconds < 24 * 3600  then return tostring(math.floor(age_seconds / 3600)) .. "h" end
    return tostring(math.floor(age_seconds / 86400)) .. "d"
end

local function format_hops(hops)
    if type(hops) ~= "number" then return "" end
    if hops <= 0 then return "direct" end
    if hops == 1 then return "1 hop"  end
    return tostring(hops) .. " hops"
end

-- Get a snapshot of nodes grouped by role. Skips the user's own node
-- and anything already in the contacts list (those have their own
-- surfaces in Chat -> Contacts). Sort each group by recency so the
-- freshest sighting bubbles to the top.
local function gather_grouped()
    local groups = { repeaters = {}, rooms = {}, others = {} }
    if not ez.mesh.is_initialized() then return groups end

    local nodes  = ez.mesh.get_nodes() or {}
    local my_pub = ez.mesh.get_public_key_hex and
                   ez.mesh.get_public_key_hex() or nil

    for _, n in ipairs(nodes) do
        if not (my_pub and n.pub_key_hex == my_pub) then
            if n.role == ROLE_REPEATER then
                groups.repeaters[#groups.repeaters + 1] = n
            elseif n.role == ROLE_ROUTER then
                groups.rooms[#groups.rooms + 1] = n
            elseif n.role == ROLE_CLIENT or n.role == 0 then
                if not (n.pub_key_hex and contacts_svc.is_contact(n.pub_key_hex)) then
                    groups.others[#groups.others + 1] = n
                end
            end
        end
    end

    local function by_recency(a, b)
        return (a.age_seconds or math.huge) < (b.age_seconds or math.huge)
    end
    table.sort(groups.repeaters, by_recency)
    table.sort(groups.rooms,     by_recency)
    table.sort(groups.others,    by_recency)
    return groups
end

-- Cheap fingerprint of the visible set. Includes role, pubkey, name,
-- and a coarse age bucket so a row's "x min ago" updating once per
-- minute triggers a rebuild, but a 1 Hz poll while the age is steady
-- doesn't. Same trick as contacts.lua's Nearby fingerprint.
local function fingerprint(groups)
    local parts = {}
    for _, g in ipairs({ "repeaters", "rooms", "others" }) do
        parts[#parts + 1] = g .. "#" .. tostring(#groups[g])
        for _, n in ipairs(groups[g]) do
            local age_bucket = math.floor((n.age_seconds or 0) / 60)
            parts[#parts + 1] = (n.pub_key_hex or n.name or ""):sub(1, 12)
                .. "@" .. tostring(age_bucket)
        end
    end
    return table.concat(parts, "|")
end

-- Info-pane sub-screen for a single node. Shows the bits of the
-- ADVERT we kept around plus a per-role action set. Pulls the
-- live record from get_nodes() inside build() so a fresh ADVERT
-- updates the rssi / age in-place.
local function open_info(node)
    local Info = { title = node.name and ascii_safe(node.name) or "Node" }

    function Info:build(state)
        -- Refresh from the live node table by pub_key_hex so the
        -- screen always shows current data when re-rendered.
        local fresh = node
        if node.pub_key_hex then
            for _, n in ipairs(ez.mesh.get_nodes() or {}) do
                if n.pub_key_hex == node.pub_key_hex then
                    fresh = n
                    break
                end
            end
        end

        local items = {}
        local title = fresh.name and ascii_safe(fresh.name) or "Node"
        if title == "" then title = "(unnamed)" end
        items[#items + 1] = ui.title_bar(title, { back = true })

        local lines = {}
        local function add_field(label, value)
            if value == nil or value == "" then return end
            lines[#lines + 1] = ui.section_label(label)
            lines[#lines + 1] = ui.padding({ 2, 8, 4, 8 },
                ui.text_widget(value, { font = "mono", color = "TEXT", wrap = true }))
        end

        -- Role label drives the "what to do with this" actions
        -- further down, so format it explicitly for the user.
        local role_label = "Unknown"
        if fresh.role == ROLE_CLIENT      then role_label = "Chat client"
        elseif fresh.role == ROLE_REPEATER then role_label = "Repeater"
        elseif fresh.role == ROLE_ROUTER   then role_label = "Room server"
        end
        add_field("Role", role_label)

        if fresh.pub_key_hex then
            local short = fresh.pub_key_hex:sub(1, 16) .. "..."
            add_field("Pubkey", short)
        end
        add_field("Last seen",
            (fresh.age_seconds and (format_age(fresh.age_seconds) .. " ago")) or nil)
        if fresh.hops then add_field("Distance", format_hops(fresh.hops)) end
        if type(fresh.rssi) == "number" and fresh.rssi < 0 then
            add_field("Signal",
                string.format("%d dBm  (SNR %.1f)",
                    math.floor(fresh.rssi), fresh.snr or 0))
        end
        if fresh.has_location then
            add_field("Location",
                string.format("%.4f, %.4f", fresh.lat or 0, fresh.lon or 0))
        end

        -- Per-role actions. Disabled actions are still surfaced so
        -- the user understands the per-role contract -- e.g. the
        -- "Join channel" entry on a repeater shows up greyed-out,
        -- explaining why we can't act on it.
        if fresh.role == ROLE_CLIENT then
            local pkh = fresh.pub_key_hex
            local already = pkh and contacts_svc.is_contact(pkh)
            lines[#lines + 1] = ui.list_item({
                title = already and "Already in contacts" or "Add as contact",
                subtitle = already and "Open the Contacts app to manage"
                                   or "Save this node to your contacts list",
                icon = "ppl",
                disabled = (not pkh) or already,
                on_press = function()
                    if pkh and not already then
                        contacts_svc.add(pkh, ascii_safe(fresh.name or "Unknown"), "")
                        self:set_state({})
                    end
                end,
            })
        elseif fresh.role == ROLE_ROUTER then
            local nm = ascii_safe(fresh.name or "")
            lines[#lines + 1] = ui.list_item({
                title = "Join channel...",
                subtitle = "Open the join form with a password prompt",
                icon = "tower",
                disabled = (nm == ""),
                on_press = function()
                    if nm == "" then return end
                    -- Prefill the channel-add form with the room
                    -- server's advertised name -- the user supplies
                    -- the password (room servers do NOT broadcast
                    -- their channel password; only the operator
                    -- can share it out-of-band).
                    local ChannelAdd = require("screens.chat.channel_add")
                    screen_mod.push(screen_mod.create(ChannelAdd, {
                        name = nm,
                        password = "",
                    }))
                end,
            })
        end

        items[#items + 1] = ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, lines))
        items[#items + 1] = ui.hint_bar({ { "enter", "choose" }, { "back", "back" } })
        return ui.vbox({ gap = 0, bg = "BG" }, items)
    end

    function Info:handle_key(key)
        if key.special == "BACKSPACE" or key.special == "ESCAPE" then
            return "pop"
        end
        return nil
    end

    return Info
end

local function open_info_for(node)
    local Info = open_info(node)
    screen_mod.push(screen_mod.create(Info, {}))
end

-- Node row per the Network board: 3-char node-id tile, name over a mono
-- "33s | -26 dBm" line, hop squares and the hop word on the right.
-- Two-line row height (34 px, 46 px in Large text).
node_mod.register("net_node_row", {
    focusable = true,
    measure = function(n, max_w)
        return max_w, theme.M.ROW2_H
    end,
    draw = function(n, d, x, y, w, h)
        if n._focused then dl.focus_box(d, x, y, w, h, 2) end
        local tw = dl.node_tile(d, x + 8, y + (h - theme.M.TILE - 2) // 2, n.id)
        local lx = x + 8 + tw + 8

        -- Right side: hop word, then the three hop squares before it.
        dl.font("mono")
        local fh = theme.font_height()
        local hw = theme.text_width(n.hop_word)
        local rx = x + w - 8 - hw
        d.draw_text(rx, y + (h - fh) // 2, n.hop_word, dl.c("MUTED"))
        rx = rx - 8 - 16
        dl.hops(d, rx, y + h // 2 - 2, n.hops)
        local avail = rx - 8 - lx

        dl.font("body")
        local bfh = theme.font_height()
        local ty = y + (h - bfh - fh - 2) // 2
        local title = n.name
        if theme.text_width(title) > avail then
            title = require("ezui.text").truncate(title, avail)
        end
        d.draw_text(lx, ty, title, dl.c("TEXT"))
        dl.font("mono")
        local sub = dl.mono_text(n.sub)
        while #sub > 0 and theme.text_width(sub) > avail do sub = sub:sub(1, -2) end
        d.draw_text(lx, ty + bfh + 2, sub, dl.c("MUTED"))
    end,
    on_activate = function(n)
        if n.on_press then n.on_press() end
        return "handled"
    end,
})

local DOT = " \u{00B7} "

-- One section: accent mono label with its count, then the node rows or
-- a muted "None heard yet" line.
local function section(items, label, nodes_in_section)
    items[#items + 1] = ui.section_label(label, { count = #nodes_in_section })
    if #nodes_in_section == 0 then
        items[#items + 1] = ui.padding({ 4, 8, 6, 8 },
            ui.text_widget("None heard yet", { font = "ark10", color = "MUTED" }))
        return
    end

    for _, n in ipairs(nodes_in_section) do
        local name = ascii_safe(n.name or "")
        if name == "" then name = "(unnamed)" end
        local sub = format_age(n.age_seconds or 0)
        if type(n.rssi) == "number" and n.rssi < 0 then
            sub = sub .. DOT .. "\u{2212}" .. tostring(math.floor(-n.rssi)) .. " dBm"
        else
            sub = sub .. DOT .. ((n.hops or 0) <= 0 and "direct" or format_hops(n.hops))
        end
        local id = (n.pub_key_hex or name):sub(1, 3)
        items[#items + 1] = {
            type = "net_node_row",
            id = id, name = name, sub = sub,
            hops = math.min(3, math.max(0, n.hops or 0)),
            hop_word = (n.hops or 0) <= 0 and "direct" or format_hops(n.hops),
            on_press = function() open_info_for(n) end,
        }
    end
end

function Network:build(state)
    local groups = gather_grouped()
    local list_items = {}
    section(list_items, "Repeaters",     groups.repeaters)
    section(list_items, "Room servers",  groups.rooms)
    section(list_items, "Other clients", groups.others)

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.scroll({ grow = 1, scroll_offset = state.scroll or 0 },
            ui.vbox({ gap = 0 }, list_items)),
        ui.hint_bar({ { "enter", "details" }, { "P", "advert" }, { "back", "back" } }),
    })
end

function Network:on_enter()
    self._last_refresh = 0
    self._fp = nil
    -- contacts/changed re-renders because we filter contacts out of
    -- the "Other clients" group; an add inside the info pane should
    -- be reflected in the list when the user backs out.
    self._sub = ez.bus.subscribe("contacts/changed", function()
        self:set_state({})
    end)
end

function Network:on_leave()
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
end

function Network:on_exit() self:on_leave() end

-- Poll get_nodes() at ~1 Hz and rebuild only when the visible set
-- (or any row's coarse age bucket) actually changes. Mesh has no
-- "nodes changed" bus event, so this is the cheapest way to surface
-- new arrivals without spamming rebuilds at every frame.
function Network:update()
    local now = ez.system.millis()
    if now - (self._last_refresh or 0) < 1000 then return end
    self._last_refresh = now
    local fp = fingerprint(gather_grouped())
    if fp ~= self._fp then
        self._fp = fp
        self:set_state({})
    end
end

function Network:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    -- P sends our own ADVERT now so nearby nodes (and their replies)
    -- refresh this list without waiting for the announce interval.
    if (key.character == "p" or key.character == "P") and not key.alt then
        self:send_advert()
        return "handled"
    end
    return nil
end

--- Send our own ADVERT now. A held key repeats about every 60 ms and
--- each ADVERT floods the whole mesh, so at most one manual advert
--- goes out per 15 s.
function Network:send_advert()
    local now = ez.system.millis()
    if last_manual_advert and now - last_manual_advert < 15000 then return end
    if ez.mesh.is_initialized() and ez.mesh.send_announce then
        last_manual_advert = now
        ez.mesh.send_announce()
    end
end

-- Actions sheet (Alt+M or the top bar "more" icon). Lists every
-- letter shortcut so trackball and touch users can reach it too.
function Network:menu()
    return {
        { title = "Send advert now", key = "p",
          on_press = function() self:send_advert() end },
    }
end

return Network
