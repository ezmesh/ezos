-- Push-to-talk between nearby devices (issue #260).
--
-- Voice rides the ESP-NOW local link (services/local_link, app id 3), so
-- it is encrypted and authenticated with the session keys derived from
-- the MeshCore identities. Only an explicit session is used: open(pub)
-- picks one contact, and frames from any other session are ignored.
--
-- Half duplex. Audio from the peer marks the floor busy; talk_start()
-- refuses while it is (status "busy"). A frame arriving while we talk is
-- counted as a collision and dropped. The floor frees on an END frame or
-- after FLOOR_MS without audio.
--
-- Power: the mic codec is only powered between talk_start() and
-- talk_stop() (ez.voice.tx_start / tx_stop). While a PTT session is open
-- the WiFi radio stays on (link hold "ptt") and the display wakelock
-- "ptt" keeps the idle ladder at stage 0; close() releases both.
--
-- App 3 payloads:
--   AUDIO 1  [seq:2 LE][adpcm frame]   40 ms of 16 kHz audio per frame
--   END   2  [seq:2 LE]                talker released the key
--   PING  3  [t:4 LE]                  keepalive / round-trip probe
--   PONG  4  [t:4 LE]                  echo of a PING

local link = require("services.local_link")

local M = {}

local T_AUDIO, T_END, T_PING, T_PONG = 1, 2, 3, 4
local FRAME_SAMPLES = 640       -- 40 ms at 16 kHz
local PUMP_MS       = 20
local FLOOR_MS      = 600
local KEEPALIVE_MS  = 20000
local GAIN_DB       = 24

local st = {
    peer = nil,          -- pub key hex of the PTT partner
    talking = false,
    peer_talking = false,
    seq = 0,
    end_seq = nil,       -- seq of the peer's last END; older audio is stale
}
local counters = { tx_sent = 0, tx_busy = 0, collisions = 0, rtt_ms = nil }
local pump_timer, floor_timer, keep_timer = nil, nil, nil
local capture = nil      -- test hook: received frames are kept here

local function u16(n) return string.char(n & 0xFF, (n >> 8) & 0xFF) end
local function u32(n)
    return string.char(n & 0xFF, (n >> 8) & 0xFF, (n >> 16) & 0xFF, (n >> 24) & 0xFF)
end
local function rd16(s, i) return s:byte(i) | (s:byte(i + 1) << 8) end
local function rd32(s, i) return rd16(s, i) | (rd16(s, i + 2) << 16) end

local function post()
    ez.bus.post("ptt/state", { peer = st.peer, talking = st.talking,
                               peer_talking = st.peer_talking })
end

local function wakelock(on)
    local ok, screen = pcall(require, "ezui.screen")
    if not ok then return end
    if on then screen.acquire_wakelock("ptt") else screen.release_wakelock("ptt") end
end

local function floor_free()
    if floor_timer then ez.system.cancel_timer(floor_timer); floor_timer = nil end
    if st.peer_talking then
        st.peer_talking = false
        ez.voice.rx_end()
        post()
    end
end

local function on_app(peer, payload)
    if peer ~= st.peer or #payload < 1 then return end
    local t = payload:byte(1)
    if t == T_AUDIO and #payload > 3 then
        if st.talking then
            counters.collisions = counters.collisions + 1
            return
        end
        local seq = rd16(payload, 2)
        -- Audio sent before the peer's END can arrive after it (the END
        -- is sent twice and frames may be reordered). Accepting it would
        -- mark the floor busy again for FLOOR_MS and flip the screen
        -- back to "talking". The sender's seq keeps counting across
        -- transmissions, so a new one is always newer than end_seq.
        -- Only within 2 s of the END: late frames come within ms, and
        -- a peer that rebooted restarts its seq from 0.
        if st.end_seq and ez.system.millis() - st.end_at < 2000 then
            local d = (seq - st.end_seq) & 0xFFFF
            if d == 0 or d >= 0x8000 then return end
        end
        local frame = payload:sub(4)
        ez.voice.rx_push(seq, frame)
        if capture and #capture < 400 then
            capture[#capture + 1] = { seq = seq, t = ez.system.millis(), frame = frame }
        end
        if not st.peer_talking then
            st.peer_talking = true
            post()
        end
        if floor_timer then ez.system.cancel_timer(floor_timer) end
        floor_timer = ez.system.set_timer(FLOOR_MS, function()
            floor_timer = nil
            floor_free()
        end)
    elseif t == T_END then
        if #payload >= 3 then
            st.end_seq, st.end_at = rd16(payload, 2), ez.system.millis()
        end
        floor_free()
    elseif t == T_PING and #payload >= 5 then
        link.send(peer, link.APP_PTT, string.char(T_PONG) .. payload:sub(2, 5))
    elseif t == T_PONG and #payload >= 5 then
        counters.rtt_ms = (ez.system.millis() - rd32(payload, 2)) & 0xFFFFFFFF
    end
end

link.register_app(link.APP_PTT, on_app)

local function pump()
    if not st.talking then return end
    for _ = 1, 8 do
        local f = ez.voice.tx_read(FRAME_SAMPLES)
        if not f then return end
        st.seq = (st.seq + 1) & 0xFFFF
        local ok = link.send(st.peer, link.APP_PTT, string.char(T_AUDIO) .. u16(st.seq) .. f)
        if ok then counters.tx_sent = counters.tx_sent + 1
        else counters.tx_busy = counters.tx_busy + 1 end
    end
end

local function ping()
    if st.peer and link.session(st.peer) then
        link.send(st.peer, link.APP_PTT, string.char(T_PING) .. u32(ez.system.millis()))
    end
end

--- Start a PTT session with contact pub_key_hex; cb(true) or cb(false, err).
--- Keeps the WiFi radio and the display on until close().
--- @function open(pub_key_hex, cb)
function M.open(pub_key_hex, cb)
    pub_key_hex = pub_key_hex:upper()
    if st.peer and st.peer ~= pub_key_hex then M.close() end
    st.peer = pub_key_hex
    st.end_seq = nil
    if not link.hold("ptt") then
        if cb then cb(false, "radio") end
        return
    end
    wakelock(true)
    if not keep_timer then keep_timer = ez.system.set_interval(KEEPALIVE_MS, ping) end
    link.connect(pub_key_hex, function(s, err)
        if st.peer ~= pub_key_hex then return end
        if s then ping() end
        post()
        if cb then cb(s ~= nil, err) end
    end)
end

--- End the PTT session: stop talking, release the radio and wakelock.
--- @function close()
function M.close()
    if not st.peer then return end
    M.talk_stop()
    floor_free()
    ez.voice.rx_reset()
    if keep_timer then ez.system.cancel_timer(keep_timer); keep_timer = nil end
    st.peer = nil
    wakelock(false)
    link.release("ptt")
    post()
end

--- Begin transmitting. Returns true, or false and "no session" / "busy"
--- (peer holds the floor) / "mic".
--- @function talk_start(opts)
function M.talk_start(opts)
    if st.talking then return true end
    if not st.peer or not link.session(st.peer) then return false, "no session" end
    if st.peer_talking then return false, "busy" end
    if not ez.voice.tx_start({ gain_db = GAIN_DB,
                               test_tone_hz = opts and opts.test_tone_hz }) then
        return false, "mic"
    end
    st.talking = true
    pump_timer = ez.system.set_interval(PUMP_MS, pump)
    post()
    return true
end

--- Stop transmitting, power the mic down and release the floor.
--- @function talk_stop()
function M.talk_stop()
    if not st.talking then return end
    pump()
    st.talking = false
    if pump_timer then ez.system.cancel_timer(pump_timer); pump_timer = nil end
    ez.voice.tx_stop()
    -- END is tiny; send it twice in case one is lost. The floor timeout
    -- on the other side covers losing both.
    local f = string.char(T_END) .. u16(st.seq)
    link.send(st.peer, link.APP_PTT, f)
    link.send(st.peer, link.APP_PTT, f)
    post()
end

--- Current state: {peer, connected, talking, peer_talking}.
--- @function state()
function M.state()
    return { peer = st.peer, connected = st.peer ~= nil and link.session(st.peer) ~= nil,
             talking = st.talking, peer_talking = st.peer_talking }
end

--- Counters: ez.voice.stats() plus tx_sent, tx_busy, collisions and the
--- last keepalive round trip (rtt_ms).
--- @function stats(reset)
function M.stats(reset)
    local s = ez.voice.stats(reset)
    for k, v in pairs(counters) do s[k] = v end
    if reset then counters = { tx_sent = 0, tx_busy = 0, collisions = 0 } end
    return s
end

--- Send one PING now (the PONG updates stats().rtt_ms).
--- @function ping()
M.ping = ping

--- Test hook: start (true) or stop (false) keeping received frames, up
--- to 400; returns the frames kept so far as {seq, t, frame}.
--- @function capture(on)
function M.capture(on)
    local out = capture
    if on then capture = {} elseif on == false then capture = nil end
    return out
end

--- @bus ptt/state
--- PTT state changed (talking, peer talking, session opened or closed).
--- @payload {peer, talking, peer_talking}

return M
