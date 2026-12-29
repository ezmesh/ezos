-- Replay guard for inbound TXT_MSG direct messages (issue #188).
--
-- DMs use AES-128-ECB with no nonce, so a captured packet decrypts to
-- the same plaintext every time it is retransmitted. This module decides
-- whether a decrypted message is new, a duplicate (sender retry or
-- replay), or stale (older than anything we can still tell apart).
--
-- Message identity: the sender's 4-byte timestamp, the message type
-- (flags >> 2) and the text up to the first NUL. Stock MeshCore retries
-- reuse the timestamp but change the attempt number in the low two flag
-- bits and in an optional byte after the NUL, so both are left out of
-- the identity: a retry is a duplicate, gets ACKed and is not shown.
--
-- Per peer we keep:
--   floor -- every message with timestamp <= floor is rejected
--   ring  -- up to RING_SIZE recent (timestamp, id) pairs above floor
-- A message above floor that is not in the ring is new. When the ring
-- overflows, the entry with the lowest timestamp is evicted and floor
-- rises to its timestamp, so evicted messages stay rejected. Messages
-- arriving out of order are accepted as long as they are above floor.
--
-- Clock regression: if the peer's clock is reset, its new timestamps
-- fall below floor. We accept such a message only when the peer's
-- newest signed ADVERT also carries a timestamp below floor (its clock
-- really went back) and the message is no more than REBASE_SLACK_S
-- older than that ADVERT. floor is then lowered just under the message
-- and normal ordering resumes from the new clock.
--
-- The ADVERT timestamp only counts when the node entry is signature
-- verified; the firmware node table also refuses older signed ADVERTs
-- for a known key, so a recorded ADVERT cannot lower it.
--
-- Persistence: a text file on LittleFS, one line per peer:
--   <pubkey prefix:16 hex> <floor:8 hex> [<ts:8 hex><id:8 hex> ...]
-- Saved contacts are always kept. Other peers share MAX_STRANGERS lines
-- (least recently updated dropped), so messages from many throwaway keys
-- cannot push a contact's state out. Roughly 160 bytes per line.
-- Written on every change so a replay right after a reboot is still
-- caught. The write takes tens to hundreds of milliseconds, so the DM
-- receive path asks check() to leave it out and calls flush() once the
-- ACK is on its way.

local M = {}

M.RING_SIZE = 8
M.MAX_PEERS = 64        -- contacts cap (services.contacts MAX_CONTACTS)
M.MAX_STRANGERS = 32
M.REBASE_SLACK_S = 3600
M.SAVE_PATH = "/fs/dm_replay.txt"

local peers = {}   -- [prefix] = { floor = n, ring = { {ts=, id=} }, seq = n }
local seq = 0
local loaded = false
local dirty = false   -- state changed since the last save (deferred check)

local function prefix(pub_key_hex)
    return (pub_key_hex or ""):sub(1, 16):upper()
end

--- 4-byte message id (8 hex chars) over timestamp, type and text.
--- @function message_id(plaintext)
function M.message_id(plaintext)
    local ts4 = plaintext:sub(1, 4)
    local msg_type = (plaintext:byte(5) or 0) >> 2
    local text = plaintext:sub(6)
    local nul = text:find("\0", 1, true)
    if nul then text = text:sub(1, nul - 1) end
    local d = ez.crypto.sha256(ts4 .. string.char(msg_type) .. text)
    return string.format("%02X%02X%02X%02X", d:byte(1, 4))
end

-- Set of 16-hex pubkey prefixes of saved contacts.
local function contact_prefixes()
    local set = {}
    local ok, contacts = pcall(require, "services.contacts")
    if ok and contacts and contacts.get_all then
        for _, c in ipairs(contacts.get_all() or {}) do
            if c.pub_key_hex then set[prefix(c.pub_key_hex)] = true end
        end
    end
    return set
end

local function save()
    local list = {}
    for p, st in pairs(peers) do list[#list + 1] = { p = p, st = st } end
    table.sort(list, function(a, b) return a.st.seq > b.st.seq end)
    local is_contact = contact_prefixes()
    local lines = {}
    local kept_contacts, kept_strangers = 0, 0
    for _, item in ipairs(list) do
        local keep
        if is_contact[item.p] then
            keep = kept_contacts < M.MAX_PEERS
            if keep then kept_contacts = kept_contacts + 1 end
        else
            keep = kept_strangers < M.MAX_STRANGERS
            if keep then kept_strangers = kept_strangers + 1 end
        end
        if keep then
            local st = item.st
            local parts = { item.p, string.format("%08X", st.floor) }
            for _, e in ipairs(st.ring) do
                parts[#parts + 1] = string.format("%08X", e.ts) .. e.id
            end
            lines[#lines + 1] = table.concat(parts, " ")
        else
            peers[item.p] = nil
        end
    end
    dirty = false
    require("util.atomic_file").write(M.SAVE_PATH, table.concat(lines, "\n"))
end

--- Write state recorded by a deferred check(). No-op when nothing changed.
--- @function flush()
function M.flush()
    if dirty then save() end
end

--- Restore the bounded replay cache from /fs/dm_replay.txt. Called at service startup.
--- @function load()
function M.load()
    loaded = true
    peers, seq = {}, 0
    local data = require("util.atomic_file").read(M.SAVE_PATH)
    if not data then return end
    local n = 0
    for line in data:gmatch("[^\n]+") do
        local fields = {}
        for f in line:gmatch("%S+") do fields[#fields + 1] = f end
        local floor = fields[2] and tonumber(fields[2], 16)
        if #(fields[1] or "") == 16 and floor then
            local ring = {}
            for i = 3, #fields do
                local f = fields[i]
                local ts = #f == 16 and tonumber(f:sub(1, 8), 16)
                if ts then ring[#ring + 1] = { ts = ts, id = f:sub(9, 16):upper() } end
            end
            n = n + 1
            -- File order is newest first; preserve it as recency.
            peers[fields[1]:upper()] = { floor = floor, ring = ring, seq = -n }
        end
    end
end

local function newest_advert_ts(pub_key_hex)
    if not (ez.mesh and ez.mesh.get_nodes) then return nil end
    local want = pub_key_hex:upper()
    for _, node in ipairs(ez.mesh.get_nodes() or {}) do
        if node.pub_key_hex and node.pub_key_hex:upper() == want then
            if node.sig_valid ~= true then return nil end
            return node.advert_timestamp
        end
    end
    return nil
end

--- Classify a decrypted inner plaintext from `pub_key_hex`.
--- Returns "new" (show and ACK), "dup" (ACK only) or "stale" (drop).
--- "new" is recorded and persisted before returning; with `defer_save`
--- it is only recorded, and the caller must call flush() soon after.
--- @function check(pub_key_hex, plaintext, defer_save)
function M.check(pub_key_hex, plaintext, defer_save)
    if not loaded then M.load() end
    local b1, b2, b3, b4 = plaintext:byte(1, 4)
    local ts = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
    local id = M.message_id(plaintext)
    local p = prefix(pub_key_hex)
    local st = peers[p]
    if not st then
        st = { floor = 0, ring = {}, seq = 0 }
        peers[p] = st
    end

    for _, e in ipairs(st.ring) do
        if e.id == id and e.ts == ts then return "dup" end
    end

    if ts <= st.floor and st.floor > 0 then
        local adv = newest_advert_ts(pub_key_hex)
        if adv and adv > 0 and adv < st.floor and ts + M.REBASE_SLACK_S >= adv then
            ez.log(string.format("[DM] Peer %s clock went back; rebasing replay floor",
                p:sub(1, 8)))
            st.floor = ts - 1
            -- Ring entries from the old clock would block nothing useful
            -- and would evict new-clock entries first; drop them.
            st.ring = {}
        else
            return "stale"
        end
    end

    st.ring[#st.ring + 1] = { ts = ts, id = id }
    while #st.ring > M.RING_SIZE do
        local lo = 1
        for i = 2, #st.ring do
            if st.ring[i].ts < st.ring[lo].ts then lo = i end
        end
        if st.ring[lo].ts > st.floor then st.floor = st.ring[lo].ts end
        table.remove(st.ring, lo)
    end
    seq = seq + 1
    st.seq = seq
    if defer_save then dirty = true else save() end
    return "new"
end

-- Test hook: forget in-memory state (simulates a reboot).
function M._reset()
    peers, seq, loaded, dirty = {}, 0, false, false
end

return M
