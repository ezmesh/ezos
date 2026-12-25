-- Host test: channels.leave() removes every per-channel pref and the saved
-- history, keeps prefs shared with another joined channel, survives a
-- re-join, and the one-time orphan sweep only removes per-channel keys
-- that no joined channel (or #Public) owns.
package.path = 'lua/?.lua;' .. package.path

local prefs = {
    -- Orphans from a channel left on older firmware.
    ch_h__oldchan = "500", ch_n__oldchan = "none", ch_s__oldchan = "nl",
    ch_p__oldchan = "1",
    -- #Public's own prefs and an unrelated key must survive the sweep.
    ch_p__Public = "1", ch_n__Public = "mentions", ch_hist = "x",
    joined_channels = "",
}
local removed_stores, cancelled = {}, {}
local timer_id = 0
_G.ez = {
    log = function() end,
    storage = {
        get_pref = function(k, d) if prefs[k] ~= nil then return prefs[k] end return d end,
        set_pref = function(k, v) assert(#k <= 15, k) prefs[k] = v return true end,
        remove_pref = function(k) prefs[k] = nil return true end,
        list_prefs = function()
            local t = {}
            for k in pairs(prefs) do t[#t + 1] = { key = k, type = "string" } end
            return t
        end,
    },
    crypto = {
        public_channel_key = function() return string.rep('P', 16) end,
        derive_channel_key = function(p) return (p .. string.rep('x', 16)):sub(1, 16) end,
        channel_hash = function(k) return k:byte(1) end,
    },
    mesh = { on_group_packet = function() end, is_initialized = function() return true end },
    bus = { post = function() end, subscribe = function() end },
    system = {
        set_timer = function() timer_id = timer_id + 1 return timer_id end,
        cancel_timer = function(id) cancelled[id] = true end,
    },
}
package.loaded['services.history_store'] = {
    available = function() return true end,
    is_loaded = function() return false end, load = function() end,
    save = function() end, clear = function() end,
    remove = function(n) removed_stores[#removed_stores + 1] = n end,
}

local ch = require('services.channels')
ch.init()

-- Sweep: orphans gone, #Public and unrelated keys kept, runs once.
assert(prefs.ch_h__oldchan == nil and prefs.ch_n__oldchan == nil)
assert(prefs.ch_s__oldchan == nil and prefs.ch_p__oldchan == nil)
assert(prefs.ch_p__Public == "1" and prefs.ch_n__Public == "mentions")
assert(prefs.ch_hist == "x")
assert(prefs.chpref_gc1 == "1")

-- Two channels whose names used to truncate to the same pref keys now
-- get distinct ones; a short name keeps the plain key.
local A, B, C = "#hikingclubAAAA", "#hikingclubBBBB", "#hikingcl"
assert(ch.join(A, "pa")); assert(ch.join(B, "pb")); assert(ch.join(C, "pc"))
local function keys(name)
    local t = {}
    for _, p in ipairs({ "ch_h", "ch_p", "ch_n", "ch_s" }) do
        local k = ch._pref_key(p, name)
        assert(#k <= 15, k)
        t[#t + 1] = k
    end
    return t
end
assert(ch._pref_key("ch_h", C) == "ch_h__hikingcl")
assert(ch._pref_key("ch_h", A) ~= ch._pref_key("ch_h", B))
assert(ch._pref_key("ch_h", "#a b") ~= ch._pref_key("ch_h", "#a_b"))
for _, n in ipairs({ A, C }) do
    ch.set_history_limit(n, 500)
    ch.set_notify_mode(n, "none")
    assert(ch.set_scope(n, "*"))
    ch.set_history_saved(n, true)
end
for _, k in ipairs(keys(A)) do assert(prefs[k] ~= nil, k) end
for _, k in ipairs(keys(C)) do assert(prefs[k] ~= nil, k) end
assert(ch.get_notify_mode(B) ~= "none", "B does not inherit A's settings")
-- A value under the old truncated key is still read.
prefs["ch_n__hikingclu"] = "none"
assert(ch.get_notify_mode(B) == "none", "legacy key fallback")

-- Leaving A removes its keys; the legacy key B still reads stays.
assert(ch.leave(A))
for _, k in ipairs(keys(A)) do assert(prefs[k] == nil, "left " .. k) end
assert(prefs["ch_n__hikingclu"] == "none")
assert(removed_stores[#removed_stores] == "ch/" .. A)

-- Leaving B (last reader of the legacy key) removes it; C untouched.
assert(ch.leave(B))
assert(prefs["ch_n__hikingclu"] == nil)
for _, k in ipairs(keys(C)) do assert(prefs[k] ~= nil, "kept " .. k) end

-- Leaving C removes its prefs and history; re-joining starts at defaults.
assert(ch.leave(C))
for _, k in ipairs(keys(C)) do assert(prefs[k] == nil, k) end
assert(removed_stores[#removed_stores] == "ch/" .. C)
assert(ch.join(C, "pc"))
assert(ch.get_history_limit(C) == 200)
assert(ch.get_notify_mode(C) ~= "none")
assert(ch.is_history_saved == nil or not ch.is_history_saved(C))

-- #Public cannot be left; its prefs stay.
assert(not ch.leave("#Public"))
assert(prefs.ch_p__Public == "1")
print("channel_leave: ok")
