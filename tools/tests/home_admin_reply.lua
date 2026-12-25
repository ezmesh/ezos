-- Run from the repository root: tools/bin/lua32 tools/tests/home_admin_reply.lua
-- services.home_node delivers admin replies from its poll timer. A node
-- whose stored counter is a unix-ms value (above 2^31) answers a stale
-- request with REPLAY; the client must resync and still call back, and
-- an error raised while handling a reply must not stop the poll timer
-- (that left every later request without any callback, not even the
-- timeout). Runs under 32-bit and 64-bit Lua.
package.path = 'lua/?.lua;' .. package.path
local u64 = require('util.u64')

local function eq(a, b, msg)
    if a ~= b then error((msg or '') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a), 2) end
end

local prefs, now_ms, timers, sent, inbox = {}, 1000, {}, {}, {}
local NODE_PUB = string.rep('N', 32)
local MY_PUB = string.rep('M', 32)
local TAG = string.rep('T', 16)

ez = {
    storage = {
        get_pref = function(k, d) local v = prefs[k]; if v == nil then return d end; return v end,
        set_pref = function(k, v) prefs[k] = v end,
        remove_pref = function(k) prefs[k] = nil end,
    },
    system = {
        millis = function() return now_ms end,
        get_time_unix = function() return 0 end,
        set_timer = function(ms, fn) timers[#timers + 1] = { at = now_ms + ms, fn = fn }; return #timers end,
        set_interval = function() return 0 end,
        cancel_timer = function() end,
    },
    bus = { subscribe = function() end, post = function() end },
    wifi = { is_connected = function() return true end },
    net = {
        udp_open = function() return 1 end,
        udp_send = function(_, ip, port, data) sent[#sent + 1] = data; return #data end,
        udp_recv = function() local f = table.remove(inbox, 1); if f then return f, '10.0.0.2' end end,
    },
    mesh = {
        is_initialized = function() return false end,
        get_public_key = function() return MY_PUB end,
        calc_shared_secret = function() return string.rep('S', 32) end,
    },
    crypto = {
        sha256 = function() return string.rep('K', 32) end,
        random_bytes = function(n) return string.rep('R', n) end,
        -- Stand-in AEAD: ciphertext is the plaintext plus a fixed tag.
        aes_gcm_encrypt = function(_, _, pt) return pt .. TAG end,
        aes_gcm_decrypt = function(_, _, ct) if ct:sub(-16) == TAG then return ct:sub(1, -17) end end,
        bytes_to_hex = function(s) return (s:gsub('.', function(c) return string.format('%02X', c:byte()) end)) end,
    },
}

-- Advances the clock, firing due timers (the poll timer re-arms itself).
-- Like the firmware, an error in a timer callback is reported and the
-- timer is dropped rather than aborting the run.
local function run(ms)
    local stop = now_ms + ms
    while true do
        table.sort(timers, function(a, b) return a.at < b.at end)
        local t = timers[1]
        if not t or t.at > stop then break end
        table.remove(timers, 1)
        now_ms = t.at
        local ok, err = pcall(t.fn)
        if not ok then print('timer error: ' .. tostring(err)) end
    end
    now_ms = stop
end

-- Node reply to the request frame `req` (REQ layout from admin_proto.h).
local function resp(req, status, body)
    local ctr = req:sub(17, 24)
    local hdr = 'EA\1\4' .. MY_PUB:sub(1, 8) .. NODE_PUB:sub(1, 4) .. ctr
    return hdr .. string.rep('n', 12) .. string.char(status) .. body .. TAG
end

local hn = require('services.home_node')
hn.init()
local node = { pub = NODE_PUB, pub_hex = string.rep('4e', 32), ip = '10.0.0.2', name = 'home' }
prefs['hc_4e4e4e4e'] = '18'  -- legacy decimal counter far below the node's

-- 1. REPLAY carrying a unix-ms counter (> 2^31), then OK on the resync.
local node_last = u64.new(0x1a2, 0xaebbe840)
local got
hn.request('update status', function(st, body) got = { st, body } end, node)
eq(#sent, 1, 'first frame sent')
inbox[1] = resp(sent[1], hn.ST_REPLAY, u64.pack_le(node_last))
run(1100)
eq(#sent, 2, 'resynced frame sent')
eq(u64.to_hex(u64.unpack_le(sent[2], 17)), u64.to_hex(u64.add_small(node_last, 1)), 'resync counter')
inbox[1] = resp(sent[2], hn.ST_OK, 'ok=1')
run(1100)
assert(got, 'callback after resync')
eq(got[1], hn.ST_OK, 'status'); eq(got[2], 'ok=1', 'body')

-- 2. A callback that raises must not stop the poll timer.
sent = {}
hn.request('status', function() error('boom') end, node)
inbox[1] = resp(sent[1], hn.ST_OK, 'x')
run(1100)
got = nil
hn.request('status', function(st, body) got = { st, body } end, node)
run(30000)  -- no answer: LAN tries, then the (unavailable) mesh fallback
assert(got, 'timeout callback after a failing callback')
eq(got[1], nil, 'timeout status')

-- 3. A frame that raises inside the handler (here: a reply whose callback
-- errors on the timeout path) still leaves later requests working.
got = nil
hn.request('status', function() error('boom2') end, node)
run(30000)
hn.request('status', function(st, body) got = { st, body } end, node)
run(30000)
assert(got, 'timeout callback after a failing timeout callback')
print('home_admin_reply: ok')
