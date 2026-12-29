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
-- `subtype` is four ASCII bytes chosen by the app (examples: "PING",
-- "PONG", "GPS\0", "FILE", "SIGT"). Handlers are registered per-subtype.
--
-- Reliability is opt-in per send(): {ack = true} retries twice on a
-- 15 s timeout and fires custom/delivered or custom/undelivered.

local mesh_req = require("services.mesh_req")

local M = {}

local FLAGS_SIZE   = 1
local SUBTYPE_SIZE = 4
local MAX_DATA     = 165         -- mesh_req.MAX_DATA - flags - subtype

local FLAG_REQ_ACK    = 0x01
local ACK_TIMEOUT_MS  = 15000
local ACK_MAX_RETRIES = 2

-- Registered handlers keyed by their 4-byte subtype tag. A subtype
-- can also have metadata (id, label) for UIs that list installed
-- handlers, but only `subtype` and `on_receive` are required.
local handlers = {}
local initialized = false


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
---   meta = { rssi, snr, hop_count, name, route_type, path, path_hash_size }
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

local function tag_bytes(tag)
    return string.char(tag & 0xFF, (tag >> 8) & 0xFF, (tag >> 16) & 0xFF, (tag >> 24) & 0xFF)
end

-- Sends one REQ attempt. For acked sends, on_response / on_timeout
-- drive the retry chain below.
local function req_send(pub_key_hex, subtype, data, flags, opts, on_response, on_timeout)
    local body = string.char(flags) .. subtype .. (data or "")
    return mesh_req.request(pub_key_hex, mesh_req.TYPE.CUSTOM, body, {
        zero_hop = opts.zero_hop,
        flood = opts.flood,
        scope = opts.scope,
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
--   flood = true  Send FLOOD even when a route to the peer is known;
--               opts.scope picks the region (build_packet scope
--               argument, nil = default). Signal-test flood mode.
--
-- Route: DIRECT along the learned return path when there is one, else
-- FLOOD (relayed by stock repeaters).
local function send_in_coroutine(pub_key_hex, subtype, data, opts)
    opts = opts or {}
    if #(data or "") > MAX_DATA then return false end
    if not opts.ack then
        return (req_send(pub_key_hex, subtype, data, 0, opts)) == true
    end

    local attempts = 0
    local first_hash
    local function attempt()
        local ok, tag = req_send(pub_key_hex, subtype, data, FLAG_REQ_ACK, opts,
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
    -- Power policy: in survival tier, all custom-packet senders (ping,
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

--- Register the REQ handler for custom frames. mesh_req MAC-verifies
--- with the sender's shared secret before the frame is dispatched to the
--- subtype handler; frames without a handler are dropped silently.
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
            route_type = meta.route_type, path = meta.path, path_hash_size = meta.path_hash_size,
        })
        if accepted and (flags & FLAG_REQ_ACK) ~= 0 then return "\1" end
        return nil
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
        -- Low 32 bits; see sharing.lua pack_i32_le for why not `+ 2^32`.
        return string.pack("<I4", (v or 0) & 0xFFFFFFFF)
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
            -- Only saved contacts get an answer, so a stranger cannot
            -- make this node transmit on demand.
            local ok, contacts = pcall(require, "services.contacts")
            if not (ok and contacts.is_contact and sender_pub
                    and (contacts.is_contact(sender_pub)
                         or contacts.is_contact(sender_pub:lower())
                         or contacts.is_contact(sender_pub:upper()))) then
                return
            end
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
                -- Signed on both integer widths (0x100000000 wraps to 0
                -- on the device, so subtracting it did nothing).
                return (string.unpack("<i4", s, o))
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
