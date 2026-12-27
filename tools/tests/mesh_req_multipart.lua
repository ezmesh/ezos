-- Host test for multi-part replies in services/mesh_req: REQ trailer,
-- reassembly of missing / reordered parts, selective re-request, old
-- (single-part) responders, and the responder side splitting a reply.
-- Byte layout must match src/mesh/datagram.h (tools/tests/home_link/
-- test_dual_req.cpp checks the C++ side).
-- Run from the repository root: tools/bin/lua32 tools/tests/mesh_req_multipart.lua
package.path = 'lua/?.lua;' .. package.path

local function eq(a, b, msg)
    if a ~= b then error((msg or '') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a), 2) end
end

local now_ms = 1000
local queued = {}        -- plaintexts handed to the radio, with their packet type
local wire = 5000
local PEER = 'aabbcc'

ez = {
    system = { millis = function() return now_ms end, set_interval = function() end },
    mesh = {
        wire_time = function() wire = wire + 1; return wire end,
        is_initialized = function() return true end,
        get_path_hash = function() return 0x11 end,
        build_packet = function(route, ptype, payload) return { ptype = ptype, payload = payload } end,
        queue_send = function(pkt) queued[#queued + 1] = pkt; return true end,
        resp_pack = function(tag, data)
            if #data > 171 then return nil end
            return string.pack('<I4B', tag, #data) .. data
        end,
        -- Lua copies of the src/mesh/datagram.cpp codec (the C++ side is
        -- covered by tools/tests/bindings/tests/mesh_codec.lua).
        req_pack = function(tag, typ, data, multi, mask)
            if #data > 170 then return nil end
            local plain = string.pack('<I4BB', tag, typ, #data) .. data
            if not multi then return plain end
            local ext = mask ~= 0 and string.char(3, mask & 0xFF, mask >> 8) or string.char(1)
            if #plain + #ext > 176 then return plain end
            return plain .. ext
        end,
        req_unpack = function(plain)
            local tag, typ, len = string.unpack('<I4BB', plain)
            local ext = plain:byte(7 + len) or 0
            local mask = 0
            if ext & 2 ~= 0 then mask = plain:byte(8 + len) | (plain:byte(9 + len) << 8) end
            return { tag = tag, type = typ, data = plain:sub(7, 6 + len), multi = ext & 1 ~= 0, mask = mask }
        end,
        resp_part_pack = function(tag, reply, idx)
            local total = math.max(1, (#reply + 167) // 168)
            if total > 16 or idx >= total then return nil end
            local chunk = reply:sub(idx * 168 + 1, (idx + 1) * 168)
            return string.pack('<I4B', tag, #chunk) .. chunk .. string.char(1, idx, total), total
        end,
        resp_unpack = function(plain)
            if #plain < 5 then return nil end
            local tag, len = string.unpack('<I4B', plain)
            if len > 171 or 5 + len > #plain then return nil end
            local r = { tag = tag, data = plain:sub(6, 5 + len) }
            local o = 6 + len
            if #plain >= o + 2 and plain:byte(o) == 1 and plain:byte(o + 2) >= 1
                    and plain:byte(o + 2) <= 16 and plain:byte(o + 1) < plain:byte(o + 2) then
                r.part, r.total = plain:byte(o + 1), plain:byte(o + 2)
            end
            return r
        end,
    },
    bus = { subscribe = function() end },
    log = function() end,
}
function spawn(fn) fn() end

package.loaded['services.direct_messages'] = {
    get_return_path_bytes = function() return nil end,
    _internal = {
        get_enc_key = function() return { secret = 's', key = 'k' } end,
        hex_to_bytes = function() return 'P' end,
        -- Identity "encryption" so the test reads the plaintext back.
        encrypt_then_mac = function(_, _, plain) return plain end,
    },
}

local mr = require('services.mesh_req')

-- Plaintext of the last queued packet (strip dest/src hash bytes).
local function last_plain() return queued[#queued].payload:sub(3) end

-- 1. Requester: trailer present, parts in any order, one missing part is
-- asked for again with a mask, then the reply completes.
local reply = {}
for i = 1, 600 do reply[i] = string.char(32 + i % 90) end
reply = table.concat(reply)
local got, via_meta
local ok, tag = mr.request(PEER, 0xE2, 'FRAME', {
    multipart = true, timeout_ms = 10000,
    on_response = function(d, meta) got = d; via_meta = meta end,
})
assert(ok)
local plain = last_plain()
eq(plain:sub(1, 4), string.pack('<I4', tag), 'tag')
eq(plain:byte(5), 0xE2); eq(plain:byte(6), 5); eq(plain:sub(7, 11), 'FRAME')
eq(plain:byte(12), 0x01, 'multi trailer')

local total
for _, idx in ipairs({ 3, 0, 1 }) do  -- part 2 is lost
    local p
    p, total = mr._part_plain(tag, reply, idx)
    mr.on_path_response(PEER, p .. string.rep('\0', 7), { rssi = -80 })
end
eq(total, 4, 'four parts for 600 bytes')
eq(got, nil, 'incomplete')
now_ms = now_ms + 4100
local before = #queued
mr._sweep(now_ms)
eq(#queued, before + 1, 're-request sent')
local rq = last_plain()
local rtag = string.unpack('<I4', rq)
assert(rtag ~= tag, 're-request has its own tag')
eq(rq:sub(7, 11), 'FRAME', 'same data')
eq(rq:byte(12), 0x03, 'multi + mask'); eq(rq:byte(13) | (rq:byte(14) << 8), 0x0004, 'mask: part 2')
-- The missing part arrives under the re-request's tag.
mr.on_path_response(PEER, (mr._part_plain(rtag, reply, 2)), {})
eq(got, reply, 'reassembled')
eq(via_meta.rssi, -80, 'meta of the first part')
-- Duplicate parts after completion are ignored.
got = nil
mr.on_path_response(PEER, (mr._part_plain(tag, reply, 1)), {})
eq(got, nil, 'late duplicate ignored')

-- 2. An old responder answers with a single plain RESPONSE.
got = nil
ok, tag = mr.request(PEER, 0xE2, 'X', { multipart = true, on_response = function(d) got = d end })
mr.on_path_response(PEER, string.pack('<I4B', tag, 3) .. 'abc' .. string.rep('\0', 8), {})
eq(got, 'abc', 'single reply from an old responder')

-- 3. Parts that never complete: two re-requests, then on_timeout.
local timed_out = false
got = nil
ok, tag = mr.request(PEER, 0xE2, 'Y', { multipart = true, timeout_ms = 10000,
    on_response = function(d) got = d end, on_timeout = function() timed_out = true end })
mr.on_path_response(PEER, (mr._part_plain(tag, reply, 0)), {})
before = #queued
for _ = 1, 20 do now_ms = now_ms + 2000; mr._sweep(now_ms) end
eq(#queued - before, 2, 'two re-requests at most')
assert(timed_out and got == nil, 'timed out')

-- 4. Requests without multipart carry no trailer.
mr.request(PEER, 0xE2, 'Z', {})
eq(#last_plain(), 7, 'no trailer')
-- A full-size payload leaves no room for the trailer: sent without it.
mr.request(PEER, 0xE2, string.rep('d', 170), { multipart = true })
eq(#last_plain(), 176, 'trailer dropped when it does not fit')
assert(not mr.request(PEER, 0xE2, string.rep('d', 171), {}), 'too long refused')

-- 5. Responder: a handler's long reply is split for a multi-part
-- requester; an old requester gets one RESPONSE only when the reply fits.
-- Reload the module so init() subscribes through the capturing bus stub.
local handlers = {}
ez.bus.subscribe = function(topic, fn) handlers[topic] = fn end
package.loaded['services.mesh_req'] = nil
local dm = package.loaded['services.direct_messages']
dm._internal.build_candidates = function() return { { pub_key_hex = PEER, name = 'peer' } } end
dm._internal.mac_then_decrypt = function(_, _, sealed) return sealed end
mr = require('services.mesh_req')
mr.register(0xE5, function() return reply end)
mr.init()
local function inbound(plain)
    local payload = string.char(0x11, 0xAA) .. plain
    while (#payload - 4) % 16 ~= 0 do payload = payload .. '\0' end
    handlers['mesh/packet'](nil, { payload_type = 0, payload = payload, route_type = 2 })
end
queued = {}
inbound(mr._req_plain(900, 0xE5, 'q', true, 0))
eq(#queued, 4, 'four parts sent')
local back = {}
for _, pkt in ipairs(queued) do
    local p = pkt.payload:sub(3)
    local t, d, idx, tot = mr._parse_resp(p)
    eq(t, 900); eq(tot, 4)
    back[idx + 1] = d
end
eq(table.concat(back), reply, 'responder parts reassemble')
-- Selective re-request: only the masked part, from the cache.
queued = {}
inbound(mr._req_plain(901, 0xE5, 'q', true, 0x0002))
eq(#queued, 1, 'one part re-sent')
local _, d1, i1 = mr._parse_resp(queued[1].payload:sub(3))
eq(i1, 1); eq(d1, reply:sub(169, 336))
-- Old requester (no trailer): one RESPONSE only when the reply fits; this
-- one does not, so nothing is sent.
queued = {}
inbound(mr._req_plain(902, 0xE5, 'q', false))
eq(#queued, 0, 'too long for a single reply')
print('mesh_req_multipart: ok')
