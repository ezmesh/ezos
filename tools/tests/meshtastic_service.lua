-- Host test for lua/services/meshtastic.lua: run
-- `lua tools/tests/meshtastic_service.lua` from the repo root.
-- ez.meshtastic is stubbed: the wire format has its own C++ test
-- (tools/tests/meshtastic/test_wire.cpp). This covers the policy on top:
-- channel prefs, node and message bookkeeping, duplicates, when an ACK or
-- node info goes out, and that nothing is sent off the Meshtastic profile.
package.path = 'lua/?.lua;' .. package.path

local function eq(a, b, what)
    if a ~= b then error((what or '') .. ': ' .. tostring(a) .. ' ~= ' .. tostring(b), 2) end
end

local prefs, now, profile = {}, 1000, "meshtastic"
local sent, events, next_decode, files, keys_seen = {}, {}, nil, {}, nil
local B64 = { ["AQ=="] = "\1", ["c2VjcmV0c2VjcmV0c2VjcmV0"] = "secretsecretsecret" }
local B64R = {}
for k, v in pairs(B64) do B64R[v] = k end

_G.ez = {
    storage = {
        get_pref = function(k, d) local v = prefs[k]; if v == nil then return d end; return v end,
        set_pref = function(k, v) prefs[k] = v end,
        write_file = function(p, d) files[p] = d; return true end,
        read_file = function(p) return files[p] end,
        exists = function(p) return files[p] ~= nil end,
        remove = function(p) files[p] = nil; return true end,
        rename = function(a, b) files[b], files[a] = files[a], nil; return true end,
    },
    system = { millis = function() return now end },
    radio = { get_profile = function() return profile end },
    mesh = {
        get_node_id = function() return "aabb11223344" end,
        get_node_name = function() return "Test Deck" end,
    },
    bus = {
        post = function(topic, payload) events[#events + 1] = { topic = topic, payload = payload } end,
        subscribe = function() return 1 end,
    },
    crypto = {
        base64_decode = function(s) if B64[s] then return B64[s] end; error("bad base64") end,
        base64_encode = function(s) return B64R[s] or error("no encoding") end,
        random_bytes = function(n) return ("\18\52\86\120"):sub(1, n) end,
    },
    meshtastic = {
        frequency = function(region, preset, channel)
            if region == "EU_868" and preset == "LongTurbo" then return nil end
            return { slot = 1, count = 1, mhz = 869.525, bw = 250, sf = 11, cr = 5,
                     region = region, preset = preset, channel = channel }
        end,
        channel_info = function(c) return { hash = 8, key_len = 16, public = c.psk == "\1" } end,
        decode = function(frame, channels, keys)
            local p = next_decode; p.channels_seen = channels; keys_seen = keys; return p
        end,
        encode = function(p) return "F" end,
        user = function(u) return "U:" .. u.id .. ":" .. u.long_name .. ":" .. u.short_name end,
        routing_ack = function() return "\24\0" end,
        send = function(frame) if profile ~= "meshtastic" then return false end; return true end,
        reset = function() end,
    },
}
-- Record what would be transmitted.
local real_encode = ez.meshtastic.encode
ez.meshtastic.encode = function(p)
    sent[#sent + 1] = p
    return real_encode(p)
end

local mt = require('services.meshtastic')

-- Defaults: EU_868, LongFast, one channel named after the preset with the
-- default key.
eq(mt.region(), "EU_868", 'region'); eq(mt.preset(), "LongFast", 'preset')
local ch = mt.channels()
eq(#ch, 1, 'one channel'); eq(ch[1].name, "LongFast", 'primary name'); eq(ch[1].psk, "\1", 'primary key')
-- The frequency slot hashes the configured primary name: "" = default.
eq(mt.radio_settings().channel, "", 'default channel hashes the preset')

-- Channel pref parsing: bad entries are dropped, list is capped.
local parsed = mt.parse_channels("|AQ==;priv|c2VjcmV0c2VjcmV0c2VjcmV0;broken;x|!!!;toolongname12|AQ==;open|")
eq(#parsed, 3, 'three valid'); eq(parsed[2].name, "priv", 'secondary'); eq(parsed[3].psk, "", 'open channel')
eq(#mt.parse_channels(""), 1, 'empty pref gives the default')
eq(#mt.parse_channels(("a|AQ==;"):rep(12)), 8, 'capped at 8')

-- Adding and removing.
local ok, err = mt.add_channel("priv", "c2VjcmV0c2VjcmV0c2VjcmV0")
eq(ok, true, 'add ' .. tostring(err))
eq(prefs.mt_channels, "|AQ==;priv|c2VjcmV0c2VjcmV0c2VjcmV0", 'pref text')
eq(mt.add_channel("", "AQ=="), false, 'empty name refused')
eq(mt.add_channel("a|b", "AQ=="), false, 'separator refused')
eq(mt.add_channel("ok", "!!!"), false, 'bad key refused')
eq(mt.remove_channel(1), false, 'primary stays')
eq(#mt.channels(), 2, 'two channels')

-- Node number: last 8 hex digits of the MeshCore node id.
eq(mt.node_num(), "11223344", 'node num')

-- Region / preset: refused when the preset does not fit.
eq(mt.configure("EU_868", "LongTurbo"), false, 'turbo does not fit EU_868')
eq(mt.preset(), "LongFast", 'preset unchanged')
eq(mt.configure(nil, "MediumFast"), true, 'medium fast')
eq(mt.channels()[1].name, "MediumFast", 'default channel follows the preset')
mt.configure(nil, "LongFast")

local function frame(p)
    next_decode = p
    mt.on_frame({ profile = "meshtastic", data = "x", rssi = -90, snr = 5 })
end
local function base(over)
    local p = { from = "0a0b0c0d", to = "ffffffff", id = "00000001", broadcast = true,
                hops = 2, want_ack = false, channel = 1, port = 1 }
    for k, v in pairs(over) do p[k] = v end
    return p
end

-- A broadcast text: stored, sanitised, no transmission.
sent, events = {}, {}
frame(base({ text = "caf\xC3\xA9 \xE2\x80\x94 ok" }))
eq(#mt.messages(), 1, 'one message'); eq(mt.messages()[1].text, "caf?? -- ok", 'ascii only')
eq(mt.messages()[1].name, "!0a0b0c0d", 'unnamed sender'); eq(mt.messages()[1].hops, 2, 'hops')
eq(mt.messages()[1].channel, "LongFast", 'channel label'); eq(#sent, 0, 'nothing sent')
eq(events[1].topic, "meshtastic/message", 'message event')
eq(#next_decode.channels_seen, 2, 'both channels offered to the decoder')
eq(next_decode.channels_seen[1].name, "LongFast", 'wire name of the default channel')

-- The same packet again through another repeater: counted, not stored.
frame(base({ text = "again", duplicate = true }))
eq(#mt.messages(), 1, 'duplicate not stored'); eq(mt.stats().duplicates, 1, 'duplicate counted')

-- Node info names the node; later messages use the name.
frame(base({ id = "00000002", port = 4, user = { id = "!0a0b0c0d", long_name = "Alice \xF0\x9F\x90\xB1", short_name = "AL", pki = true } }))
frame(base({ id = "00000003", text = "hi" }))
eq(mt.messages()[2].name, "Alice ????", 'named and sanitised')
eq(mt.nodes()[1].short, "AL", 'short name'); eq(mt.nodes()[1].packets, 3, 'packets counted')

-- Position.
frame(base({ id = "00000004", port = 3, position = { lat = 52.1, lon = 4.3, alt = 7 } }))
eq(mt.nodes()[1].lat, 52.1, 'lat'); eq(#mt.messages(), 2, 'position is not a message')

-- Undecodable frame still shows the node as heard.
frame({ from = "01020304", to = "ffffffff", id = "00000009", broadcast = true })
eq(mt.stats().undecoded, 1, 'undecoded counted'); eq(#mt.nodes(), 2, 'second node')

-- Text for somebody else is not ours to show.
frame(base({ id = "00000005", to = "99999999", broadcast = false, text = "private" }))
eq(#mt.messages(), 2, 'not for us')

-- A direct message with want_ack: stored as DM and acknowledged once, on
-- the channel it came in on, without asking for an ACK back.
sent = {}
frame(base({ id = "000000aa", to = "11223344", broadcast = false, want_ack = true, channel = 2, text = "dm" }))
eq(mt.messages()[3].dm, true, 'dm flag'); eq(#sent, 1, 'one ack')
eq(sent[1].port, 5, 'routing port'); eq(sent[1].request_id, "000000aa", 'acks that id')
eq(sent[1].to, "0a0b0c0d", 'to the sender'); eq(sent[1].channel.name, "priv", 'same channel')
eq(sent[1].want_ack, nil, 'ack does not want an ack'); eq(sent[1].from, "11223344", 'from us')
-- An ACK addressed to us is never acknowledged.
sent = {}
frame(base({ id = "000000ab", to = "11223344", broadcast = false, want_ack = true, port = 5, request_id = "12345678" }))
eq(#sent, 0, 'no ack for an ack')
-- A broadcast with want_ack is not acknowledged either.
frame(base({ id = "000000ac", want_ack = true, text = "bc" }))
eq(#sent, 0, 'no ack for a broadcast')

-- Node info request to us: one reply, then quiet for 5 minutes.
sent = {}
frame(base({ id = "000000b0", to = "11223344", broadcast = false, port = 4, want_response = true, user = { long_name = "Alice", short_name = "AL" } }))
eq(#sent, 1, 'node info reply'); eq(sent[1].port, 4, 'node info port')
eq(sent[1].payload, "U:!11223344:Test Deck:Test", 'our user record')
frame(base({ id = "000000b1", to = "11223344", broadcast = false, port = 4, want_response = true, user = { long_name = "Alice" } }))
eq(#sent, 1, 'rate limited')
now = now + 5 * 60 * 1000
frame(base({ id = "000000b2", to = "11223344", broadcast = false, port = 4, want_response = true, user = { long_name = "Alice" } }))
eq(#sent, 2, 'allowed again')

-- Our own packet coming back from a repeater is ignored.
local before = mt.stats().decoded
frame(base({ from = "11223344", id = "000000c0", text = "echo" }))
eq(mt.stats().decoded, before, 'own echo ignored')

-- Frames posted for another profile are not ours.
next_decode = base({ id = "000000c1", text = "x" })
local count = #mt.messages()
mt.on_frame({ profile = "other", data = "x" })
eq(#mt.messages(), count, 'foreign profile ignored')

-- Sending: node info first, then the text; DMs ask for an ACK.
sent = {}
local ok2, id = mt.send_text("hello")
eq(ok2, true, 'sent'); eq(id, "12345678", 'packet id from the RNG')
eq(#sent, 2, 'node info + text'); eq(sent[1].port, 4, 'node info first'); eq(sent[1].to, nil, 'broadcast')
eq(sent[2].port, 1, 'text'); eq(sent[2].payload, "hello", 'payload'); eq(sent[2].want_ack, false, 'no ack on broadcast')
eq(mt.messages()[#mt.messages()].mine, true, 'own message stored')
sent = {}
mt.send_text("again", { to = "0a0b0c0d", channel = 2 })
eq(#sent, 1, 'node info not repeated'); eq(sent[1].want_ack, true, 'dm wants ack'); eq(sent[1].channel.name, "priv", 'dm channel')
-- Delivery reports for that DM: ACK marks it delivered, NO_CHANNEL (what
-- stock 2.5+ answers to a channel-key DM) marks it refused.
local dm = mt.messages()[#mt.messages()]
eq(mt.routing_error("\24\0"), 0, 'ack reason'); eq(mt.routing_error("\24\6"), 6, 'nak reason')
eq(mt.routing_error("\10\2\1\2\24\5"), 5, 'reason after a route field')
eq(mt.routing_error("\10\2\1\2"), nil, 'route reply only'); eq(mt.routing_error("\24"), nil, 'truncated')
sent = {}
frame(base({ id = "000000d0", to = "11223344", broadcast = false, port = 5, payload = "\24\6", request_id = dm.id }))
eq(dm.status, "rejected", 'refused DM'); eq(dm.error, 6, 'reason kept'); eq(#sent, 0, 'routing reply not acked')
frame(base({ id = "000000d1", to = "11223344", broadcast = false, port = 5, payload = "\24\0", request_id = dm.id }))
eq(dm.status, "delivered", 'acked DM')
now = now + 3 * 3600 * 1000
sent = {}
mt.send_text("later")
eq(#sent, 2, 'node info again after 3 h')
eq(mt.send_text(""), false, 'empty refused')
eq(mt.send_text(("x"):rep(201)), false, 'too long refused')
eq(mt.send_text("x", { channel = 9 }), false, 'unknown channel refused')

-- Off the Meshtastic profile nothing is built or sent, and a frame that
-- wants an ACK gets none.
profile = "meshcore"
sent = {}
eq(mt.send_text("nope"), false, 'refused on MeshCore'); eq(#sent, 0, 'nothing encoded')

-- PKI: a node info with a key is learned and saved; a DM to that node
-- goes out PKI encrypted, preceded once by our node info to it.
profile = "meshtastic"
local K1, K2 = ("k"):rep(32), ("x"):rep(32)
frame(base({ from = "0b0b0b0b", id = "000000e0", port = 4,
             user = { id = "!0b0b0b0b", long_name = "Bob", short_name = "BOB", pki = true, public_key = K1 } }))
local bob
for _, n in ipairs(mt.nodes()) do if n.id == "0b0b0b0b" then bob = n end end
eq(bob.key, K1, 'key learned'); eq(bob.pki, true, 'pki flag')
assert(files[mt.NODES_FILE]:find("0b0b0b0b|BOB|Bob|" .. ("6b"):rep(32), 1, true), 'saved to file')
-- A different key later is not taken over.
frame(base({ from = "0b0b0b0b", id = "000000e1", port = 4,
             user = { id = "!0b0b0b0b", long_name = "Bob", short_name = "BOB", pki = true, public_key = K2 } }))
eq(bob.key, K1, 'first key wins'); eq(bob.key_mismatch, true, 'mismatch noted')
frame(base({ from = "0b0b0b0b", id = "000000e9", port = 4,
             user = { id = "!0b0b0b0b", long_name = "Mallory", short_name = "MAL", pki = true, public_key = K2 } }))
eq(bob.name, "Bob", 'node info with another key does not rename')
-- A channel-key DM from a node whose key we hold is flagged.
frame(base({ from = "0b0b0b0b", id = "000000ea", to = "11223344", broadcast = false, text = "hi?" }))
eq(mt.messages()[#mt.messages()].unverified, true, 'channel-key DM from keyed node flagged')
eq(keys_seen["0b0b0b0b"], K1, 'decoder gets the peer keys')
sent = {}
mt.send_text("secret", { to = "0b0b0b0b" })
eq(#sent, 2, 'node info to the peer, then the DM')
eq(sent[1].port, 4, 'node info'); eq(sent[1].to, "0b0b0b0b", 'addressed'); eq(sent[1].want_response, true, 'asks for theirs')
eq(sent[2].pki_key, K1, 'dm uses PKI'); eq(sent[2].want_ack, true, 'pki dm wants ack')
eq(mt.messages()[#mt.messages()].pki, true, 'stored as PKI')
sent = {}
mt.send_text("again", { to = "0b0b0b0b" })
eq(#sent, 1, 'node info sent once')
-- The peer says it lacks our key: node info goes again next time.
local pdm = mt.messages()[#mt.messages()]
frame(base({ from = "0b0b0b0b", id = "000000e2", to = "11223344", broadcast = false, port = 5,
             payload = "\24\35", request_id = pdm.id }))
eq(pdm.error, 35, 'unknown pubkey nak')
sent = {}
mt.send_text("retry", { to = "0b0b0b0b" })
eq(#sent, 2, 'node info resent after the NAK')
-- An incoming PKI DM (channel 0) is stored as such and acked on the primary channel.
sent = {}
frame(base({ from = "0b0b0b0b", id = "000000e3", to = "11223344", broadcast = false, want_ack = true,
             channel = 0, pki = true, pki_ok = true, text = "pki hi" }))
local last = mt.messages()[#mt.messages()]
eq(last.text, "pki hi", 'pki dm stored'); eq(last.dm, true, 'dm'); eq(last.pki, true, 'pki')
eq(sent[1].port, 5, 'acked'); eq(sent[1].pki_key, nil, 'ack not PKI'); eq(sent[1].channel.name, "LongFast", 'primary channel')
-- No key: channel-key DM, labelled as such.
sent = {}
mt.send_text("plain", { to = "0a0b0c0d" })
eq(sent[1].pki_key, nil, 'no key, channel DM'); eq(mt.messages()[#mt.messages()].pki, false, 'not pki')
-- Saved keys come back after a restart.
mt.clear()
eq(#mt.nodes(), 2, 'named nodes reloaded (Alice, Bob)')
bob = nil
for _, n in ipairs(mt.nodes()) do if n.id == "0b0b0b0b" then bob = n end end
eq(bob.key, K1, 'key reloaded'); eq(bob.name, "Bob", 'name reloaded'); eq(bob.heard_ms, 0, 'not heard since boot')
mt.clear({ saved = true })
eq(#mt.nodes(), 0, 'saved nodes forgotten'); eq(files[mt.NODES_FILE], nil, 'file removed')

-- Message list is capped.
profile = "meshtastic"
for i = 1, 150 do frame(base({ id = string.format("%08x", 0x1000 + i), text = "m" .. i })) end
eq(#mt.messages(), 100, 'capped at 100'); eq(mt.messages()[100].text, "m150", 'newest kept')

-- Node table is capped; the node heard longest ago goes first.
for i = 1, 80 do
    now = now + 1
    frame(base({ from = string.format("%08x", 0x20000000 + i), id = string.format("%08x", 0x5000 + i), port = 3 }))
end
eq(#mt.nodes(), 64, 'capped at 64')
-- Keyed nodes survive a flood of new node numbers.
mt.clear({ saved = true })
frame(base({ from = "0c0c0c0c", id = "00007000", port = 4,
             user = { id = "!0c0c0c0c", long_name = "Carol", short_name = "CAR", pki = true, public_key = K1 } }))
for i = 1, 200 do
    now = now + 1
    frame(base({ from = string.format("%08x", 0x30000000 + i), id = string.format("%08x", 0x8000 + i), port = 3 }))
end
local carol
for _, n in ipairs(mt.nodes()) do if n.id == "0c0c0c0c" then carol = n end end
eq(carol and carol.key, K1, 'keyed node not evicted')
mt.clear({ saved = true })

mt.clear()
eq(#mt.nodes(), 0, 'cleared'); eq(#mt.messages(), 0, 'cleared'); eq(mt.stats().frames, 0, 'cleared')

print('meshtastic service tests passed')
