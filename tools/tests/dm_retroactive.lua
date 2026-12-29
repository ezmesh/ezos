-- Host test for issue #438: when a stashed (undecryptable) DM becomes
-- readable after a contact add, the promotion must send the MeshCore
-- ACK and must go on to promote every other stashed DM from the same
-- peer. A nil send_ack used to raise mid-loop, so no ACK went out and
-- the remaining entries, already claimed as tried, were never retried.
-- Run from the repo root: lua tools/tests/dm_retroactive.lua
package.path = "lua/?.lua;" .. package.path

local PEER = "ab" .. string.rep("11", 31)
local subs, sent, built, stored = {}, {}, {}, {}

-- ez.* stubs: listed functions behave, anything else returns nil.
local function lenient(t)
    return setmetatable(t, { __index = function() return function() return nil end end })
end
local function le32(v)
    return string.char(v % 256, (v >> 8) % 256, (v >> 16) % 256, (v >> 24) % 256)
end
_G.ez = lenient({
    log = function() end,
    bus = lenient({
        subscribe = function(topic, fn) subs[topic] = subs[topic] or {}; table.insert(subs[topic], fn) end,
        post = function(topic, d) if topic == "dm/message" then stored[#stored + 1] = d end end,
    }),
    crypto = lenient({
        sha256 = function(s) return string.rep(string.char(#s % 256), 32) end,
        bytes_to_hex = function(s) return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end,
    }),
    mesh = lenient({
        is_initialized = function() return true end,
        get_nodes = function() return {} end,
        get_node_name = function() return "me" end,
        get_public_key_hex = function() return string.rep("cd", 32) end,
        build_packet = function(route, ptype, payload)
            built[#built + 1] = { route = route, ptype = ptype, payload = payload }
            return "PKT" .. #built
        end,
        queue_send = function(p) sent[#sent + 1] = p; return true end,
    }),
    storage = lenient({
        get_pref = function(_, d) return d end,
        set_pref = function() return true end,
        exists = function() return false end,
        is_sd_available = function() return false end,
    }),
    system = lenient({
        millis = function() return 1000 end,
        get_time_unix = function() return 1700000000 end,
        -- Short one-shots (the 200 ms ACK delay) run at once; the save and
        -- sweep timers are left unfired.
        set_timer = function(ms, fn) if ms <= 200 then fn() end return 1 end,
        set_interval = function() return 1 end,
    }),
    identity = lenient({ history_available = function() return false end }),
    radio = lenient({}),
})

-- Shared-secret crypto stand-ins: the MAC is always "MM" and AES is the
-- identity, so a stashed blob is "MM" .. padded plaintext.
_G.async_x25519_shared_secret = function() return string.rep("s", 32) end
_G.async_hmac_sha256 = function() return "MM" .. string.rep("x", 30) end
_G.async_aes_decrypt = function(_, ct) return ct end
_G.async_aes_encrypt = function(_, pt) return pt end
-- DM HMAC/AES run through the direct bindings; same fakes.
ez.crypto.hmac_sha256 = _G.async_hmac_sha256
ez.crypto.aes128_ecb_decrypt = _G.async_aes_decrypt
ez.crypto.aes128_ecb_encrypt = _G.async_aes_encrypt
_G.spawn = function(fn) local co = coroutine.create(fn); assert(coroutine.resume(co)) end

package.loaded["services.contacts"] = {
    get = function(k) return k == PEER and { name = "Peer", pub_key_hex = PEER } or nil end,
    is_contact = function(k) return k == PEER end,
    get_all = function() return {} end,
    set_known_by = function() end,
    is_known_by = function() return true end,
    is_ack_enabled = function() return true end,
}
package.loaded["services.dm_replay"] = { check = function() return "new" end, load = function() end }
package.loaded["services.mesh_req"] = { register = function() end, TYPE = { META = 1 } }
package.loaded["services.sharing"] = { is_protocol_message = function() return false end }
package.loaded["services.history_store"] = {
    load = function() return nil, "locked" end,
    is_loaded = function() return false end,
    save = function() return false end,
}

-- Capture the service's pending buffer so the test can stash into it.
local dmp = require("services.dm_pending")
local real_new, buf = dmp.new, nil
dmp.new = function() buf = real_new(); return buf end

local dm = require("services.direct_messages")
dm.init()
assert(buf, "pending buffer captured")

local function blob(ts, text)
    local pt = le32(ts) .. string.char(0) .. text
    pt = pt .. string.rep("\0", (16 - #pt % 16) % 16)
    return "MM" .. pt
end
dmp.stash(buf, 0xab, blob(1700000001, "first"), -80, 5, 1000)
dmp.stash(buf, 0xab, blob(1700000002, "second"), -81, 6, 1000)
assert(buf.count == 2)

-- The user adds the sender as a contact.
for _, fn in ipairs(subs["contacts/changed"] or {}) do fn("contacts/changed", PEER) end

local fails = 0
local function check(c, msg) if not c then fails = fails + 1; print("FAIL " .. msg) end end
check(#stored == 2, "both stashed DMs promoted (got " .. #stored .. ")")
local acks = 0
for _, b in ipairs(built) do if b.ptype == 3 and #b.payload == 4 then acks = acks + 1 end end
check(acks == 2, "an ACK built for each promoted DM (got " .. acks .. ")")
check(#sent >= 2, "ACKs queued for transmit (got " .. #sent .. ")")
check(buf.count == 0, "pending buffer drained")
local texts = {}
for _, m in ipairs(stored) do texts[m.text] = m.retroactive end
check(texts.first and texts.second, "promoted messages marked retroactive")

if fails > 0 then print(fails .. " failure(s)"); os.exit(1) end
print("dm_retroactive: all tests passed")
