-- Run: lua tools/tests/chat_time.lua
package.path = 'lua/?.lua;' .. package.path
local ct = require('util.chat_time')
-- Deterministic UTC calendar, independent of the host TZ.
local function utc(fmt, t) return os.date('!' .. fmt, t) end
local now = 1798200000                      -- 2026-12-25 ~12:40 UTC
local function L(e) return ct.label(e, now, utc) end

-- Clock unset: nothing is shown.
assert(ct.epoch({ timestamp = now }, 1000, 0) == nil)
assert(ct.label(now, 1000, utc) == nil)
-- Unix timestamp, counter value, future peer clock.
assert(ct.epoch({ timestamp = now - 60 }, now, 0) == now - 60)
assert(ct.epoch({ timestamp = 4242 }, now, 0) == nil)
assert(ct.epoch({ timestamp = now + 3 * 86400 }, now, 0) == nil)
-- Own DM: wire_ts wins; else a millis stamp from this boot.
assert(ct.epoch({ is_self = true, timestamp = 40000 }, now, 100000) == now - 60)
assert(ct.epoch({ is_self = true, timestamp = 40000, wire_ts = now - 5 }, now, 100000) == now - 5)
assert(ct.epoch({ is_self = true, timestamp = 900000 }, now, 100000) == nil)

assert(L(now - 60) == utc('%H:%M', now - 60))
assert(L(now - 2 * 86400):match('^%a%a%a %d%d:%d%d$'), L(now - 2 * 86400))
assert(L(now - 30 * 86400):match('^%d+ %a%a%a %d%d:%d%d$'), L(now - 30 * 86400))

-- Dividers: first dated message, >10 min gap, undated in between.
local msgs = {
    { timestamp = 5 },                        -- undated
    { timestamp = now - 3600 },               -- first dated -> divider
    { timestamp = now - 3500 },               -- 100 s later
    { timestamp = 7 },                        -- undated, no reset
    { timestamp = now - 2000 },               -- 25 min gap -> divider
    { timestamp = now - 1900 },
}
local d = ct.dividers(msgs, now, 0, utc)
assert(d[1] == nil and d[2] and d[3] == nil and d[4] == nil and d[5] and d[6] == nil)
-- New calendar day always starts a group, even within 10 min.
local mid = 1798156800                        -- 2026-12-25 00:00 UTC
d = ct.dividers({ { timestamp = mid - 60 }, { timestamp = mid + 60 } }, now, 0, utc)
assert(d[1] and d[2])
assert(next(ct.dividers(msgs, 1000, 0, utc)) == nil)

assert(ct.rssi_label(0) == '--' and ct.rssi_label(nil) == '--')
assert(ct.rssi_label(-94.6) == '-95 dBm')
assert(ct.snr_label(nil) == '--' and ct.snr_label(7.5) == '7.5 dB')
assert(select(1, ct.status('failed')) == 'not delivered' and select(2, ct.status('failed')) == 'RED')
assert(ct.status(nil) == 'sent' and ct.status('bogus') == 'sent')
-- Every label the bubbles draw is printable ASCII.
for _, s in ipairs({ 'pending', 'sent', 'delivered', 'read', 'unconfirmed', 'failed' }) do
    assert(not ct.status(s):find('[^\32-\126]'))
end
print('chat_time ok')
