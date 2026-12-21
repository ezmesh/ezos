-- Bounded buffer for TXT_MSG ciphertexts whose sender was unknown when
-- they arrived, plus the plaintext check that gates retroactive delivery.
--
-- A stashed entry is only keyed by a 1-byte src_hash and carries a 2-byte
-- MAC, so a random ciphertext "verifies" against an unrelated pubkey about
-- once in 2^16 tries once the hash matches. To keep a wrong match from
-- showing up as a message from a newly added contact:
--   * the buffer is capped overall, per src_hash, and by age;
--   * each (entry, pubkey) pair is tried at most once, so repeated
--     contacts/changed or ADVERT events cannot re-roll the MAC check;
--   * the decrypted plaintext must look like a real MeshCore plain-text
--     message (txt_type 0, non-empty, valid UTF-8, no control bytes)
--     before it is promoted.
-- Pure Lua with an injected clock so it can be unit tested on the host.

local M = {}

M.MAX          = 32                    -- total stashed entries
M.MAX_PER_HASH = 8                     -- entries sharing one src_hash
M.TTL_MS       = 48 * 3600 * 1000      -- 48 hours

--- Create an empty buffer. Entries are keyed by a monotonic id so callers
--- can remove individual entries while iterating a snapshot of ids.
--- @function new()
function M.new()
    return { entries = {}, next_id = 1, count = 0 }
end

local function remove(buf, id)
    if buf.entries[id] then
        buf.entries[id] = nil
        buf.count = buf.count - 1
    end
end
M.remove = remove

--- Drop entries older than TTL_MS relative to now_ms.
--- @function prune(buf, now_ms)
function M.prune(buf, now_ms)
    for id, p in pairs(buf.entries) do
        if (now_ms - p.received_at_ms) > M.TTL_MS then remove(buf, id) end
    end
end

-- Remove the oldest entry, restricted to src_hash when given.
local function evict_oldest(buf, src_hash)
    local oldest_id, oldest_ts = nil, math.huge
    for id, p in pairs(buf.entries) do
        if (src_hash == nil or p.src_hash == src_hash)
                and p.received_at_ms < oldest_ts then
            oldest_id, oldest_ts = id, p.received_at_ms
        end
    end
    if oldest_id then remove(buf, oldest_id) end
end

--- Stash a ciphertext. Evicts the oldest entry for the same src_hash when
--- that hash is at MAX_PER_HASH (one noisy hash cannot flush everyone
--- else), then the oldest overall when the buffer is full. Returns the id.
--- @function stash(buf, src_hash, ciphertext, rssi, snr, now_ms)
function M.stash(buf, src_hash, ciphertext, rssi, snr, now_ms)
    M.prune(buf, now_ms)
    local same = 0
    for _, p in pairs(buf.entries) do
        if p.src_hash == src_hash then same = same + 1 end
    end
    if same >= M.MAX_PER_HASH then evict_oldest(buf, src_hash) end
    if buf.count >= M.MAX then evict_oldest(buf, nil) end
    local id = buf.next_id
    buf.next_id = id + 1
    buf.entries[id] = {
        src_hash       = src_hash,
        ciphertext     = ciphertext,
        rssi           = rssi,
        snr            = snr,
        received_at_ms = now_ms,
        tried          = {},
    }
    buf.count = buf.count + 1
    return id
end

--- Ids of live entries whose src_hash matches and that have not yet been
--- tried against pub_key_hex. Marks them as tried, so a later call with
--- the same pubkey returns nothing for them.
--- @function claim_candidates(buf, src_hash, pub_key_hex, now_ms)
function M.claim_candidates(buf, src_hash, pub_key_hex, now_ms)
    M.prune(buf, now_ms)
    local key = pub_key_hex:upper()
    local ids = {}
    for id, p in pairs(buf.entries) do
        if p.src_hash == src_hash and not p.tried[key] then
            p.tried[key] = true
            ids[#ids + 1] = id
        end
    end
    table.sort(ids)
    return ids
end

-- True when s is valid UTF-8 containing no C0 control bytes other than
-- tab / newline / carriage return, and no DEL.
local function is_clean_utf8(s)
    local i, n = 1, #s
    while i <= n do
        local c = s:byte(i)
        if c < 0x80 then
            if (c < 0x20 and c ~= 0x09 and c ~= 0x0A and c ~= 0x0D)
                    or c == 0x7F then
                return false
            end
            i = i + 1
        else
            local len
            if c >= 0xC2 and c <= 0xDF then len = 2
            elseif c >= 0xE0 and c <= 0xEF then len = 3
            elseif c >= 0xF0 and c <= 0xF4 then len = 4
            else return false end
            if i + len - 1 > n then return false end
            for k = i + 1, i + len - 1 do
                local b = s:byte(k)
                if b < 0x80 or b > 0xBF then return false end
            end
            i = i + len
        end
    end
    return true
end
M.is_clean_utf8 = is_clean_utf8

--- Parse and validate a decrypted (MAC-verified) TXT_MSG inner plaintext
--- for retroactive delivery. Text ends at the first NUL (AES padding, or
--- the "\0<attempt>" tail of stock retries with attempt >= 4).
--- Returns timestamp, flags, text and the ACK hash input (header + text)
--- on success, or nil plus a reason.
--- @function parse_plaintext(plaintext)
function M.parse_plaintext(plaintext)
    if type(plaintext) ~= "string" then return nil, "no plaintext" end
    local inner, err = require("services.dm_wire").parse_inner(plaintext)
    if not inner then return nil, err end
    -- Only plain text (txt_type 0) is delivered retroactively.
    if inner.txt_type ~= 0 then return nil, "unsupported txt_type" end
    if #inner.text == 0 then return nil, "too short" end
    if not is_clean_utf8(inner.text) then return nil, "not text" end
    return inner.timestamp, inner.flags, inner.text, inner.hashed
end

return M
