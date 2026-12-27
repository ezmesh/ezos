-- Home node client (issue #185): pairing, authenticated admin commands
-- and mailbox collection for one or more ezOS home nodes (Heltec V3).
--
-- Wire format: src/home/admin_proto.h. Frames go to UDP port 5002 when
-- WiFi is up and the node's LAN address is known, otherwise as the data
-- of an ezOS REQ (type 0xE2, services/mesh_req) with the reply in the
-- RESPONSE. Every request is sealed
-- with AES-128-GCM under a key derived from the MeshCore ECDH shared
-- secret between this device and the node, so only this identity can
-- produce it, and carries a counter the node requires to increase.
-- Each node tracks its own counter per admin, so the client keeps one
-- counter per node.
--
-- Prefs (all <= 15 chars):
--   hn_nodes     paired nodes, ";"-separated "<pubkey hex>|<lan ip>|<name>|<role>"
--                records (role "o" primary owner, "s" other owner,
--                "a" admin, "" unknown)
--   hc_<8 hex>   last request counter used with the node whose pubkey
--                starts with those 8 hex digits (16 hex digits; older
--                builds wrote a decimal that load_counter still reads)
--   hn_node / hn_ctr  single-node prefs of older builds; migrated into
--                hn_nodes / hc_<id> on first load, then cleared
--
-- Mailbox (primary owner only; the node refuses `contacts`, `away`,
-- `back` and `ack` from other owners and from admins): the service
-- pushes the contact bitmap (`contacts`) on pair and on every
-- contacts/changed, sends `back` every 5 minutes to each node reachable
-- over the LAN (and `away` over the mesh when WiFi drops), and collects
-- stored DMs when a node reports any. Linked nodes store the same
-- packet under the same mailbox id, so collected ids are remembered and
-- a packet already injected from one node is only acked on the next.
-- Collected packets are posted on mesh/packet exactly as a received
-- TXT_MSG, so services.direct_messages decrypts them (its replay guard
-- drops anything already shown) and sends the (late) ACK to the
-- original sender; then the node is told to delete them.
--
-- Bus: home_node/changed (no payload) whenever pairing or status changes.

local M = {}
local u64 = require("util.u64")

local PORT = 5002
local MAGIC = "EA\1"
local T_INFO_REQ, T_INFO_RESP, T_REQ, T_RESP, T_PAIR_REQ = 1, 2, 3, 4, 5
M.ST_OK, M.ST_ERR, M.ST_REPLAY, M.ST_PENDING, M.ST_DENIED = 0, 1, 2, 3, 4
local MESH_MAX_REQ = 170      -- mesh_req.MAX_DATA
local DISCOVER_MESH_MAX = 8  -- repeaters asked per mesh discovery
local PAYLOAD_TXT_MSG = 0x02
local LAN_TIMEOUT_MS = 1500
local MESH_TIMEOUT_MS = 10000
local HEARTBEAT_MS = 5 * 60 * 1000
-- Entries per LAN collect: ez.net.udp_recv reads at most 1024 bytes and
-- an entry can be 264 bytes.
local COLLECT_LAN = 3
-- Admin slots on a node are capped at 4; a T-Deck pairs with at most
-- this many nodes so hn_nodes stays well inside one NVS string.
M.MAX_NODES = 8
-- Mailbox ids remembered across nodes (and collections) for dedup.
local SEEN_IDS_MAX = 128

-- Paired nodes, in pairing order. Each record:
-- { pub, pub_hex, ip, name, role ("o"/"a"/nil), status (parsed table or nil),
--   collecting (bool) }
local nodes = {}
local udp = nil
local pending = {}      -- "<node pub prefix 4>" .. counter -> request
local discover_cb = nil
local discovered = {}
local key_cache = {}
local poll_timer = nil
local was_wifi = false
local seen_ids, seen_order = {}, {}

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

local function find(pub_hex)
    for i, n in ipairs(nodes) do
        if n.pub_hex == pub_hex then return n, i end
    end
    return nil
end

local function save_nodes()
    local recs = {}
    for _, n in ipairs(nodes) do
        -- "|" and ";" separate fields and records; names come from the node.
        local name = (n.name or ""):gsub("[|;]", "?")
        recs[#recs + 1] = n.pub_hex .. "|" .. (n.ip or "") .. "|" .. name .. "|" .. (n.role or "")
    end
    ez.storage.set_pref("hn_nodes", table.concat(recs, ";"))
end

local function ctr_key(pub_hex) return "hc_" .. pub_hex:sub(1, 8) end

local function parse_record(rec)
    local pub_hex, ip, name, role = rec:match("^(%x+)|([^|]*)|([^|]*)|?([oas]?)$")
    local pub = unhex(pub_hex)
    if not pub or #pub ~= 32 then return nil end
    return { pub = pub, pub_hex = pub_hex:lower(), ip = ip ~= "" and ip or nil, name = name,
             role = role ~= "" and role or nil }
end

local function load_nodes()
    nodes = {}
    for rec in ez.storage.get_pref("hn_nodes", ""):gmatch("[^;]+") do
        local n = parse_record(rec)
        if n and not find(n.pub_hex) and #nodes < M.MAX_NODES then nodes[#nodes + 1] = n end
    end
    -- Migrate the single-node prefs of older builds. The old global
    -- counter becomes this node's counter.
    local old = ez.storage.get_pref("hn_node", "")
    if old ~= "" then
        local n = parse_record(old)
        if n and not find(n.pub_hex) then
            table.insert(nodes, 1, n)
            local c = ez.storage.get_pref("hn_ctr", "")
            if c ~= "" then ez.storage.set_pref(ctr_key(n.pub_hex), c) end
        end
        save_nodes()
        ez.storage.remove_pref("hn_node")
        ez.storage.remove_pref("hn_ctr")
    end
end

-- Counters are unsigned 64-bit on the wire (admin_proto.h) but Lua
-- integers are 32-bit on the device, so they are handled as util.u64
-- and stored as 16 hex digits. Older builds stored a decimal Lua integer
-- that had wrapped through `now * 1000`; string.pack("<I8") zero-extended
-- it, so the node saw its low 32 bits as unsigned. Read it the same way.
local function load_counter(k)
    local s = ez.storage.get_pref(k, "")
    if #s == 16 then
        local c = u64.from_hex(s)
        if c then return c end
    end
    local n = tonumber(s)
    if not n then return u64.ZERO end
    if math.type(n) == "float" then
        -- A decimal beyond the integer range (written by a 64-bit build).
        if n < 0 or n ~= n then return u64.ZERO end
        local hi = math.floor(n / 4294967296)
        return u64.new(math.tointeger(hi) or 0,
            math.tointeger(n - hi * 4294967296) or 0)
    end
    if n < 0 then return u64.from_u32(n) end
    return u64.new(n >> 32, n)   -- n >> 32 is 0 on 32-bit Lua
end

local function next_counter(pub_hex, at_least)
    local k = ctr_key(pub_hex)
    local last = load_counter(k)
    -- Floor at the wall clock in milliseconds so a lost pref still lands
    -- above anything sent before. get_time_unix() is read as unsigned so
    -- the floor keeps rising past 2038.
    local now = ez.system.get_time_unix() or 0
    local floor = math.ult(1577836800, now) and u64.mul_u32(now, 1000) or u64.ZERO
    local c = u64.max(u64.add_small(last, 1), floor, at_least)
    ez.storage.set_pref(k, u64.to_hex(c))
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

local on_frame  -- defined below; replies arrive through it

-- Sends an admin frame to the node `node_hex` as an ezOS REQ (type 0xE2,
-- services/mesh_req); the node's reply frame comes back as the RESPONSE.
local function send_mesh(frame, node_hex)
    if not ez.mesh.is_initialized() or #frame > MESH_MAX_REQ or not node_hex then
        return false
    end
    local mesh_req = require("services.mesh_req")
    spawn(function()
        mesh_req.request(node_hex, mesh_req.TYPE.ADMIN, frame, {
            timeout_ms = MESH_TIMEOUT_MS,
            on_response = function(data) on_frame(data, nil) end,
        })
    end)
    return true
end

local function send_frame(frame, ip, node_hex)
    if ip and ensure_udp() then
        return ez.net.udp_send(udp, ip, PORT, frame) ~= nil, "lan"
    end
    return send_mesh(frame, node_hex), "mesh"
end

-- Accepts a node record, a pubkey hex string or nil (first paired node).
local function resolve(target)
    if target == nil then return nodes[1] end
    if type(target) == "string" then return find(target:lower()) end
    return target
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
    -- INFO_RESP is unauthenticated: a new address for one of our nodes is
    -- only a candidate, tried when the stored one stops answering. It is
    -- stored once a sealed RESP from it decrypts (handle_resp).
    local n = find(info.pub_hex)
    if n and ip and n.ip ~= ip then n.alt_ip = ip end
end

local function pending_key(node_pub, counter)
    return node_pub:sub(1, 4) .. u64.pack_le(counter)
end

local function handle_resp(buf, ip)
    if #buf < 52 then return end
    local my = ez.mesh.get_public_key()
    if not my or buf:sub(5, 12) ~= my:sub(1, 8) then return end
    local pk = buf:sub(13, 16) .. buf:sub(17, 24)
    local p = pending[pk]
    if not p then return end
    local plain = ez.crypto.aes_gcm_decrypt(p.key, buf:sub(25, 36), buf:sub(37), buf:sub(1, 24))
    if not plain or #plain < 1 then return end
    pending[pk] = nil
    -- An authenticated answer: adopt the address it came from.
    if ip then
        local n = find(hex(p.node_pub))
        if n and n.ip ~= ip then
            n.ip, n.alt_ip = ip, nil
            save_nodes()
        end
    end
    local status, body = plain:byte(1), plain:sub(2)
    if status == M.ST_REPLAY and #body == 8 and not p.resynced then
        -- Our counter for this node is behind its record; retry once above it.
        local last = u64.unpack_le(body)
        p.resynced = true
        M._send(p, u64.add_small(last, 1))
        return
    end
    p.cb(status, body)
end

on_frame = function(buf, ip)
    if #buf < 4 or buf:sub(1, 3) ~= MAGIC then return end
    local t = buf:byte(4)
    if t == T_INFO_RESP then handle_info(buf, ip)
    elseif t == T_RESP then handle_resp(buf, ip) end
end

local function poll()
    if udp then
        for _ = 1, 8 do
            local data, ip = ez.net.udp_recv(udp)
            if not data then break end
            -- One bad frame must not stop the expiry pass below.
            local ok, err = pcall(on_frame, data, ip)
            if not ok then print("[home_node] frame: " .. tostring(err)) end
        end
    end
    local now = ez.system.millis()
    local expired = {}
    for k, p in pairs(pending) do
        -- Signed difference so the test survives millis() wrapping past
        -- 2^31 (about 24.8 days of uptime) on 32-bit Lua.
        if now - p.deadline >= 0 then expired[#expired + 1] = k end
    end
    for _, k in ipairs(expired) do
        local p = pending[k]
        pending[k] = nil
        if p.tries > 0 then
            p.tries = p.tries - 1
            M._send(p)
        elseif p.ip and not p.fallback then
            -- The stored address stopped answering: try the address the
            -- node last announced (if any), then the mesh.
            p.fallback = true
            local n = find(hex(p.node_pub))
            p.ip = n and n.alt_ip ~= p.ip and n.alt_ip or nil
            p.tries = p.ip and 1 or 0
            M._send(p)
        else
            local ok, err = pcall(p.cb, nil, "no answer from the home node")
            if not ok then print("[home_node] callback: " .. tostring(err)) end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Requests

M._next_counter = next_counter  -- host tests (tools/tests/u64_counter.lua)

function M._send(p, at_least)
    local counter = next_counter(hex(p.node_pub), at_least)
    local my = ez.mesh.get_public_key()
    local nonce = ez.crypto.random_bytes(12)
    local aad
    if p.pair then
        aad = MAGIC .. string.char(T_PAIR_REQ) .. p.node_pub:sub(1, 4) .. my .. u64.pack_le(counter)
    else
        aad = MAGIC .. string.char(T_REQ) .. p.node_pub:sub(1, 4) .. my:sub(1, 8) .. u64.pack_le(counter)
    end
    local ct = ez.crypto.aes_gcm_encrypt(p.key, nonce, p.text, aad)
    local ok, via = send_frame(aad .. nonce .. ct, p.ip,
        ez.crypto.bytes_to_hex(p.node_pub):lower())
    if not ok then
        p.cb(nil, "could not send (no Wi-Fi and mesh unavailable)")
        return
    end
    p.via = via
    p.deadline = ez.system.millis() + (via == "lan" and LAN_TIMEOUT_MS or MESH_TIMEOUT_MS)
    pending[pending_key(p.node_pub, counter)] = p
end

-- Sends one sealed frame; `pair` selects the PAIR_REQ frame type.
local function send_request(text, cb, target, pair)
    if not target then cb(nil, "not paired"); return end
    if ez.identity and ez.identity.is_locked and ez.identity.is_locked() then
        cb(nil, "identity locked"); return
    end
    local key = key_for(target.pub)
    if not key then cb(nil, "key exchange failed"); return end
    local ip = lan_ok() and target.ip or nil
    M._send({
        cb = cb, key = key, text = text, node_pub = target.pub, ip = ip,
        pair = pair, tries = ip and 2 or 0,
    })
end

--- Sends one admin command line to `target`: a node record from
--- get_nodes(), a pubkey hex string, or nil for the first paired node.
--- cb(status, body): status nil on timeout / send error (body = reason).
--- @function request(text, cb, target)
function M.request(text, cb, target)
    local n = resolve(target)
    if target ~= nil and not n and type(target) == "table" then n = target end
    send_request(text, cb, n, false)
end

-- ---------------------------------------------------------------------------
-- Admin list (owners only for changes)

--- Parses the node's `admins` reply ("primary:<id> owner:<id> admin:<id>",
--- or "none") into { { id = 16 hex, role = "primary"|"owner"|"admin",
--- mine = bool }, ... } in node order.
--- @function parse_admins(body)
function M.parse_admins(body)
    local my = hex(ez.mesh.get_public_key() or ""):sub(1, 16):lower()
    local out = {}
    for role, id in tostring(body or ""):gmatch("(%a+):(%x+)") do
        out[#out + 1] = { id = id:lower(), role = role, mine = id:lower() == my }
    end
    return out
end

--- Fetches the admin list of `target`. cb(list or nil, err). Also
--- updates our own cached role on that node from the list.
--- @function admins(cb, target)
function M.admins(cb, target)
    local n = resolve(target)
    if not n then cb(nil, "not paired"); return end
    send_request("admins", function(status, body)
        if status ~= M.ST_OK then cb(nil, ascii(body or "no reply")); return end
        local list = M.parse_admins(ascii(body))
        for _, e in ipairs(list) do
            if e.mine then
                local r = e.role == "primary" and "o" or e.role == "owner" and "s" or "a"
                if r ~= n.role then n.role = r; save_nodes(); changed() end
            end
        end
        cb(list)
    end, n, false)
end

-- Runs one `admin ...` change and answers cb(list or nil, err) with the
-- node's updated admin list.
local function admin_change(line, cb, target)
    local n = resolve(target)
    if not n then cb(nil, "not paired"); return end
    send_request(line, function(status, body)
        if status ~= M.ST_OK then cb(nil, ascii(body or "no reply")); return end
        cb(M.parse_admins(ascii(body)))
    end, n, false)
end

--- Owner only: set the role ("owner" or "admin") of the key with the
--- 16-hex id. The node refuses to demote its last owner.
--- @function set_admin_role(id, role, cb, target)
function M.set_admin_role(id, role, cb, target)
    admin_change("admin role " .. id .. " " .. role, cb, target)
end

--- Owner only: make the owner with this id the primary owner (the one
--- whose DMs the node's mailbox stores). Resets the node's mailbox.
--- @function set_primary(id, cb, target)
function M.set_primary(id, cb, target)
    admin_change("admin primary " .. id, cb, target)
end

--- Owner only: remove the key with this id from the node. The node
--- refuses to remove its last owner.
--- @function remove_admin(id, cb, target)
function M.remove_admin(id, cb, target)
    admin_change("admin del " .. id, cb, target)
end

-- ---------------------------------------------------------------------------
-- Discovery and pairing

--- Asks every home node in reach (LAN broadcast and the mesh) to identify
--- itself. cb(list) after `ms` (default 2500). Each entry has
--- `mine = true` when this device is already paired with it.
--- @function discover(cb, ms)
function M.discover(cb, ms)
    discovered = {}
    discover_cb = cb
    local req = MAGIC .. string.char(T_INFO_REQ)
    if ensure_udp() then
        ez.net.udp_send(udp, "255.255.255.255", PORT, req)
        for _, n in ipairs(nodes) do
            if n.ip then ez.net.udp_send(udp, n.ip, PORT, req) end
        end
    end
    -- Over the mesh INFO_REQ needs a destination: ask the most recently
    -- heard repeaters (home nodes advertise as repeaters). Stock
    -- repeaters ignore the ezOS request type.
    local reps = {}
    for _, n in ipairs(ez.mesh.is_initialized() and ez.mesh.get_nodes() or {}) do
        if n.role == 2 and n.pub_key_hex then reps[#reps + 1] = n end
    end
    table.sort(reps, function(a, b) return (a.last_seen or 0) > (b.last_seen or 0) end)
    for i = 1, math.min(#reps, DISCOVER_MESH_MAX) do send_mesh(req, reps[i].pub_key_hex:lower()) end
    ez.system.set_timer(ms or 2500, function()
        local list = {}
        for _, n in pairs(discovered) do
            n.mine = find(n.pub_hex) ~= nil
            list[#list + 1] = n
        end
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
        for _, n in pairs(discovered) do
            n.mine = find(n.pub_hex) ~= nil
            list[#list + 1] = n
        end
        discover_cb = nil
        cb(list)
    end)
end

--- Same 6-digit code the node shows on its OLED for the pairing attempt
--- in `info` (see pair_step), or nil before the node sent its nonce.
--- Code = SHA-256("ezhome-pair-v2" || node pub || our pub || node nonce ||
--- our nonce), first 4 bytes big-endian mod 10^6.
--- @function confirm_code(info)
function M.confirm_code(info)
    if not info or not info.pair_nn or not info.pair_nc then return nil end
    local h = ez.crypto.sha256("ezhome-pair-v2" .. info.pub .. ez.mesh.get_public_key()
        .. info.pair_nn .. info.pair_nc)
    -- Big-endian u32 of the first 4 bytes mod 10^6, reduced per byte:
    -- Lua integers are 32-bit here, so unpacking ">I4" would go negative
    -- whenever the top bit is set and give a different code than the node.
    local v = 0
    for i = 1, 4 do v = (v * 256 + h:byte(i)) % 1000000 end
    return string.format("%06d", v)
end

-- "paired owner" = primary owner, "paired owner (not primary)" = any
-- other owner, "paired admin" = admin.
local function role_from(body)
    if body:find("not primary", 1, true) then return "s" end
    if body:find("owner", 1, true) then return "o" end
    if body:find("admin", 1, true) then return "a" end
    return nil
end

--- One pairing attempt with a discovered node (adds it to the list on
--- success; also works for a node already in the list). cb(state, text):
--- state "paired", "pending" (text = code), or "error". The caller
--- repeats while pending.
--- @function pair_step(info, cb)
function M.pair_step(info, cb)
    local existing = find(info.pub_hex)
    if not existing and #nodes >= M.MAX_NODES then
        cb("error", "too many home nodes paired"); return
    end
    local target = existing or { pub = info.pub, pub_hex = info.pub_hex, ip = info.ip, name = info.name }
    local function on_reply(status, body)
        if status == M.ST_OK then
            info.pair_nc, info.pair_nn = nil, nil
            body = ascii(body)
            target.role = role_from(body) or target.role
            if info.ip then target.ip = info.ip end
            if not find(target.pub_hex) then nodes[#nodes + 1] = target end
            save_nodes()
            changed()
            cb("paired", body)
            M.sync_contacts(nil, target)
        elseif status == M.ST_PENDING then
            local nn = body:match("^n (%x+)$")
            if nn then
                -- Step 2: the node sent its nonce; reveal ours.
                info.pair_nn = unhex(nn)
                send_request("pair r " .. hex(info.pair_nc), on_reply, target, true)
                return
            end
            cb("pending", ascii(body))
        else
            -- The node dropped the attempt (expired, wrong reveal): the
            -- next step starts over with a new nonce.
            info.pair_nc, info.pair_nn = nil, nil
            cb("error", ascii(body))
        end
    end
    -- Commit-then-reveal (src/home/admin_proto.h): we commit to a nonce
    -- before the node picks its own, then reveal it.
    if not info.pair_nc then
        info.pair_nc = ez.crypto.random_bytes(16)
        info.pair_nn = nil
    end
    if info.pair_nn then
        send_request("pair r " .. hex(info.pair_nc), on_reply, target, true)
    else
        local commit = ez.crypto.sha256("ezhome-pair-c1" .. info.pair_nc)
        send_request("pair c " .. hex(commit), on_reply, target, true)
    end
end

--- Forget one node locally (and ask it to unpair when `remote`; the
--- node then forgets every admin key, so only the owner may do that).
--- `target` as in request(); nil = first node.
--- @function forget(remote, cb, target)
function M.forget(remote, cb, target)
    local n = resolve(target)
    local function done()
        if n then
            local _, i = find(n.pub_hex)
            if i then table.remove(nodes, i) end
            ez.storage.remove_pref(ctr_key(n.pub_hex))
        end
        save_nodes()
        changed()
        if cb then cb() end
    end
    if remote and n then send_request("unpair", function() done() end, n, false) else done() end
end

--- Paired node records { pub, pub_hex, ip, name, role, status }, in
--- pairing order. Treat as read-only.
--- @function get_nodes()
function M.get_nodes() return nodes end

--- First paired node record or nil (callers that need any one node).
--- @function get_node(pub_hex)
function M.get_node(pub_hex)
    if pub_hex then return find(pub_hex:lower()) end
    return nodes[1]
end

--- Last parsed status table of `target` (default first node) or nil.
--- @function get_status(target)
function M.get_status(target)
    local n = resolve(target)
    return n and n.status or nil
end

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

-- Runs fn(node, done) for each node in turn; final() after the last.
local function each_node(list, fn, final)
    local i = 0
    local function nxt()
        i = i + 1
        if i > #list then if final then final() end return end
        fn(list[i], nxt)
    end
    nxt()
end

local function copy_nodes()
    local t = {}
    for i, n in ipairs(nodes) do t[i] = n end
    return t
end

local function refresh_one(n, cb)
    -- A pairing request from a known key answers with our role ("paired
    -- owner", "paired owner (not primary)", "paired admin"). Asked on
    -- every refresh: another owner may have promoted or demoted us.
    send_request("pair", function(status, body)
        local r = status == M.ST_OK and role_from(ascii(body)) or nil
        if r and r ~= n.role then n.role = r; save_nodes(); changed() end
    end, n, true)
    send_request("status", function(status, body)
        if status == M.ST_OK then
            n.status = M.parse_kv(ascii(body))
            changed()
            -- Firmware before the `version` command answers with an error;
            -- fw then stays "old" so the screen can say so.
            send_request("version", function(vst, vbody)
                if n.status then
                    if vst == M.ST_OK then
                        n.status.fw = M.parse_kv(ascii(vbody)).fw
                    elseif vst ~= nil then
                        n.status.fw = "old"
                    end
                    changed()
                end
                -- Battery: its own request, since the status text is cut
                -- short over the mesh. Older firmware answers with an error.
                send_request("batt", function(bst, bbody)
                    if n.status and bst == M.ST_OK then
                        local b = M.parse_kv(ascii(bbody))
                        n.status.batt, n.status.bpct, n.status.bchg = b.batt, b.bpct, b.bchg
                        M.check_battery(n)
                        changed()
                    end
                    M.update_status(function() if cb then cb(status, body) end end, n)
                end, n, false)
            end, n, false)
            return
        end
        n.status_error = ascii(body)
        changed()
        if cb then cb(status, body) end
    end, n, false)
end

-- Low-battery notification: once per node when its battery falls to the
-- threshold (pref hn_batt_low, default 20 %), again only after it rose
-- 5 points above it. In memory only, so a reboot may repeat it once.
local batt_warned = {}

--- Battery of a node's last status as { mv, pct, charge } or nil.
--- @function battery(n)
function M.battery(n)
    local st = n and n.status
    local pct = st and tonumber(st.bpct)
    if not pct then return nil end
    return { mv = tonumber((st.batt or ""):match("^(%d+)")), pct = pct, charge = st.bchg or "unknown" }
end

--- Posts a notification when `n`'s battery is at or below the threshold.
--- @function check_battery(n)
function M.check_battery(n)
    local b = M.battery(n)
    if not b then return end
    local low = tonumber(ez.storage.get_pref("hn_batt_low", 20)) or 20
    local key = n.pub_hex or "?"
    if b.pct <= low and b.charge ~= "charging" and b.charge ~= "full" then
        if batt_warned[key] then return end
        batt_warned[key] = true
        local ok, notif = pcall(require, "services.notifications")
        if ok and notif and notif.post then
            notif.post({ source = "system", title = "Home node battery low",
                body = string.format("%s: %d%%", n.name ~= "" and n.name or key:sub(1, 8), b.pct) })
        end
    elseif b.pct >= low + 5 then
        batt_warned[key] = nil
    end
end

--- Ask `target` for its firmware update state (`update` admin command)
--- and cache it as node.ota: { fw, ch, st, pct, new, err, rb, auto }.
--- st is idle | checking | uptodate | available | notnewer | downloading
--- | rebooting | error. Firmware without OTA support leaves node.ota nil.
--- cb(status, body) when done.
--- @function update_status(cb, target)
function M.update_status(cb, target)
    local n = resolve(target)
    if not n then if cb then cb(nil, "not paired") end return end
    send_request("update", function(st, body)
        if st == M.ST_OK then
            local text = ascii(body)
            local t = M.parse_kv(text)
            -- err= is always last and may contain spaces.
            t.err = text:match(" err=(.*)$")
            n.ota = t
            changed()
        elseif st ~= nil then
            n.ota = nil
            changed()
        end
        if cb then cb(st, body) end
    end, n, false)
end

--- Owner only: `action` "check" asks the node to fetch the signed release
--- manifest; "now" also installs the build when it is newer (the node
--- reboots into it). force = true installs even when not newer.
--- @function update_firmware(action, cb, target, force)
function M.update_firmware(action, cb, target, force)
    local n = resolve(target)
    if not n then if cb then cb(nil, "not paired") end return end
    local text = "update " .. (action == "now" and "now" or "check")
    if force then text = text .. " force" end
    send_request(text, function(st, body)
        if cb then cb(st, body) end
    end, n, false)
end

--- Request status and version of `target` (default: every paired node,
--- one after the other) and cache it on the node record. cb receives
--- the numeric status (nil on transport failure) and raw body of the
--- last node asked.
--- @function refresh(cb, target)
function M.refresh(cb, target)
    if target ~= nil then
        local n = resolve(target)
        if not n then if cb then cb(nil, "not paired") end return end
        refresh_one(n, cb)
        return
    end
    local last_st, last_body = nil, "not paired"
    each_node(copy_nodes(), function(n, nxt)
        refresh_one(n, function(st, body) last_st, last_body = st, body; nxt() end)
    end, function() if cb then cb(last_st, last_body) end end)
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

-- Mailbox commands are for the primary owner only; a "denied" reply
-- tells us we are another owner ("primary owner only") or an admin.
local function note_denied(n, status, body)
    if status ~= M.ST_DENIED then return end
    local r = ascii(body or ""):find("primary", 1, true) and "s" or "a"
    if n.role ~= r then
        n.role = r
        save_nodes()
        changed()
    end
end

-- True when this device may be the node's primary owner (or the role is
-- not known yet): only then does it run the mailbox (contacts, away /
-- back, collect).
local function mailbox_role(n)
    return n.role ~= "a" and n.role ~= "s"
end

--- Send the saved-contact bitmap to `target` (default: every node we
--- own or whose role is unknown). Optional cb(status, body) per node.
--- @function sync_contacts(cb, target)
function M.sync_contacts(cb, target)
    local list = target ~= nil and { resolve(target) } or copy_nodes()
    local bitmap = contact_bitmap()
    for _, n in ipairs(list) do
        if target ~= nil or mailbox_role(n) then
            send_request("contacts " .. bitmap, function(status, body)
                note_denied(n, status, body)
                if status ~= M.ST_OK and status ~= M.ST_DENIED then
                    M.last_error = "contact sync: " .. ascii(body)
                    ez.log("[home] " .. M.last_error)
                end
                if cb then cb(status, body, n) end
            end, n, false)
        end
    end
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

-- Returns true the first time a mailbox id is seen.
local function first_seen(id)
    if seen_ids[id] then return false end
    seen_ids[id] = true
    seen_order[#seen_order + 1] = id
    if #seen_order > SEEN_IDS_MAX then seen_ids[table.remove(seen_order, 1)] = nil end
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

-- Collects every stored DM from one node. cb(injected, err).
local function collect_one(n, cb)
    if n.collecting then cb(0, "already collecting"); return end
    n.collecting = true
    local total = 0
    local function finish(err)
        n.collecting = false
        changed()
        cb(total, err)
    end
    local function step()
        local count = (lan_ok() and n.ip) and COLLECT_LAN or 1
        send_request("collect " .. count, function(status, body)
            note_denied(n, status, body)
            if status ~= M.ST_OK then finish(ascii(body)); return end
            local remaining, entries = parse_collect(body)
            if #entries == 0 then finish(nil); return end
            local ids = {}
            for _, e in ipairs(entries) do
                -- A linked node may hand over a packet another node
                -- already delivered; ack it without showing it twice.
                if first_seen(e.id) and inject(e.raw) then total = total + 1 end
                ids[#ids + 1] = e.id
            end
            send_request("ack " .. table.concat(ids, " "), function(st2, b2)
                if st2 ~= M.ST_OK then finish(ascii(b2)); return end
                if n.status then n.status.mbox = tostring(remaining) end
                if remaining > 0 then step() else finish(nil) end
            end, n, false)
        end, n, false)
    end
    step()
end

--- Collects every stored DM from `target`, or from every node we own
--- (or whose role is unknown) when target is nil, one node after the
--- other. cb(count, err): count of new DMs; err is the last per-node
--- error, prefixed with the node name when collecting from several.
--- @function collect(cb, target)
function M.collect(cb, target)
    local list
    if target ~= nil then
        list = { resolve(target) }
    else
        list = {}
        for _, n in ipairs(nodes) do if mailbox_role(n) then list[#list + 1] = n end end
    end
    if #list == 0 then if cb then cb(0, "no owned home node") end return end
    local total, err = 0, nil
    each_node(list, function(n, nxt)
        collect_one(n, function(c, e)
            total = total + c
            if e then
                err = (target == nil and #list > 1) and ((n.name or "?") .. ": " .. e) or e
                M.last_error = err
            end
            nxt()
        end)
    end, function() if cb then cb(total, err) end end)
end

local function set_away_one(n, away, cb)
    send_request(away and "away" or "back", function(status, body)
        note_denied(n, status, body)
        if status == M.ST_OK then
            local kv = M.parse_kv(ascii(body))
            n.status = n.status or {}
            n.status.away = kv.away
            n.status.mbox = kv.mbox
            changed()
            if not away and (tonumber(kv.mbox or "0") or 0) > 0 then M.collect(nil, n) end
        end
        if cb then cb(status, body, n) end
    end, n, false)
end

--- Tell `target` (default: every node we own or whose role is unknown)
--- that we are around (or not). `back` returns the stored count and
--- starts a collection from that node when there is anything waiting.
--- cb(status, body, node) per node.
--- @function set_away(away, cb, target)
function M.set_away(away, cb, target)
    if target ~= nil then
        local n = resolve(target)
        if n then set_away_one(n, away, cb) elseif cb then cb(nil, "not paired") end
        return
    end
    for _, n in ipairs(copy_nodes()) do
        if mailbox_role(n) then set_away_one(n, away, cb) end
    end
end

-- WiFi turned off by services.wifi_power's idle timeout is not "leaving
-- home": skip the explicit away. Check-ins stop meanwhile, so the node's
-- own 15-minute timeout still marks us away and starts mailboxing.
local function wifi_idled()
    local wp = package.loaded["services.wifi_power"]
    return wp ~= nil and wp.is_idle_off()
end

local function heartbeat()
    if #nodes == 0 then return end
    local wifi = lan_ok()
    for _, n in ipairs(copy_nodes()) do
        if mailbox_role(n) then
            if wifi and n.ip then
                set_away_one(n, false)
            elseif was_wifi and not wifi and not wifi_idled() then
                -- Leaving home: say so over the mesh while still in range.
                -- The node's 15-minute timeout covers the case where this
                -- is lost.
                set_away_one(n, true)
            end
        end
    end
    was_wifi = wifi
end

--- Load pairings, install transport handlers and start periodic check-in/mailbox work. Called once at boot.
--- @function init()
function M.init()
    if poll_timer then return end
    load_nodes()
    -- Poll every 100 ms while a UDP socket is open or a request waits
    -- for its answer, otherwise once a second: each timer firing wakes
    -- the main loop, which matters with the panel off.
    local function schedule()
        local fast = udp ~= nil or next(pending) ~= nil
        poll_timer = ez.system.set_timer(fast and 100 or 1000, function()
            -- Re-arm even when poll() raises (a malformed reply, a
            -- failing callback): this timer is the only thing that
            -- reads replies and expires requests, so losing it would
            -- leave every later request without a callback.
            local ok, err = pcall(poll)
            schedule()
            if not ok then print("[home_node] poll: " .. tostring(err)) end
        end)
    end
    schedule()
    -- Debounced: an import can fire contacts/changed many times.
    local sync_timer = nil
    ez.bus.subscribe("contacts/changed", function()
        if #nodes == 0 then return end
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

-- Test hook: reload pairings from prefs (exercises the migration).
function M._reload() load_nodes(); changed() end


--- @pref hn_nodes
--- Paired nodes, ";"-separated pubkey|ip|name|role records; managed by pairing/forget.

--- @pref hc_<id>
--- Request counter per node as 16 hex digits (older builds: decimal) (id = first 8 hex of its pubkey); monotonically increased.

--- @pref hn_node
--- Legacy single-node pairing; migrated into hn_nodes on first load, then cleared.

--- @pref hn_ctr
--- Legacy request counter; migrated into hc_<id> on first load, then cleared.

--- @bus home_node/changed
--- Pairing, status or mailbox state changed.
--- @payload Empty string; query get_nodes/get_status

--- @bus mesh/packet
--- A collected mailbox packet enters normal receive handling. This is not an authenticated-message event.
--- @payload Raw packet table with from_mailbox=true

--- @field ST_OK, ST_ERR, ST_REPLAY, ST_PENDING, ST_DENIED
--- Admin reply status constants 0, 1, 2, 3, 4; nil denotes a transport error.


return M
