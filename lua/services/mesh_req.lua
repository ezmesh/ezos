-- MeshCore REQ / RESPONSE transport for ezOS peer-to-peer data.
--
-- Upstream MeshCore (ripplebiz/MeshCore, src/Mesh.cpp, helpers/BaseChatMesh)
-- carries requests between known peers as PAYLOAD_TYPE_REQ (0x00) and the
-- answers as PAYLOAD_TYPE_RESPONSE (0x01), with the same envelope as a DM:
--   [dest_hash:1][src_hash:1][MAC:2][AES-128-ECB ciphertext]
-- Stock repeaters relay both like any other datagram (FLOOD and DIRECT),
-- and stock companions only answer the request types they know, so an
-- ezOS request reaches the peer multi-hop without ever showing up as a
-- chat message on a stock client.
--
-- ezOS plaintext (codec in src/mesh/datagram.cpp, exposed as
-- ez.mesh.req_pack / req_unpack / resp_pack / resp_unpack):
--   REQ       [tag:4 LE][type:1 0xE0..0xEF][len:1][data]
--   RESPONSE  [tag:4 LE][len:1][data]
-- The tag sits where upstream puts the request timestamp. It is the unix
-- time, bumped so it is strictly increasing per boot, and the response
-- reflects it, which is how answers are matched to requests.
--
-- Replies follow upstream (BaseChatMesh::onPeerDataRecv): a request that
-- arrived by FLOOD is answered with a PATH return carrying the RESPONSE
-- as its extra (type 0x01), so the requester also learns a DIRECT route;
-- one that arrived DIRECT is answered with a RESPONSE datagram, DIRECT
-- when we have a route back, FLOOD otherwise.
--
-- Multi-part replies (src/mesh/datagram.h has the byte layout): a
-- requester that passes opts.multipart appends a trailer byte to the REQ
-- after the data, which older responders read as padding. A responder
-- that understands it answers with RESPONSEs that each carry
-- [0x01][idx][total] after their data, up to MAX_PARTS parts of
-- PART_DATA bytes. The requester reassembles them in any order; when parts
-- stay missing for PART_GAP_MS it asks again with the same data and a
-- mask of the missing parts (new tag, same pending request), at most
-- MAX_REREQ times. A responder without a cached copy runs the handler
-- again, so handlers that answer multi-part requests must give the same
-- bytes for the same data within a minute (the T-Deck side caches its
-- last replies; the home node caches sealed admin replies).
--
-- Trust: every frame is MAC-verified with the X25519 shared secret of a
-- candidate sender before any handler runs. Duplicates (the same flood
-- heard over two paths, or a replay within this boot) are dropped by
-- (peer, tag). The tag guard is in memory only, so a capture replayed
-- after a reboot is accepted once; handlers that change persistent
-- state must have their own replay protection (home-node admin frames
-- carry a counter, file-transfer chunks are idempotent).

local dm = require("services.direct_messages")

local M = {}

local PAYLOAD_REQ      = 0x00
local PAYLOAD_RESPONSE = 0x01
local PAYLOAD_PATH     = 0x08
local ROUTE_FLOOD  = 1
local ROUTE_DIRECT = 2
local ENVELOPE_MIN = 2 + 2 + 16
local SEEN_PER_PEER = 32
local DEFAULT_TIMEOUT_MS = 20000

M.TYPE = ez.mesh.EZ_REQ or { CUSTOM = 0xE0, CAPS = 0xE1, ADMIN = 0xE2, META = 0xE3 }
M.MAX_DATA = 170
M.MAX_REPLY = 171
M.PART_DATA = 168          -- reply bytes per part (171 - 3 trailer bytes)
M.MAX_PARTS = 16
M.MAX_MULTI_REPLY = M.PART_DATA * M.MAX_PARTS
local MAX_PLAIN = 176
local EXT_MULTI, EXT_MASK, RESP_PART = 0x01, 0x02, 0x01
local PART_GAP_MS = 4000
local MAX_REREQ = 2
local REPLY_CACHE_MS = 60000
local REPLY_CACHE_MAX = 4

local handlers = {}      -- [type] = function(from_hex, data, meta) -> reply|nil
-- [tag] = { peer, on_response, deadline, on_timeout, multi, parts, total,
--           tags, ... }; the tags of a multi-part request's re-requests
-- point to the same table.
local pending = {}
local reply_cache = {}   -- { key, at, reply } of recent multi-part replies
local seen = {}          -- [peer_hex] = { tags = {tag=true}, order = {tag,...} }
local last_tag = 0
local initialized = false

-- Tags come from the shared on-air clock (unique, strictly increasing
-- across reboots, see src/mesh/wire_clock.h); last_tag only guards
-- firmware without ez.mesh.wire_time.
local function next_tag()
    local t = ez.mesh.wire_time and ez.mesh.wire_time() or 0
    if t <= last_tag then t = (last_tag + 1) & 0xFFFFFFFF end
    last_tag = t
    return t
end

-- True when (peer, tag) was already accepted this boot; records it otherwise.
local function check_seen(peer, tag)
    peer = peer:lower()
    local s = seen[peer]
    if not s then
        s = { tags = {}, order = {} }
        seen[peer] = s
    end
    if s.tags[tag] then return true end
    s.tags[tag] = true
    s.order[#s.order + 1] = tag
    if #s.order > SEEN_PER_PEER then
        s.tags[table.remove(s.order, 1)] = nil
    end
    return false
end

local function route_for(peer_hex, zero_hop, flood)
    if zero_hop then return ROUTE_DIRECT, nil, nil end
    -- Forced flood ignores any learned route (signal-test flood mode).
    if flood then return ROUTE_FLOOD, nil, nil end
    local path, hash_size = dm.get_return_path_bytes(peer_hex)
    -- An empty path is a direct neighbour: zero-hop DIRECT, as upstream.
    if path then return ROUTE_DIRECT, path, hash_size end
    return ROUTE_FLOOD, nil, nil
end

-- Seals `plain` for `peer_hex` and queues it as `ptype`. Yields on crypto.
-- `scope` is the build_packet scope argument for floods (nil = default
-- region, "" = unscoped, otherwise a region name).
local function seal_and_queue(peer_hex, ptype, plain, route, path, hash_size, scope)
    if not ez.mesh.is_initialized() then return false end
    local enc = dm._internal.get_enc_key(peer_hex)
    if not enc then return false end
    local pub = dm._internal.hex_to_bytes(peer_hex)
    if not pub then return false end
    local sealed = dm._internal.encrypt_then_mac(enc.secret, enc.key, plain)
    if not sealed then return false end
    local payload = string.char(pub:byte(1), ez.mesh.get_path_hash()) .. sealed
    local pkt = ez.mesh.build_packet(route, ptype, payload, path, hash_size, scope)
    return pkt ~= nil and ez.mesh.queue_send(pkt) == true
end

--- RESPONSE plaintext for part idx (0-based) of `reply`, or nil when the
--- reply needs more than MAX_PARTS parts.
--- @function _part_plain(tag, reply, idx)
function M._part_plain(tag, reply, idx)
    local total = math.max(1, (#reply + M.PART_DATA - 1) // M.PART_DATA)
    if total > M.MAX_PARTS or idx >= total then return nil end
    local chunk = reply:sub(idx * M.PART_DATA + 1, (idx + 1) * M.PART_DATA)
    return string.pack("<I4B", tag, #chunk) .. chunk .. string.char(RESP_PART, idx, total), total
end

--- REQ plaintext with the multi-part trailer (mask: parts asked again, 0
--- = all), or without it when it does not fit.
--- @function _req_plain(tag, req_type, data, multi, mask)
function M._req_plain(tag, req_type, data, multi, mask)
    local plain = string.pack("<I4BB", tag, req_type, #data) .. data
    if not multi then return plain end
    local ext = (mask and mask ~= 0) and string.char(EXT_MULTI | EXT_MASK, mask & 0xFF, mask >> 8)
        or string.char(EXT_MULTI)
    if #plain + #ext > MAX_PLAIN then return plain end
    return plain .. ext
end

-- Answers a request. Flooded requests get a PATH return with the
-- response embedded (upstream createPathReturn); others a RESPONSE.
-- `plain` is a prebuilt RESPONSE plaintext (one part of a multi-part reply).
local function send_reply(peer_hex, tag, reply, in_pkt, plain)
    plain = plain or ez.mesh.resp_pack(tag, reply)
    if not plain then
        ez.log("[mesh_req] reply too long for " .. peer_hex:sub(1, 8))
        return false
    end
    local flooded = in_pkt.route_type == ROUTE_FLOOD or in_pkt.route_type == 0
    if flooded then
        local hs = in_pkt.path_hash_size or 1
        local path = in_pkt.path or ""
        local hops = math.min(#path // hs, 63)
        local body = string.char(((hs - 1) << 6) | hops) .. path:sub(1, hops * hs)
            .. string.char(PAYLOAD_RESPONSE) .. plain
        if #body <= 176 then
            return seal_and_queue(peer_hex, PAYLOAD_PATH, body, ROUTE_FLOOD)
        end
    end
    local route, path, hs = route_for(peer_hex, false)
    return seal_and_queue(peer_hex, PAYLOAD_RESPONSE, plain, route, path, hs)
end

local function finish(p)
    for _, t in ipairs(p.tags or {}) do pending[t] = nil end
    if p.tag then pending[p.tag] = nil end
end

--- Splits a RESPONSE plaintext into (tag, data, idx, total); idx / total
--- are nil for a plain single response. nil when malformed.
--- @function _parse_resp(plain)
function M._parse_resp(plain)
    if type(plain) ~= "string" or #plain < 5 then return nil end
    local tag, len = string.unpack("<I4B", plain)
    if len > M.MAX_REPLY or 5 + len > #plain then return nil end
    local data = plain:sub(6, 5 + len)
    local o = 6 + len
    if #plain >= o + 2 and plain:byte(o) == RESP_PART then
        local idx, total = plain:byte(o + 1), plain:byte(o + 2)
        if total >= 1 and total <= M.MAX_PARTS and idx < total then
            return tag, data, idx, total
        end
    end
    return tag, data
end

local function deliver_response(peer_hex, plain, meta)
    local tag, data, idx, total = M._parse_resp(plain)
    if not tag then return false end
    local p = pending[tag]
    -- Keys arrive in either hex case (contacts vs. node list); compare lowered.
    if not p or p.peer ~= peer_hex:lower() then return false end
    if p.multi and idx then
        if p.total and p.total ~= total then return true end  -- inconsistent: ignore
        p.total = total
        if not p.parts[idx] then
            p.parts[idx] = data
            p.got = p.got + 1
        end
        p.meta = p.meta or meta
        if p.got < total then
            -- Keep waiting while parts trickle in.
            local now = ez.system.millis()
            p.gap_at = now + PART_GAP_MS
            if p.deadline - p.gap_at < 0 then p.deadline = p.gap_at + PART_GAP_MS end
            return true
        end
        local buf = {}
        for i = 0, total - 1 do buf[#buf + 1] = p.parts[i] end
        data, meta = table.concat(buf), p.meta
    end
    finish(p)
    if p.on_response then
        local ok, err = pcall(p.on_response, data, meta)
        if not ok then ez.log("[mesh_req] response handler: " .. tostring(err)) end
    end
    return true
end

-- Decrypts an inbound REQ / RESPONSE envelope against every candidate
-- sender. Yields; returns (peer_hex, plaintext, name) or nil.
local function open_envelope(pkt)
    local payload = pkt.payload
    if #payload < ENVELOPE_MIN or (#payload - 4) % 16 ~= 0 then return nil end
    if payload:byte(1) ~= ez.mesh.get_path_hash() then return nil end
    local sealed = payload:sub(3)
    for _, cand in ipairs(dm._internal.build_candidates(payload:byte(2))) do
        local enc = dm._internal.get_enc_key(cand.pub_key_hex)
        if enc then
            local plain = dm._internal.mac_then_decrypt(enc.secret, enc.key, sealed)
            if plain then return cand.pub_key_hex, plain, cand.name end
        end
    end
    return nil
end

local function on_request(pkt)
    local peer, plain, name = open_envelope(pkt)
    if not peer then return end
    local req = ez.mesh.req_unpack(plain)
    if not req then return end  -- upstream request type, not ours
    -- Multi-part trailer right after the data (see the header comment).
    local ext, mask = plain:byte(7 + #req.data) or 0, 0
    if ext & EXT_MASK ~= 0 and #plain >= 9 + #req.data then
        mask = plain:byte(8 + #req.data) | (plain:byte(9 + #req.data) << 8)
    end
    local multi = ext & EXT_MULTI ~= 0
    if check_seen(peer, req.tag) then return end
    local h = handlers[req.type]
    if not h then return end
    local meta = {
        rssi = pkt.rssi, snr = pkt.snr, hop_count = pkt.hop_count,
        name = name, tag = req.tag, route_type = pkt.route_type,
        path = pkt.path, path_hash_size = pkt.path_hash_size,
    }
    meta.multipart = multi
    local key = peer:lower() .. string.char(req.type) .. req.data
    local now = ez.system.millis()
    local reply
    for _, c in ipairs(reply_cache) do
        if c.key == key and now - c.at < REPLY_CACHE_MS then reply = c.reply end
    end
    if not reply then
        local ok, r = pcall(h, peer, req.data, meta)
        if not ok then
            ez.log("[mesh_req] handler 0x" .. string.format("%02X", req.type) .. ": " .. tostring(r))
            return
        end
        reply = r
    end
    if type(reply) ~= "string" then return end
    if not multi then send_reply(peer, req.tag, reply, pkt); return end
    local _, total = M._part_plain(req.tag, reply, 0)
    if not total then
        ez.log("[mesh_req] reply too long for " .. peer:sub(1, 8))
        return
    end
    if total > 1 then
        table.insert(reply_cache, 1, { key = key, at = now, reply = reply })
        reply_cache[REPLY_CACHE_MAX + 1] = nil
    end
    local first = true
    for i = 0, total - 1 do
        if mask == 0 or mask & (1 << i) ~= 0 then
            local part = M._part_plain(req.tag, reply, i)
            if first then
                send_reply(peer, req.tag, reply, pkt, part)
                first = false
            else
                local route, path, hs = route_for(peer, false)
                seal_and_queue(peer, PAYLOAD_RESPONSE, part, route, path, hs)
            end
        end
    end
end

--- Register the handler for an ezOS request type (0xE0..0xEF, see M.TYPE).
--- handler(from_pub_hex, data, meta) runs in a coroutine after the MAC
--- verified; return a string to answer with a RESPONSE, nil for none.
--- meta = {rssi, snr, hop_count, name, tag, route_type, path, path_hash_size}
--- (path = raw hop hashes the packet collected, path_hash_size bytes each).
--- @function register(req_type, handler)
function M.register(req_type, handler)
    assert(type(req_type) == "number" and req_type >= 0xE0 and req_type <= 0xEF,
        "mesh_req: request type must be 0xE0..0xEF")
    handlers[req_type] = handler
end

--- Send an ezOS REQ to pub_key_hex. Must run in a coroutine (crypto yields).
--- opts: on_response(data, meta) for the matching RESPONSE; on_timeout()
--- when none arrives within timeout_ms (default 20000); zero_hop = true
--- sends DIRECT with an empty path so only nodes in radio range hear it;
--- flood = true sends FLOOD even when a route is known (no route is
--- read or stored), scoped by opts.scope (build_packet scope argument).
--- multipart = true accepts a reply split over several RESPONSEs (up to
--- MAX_MULTI_REPLY bytes), reassembled before on_response runs; missing
--- parts are asked for again. Responders without multi-part support
--- answer with one RESPONSE as before.
--- Returns (queued, tag).
--- @function request(pub_key_hex, req_type, data, opts)
function M.request(pub_key_hex, req_type, data, opts)
    opts = opts or {}
    data = data or ""
    if #data > M.MAX_DATA then return false end
    local tag = next_tag()
    local plain = M._req_plain(tag, req_type, data, opts.multipart, 0)
    local p
    if opts.on_response or opts.on_timeout then
        p = {
            peer = pub_key_hex:lower(),
            on_response = opts.on_response,
            on_timeout = opts.on_timeout,
            deadline = ez.system.millis() + (opts.timeout_ms or DEFAULT_TIMEOUT_MS),
            multi = opts.multipart and true or false,
            parts = {}, got = 0, tags = { tag }, rereq = 0,
            req_type = req_type, data = data, opts = opts,
        }
        pending[tag] = p
    end
    local route, path, hs = route_for(pub_key_hex, opts.zero_hop, opts.flood)
    local ok = seal_and_queue(pub_key_hex, PAYLOAD_REQ, plain, route, path, hs, opts.scope)
    if not ok then pending[tag] = nil end
    return ok, tag
end

-- Asks again for the parts of `p` that have not arrived. Runs in a coroutine.
local function rerequest(p)
    local mask = 0
    for i = 0, p.total - 1 do
        if not p.parts[i] then mask = mask | (1 << i) end
    end
    p.rereq = p.rereq + 1
    local tag = next_tag()
    p.tags[#p.tags + 1] = tag
    pending[tag] = p
    local now = ez.system.millis()
    p.gap_at = now + PART_GAP_MS * 2
    p.deadline = p.gap_at + PART_GAP_MS
    local route, path, hs = route_for(p.peer, p.opts.zero_hop, p.opts.flood)
    seal_and_queue(p.peer, PAYLOAD_REQ, M._req_plain(tag, p.req_type, p.data, true, mask),
        route, path, hs, p.opts.scope)
end

--- Forget a pending request (and its re-requests) so a late RESPONSE is ignored.
--- @function cancel(tag)
function M.cancel(tag)
    local p = pending[tag]
    if p then finish(p) else pending[tag] = nil end
end

--- Timeout sweep, run every 2 s by init(); exposed for host tests.
--- @function _sweep(now)
function M._sweep(now)
    local seen_p = {}
    for _, p in pairs(pending) do seen_p[p] = true end
    for p in pairs(seen_p) do
        if p.multi and p.total and p.got < p.total and p.gap_at and now - p.gap_at >= 0
            and p.rereq < MAX_REREQ then
            p.gap_at = now + PART_GAP_MS * 2  -- not again before rerequest() runs
            spawn(function() rerequest(p) end)
        elseif now - p.deadline >= 0 then
            finish(p)
            if p.on_timeout then pcall(p.on_timeout) end
        end
    end
end

--- Called by direct_messages for a verified PATH return whose extra is a
--- RESPONSE (type 0x01). Returns true when it matched a pending request.
--- @function on_path_response(pub_key_hex, extra, meta)
function M.on_path_response(pub_key_hex, extra, meta)
    return deliver_response(pub_key_hex, extra, meta or {})
end

--- Subscribe to REQ / RESPONSE packets and start the timeout sweep.
--- @function init()
function M.init()
    if initialized then return end
    initialized = true
    ez.bus.subscribe("mesh/packet", function(_, pkt)
        if not pkt or not pkt.payload then return end
        if pkt.payload_type == PAYLOAD_REQ then
            spawn(function() on_request(pkt) end)
        elseif pkt.payload_type == PAYLOAD_RESPONSE then
            spawn(function()
                local peer, plain = open_envelope(pkt)
                if peer then
                    deliver_response(peer, plain, {
                        rssi = pkt.rssi, snr = pkt.snr, hop_count = pkt.hop_count,
                    })
                end
            end)
        end
    end)
    ez.system.set_interval(2000, function() M._sweep(ez.system.millis()) end)
end

return M
