-- Host tests for MeshCore TXT_MSG / ACK parsing (services.dm_wire),
-- retroactive-delivery parsing (services.dm_pending) and channel-hash
-- collision handling in services.channels.
-- Run: lua tools/tests/dm_wire.lua (CI uses the 32-bit firmware Lua).
package.path = 'lua/?.lua;' .. package.path
local w = require('services.dm_wire')

local function le32(v)
    return string.char(v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF)
end
local TS = le32(0x01020304)

-- PLAIN, attempt 2, AES zero padding.
local p = w.parse_inner(TS .. string.char(2) .. 'hello' .. string.rep('\0', 6))
assert(p.txt_type == 0 and p.attempt == 2 and p.text == 'hello')
assert(p.timestamp == 0x01020304)
assert(p.hashed == TS .. string.char(2) .. 'hello')

-- Stock retry with attempt >= 4: "\0<attempt>" tail after the text
-- (BaseChatMesh.cpp:477-479). Text and ACK input stop at the NUL.
p = w.parse_inner(TS .. string.char(3) .. 'hi\0' .. string.char(5) .. '\0\0')
assert(p.text == 'hi' and p.attempt == 5)
assert(p.hashed == TS .. string.char(3) .. 'hi')

-- CLI_DATA (txt_type 1): parsed, gets no ACK.
p = w.parse_inner(TS .. string.char(1 << 2) .. 'reply')
assert(p.txt_type == w.TXT_CLI_DATA and w.ack_key_owner(p.txt_type) == nil)

-- SIGNED_PLAIN (txt_type 2): 4-byte signer prefix, text at offset 9,
-- ACK keyed with the receiver's own pubkey (:309).
p = w.parse_inner(TS .. string.char(2 << 2) .. 'ABCD' .. 'room text\0\0')
assert(p.txt_type == w.TXT_SIGNED_PLAIN and p.signer_prefix == 'ABCD')
assert(p.text == 'room text')
assert(p.hashed == TS .. string.char(8) .. 'ABCDroom text')
assert(w.ack_key_owner(w.TXT_PLAIN) == 'sender')
assert(w.ack_key_owner(w.TXT_SIGNED_PLAIN) == 'self')
assert(w.ack_key_owner(w.TXT_CLI_COMMAND) == nil)

-- Too short.
assert(w.parse_inner(TS) == nil)
assert(w.parse_inner(TS .. string.char(8) .. 'AB') == nil)

-- ACK payloads: 4 bytes (ezOS / old firmware) and 6 bytes (v1.19).
local H = '\1\2\3\4'
assert(w.ack_hash_from_payload(H) == H)
assert(w.ack_hash_from_payload(H .. '\5\99') == H)
assert(w.ack_hash_from_payload('\1\2\3') == nil)
-- MULTIPART ACK: [remaining:4|type 3][hash...].
assert(w.ack_hash_from_multipart(string.char(0x13) .. H .. '\0\7') == H)
assert(w.ack_hash_from_multipart(string.char(0x03) .. H) == H)
assert(w.ack_hash_from_multipart(string.char(0x02) .. H) == nil)
assert(w.ack_hash_from_multipart(string.char(0x03) .. '\1\2\3') == nil)

-- Airtime: SF7 / BW 62.5 / CR 4/5 / 16 preamble, 60 bytes ~ 0.2 s;
-- SF12 / BW 125 / CR 4/8 / 8 preamble, 60 bytes ~ 3.8 s (Semtech calculator).
local a7 = w.airtime_ms(60, {spreading_factor = 7, bandwidth = 62.5, coding_rate = 5, preamble_length = 16})
assert(a7 > 180 and a7 < 260, a7)
local a12 = w.airtime_ms(60, {spreading_factor = 12, bandwidth = 125, coding_rate = 8, preamble_length = 8})
assert(a12 > 3700 and a12 < 3900, a12)

-- Timeouts follow companion_radio MyMesh.cpp:875-883, clamped.
assert(w.ack_timeout_ms(500, false) == 8500)
assert(w.ack_timeout_ms(500, true, 2) == 500 + (3000 + 250) * 3)
assert(w.ack_timeout_ms(10, true, 0) == w.MIN_TIMEOUT_MS)
assert(w.ack_timeout_ms(5000, false) == w.MAX_TIMEOUT_MS)

-- Burst sends: queue wait and the peer's reply backlog extend the wait;
-- the cap applies on top of the queue wait.
assert(w.burst_timeout_ms(5000, 0, 0, 800) == 5000)
assert(w.burst_timeout_ms(5000, 1200, 3, 800) == 5000 + 1200 + 2400)
assert(w.burst_timeout_ms(5000, -50, 0, 800) == 5000)
assert(w.burst_timeout_ms(59000, 3000, 10, 800) == w.MAX_TIMEOUT_MS + 3000)

-- Retroactive delivery parse uses the same rules.
local dmp = require('services.dm_pending')
local ts, flags, text, hashed = dmp.parse_plaintext(TS .. string.char(3) .. 'yo\0' .. string.char(4))
assert(ts == 0x01020304 and flags == 3 and text == 'yo' and hashed == TS .. string.char(3) .. 'yo')
assert(dmp.parse_plaintext(TS .. string.char(8) .. 'ABCDsigned') == nil)

-- Channel hash collision: two joined channels share hash 7; the packet
-- belongs to the second one and must still be accepted.
local callback, event
_G.ez = {
    log = function() end,
    storage = {
        get_pref = function(_, d) return d end,
        set_pref = function() return true end,
        remove_pref = function() end,
    },
    crypto = {
        public_channel_key = function() return string.rep('p', 16) end,
        derive_channel_key = function(pw) return (pw .. string.rep('x', 16)):sub(1, 16) end,
        channel_hash = function() return 7 end,
        hmac_sha256 = function(secret) return secret:sub(1, 2) .. string.rep('m', 30) end,
        aes128_ecb_decrypt = function(key)
            return le32(50) .. '\0' .. 'bob: for ' .. key:sub(1, 1)
        end,
    },
    mesh = {
        on_group_packet = function(fn) callback = fn end,
        get_path_hash = function() return 1 end,
        is_initialized = function() return true end,
        get_nodes = function() return {} end,
        get_node_name = function() return 'me' end,
    },
    bus = {
        subscribe = function() end,
        post = function(topic, msg) if topic == 'channel/message' then event = msg end end,
    },
}
local channels = require('services.channels')
channels.init()
channels.join('#Other', 'qq')
callback({channel_hash = 7, sender_hash = 9, data = 'qq' .. string.rep('c', 16)})
assert(event and event.channel == '#Other', 'collision fallthrough')
assert(event.sender_name == 'bob' and event.text == 'for q')
-- No sender in plaintext: neutral label, never a repeater's name, not self.
ez.crypto.aes128_ecb_decrypt = function() return le32(51) .. '\0' .. 'anon text' end
event = nil
callback({channel_hash = 7, sender_hash = 1, data = 'pp' .. string.rep('c', 16)})
assert(event.sender_name == 'Unknown' and event.is_self == false)

-- Retry sweep: the first expiry only starts a grace period, so a loop
-- that was blocked gets one pass to read the ACK out of the radio.
local w = require('services.dm_wire')
assert(w.sweep_action(2999, 3000, nil, false) == 'wait')
assert(w.sweep_action(2999, 3000, nil, true) == 'wait')
assert(w.sweep_action(3000, 3000, nil, false) == 'grace')
assert(w.sweep_action(3000, 3000, 0, true) == 'grace')
assert(w.sweep_action(3250, 3000, 1, false) == 'expired')
-- A frame still unread in the radio extends the grace, but not forever.
assert(w.sweep_action(3250, 3000, 1, true) == 'grace')
assert(w.sweep_action(4000, 3000, w.ACK_GRACE_MAX - 1, true) == 'grace')
assert(w.sweep_action(4000, 3000, w.ACK_GRACE_MAX, true) == 'expired')

print('dm_wire tests passed')
