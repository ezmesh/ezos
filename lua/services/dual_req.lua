-- Dual request transport: one request/response exchange with an ezOS peer
-- over the LAN (UDP) when that can work, over the mesh (services/mesh_req)
-- otherwise, with automatic fallback between the two.
--
-- A request goes out over the LAN first when WiFi is up and the target
-- has a known LAN address, and waits LAN_TIMEOUT_MS. With no answer it is
-- sent again over the mesh, as the same payload bytes: the peer has to
-- treat a repeat of a payload it already answered as a duplicate (the
-- home node keeps its last sealed admin replies and sends the same bytes
-- again, see ReplyCache in src/home/admin_proto.h), so a LAN datagram that
-- did arrive but whose answer was lost does not run the command twice.
-- The LAN socket keeps listening while the mesh attempt runs; whichever
-- answer arrives first completes the request and the other is dropped.
--
-- Per target, the path that last worked is remembered: after a LAN miss
-- answered over the mesh, requests to that target skip the LAN for
-- MESH_STICKY_MS (on a phone hotspot or at work the home node's address is
-- unreachable), then try it again. A WiFi reconnect clears the memory.
--
-- Mesh replies may be split over several RESPONSEs (multi-part, see
-- services/mesh_req); the payload limit is mesh_req.MAX_DATA either way,
-- since the same bytes must fit the mesh.
--
-- Registering a request type (once, at load):
--   dual_req.register("svc", {
--       port = 5002,          -- peer's UDP port (nil: mesh only)
--       mesh_type = 0xE2,     -- mesh_req request type (0xE0..0xEF)
--       lan_key = function(data, ip) return key_or_nil end,
--           -- matches a LAN datagram to the request made with opts.key
--       on_datagram = function(data, ip) end,
--           -- optional: LAN datagrams that match no request
--   })
-- The peer's mesh side registers mesh_req.register(mesh_type, handler)
-- (T-Deck) or handles the type in src/home/companion.cpp (home node);
-- its LAN side listens on `port` and answers to the sender's address.
--
-- LAN addresses: pass target.ip / target.alt_ip, or record them with
-- set_lan_address(id, ip) (e.g. from mDNS or the home node's peer list)
-- and any later request to that id uses them.
--
-- Bus: none. request() reports the path used to its callback.

local M = {}

M.LAN_TIMEOUT_MS = 1500
M.MESH_TIMEOUT_MS = 12000
M.MESH_STICKY_MS = 5 * 60 * 1000
-- LAN sends when the mesh is unavailable (nothing to fall back to).
local LAN_ONLY_TRIES = 3

local services = {}      -- name -> spec
local lan_reqs = {}      -- name -> { [key] = req }
local memo = {}          -- target id -> { lan_bad_until, last }
local addresses = {}     -- target id -> ip
local udp = nil
local timer = nil
local timer_fast = false   -- the pending timer is a 100 ms one
local active = 0         -- requests not yet done
local was_wifi = false

local schedule
local function now() return ez.system.millis() end

local function wifi_up()
    return ez.wifi and ez.wifi.is_connected() and ez.net ~= nil and true or false
end

-- A LAN request is on its way: keep the WiFi modem out of its doze for
-- the time an answer may take (services.wifi_power, modem sleep), so the
-- reply is not held back until the access point's next beacon.
-- The socket is polled every 100 ms until fast_until (millis), after
-- that once a second; see schedule().
local FAST_POLL_MS = 100
local IDLE_POLL_MS = 1000
local FAST_HOLD_MS = 5000
local fast_until = 0

local function lan_active()
    fast_until = ez.system.millis() + FAST_HOLD_MS
    local wp = package.loaded["services.wifi_power"]
    if wp and wp.hold then wp.hold(FAST_HOLD_MS) end
end

local function ensure_udp()
    if udp or not wifi_up() then return udp end
    udp = ez.net.udp_open(0)
    return udp
end

local function mesh_up()
    return ez.mesh and ez.mesh.is_initialized and ez.mesh.is_initialized() and true or false
end

--- Registers a request type; see the header comment for spec fields.
--- @function register(name, spec)
function M.register(name, spec)
    services[name] = spec
    lan_reqs[name] = lan_reqs[name] or {}
end

--- Records the LAN address of a peer (nil forgets it).
--- @function set_lan_address(id, ip)
function M.set_lan_address(id, ip)
    addresses[id] = ip
end

--- Known LAN address of a peer, or nil.
--- @function lan_address(id)
function M.lan_address(id)
    return addresses[id]
end

--- Sends a raw datagram on the shared socket (discovery, probes).
--- Returns false without WiFi.
--- @function udp_send(name, ip, data)
function M.udp_send(name, ip, data)
    local spec = services[name]
    if not (spec and spec.port and ensure_udp()) then return false end
    lan_active()
    schedule()  -- replies arrive through poll()
    return ez.net.udp_send(udp, ip, spec.port, data) ~= nil
end

--- The path a request to `target` would try first now: "lan", "mesh" or nil.
--- @function predict(target)
function M.predict(target)
    local ip = target and (target.ip or addresses[target.id])
    local m = target and memo[target.id]
    if ip and wifi_up() and not (m and m.lan_bad_until and m.lan_bad_until - now() > 0) then
        return "lan"
    end
    if mesh_up() and target and target.mesh then return "mesh" end
    if ip and wifi_up() then return "lan" end
    return nil
end

--- Path that last answered for target id ("lan" / "mesh") or nil.
--- @function last_path(id)
function M.last_path(id)
    return memo[id] and memo[id].last or nil
end

-- Test hook: requests still in flight.
function M._active() return active end

--- Forget the remembered paths (tests, WiFi reconnect).
--- @function reset_memory()
function M.reset_memory()
    memo = {}
end

local function done(r)
    if r.done then return end
    r.done = true
    active = active - 1
    if r.key then lan_reqs[r.svc][r.key] = nil end
    if r.mesh_tag then require("services.mesh_req").cancel(r.mesh_tag) end
end

local function fail(r, reason)
    if r.done then return end
    done(r)
    if r.opts.on_fail then
        local ok, err = pcall(r.opts.on_fail, reason)
        if not ok then print("[dual_req] on_fail: " .. tostring(err)) end
    end
end

-- Hands a reply to the caller; returns true when it completed the request.
local function deliver(r, data, via, ip)
    if r.done then return false end
    local ok, res = pcall(r.opts.on_reply, data, via, ip)
    if not ok then
        print("[dual_req] on_reply: " .. tostring(res))
    elseif res == false then
        return false  -- not for this request (failed to authenticate)
    end
    done(r)
    local m = memo[r.target.id] or {}
    memo[r.target.id] = m
    m.last = via
    if via == "lan" then
        m.lan_bad_until = nil
    elseif r.lan_tried and wifi_up() then
        -- The LAN had its chance and stayed silent.
        m.lan_bad_until = now() + M.MESH_STICKY_MS
    end
    return true
end

local function send_lan(r)
    if not ensure_udp() then return false end
    local spec = services[r.svc]
    local sent = false
    lan_active()
    for _, ip in ipairs(r.ips) do
        if ez.net.udp_send(udp, ip, spec.port, r.payload) ~= nil then sent = true end
    end
    if sent then
        r.lan_tried = true
        r.lan_sends = r.lan_sends + 1
    end
    return sent
end

local function send_mesh(r)
    local spec = services[r.svc]
    if not (mesh_up() and r.mesh and spec.mesh_type) then return false end
    local mesh_req = require("services.mesh_req")
    if #r.payload > mesh_req.MAX_DATA then return false end
    r.phase = "mesh"
    r.deadline = now() + (r.opts.mesh_timeout_ms or M.MESH_TIMEOUT_MS)
    spawn(function()
        if r.done then return end
        local ok, tag = mesh_req.request(r.mesh, spec.mesh_type, r.payload, {
            timeout_ms = r.opts.mesh_timeout_ms or M.MESH_TIMEOUT_MS,
            multipart = r.opts.multipart ~= false,
            on_response = function(data) deliver(r, data, "mesh", nil) end,
            on_timeout = function() fail(r, "no answer") end,
        })
        if ok then
            r.mesh_tag = tag
            if r.done then mesh_req.cancel(tag) end
        elseif r.ips[1] and wifi_up() then
            -- Could not queue (no route key, radio busy): keep waiting on the LAN.
            r.phase = "lan"
            r.mesh_failed = true
        else
            fail(r, "could not send (no Wi-Fi and mesh unavailable)")
        end
    end)
    return true
end

-- LAN wait expired: send again, fall back to the mesh, or give up.
local function on_lan_timeout(r)
    local tries = r.opts.lan_tries or 1
    if r.mesh_failed or not mesh_up() or not r.mesh then tries = math.max(tries, LAN_ONLY_TRIES) end
    if r.lan_sends < tries and send_lan(r) then
        r.deadline = now() + (r.opts.lan_timeout_ms or M.LAN_TIMEOUT_MS)
        return
    end
    if not r.mesh_failed and send_mesh(r) then return end
    fail(r, "no answer")
end

local function poll()
    local wifi = wifi_up()
    if wifi and not was_wifi then M.reset_memory() end
    was_wifi = wifi
    if udp then
        for _ = 1, 8 do
            local data, ip = ez.net.udp_recv(udp)
            if not data then break end
            local handled = false
            for name, spec in pairs(services) do
                local ok, key = pcall(spec.lan_key, data, ip)
                local r = ok and key and lan_reqs[name][key]
                if r and deliver(r, data, "lan", ip) then handled = true; break end
            end
            if not handled then
                for _, spec in pairs(services) do
                    if spec.on_datagram then
                        local ok, err = pcall(spec.on_datagram, data, ip)
                        if not ok then print("[dual_req] datagram: " .. tostring(err)) end
                    end
                end
            end
        end
    end
    local t = now()
    local due = {}
    for _, reqs in pairs(lan_reqs) do
        for _, r in pairs(reqs) do
            if r.phase == "lan" and t - r.deadline >= 0 then due[#due + 1] = r end
        end
    end
    for _, r in ipairs(due) do on_lan_timeout(r) end
end

schedule = function()
    -- Every 100 ms while a LAN answer is awaited or something was sent in
    -- the last few seconds. With only an open socket, once a second (and
    -- on the shared whole-second timer grid): that is enough for
    -- datagrams nobody asked for, and a 100 ms timer that never stops
    -- would wake the processor ten times a second for good. The mesh side
    -- has its own sweep. Nothing to do: no timer at all.
    local fast = active > 0 or ez.system.millis() - fast_until < 0
    if timer then
        -- A slow timer is pending and a request just started: replace it.
        if timer_fast or not fast then return end
        ez.system.cancel_timer(timer)
        timer = nil
    end
    if not udp and active == 0 then return end
    timer_fast = fast
    timer = ez.system.set_timer(fast and FAST_POLL_MS or IDLE_POLL_MS, function()
        timer = nil
        local ok, err = pcall(poll)
        if not ok then print("[dual_req] poll: " .. tostring(err)) end
        schedule()
    end, not fast)
end

--- Starts a request. target = { id = string (memory key, e.g. pubkey
--- hex), ip = LAN address or nil, alt_ip = second candidate or nil,
--- mesh = pubkey hex for the mesh or nil }. opts:
---   key           LAN match key (spec.lan_key must return it for the reply)
---   on_reply(data, via, ip)  via "lan" or "mesh"; return false to reject
---                 the data (e.g. it does not authenticate) and keep waiting
---   on_fail(reason)
---   lan_timeout_ms, mesh_timeout_ms, lan_tries (default 1)
---   multipart     default true: accept multi-part mesh replies
---   no_lan / no_mesh  restrict the paths
--- Returns the request handle { via = first path tried } or nil, reason.
--- @function request(name, target, payload, opts)
function M.request(name, target, payload, opts)
    local spec = services[name]
    assert(spec, "dual_req: unknown service " .. tostring(name))
    opts = opts or {}
    local r = {
        svc = name, target = target, payload = payload, opts = opts,
        ips = {}, lan_sends = 0, done = false,
        mesh = not opts.no_mesh and target.mesh or nil,
    }
    -- Without a match key the request still needs a slot for its LAN timeout.
    r.key = opts.key or r
    local ip = target.ip or addresses[target.id]
    if ip and spec.port and not opts.no_lan then
        r.ips[1] = ip
        if target.alt_ip and target.alt_ip ~= ip then r.ips[2] = target.alt_ip end
    end
    active = active + 1
    lan_reqs[name][r.key] = r
    local m = memo[target.id]
    local skip_lan = m and m.lan_bad_until and m.lan_bad_until - now() > 0
    local mesh_ok = r.mesh and spec.mesh_type and mesh_up()
        and #payload <= require("services.mesh_req").MAX_DATA
    if r.ips[1] and wifi_up() and not (skip_lan and mesh_ok) and send_lan(r) then
        r.phase = "lan"
        r.via = "lan"
        r.deadline = now() + (opts.lan_timeout_ms or M.LAN_TIMEOUT_MS)
    elseif mesh_ok and send_mesh(r) then
        r.via = "mesh"
    else
        done(r)
        return nil, "could not send (no Wi-Fi and mesh unavailable)"
    end
    schedule()
    return r
end

--- Abandons a request: no callback runs for it any more.
--- @function cancel(handle)
function M.cancel(handle)
    if handle then done(handle) end
end

M._poll = poll  -- host tests

return M
