-- Run: lua tools/tests/notify_sound.lua
-- Covers util.notify_sound and how services.notifications applies it
-- (source mute, DND + exemptions, focus suppression, the pref).
package.path = 'lua/?.lua;' .. package.path
local ns = require('util.notify_sound')

assert(ns.choose('dm', false, true) == 'notification')
assert(ns.choose('mention', false, true) == 'caution')
assert(ns.choose('channel', false, true) == 'select')
assert(ns.choose('dm', true, true) == nil)          -- DND silent
assert(ns.choose('dm', false, false) == nil)        -- pref off
assert(ns.choose(nil, false, true) == nil)          -- non-chat source
assert(ns.channel_kind(true) == 'mention' and ns.channel_kind(false) == 'channel')
-- Three distinct samples.
assert(ns.SAMPLES.dm ~= ns.SAMPLES.mention and ns.SAMPLES.mention ~= ns.SAMPLES.channel)

-- Integration with services.notifications using a stubbed ez.
local prefs, played = {}, {}
_G.ez = {
    storage = {
        get_pref = function(k, d) local v = prefs[k]; if v == nil then return d end; return v end,
        set_pref = function(k, v) prefs[k] = v end,
    },
    system = { millis = function() return 1000 end },
    bus = { post = function() end, subscribe = function() end },
    log = function() end,
}
package.loaded['services.ui_sounds'] = {
    play_notification = function(stem) played[#played + 1] = stem end,
    notifications_enabled = function()
        local v = prefs.notif_snd; return v == nil or v == true or v == 1 or v == '1'
    end,
}
local focused = nil
package.loaded['ezui.screen'] = { peek = function() return focused end }
local notif = require('services.notifications')

local function post(o) played = {}; notif.post(o); return played[1] end
assert(post({ title = 'A', source = 'dm', sound = 'dm' }) == 'notification')
assert(post({ title = 'A', source = 'channel', sound = 'channel' }) == 'select')
assert(post({ title = 'A', source = 'system' }) == nil)
-- Source muted -> no post, no sound.
prefs.notify_dm = '0'
assert(post({ title = 'A', source = 'dm', sound = 'dm' }) == nil)
prefs.notify_dm = nil
-- Pref off.
prefs.notif_snd = false
assert(post({ title = 'A', source = 'dm', sound = 'dm' }) == nil)
prefs.notif_snd = nil
-- DND manual: silent, unless a mention exemption is allowed.
prefs.dnd_manual = '1'
assert(post({ title = 'A', source = 'channel', sound = 'mention', dnd_mention = true }) == nil)
prefs.dnd_mentions = '1'
assert(post({ title = 'A', source = 'channel', sound = 'mention', dnd_mention = true }) == 'caution')
assert(post({ title = 'A', source = 'channel', sound = 'channel' }) == nil)
prefs.dnd_manual = nil; prefs.dnd_mentions = nil
-- Focused conversation: post_unless_focused suppresses post and sound.
focused = { _state = { contact_key = 'k' } }
played = {}
notif.post_unless_focused({ title = 'A', source = 'dm', sound = 'dm' },
    function(inst) return inst._state.contact_key == 'k' end)
assert(#played == 0)
notif.post_unless_focused({ title = 'A', source = 'dm', sound = 'dm' },
    function(inst) return inst._state.contact_key == 'other' end)
assert(played[1] == 'notification')

print('notify_sound: ok')
