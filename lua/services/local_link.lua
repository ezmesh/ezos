-- Local link: authenticated sessions between nearby ezOS devices over
-- ESP-NOW (issue #336). Wire format and key schedule: util/local_link_wire.
--
-- The WiFi radio is only on while something needs the link:
--   hold(tag) / release(tag)   keep listening (Nearby screen, armed file
--                              receive, a future push-to-talk screen)
--   an open session            stays up until 60 s without traffic
-- With no hold and no session the radio goes back off, so light sleep is
-- unaffected when the feature is unused.
--
-- Channel: while the station is connected ESP-NOW must use the access
-- point's channel. Otherwise the radio listens on channel 1, and connect()
-- cycles the OPEN through every channel so a peer parked on its AP's
-- channel is still found.
--
-- Sessions are authenticated by the MeshCore identity keys: the keys come
-- from the X25519 shared secret (same ECDH as DMs) plus fresh nonces from
-- both sides, and every DATA frame carries an AES-GCM tag. OPENs are
-- answered only for contacts, or for anyone while a "discoverable" hold is
-- active (Nearby screen); in that case the app shows `code` on both
-- screens before the user adds the contact.
--
-- Apps register an id (1..255) with register_app(id, fn). Payload inside
-- DATA: [app:1][bytes]. App 0 is the link's own control channel.
-- Reserved ids: 1 = Nearby messages (contact cards), 2 = file transfer,
-- 3 = push-to-talk (#260).

local W = require("util.local_link_wire")

local M = {}

M.APP_NEARBY, M.APP_FILE, M.APP_PTT = 1, 2, 3

local SESSION_IDLE_MS = 60000
local SWEEP_MS        = 5000
local HELLO_MS        = 2000
local OPEN_STEP_MS    = 150
local CONNECT_MS      = 6000
local NEARBY_TTL_MS   = 15000
local CTL_PING, CTL_CLOSE = 0, 1
local CHANNELS = { 1, 6, 11, 2, 3, 4, 5, 7, 8, 9, 10, 12, 13 }

local C = {
    sha256  = function(s) return ez.crypto.sha256(s) end,
    gcm_enc = function(k, n, p, a) return ez.crypto.aes_gcm_encrypt(k, n, p, a) end,
    gcm_dec = function(k, n, c, a) return ez.crypto.aes_gcm_decrypt(k, n, c, a) end,
}

local holds = {}            -- tag -> true
local discoverable = {}     -- tag -> true (subset of holds)
local sessions = {}         -- pub hex -> session (the confirmed one)
local by_sid = {}           -- receive sid -> session (incl. unconfirmed)
local pending = {}          -- pub hex -> outbound OPEN state
local nearby = {}           -- pub hex -> {name, mac, rssi, seen, flags}
local apps = {}
local subscribed = false
local sweep_timer, hello_timer = nil, nil
local my_pub = nil

local function now() return ez.system.millis() end
local function hex(b) return ez.crypto.bytes_to_hex(b):upper() end

local function self_pub()
    if not my_pub then my_pub = ez.mesh.get_public_key() end
    return my_pub
end

local function is_contact(pub_hex)
    local ok, contacts = pcall(require, "services.contacts")
    return ok and contacts.is_contact(pub_hex)
end

local function wants_radio()
    return next(holds) ~= nil or next(sessions) ~= nil or next(pending) ~= nil
        or next(by_sid) ~= nil
end

local on_rx

local function ensure_radio()
    if ez.espnow.is_active() then return true end
    local ok, err = ez.espnow.start(1)
    if not ok then
        ez.log("[local_link] start failed: " .. tostring(err))
        return false
    end
    if not subscribed then
        subscribed = true
        ez.bus.subscribe("espnow/rx", function() on_rx() end)
    end
    return true
end

local function stop_timers()
    if sweep_timer then ez.system.cancel_timer(sweep_timer); sweep_timer = nil end
    if hello_timer then ez.system.cancel_timer(hello_timer); hello_timer = nil end
end

local function maybe_stop()
    if wants_radio() then return end
    stop_timers()
    if ez.espnow.is_active() then
        ez.espnow.stop()
        ez.log("[local_link] radio off")
    end
end

local function drop_session(s, why)
    if by_sid[s.recv_sid] == s then by_sid[s.recv_sid] = nil end
    if sessions[s.peer] == s then
        sessions[s.peer] = nil
        ez.bus.post("local_link/closed", { pub_key_hex = s.peer, reason = why })
    end
end

local function sweep()
    sweep_timer = nil
    local t = now()
    for _, s in pairs(by_sid) do
        if t - s.last >= SESSION_IDLE_MS then drop_session(s, "idle") end
    end
    for k, n in pairs(nearby) do
        if t - n.seen > NEARBY_TTL_MS then nearby[k] = nil end
    end
    if wants_radio() then
        sweep_timer = ez.system.set_timer(SWEEP_MS, sweep)
    else
        maybe_stop()
    end
end

local function arm_sweep()
    if not sweep_timer then sweep_timer = ez.system.set_timer(SWEEP_MS, sweep) end
end

local function send_hello()
    local name = ez.mesh.get_node_name and ez.mesh.get_node_name() or ""
    ez.espnow.send(nil, W.hello(self_pub(), name, 0))
end

local function update_hello()
    if next(discoverable) then
        if not hello_timer then
            send_hello()
            hello_timer = ez.system.set_interval(HELLO_MS, send_hello)
        end
    elseif hello_timer then
        ez.system.cancel_timer(hello_timer)
        hello_timer = nil
    end
end

local function new_session(peer_pub, mac, role, keys)
    local s = {
        peer = hex(peer_pub), pub = peer_pub, mac = mac, role = role,
        code = keys.code, tx_seq = 0, win = W.new_window(), last = now(),
        confirmed = false, rssi = nil,
    }
    if role == "a" then
        s.send_key, s.send_sid = keys.k_ab, keys.sid_ab
        s.recv_key, s.recv_sid = keys.k_ba, keys.sid_ba
    else
        s.send_key, s.send_sid = keys.k_ba, keys.sid_ba
        s.recv_key, s.recv_sid = keys.k_ab, keys.sid_ab
    end
    by_sid[s.recv_sid] = s
    arm_sweep()
    return s
end

local function confirm(s)
    if s.confirmed then return end
    s.confirmed = true
    local old = sessions[s.peer]
    if old and old ~= s and by_sid[old.recv_sid] == old then
        by_sid[old.recv_sid] = nil
    end
    sessions[s.peer] = s
    ez.bus.post("local_link/open", { pub_key_hex = s.peer, code = s.code, role = s.role })
end

-- Frames queued in the WiFi driver each hold an internal-RAM buffer
-- (~1.5 KB), and internal RAM is ~35 KB free with WiFi up. Past this many
-- in flight send() reports "busy" so bulk senders back off.
local MAX_INFLIGHT = 4

local function raw_send(s, plain)
    if s.tx_seq >= W.MAX_SEQ then return false, "seq" end
    if ez.espnow.inflight() >= MAX_INFLIGHT then return false, "busy" end
    local seq = s.tx_seq + 1
    local f = W.seal(C, s.send_key, s.send_sid, seq, plain)
    -- GCM on PSRAM data goes through an internal DMA bounce buffer and can
    -- fail transiently when internal RAM is short. Nothing was sent, so
    -- the same seq is reused on the retry.
    if not f then return false, "busy" end
    local ok, err = ez.espnow.send(s.mac, f)
    if ok then
        s.tx_seq = seq
        s.last = now()
    end
    return ok, err
end

-- ---- receive ----------------------------------------------------------

local function handle_hello(f, mac, rssi)
    local h = W.parse_hello(f)
    if not h or h.pub == self_pub() then return end
    local k = hex(h.pub)
    local name = h.name:gsub("[^\32-\126]", "?")
    local fresh = nearby[k] == nil
    nearby[k] = { name = name, mac = mac, rssi = rssi, seen = now(), flags = h.flags }
    if fresh then ez.bus.post("local_link/nearby", { pub_key_hex = k }) end
end

local function handle_open(f, mac)
    local o = W.parse_open(f)
    if not o or o.to ~= self_pub():sub(1, 4) then return end
    local k = hex(o.pub)
    if not is_contact(k) and not next(discoverable) then return end
    -- An OPEN repeated while the initiator hops channels reuses its nonce;
    -- answer each nonce once per second at most.
    local unconfirmed, oldest = 0, nil
    for _, s in pairs(by_sid) do
        if s.peer == k and s.nonce_a == o.nonce_a and now() - s.created < 1000 then
            return
        end
        if not s.confirmed then
            unconfirmed = unconfirmed + 1
            if not oldest or s.last < oldest.last then oldest = s end
        end
    end
    -- Bound the work and memory an OPEN flood can cost.
    if unconfirmed >= 8 and oldest then drop_session(oldest, "evicted") end
    local secret = ez.mesh.calc_shared_secret(o.pub)
    if not secret then return end
    local nonce_b = ez.crypto.random_bytes(16)
    local keys = W.derive(C, secret, o.nonce_a, nonce_b, o.pub, self_pub())
    local s = new_session(o.pub, mac, "b", keys)
    s.nonce_a, s.created = o.nonce_a, now()
    ez.espnow.send(mac, W.accept(C, self_pub(), o.pub, o.nonce_a, nonce_b, keys))
    -- The old session (if any) stays primary until the new one carries
    -- a valid frame, so a replayed OPEN cannot cut a live link.
end

local function handle_accept(f, mac)
    local a = W.parse_accept(f)
    if not a or a.to ~= self_pub():sub(1, 4) then return end
    local k = hex(a.pub)
    local p = pending[k]
    if not p or p.nonce_a ~= a.nonce_a then return end
    local keys = W.derive(C, p.secret, a.nonce_a, a.nonce_b, self_pub(), a.pub)
    if not W.check_confirm(C, keys, a.confirm) then return end
    pending[k] = nil
    if p.timer then ez.system.cancel_timer(p.timer) end
    local s = new_session(a.pub, mac, "a", keys)
    confirm(s)
    raw_send(s, string.char(0, CTL_PING))
    for _, cb in ipairs(p.cbs) do cb(s) end
end

local function handle_data(f, mac, rssi)
    local sid, seq = W.data_header(f)
    local s = sid and by_sid[sid]
    if not s then return end
    local plain = W.unseal(C, s.recv_key, f)
    if not plain or not W.accept_seq(s.win, seq) then return end
    s.last, s.mac, s.rssi = now(), mac, rssi
    confirm(s)
    if #plain < 1 then return end
    local app = plain:byte(1)
    if app == 0 then
        if plain:byte(2) == CTL_CLOSE then drop_session(s, "peer") end
        return
    end
    local fn = apps[app]
    if fn then
        local ok, err = pcall(fn, s.peer, plain:sub(2), s)
        if not ok then ez.log("[local_link] app " .. app .. ": " .. tostring(err)) end
    end
end

on_rx = function()
    for _ = 1, 256 do
        local f, mac, rssi = ez.espnow.recv()
        if not f then return end
        local t = W.frame_type(f)
        if t == W.T_DATA then handle_data(f, mac, rssi)
        elseif t == W.T_HELLO then handle_hello(f, mac, rssi)
        elseif t == W.T_OPEN then handle_open(f, mac)
        elseif t == W.T_ACCEPT then handle_accept(f, mac)
        end
    end
end

-- ---- public API -------------------------------------------------------

--- Keep the radio listening under `tag`. opts.discoverable = true also
--- beacons HELLO every 2 s and accepts sessions from non-contacts.
--- @function hold(tag, opts)
function M.hold(tag, opts)
    tag = tag or "?"
    if not ensure_radio() then return false end
    holds[tag] = true
    discoverable[tag] = (opts and opts.discoverable) or nil
    update_hello()
    arm_sweep()
    return true
end

--- Drop the hold `tag`; the radio turns off once nothing needs it.
--- @function release(tag)
function M.release(tag)
    tag = tag or "?"
    holds[tag], discoverable[tag] = nil, nil
    update_hello()
    maybe_stop()
end

--- True while the ESP-NOW radio is running for the link.
--- @function is_active()
function M.is_active() return ez.espnow.is_active() end

--- Register handler fn(pub_key_hex, payload, session) for app id 1..255.
--- @function register_app(id, fn)
function M.register_app(id, fn)
    assert(type(id) == "number" and id >= 1 and id <= 255, "app id 1..255")
    apps[id] = fn
end

--- Devices heard beaconing in the last 15 s: array of {pub_key_hex,
--- name, rssi, contact}. HELLO beacons are unauthenticated.
--- @function nearby()
function M.nearby()
    local out, t = {}, now()
    for k, n in pairs(nearby) do
        if t - n.seen <= NEARBY_TTL_MS then
            out[#out + 1] = { pub_key_hex = k, name = n.name, rssi = n.rssi,
                              contact = is_contact(k) }
        end
    end
    table.sort(out, function(a, b) return (a.rssi or -127) > (b.rssi or -127) end)
    return out
end

--- Confirmed session with pub_key_hex, or nil.
--- @function session(pub_key_hex)
function M.session(pub_key_hex) return sessions[pub_key_hex] end

--- Open (or reuse) a session with pub_key_hex and call cb(session) or
--- cb(nil, err) after up to opts.timeout_ms (default 6 s).
--- @function connect(pub_key_hex, cb, opts)
function M.connect(pub_key_hex, cb, opts)
    pub_key_hex = pub_key_hex:upper()
    local s = sessions[pub_key_hex]
    if s then cb(s); return end
    if pending[pub_key_hex] then
        table.insert(pending[pub_key_hex].cbs, cb)
        return
    end
    local pub = ez.crypto.hex_to_bytes(pub_key_hex)
    local secret = pub and #pub == 32 and ez.mesh.calc_shared_secret(pub)
    if not secret then cb(nil, "no key"); return end
    if not ensure_radio() then cb(nil, "radio"); return end
    local p = {
        nonce_a = ez.crypto.random_bytes(16), secret = secret, cbs = { cb },
        deadline = now() + ((opts and opts.timeout_ms) or CONNECT_MS), step = 0,
    }
    pending[pub_key_hex] = p
    arm_sweep()
    local frame = W.open(self_pub(), pub, p.nonce_a)
    local st = ez.espnow.status()
    local hop = not st.sta
    local function tick()
        p.timer = nil
        if pending[pub_key_hex] ~= p then return end
        if now() >= p.deadline then
            pending[pub_key_hex] = nil
            for _, f in ipairs(p.cbs) do f(nil, "no answer") end
            maybe_stop()
            return
        end
        p.step = p.step + 1
        if hop then
            ez.espnow.start(CHANNELS[(p.step - 1) % #CHANNELS + 1])
        end
        local n = nearby[pub_key_hex]
        ez.espnow.send(n and n.mac or nil, frame)
        p.timer = ez.system.set_timer(OPEN_STEP_MS, tick)
    end
    tick()
end

--- Send `payload` to app `app` on the session with pub_key_hex.
--- Returns true, or false and "busy" (driver queue full, retry), "closed".
--- @function send(pub_key_hex, app, payload)
function M.send(pub_key_hex, app, payload)
    local s = sessions[pub_key_hex]
    if not s then return false, "closed" end
    if #payload + 1 > W.MAX_PLAIN then return false, "too long" end
    return raw_send(s, string.char(app) .. payload)
end

--- Largest payload send() accepts.
--- @function max_payload()
function M.max_payload() return W.MAX_PLAIN - 1 end

--- Close the session with pub_key_hex (tells the peer).
--- @function close(pub_key_hex)
function M.close(pub_key_hex)
    local s = sessions[pub_key_hex]
    if not s then return end
    raw_send(s, string.char(0, CTL_CLOSE))
    drop_session(s, "local")
    maybe_stop()
end

--- Link counters: ez.espnow.status() plus session and hold counts.
--- @function status()
function M.status()
    local st = ez.espnow.status()
    local n, h = 0, 0
    for _ in pairs(sessions) do n = n + 1 end
    for _ in pairs(holds) do h = h + 1 end
    st.sessions, st.holds = n, h
    st.mac = nil
    return st
end

--- @bus local_link/open
--- A session was confirmed (first authenticated frame).
--- @payload {pub_key_hex, code, role}; code = 6-digit check string

--- @bus local_link/closed
--- A confirmed session ended.
--- @payload {pub_key_hex, reason}; idle / peer / local

--- @bus local_link/nearby
--- A device beaconing HELLO was heard for the first time in 15 s.
--- @payload {pub_key_hex}

return M
