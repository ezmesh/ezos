-- Custom packets: P2P firmware-extension layer on MeshCore REQ.
--
-- Frames travel as ezOS REQ datagrams (services/mesh_req, request type
-- 0xE0 = ez.mesh.EZ_REQ.CUSTOM). Stock MeshCore repeaters relay REQ like
-- a DM, FLOOD and DIRECT, so custom packets now reach peers multi-hop;
-- stock clients decrypt nothing they display (unknown request types are
-- ignored upstream).
--
-- REQ data:  [flags:1][subtype:4][app_data:M]   (M <= 165)
--   flags 0x01 REQ_ACK  sender wants delivery confirmation. The
--                       receiver answers with a RESPONSE (body "\1")
--                       when its handler accepted the frame; a refused
--                       frame gets no answer and the sender reports
--                       custom/undelivered after its retries.
--
-- Transition: older ezOS firmware sent the same frame as RAW_CUSTOM
-- (0x0F): [dest_hash:1][src_hash:1][MAC:2][ciphertext] with plaintext
-- [frame_len:2 LE][flags:1][subtype:4][app_data] and flags 0x02 IS_ACK
-- for ACK frames carrying a 4-byte hash of the acked frame. Those are
-- still received and acked the old way, but nothing new is sent as
-- RAW_CUSTOM.
--
-- `subtype` is four ASCII bytes chosen by the app (examples: "PING",
-- "PONG", "GPS\0", "FILE", "SIGT"). Handlers are registered per-subtype.
--
-- Reliability is opt-in per send(): {ack = true} retries twice on a
-- 15 s timeout and fires custom/delivered or custom/undelivered.

local dm = require("services.direct_messages")
local mesh_req = require("services.mesh_req")

local M = {}

local PAYLOAD_RAW_CUSTOM = 0x0F
local ROUTE_FLOOD  = 1
local ROUTE_DIRECT = 2
local HEADER_SIZE  = 2           -- dest_hash + src_hash
local MAC_SIZE     = 2
local LEN_SIZE     = 2           -- uint16 LE frame length prefix
local FLAGS_SIZE   = 1
local SUBTYPE_SIZE = 4
local MIN_FRAME    = LEN_SIZE + FLAGS_SIZE + SUBTYPE_SIZE  -- 7
local MAX_DATA     = 165         -- mesh_req.MAX_DATA - flags - subtype

local FLAG_REQ_ACK    = 0x01
local FLAG_IS_ACK     = 0x02
local ACK_HASH_SIZE   = 4
local ACK_TIMEOUT_MS  = 15000
local ACK_MAX_RETRIES = 2

-- Registered handlers keyed by their 4-byte subtype tag. A subtype
-- can also have metadata (id, label) for UIs that list installed
-- handlers, but only `subtype` and `on_receive` are required.
local handlers = {}
local initialized = false


-- Stable 4-byte hash tag over the exact inner bytes both sender and
-- receiver see (before AES-ECB padding on send, after strip-to-
-- frame_len on receive). Unkeyed SHA-256 truncated — the hash only
-- needs to be unique-enough within the peer+timeout window, which a
-- few minutes of traffic from one node isn't going to collide.
local function compute_ack_hash(inner_bytes)
    return ez.crypto.sha256(inner_bytes):sub(1, ACK_HASH_SIZE)
end

local function assert_subtype(s)
    assert(type(s) == "string" and #s == SUBTYPE_SIZE,
        "custom_packets: subtype must be exactly 4 bytes, got "
            .. tostring(s and #s or "nil"))
end

--- Register a handler for a subtype. Idempotent — reregistering the
--- same subtype replaces the existing handler (convenient during
--- hot-reload development).
--- Required fields: subtype (4-byte string), on_receive.
--- Optional: id, label — purely descriptive.
--- on_receive signature: function(sender_pub_hex, data_bytes, meta)
---   meta = { rssi, snr, hop_count, name }
--- @function register(app)
function M.register(app)
    assert(type(app) == "table", "register: expected table")
    assert_subtype(app.subtype)
    assert(type(app.on_receive) == "function", "register: on_receive required")
    handlers[app.subtype] = app
end

--- Remove the handler registered for the four-byte subtype.
--- @function unregister(subtype)
function M.unregister(subtype)
    assert_subtype(subtype)
    handlers[subtype] = nil
end

--- Return an unordered array of registered application descriptors.
--- @function list()
function M.list()
    local out = {}
    for _, h in pairs(handlers) do out[#out + 1] = h end
    return out
end

-- Legacy RAW_CUSTOM sender, kept only to ACK frames from older ezOS
-- firmware (IS_ACK). Yields on crypto; must run inside a coroutine.
local function legacy_send(pub_key_hex, subtype, data, flags)
    if not ez.mesh.is_initialized() then return false end
    local enc = dm._internal.get_enc_key(pub_key_hex)
    if not enc then return false end

    data = data or ""
    local frame_len = LEN_SIZE + FLAGS_SIZE + SUBTYPE_SIZE + #data
    local inner = string.char(frame_len & 0xFF, (frame_len >> 8) & 0xFF, flags) .. subtype .. data

    local encrypted = dm._internal.encrypt_then_mac(enc.secret, enc.key, inner)
    if not encrypted then return false end
    local pub = dm._internal.hex_to_bytes(pub_key_hex)
    if not pub then return false end
    local payload = string.char(pub:byte(1), ez.mesh.get_path_hash()) .. encrypted

    local path, hash_size = dm.get_return_path_bytes(pub_key_hex)
    local route = (path and #path > 0) and ROUTE_DIRECT or ROUTE_FLOOD
    local pkt = ez.mesh.build_packet(route, PAYLOAD_RAW_CUSTOM, payload, path, hash_size)
    return pkt ~= nil and ez.mesh.queue_send(pkt)
end

local function tag_bytes(tag)
    return string.char(tag & 0xFF, (tag >> 8) & 0xFF, (tag >> 16) & 0xFF, (tag >> 24) & 0xFF)
end

-- Sends one REQ attempt. For acked sends, on_response / on_timeout
-- drive the retry chain below.
local function req_send(pub_key_hex, subtype, data, flags, zero_hop, on_response, on_timeout)
    local body = string.char(flags) .. subtype .. (data or "")
    return mesh_req.request(pub_key_hex, mesh_req.TYPE.CUSTOM, body, {
        zero_hop = zero_hop,
        timeout_ms = ACK_TIMEOUT_MS,
        on_response = on_response,
        on_timeout = on_timeout,
    })
end

-- Send a custom packet. Yields on crypto.
--
-- opts (optional):
--   ack = true  Request delivery confirmation (a RESPONSE from the
--               receiver). Retries twice on timeout, then fires
--               custom/delivered or custom/undelivered. Returns
--               (true, ack_hash) where ack_hash is the 4-byte tag of
--               the first attempt, echoed in both events.
--   zero_hop = true  Send DIRECT with an empty path: only nodes in radio
--               range process it and no repeater relays it. For tests
--               of the direct radio link (signal test).
--
-- Route: DIRECT along the learned return path when there is one, else
-- FLOOD (relayed by stock repeaters).
local function send_in_coroutine(pub_key_hex, subtype, data, opts)
    opts = opts or {}
    if #(data or "") > MAX_DATA then return false end
    if not opts.ack then
        return (req_send(pub_key_hex, subtype, data, 0, opts.zero_hop)) == true
    end

    local attempts = 0
    local first_hash
    local function attempt()
        local ok, tag = req_send(pub_key_hex, subtype, data, FLAG_REQ_ACK, opts.zero_hop,
            function()
                ez.bus.post("custom/delivered", {
                    pub_key_hex = pub_key_hex, subtype = subtype,
                    ack_hash = first_hash, attempts = attempts,
                })
            end,
            function()
                if attempts < ACK_MAX_RETRIES then
                    attempts = attempts + 1
                    spawn(attempt)
                else
                    ez.bus.post("custom/undelivered", {
                        pub_key_hex = pub_key_hex, subtype = subtype,
                        ack_hash = first_hash, attempts = attempts,
                    })
                end
            end)
        if ok and not first_hash then first_hash = tag_bytes(tag) end
        return ok
    end
    if not attempt() then return false end
    return true, first_hash
end

--- Send private custom-packet data (an ezOS REQ) to pub_key_hex for a four-byte subtype. Survival mode refuses sends. Yields in a coroutine; otherwise spawns work and returns queue acceptance.
--- @param opts Optional {ack=true} requests delivery tracking.
--- @return Boolean acceptance and optional acknowledgement hash (only available in the yielding path).
--- @function send(pub_key_hex, subtype, data, opts)
function M.send(pub_key_hex, subtype, data, opts)
    assert_subtype(subtype)
    -- Power policy: in survival tier, all RAW_CUSTOM senders (ping,
    -- gps share, signal-test, etc.) are blocked to preserve airtime.
    -- DM TXT_MSG traffic is NOT routed through here so the user can
    -- still send / receive direct messages at 4 % battery.
    local ok_pwr, power = pcall(require, "services.power")
    if ok_pwr and power and not power.allow_non_dm() then
        return false, nil
    end
    -- cp.send yields on crypto. If the caller is already inside a
    -- coroutine (from spawn(), async.task(), a packet-bus handler)
    -- we yield in-place so the caller can read the ack_hash
    -- synchronously. If the caller is on the main loop (UI key, timer
    -- one-shot), we auto-spawn so they don't have to wrap every call
    -- in spawn() themselves; the delivered/undelivered bus events
    -- carry enough context (pub_key_hex + subtype + ack_hash) to
    -- correlate from the main loop.
    if coroutine.isyieldable() then
        return send_in_coroutine(pub_key_hex, subtype, data, opts)
    end
    spawn(function() send_in_coroutine(pub_key_hex, subtype, data, opts) end)
    return true
end

-- Runs the subtype handler. Returns true when the frame was accepted
-- (no handler, or the handler did not return false / raise).
local function dispatch(peer_hex, subtype, data, meta)
    local h = handlers[subtype]
    if not (h and h.on_receive) then return true end
    -- Handler can return `false` to refuse the packet, which suppresses
    -- the ACK even if the sender asked for one. File transfer uses this
    -- so "delivered" means the receiver actually accepted the offer.
    local ok, result = pcall(h.on_receive, peer_hex, data, meta)
    if not ok then
        ez.log("[custom_packets] handler " .. tostring(h.id or "?") .. " error: " .. tostring(result))
        return false
    end
    return result ~= false
end

-- Legacy RAW_CUSTOM frame from older ezOS firmware. MAC-verified against
-- each candidate sender before dispatch; ACK requests are answered with
-- a RAW_CUSTOM IS_ACK frame, which is what that firmware waits for.
local function on_legacy_packet(pkt)
    if #pkt.payload < HEADER_SIZE + MAC_SIZE + 16 then return end
    if pkt.payload:byte(1) ~= ez.mesh.get_path_hash() then return end
    local enc_block  = pkt.payload:sub(HEADER_SIZE + 1)
    local candidates = dm._internal.build_candidates(pkt.payload:byte(2))
    if #candidates == 0 then return end
    spawn(function()
        for _, cand in ipairs(candidates) do
            local enc = dm._internal.get_enc_key(cand.pub_key_hex)
            local pt = enc and dm._internal.mac_then_decrypt(enc.secret, enc.key, enc_block)
            if pt and #pt >= MIN_FRAME then
                -- frame_len (LE uint16) excludes the AES zero padding.
                local frame_len = pt:byte(1) + pt:byte(2) * 256
                if frame_len < MIN_FRAME or frame_len > #pt then return end
                local flags   = pt:byte(LEN_SIZE + 1)
                if (flags & FLAG_IS_ACK) ~= 0 then return end  -- we never send legacy acked frames
                local subtype = pt:sub(LEN_SIZE + FLAGS_SIZE + 1, LEN_SIZE + FLAGS_SIZE + SUBTYPE_SIZE)
                local data    = pt:sub(LEN_SIZE + FLAGS_SIZE + SUBTYPE_SIZE + 1, frame_len)
                local accepted = dispatch(cand.pub_key_hex, subtype, data, {
                    rssi = pkt.rssi, snr = pkt.snr, hop_count = pkt.hop_count,
                    name = cand.name, legacy = true,
                })
                if accepted and (flags & FLAG_REQ_ACK) ~= 0 then
                    legacy_send(cand.pub_key_hex, subtype,
                        compute_ack_hash(pt:sub(1, frame_len)), FLAG_IS_ACK)
                end
                return
            end
        end
    end)
end

--- Register the REQ handler for custom frames and keep receiving legacy
--- RAW_CUSTOM frames from older ezOS firmware. Both paths MAC-verify
--- with the sender's shared secret before dispatching to the subtype
--- handler; frames without a handler are dropped silently.
--- @function init()
function M.init()
    if initialized then return end
    initialized = true

    mesh_req.register(mesh_req.TYPE.CUSTOM, function(peer_hex, body, meta)
        if #body < FLAGS_SIZE + SUBTYPE_SIZE then return nil end
        local flags = body:byte(1)
        local subtype = body:sub(2, 1 + SUBTYPE_SIZE)
        local accepted = dispatch(peer_hex, subtype, body:sub(2 + SUBTYPE_SIZE), {
            rssi = meta.rssi, snr = meta.snr, hop_count = meta.hop_count, name = meta.name,
        })
        if accepted and (flags & FLAG_REQ_ACK) ~= 0 then return "\1" end
        return nil
    end)

    ez.bus.subscribe("mesh/packet", function(_topic, pkt)
        if pkt and pkt.payload and pkt.payload_type == PAYLOAD_RAW_CUSTOM then
            on_legacy_packet(pkt)
        end
    end)

    ez.log("[CustomPackets] Service initialized")
end

-- ---------------------------------------------------------------------------
-- Convenience helpers for the built-in demo subtypes. Kept here so any
-- caller (UI, REPL, remote harness) can invoke them with a single call
-- from the main loop.
-- ---------------------------------------------------------------------------

local function random_u32_bytes()
    return ez.crypto.random_bytes(4)
end

--- Send a PING to `pub_key_hex`. The peer's installed PING handler
--- should reply with a PONG carrying the same 4-byte nonce, so the
--- caller can correlate ping -> pong. Returns the nonce so callers can
--- subscribe to the `custom/pong` bus event and match on it.
--- @function ping(pub_key_hex)
function M.ping(pub_key_hex)
    local nonce = random_u32_bytes()
    spawn(function()
        M.send(pub_key_hex, "PING", nonce)
    end)
    return nonce
end

--- Send our current GPS fix (or a synthetic one) to the peer. The
--- inner payload is a fixed-length 12-byte record:
---   [lat_e6:4 LE int32][lon_e6:4 LE int32][alt_m:2 LE int16][sat:1][flags:1]
--- Peers decode with the inverse layout; see register_gps_share() for
--- the reference receiver.
--- @function send_gps(pub_key_hex, fix)
function M.send_gps(pub_key_hex, fix)
    local function pack_i32(v)
        v = v or 0
        if v < 0 then v = v + 0x100000000 end
        return string.char(v & 0xFF, (v >> 8) & 0xFF,
                           (v >> 16) & 0xFF, (v >> 24) & 0xFF)
    end
    local function pack_i16(v)
        v = v or 0
        if v < 0 then v = v + 0x10000 end
        return string.char(v & 0xFF, (v >> 8) & 0xFF)
    end
    fix = fix or {}
    local data = pack_i32(math.floor((fix.lat or 0) * 1e6))
              .. pack_i32(math.floor((fix.lon or 0) * 1e6))
              .. pack_i16(math.floor(fix.alt or 0))
              .. string.char(fix.sats or 0)
              .. string.char(fix.flags or 0)
    spawn(function()
        M.send(pub_key_hex, "GPS\0", data)
    end)
end

--- Register the built-in demo subtypes: PING (auto-reply with PONG),
--- PONG (surface on the bus), and GPS\0 (surface on the bus). Split
--- from init() so an app that doesn't want these can skip them.
--- @function register_demos()
function M.register_demos()
    -- PING: echo the nonce back in a PONG packet.
    M.register({
        id       = "ping",
        label    = "Ping",
        subtype  = "PING",
        on_receive = function(sender_pub, data, meta)
            spawn(function()
                M.send(sender_pub, "PONG", data)
            end)
        end,
    })

    -- PONG: fire a bus event; tests and UIs subscribe to custom/pong.
    M.register({
        id       = "pong",
        label    = "Pong",
        subtype  = "PONG",
        on_receive = function(sender_pub, data, meta)
            ez.bus.post("custom/pong", {
                sender_pub = sender_pub,
                nonce      = data,
                rssi       = meta.rssi,
                snr        = meta.snr,
                name       = meta.name,
            })
        end,
    })

    -- GPS share: decode the 12-byte record and fire custom/gps_fix.
    M.register({
        id       = "gps_share",
        label    = "GPS Share",
        subtype  = "GPS\0",
        on_receive = function(sender_pub, data, meta)
            if #data < 12 then return end
            local function u32(s, o)
                return s:byte(o) + s:byte(o+1) * 256
                     + s:byte(o+2) * 65536 + s:byte(o+3) * 16777216
            end
            local function i32(s, o)
                local v = u32(s, o)
                if v >= 0x80000000 then v = v - 0x100000000 end
                return v
            end
            local function i16(s, o)
                local v = s:byte(o) + s:byte(o+1) * 256
                if v >= 0x8000 then v = v - 0x10000 end
                return v
            end
            ez.bus.post("custom/gps_fix", {
                sender_pub = sender_pub,
                lat        = i32(data, 1) / 1e6,
                lon        = i32(data, 5) / 1e6,
                alt        = i16(data, 9),
                sats       = data:byte(11),
                flags      = data:byte(12),
                rssi       = meta.rssi,
                snr        = meta.snr,
                name       = meta.name,
            })
        end,
    })
end


--- @bus custom/delivered
--- An acknowledged custom packet was delivered.
--- @payload {pub_key_hex, subtype, ack_hash, attempts}

--- @bus custom/undelivered
--- Delivery retries were exhausted.
--- @payload {pub_key_hex, subtype, ack_hash}

--- @bus custom/pong
--- Demo ping response received.
--- @payload {sender_pub, nonce, rssi, snr, name}

--- @bus custom/gps_fix
--- Demo GPS sharing received.
--- @payload {sender_pub, lat, lon, alt, sats, flags, rssi, snr, name}

return M
