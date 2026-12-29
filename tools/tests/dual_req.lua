-- Host test for services/dual_req: LAN first, mesh fallback with the same
-- payload, per-target path memory, duplicate answers, WiFi off.
-- Run from the repository root: tools/bin/lua32 tools/tests/dual_req.lua
package.path = 'lua/?.lua;' .. package.path

local function eq(a, b, msg)
    if a ~= b then error((msg or '') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a), 2) end
end

local now_ms, timers = 1000, {}
local timer_seq = 0
local wifi, mesh_on = true, true
local lan_sent, lan_inbox = {}, {}
local mesh_sent = {}     -- { peer, type, data, opts, tag }
local cancelled = {}

ez = {
    system = {
        millis = function() return now_ms end,
        set_timer = function(ms, fn)
            timer_seq = timer_seq + 1
            timers[#timers + 1] = { at = now_ms + ms, fn = fn, id = timer_seq, ms = ms }
            return timer_seq
        end,
        cancel_timer = function(id)
            for i, t in ipairs(timers) do
                if t.id == id then table.remove(timers, i); return end
            end
        end,
    },
    wifi = { is_connected = function() return wifi end },
    net = {
        udp_open = function() return 1 end,
        udp_send = function(_, ip, port, data) lan_sent[#lan_sent + 1] = { ip = ip, port = port, data = data }; return #data end,
        udp_recv = function() local f = table.remove(lan_inbox, 1); if f then return f[1], f[2] end end,
    },
    mesh = { is_initialized = function() return mesh_on end },
}
function spawn(fn) fn() end

local next_tag = 100
package.loaded['services.mesh_req'] = {
    MAX_DATA = 170,
    request = function(peer, typ, data, opts)
        next_tag = next_tag + 1
        mesh_sent[#mesh_sent + 1] = { peer = peer, type = typ, data = data, opts = opts, tag = next_tag }
        return true, next_tag
    end,
    cancel = function(tag) cancelled[tag] = true end,
}

local function run(ms)
    local stop = now_ms + ms
    while true do
        table.sort(timers, function(a, b) return a.at < b.at end)
        local t = timers[1]
        if not t or t.at > stop then break end
        table.remove(timers, 1)
        now_ms = t.at
        t.fn()
    end
    now_ms = stop
end

local dual = require('services.dual_req')
local unmatched = {}
dual.register('t', {
    port = 6000, mesh_type = 0xE7,
    lan_key = function(d) return d:match('^R(%w)') end,
    on_datagram = function(d) unmatched[#unmatched + 1] = d end,
})
local target = { id = 'peer1', ip = '10.0.0.5', mesh = 'abcd' }

local function ask(payload, key, opts)
    local got = { n = 0 }
    opts = opts or {}
    opts.key = key
    opts.on_reply = function(d, via) got.n = got.n + 1; got.data, got.via = d, via end
    opts.on_fail = function(r) got.fail = r end
    got.h, got.err = dual.request('t', target, payload, opts)
    return got
end

-- 1. Home WiFi: the LAN answers, the mesh is never used.
local g = ask('Qa', 'a')
eq(#lan_sent, 1, 'lan sent'); eq(lan_sent[1].ip, '10.0.0.5'); eq(lan_sent[1].port, 6000)
lan_inbox[1] = { 'Ra-ok', '10.0.0.5' }
run(200)
eq(g.n, 1, 'one reply'); eq(g.via, 'lan'); eq(g.data, 'Ra-ok'); eq(#mesh_sent, 0, 'no mesh')
eq(dual.last_path('peer1'), 'lan')

-- Unmatched datagrams go to on_datagram.
lan_inbox[1] = { 'INFO', '10.0.0.9' }
run(200)
eq(unmatched[1], 'INFO', 'unmatched datagram')

-- 2. LAN unreachable: after the LAN timeout the same bytes go over the mesh.
lan_sent = {}
g = ask('Qb', 'b')
eq(g.h.via, 'lan')
run(1000)
eq(#mesh_sent, 0, 'mesh not yet')
run(700)
eq(#mesh_sent, 1, 'mesh fallback'); eq(mesh_sent[1].data, 'Qb', 'same payload'); eq(mesh_sent[1].type, 0xE7)
assert(mesh_sent[1].opts.multipart, 'multipart asked')
mesh_sent[1].opts.on_response('Rb-mesh')
eq(g.n, 1); eq(g.via, 'mesh'); eq(g.data, 'Rb-mesh')
-- A late LAN answer to the same request is dropped (dedup).
lan_inbox[1] = { 'Rb-late', '10.0.0.5' }
run(200)
eq(g.n, 1, 'late LAN answer ignored')
eq(dual.last_path('peer1'), 'mesh')

-- 3. The LAN missed: the next request goes straight to the mesh.
lan_sent, mesh_sent = {}, {}
eq(dual.predict(target), 'mesh', 'predict mesh after a LAN miss')
g = ask('Qc', 'c')
eq(g.h.via, 'mesh'); eq(#lan_sent, 0, 'LAN skipped'); eq(#mesh_sent, 1)
mesh_sent[1].opts.on_response('Rc')
eq(g.via, 'mesh')

-- 4. Both paths answer: the LAN reply arrives while the mesh attempt runs;
-- the first one wins, the mesh request is cancelled, the second is dropped.
dual.reset_memory()
lan_sent, mesh_sent = {}, {}
g = ask('Qd', 'd')
run(1600)
eq(#mesh_sent, 1, 'fallback started')
lan_inbox[1] = { 'Rd-lan', '10.0.0.5' }
run(200)
eq(g.n, 1); eq(g.via, 'lan')
assert(cancelled[mesh_sent[1].tag], 'mesh request cancelled')
mesh_sent[1].opts.on_response('Rd-mesh')
eq(g.n, 1, 'mesh duplicate ignored')
eq(dual.last_path('peer1'), 'lan')

-- 5. After the sticky window the LAN is tried again.
lan_sent, mesh_sent = {}, {}
g = ask('Qe', 'e'); run(1600); mesh_sent[1].opts.on_response('Re')
eq(dual.predict(target), 'mesh')
run(dual.MESH_STICKY_MS)
eq(dual.predict(target), 'lan', 'LAN probed again later')

-- 6. A reply rejected by on_reply (fails to authenticate) keeps the request open.
lan_sent, mesh_sent = {}, {}
local seen = 0
dual.request('t', target, 'Qf', { key = 'f',
    on_reply = function(d) seen = seen + 1; if d == 'Rf-bad' then return false end end })
lan_inbox[1] = { 'Rf-bad', '10.0.0.5' }
run(200)
lan_inbox[1] = { 'Rf-good', '10.0.0.5' }
run(200)
eq(seen, 2, 'bad reply rejected, good one delivered')

-- 7. WiFi off: mesh directly.
wifi = false
lan_sent, mesh_sent = {}, {}
g = ask('Qg', 'g')
eq(g.h.via, 'mesh'); eq(#lan_sent, 0)
mesh_sent[1].opts.on_response('Rg'); eq(g.via, 'mesh')
-- The mesh times out: on_fail.
g = ask('Qh', 'h')
mesh_sent[2].opts.on_timeout()
eq(g.fail, 'no answer')

-- 8. No WiFi, no mesh: refused at once.
mesh_on = false
g = ask('Qi', 'i')
eq(g.h, nil); assert(g.err:find('could not send'))

-- 9. Mesh down, LAN silent: a few LAN tries, then on_fail.
wifi = true
lan_sent = {}
g = ask('Qj', 'j')
run(10000)
eq(#lan_sent, 3, 'LAN-only retries'); eq(g.fail, 'no answer')

-- 10. LAN only (no_mesh): never falls back to the mesh.
mesh_on = true
lan_sent, mesh_sent = {}, {}
g = ask('Qk', 'k', { no_mesh = true })
run(10000)
eq(#mesh_sent, 0, 'no mesh for a LAN-only request'); eq(g.fail, 'no answer')

-- 11. Payload too large for the mesh: LAN only.
dual.reset_memory()
lan_sent, mesh_sent = {}, {}
g = ask(string.rep('x', 200), 'l')
run(10000)
eq(#mesh_sent, 0); eq(g.fail, 'no answer')

-- 12. A registered LAN address is used when the target carries none.
dual.set_lan_address('peer2', '10.0.0.7')
lan_sent = {}
dual.request('t', { id = 'peer2', mesh = 'ef' }, 'Qm', { key = 'm', on_reply = function() end })
eq(lan_sent[1] and lan_sent[1].ip, '10.0.0.7', 'registered address')
print('dual_req: ok')

-- Poll rate: with nothing in flight the open socket is polled once a
-- second, not every 100 ms; a new request brings the fast poll back at
-- once, and a datagram nobody asked for is still delivered.
do
    -- End what the earlier cases left waiting on the (fake) mesh, then let
    -- the LAN timeouts and the send hold run out.
    run(30000)
    for _, m in ipairs(mesh_sent) do
        if m.opts and m.opts.on_timeout then pcall(m.opts.on_timeout) end
    end
    run(30000)
    assert(dual._active() == 0, 'no request left in flight')
    local function poll_periods()
        local out = {}
        for _, t in ipairs(timers) do out[#out + 1] = t.ms end
        table.sort(out)
        return table.concat(out, ',')
    end
    assert(poll_periods() == '1000', 'idle poll: ' .. poll_periods())
    local n0 = #unmatched
    lan_inbox[#lan_inbox + 1] = { 'Xpush', '10.0.0.5' }
    run(1000)
    assert(#unmatched == n0 + 1, 'unsolicited datagram delivered within a second')
    local got
    dual.request('t', target, 'Qz', { key = 'z', on_reply = function(d) got = d end })
    assert(poll_periods():find('100', 1, true) and not poll_periods():find('1000', 1, true),
        'request switches to the fast poll: ' .. poll_periods())
    lan_inbox[#lan_inbox + 1] = { 'Rz', '10.0.0.5' }
    run(100)
    assert(got == 'Rz', 'reply seen on the next fast poll')
    run(10000)
    assert(poll_periods() == '1000', 'back to the idle poll: ' .. poll_periods())
end
print('dual_req poll rate: ok')
