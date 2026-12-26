-- Channel spam rules on the receive path: services.channels asks
-- services.spam_filter.check_channel() for every decrypted channel
-- message; a match is dropped (counted) or, with "show blocked" on,
-- stored marked `blocked` without raising unread. Rule matching itself is
-- C++ (tools/tests/spam_filter); ez.mesh.spam_chan_match is mocked here.
package.path = 'lua/?.lua;' .. package.path

local callback, events, plaintext = nil, {}, nil
local prefs = {}
_G.ez = {
    log = function() end,
    storage = {
        get_pref = function(k, default) if prefs[k] ~= nil then return prefs[k] end return default end,
        set_pref = function(k, v) prefs[k] = v end,
    },
    crypto = {
        public_channel_key = function() return string.rep('k', 16) end,
        channel_hash = function() return 7 end,
        hmac_sha256 = function() return 'ok' end,
        aes128_ecb_decrypt = function() return plaintext end,
    },
    mesh = {
        on_group_packet = function(fn) callback = fn end,
        get_path_hash = function() return 1 end,
        is_initialized = function() return true end,
        get_nodes = function() return {} end,
        spam_chan_match = function(name, body)
            if name and name:match('^%s*[Rr]obin%d+%s*$') then return 'Robin#', 'name' end
            if body and body:lower():find('megahertz', 1, true) then return 'megahertz', 'text' end
            return nil
        end,
    },
    bus = { subscribe = function() end,
        post = function(topic, msg) if topic == 'channel/message' then events[#events + 1] = msg end end },
}
local channels = require('services.channels')
local spam = require('services.spam_filter')
channels.init()

local function receive(content)
    plaintext = string.char(1, 0, 0, 0, 0) .. content
    callback({ channel_hash = 7, sender_hash = 2, data = 'ok' .. string.rep('x', 16) })
end

receive('Alice: hello')
assert(#events == 1 and events[1].sender_name == 'Alice')
assert(channels.get_unread('#Public') == 1)

-- Dropped: nothing stored, nothing posted, counted.
receive('Robin629 : buy now')
receive('Bob: de boeven op 868 MegaHertz')
assert(#events == 1, 'blocked messages are not posted')
assert(#channels.get_history('#Public') == 1)
assert(spam.blocked == 2)
assert(spam.recent[1].rule == 'Robin#' and spam.recent[1].kind == 'name')
assert(spam.recent[2].rule == 'megahertz' and spam.recent[2].kind == 'text')

-- A room server's inner sender is checked too.
receive('room: ' .. string.char(42, 0, 0, 0, 0) .. 'Robin1: hi')
assert(#events == 1 and spam.blocked == 3)

-- Show blocked: stored and posted, marked, no unread.
spam.set_show_blocked(true)
receive('Robin7: again')
assert(#events == 2 and events[2].blocked == true)
assert(#channels.get_history('#Public') == 2)
assert(channels.get_unread('#Public') == 1)
assert(spam.blocked == 4)

-- Rule suggestions for the bubble menu.
local s = spam.name_suggestions('DeBaron238 ')
assert(#s == 2 and s[1].rule == 'DeBaron#' and s[2].rule == 'DeBaron238')
s = spam.name_suggestions('Alice')
assert(#s == 1 and s[1].rule == 'Alice')
assert(#spam.name_suggestions('   ') == 0)
assert(#spam.name_suggestions('123')[1].rule == 3, 'all digits: exact only')
assert(spam.text_suggestion('  Bassie! Ik hoor de "boeven" op 868 megahertz!  ') == 'Bassie! Ik hoor de boeven op 868')
assert(spam.text_suggestion('caf\xc3\xa9 ok') == 'caf ok')
print('channel_spam: ok')
