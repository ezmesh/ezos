-- SOS uses ordinary authenticated DMs. An active session is persisted
-- in the NVS pref `sos_state` so a reboot (crash, brownout, flat
-- battery swap) resumes it; it expires 24 h after it started.
local M = {}

-- Persisted session record: "<start_unix>,<elapsed_s>". start_unix is 0
-- when the wall clock was unset at start. elapsed_s counts seconds the
-- device spent with SOS active and is refreshed on every send, so the
-- 24 h limit still holds across reboots when the clock is never set.
local STATE_KEY = 'sos_state'
M.MAX_AGE_S = 24 * 3600
-- Delay before the first send after a resumed session, so the radio
-- and mesh service are up before the DM is queued.
local RESUME_DELAY_MS = 30000

-- Hold or release the GPS receiver (services/gps power on demand, #327).
-- pcall: host tests run this module without the GPS service.
local function gps_hold(on, tag, opts)
    pcall(function()
        local g = require("services.gps")
        if on then g.acquire(tag, opts) else g.release(tag) end
    end)
end
local active, started, previous, remaining = false, false, nil, 0
local start_unix, elapsed_ms = 0, 0

local function now_unix()
    local t = ez.system.get_time_unix and ez.system.get_time_unix() or 0
    if not t or t < 1577836800 then return 0 end  -- unset clock (before 2020)
    return t
end

local function persist()
    ez.storage.set_pref(STATE_KEY, string.format('%d,%d', start_unix, elapsed_ms // 1000))
end

local function clear_persisted()
    if ez.storage.remove_pref then ez.storage.remove_pref(STATE_KEY)
    else ez.storage.set_pref(STATE_KEY, '') end
end

-- True once the session reached MAX_AGE_S by wall clock (when both the
-- start and the current time are known) or by accumulated active time.
local function expired()
    if elapsed_ms // 1000 >= M.MAX_AGE_S then return true end
    local now = now_unix()
    return start_unix > 0 and now > 0 and now - start_unix >= M.MAX_AGE_S
end
--- Return whether SOS transmission is enabled in RAM.
--- @function active()
function M.active() return active end
--- Return up to four saved SOS recipient public keys that are still contacts.
--- @function contacts()
function M.contacts()
    local out = {}
    for key in ez.storage.get_pref('sos_contacts', ''):gmatch('%x+') do
        if #key == 64 and require('services.contacts').get(key) then out[#out+1] = key end
        if #out == 4 then break end
    end
    return out
end
--- Return the repeat interval in minutes, clamped to 1-60.
--- @function interval()
function M.interval() return math.max(1, math.min(60, tonumber(ez.storage.get_pref('sos_interval', '5')) or 5)) end
--- Return the configured ASCII distress message, capped at 40 bytes.
--- @function message()
function M.message() return ez.storage.get_pref('sos_message', 'Please help'):gsub('[^ -~]', '?'):sub(1,40) end
--- Add or remove key from SOS recipients; caller must select a saved contact. Return false while active/at capacity, otherwise storage success.
--- @function toggle_contact(key)
function M.toggle_contact(key)
    if active then return false end
    local keys, found = M.contacts(), false
    for i, k in ipairs(keys) do if k == key then table.remove(keys,i); found = true; break end end
    if not found then
        if #keys >= 4 then return false end
        keys[#keys+1] = key
    end
    return ez.storage.set_pref('sos_contacts', table.concat(keys, ','))
end
--- Send the current distress message and GPS position (or no position) to selected saved contacts.
--- @function send()
function M.send()
    local loc = ez.gps.get_location()
    local position = 'no position'
    if loc and loc.valid and loc.age and loc.age >= 0 and loc.age < 4294967295 then
        position = string.format('%.5f,%.5f age=%ds', loc.lat, loc.lon, math.floor(loc.age / 1000))
    end
    local text = 'SOS/v1 ' .. position .. ' ' .. M.message()
    local sent = 0
    for _, key in ipairs(M.contacts()) do
        if require('services.direct_messages').send(key, text) then sent = sent + 1 end
    end
    M.status = string.format('Queued for %d contacts', sent)
end
--- Enable SOS after user confirmation and immediately send. Return true or false, error when no recipients. Caller must obtain confirmation first.
--- @function start()
function M.start()
    if active then return true end
    if #M.contacts() == 0 then return false, 'Choose SOS contacts first' end
    active, previous, remaining = true, ez.system.millis(), M.interval() * 60000
    start_unix, elapsed_ms = now_unix(), 0
    persist()
    gps_hold(true, 'sos', { kind = 'sos' })
    M.send()
    return true
end
--- Disable further SOS sends and clear the persisted session; already
--- queued DMs cannot be recalled.
--- @function stop()
function M.stop()
    active = false; M.status = 'Stopped'; gps_hold(false, 'sos')
    clear_persisted()
    pcall(function() require('services.notifications').dismiss_source('sos_self') end)
end
--- Send again when the active session reaches its elapsed-time interval.
--- @function tick()
function M.tick()
    if not active then return end
    local now = ez.system.millis()
    -- Integer mask, not `% 4294967296`: that literal is a single-precision
    -- float on the device and made dt an inexact float.
    local dt = (now - previous) & 0xFFFFFFFF
    remaining = remaining - dt
    elapsed_ms = elapsed_ms + dt
    previous = now
    if expired() then
        M.stop()
        M.status = 'Expired after 24 h'
        pcall(function() require('services.notifications').post({ title = 'SOS ended',
            body = 'SOS stopped automatically after 24 hours', source = 'sos_self' }) end)
        return
    end
    if remaining <= 0 then remaining = M.interval() * 60000; M.send(); persist() end
end
--- Recognize an incoming saved-contact SOS/v1 message and post a sticky DND-exempt alert. Returns nil; ignores unrelated messages.
--- @function receive(msg)
function M.receive(msg)
    if not msg or msg.is_self or type(msg.text) ~= 'string' or msg.text:sub(1,7) ~= 'SOS/v1 ' then return end
    if not require('services.contacts').get(msg.sender_key) then return end
    local lat, lon = msg.text:match('^SOS/v1 (-?[%d.]+),(-?[%d.]+) age=%d+s ')
    lat, lon = tonumber(lat), tonumber(lon)
    local action
    if lat and lon and lat >= -90 and lat <= 90 and lon >= -180 and lon <= 180 then
        action = { label = 'Show on map', on_press = function()
            local Map, screen = require('screens.tools.map'), require('ezui.screen')
            local state = Map.initial_state()
            state.center_lat, state.center_lon, state.zoom, state.used_saved_view = lat, lon, 14, true
            screen.push(screen.create(Map, state))
        end }
    end
    require('services.notifications').post({title = 'SOS from ' .. (msg.sender_name or 'contact'),
        body = msg.text, source = 'sos', sticky = true, bypass_dnd = true, action = action})
end
--- Start the one-second SOS timer; repeated calls are harmless.
--- @function init()
function M.init()
    if started then return end
    started = true
    M.restore()
    ez.system.set_interval(1000, M.tick)
    ez.bus.subscribe('dm/message', function(_, msg) M.receive(msg) end)
end
--- Resume a session persisted before the last reboot. Expired or
--- malformed records are cleared. A resumed session posts a sticky
--- notification and sends again after RESUME_DELAY_MS. Returns true
--- when a session was resumed. init() calls this once.
--- @function restore()
function M.restore()
    if active then return true end
    local raw = ez.storage.get_pref(STATE_KEY, '')
    local s0, e0 = tostring(raw or ''):match('^(%d+),(%d+)$')
    if not s0 then
        if raw and raw ~= '' then clear_persisted() end
        return false
    end
    start_unix, elapsed_ms = tonumber(s0), tonumber(e0) * 1000
    if expired() or #M.contacts() == 0 then
        clear_persisted(); start_unix, elapsed_ms = 0, 0
        return false
    end
    active, previous, remaining = true, ez.system.millis(), RESUME_DELAY_MS
    M.status = 'Resumed after restart'
    gps_hold(true, 'sos', { kind = 'sos' })
    pcall(function() require('services.notifications').post({ title = 'SOS still active',
        body = 'Resumed after restart. Open SOS to stop it.', source = 'sos_self',
        sticky = true, bypass_dnd = true,
        action = { label = 'Open SOS', on_press = function() M.open() end } }) end)
    return true
end

--- Push the SOS screen. Opening the screen does not start transmission.
--- @function open()
function M.open()
    local s = require('ezui.screen')
    s.push(s.create(require('screens.tools.sos'), {}))
end

--- @pref sos_contacts
--- Comma-separated public keys, maximum four saved contacts.

--- @pref sos_interval
--- String minutes, default 5, clamped to 1-60.

--- @pref sos_state
--- Active session "<start_unix>,<elapsed_s>"; removed on stop or 24 h expiry.

--- @pref sos_message
--- String default Please help; ASCII-sanitized to 40 bytes.

return M
