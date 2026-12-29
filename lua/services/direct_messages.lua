-- Direct Messages service
-- Handles encrypted direct messaging over MeshCore.
--
-- MeshCore TXT_MSG over-the-air payload format:
--   [dest_hash:1][src_hash:1][MAC:2][ciphertext:N]
-- MAC: HMAC-SHA256 truncated to 2 bytes, keyed with 32-byte ECDH shared secret
-- Ciphertext: AES-128-ECB (key = first 16 bytes of shared secret)
-- Inner plaintext (after decryption, zero-padded to 16-byte boundary):
--   [timestamp:4 LE][flags:1][text:N]
--
-- ACK: On successful decryption, sends a flood ACK packet so the sender
-- knows the message was delivered. Sent messages track status:
-- "pending" → "delivered" (ACK received) or "failed" (max retries exhausted).

local contacts_svc = require("services.contacts")
local replay = require("services.dm_replay")

local dm = {}
local chat_ascii = require("util.chat_ascii")

-- Constants
-- Messages kept per conversation: FLASH_HISTORY on internal flash (and
-- in RAM without an SD card), SD_HISTORY on the SD archive and in RAM
-- while a card is mounted. See services/history_store.
local FLASH_HISTORY = 50
local SD_HISTORY = 500
local function max_history()
    if ez.storage.is_sd_available and ez.storage.is_sd_available() then
        return SD_HISTORY
    end
    return FLASH_HISTORY
end
local MAX_TEXT = 120
local HEADER_SIZE = 2   -- dest_hash(1) + src_hash(1)
local MAC_SIZE = 2
local PAYLOAD_TXT_MSG = 2
local PAYLOAD_ACK = 3
local PAYLOAD_RESPONSE = 1
local PAYLOAD_PATH = 8
local dm_wire = require("services.dm_wire")
local PAYLOAD_MULTIPART = dm_wire.PAYLOAD_MULTIPART

local ROUTE_FLOOD = 1
local ROUTE_DIRECT = 2

-- MeshCore ACK payload is a 4-byte truncated SHA-256 over the inner
-- plaintext (timestamp + flags + text, without the null terminator)
-- concatenated with the sender's 32-byte Ed25519 pubkey. Both sides
-- compute the same 4 bytes: the sender stashes it as expected_ack, the
-- receiver echoes it back as the full ACK payload. See BaseChatMesh.cpp
-- in ripplebiz/MeshCore for the reference construction.
local ACK_HASH_SIZE = 4

-- Compute the 4-byte ACK hash tag given the exact inner bytes used for
-- encryption and the sender's pubkey (32 raw bytes). The sender always
-- passes their OWN pubkey, so sender and receiver arrive at the same
-- value from the same plaintext.
local function compute_ack_hash(inner_plaintext, sender_pubkey_bytes)
    return ez.crypto.sha256(inner_plaintext .. sender_pubkey_bytes):sub(1, ACK_HASH_SIZE)
end
local MAX_RETRIES = 2
local RETRY_INTERVAL = 10000  -- 10 seconds between retries
-- Days an unconfirmed bubble still accepts a late ACK: pref
-- late_ack_days (Settings > Privacy), default 7.
local function late_ack_window_s()
    local d = tonumber(ez.storage.get_pref("late_ack_days", "7")) or 7
    return math.max(1, d) * 86400
end
-- Per-attempt ACK wait is computed from airtime and hop count like
-- upstream (services.dm_wire.ack_timeout_ms); this is the fallback when
-- the radio config is unavailable.
local ACK_TIMEOUT_FALLBACK = 15000

-- Estimated ACK wait for a TXT_MSG of `pkt_len` bytes sent direct over
-- `hops` hops, or flooded.
local pending_acks = {}     -- { [id] = { pub_key_hex, text, attempt, sent_at, msg_ref, expected_ack, used_direct, timeout_ms } }

-- Estimated millis() at which the TXT_MSGs we queued so far have left
-- the radio. A burst of sends queues back to back, so the ACK wait of
-- each one starts only after the packets ahead of it.
local tx_free_at = nil

-- `backlog` = earlier unacknowledged messages to the same peer, which it
-- has to decrypt and answer first.
local function ack_timeout_for(pkt_len, direct, hops, backlog)
    local cfg = ez.radio and ez.radio.get_config and ez.radio.get_config()
    if not cfg then return ACK_TIMEOUT_FALLBACK end
    local air = dm_wire.airtime_ms(pkt_len, cfg)
    local now = ez.system.millis()
    local start = now
    if tx_free_at and tx_free_at - now > 0 then start = tx_free_at end
    tx_free_at = start + air + dm_wire.TX_GAP_MS
    local reply_ms = dm_wire.airtime_ms(40, cfg) + dm_wire.REPLY_SLOT_EXTRA_MS
    return dm_wire.burst_timeout_ms(dm_wire.ack_timeout_ms(air, direct, hops),
        start - now, backlog, reply_ms)
end

-- Unacknowledged sends to `pub_key_hex`, not counting `except`.
local function inflight_to(pub_key_hex, except)
    local n = 0
    for _, p in pairs(pending_acks) do
        if p.pub_key_hex == pub_key_hex and p ~= except then n = n + 1 end
    end
    return n
end
-- Plaintext history written by firmware before the encrypted store;
-- migrated into it once and then deleted.
local LEGACY_PATH = "/fs/dm_history.json"
local STORE = "dm"
local history_store = require("services.history_store")
local SAVE_DELAY = 2000       -- Debounce: write at most every 2 seconds

-- Wait between an auto-advert and the follow-up TXT_MSG when sending
-- to a contact that hasn't proven knowledge of our pubkey yet. The
-- receiver will FLOOD-rebroadcast our ADVERT; that rebroadcast plus
-- the ADVERT's own ~1 s airtime + 50..200 ms scheduling jitter
-- (REBROADCAST_DELAY in src/mesh/meshcore.cpp) keeps the receiver's
-- single-tuner radio in TX mode for ~2 s after we finish sending the
-- ADVERT. Anything we transmit during that window is silently lost,
-- so we hold the TXT_MSG back until the rebroadcast cycle has settled.
local POST_ADVERT_WAIT_MS = 2500

-- Auto-adverts (first-contact DMs and their retries) are FLOOD adverts that
-- every repeater re-broadcasts. A burst of DMs to a peer that has not yet
-- proven it knows us used to send one per message and per retry; one
-- advert per this interval is enough to teach the peer our key.
local AUTO_ADVERT_MIN_GAP_MS = 60000
local last_auto_advert_ms = nil

-- Sends an auto-advert unless one went out within AUTO_ADVERT_MIN_GAP_MS.
-- Returns true when an advert was queued, so the caller waits for it.
local function auto_advert()
    if not ez.mesh.send_announce then return false end
    local now = ez.system.millis()
    if last_auto_advert_ms and now - last_auto_advert_ms < AUTO_ADVERT_MIN_GAP_MS then
        return false
    end
    last_auto_advert_ms = now
    ez.mesh.send_announce()
    return true
end

-- Pending-ciphertext cap and TTL. If the sender never advertises and
-- never gets added as a contact, we drop the ciphertext after this
-- window so a hostile peer can't pin a growing buffer on us. 48 h is
-- long enough to cover overnight gaps but short enough that stale
-- mystery traffic doesn't linger forever.
local PENDING_SWEEP_MS    = 5 * 60 * 1000        -- prune every 5 minutes

-- State
local conversations = {}   -- { [pub_key_hex] = { messages... } }
local unread = {}           -- { [pub_key_hex] = count }
local secret_cache = {}     -- { [pub_key_hex] = { secret, key } }
local secret_cache_n = 0
-- Bounds on state a non-contact can create: cached shared secrets and
-- open conversations. Contacts are never dropped by these caps.
local SECRET_CACHE_MAX = 96
local MAX_STRANGER_CONVS = 32
-- Contact lookup that ignores hex case (conversation keys are upper case).
local function is_contact_key(k)
    return contacts_svc.is_contact(k) or contacts_svc.is_contact(k:upper())
        or contacts_svc.is_contact(k:lower())
end
-- Return-path cache, populated when we decrypt a PATH_RETURN from a
-- peer. Lets us send subsequent DMs as ROUTE_DIRECT instead of FLOOD,
-- which cuts airtime significantly on multi-hop meshes. In-memory only:
-- paths can go stale fast when topology shifts, and the cost of a cold
-- cache is a single FLOOD round-trip to re-learn.
--   { [pub_key_hex] = { bytes = "...", learned_at_ms = N } }
local return_paths = {}

-- Force a relearn 24 h after a path was cached. Meshes with mobile
-- nodes or sleepy repeaters change topology silently; a TTL bounds how
-- long we'll waste airtime routing through a dead hop. The next send
-- after expiry falls back to FLOOD, which produces a fresh PATH_RETURN.
local RETURN_PATH_TTL_MS    = 24 * 3600 * 1000
local RETURN_PATH_SWEEP_MS  = 15 * 60 * 1000

-- Moving mode: while the user travels, a cached path is only used if it
-- was learned nearby and recently (util/motion_policy.route). Returns the
-- cached entry when it may be used for a DIRECT send, nil otherwise.
local motion_policy = require("util.motion_policy")
local function usable_path(pub_key_hex)
    local rp = return_paths[pub_key_hex]
    if not rp then return nil end
    local ok, motion = pcall(require, "services.motion")
    if not ok or not motion.route_context then return rp end
    if motion_policy.route(rp, motion.route_context()) == "direct" then return rp end
    return nil
end

-- Position stored with a newly learned path, or nil without a GPS fix.
local function path_position()
    local ok, motion = pcall(require, "services.motion")
    return ok and motion.position and motion.position() or nil
end
-- TXT_MSG packets whose sender pubkey wasn't known at arrival. Retried
-- when a signature-verified ADVERT or a contact add gives us a matching
-- pubkey. Caps, TTL, try-once bookkeeping and plaintext validation live
-- in services.dm_pending.
local dm_pending = require("services.dm_pending")
local pending = dm_pending.new()
local next_msg_id = 1
local initialized = false
local save_dirty = false
local save_timer = nil

-- =========================================================================
-- Helpers
-- =========================================================================

local function hex_to_bytes(hex)
    if not hex or #hex % 2 ~= 0 then return nil end
    local bytes = ""
    for i = 1, #hex, 2 do
        local b = tonumber(hex:sub(i, i + 1), 16)
        if not b then return nil end
        bytes = bytes .. string.char(b)
    end
    return bytes
end

local function pack_u32le(v)
    return string.char(
        v % 256,
        math.floor(v / 256) % 256,
        math.floor(v / 65536) % 256,
        math.floor(v / 16777216) % 256
    )
end

-- All crypto runs on the AsyncIO worker thread (Core 0). Every helper
-- below YIELDS and must only be called from inside a coroutine — use
-- `spawn(fn)` at every entry point that originates on the main loop
-- (bus callbacks, timers, UI handlers).

-- Get or compute encryption keys for a contact. Cache-hit returns
-- immediately without yielding; cache-miss yields once on the X25519
-- ECDH step. The X25519 curve op costs ~20-50 ms on ESP32-S3 with no
-- HW accel, so running it on the worker keeps the UI responsive on a
-- first-contact send.
local function get_enc_key(pub_key_hex)
    local cached = secret_cache[pub_key_hex]
    if cached then return cached end

    local pub_key = hex_to_bytes(pub_key_hex)
    if not pub_key or #pub_key ~= 32 then return nil end

    local secret = async_x25519_shared_secret(pub_key)
    if not secret then return nil end

    if secret_cache_n >= SECRET_CACHE_MAX then
        for k in pairs(secret_cache) do
            if not is_contact_key(k) then
                secret_cache[k] = nil
                secret_cache_n = secret_cache_n - 1
            end
        end
    end
    local result = { secret = secret, key = secret:sub(1, 16) }
    secret_cache[pub_key_hex] = result
    secret_cache_n = secret_cache_n + 1
    return result
end

-- HMAC and AES over one DM (at most 12 blocks) take well under a
-- millisecond, so they run in place. They used to go through the AsyncIO
-- worker, which also runs HTTP requests and file jobs: a DM that arrived
-- during an HTTPS fetch waited seconds for its turn (4.7 s measured) and
-- the sender retried. Only X25519 (20-50 ms, cached per peer) still
-- uses the worker. The async forms remain as a fallback for hosts
-- without the direct bindings.
local function hmac_sha256(secret, data)
    if ez.crypto and ez.crypto.hmac_sha256 then return ez.crypto.hmac_sha256(secret, data) end
    return async_hmac_sha256(secret, data)
end
local function aes_encrypt(key, plaintext)
    if ez.crypto and ez.crypto.aes128_ecb_encrypt then return ez.crypto.aes128_ecb_encrypt(key, plaintext) end
    return async_aes_encrypt(key, plaintext)
end
local function aes_decrypt(key, ct)
    if ez.crypto and ez.crypto.aes128_ecb_decrypt then return ez.crypto.aes128_ecb_decrypt(key, ct) end
    return async_aes_decrypt(key, ct)
end

-- Encrypt-then-MAC: returns [MAC:2][ciphertext]. MAC is keyed with the
-- full 32-byte shared secret, encryption with the first 16 bytes.
local function encrypt_then_mac(secret, key, plaintext)
    local ct = aes_encrypt(key, plaintext)
    if not ct then return nil end
    local hmac = hmac_sha256(secret, ct)
    if not hmac then return nil end
    return hmac:sub(1, MAC_SIZE) .. ct
end

-- MAC-then-decrypt: input [MAC:2][ciphertext], returns plaintext or nil.
-- HMAC runs first so a wrong key is rejected before the AES pass.
local function mac_then_decrypt(secret, key, data)
    if #data < MAC_SIZE + 16 then return nil end
    local mac = data:sub(1, MAC_SIZE)
    local ct = data:sub(MAC_SIZE + 1)
    if #ct % 16 ~= 0 then return nil end
    local hmac = hmac_sha256(secret, ct)
    if not hmac or hmac:sub(1, MAC_SIZE) ~= mac then return nil end
    return aes_decrypt(key, ct)
end

-- =========================================================================
-- Persistence
-- =========================================================================

-- Snapshot of the persisted fields of every conversation, plus the
-- unread counts, in the shape history_store saves.
local function snapshot()
    local data = { conversations = {}, unread = {} }
    for key, msgs in pairs(conversations) do
        local saved = {}
        for _, msg in ipairs(msgs) do
            saved[#saved + 1] = {
                text = msg.text,
                sender_key = msg.sender_key,
                sender_name = msg.sender_name,
                timestamp = msg.timestamp,
                is_self = msg.is_self,
                status = msg.status,
                count = msg.count,
                rssi = msg.rssi,
                snr = msg.snr,
                -- Preserve the protocol-carrier flag across reboots so
                -- stamped SIGT entries stay hidden after restart; the
                -- stamp itself only happens during an active test, so
                -- this is just "don't lose what we already classified".
                protocol = msg.protocol,
                -- Persist "we already sent a read-receipt ack for this
                -- inbound" so a reboot doesn't re-flood the LoRa channel
                -- with one ack per historical message on the next
                -- mark_read call.
                receipt_sent = msg.receipt_sent,
                -- Persist the wire-epoch timestamp on outbound bubbles
                -- so the ACK-match path can still reproduce the
                -- receiver's hash after a save / restore cycle.
                -- Without this, the fallback to `timestamp` (which is
                -- millis()-since-boot, a different domain) makes every
                -- saved outbound bubble silently un-matchable and the
                -- "read" status never lands.
                wire_ts      = msg.wire_ts,
                -- ACK hashes of every attempt of an unconfirmed send,
                -- so a confirmation that arrives late (after a reboot,
                -- or via a home node's mailbox) can still mark it
                -- delivered. Cleared once delivered or expired.
                acks         = msg.acks,
            }
        end
        data.conversations[key] = saved
    end
    for key, count in pairs(unread) do
        if count > 0 then
            data.unread[key] = count
        end
    end
    return data
end

local function do_save()
    if not history_store.is_loaded(STORE) then return end
    local data = snapshot()
    history_store.save(STORE, data.conversations, { unread = data.unread },
                       FLASH_HISTORY)
end

-- The save rewrites the history on flash and SD card and blocks the main
-- loop for up to a second. While a send waits for its ACK that would
-- hold up reading the ACK from the radio, so the save is put off, at
-- most SAVE_DEFER_MAX times, until nothing is in flight.
local SAVE_DEFER_MAX = 8
local save_deferrals = 0
local function schedule_save()
    save_dirty = true
    if not save_timer then
        save_timer = ez.system.set_timer(SAVE_DELAY, function()
            save_timer = nil
            if not save_dirty then return end
            if next(pending_acks) ~= nil and save_deferrals < SAVE_DEFER_MAX then
                save_deferrals = save_deferrals + 1
                schedule_save()
                return
            end
            save_deferrals = 0
            save_dirty = false
            do_save()
        end)
    end
end

-- Persist replay-guard state recorded by replay.check(..., true). Runs
-- from a timer so the write happens after the ACK has been sent, not
-- before it is queued.
local replay_timer = nil
local function schedule_replay_flush()
    if replay_timer then return end
    replay_timer = ez.system.set_timer(SAVE_DELAY, function()
        replay_timer = nil
        replay.flush()
    end)
end

-- Merge decoded { conversations, unread } into the live tables. Saved
-- messages go before any that arrived while history was locked.
local function apply_loaded(convs, unread_in)
    for key, msgs in pairs(convs or {}) do
        local list = {}
        for _, msg in ipairs(msgs) do
            if not msg.is_self then chat_ascii.message(msg) end
            if msg.status == "pending" then
                msg.status = "unconfirmed"
            end
            list[#list + 1] = msg
        end
        for _, msg in ipairs(conversations[key] or {}) do
            list[#list + 1] = msg
        end
        conversations[key] = list
    end
    for key, count in pairs(unread_in or {}) do
        unread[key] = (unread[key] or 0) + count
    end
end

-- Move the plaintext history of older firmware into the encrypted
-- store. The plaintext is deleted only after the sealed copy was read
-- back and holds the same number of messages.
local function migrate_legacy()
    if not ez.storage.exists(LEGACY_PATH) then return end
    local json = ez.storage.read_file(LEGACY_PATH)
    local data = json and #json > 0 and ez.storage.json_decode(json)
    if type(data) ~= "table" then
        ez.log("[DM] Legacy history unreadable; left in place")
        return
    end
    local function count(convs)
        local n = 0
        for _, msgs in pairs(convs or {}) do n = n + #msgs end
        return n
    end
    local want = count(data.conversations)
    apply_loaded(data.conversations, data.unread)
    do_save()
    local check = history_store.load(STORE)
    local have = check and count(check.lists) or -1
    if have >= want then
        ez.storage.remove(LEGACY_PATH)
        ez.log("[DM] Migrated " .. want .. " messages to encrypted history")
    else
        ez.log("[DM] Migration check failed (" .. have .. "/" .. want
            .. "); plaintext kept")
    end
end

-- Load the encrypted history. A no-op while the identity is locked;
-- services/identity_lock posts identity/unlocked and we retry then.
local function load_history()
    if history_store.is_loaded(STORE) then return end
    local data, err = history_store.load(STORE)
    if not data then
        ez.log("[DM] History not loaded: " .. tostring(err))
        return
    end
    apply_loaded(data.lists, data.extra and data.extra.unread)
    migrate_legacy()
    local count = 0
    for _ in pairs(conversations) do count = count + 1 end
    ez.log("[DM] Loaded " .. count .. " conversations from storage")
    ez.bus.post("dm/history_loaded", count)
end

-- ---------------------------------------------------------------------------
-- Pending-ciphertext buffer
-- ---------------------------------------------------------------------------

-- Store a ciphertext we couldn't decrypt. The payload already has the
-- envelope header stripped, so what we stash is exactly what the decrypt
-- routine expects when we later retry.
local function stash_pending(src_hash, ciphertext, rssi, snr)
    dm_pending.stash(pending, src_hash, ciphertext, rssi, snr, ez.system.millis())
    ez.bus.post("dm/pending", { count = pending.count })
end

-- Decrypt a single stashed entry against a candidate pubkey and, on
-- success, promote it into the normal conversation store. Forward
-- declaration so it's visible before the packet handler closes over it.
local store_message  -- defined below
local classify_inbound_protocol  -- defined below
local send_ack  -- defined below; a nil call here aborted the retry loop (#438)
local function try_decrypt_pending(id, entry, candidate_pub_key_hex)
    local enc = get_enc_key(candidate_pub_key_hex)
    if not enc then return false end

    -- MAC check against this pubkey's shared secret, then a plaintext
    -- shape check: a 2-byte MAC alone is too weak to attribute a stashed
    -- blob to a contact the user just added.
    local raw = mac_then_decrypt(enc.secret, enc.key, entry.ciphertext)
    if not raw then return false end
    local msg_timestamp, _flags, text, plaintext = dm_pending.parse_plaintext(raw)
    if not msg_timestamp then return false end

    -- Replay guard (#188): a stashed copy of something we already
    -- accepted, or older than the peer's replay floor, is dropped.
    local verdict = replay.check(candidate_pub_key_hex, plaintext, true)
    schedule_replay_flush()
    if verdict ~= "new" then
        dm_pending.remove(pending, id)
        ez.bus.post("dm/pending", { count = pending.count })
        return true
    end

    local contact = contacts_svc.get(candidate_pub_key_hex)
    local sender_name = (contact and contact.name)
                         or candidate_pub_key_hex:sub(1, 8)

    local handled = false

    if not handled then
        local msg = {
            sender_key  = candidate_pub_key_hex,
            sender_name = sender_name,
            text        = text,
            timestamp   = msg_timestamp,
            rssi        = entry.rssi,
            snr         = entry.snr,
            is_self     = false,
            -- Marker so the UI can indicate this was a retroactive delivery.
            retroactive = true,
        }
        classify_inbound_protocol(msg)
        store_message(candidate_pub_key_hex, msg)
        -- Same protocol-message filter as the live RX path -- a SIGT
        -- ping that decrypts retroactively shouldn't surface as an
        -- unread.
        if not require("services.sharing").is_protocol_message(msg) then
            unread[candidate_pub_key_hex] = (unread[candidate_pub_key_hex] or 0) + 1
        end
        ez.bus.post("dm/message", msg)
    end

    dm_pending.remove(pending, id)
    ez.bus.post("dm/pending", { count = pending.count })

    -- Now that we can read the message we can also ACK it — the sender
    -- may still be within their ACK-timeout window, so belatedly
    -- acknowledging is worthwhile. Same hash construction as the live
    -- RX path.
    local sender_pub = hex_to_bytes(candidate_pub_key_hex)
    if sender_pub then
        local ack_hash = compute_ack_hash(plaintext, sender_pub)
        send_ack(ack_hash, candidate_pub_key_hex)
    end
    return true
end

-- Walk every pending entry whose src_hash matches the candidate
-- pubkey's first byte and try to decrypt. Returns how many entries
-- were promoted — useful for diagnostics / logs.
local function retry_pending_for_pubkey(pub_key_hex)
    if pending.count == 0 then return 0 end
    local pub = hex_to_bytes(pub_key_hex)
    if not pub or #pub ~= 32 then return 0 end
    local target_hash = pub:byte(1)

    local promoted = 0
    -- claim_candidates marks each (entry, pubkey) pair as tried, so the
    -- MAC check is never re-rolled for the same pair.
    local ids = dm_pending.claim_candidates(pending, target_hash, pub_key_hex,
        ez.system.millis())
    for _, id in ipairs(ids) do
        local p = pending.entries[id]
        if p and try_decrypt_pending(id, p, pub_key_hex) then
            promoted = promoted + 1
        end
    end
    return promoted
end

-- Window inside which two received messages with identical text count as
-- the same logical message (typically: the sender didn't get an ACK and
-- retransmitted). Beyond this, a user who genuinely re-types the same
-- text gets a fresh bubble.
local RECV_DEDUP_WINDOW_S = 60

-- Store message in conversation history. Dedup policy differs by
-- direction: user-initiated self messages are always separate bubbles
-- so back-to-back identical sends show as two entries; received
-- messages only merge when they arrive within the retransmit window,
-- so the mesh-level ACK retry (every ~10-15 s) is hidden but a true
-- second message from the peer isn't.
-- Track running signal-quality ranges across collapsed duplicate
-- receptions (different repeaters relaying the same DM). Mirrors the
-- helper in services/channels.lua. Only inbound messages dedupe, but
-- we seed the range on every new message so the context menu can show
-- a one-line value for count == 1 without a special case.
local function fold_signal(target, src)
    if src.rssi then
        target.rssi_min = math.min(target.rssi_min or src.rssi, src.rssi)
        target.rssi_max = math.max(target.rssi_max or src.rssi, src.rssi)
    end
    if src.snr then
        target.snr_min = math.min(target.snr_min or src.snr, src.snr)
        target.snr_max = math.max(target.snr_max or src.snr, src.snr)
    end
    if src.hop_count then
        target.hops_min = math.min(target.hops_min or src.hop_count, src.hop_count)
        target.hops_max = math.max(target.hops_max or src.hop_count, src.hop_count)
    end
end

-- Stamp `msg.protocol` if this looks like a known protocol carrier
-- AND the originating service is currently active. The active-scope
-- predicate is critical: it stops a peer from hand-typing a "SIGT
-- URL" outside an active test and silently disappearing on the
-- recipient. Today only signal_test consults this, but the helper is
-- the natural seam for any future protocol DM (file-offer beacons,
-- etc.) -- they'd plug into the same active-scope flow.
classify_inbound_protocol = function(msg)
    if msg.protocol then return end  -- already stamped (e.g. by sender)
    local ok, sigt = pcall(require, "services.signal_test")
    if ok and sigt.matches_protocol and sigt.matches_protocol(msg) then
        msg.protocol = "sigt"
    end
end

-- Drop the least recently active non-contact conversations so at most
-- MAX_STRANGER_CONVS - 1 remain, making room for one more.
local function trim_stranger_conversations()
    local strangers = {}
    for k, h in pairs(conversations) do
        if not is_contact_key(k) then
            local last = h[#h]
            strangers[#strangers + 1] = { k = k, t = last and last.timestamp or 0 }
        end
    end
    if #strangers < MAX_STRANGER_CONVS then return end
    table.sort(strangers, function(a, b) return a.t < b.t end)
    for i = 1, #strangers - MAX_STRANGER_CONVS + 1 do
        conversations[strangers[i].k] = nil
        unread[strangers[i].k] = nil
    end
end

store_message = function(pub_key_hex, msg)
    if not msg.is_self then chat_ascii.message(msg) end
    if not conversations[pub_key_hex] then
        if not is_contact_key(pub_key_hex) then trim_stranger_conversations() end
        conversations[pub_key_hex] = {}
    end
    local h = conversations[pub_key_hex]

    if not msg.is_self then
        local last = h[#h]
        if last and not last.is_self
                and last.text == msg.text
                and (msg.timestamp or 0) - (last.timestamp or 0) <= RECV_DEDUP_WINDOW_S then
            last.count = (last.count or 1) + 1
            last.timestamp = msg.timestamp
            fold_signal(last, msg)
            return last
        end
    end

    msg.count = 1
    fold_signal(msg, msg)
    h[#h + 1] = msg
    while #h > max_history() do
        table.remove(h, 1)
    end
    schedule_save()
    return msg
end

-- Per-contact flood scope for DMs that go out as FLOOD (no known path),
-- plus the PATH_RETURN / ACK floods sent back to that contact. Stored as
-- pref dm_s_<first 8 hex of pubkey> (13 chars, under NVS's 15) in the
-- util.flood_scope form: unset/"" = default region, "*" = unscoped,
-- otherwise a region list whose first entry is used on air. DIRECT
-- packets carry no scope.
local function scope_pref_key(pub_key_hex)
    return "dm_s_" .. tostring(pub_key_hex or ""):sub(1, 8):lower()
end
--- Return the contact's stored DM flood scope ("" = default region, "*" = unscoped, or region list).
--- @function get_scope(pub_key_hex)
function dm.get_scope(pub_key_hex)
    if not pub_key_hex or #pub_key_hex < 8 then return "" end
    local v = ez.storage.get_pref(scope_pref_key(pub_key_hex), "")
    return type(v) == "string" and v or ""
end
--- Persist the contact's DM flood scope. Returns false for an invalid region name.
--- @function set_scope(pub_key_hex, scope)
function dm.set_scope(pub_key_hex, scope)
    if not pub_key_hex or #pub_key_hex < 8 then return false end
    local v = require("util.flood_scope").normalize(scope, ez.mesh.region_valid)
    if not v then return false end
    if v == "" and ez.storage.remove_pref then
        ez.storage.remove_pref(scope_pref_key(pub_key_hex))
    else
        ez.storage.set_pref(scope_pref_key(pub_key_hex), v)
    end
    return true
end
-- build_packet scope argument for floods to this contact (nil = default).
local function scope_arg(pub_key_hex)
    return require("util.flood_scope").to_arg(dm.get_scope(pub_key_hex))
end


-- Send a MeshCore-protocol ACK packet to confirm receipt of a TXT_MSG
-- that arrived via DIRECT (path already known). Payload is exactly the
-- 4-byte ack hash the original sender is expecting; sender matches it
-- against its pre-computed `expected_ack`.
--
-- Mirrors BaseChatMesh::sendAckTo: prefer ROUTE_DIRECT with the cached
-- return path when we have one, fall back to FLOOD otherwise. A flaky
-- FLOOD ACK in the reverse direction would otherwise cause the sender
-- to evict its (good) forward-path cache when retries time out.
-- Wait before an ACK or PATH_RETURN goes on air (upstream TXT_ACK_DELAY,
-- BaseChatMesh.cpp). The sender's radio is back in receive only after its
-- loop has handled TX_DONE, which takes 80-180 ms on a T-Deck that is busy
-- drawing; an ACK sent 20 ms after the message arrived was transmitted
-- into that gap and never heard (2 of 40 DMs measured).
local ACK_DELAY_MS = 200
local function queue_reply(pkt)
    if not ez.system.set_timer then ez.mesh.queue_send(pkt) return end
    ez.system.set_timer(ACK_DELAY_MS, function() ez.mesh.queue_send(pkt) end)
end

function send_ack(ack_hash, sender_pub_hex)
    if not ez.mesh.is_initialized() then return end
    if not ack_hash or #ack_hash ~= ACK_HASH_SIZE then return end
    local rp = sender_pub_hex and usable_path(sender_pub_hex)
    local path = rp and rp.bytes
    -- An empty cached path means a direct neighbour: a zero-hop DIRECT,
    -- as upstream sends to a contact with out_path_len 0.
    local route = path and ROUTE_DIRECT or ROUTE_FLOOD
    local pkt = ez.mesh.build_packet(route, PAYLOAD_ACK, ack_hash, path, rp and rp.hash_size,
        sender_pub_hex and scope_arg(sender_pub_hex) or nil)
    if pkt then
        queue_reply(pkt)
    end
end

-- Send a MeshCore PATH_RETURN in response to a FLOOD TXT_MSG. The
-- packet carries the hop chain the inbound flood took (so the sender
-- can cache a return path and use DIRECT for subsequent DMs) plus the
-- 4-byte ACK piggybacked inside the same encrypted block. Must run
-- inside a coroutine because encrypt_then_mac yields.
--
-- Wire format (after the header byte):
--   dest_hash:1       — sender's pubkey[0]
--   src_hash:1        — our pubkey[0]
--   encrypted_block:N — encrypt_then_mac(shared_secret, data) where
--     data = path_len:1 || path_bytes || 0x03 (ACK) || ack_hash:4
local function send_path_return(sender_pub_hex, enc, inbound_path, hash_size, ack_hash)
    if not ez.mesh.is_initialized() then return end
    if not ack_hash or #ack_hash ~= ACK_HASH_SIZE then return end

    local sender_pub = hex_to_bytes(sender_pub_hex)
    if not sender_pub then return end

    -- path_len byte encodes hop_count in the low 6 bits and hash_size
    -- minus 1 in the top 2 bits, same packing as the outer packet's
    -- path_len. Echo the inbound packet's hash size so the sender can
    -- route DIRECT through the exact hashes the flood collected.
    local path_bytes = inbound_path or ""
    hash_size = hash_size or 1
    local hops = #path_bytes // hash_size
    if hops > 63 then hops = 63 end

    local data = string.char(((hash_size - 1) << 6) | hops)
        .. path_bytes:sub(1, hops * hash_size)
        .. string.char(PAYLOAD_ACK)
        .. ack_hash

    local encrypted = encrypt_then_mac(enc.secret, enc.key, data)
    if not encrypted then return end

    local our_hash = ez.mesh.get_path_hash()
    local dest_hash = sender_pub:byte(1)
    local payload = string.char(dest_hash) .. string.char(our_hash) .. encrypted

    local pkt = ez.mesh.build_packet(ROUTE_FLOOD, PAYLOAD_PATH, payload, nil, nil,
        scope_arg(sender_pub_hex))
    if pkt then
        queue_reply(pkt)
    end
end

-- Build the wire-format payload and queue it on the radio. Sync helper
-- — no yielding. `encrypted` is the [MAC:2][ciphertext] blob already
-- produced by encrypt_then_mac. If a return path is cached for the
-- recipient, the packet goes out as ROUTE_DIRECT with that path;
-- otherwise FLOOD. Returns (ok, used_direct) so the caller can tag the
-- pending-ack entry — stale cached paths are dropped on ACK timeout.
-- `force_flood` ignores the cached return path, for the final retry.
local function build_and_queue_txt_msg(pub_key_hex, encrypted, force_flood)
    local pub_key = hex_to_bytes(pub_key_hex)
    local dest_hash = pub_key:byte(1)
    local our_hash = ez.mesh.get_path_hash()
    local payload = string.char(dest_hash) .. string.char(our_hash) .. encrypted

    local rp = not force_flood and usable_path(pub_key_hex) or nil
    local path = rp and rp.bytes
    -- An empty cached path means a direct neighbour: a zero-hop DIRECT,
    -- as upstream sends to a contact with out_path_len 0.
    local route = path and ROUTE_DIRECT or ROUTE_FLOOD
    local pkt = ez.mesh.build_packet(route, PAYLOAD_TXT_MSG, payload, path, rp and rp.hash_size,
        scope_arg(pub_key_hex))
    if not pkt then return false end

    local ok = ez.mesh.queue_send(pkt)
    local hops = 0
    if path and rp then hops = #path // (rp.hash_size or 1) end
    return ok, route == ROUTE_DIRECT, hops, #pkt
end

-- `wire_ts` is the epoch second the caller wants embedded in the inner
-- plaintext. Captured by dm.send at call time so the local bubble can
-- store the SAME value (in `msg.wire_ts`) the receiver will see -- the
-- ACK match path (and the reactions hash) agree on both sides. Falling
-- back to the live clock here is only for callers that don't care
-- (legacy non-receipt sites); receipt-bearing sends MUST pass a value
-- or read receipts won't match.
local function build_inner(text, attempt, wire_ts)
    -- ez.mesh.wire_time(): unique, strictly increasing, never 0 while
    -- the clock is unset (see src/mesh/wire_clock.h).
    local timestamp = wire_ts or ez.mesh.wire_time()
    -- Lower 2 bits of flags = attempt number
    local flags = math.min(attempt or 0, 3)
    return pack_u32le(timestamp) .. string.char(flags) .. text
end

-- Transmit a DM. Must run inside a coroutine — calls both async crypto
-- helpers, which yield. Returns `(sent, expected_ack, used_direct)`:
--   sent        — true if the packet was queued on the radio
--   expected_ack — 4-byte hash tag to stash in pending_acks so incoming
--                  ACKs can be matched (nil on any crypto / build fail)
--   used_direct — true if the packet went out via ROUTE_DIRECT using a
--                 cached return path; the caller tags pending_acks so
--                 an ACK timeout can drop the stale path.
-- `force_flood` sends FLOOD even when a return path is cached.
local function transmit(pub_key_hex, text, attempt, wire_ts, entry, force_flood)
    local enc = get_enc_key(pub_key_hex)
    if not enc then return false end
    local inner = build_inner(text, attempt, wire_ts)
    local encrypted = encrypt_then_mac(enc.secret, enc.key, inner)
    if not encrypted then return false end
    local ok, used_direct, hops, pkt_len = build_and_queue_txt_msg(pub_key_hex, encrypted, force_flood)
    if not ok then return false end
    -- The ACK hash is keyed by OUR pubkey — the receiver will do the
    -- same hash with the same key (which it knows from our identity)
    -- and send the 4 bytes back.
    local expected_ack = compute_ack_hash(inner, ez.mesh.get_public_key())
    return true, expected_ack, used_direct,
        ack_timeout_for(pkt_len, used_direct, hops, inflight_to(pub_key_hex, entry))
end

-- =========================================================================
-- Public API
-- =========================================================================

-- Build the decrypt candidate list for an inbound packet. A "candidate"
-- is any 32-byte pubkey we might have a shared secret with whose first
-- byte matches the packet's src_hash. Sources, in preference order:
--
--   1. Contacts — explicit user-added peers.
--   2. Prior conversation peers. If we've successfully exchanged with
--      someone before, their pubkey is a conversation key, and the
--      shared secret is likely still in secret_cache. This matters
--      when a peer falls out of both contacts and the node cache —
--      without this, we'd lose the ability to decrypt their DMs.
--   3. Mesh nodes seen via ADVERT (minus those already listed).
--
-- `tier` limits the sources: "known" = 1 and 2, "nodes" = 3 only, nil =
-- all. `out` / `seen` extend a list from an earlier call.
-- Returns a list of { pub_key_hex, name } tables, and the seen set.
local function build_candidates(src_hash, tier, out, seen)
    seen = seen or {}
    out = out or {}

    local function add(pub_key_hex, name)
        if not pub_key_hex or seen[pub_key_hex] then return end
        -- First byte from the hex prefix; converting all 32 bytes of
        -- every known key just to compare one was most of the cost here.
        if tonumber(pub_key_hex:sub(1, 2), 16) ~= src_hash or #pub_key_hex ~= 64 then return end
        seen[pub_key_hex] = true
        out[#out + 1] = { pub_key_hex = pub_key_hex, name = name }
    end

    if tier ~= "nodes" then
        for _, c in ipairs(contacts_svc.get_all()) do
            add(c.pub_key_hex, c.name)
        end
        -- Prior peers we've already exchanged with. The pub_key_hex is the
        -- conversation key, and chat bubbles carry sender_name when we
        -- stored them so the name is recoverable without the contact.
        for pub_key_hex, msgs in pairs(conversations) do
            local fallback_name = pub_key_hex:sub(1, 8)
            for i = #msgs, 1, -1 do
                if msgs[i].sender_name and not msgs[i].is_self then
                    fallback_name = msgs[i].sender_name
                    break
                end
            end
            add(pub_key_hex, fallback_name)
        end
    end
    if tier ~= "known" and ez.mesh.is_initialized() then
        for _, node in ipairs(ez.mesh.get_nodes() or {}) do
            add(node.pub_key_hex, node.name)
        end
    end

    return out, seen
end

-- Decrypt candidates for an inbound packet in two tiers: contacts and
-- peers we already talked to first, heard nodes only when none of those
-- verifies. Copying the node list out of the mesh takes 50-150 ms for a
-- full table (128 nodes), and it sat between receiving a DM and ACKing
-- it even though the sender is nearly always a known peer.
-- Returns the first tier (already extended with the nodes when it would
-- be empty) and an iterator over all candidates that pulls in the nodes
-- once the list runs out.
local function candidates_for(src_hash)
    local list, seen = build_candidates(src_hash, "known")
    local with_nodes = false
    local function extend()
        if with_nodes then return end
        with_nodes = true
        build_candidates(src_hash, "nodes", list, seen)
    end
    if #list == 0 then extend() end
    local i = 0
    local function each()
        i = i + 1
        if list[i] == nil then extend() end
        return list[i]
    end
    return list, each
end

-- Forward-declare so the mesh/packet subscriber can reach both the
-- plain-ACK handler and the PATH_RETURN path without duplicating logic.
-- Remember an attempt's ACK hash on the stored bubble for late matching.
local function remember_ack(msg, ack_hash)
    if not msg or not ack_hash or msg.protocol or msg.status == "sent" then return end
    msg.acks = msg.acks or {}
    local hex = ez.crypto.bytes_to_hex(ack_hash)
    for _, h in ipairs(msg.acks) do if h == hex then return end end
    -- 1 + MAX_RETRIES attempts produce distinct hashes; cap anyway.
    if #msg.acks < 8 then msg.acks[#msg.acks + 1] = hex end
end

-- An ACK that matches no in-flight send may belong to an earlier
-- attempt of a bubble still retrying, or to one that already timed out
-- to "unconfirmed": the message reached the peer
-- late, e.g. collected from a home node's mailbox hours later. Match
-- it against the remembered hashes of recent unconfirmed bubbles.
local function process_late_ack(ack_hash)
    local hex = ez.crypto.bytes_to_hex(ack_hash)
    local now = ez.system.get_time_unix and ez.system.get_time_unix() or 0
    local window = late_ack_window_s()
    for pub_key_hex, msgs in pairs(conversations) do
        for i = #msgs, 1, -1 do
            local m = msgs[i]
            if m.acks then
                -- Counter-mode wire_ts values (mesh_time = counter) are
                -- not epochs, so only compare real epochs against now.
                local expired = now > 1577836800
                    and (m.wire_ts or 0) > 1577836800
                    and now - m.wire_ts > window
                local open = m.status == "unconfirmed" or m.status == "pending"
                if expired or not open then
                    m.acks = nil
                    schedule_save()
                else
                    for _, h in ipairs(m.acks) do
                        if h == hex then
                            -- A pending bubble matched an earlier attempt's
                            -- hash: stop retrying it.
                            for id, p in pairs(pending_acks) do
                                if p.msg_ref == m then pending_acks[id] = nil end
                            end
                            m.status = "delivered"
                            m.acks = nil
                            contacts_svc.set_known_by(pub_key_hex, true)
                            ez.bus.post("dm/status", {
                                pub_key_hex = pub_key_hex,
                                status      = "delivered",
                            })
                            schedule_save()
                            return true
                        end
                    end
                end
            end
        end
    end
    return false
end

local function process_ack_hash(ack_hash)
    for id, pending in pairs(pending_acks) do
        if pending.expected_ack == ack_hash then
            if pending.msg_ref then
                pending.msg_ref.status = "delivered"
                pending.msg_ref.acks = nil
            end
            pending_acks[id] = nil
            -- ACK proves the peer has our pubkey (they decrypted our
            -- DM); flip both flags so the next DM skips the extra
            -- advert and the contact is auto-enabled for ACK tracking.
            contacts_svc.set_ack_enabled(pending.pub_key_hex, true)
            contacts_svc.set_known_by(pending.pub_key_hex, true)
            ez.bus.post("dm/status", {
                pub_key_hex = pending.pub_key_hex,
                status      = "delivered",
            })
            schedule_save()
            return  -- expected_ack is ~unique per outbound; one match is enough
        end
    end
    process_late_ack(ack_hash)
end

-- Conversations, secrets and return paths are keyed by the uppercase hex
-- the mesh layer reports. Callers may pass lowercase (copied from a CLI or
-- another tool); without normalising, that would open a second
-- conversation for the same peer.
local function norm_key(hex)
    if type(hex) == "string" then return hex:upper() end
    return hex
end

--- Load history/replay state and install receive and retry handlers. Called once at boot.
--- @function init()
-- Hidden meta payloads that share the DM channel: read receipts (#113),
-- reactions (#112) and live-location carriers (#264), received as ezOS
-- META requests (services/mesh_req). Returns true when `text` was one of
-- them.
local function handle_meta(peer_hex, sender_name, text)
    local sharing_svc = require("services.sharing")
    local share = sharing_svc.parse(text)
    local handled_as_meta = false

    if share and share.kind == "ack"
            and share.ack_kind == sharing_svc.ACK_READ then
        -- Match the hash against the outbound
        -- bubbles in this conversation.
        local hist = conversations[peer_hex]
        if hist then
            local self_pub = ez.mesh.get_public_key_hex()
            local self_pk = self_pub and hex_to_bytes(self_pub)
            if self_pk then
                for _, m in ipairs(hist) do
                    if m.is_self then
                        -- Hash against the wire (epoch) timestamp the
                        -- receiver saw, not the local millis() display
                        -- value. Fall back to `timestamp` for any
                        -- bubble stored before this fix landed.
                        local ts = math.floor((m.wire_ts and m.wire_ts > 0
                            and m.wire_ts) or m.timestamp or 0)
                        -- Low 32 bits as on the wire (see compute_msg_hash).
                        local tsb = string.pack("<I4", ts & 0xFFFFFFFF)
                        local d = ez.crypto.sha256(
                            self_pk .. tsb .. (m.text or ""))
                        if d and d:sub(1, 4) == share.msg_hash then
                            m.status = "read"
                            ez.bus.post("dm/status", {
                                pub_key_hex = peer_hex,
                                status = "read",
                            })
                            schedule_save()
                            break
                        end
                    end
                end
            end
        end
        handled_as_meta = true
    end

    if not handled_as_meta then
        local reactions = require("services.reactions")
        if reactions.try_handle_inbound(
                peer_hex, text, sender_name) then
            handled_as_meta = true
        end
    end

    if not handled_as_meta then
        handled_as_meta = require("services.live_location").receive(text, {
            key = peer_hex, name = sender_name,
        })
    end
    return handled_as_meta
end

-- One-shot 1 s timer that drives ack_sweep while pending_acks is
-- non-empty.
local sweep_timer = nil
local ack_sweep  -- assigned in dm.init
local function arm_ack_sweep(delay_ms)
    if sweep_timer or not ack_sweep or next(pending_acks) == nil then return end
    sweep_timer = ez.system.set_timer(delay_ms or 1000, function()
        sweep_timer = nil
        ack_sweep()
    end)
end

function dm.init()
    if initialized then return end
    initialized = true

    load_history()
    ez.bus.subscribe("identity/unlocked", function() load_history() end)
    -- A card that appears gets the archive merged and written at once.
    ez.bus.subscribe("storage/sd_changed", function(_, d)
        if d and d.present then schedule_save() end
    end)

    -- Hidden meta carriers sent as ezOS META requests (services/mesh_req).
    -- mesh_req verified the MAC; no reply, delivery is best effort.
    local mesh_req = require("services.mesh_req")
    mesh_req.register(mesh_req.TYPE.META, function(peer_hex, data, meta)
        local contact = contacts_svc.get(peer_hex)
        local name = (contact and contact.name) or meta.name or peer_hex:sub(1, 8)
        handle_meta(peer_hex, name, data)
        return nil
    end)

    -- Subscribe to all incoming packets
    ez.bus.subscribe("mesh/packet", function(topic, pkt)
        if not pkt or not pkt.payload then return end

        -- pkt comes from the raw, unauthenticated mesh/packet topic.
        -- Every branch below MAC-verifies with a shared secret before
        -- acting, except the 4-byte ACK match, which only compares
        -- against hashes we generated ourselves.

        -- Handle MeshCore ACK packets: payload is exactly the 4-byte
        -- ack hash the original sender computed over its own inner
        -- plaintext keyed by its own pubkey. Match by exact bytewise
        -- compare against each pending_acks entry's expected_ack.
        -- Stock MeshCore v1.19 sends 6-byte ACKs (hash + extended
        -- attempt + random byte); only the first 4 bytes are the hash.
        if pkt.payload_type == PAYLOAD_ACK then
            local h = dm_wire.ack_hash_from_payload(pkt.payload)
            if h then process_ack_hash(h) end
            return
        end
        -- MULTIPART carrying an ACK (stock sendAckTo with extra ACK
        -- transmits): [remaining:4|type:4][ack...].
        if pkt.payload_type == PAYLOAD_MULTIPART then
            local h = dm_wire.ack_hash_from_multipart(pkt.payload)
            if h then process_ack_hash(h) end
            return
        end

        -- Handle PATH_RETURN packets. Envelope matches a normal DM:
        -- [dest_hash:1][src_hash:1][MAC:2][ct:N]. The decrypted block
        -- contains the return path the sender traveled to reach us,
        -- plus an optional embedded sub-payload (0x03 + 4-byte ACK).
        -- Cache the path for ROUTE_DIRECT use next time, and process
        -- the embedded ACK if present.
        if pkt.payload_type == PAYLOAD_PATH
                and #pkt.payload >= HEADER_SIZE + MAC_SIZE + 16 then
            local dest_hash = pkt.payload:byte(1)
            local src_hash  = pkt.payload:byte(2)
            local enc_block = pkt.payload:sub(HEADER_SIZE + 1)
            local my_hash   = ez.mesh.get_path_hash()
            if dest_hash ~= my_hash then return end

            local candidates, each_candidate = candidates_for(src_hash)
            if #candidates == 0 then return end

            spawn(function()
                for cand in each_candidate do
                    local enc = get_enc_key(cand.pub_key_hex)
                    if enc then
                        local data = mac_then_decrypt(enc.secret, enc.key, enc_block)
                        if data and #data >= 1 then
                            local path_len = data:byte(1)
                            local hop_count = path_len % 64  -- low 6 bits
                            local hash_size = (path_len >> 6) + 1
                            local path_bytes_len = hop_count * hash_size
                            if #data >= 1 + path_bytes_len then
                                local path_bytes = data:sub(2, 1 + path_bytes_len)
                                local here = path_position()
                                return_paths[cand.pub_key_hex] = {
                                    bytes = path_bytes,
                                    hash_size = hash_size,
                                    learned_at_ms = ez.system.millis(),
                                    -- Where we were when the path was
                                    -- learned; moving mode compares it
                                    -- with the current position.
                                    lat = here and here.lat,
                                    lon = here and here.lon,
                                }
                                -- Optional embedded sub-payload
                                local after = 1 + path_bytes_len
                                if #data >= after + 1 then
                                    local extra_type = data:byte(after + 1)
                                    local extra = data:sub(after + 2)
                                    if extra_type == PAYLOAD_ACK
                                            and #extra >= ACK_HASH_SIZE then
                                        process_ack_hash(extra:sub(1, ACK_HASH_SIZE))
                                    elseif (extra_type & 0x0F) == PAYLOAD_RESPONSE then
                                        -- An answer to one of our REQs
                                        -- (services/mesh_req), embedded
                                        -- like upstream createPathReturn.
                                        require("services.mesh_req").on_path_response(
                                            cand.pub_key_hex, extra, {
                                                rssi = pkt.rssi, snr = pkt.snr,
                                                hop_count = pkt.hop_count,
                                            })
                                    end
                                end
                                return
                            end
                        end
                    end
                end
            end)
            return
        end

        -- Handle TXT_MSG packets
        if pkt.payload_type ~= PAYLOAD_TXT_MSG then return end
        if #pkt.payload < HEADER_SIZE + MAC_SIZE + 16 then return end

        local dest_hash = pkt.payload:byte(1)
        local src_hash = pkt.payload:byte(2)
        local encrypted = pkt.payload:sub(HEADER_SIZE + 1)

        local my_hash = ez.mesh.get_path_hash()
        if dest_hash ~= my_hash then return end

        -- Build candidate list matching src_hash
        local candidates, each_candidate = candidates_for(src_hash)

        -- No known sender at all: stash for retroactive delivery when an
        -- ADVERT or contacts/changed event later surfaces the pubkey.
        if #candidates == 0 then
            stash_pending(src_hash, encrypted, pkt.rssi, pkt.snr)
            return
        end

        -- Decrypt runs in a coroutine because mac_then_decrypt yields on
        -- async HMAC and async AES. The bus callback itself is called
        -- from C++ on the main loop and can't yield directly.
        spawn(function()
            for candidate in each_candidate do
                local enc = get_enc_key(candidate.pub_key_hex)
                if enc then
                    local plaintext = mac_then_decrypt(enc.secret, enc.key, encrypted)
                    local inner = plaintext and dm_wire.parse_inner(plaintext)
                    if inner then
                        -- MAC verified with this candidate: it is the
                        -- sender, whatever the payload turns out to be.
                        local msg_timestamp = inner.timestamp
                        local text = inner.text
                        local owner = dm_wire.ack_key_owner(inner.txt_type)
                        -- ACK hash input: header + text up to the first
                        -- NUL, keyed by the sender's pubkey for PLAIN and
                        -- our own for SIGNED_PLAIN (BaseChatMesh.cpp
                        -- :256, :309). CLI replies get no ACK.
                        local function ack_hash_for()
                            local key = (owner == "self") and ez.mesh.get_public_key()
                                or hex_to_bytes(candidate.pub_key_hex)
                            if not owner or not key then return nil end
                            return compute_ack_hash(inner.hashed, key)
                        end
                        if inner.txt_type ~= dm_wire.TXT_PLAIN
                                and inner.txt_type ~= dm_wire.TXT_SIGNED_PLAIN then
                            ez.log("[DM] Ignored txt_type " .. inner.txt_type
                                .. " from " .. candidate.pub_key_hex:sub(1, 8))
                            return
                        end
                        do
                            if #text > 0 then
                                -- Replay guard (#188). A duplicate is a
                                -- sender retry or a replayed capture:
                                -- ACK it so a genuine retry stops, but
                                -- don't show or process it again. A
                                -- stale message is dropped without ACK.
                                -- The state is written by a timer, after
                                -- the ACK below went out: the write used
                                -- to sit between receiving and ACKing.
                                local verdict = replay.check(candidate.pub_key_hex, plaintext, true)
                                schedule_replay_flush()
                                if verdict ~= "new" then
                                    if verdict == "dup" then
                                        local h = ack_hash_for()
                                        if h then send_ack(h, candidate.pub_key_hex) end
                                    else
                                        ez.log("[DM] Dropped stale DM from "
                                            .. candidate.pub_key_hex:sub(1, 8))
                                    end
                                    return
                                end
                                local sender_name = candidate.name
                                    or candidate.pub_key_hex:sub(1, 8)
                                do
                                    local msg = {
                                        sender_key = candidate.pub_key_hex,
                                        sender_name = sender_name,
                                        text = text,
                                        timestamp = msg_timestamp,
                                        rssi = pkt.rssi,
                                        snr = pkt.snr,
                                        hop_count = pkt.hop_count or (pkt.path and #pkt.path) or 0,
                                        is_self = false,
                                    }

                                    classify_inbound_protocol(msg)
                                    store_message(candidate.pub_key_hex, msg)
                                    -- Don't bump unread for protocol carriers
                                    -- (signal-test pingpong). The conversation
                                    -- index already filters them out of last_msg;
                                    -- bumping unread would make the message list
                                    -- show a phantom "1" badge for every ping
                                    -- during a test.
                                    if not require("services.sharing").is_protocol_message(msg) then
                                        unread[candidate.pub_key_hex] = (unread[candidate.pub_key_hex] or 0) + 1
                                    end
                                    ez.bus.post("dm/message", msg)
                                end

                                -- Receiving a DM proves the sender has our
                                -- pubkey (they did ECDH with it). Record it
                                -- so our next outbound DM to this contact
                                -- can skip the auto-advert.
                                if contacts_svc.is_contact(candidate.pub_key_hex) then
                                    contacts_svc.set_known_by(candidate.pub_key_hex, true)
                                end

                                -- MeshCore-compliant ACK: hash the
                                -- inner plaintext (which after the
                                -- trailing-zero strip is exactly
                                -- timestamp + flags + text that the
                                -- sender encrypted) keyed by the
                                -- sender's pubkey.
                                --
                                -- For FLOOD-routed TXT_MSGs, echo the
                                -- ACK inside a PATH_RETURN so the
                                -- sender also learns a return path
                                -- through the hop chain we received.
                                -- For DIRECT (already has a path),
                                -- a plain 4-byte ACK is enough.
                                local ack_hash = ack_hash_for()
                                if ack_hash then
                                    if pkt.route_type == ROUTE_FLOOD or pkt.route_type == 0 then  -- 0 = TRANSPORT_FLOOD (scoped)
                                        send_path_return(
                                            candidate.pub_key_hex,
                                            enc,
                                            pkt.path or "",
                                            pkt.path_hash_size,
                                            ack_hash
                                        )
                                    else
                                        send_ack(ack_hash, candidate.pub_key_hex)
                                    end
                                end
                                return
                            end
                        end
                    end
                end
            end

            -- All candidates had matching src_hash but none produced a
            -- valid MAC+plaintext. That can happen when the true
            -- sender's pubkey hash-collides with one we know on the
            -- first byte, so stash for retry once we learn the actual
            -- sender. Hash-collision on one byte is 1-in-256, so this
            -- path is uncommon but not exotic.
            stash_pending(src_hash, encrypted, pkt.rssi, pkt.snr)
        end)
    end)

    -- React to new contacts: the user may have just added the sender we
    -- were sitting on ciphertext for. Drain the pending buffer against
    -- the new contact's pubkey — inside a coroutine because the decrypt
    -- path yields.
    -- Retry pending ciphertexts when a peer's pubkey is learned from an
    -- ADVERT. Only signature-verified ADVERTs count: an unsigned one
    -- could name any pubkey.
    ez.bus.subscribe("mesh/node_discovered", function(_topic, node)
        if not node or node.sig_valid ~= true or not node.pub_key_hex then return end
        if pending.count == 0 then return end
        spawn(function()
            local promoted = retry_pending_for_pubkey(node.pub_key_hex)
            if promoted > 0 then
                ez.log("[DM] Retroactively delivered " .. promoted
                    .. " DM(s) from " .. node.pub_key_hex:sub(1, 8))
            end
        end)
    end)

    ez.bus.subscribe("contacts/changed", function(_topic, pub_key_hex)
        if pub_key_hex and contacts_svc.is_contact(pub_key_hex) then
            spawn(function()
                local promoted = retry_pending_for_pubkey(pub_key_hex)
                if promoted > 0 then
                    ez.log("[DM] Retroactively delivered " .. promoted
                        .. " DM(s) after contact add")
                end
            end)
        end
    end)

    -- Periodic TTL sweep so the pending buffer can't accumulate silently.
    ez.system.set_interval(PENDING_SWEEP_MS, function()
        dm_pending.prune(pending, ez.system.millis())
    end)

    -- TTL sweep for the return-path cache. Drop any entry whose
    -- learned_at is older than RETURN_PATH_TTL_MS so long-running
    -- sessions don't keep routing through stale topology. A fresh
    -- PATH_RETURN on the next DM will repopulate it.
    ez.system.set_interval(RETURN_PATH_SWEEP_MS, function()
        local now = ez.system.millis()
        for k, rp in pairs(return_paths) do
            if (now - (rp.learned_at_ms or 0)) > RETURN_PATH_TTL_MS then
                return_paths[k] = nil
            end
        end
    end)

    -- Retry sweep: per-attempt timeouts are a few seconds on direct
    -- routes, so it runs every second, but only while sends are in
    -- flight (arm_ack_sweep); an idle device keeps no timer.
    ack_sweep = function()
        local now = ez.system.millis()
        -- A frame the radio received but the loop has not read yet may
        -- be the ACK (see dm_wire.sweep_action).
        local rx_waiting = ez.radio and ez.radio.available and ez.radio.available() or false
        local grace = false
        for id, pending in pairs(pending_acks) do
            local elapsed = now - pending.sent_at
            local action = dm_wire.sweep_action(elapsed,
                pending.timeout_ms or ACK_TIMEOUT_FALLBACK, pending.graces, rx_waiting)
            if action == "grace" then
                pending.graces = (pending.graces or 0) + 1
                grace = true
            elseif action == "expired" then
                pending.graces = nil
                if pending.attempt < MAX_RETRIES then
                    -- Retry. If the peer still hasn't proven knowledge
                    -- of our pubkey, each retry also sends an advert —
                    -- cheap and it gives the receiver a second chance
                    -- to learn us in case the first advert was missed.
                    pending.attempt = pending.attempt + 1
                    pending.sent_at = now
                    if pending.msg_ref then
                        pending.msg_ref.status = "pending"
                    end
                    -- transmit() yields at every crypto step, so it
                    -- must run inside a coroutine. Capture the loop
                    -- values so retries fire correctly per-pending.
                    -- Each attempt encodes the retry number into the
                    -- inner plaintext's flags byte, which means the
                    -- expected_ack hash changes per attempt — refresh
                    -- pending.expected_ack when the new packet is built
                    -- so incoming ACKs from the retry match.
                    --
                    -- The auto-advert moved inside the coroutine so we
                    -- can wait_ms between it and the TXT_MSG; without
                    -- that gap the receiver's FLOOD rebroadcast of the
                    -- ADVERT clobbers our follow-up TX. See
                    -- POST_ADVERT_WAIT_MS.
                    local pk, txt, att = pending.pub_key_hex, pending.text, pending.attempt
                    local pending_wire_ts = pending.wire_ts
                    local entry = pending
                    local need_advert = not contacts_svc.is_known_by(pk)
                    -- The last attempt floods when the earlier ones went
                    -- DIRECT: a stale cached path would otherwise make
                    -- every attempt fail the same way. The PATH_RETURN
                    -- for a flooded DM re-learns the current path.
                    local flood_last = att >= MAX_RETRIES and pending.used_direct
                    spawn(function()
                        if need_advert and auto_advert() then
                            wait_ms(POST_ADVERT_WAIT_MS)
                        end
                        local ok, new_ack, direct, tmo = transmit(pk, txt, att, pending_wire_ts, entry, flood_last)
                        -- Time the ACK wait from the actual transmit,
                        -- after any advert gap.
                        entry.sent_at = ez.system.millis()
                        if ok and new_ack then
                            entry.expected_ack = new_ack
                            -- Stays true after a flooded last attempt so a
                            -- final timeout still evicts the stale path.
                            entry.used_direct = direct or flood_last
                            entry.timeout_ms = tmo
                            remember_ack(entry.msg_ref, new_ack)
                        end
                    end)
                    ez.bus.post("dm/status", { pub_key_hex = pending.pub_key_hex, status = "retry", attempt = pending.attempt })
                else
                    -- ACK timeout: message was sent but delivery unconfirmed.
                    -- Conservatively assume the peer no longer has our
                    -- pubkey (e.g. they cleared their node cache or
                    -- rebooted without us as a contact) so the NEXT DM
                    -- to them will re-bundle an advert. Also evict the
                    -- cached return path if this attempt used it —
                    -- odds are good the path has gone stale (dead hop),
                    -- and forcing a FLOOD next time will re-learn via
                    -- the eventual PATH_RETURN.
                    if pending.msg_ref then
                        pending.msg_ref.status = "unconfirmed"
                    end
                    if pending.used_direct then
                        return_paths[pending.pub_key_hex] = nil
                    end
                    pending_acks[id] = nil
                    contacts_svc.set_known_by(pending.pub_key_hex, false)
                    ez.bus.post("dm/status", { pub_key_hex = pending.pub_key_hex, status = "unconfirmed" })
                    schedule_save()
                end
            end
        end
        sweep_timer = nil
        arm_ack_sweep(grace and dm_wire.ACK_GRACE_MS or nil)
    end

    ez.log("[DM] Service initialized")
end

--- Queue a private text message to a hexadecimal public key. Truncates to the transport text limit. Transmission runs asynchronously.
--- @param opts Optional {meta=true} sends the text as a hidden ezOS META request (no history, no ACK retry); protocol tags a service carrier ("ack" = read receipt, also sent as META). on_success() runs after the radio accepts the packet (not after delivery).
--- @return true when queued, false for empty text or an uninitialized mesh; observe dm/status for delivery.
--- @function send(pub_key_hex, text, opts)
function dm.send(pub_key_hex, text, opts)
    pub_key_hex = norm_key(pub_key_hex)
    if not text or #text == 0 then return false end
    if #text > MAX_TEXT then text = text:sub(1, MAX_TEXT) end
    if not ez.mesh.is_initialized() then return false end
    -- opts.meta = true (reactions, live location) and protocol = "ack"
    -- (read receipts) send the text as an ezOS META request instead of a
    -- TXT_MSG: no local bubble, no ACK retry.
    local meta = opts and opts.meta == true

    -- Create the local bubble FIRST and notify the UI so the chat
    -- screen paints the "pending" message on the next frame. Then
    -- hand the expensive half off to a coroutine: X25519 derivation
    -- (first send only), AES + HMAC, packet assembly. Every crypto
    -- step yields onto the AsyncIO worker thread, so the main loop
    -- stays free to draw and handle input while the worker grinds.
    -- Stash the wire timestamp (Unix seconds) the receiver will see
    -- in the inner plaintext alongside the display timestamp. ACK and
    -- reaction match paths both hash against `wire_ts` so the digest
    -- agrees across peers; the millis-based `timestamp` is kept for
    -- ordering / display / dedup.
    local wire_ts = ez.mesh.wire_time()
    local protocol = opts and opts.protocol or nil
    local msg = {
        sender_key  = ez.mesh.get_public_key_hex(),
        sender_name = ez.mesh.get_node_name() or "Me",
        text        = text,
        timestamp   = ez.system.millis(),
        wire_ts     = wire_ts,
        is_self     = true,
        status      = "pending",
        -- `opts.protocol` stamps the outbound carrier (e.g. signal
        -- tester pingpong). Stamping at the send seam means the chat
        -- filters in sharing.is_protocol_message can rely on a real
        -- intent signal instead of guessing from the text.
        protocol    = protocol,
    }
    -- Meta carriers produce no visible local bubble; skip storage + bus
    -- post so the sender's conversation isn't littered with them.
    local stored
    if protocol == "ack" or meta then
        stored = msg
    else
        stored = store_message(pub_key_hex, msg)
        ez.bus.post("dm/message", msg)
    end

    spawn(function()
        -- Auto-advert for first-contact DMs. send_announce itself is
        -- sync (a tiny build + queue_send), so one small blocking
        -- step on the worker trip, but it happens before the longer
        -- X25519 / AES / HMAC sequence and is dwarfed by them.
        --
        -- After queueing the ADVERT, hold the TXT_MSG back via
        -- wait_ms so the receiver has time to receive, rebroadcast,
        -- and finish transmitting before our follow-up TX -- see
        -- POST_ADVERT_WAIT_MS for the airtime/rebroadcast math.
        if contacts_svc.is_contact(pub_key_hex)
                and not contacts_svc.is_known_by(pub_key_hex) then
            if auto_advert() then
                wait_ms(POST_ADVERT_WAIT_MS)
            end
        end

        -- Hidden carriers (reactions, read receipts, live location) go
        -- out as an ezOS META request: MeshCore REQ is relayed like a DM
        -- but never shown as a chat message by stock clients. Peers whose
        -- capability probe found no ezOS are skipped (no airtime wasted);
        -- unknown peers get the request plus a background probe.
        if meta or protocol == "ack" then
            local caps = require("services.peer_caps")
            local support = caps.supports(pub_key_hex, "META")
            if support == nil then caps.ensure(pub_key_hex) end
            if support == false or #text > 170 then return end
            local mesh_req = require("services.mesh_req")
            local ok = mesh_req.request(pub_key_hex, mesh_req.TYPE.META, text)
            if ok and opts and type(opts.on_success) == "function" then
                pcall(opts.on_success)
            end
            return
        end

        local sent, expected_ack, used_direct, timeout_ms = transmit(pub_key_hex, text, 0, wire_ts)
        if not sent then
            if stored then
                stored.status = "failed"
                ez.bus.post("dm/status", {
                    pub_key_hex = pub_key_hex, status = "failed",
                })
                schedule_save()
            end
            return
        end

        -- Fire after the radio queue has accepted the packet; callers
        -- use this to stamp "I have actually attempted delivery" state
        -- they can't safely persist before the spawn started (e.g.
        -- read-receipt dedup). MeshCore ACKs are still asynchronous;
        -- this is "queued for TX", not "delivered". Wrapped in pcall
        -- so a buggy callback can't poison the retry path.
        if opts and type(opts.on_success) == "function" then
            pcall(opts.on_success)
        end

        local ack_setting = contacts_svc.is_ack_enabled(pub_key_hex)
        if ack_setting == false then
            stored.status = "sent"
            ez.bus.post("dm/status", {
                pub_key_hex = pub_key_hex, status = "sent",
            })
            schedule_save()
        else
            local id = next_msg_id
            next_msg_id = next_msg_id + 1
            pending_acks[id] = {
                pub_key_hex  = pub_key_hex,
                text         = text,
                attempt      = 0,
                sent_at      = ez.system.millis(),
                msg_ref      = stored,
                expected_ack = expected_ack,
                used_direct  = used_direct,
                timeout_ms   = timeout_ms,
                wire_ts      = wire_ts,
            }
            remember_ack(stored, expected_ack)
            arm_ack_sweep()
        end
    end)

    -- Return true for callers that check — actual delivery outcome
    -- surfaces asynchronously via the dm/status bus.
    return true
end

--- Return the live message history array for the peer (empty when absent).
--- @function get_history(pub_key_hex)
function dm.get_history(pub_key_hex)
    pub_key_hex = norm_key(pub_key_hex)
    return conversations[pub_key_hex] or {}
end

--- Delete every saved conversation (RAM, flash and SD). Returns true
--- when the empty store was written; false while history is locked.
--- @function clear_all_history()
function dm.clear_all_history()
    if not history_store.is_loaded(STORE) then return false end
    conversations = {}
    unread = {}
    local ok = history_store.clear(STORE)
    ez.bus.post("dm/history_cleared", true)
    return ok
end

--- True once the encrypted history was loaded (false while locked).
--- @function history_loaded()
function dm.history_loaded() return history_store.is_loaded(STORE) end

--- Return the peer unread message count.
--- @function get_unread(pub_key_hex)
function dm.get_unread(pub_key_hex)
    pub_key_hex = norm_key(pub_key_hex)
    return unread[pub_key_hex] or 0
end

--- Delete one message at a one-based history index and schedule persistence. Returns nil, including when not found.
--- @function delete_message(pub_key_hex, index)
function dm.delete_message(pub_key_hex, index)
    pub_key_hex = norm_key(pub_key_hex)
    local h = conversations[pub_key_hex]
    if not h or not h[index] then return end
    table.remove(h, index)
    if #h == 0 then
        conversations[pub_key_hex] = nil
    end
    schedule_save()
end

-- Emit a read receipt for every inbound message in this conversation
-- whose hash hasn't been receipt-sent before. Coalesces multiple
-- unread messages into a single round (one TXT_MSG per unique hash).
--
-- Dedup state lives on the inbound message itself (`msg.receipt_sent`
-- bool, persisted via do_save). The earlier in-RAM-only `_G` cache
-- was reset by every reboot, which re-flooded the channel with one
-- ack per historical inbound message on the next mark_read after
-- boot. Stamping the message + schedule_save survives reboots and
-- still lets repeated mark_read calls (re-entering the conversation)
-- skip cheaply.
--
-- Gated by a global "send_read_rcpt" pref (default off -- read
-- receipts are privacy-sensitive). When off, mark_read is a no-op on
-- the wire -- the existing local "unread = 0" still happens.
local function maybe_send_read_receipts(pub_key_hex)
    if ez.storage.get_pref("send_read_rcpt", "0") ~= "1" then return end
    local h = conversations[pub_key_hex]
    if not h then return end

    local sharing_svc = require("services.sharing")

    -- We need the sender's pubkey (== pub_key_hex for inbound msgs) to
    -- recompute the same hash they'd use locally. Mirrors the formula
    -- used elsewhere for stable per-message tags: first 4 bytes of
    -- sha256([sender_pubkey:32][timestamp:4 LE][text]).
    local function compute_msg_hash(sender_pub_hex, timestamp, text)
        if not sender_pub_hex or #sender_pub_hex ~= 64 then return nil end
        local pk = ez.crypto.hex_to_bytes(sender_pub_hex)
        if not pk or #pk ~= 32 then return nil end
        local ts = math.floor(timestamp or 0)
        -- Low 32 bits: `& 0xFFFFFFFF` is a no-op on the device's 32-bit
        -- integers and masks on 64-bit host Lua (0x100000000 wraps to 0
        -- on the device, so the old `ts + 0x100000000` did nothing).
        local ts_bytes = string.pack("<I4", ts & 0xFFFFFFFF)
        local digest = ez.crypto.sha256(pk .. ts_bytes .. (text or ""))
        return digest and digest:sub(1, 4) or nil
    end

    for _, msg in ipairs(h) do
        if not msg.is_self and not msg.receipt_sent then
            local target_hash = compute_msg_hash(
                pub_key_hex, msg.timestamp, msg.text or "")
            if target_hash then
                local url = sharing_svc.encode_ack(target_hash,
                    sharing_svc.ACK_READ)
                if url then
                    -- Stamp + persist receipt_sent only once dm.send
                    -- confirms the packet was queued on the radio.
                    -- Stamping upfront would burn the slot on a
                    -- mesh-not-initialized cold-boot open (dm.send
                    -- bails synchronously) and never re-attempt.
                    local target = msg
                    spawn(function()
                        dm.send(pub_key_hex, url, {
                            protocol = "ack",
                            on_success = function()
                                target.receipt_sent = true
                                schedule_save()
                            end,
                        })
                    end)
                end
            end
        end
    end
end

--- Clear the peer unread count and send enabled read receipts for eligible incoming messages.
--- @function mark_read(pub_key_hex)
function dm.mark_read(pub_key_hex)
    pub_key_hex = norm_key(pub_key_hex)
    if (unread[pub_key_hex] or 0) > 0 then
        unread[pub_key_hex] = 0
        schedule_save()
    end
    -- Read-receipt emission is independent of the unread counter: a
    -- conversation re-opened with zero unread (the user scrolling
    -- through old messages) still emits receipts for messages that
    -- haven't been receipt-sent before. The in-RAM cache prevents
    -- re-sending on every open.
    maybe_send_read_receipts(pub_key_hex)
end

--- Return the sum of unread counts across conversations.
--- @function get_total_unread()
function dm.get_total_unread()
    local total = 0
    for _, count in pairs(unread) do
        total = total + count
    end
    return total
end

--- Number of encrypted DMs we received but couldn't decrypt because the
--- sender was unknown at arrival time. These are not readable until an
--- ADVERT or contact add reveals the sender's pubkey, at which point they
--- auto-promote into the normal conversation store.
--- @function get_pending_count()
function dm.get_pending_count()
    return pending.count
end

--- Return-path diagnostics: a snapshot of every cached ROUTE_DIRECT
--- path. Each entry has the contact's pub_key_hex, their display name
--- (from the contact list, or the 8-char pubkey prefix if they aren't a
--- contact), the hop count, a human-readable hex-string view of the
--- path, and how long ago the path was learned in milliseconds.
--- @function get_return_paths()
function dm.get_return_paths()
    local out = {}
    local now = ez.system.millis()
    for pk, rp in pairs(return_paths) do
        local contact = contacts_svc.get(pk)
        local hex = ""
        for i = 1, #rp.bytes do
            hex = hex .. string.format("%02X ", rp.bytes:byte(i))
        end
        out[#out + 1] = {
            pub_key_hex = pk,
            name        = contact and contact.name or pk:sub(1, 8),
            hop_count   = #rp.bytes // (rp.hash_size or 1),
            path_hex    = hex:gsub("%s+$", ""),
            age_ms      = now - (rp.learned_at_ms or now),
        }
    end
    table.sort(out, function(a, b) return a.age_ms < b.age_ms end)
    return out
end

--- Force-drop the cached return path for a peer — handy when testing or
--- when a user wants to manually force the next DM back to FLOOD.
--- @function clear_return_path(pub_key_hex)
function dm.clear_return_path(pub_key_hex)
    pub_key_hex = norm_key(pub_key_hex)
    return_paths[pub_key_hex] = nil
end

--- Raw-bytes accessor for sibling services (custom_packets) that want
--- to route their own datagrams through the same cached path. Returns
--- the byte string for ez.mesh.build_packet's `path` argument plus the
--- per-hop hash size for its `path_hash_size` argument, or nil if no
--- path is cached or moving mode says the cached path is too old or was
--- learned too far away (the caller should flood instead). Pass
--- `raw = true` to get the cached path regardless (display only).
--- @function get_return_path_bytes(pub_key_hex, raw)
function dm.get_return_path_bytes(pub_key_hex, raw)
    pub_key_hex = norm_key(pub_key_hex)
    local rp = raw and return_paths[pub_key_hex] or usable_path(pub_key_hex)
    if not rp then return nil end
    return rp.bytes, rp.hash_size or 1
end

-- Internal helpers exposed for sibling services (notably the
-- custom_packets layer) that need the same crypto + candidate search.
-- Sharing the same get_enc_key means secret_cache is a single table
-- across DM and custom packets — first-contact X25519 only happens
-- once per peer. Prefixed with underscore to signal "not for app use".
dm._internal = {
    hex_to_bytes     = hex_to_bytes,
    get_enc_key      = get_enc_key,
    encrypt_then_mac = encrypt_then_mac,
    mac_then_decrypt = mac_then_decrypt,
    build_candidates = build_candidates,
}

--- Group the pending buffer by src_hash for UI display. Returns a list of
--- { src_hash, count, latest_ms } sorted by most recent first. The src_hash
--- is a single byte — far from unique across the mesh, but it's the only
--- identifying info we have before decryption.
--- @function get_pending_summary()
function dm.get_pending_summary()
    local buckets = {}
    for _, p in pairs(pending.entries) do
        local b = buckets[p.src_hash]
        if not b then
            b = { src_hash = p.src_hash, count = 0, latest_ms = 0 }
            buckets[p.src_hash] = b
        end
        b.count = b.count + 1
        if p.received_at_ms > b.latest_ms then
            b.latest_ms = p.received_at_ms
        end
    end
    local out = {}
    for _, b in pairs(buckets) do out[#out + 1] = b end
    table.sort(out, function(a, b) return a.latest_ms > b.latest_ms end)
    return out
end

--- Get list of conversations with last message info, sorted by recency.
--- Signal-test pingpong DMs (sharing kind "sigt") are protocol traffic;
--- they're skipped here so an active test doesn't yank the contact to
--- the top of the chat list every ping cycle or replace the real last
--- message with a "https://ezme.sh/#sigt/..." preview.
--- @function get_conversations()
function dm.get_conversations()
    local sharing = require("services.sharing")
    local result = {}
    for key, msgs in pairs(conversations) do
        local last
        for i = #msgs, 1, -1 do
            if not sharing.is_protocol_message(msgs[i]) then
                last = msgs[i]
                break
            end
        end
        if last then
            local contact = contacts_svc.get(key)
            result[#result + 1] = {
                pub_key_hex = key,
                name = contact and contact.name or key:sub(1, 8),
                last_msg = last,
                unread = unread[key] or 0,
                last_time = last.timestamp or 0,
            }
        end
    end
    table.sort(result, function(a, b) return a.last_time > b.last_time end)
    return result
end


--- @pref late_ack_days
--- String days, default 7; acceptance window for late delivery receipts.

--- @bus dm/history_loaded
--- Encrypted DM history was loaded (at boot or after identity unlock).
--- @payload Number of conversations

--- @bus dm/history_cleared
--- All DM history was deleted from Settings > Storage.
--- @payload true

--- @bus dm/pending
--- Undecryptable inbox count changed.
--- @payload {count}

--- @bus dm/message
--- Visible inbound or outbound message stored.
--- @payload Message record: sender_key, sender_name, text, timestamp, is_self, status; wire_ts and transport metadata when available

--- @bus dm/status
--- Delivery or read status changed.
--- @payload {pub_key_hex, status, attempt?}; other fields depend on transition

--- @pref send_read_rcpt
--- Global read-receipt opt-in, string 0/1, default 0. Independent of delivery ACK tracking.


--- Write pending DM history now instead of after the save delay. Used
--- before power off.
--- @function flush_pending()
function dm.flush_pending()
    if save_timer then
        ez.system.cancel_timer(save_timer)
        save_timer = nil
    end
    if save_dirty then
        save_dirty = false
        do_save()
    end
end

return dm
