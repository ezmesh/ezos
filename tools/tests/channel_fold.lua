-- Re-send folding in services.channels: a client that repeats a channel
-- message with one more trailing space on the sender name (and a new
-- timestamp) shows as one bubble with `sent` / `copies`; the copy is
-- posted flagged is_repeat so it raises no unread count or notification.
package.path = 'lua/?.lua;' .. package.path

local callback, events, plaintext = nil, {}, nil
local prefs = {}
local now = 1800000000
_G.ez = {
    log = function() end,
    system = { get_time_unix = function() return now end, millis = function() return 0 end },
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
        spam_chan_match = function() return nil end,
    },
    bus = { subscribe = function() end,
        post = function(topic, msg) if topic == 'channel/message' then events[#events + 1] = msg end end },
}
local channels = require('services.channels')
channels.init()

local function le32(v)
    return string.char(v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF)
end
local function receive(ts, content, rssi)
    plaintext = le32(ts) .. string.char(0) .. content
    callback({ channel_hash = 7, data = 'ok' .. string.rep('x', 16), rssi = rssi or -90, snr = 4, hop_count = 2 })
end
local function hist() return channels.get_history('#Public') end

local T = 1799990000
receive(T, 'Lord: hello all')
assert(#events == 1 and channels.get_unread('#Public') == 1)

-- A relay copy of the same packet: "(x2)", no re-send.
receive(T, 'Lord: hello all', -100)
assert(#hist() == 1 and hist()[1].count == 2 and not hist()[1].sent)

-- Re-sends with trailing spaces and a new timestamp fold.
receive(T + 60, 'Lord : hello all', -80)
receive(T + 120, 'Lord  : hello all ', -85)
assert(#hist() == 1, 'folded into one bubble')
local m = hist()[1]
assert(m.sender_name == 'Lord' and m.sent == 3 and #m.copies == 3)
assert(m.copies[1].ts == T and m.copies[2].ts == T + 60 and m.copies[3].rssi == -85)
assert(m.timestamp == T, 'bubble keeps the first copy time')
assert(#events == 4 and events[3].is_repeat and events[4].is_repeat)
assert(channels.get_unread('#Public') == 1, 'a fold is not a new unread message')

-- A relay copy of a re-send does not count as another transmission.
receive(T + 60, 'Lord : hello all', -70)
assert(hist()[1].sent == 3 and hist()[1].rssi_max == -70)

-- Interleaved message from someone else, then another re-send: still folds.
receive(T + 200, 'Other: hi')
receive(T + 300, 'Lord   : hello all')
assert(#hist() == 2 and hist()[1].sent == 4)
assert(channels.get_unread('#Public') == 2)

-- Outside the 30-minute window: a new message.
receive(T + 1801, 'Lord    : hello all')
assert(#hist() == 3 and hist()[3].sender_name == 'Lord' and not hist()[3].sent)
assert(channels.get_unread('#Public') == 3)

-- Different text never folds.
receive(T + 1900, 'Lord: hello all!')
assert(#hist() == 4)

-- Copy records are capped; the first transmission is kept.
for i = 1, 12 do receive(T + 1801 + i, string.rep(' ', i) .. 'X', -1) end
receive(T + 4000, 'Cap: x')
for i = 1, 12 do receive(T + 4000 + i, 'Cap' .. string.rep(' ', i) .. ': x') end
local c = hist()[#hist()]
assert(c.sender_name == 'Cap' and c.sent == 13 and #c.copies == 8)
assert(c.copies[1].ts == T + 4000 and c.copies[8].ts == T + 4012)

-- Rows for "Show copies".
local rows = require('util.chat_time').copy_rows(c, T + 4100)
assert(#rows == 9 and rows[9].title == '5 older copies not kept')
assert(rows[1].title:match('^#1  %d%d:%d%d$'), rows[1].title)
assert(rows[1].subtitle == 'Signal -90 dBm | SNR 4.0 dB | 2 hops', rows[1].subtitle)
print('channel_fold: ok')
