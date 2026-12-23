-- Relay spam filter, T-Deck side. The filter itself is C++
-- (src/mesh/spam_filter.h, ez.mesh.spam_*) and only gates packets the
-- charging repeater would repeat; it never hides messages addressed to
-- us. This module persists its settings and lists to /fs/spam.bin and
-- keeps the trusted set equal to the contact list minus blocked contacts.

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

--- Load saved settings and subscribe to contact changes. Called from boot.
--- @function init()
function M.init()
    local data = require("util.atomic_file").read(M.SAVE_PATH)
    if data and #data > 0 and not ez.mesh.spam_import(data) then
        ez.log("[spam] saved settings unreadable, using defaults")
    end
    M.refresh_trusted()
    ez.bus.subscribe("contacts/changed", function() M.refresh_trusted() end)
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
    return string.format("%d checked, %d dropped (list %d, adverts %d, rate %d, bad %d)",
        s.checked, s.dropped, s.blocked + s.not_allowed, s.advert_rate, s.source_rate, s.malformed)
end

--- True when allow mode is on with an empty allow list and no contacts:
--- the repeater would then relay only unattributable traffic.
--- @function allow_list_empty_warning()
function M.allow_list_empty_warning()
    local s = ez.mesh.spam_stats()
    return ez.mesh.spam_config().mode == "allow" and s.allowed == 0
end

return M
