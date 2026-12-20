-- Home node client (issue #185): pairing, authenticated admin commands
-- and mailbox collection for an ezOS home node (Heltec V3).
--
-- Wire format: src/home/admin_proto.h. Frames go to UDP port 5002 when
-- WiFi is up and the node's LAN address is known, otherwise as the
-- payload of an ezOS REQ (type 0xE2, services/mesh_req) to a node whose
-- capability record says it understands one, else of a FLOOD RAW_CUSTOM
-- mesh packet (older home-node firmware). Every request is sealed
-- with AES-128-GCM under a key derived from the MeshCore ECDH shared
-- secret between this device and the node, so only this identity can
-- produce it, and carries a counter the node requires to increase.
--
-- Prefs (all <= 15 chars):
--   hn_node  "<node pubkey hex>|<lan ip or empty>|<name>"
--   hn_ctr   last request counter used (decimal)
--
-- Mailbox: while paired the service pushes the contact bitmap
-- (`contacts`) on pair and on every contacts/changed, sends `back` every
-- 5 minutes while the node is reachable over the LAN (and `away` over
-- the mesh when WiFi drops), and collects stored DMs when the node
-- reports any. Collected packets are posted on mesh/packet exactly as a
-- received TXT_MSG, so services.direct_messages decrypts them and sends
-- the (late) ACK to the original sender; then the node is told to
-- delete them.
--
-- Bus: home_node/changed (no payload) whenever pairing or status changes.

local M = {}

local PORT = 5002
local MAGIC = "EA\1"
local T_INFO_REQ, T_INFO_RESP, T_REQ, T_RESP, T_PAIR_REQ = 1, 2, 3, 4, 5
M.ST_OK, M.ST_ERR, M.ST_REPLAY, M.ST_PENDING, M.ST_DENIED = 0, 1, 2, 3, 4
local PAYLOAD_RAW_CUSTOM = 0x0F
local PAYLOAD_TXT_MSG = 0x02
local ROUTE_FLOOD = 1
local LAN_TIMEOUT_MS = 1500
local MESH_TIMEOUT_MS = 10000
local HEARTBEAT_MS = 5 * 60 * 1000
-- Entries per LAN collect: ez.net.udp_recv reads at most 1024 bytes and
-- an entry can be 264 bytes.
local COLLECT_LAN = 3

local node = nil        -- { pub, pub_hex, ip, name }
local udp = nil
local pending = {}      -- counter -> { cb, key, deadline, tries, text, pair }
local discover_cb = nil
local discovered = {}
local key_cache = {}
local last_status = nil -- table from parse_status()
local poll_timer = nil
local was_wifi = false
local collecting = false

M.last_error = nil

local function hex(s)
    return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function unhex(h)
    if not h or #h % 2 ~= 0 or h:find("[^%x]") then return nil end
    return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end))
end

local function ascii(s)
    return (s or ""):gsub("[^\32-\126]", "?")
end

local function changed()
    ez.bus.post("home_node/changed", "")
end

local function save_node()
    if node then
        ez.storage.set_pref("hn_node", node.pub_hex .. "|" .. (node.ip or "") .. "|" .. (node.name or ""))
    else
        ez.storage.set_pref("hn_node", "")
    end
end

local function load_node()
    local v = ez.storage.get_pref("hn_node", "")
    local pub_hex, ip, name = v:match("^(%x+)|([^|]*)|(.*)$")
    local pub = unhex(pub_hex)
    if pub and #pub == 32 then
        node = { pub = pub, pub_hex = pub_hex, ip = ip ~= "" and ip or nil, name = name }
    end
end

local function next_counter(at_least)
    local last = tonumber(ez.storage.get_pref("hn_ctr", "0")) or 0
    local now = (ez.system.get_time_unix() or 0)
    now = now > 1577836800 and now * 1000 or 0
    local c = math.max(last + 1, now, at_least or 0)
    ez.storage.set_pref("hn_ctr", tostring(c))
    return c
end

local function key_for(pub)
    local k = key_cache[pub]
    if k then return k end
    local shared = ez.mesh.calc_shared_secret(pub)
    if not shared then return nil end
    k = ez.crypto.sha256("ezhome-admin-v1" .. shared):sub(1, 16)
    key_cache[pub] = k
    return k
end

local function lan_ok()
    return ez.wifi and ez.wifi.is_connected() and ez.net ~= nil
end

local function ensure_udp()
    if udp or not lan_ok() then return udp end
    udp = ez.net.udp_open(0)
    return udp
end

local function send_mesh(frame)
    if not ez.mesh.is_initialized() or #frame > 184 then return false end
    local pkt = ez.mesh.build_packet(ROUTE_FLOOD, PAYLOAD_RAW_CUSTOM, frame)
    return pkt and ez.mesh.queue_send(pkt) or false
end

local function send_frame(frame, ip)
    if ip and ensure_udp() then
        return ez.net.udp_send(udp, ip, PORT, frame) ~= nil, "lan"
    end
    return send_mesh(frame), "mesh"
end

--- Parses "k=v k=v" status text into a table.
--- @function parse_kv(text)
function M.parse_kv(text)
    local t = {}
    for k, v in (text or ""):gmatch("(%w+)=(%S+)") do t[k] = v end
    return t
end

-- ---------------------------------------------------------------------------
-- Incoming frames

local function handle_info(buf, ip)
    if #buf < 38 then return end
    local pub = buf:sub(5, 36)
    local flags = buf:byte(37)
    local nl = buf:byte(38)
    local info = {
        pub = pub, pub_hex = hex(pub), ip = ip,
        name = ascii(buf:sub(39, 38 + nl)),
        paired = flags & 1 ~= 0, pair_window = flags & 2 ~= 0,
        repeat_on = flags & 4 ~= 0, away = flags & 8 ~= 0,
    }
    if discover_cb then
        local prev = discovered[info.pub_hex]
        if not prev or (ip and not prev.ip) then discovered[info.pub_hex] = info end
    end
    -- Learn a new LAN address of our own node.
    if node and info.pub_hex == node.pub_hex and ip and node.ip ~= ip then
        node.ip = ip
        save_node()
    end
end

local function handle_resp(buf)
    if #buf < 52 then return end
    local my = ez.mesh.get_public_key()
    if not my or buf:sub(5, 12) ~= my:sub(1, 8) then return end
    local counter = string.unpack("<I8", buf, 17)
    local p = pending[counter]
    if not p or buf:sub(13, 16) ~= p.node_pub:sub(1, 4) then return end
    local plain = ez.crypto.aes_gcm_decrypt(p.key, buf:sub(25, 36), buf:sub(37), buf:sub(1, 24))
    if not plain or #plain < 1 then return end
    pending[counter] = nil
    local status, body = plain:byte(1), plain:sub(2)
    if status == M.ST_REPLAY and #body == 8 and not p.resynced then
        -- Our counter store is behind the node's; retry once above it.
        local last = string.unpack("<I8", body)
        p.resynced = true
        M._send(p, last + 1)
        return
    end
    p.cb(status, body)
end

local function on_frame(buf, ip)
    if #buf < 4 or buf:sub(1, 3) ~= MAGIC then return end
    local t = buf:byte(4)
    if t == T_INFO_RESP then handle_info(buf, ip)
    elseif t == T_RESP then handle_resp(buf) end
end

local function poll()
    if udp then
        for _ = 1, 8 do
            local data, ip = ez.net.udp_recv(udp)
            if not data then break end
            on_frame(data, ip)
        end
    end
    local now = ez.system.millis()
    for c, p in pairs(pending) do
        if now >= p.deadline then
            if p.tries > 0 then
                p.tries = p.tries - 1
                pending[c] = nil
                M._send(p)
            else
                pending[c] = nil
                p.cb(nil, "no answer from the home node")
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Requests

function M._send(p, at_least)
    local counter = next_counter(at_least)
    local my = ez.mesh.get_public_key()
    local nonce = ez.crypto.random_bytes(12)
    local aad
    if p.pair then
        aad = MAGIC .. string.char(T_PAIR_REQ) .. p.node_pub:sub(1, 4) .. my .. string.pack("<I8", counter)
    else
        aad = MAGIC .. string.char(T_REQ) .. p.node_pub:sub(1, 4) .. my:sub(1, 8) .. string.pack("<I8", counter)
    end
    local ct = ez.crypto.aes_gcm_encrypt(p.key, nonce, p.text, aad)
    local frame = aad .. nonce .. ct
    local ok, via
    if not (p.ip and lan_ok()) then
        -- Over the mesh, prefer an ezOS REQ (type 0xE2, relayed by stock
        -- repeaters) once the node has said it supports it; the reply
        -- comes back as the RESPONSE. Older home-node firmware only knows
        -- the RAW_CUSTOM frame, and a probe is started for next time.
        local node_hex = ez.crypto.bytes_to_hex(p.node_pub):lower()
        local caps = require("services.peer_caps")
        if caps.supports(node_hex, "ADMIN") and #frame <= 170 then
            local mesh_req = require("services.mesh_req")
            spawn(function()
                mesh_req.request(node_hex, mesh_req.TYPE.ADMIN, frame, {
                    timeout_ms = MESH_TIMEOUT_MS,
                    on_response = function(data) on_frame(data, nil) end,
                })
            end)
            ok, via = true, "mesh"
        else
            caps.ensure(node_hex)
        end
    end
    if not ok then ok, via = send_frame(frame, p.ip) end
    if not ok then
        p.cb(nil, "could not send (no WiFi and mesh unavailable)")
        return
    end
    p.via = via
    p.deadline = ez.system.millis() + (via == "lan" and LAN_TIMEOUT_MS or MESH_TIMEOUT_MS)
    pending[counter] = p
end

--- Sends one admin command line to `target` (default: the paired node).
--- cb(status, body): status nil on timeout / send error (body = reason).
--- @function request(text, cb, target)
function M.request(text, cb, target)
    target = target or node
    if not target then cb(nil, "not paired"); return end
    if ez.identity and ez.identity.is_locked and ez.identity.is_locked() then
        cb(nil, "identity locked"); return
    end
    local key = key_for(target.pub)
    if not key then cb(nil, "key exchange failed"); return end
    local ip = lan_ok() and target.ip or nil
    M._send({
        cb = cb, key = key, text = text, node_pub = target.pub, ip = ip,
        pair = text == "pair" and target ~= node, tries = ip and 2 or 0,
    })
end

-- ---------------------------------------------------------------------------
-- Discovery and pairing

--- Asks every home node in reach (LAN broadcast and the mesh) to identify
--- itself. cb(list) after `ms` (default 2500).
--- @function discover(cb, ms)
function M.discover(cb, ms)
    discovered = {}
    discover_cb = cb
    local req = MAGIC .. string.char(T_INFO_REQ)
    if ensure_udp() then
        ez.net.udp_send(udp, "255.255.255.255", PORT, req)
        if node and node.ip then ez.net.udp_send(udp, node.ip, PORT, req) end
    end
    send_mesh(req)
    ez.system.set_timer(ms or 2500, function()
        local list = {}
        for _, n in pairs(discovered) do list[#list + 1] = n end
        table.sort(list, function(a, b) return a.name < b.name end)
        discover_cb = nil
        cb(list)
    end)
end

--- Asks one LAN address directly (when broadcast does not get through).
--- @function probe(ip, cb)
function M.probe(ip, cb)
    discovered = {}
    discover_cb = cb
    if ensure_udp() then ez.net.udp_send(udp, ip, PORT, MAGIC .. string.char(T_INFO_REQ)) end
    ez.system.set_timer(1500, function()
        local list = {}
        for _, n in pairs(discovered) do list[#list + 1] = n end
        discover_cb = nil
        cb(list)
    end)
end

--- Same 6-digit code the node shows on its OLED.
--- @function confirm_code(node_pub)
function M.confirm_code(node_pub)
    local h = ez.crypto.sha256("ezhome-pair-v1" .. node_pub .. ez.mesh.get_public_key())
    local v = string.unpack(">I4", h)
    return string.format("%06d", v % 1000000)
end

--- One pairing attempt. cb(state, text): state "paired", "pending" (text
--- = code), or "error". The caller repeats while pending.
--- @function pair_step(info, cb)
function M.pair_step(info, cb)
    local target = { pub = info.pub, pub_hex = info.pub_hex, ip = info.ip, name = info.name }
    M.request("pair", function(status, body)
        if status == M.ST_OK then
            node = target
            save_node()
            changed()
            cb("paired", body)
            M.sync_contacts()
        elseif status == M.ST_PENDING then
            cb("pending", body)
        else
            cb("error", ascii(body))
        end
    end, target)
end

--- Forget the node locally (and ask it to unpair when `remote`).
--- @function forget(remote, cb)
function M.forget(remote, cb)
    local function done()
        node = nil
        last_status = nil
        save_node()
        changed()
        if cb then cb() end
    end
    if remote and node then M.request("unpair", function() done() end) else done() end
end

--- Return the paired node record {pub, pub_hex, ip, name} or nil; treat as read-only.
--- @function get_node()
function M.get_node() return node end
--- Return the last parsed status table or nil before refresh.
--- @function get_status()
function M.get_status() return last_status end

--- Firmware build of this T-Deck, "<version>+<sha7>", same shape the home
--- node reports. nil when the build has no version stamp.
--- @function own_version()
function M.own_version()
    local ok, info = pcall(ez.system.get_firmware_info)
    if not ok or type(info) ~= "table" or not info.version then return nil end
    if info.build_sha then
        local dirty = info.build_sha:find("-dirty", 1, true) and "-dirty" or ""
        return info.version .. "+" .. info.build_sha:sub(1, 7) .. dirty
    end
    return info.version
end

--- Request paired-node status and version asynchronously; update cached status. cb receives numeric status (nil on transport failure), raw body.
--- @function refresh(cb)
function M.refresh(cb)
    M.request("status", function(status, body)
        if status == M.ST_OK then
            last_status = M.parse_kv(ascii(body))
            changed()
            -- Firmware before the `version` command answers with an error;
            -- fw then stays "old" so the screen can say so.
            M.request("version", function(vst, vbody)
                if not last_status then return end
                if vst == M.ST_OK then
                    last_status.fw = M.parse_kv(ascii(vbody)).fw
                elseif vst ~= nil then
                    last_status.fw = "old"
                end
                changed()
            end)
        end
        if cb then cb(status, body) end
    end)
end

-- ---------------------------------------------------------------------------
-- Mailbox

-- 256-bit bitmap of contact path hashes as 64 hex chars.
local function contact_bitmap()
    local bytes = {}
    for i = 1, 32 do bytes[i] = 0 end
    local ok, contacts = pcall(require, "services.contacts")
    if ok then
        for _, c in ipairs(contacts.get_all()) do
            local h = tonumber((c.pub_key_hex or ""):sub(1, 2), 16)
            if h then
                local i = (h >> 3) + 1
                bytes[i] = bytes[i] | (1 << (h & 7))
            end
        end
    end
    local out = {}
    for i = 1, 32 do out[i] = string.format("%02x", bytes[i]) end
    return table.concat(out)
end

--- Send the saved-contact bitmap to the paired node. Optional cb receives numeric status and raw body.
--- @function sync_contacts(cb)
function M.sync_contacts(cb)
    if not node then return end
    M.request("contacts " .. contact_bitmap(), function(status, body)
        if status ~= M.ST_OK then
            M.last_error = "contact sync: " .. ascii(body)
            ez.log("[home] " .. M.last_error)
        end
        if cb then cb(status, body) end
    end)
end

-- Feeds one stored raw MeshCore packet into the normal receive path.
local function inject(raw)
    if #raw < 3 then return false end
    local h = raw:byte(1)
    local route, ptype, ver = h & 3, (h >> 2) & 15, h >> 6
    if ptype ~= PAYLOAD_TXT_MSG then return false end
    local i = 2
    if route == 0 or route == 3 then i = i + 4 end
    local pl = raw:byte(i)
    if not pl then return false end
    local hs = (pl >> 6) + 1
    local hops = pl & 63
    local path = raw:sub(i + 1, i + hops * hs)
    local payload = raw:sub(i + 1 + hops * hs)
    if #payload < 4 then return false end
    local direct = route == 2 or route == 3
    ez.bus.post("mesh/packet", {
        route_type = route, payload_type = ptype, version = ver,
        -- A DIRECT packet would have reached us with its path used up.
        path = direct and "" or path, path_hash_size = hs,
        hop_count = direct and 0 or hops, payload = payload,
        rssi = 0, snr = 0, timestamp = ez.system.millis(), from_mailbox = true,
    })
    return true
end

local function parse_collect(body)
    if #body < 3 then return 0, {} end
    local remaining, n = string.unpack("<I2B", body)
    local entries, o = {}, 4
    for _ = 1, n do
        if o + 8 > #body then break end
        local id = hex(body:sub(o, o + 3))
        local len = body:byte(o + 8)
        entries[#entries + 1] = { id = id, raw = body:sub(o + 9, o + 8 + len) }
        o = o + 9 + len
    end
    return remaining, entries
end

--- Collects every stored DM. cb(count, err) when done.
--- @function collect(cb)
function M.collect(cb)
    if not node then if cb then cb(0, "not paired") end return end
    if collecting then if cb then cb(0, "already collecting") end return end
    collecting = true
    local total = 0
    local function finish(err)
        collecting = false
        if err then M.last_error = err end
        changed()
        if cb then cb(total, err) end
    end
    local function step()
        local n = (lan_ok() and node.ip) and COLLECT_LAN or 1
        M.request("collect " .. n, function(status, body)
            if status ~= M.ST_OK then finish(ascii(body)); return end
            local remaining, entries = parse_collect(body)
            if #entries == 0 then finish(nil); return end
            local ids = {}
            for _, e in ipairs(entries) do
                inject(e.raw)
                ids[#ids + 1] = e.id
            end
            total = total + #entries
            M.request("ack " .. table.concat(ids, " "), function(st2, b2)
                if st2 ~= M.ST_OK then finish(ascii(b2)); return end
                if last_status then last_status.mbox = tostring(remaining) end
                if remaining > 0 then step() else finish(nil) end
            end)
        end)
    end
    step()
end

--- Tell the node we are around (or not). `back` returns the stored count
--- and starts a collection when there is anything waiting.
--- @function set_away(away, cb)
function M.set_away(away, cb)
    M.request(away and "away" or "back", function(status, body)
        if status == M.ST_OK then
            local kv = M.parse_kv(ascii(body))
            last_status = last_status or {}
            last_status.away = kv.away
            last_status.mbox = kv.mbox
            changed()
            if not away and (tonumber(kv.mbox or "0") or 0) > 0 then M.collect() end
        end
        if cb then cb(status, body) end
    end)
end

local function heartbeat()
    if not node then return end
    local wifi = lan_ok()
    if wifi and node.ip then
        M.set_away(false)
    elseif was_wifi and not wifi then
        -- Leaving home: say so over the mesh while still in range. The
        -- node's 15-minute timeout covers the case where this is lost.
        M.set_away(true)
    end
    was_wifi = wifi
end

--- Load pairing, install transport handlers and start periodic check-in/mailbox work. Called once at boot.
--- @function init()
function M.init()
    if poll_timer then return end
    load_node()
    poll_timer = ez.system.set_interval(100, poll)
    ez.bus.subscribe("mesh/packet", function(_, pkt)
        if pkt and pkt.payload_type == PAYLOAD_RAW_CUSTOM and pkt.payload
                and pkt.payload:sub(1, 3) == MAGIC then
            on_frame(pkt.payload, nil)
        end
    end)
    -- Debounced: an import can fire contacts/changed many times.
    local sync_timer = nil
    ez.bus.subscribe("contacts/changed", function()
        if not node then return end
        if sync_timer then ez.system.cancel_timer(sync_timer) end
        sync_timer = ez.system.set_timer(3000, function()
            sync_timer = nil
            M.sync_contacts()
        end)
    end)
    ez.system.set_interval(HEARTBEAT_MS, heartbeat)
    -- First check-in shortly after boot (WiFi needs a moment).
    ez.system.set_timer(20000, heartbeat)
end


--- @pref hn_node
--- Paired node pubkey|ip|name; managed by pairing/forget.

--- @pref hn_ctr
--- Decimal request counter; monotonically increased and persisted.

--- @bus home_node/changed
--- Pairing, status or mailbox state changed.
--- @payload Empty string; query get_node/get_status

--- @bus mesh/packet
--- A collected mailbox packet enters normal receive handling. This is not an authenticated-message event.
--- @payload Raw packet table with from_mailbox=true

--- @field ST_OK, ST_ERR, ST_REPLAY, ST_PENDING, ST_DENIED
--- Admin reply status constants 0, 1, 2, 3, 4; nil denotes a transport error.


return M
