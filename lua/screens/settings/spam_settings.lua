-- Settings > Radio > Spam filter. Settings, list and counters of the
-- filter the charging repeater applies before repeating a packet
-- (services.spam_filter, ez.mesh.spam_*), plus the channel rules (sender
-- name / text) that also hide received channel messages. DMs are never
-- filtered.

local ui = require("ezui")
local svc = require("services.spam_filter")

local Spam = { title = "Spam filter" }

local MODES = { "off", "block", "allow" }
local MODE_LABELS = { "Off", "Block list", "Allow list" }
local CHANS = { "all", "none", "first_hop" }
local CHAN_LABELS = { "Relay all", "Relay none", "First relay allowed" }
local ADVERT = { 0, 2, 4, 8 }
local SRC = { 0, 10, 20, 40 }

local function index_of(list, v)
    for i, x in ipairs(list) do if x == v then return i end end
    return 1
end

-- Node name for a list key, from contacts or the node store.
local function name_for(key)
    if #key == 64 then
        local c = require("services.contacts").get(key)
        if c then return c.name end
        for _, n in ipairs(ez.mesh.get_nodes() or {}) do
            if n.pub_key_hex == key then return n.name or "?" end
        end
        return key:sub(1, 12) .. "..."
    end
    return "Path hash " .. key
end

function Spam.initial_state() return {} end

function Spam:build(state)
    local cfg = svc.config()
    local content = {}
    local function label(t)
        content[#content + 1] = ui.section(t)
    end
    local function note(t)
        content[#content + 1] = ui.setting_help(t)
    end
    local function dropdown(labels, idx, fn)
        content[#content + 1] = ui.setting_row(ui.dropdown(labels, {
            value = idx,
            on_change = function(i) fn(i); self:set_state({}) end,
        }))
    end

    label("Channel rules")
    note("Channel messages whose sender name or text matches a rule are " ..
        "dropped (and not repeated). DMs are never filtered. Add rules " ..
        "from a channel message (Enter on the bubble).")
    note(string.format("%d channel messages blocked since boot", svc.blocked))
    content[#content + 1] = ui.setting_row(ui.toggle("Show blocked messages", svc.show_blocked(), {
        on_change = function(v) svc.set_show_blocked(v); self:set_state({}) end,
    }))
    for _, kind in ipairs({ "name", "text" }) do
        for _, r in ipairs(svc.rules(kind)) do
            content[#content + 1] = ui.list_item({
                title = (kind == "name" and "Sender: " or "Text: ") .. r,
                subtitle = (kind == "name" and r:sub(-1) == "#" and "Name + digits" or
                    (kind == "name" and "Exact name" or "Contains")) .. " - Enter to remove",
                compact = true,
                on_press = function()
                    svc.remove_rule(kind, r)
                    state.msg = "Removed " .. r
                    self:set_state({})
                end,
            })
        end
    end
    for _, kind in ipairs({ "name", "text" }) do
        content[#content + 1] = ui.list_item({
            title = kind == "name" and "Add sender rule..." or "Add text rule...",
            subtitle = kind == "name" and "Name, or Prefix# for name + digits"
                or "Phrase; * = any, \"word\" = whole word",
            compact = true,
            on_press = function()
                require("ezui.dialog").prompt({
                    title = kind == "name" and "Block sender" or "Block text",
                    message = kind == "name" and "Name or Prefix#:" or "Phrase:",
                }, function(v)
                    v = (v or ""):gsub("^%s+", ""):gsub("%s+$", "")
                    if v == "" then return end
                    local ok, err = svc.add_rule(kind, v)
                    state.msg = ok and ("Added " .. v) or ("Not added: " .. tostring(err))
                    self:set_state({})
                end)
            end,
        })
    end
    if #svc.recent > 0 then
        label("Recently blocked")
        for i = #svc.recent, 1, -1 do
            local r = svc.recent[i]
            local ascii = function(x) return (tostring(x or "")):gsub("[^\32-\126]", "?") end
            content[#content + 1] = ui.list_item({
                title = ascii(r.sender) .. ": " .. ascii(r.text):sub(1, 40),
                subtitle = ascii(r.channel) .. " - rule " .. ascii(r.rule),
                compact = true, disabled = true,
            })
        end
    end

    label("Relay filter")
    note("Applies only while this device repeats (Settings > Power > Repeater). " ..
        "Messages to you are never filtered.")

    label("Mode")
    local ml = {}
    for i, l in ipairs(MODE_LABELS) do ml[i] = "Filter: " .. l end
    dropdown(ml, index_of(MODES, cfg.mode), function(i) svc.set({ mode = MODES[i] }) end)
    if cfg.mode == "allow" then
        local cl = {}
        for i, l in ipairs(CHAN_LABELS) do cl[i] = "Channels: " .. l end
        dropdown(cl, index_of(CHANS, cfg.chan), function(i) svc.set({ chan = CHANS[i] }) end)
        note("Allow list: relays adverts, DMs and requests from or to listed nodes " ..
            "and contacts. Channel messages hide their sender; First relay checks " ..
            "the first repeater instead.")
        if svc.allow_list_empty_warning() then
            content[#content + 1] = ui.setting_status(
                "Allow list is empty: only contacts are relayed.", "AMBER")
        end
        content[#content + 1] = ui.list_item({
            title = "Add all contacts",
            subtitle = "Copy contact keys to the allow list",
            on_press = function()
                state.msg = svc.seed_allow_from_contacts() .. " contacts added"
                self:set_state({})
            end,
        })
    elseif cfg.mode == "block" then
        note("Block list: drops adverts and messages from listed nodes, and " ..
            "floods a listed repeater relayed first. Contacts sharing a hash are kept.")
    end

    label("Rate limits")
    local al = {}
    for i, v in ipairs(ADVERT) do al[i] = "Adverts per node: " .. (v == 0 and "no limit" or (v .. ", then 1 per 10 min")) end
    dropdown(al, index_of(ADVERT, cfg.advert_burst), function(i)
        svc.set({ advert_burst = ADVERT[i], advert_refill_s = 600 })
    end)
    local sl = {}
    for i, v in ipairs(SRC) do sl[i] = "Per sender: " .. (v == 0 and "no limit" or (v .. "/min")) end
    dropdown(sl, index_of(SRC, cfg.src_burst), function(i)
        local v = SRC[i]
        svc.set({ src_burst = v, src_per_min = v > 0 and v or cfg.src_per_min })
    end)
    content[#content + 1] = ui.setting_row(ui.toggle("Drop malformed packets", cfg.malformed, {
        on_change = function(v) svc.set({ malformed = v }); self:set_state({}) end,
    }))

    label("Lists")
    local list = ez.mesh.spam_list()
    if #list == 0 then note("No blocked or allowed nodes. Add them from Contacts (Enter or Alt+M).") end
    local now = ez.system.get_time_unix and ez.system.get_time_unix() or 0
    for _, e in ipairs(list) do
        local sub = e.kind == "block" and "Blocked" or "Allowed"
        if e.expires > 0 then
            sub = sub .. (now > 0 and string.format(", %d h left", math.max(1, math.ceil((e.expires - now) / 3600))) or ", timed")
        end
        content[#content + 1] = ui.list_item({
            title = name_for(e.key),
            subtitle = sub .. " - Enter to remove",
            compact = true,
            on_press = function()
                svc.remove(e.key)
                state.msg = "Removed"
                self:set_state({})
            end,
        })
    end

    label("Counters")
    note(svc.summary())
    content[#content + 1] = ui.list_item({
        title = "Reset counters",
        compact = true,
        on_press = function() ez.mesh.spam_stats(true); self:set_state({}) end,
    })
    if state.msg then note(state.msg) end

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Spam filter", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Spam:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

--- Menu items to block / allow / unlist one node, for Alt+M menus.
--- Each item reports its result as a notification.
function Spam.node_actions(pub_hex, name)
    local function done(ok, err, what)
        require("services.notifications").post({
            title = ok and what or ("Relay filter: " .. tostring(err)), source = "system" })
    end
    local items = {}
    local kind = svc.kind_of(pub_hex)
    local mode = svc.config().mode
    local inactive = function(k)
        return mode ~= k and " (filter mode is " .. mode .. ")" or ""
    end
    if kind then
        items[#items + 1] = { title = kind == "block" and "Unblock relays" or "Remove from allow list",
            on_press = function() done(svc.remove(pub_hex), "not listed", "Removed " .. name) end }
    else
        for _, h in ipairs({ 1, 24, 168, 0 }) do
            local label = h == 0 and "permanently" or (h == 168 and "7 days" or (h .. " h"))
            items[#items + 1] = { title = "Block relays " .. label,
                subtitle = "Stop repeating this node" .. inactive("block"),
                on_press = function()
                    local ok, err = svc.add(pub_hex, "block", h)
                    done(ok, err, "Blocked " .. name)
                end }
        end
        items[#items + 1] = { title = "Allow relays",
            subtitle = "Add to the allow list" .. inactive("allow"),
            on_press = function()
                local ok, err = svc.add(pub_hex, "allow", 0)
                done(ok, err, "Allowed " .. name)
            end }
    end
    return items
end

--- Push this screen.
function Spam.open()
    local scr = require("ezui.screen")
    scr.push(scr.create(Spam, Spam.initial_state()))
end

return Spam
