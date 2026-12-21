-- SOS uses ordinary authenticated DMs; activation is deliberately RAM-only.
local M = {}

-- Hold or release the GPS receiver (services/gps power on demand, #327).
-- pcall: host tests run this module without the GPS service.
local function gps_hold(on, tag, opts)
    pcall(function()
        local g = require("services.gps")
        if on then g.acquire(tag, opts) else g.release(tag) end
    end)
end
local active, started, previous, remaining = false, false, nil, 0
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
    gps_hold(true, 'sos', { kind = 'sos' })
    M.send()
    return true
end
--- Disable further SOS sends in RAM; already queued DMs cannot be recalled.
--- @function stop()
function M.stop() active = false; M.status = 'Stopped'; gps_hold(false, 'sos') end
--- Send again when the active session reaches its elapsed-time interval.
--- @function tick()
function M.tick()
    if not active then return end
    local now = ez.system.millis()
    remaining = remaining - ((now - previous) % 4294967296)
    previous = now
    if remaining <= 0 then remaining = M.interval() * 60000; M.send() end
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
    ez.system.set_interval(1000, M.tick)
    ez.bus.subscribe('dm/message', function(_, msg) M.receive(msg) end)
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

--- @pref sos_message
--- String default Please help; ASCII-sanitized to 40 bytes.

return M
