-- Host test: the joined-channel pref round-trips names and passwords that
-- contain the '|', ';' and '%' characters (issue #448), and prefs written
-- by older firmware (no "2" marker, no escaping) still load.
package.path = 'lua/?.lua;' .. package.path

local prefs = {}
_G.ez = {
    log = function() end,
    storage = {
        get_pref = function(k, d) if prefs[k] ~= nil then return prefs[k] end return d end,
        set_pref = function(k, v) prefs[k] = v return true end,
        remove_pref = function(k) prefs[k] = nil return true end,
        list_prefs = function() return {} end,
    },
    crypto = {
        public_channel_key = function() return string.rep('P', 16) end,
        derive_channel_key = function(p) return (p .. string.rep('x', 16)):sub(1, 16) end,
        channel_hash = function(k) return k:byte(1) end,
    },
    mesh = { on_group_packet = function() end, is_initialized = function() return true end },
    bus = { post = function() end, subscribe = function() end },
    system = { set_timer = function() return 1 end, cancel_timer = function() end },
}
package.loaded['services.history_store'] = {
    available = function() return true end,
    is_loaded = function() return false end, load = function() end,
    save = function() end, clear = function() end, remove = function() end,
}

local function boot(pref)
    package.loaded['services.channels'] = nil
    prefs = { joined_channels = pref, chpref_gc1 = "1" }
    local ch = require('services.channels')
    ch.init()
    return ch
end

-- Names and passwords with separators survive a save + reboot.
local ch = boot("")
assert(ch.join("#a|b;c", "pw|x;y%41"))
local saved = prefs.joined_channels
assert(saved:sub(1, 2) == "2;", saved)
ch = boot(saved)
assert(ch.is_joined("#a|b;c"), saved)
assert(ch.get_info("#a|b;c").password == "pw|x;y%41")
assert(not ch.is_joined("#a"))

-- Legacy prefs: read as-is, '%' sequences are not decoded.
ch = boot("#old|pass%41|0;#hid|p2|1")
assert(ch.is_joined("#old") and ch.get_info("#old").password == "pass%41")
assert(ch.get_info("#hid").hidden == true)

print("channel_pref_escape: ok")
