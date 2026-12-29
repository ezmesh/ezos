-- Relay spam filter, T-Deck side. The filter itself is C++
-- (src/mesh/spam_filter.h, ez.mesh.spam_*) and only gates packets the
-- charging repeater would repeat; it never hides messages addressed to
-- us. This module persists its settings and lists to /fs/spam.bin and
-- keeps the trusted set equal to the contact list minus blocked contacts.
--
-- Channel rules (sender name and text, ez.mesh.spam_rules) are the
-- exception: they also hide received channel messages. services.channels
-- calls check_channel() on every decrypted GRP_TXT; a match is dropped
-- before storage and notification (counted), or kept but marked
-- `blocked` while the "show blocked" pref (spam_show_blk) is on. The
-- joined channel keys are handed to C++ so the charging repeater does not
-- relay matching messages either. DMs are never checked.

local M = {}

M.SAVE_PATH = "/fs/spam.bin"

local function save()
    local ok = require("util.atomic_file").write(M.SAVE_PATH, ez.mesh.spam_export())
    if not ok then
        require("services.notifications").post({ title = "Spam filter not saved", source = "system" })
    end
    return ok and true or false
end

--- Push every contact's hash into the trusted set, except blocked contacts.
--- @function refresh_trusted()
function M.refresh_trusted()
    local blocked = {}
    for _, e in ipairs(ez.mesh.spam_list()) do
        if e.kind == "block" then blocked[e.key] = true end
    end
    local keys = {}
    local ok, contacts = pcall(require, "services.contacts")
    if ok then
        for _, c in ipairs(contacts.get_all()) do
            if not blocked[c.pub_key_hex] then keys[#keys + 1] = c.pub_key_hex end
        end
    end
    return ez.mesh.spam_set_trusted(keys)
end

--- Hand every joined channel's key to the relay filter so it can read
--- channel senders and bodies. Returns the number of keys stored.
--- @function push_chan_keys()
function M.push_chan_keys()
    local ok, channels = pcall(require, "services.channels")
    if not ok then return 0 end
    local keys = {}
    for _, c in ipairs(channels.get_list()) do
        local info = channels.get_info(c.name)
        if info and info.key and info.hash then
            keys[#keys + 1] = { hash = info.hash, key = info.key }
        end
    end
    return ez.mesh.spam_set_chan_keys(keys)
end

--- Load saved settings and subscribe to contact changes. Called from boot.
--- @function init()
function M.init()
    local data = require("util.atomic_file").read(M.SAVE_PATH)
    if data and #data > 0 and not ez.mesh.spam_import(data) then
        ez.log("[spam] saved settings unreadable, using defaults")
    end
    M.refresh_trusted()
    M.push_chan_keys()
    ez.bus.subscribe("contacts/changed", function() M.refresh_trusted() end)
    ez.bus.subscribe("channel/list_changed", function() M.push_chan_keys() end)
end

-- ---------------------------------------------------------------------
-- Channel rules

M.SHOW_PREF = "spam_show_blk"
M.blocked = 0       -- channel messages matched since boot
M.recent = {}       -- last few matches, newest last: { channel, sender, text, rule, kind }
local RECENT_MAX = 10

--- Rules of one kind ("name" / "text").
--- @function rules(kind)
function M.rules(kind) return ez.mesh.spam_rules(kind) end

--- Add a channel rule and save. Returns true, or nil and an error.
--- @function add_rule(kind, rule)
function M.add_rule(kind, rule)
    local ok, err = ez.mesh.spam_rule_add(kind, rule)
    if not ok then return nil, err end
    if not save() then return nil, "not saved" end
    return true
end

--- Remove a channel rule and save.
--- @function remove_rule(kind, rule)
function M.remove_rule(kind, rule)
    local ok = ez.mesh.spam_rule_remove(kind, rule)
    if ok then save() end
    return ok
end

--- True while matched channel messages are kept (marked) instead of dropped.
--- @function show_blocked()
function M.show_blocked() return ez.storage.get_pref(M.SHOW_PREF, "0") == "1" end

--- @function set_show_blocked(on)
function M.set_show_blocked(on) ez.storage.set_pref(M.SHOW_PREF, on and "1" or "0") end

--- Check one received channel message. Counts and returns the matching
--- rule and its kind, or nil. `senders` is a list of names to try (the
--- outer sender and, for a room-server relay, the inner one).
--- @function check_channel(channel, senders, text)
function M.check_channel(channel, senders, text)
    if not ez.mesh.spam_chan_match then return nil end
    local rule, kind
    for _, s in ipairs(senders) do
        rule, kind = ez.mesh.spam_chan_match(s, nil)
        if rule then break end
    end
    if not rule then rule, kind = ez.mesh.spam_chan_match(nil, text) end
    if not rule then return nil end
    M.blocked = M.blocked + 1
    M.recent[#M.recent + 1] = { channel = channel, sender = senders[#senders], text = text,
        rule = rule, kind = kind }
    if #M.recent > RECENT_MAX then table.remove(M.recent, 1) end
    return rule, kind
end

--- Name rule suggestions for a sender: the exact name and, when the
--- trimmed name ends in digits, "<prefix>#". Each is { rule, label }.
--- @function name_suggestions(sender)
function M.name_suggestions(sender)
    local name = (sender or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local out = {}
    if name == "" or #name > 24 then return out end
    local prefix = name:match("^(.-)%d+$")
    if prefix and prefix ~= "" and not prefix:find("%s$") and #prefix < 24 then
        out[#out + 1] = { rule = prefix .. "#", label = prefix .. " + digits" }
    end
    out[#out + 1] = { rule = name, label = "Exactly " .. name }
    return out
end

--- A starting phrase for a text rule from a message: printable ASCII
--- without quotes or *, trimmed, at most 32 characters.
--- @function text_suggestion(text)
function M.text_suggestion(text)
    local t = (text or ""):gsub("[^\32-\126]", ""):gsub("[\"*]", ""):gsub("^%s+", "")
    t = t:sub(1, 32):gsub("%s+$", "")
    return t
end

--- Current settings table (see ez.mesh.spam_config).
--- @function config()
function M.config() return ez.mesh.spam_config() end

--- Change settings and save. Returns the new settings, or nil and an error.
--- @function set(changes)
function M.set(changes)
    local ok, cfg = pcall(ez.mesh.spam_config, changes)
    if not ok then return nil, tostring(cfg) end
    save()
    return cfg
end

--- List kind ("block" / "allow") of a key, or nil.
--- @function kind_of(key_hex)
function M.kind_of(key_hex)
    for _, e in ipairs(ez.mesh.spam_list()) do
        if e.key == key_hex then return e.kind, e.expires end
    end
    return nil
end

--- Add a pubkey or path hash to the block or allow list for `hours` (0 = permanent).
--- @function add(key_hex, kind, hours)
function M.add(key_hex, kind, hours)
    local ok, err = ez.mesh.spam_add(key_hex:lower(), kind, hours or 0)
    if not ok then return nil, err end
    save()
    M.refresh_trusted()
    return true
end

--- Remove a key from whichever list holds it.
--- @function remove(key_hex)
function M.remove(key_hex)
    local ok = ez.mesh.spam_remove(key_hex:lower())
    if ok then
        save()
        M.refresh_trusted()
    end
    return ok
end

--- Copy every contact's full pubkey onto the allow list (stops when full). Returns the number added.
--- @function seed_allow_from_contacts()
function M.seed_allow_from_contacts()
    local n = 0
    for _, c in ipairs(require("services.contacts").get_all()) do
        if M.kind_of(c.pub_key_hex) ~= "block" and M.kind_of(c.pub_key_hex) ~= "allow" then
            if not ez.mesh.spam_add(c.pub_key_hex, "allow", 0) then break end
            n = n + 1
        end
    end
    save()
    return n
end

--- Empty the block or allow list.
--- @function clear(kind)
function M.clear(kind)
    ez.mesh.spam_clear(kind)
    save()
    M.refresh_trusted()
end

--- Short ASCII summary of the counters for settings rows.
--- @function summary()
function M.summary()
    local s = ez.mesh.spam_stats()
    return string.format("%d checked, %d dropped (list %d, adverts %d, rate %d, bad %d, channel rules %d)",
        s.checked, s.dropped, s.blocked + s.not_allowed, s.advert_rate, s.source_rate, s.malformed,
        s.name or 0)
end

--- True when allow mode is on with an empty allow list and no contacts:
--- the repeater would then relay only unattributable traffic.
--- @function allow_list_empty_warning()
function M.allow_list_empty_warning()
    local s = ez.mesh.spam_stats()
    return ez.mesh.spam_config().mode == "allow" and s.allowed == 0
end

return M
