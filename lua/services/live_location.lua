-- Explicit, RAM-only live sharing. Transport encryption is owned by DM/channels.
local M = {}
local PREFIX = "[EZLIVE1]"
local session, last_tick
local pins = {}
-- Hold or release the GPS receiver (services/gps power on demand, #327).
-- pcall: host tests run this module without the GPS service.
local function gps_hold(on, tag)
    pcall(function()
        local g = require("services.gps")
        if on then g.acquire(tag) else g.release(tag) end
    end)
end
local now_ms, last_ms = 0, nil
local function clock()
    local raw = ez.system.millis()
    if last_ms then now_ms = now_ms + ((raw - last_ms) & 0xffffffff) end
    last_ms = raw
    return now_ms
end
local function epoch()
    return ez.system.get_time_unix() or 0
end
local function finite(n) return type(n) == "number" and n == n and math.abs(n) < math.huge end
local function position(lat, lon)
    return finite(lat) and finite(lon) and math.abs(lat) <= 90 and math.abs(lon) <= 180
end
local function ascii(s) return tostring(s or "?"):gsub("[^ -~]", "?"):sub(1, 24) end
local function private_channel(name)
    if type(name) ~= "string" or name == "#Public" then return false end
    local info = require("services.channels").get_info(name)
    return info and type(info.password) == "string" and #info.password > 0
end
--- Return whether incoming live pins are enabled (default false).
--- @function accept_incoming()
function M.accept_incoming() return ez.storage.get_pref("live_in", "0") == "1" end
--- Persist boolean value; disabling also clears received pins. Return storage success.
--- @function set_accept_incoming(value)
function M.set_accept_incoming(value)
    if not ez.storage.set_pref("live_in", value and "1" or "0") then return false end
    if not value then pins = {} end
    return true
end
local function distance(a, b)
    local r = math.pi / 180
    local v = math.sin((b.lat-a.lat)*r/2)^2
        + math.cos(a.lat*r)*math.cos(b.lat*r)*math.sin((b.lon-a.lon)*r/2)^2
    return 12742000 * math.asin(math.sqrt(math.min(1, math.max(0, v))))
end
local function send(s, text)
    if s.channel then
        if not private_channel(s.channel) then return false end
        return require("services.channels").send(s.channel, text, { live = true })
    end
    local sent = false
    for _, key in ipairs(s.contacts) do
        if require("services.contacts").is_contact(key) then
            sent = require("services.direct_messages").send(key, text, { meta = true }) or sent
        end
    end
    return sent
end
local function carrier(s, ts, expires, loc)
    return string.format("%s%s,%d,%d,%.6f,%.6f", PREFIX, s.id, ts, expires, loc.lat, loc.lon)
end
--- Stop sharing immediately and send an expiry marker best-effort if policy permits. Queued packets cannot be recalled.
--- @function stop()
function M.stop()
    local s = session
    session = nil -- Stop first, even if the transport fails.
    if s then gps_hold(false, "live") end
    if s and s.last and epoch() >= 1577836800
        and (require("services.power").current_mode() ~= "survival"
            or require("services.sos").active()) then
        send(s, carrier(s, epoch(), epoch(), { lat = 0, lon = 0 }))
    end
end
--- Start an explicitly requested sharing session; never called as a result of incoming traffic.
--- @param opts {contacts={hex_keys} OR channel=name, interval=60|300|900 seconds, duration=60..14400 seconds, distance=0..10000 meters}. Requires a valid wall clock and 1-8 saved contacts or a joined private channel.
--- @return true or false, error; refuses to replace an active session.
--- @function start(opts)
function M.start(opts)
    if session then return false, "Stop the current session first" end
    opts = opts or {}
    local interval, duration, moved = opts.interval, opts.duration, opts.distance
    if interval ~= 60 and interval ~= 300 and interval ~= 900 then return false, "Choose 1, 5 or 15 minutes" end
    if not finite(duration) or duration % 1 ~= 0 or duration < 60 or duration > 14400 then
        return false, "Duration must be 1-240 minutes"
    end
    if not finite(moved) or moved < 0 or moved > 10000 then return false, "Distance must be 0-10000 m" end
    if epoch() < 1577836800 then return false, "Sync the clock before sharing" end
    local keys, seen = {}, {}
    for _, key in ipairs(opts.contacts or {}) do
        if type(key) ~= "string" or not require("services.contacts").is_contact(key) then
            return false, "Choose saved contacts"
        end
        if not seen[key] then keys[#keys+1] = key; seen[key] = true end
    end
    if opts.channel then
        if #keys > 0 or not private_channel(opts.channel) then return false, "Choose a private channel only" end
    elseif #keys == 0 or #keys > 8 then return false, "Choose 1-8 contacts" end
    local id = ez.crypto.random_bytes(8)
    if not id or #id ~= 8 then return false, "Random source unavailable" end
    session = { contacts = keys, channel = opts.channel, interval = interval,
        duration = duration, distance = moved, started = clock(),
        id = (id:gsub(".", function(c) return string.format("%02x", c:byte()) end)),
        status = "Waiting for GPS", count = 0 }
    gps_hold(true, "live")
    return true
end
--- Return {active, text, count?, remaining?}; remaining is seconds.
--- @function status()
function M.status()
    if not session then return { active = false, text = "Sharing OFF" } end
    return { active = true, text = session.status, count = session.count,
        remaining = math.max(0, math.ceil((session.duration*1000 - (clock()-session.started))/1000)) }
end
--- Advance the session, send fresh GPS fixes when due and enforce power/movement/expiry gates.
--- @function tick()
function M.tick()
    local ms = clock()
    local s = session
    if not s then return end
    local remaining = s.duration - (ms-s.started)/1000
    if remaining <= 0 then M.stop(); return end
    local mode = require("services.power").current_mode()
    -- Only an explicitly active SOS exempts an already-confirmed session.
    if mode == "survival" and not require("services.sos").active() then
        s.status = "Paused: survival power"; return
    end
    local interval = s.interval * (mode == "frugal" and 2 or 1)
    if s.last_at and ms-s.last_at < interval*1000 then return end
    if s.attempt_at and ms-s.attempt_at < interval*1000 then return end
    local loc = require("services.gps").get_location()
    if not loc or not loc.valid or not finite(loc.age) or loc.age > 5000 or loc.age < 0
        or not position(loc.lat, loc.lon) then s.status = "Waiting for GPS"; return end
    if s.last and distance(s.last, loc) < s.distance then s.status = "Waiting for movement"; return end
    local ts = epoch()
    if ts < 1577836800 then s.status = "Waiting for clock"; return end
    -- Expiry is bounded even when stationary, stopped or powered off without a final packet.
    local expires = ts + math.max(1, math.floor(math.min(remaining, interval*2)))
    s.attempt_at = ms
    if send(s, carrier(s, ts, expires, loc)) then
        s.last = { lat = loc.lat, lon = loc.lon }; s.last_at = ms
        s.count = s.count + 1; s.status = "Sharing ON"
    else s.status = "Send failed; will retry" end
end
--- Called only after the existing transport has checked/decrypted a message.
--- No inbound packet can start sharing, request a reply, or modify preferences.
--- @function receive(text, source)
function M.receive(text, source)
    if type(text) ~= "string" or text:sub(1, #PREFIX) ~= PREFIX then return false end
    if not M.accept_incoming() then return true end
    if type(source) ~= "table" then return true end
    local key
    if source.channel then
        if not private_channel(source.channel) then return true end
        key = "ch:" .. source.channel .. ":"
    elseif source.key and require("services.contacts").is_contact(source.key) then
        key = source.key .. ":"
    else return true end
    if #text > 120 then return true end
    local id, ts, expires, lat, lon = text:sub(#PREFIX+1):match("^([0-9a-f]+),(%d+),(%d+),(-?%d+%.%d+),(-?%d+%.%d+)$")
    if not id or #id ~= 16 then return true end
    ts, expires, lat, lon = tonumber(ts), tonumber(expires), tonumber(lat), tonumber(lon)
    local now = epoch()
    if now < 1577836800 or not position(lat, lon) or ts > now+30 or now-ts > 3600
        or expires < ts or expires-ts > 3600 then return true end
    key = key .. id
    local old = pins[key]
    if old and ts <= old.ts then
        if expires == ts and ts == old.ts then pins[key] = nil end
        return true
    end
    -- A stop marker is an empty lifetime, even if the sender clock is ahead.
    if expires == ts or expires <= now then pins[key] = nil; return true end
    local count = 0
    for k, p in pairs(pins) do
        if p.expires <= now or clock()-p.received >= p.ttl then pins[k] = nil else count = count+1 end
    end
    if not old and count >= 32 then return true end
    pins[key] = { lat = lat, lon = lon, ts = ts, expires = expires,
        received = clock(), ttl = (expires-now)*1000,
        name = ascii(source.name), role = 1, pub_key_hex = source.key,
        channel = source.channel }
    return true
end
--- Return current received pins as map-node records, pruning expired or no-longer-authorized entries.
--- @function peers()
function M.peers()
    if not M.accept_incoming() then pins = {}; return {} end
    local out, now, ms = {}, epoch(), clock()
    for k, p in pairs(pins) do
        if now < 1577836800 or p.expires <= now or ms-p.received >= p.ttl
            or (p.channel and not private_channel(p.channel))
            or (p.pub_key_hex and not require("services.contacts").is_contact(p.pub_key_hex)) then
            pins[k] = nil
        else
            out[#out+1] = { lat = p.lat, lon = p.lon, role = 1, name = p.name,
                pub_key_hex = p.pub_key_hex, live_age = math.max(0, now-p.ts),
                channel = p.channel }
        end
    end
    return out
end
--- Called by the existing UI loop: do not consume a scarce firmware timer slot.
--- @function update()
function M.update()
    local ms = clock()
    if not last_tick or ms-last_tick >= 1000 then
        last_tick = ms
        M.tick()
    end
end

--- @pref live_in
--- String 0/1, default 0: accept incoming pins. Outbound sessions are RAM-only.

return M
