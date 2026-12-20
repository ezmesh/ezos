-- Contacts service
-- Manages contact list with persistence.

local contacts = {}

local PREF_KEY = "contacts_v1"
local MAX_CONTACTS = 64

-- State
local store = {}       -- { [pub_key_hex] = { name, pub_key_hex, path_hash, notes, added_at } }
local initialized = false
local committed = {}
local active_bank

local function snapshot()
    local result = {}
    for key, c in pairs(store) do
        result[key] = {}
        for k, v in pairs(c) do result[key][k] = v end
    end
    return result
end

local function escape(value)
    return (value:gsub("[%%|;%z]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function unescape(value)
    return (value:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- Compute path_hash from pub_key_hex (first byte of the public key)
local function hash_from_hex(hex)
    if not hex or #hex < 2 then return 0 end
    return tonumber(hex:sub(1, 2), 16) or 0
end

-- Persistence format. Record layout:
--   hex|name|notes|ack|known
-- `known` (0/1) tracks whether the contact has proven they hold our
-- pubkey — either via an ACK to a DM we sent or via a decrypted DM they
-- sent us. Before that's established, dm.send auto-injects an ADVERT so
-- the receiver learns our pubkey and can decrypt on first try.
-- Older saves have only four fields; load_saved() handles both shapes.
local function save()
    local parts = {}
    for _, c in pairs(store) do
        local name = escape(c.name or "")
        local notes = escape(c.notes or "")
        local ack = c.ack_enabled and "1" or "0"
        local known = c.known_by and "1" or "0"
        parts[#parts + 1] = c.pub_key_hex
            .. "|" .. name .. "|" .. notes
            .. "|" .. ack .. "|" .. known
    end
    -- Write the inactive bank first; only the pointer publishes the snapshot.
    -- Each chunk stays below the NVS string limit, including its terminator.
    local raw = "2;" .. table.concat(parts, ";")
    local bank = active_bank == "a" and "b" or "a"
    local count = math.max(1, math.ceil(#raw / 3000))
    local function failed()
        store = committed
        committed = snapshot()
        ez.log("[Contacts] Save failed")
        local ok, notifications = pcall(require, "services.notifications")
        if ok then notifications.post({title = "Contacts save failed", source = "system"}) end
        return false
    end
    for i = 1, count do
        if not ez.storage.set_pref("ct2_" .. bank .. i,
            raw:sub((i - 1) * 3000 + 1, i * 3000)) then return failed() end
    end
    if not ez.storage.set_pref("contacts_v2", bank .. ":" .. count) then
        return failed()
    end
    -- The new snapshot is live; drop the previous bank and the v1 string
    -- so steady-state NVS use is one copy (the partition is only 20 KiB).
    local stale = active_bank
    active_bank = bank
    committed = snapshot()
    if stale then
        local i = 1
        while ez.storage.get_pref("ct2_" .. stale .. i, "") ~= "" do
            ez.storage.remove_pref("ct2_" .. stale .. i)
            i = i + 1
        end
    end
    -- Stale chunks of the new bank beyond `count` (left by a larger save)
    local i = count + 1
    while ez.storage.get_pref("ct2_" .. bank .. i, "") ~= "" do
        ez.storage.remove_pref("ct2_" .. bank .. i)
        i = i + 1
    end
    if ez.storage.get_pref(PREF_KEY, "") ~= "" then ez.storage.remove_pref(PREF_KEY) end
    return true
end

local function load_saved()
    local raw = ez.storage.get_pref(PREF_KEY, "")
    local marker = ez.storage.get_pref("contacts_v2", "")
    local bank, count = marker:match("^([ab]):(%d+)$")
    if bank then
        active_bank = bank
        local chunks = {}
        for i = 1, tonumber(count) do
            chunks[i] = ez.storage.get_pref("ct2_" .. bank .. i, "")
        end
        raw = table.concat(chunks)
    end
    if raw == "" then return end
    for entry in raw:gmatch("[^;]+") do
        -- Tolerate both the 4-field (legacy) and 5-field layouts so
        -- users don't lose their contact list on upgrade.
        local hex, name, notes, ack_str, known_str = entry:match(
            "^([^|]+)|([^|]*)|([^|]*)|([^|]*)|?(.-)$")
        if hex and #hex == 64 then
            store[hex] = {
                pub_key_hex = hex,
                name = bank and unescape(name) or name or hex:sub(1, 8),
                path_hash = hash_from_hex(hex),
                notes = bank and unescape(notes) or notes or "",
                ack_enabled = ack_str == "1" or nil,
                known_by = known_str == "1" or nil,
                added_at = 0,
            }
        end
    end
end

-- =========================================================================
-- Public API
-- =========================================================================

--- Load contacts and subscribe to signature-verified node discoveries for name updates. Called once at boot.
--- @function init()
function contacts.init()
    if initialized then return end
    initialized = true
    load_saved()
    committed = snapshot()

    -- Sync contact names when a node re-advertises with a different name.
    -- Only signature-verified ADVERTs may rename a contact: an unsigned
    -- ADVERT can carry any pubkey and name.
    ez.bus.subscribe("mesh/node_discovered", function(_topic, node)
        if not node or node.sig_valid ~= true then return end
        if not node.pub_key_hex or not node.name then return end
        local c = store[node.pub_key_hex]
        if c and c.name ~= node.name then
            c.name = node.name
            if not save() then return end
            ez.bus.post("contacts/changed", node.pub_key_hex)
        end
    end)

    ez.log("[Contacts] Loaded " .. contacts.count() .. " contact(s)")
end

--- Add or update a contact by hexadecimal public key, name and optional notes. Maximum 64 contacts; return boolean success.
--- @function add(pub_key_hex, name, notes)
function contacts.add(pub_key_hex, name, notes)
    if not pub_key_hex or #pub_key_hex ~= 64 then return false end
    if contacts.count() >= MAX_CONTACTS and not store[pub_key_hex] then
        return false
    end

    store[pub_key_hex] = {
        pub_key_hex = pub_key_hex,
        name = name or pub_key_hex:sub(1, 8),
        path_hash = hash_from_hex(pub_key_hex),
        notes = notes or "",
        ack_enabled = nil,
        added_at = ez.system.get_time_unix() or 0,
    }
    if not save() then return false end
    ez.bus.post("contacts/changed", pub_key_hex)
    return true
end

--- Remove the matching contact and persist the list; return boolean success.
--- @function remove(pub_key_hex)
function contacts.remove(pub_key_hex)
    if not store[pub_key_hex] then return false end
    store[pub_key_hex] = nil
    if not save() then return false end
    ez.bus.post("contacts/changed", pub_key_hex)
    return true
end

--- Update name/notes/ack_enabled fields on an existing contact and persist; return boolean success.
--- @function update(pub_key_hex, fields)
function contacts.update(pub_key_hex, fields)
    local c = store[pub_key_hex]
    if not c then return false end
    if fields.name then c.name = fields.name end
    if fields.notes then c.notes = fields.notes end
    if fields.ack_enabled ~= nil then c.ack_enabled = fields.ack_enabled end
    if not save() then return false end
    ez.bus.post("contacts/changed", pub_key_hex)
    return true
end

--- Persist whether outgoing DMs to this contact should wait/retry for delivery ACKs; return boolean success.
--- @function set_ack_enabled(pub_key_hex, enabled)
function contacts.set_ack_enabled(pub_key_hex, enabled)
    local c = store[pub_key_hex]
    if not c then return false end
    if c.ack_enabled == enabled then return true end
    c.ack_enabled = enabled
    if not save() then return false end
    return true
end

--- Return the delivery-ACK policy (nil when absent or unconfigured; false disables outgoing ACK retries).
--- @function is_ack_enabled(pub_key_hex)
function contacts.is_ack_enabled(pub_key_hex)
    local c = store[pub_key_hex]
    if not c then return nil end
    return c.ack_enabled
end

--- Mark whether the peer has proven they hold our pubkey. `true` is set
--- when we get proof (ACK or decrypted DM); `false` is used to reset the
--- state when delivery seems to have failed, so the next dm.send will
--- re-send an ADVERT alongside the message. Returns true if the value
--- actually changed — used by callers to gate a persist-and-notify.
--- @function set_known_by(pub_key_hex, known)
function contacts.set_known_by(pub_key_hex, known)
    local c = store[pub_key_hex]
    if not c then return false end
    local current = c.known_by and true or false
    local next_val = known and true or false
    if current == next_val then return false end
    c.known_by = next_val
    if not save() then return false end
    return true
end

--- Return whether the peer has demonstrated it knows our public key, or nil if not a contact.
--- @function is_known_by(pub_key_hex)
function contacts.is_known_by(pub_key_hex)
    local c = store[pub_key_hex]
    if not c then return nil end
    return c.known_by and true or false
end

--- Return the live contact record for pub_key_hex or nil.
--- @function get(pub_key_hex)
function contacts.get(pub_key_hex)
    return store[pub_key_hex]
end

--- Return whether pub_key_hex is in the saved contact list.
--- @function is_contact(pub_key_hex)
function contacts.is_contact(pub_key_hex)
    return store[pub_key_hex] ~= nil
end

--- Return an array of contacts whose public key starts with numeric path_hash.
--- @function find_by_hash(path_hash)
function contacts.find_by_hash(path_hash)
    local results = {}
    for _, c in pairs(store) do
        if c.path_hash == path_hash then
            results[#results + 1] = c
        end
    end
    return results
end

--- Return contacts as an array sorted by name (Lua string ordering).
--- @function get_all()
function contacts.get_all()
    local list = {}
    for _, c in pairs(store) do
        list[#list + 1] = c
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    return list
end

--- Return the number of saved contacts.
--- @function count()
function contacts.count()
    local n = 0
    for _ in pairs(store) do n = n + 1 end
    return n
end


--- @pref contacts_v2
--- Active bank and chunk count; commit pointer for escaped contact records.

--- @pref ct2_<bank><n>
--- 3000-byte staged contact chunks; bank a/b and one-based chunk number.

--- @pref contacts_v1
--- Legacy read-only migration source; removed after successful v2 save.

--- @bus contacts/changed
--- A contact was added, removed, edited or renamed after verified discovery.
--- @payload Public-key hex string

return contacts
