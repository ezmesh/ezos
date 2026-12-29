-- Run from the repository root: lua tools/tests/dm_replay.lua
--
-- Drives lua/services/dm_replay.lua with stubbed ez.storage, ez.mesh and
-- services.contacts: the clock-rebase path only trusts signed ADVERT
-- times, and strangers cannot push a contact's replay state out.
package.path = 'lua/?.lua;' .. package.path

local files = {}
local nodes = {}
local contact_list = {}

_G.ez = {
    log = function() end,
    storage = {
        exists = function(p) return files[p] ~= nil end,
        read_file = function(p) return files[p] end,
        write_file = function(p, d) files[p] = d; return true end,
        remove = function(p) files[p] = nil; return true end,
        rename = function(a, b) files[b], files[a] = files[a], nil; return true end,
    },
    -- Not SHA-256: distinct inputs only need distinct 4-byte prefixes here.
    crypto = { sha256 = function(s)
        local h = 0
        for i = 1, #s do h = (h * 31 + s:byte(i)) % 1000003 end
        return string.pack(">I4", h) .. string.rep("\0", 28)
    end },
    mesh = { get_nodes = function() return nodes end },
}
package.loaded["services.contacts"] = { get_all = function() return contact_list end }

local replay = require("services.dm_replay")
local failures = 0
local function check(cond, msg)
    if not cond then failures = failures + 1; print("FAIL: " .. msg) end
end
local function pt(ts, text) return string.pack("<I4", ts) .. "\0" .. text end
local function key(i) return string.format("%02X", i):rep(32) end

-- Clock-rebase: floor at 2,000,000 after nine messages.
local alice = key(0xA1)
replay._reset()
for i = 1, 9 do check(replay.check(alice, pt(2000000 + i, "m" .. i)) == "new", "msg " .. i) end
local old = pt(1000, "captured")
check(replay.check(alice, old) == "stale", "old message below floor is stale")

-- An unsigned node entry with a low ADVERT time must not rebase.
nodes = { { pub_key_hex = alice, advert_timestamp = 1200, sig_valid = false } }
check(replay.check(alice, old) == "stale", "unsigned ADVERT time does not rebase")
-- A signed one (peer clock really went back) does.
nodes = { { pub_key_hex = alice, advert_timestamp = 1200, sig_valid = true } }
check(replay.check(alice, old) == "new", "signed ADVERT time rebases")
nodes = {}

-- Strangers cannot evict a contact's replay state.
replay._reset(); files = {}
local bob = key(0xB0)
contact_list = { { pub_key_hex = bob } }
check(replay.check(bob, pt(5000, "hello")) == "new", "contact first message")
for i = 1, replay.MAX_STRANGERS + 40 do
    replay.check(string.format("%016X", i) .. string.rep("0", 48), pt(6000 + i, "spam"))
end
replay.load()
check(replay.check(bob, pt(5000, "hello")) == "dup", "contact state survives stranger flood")
local lines = 0
for _ in (files[replay.SAVE_PATH] or ""):gmatch("[^\n]+") do lines = lines + 1 end
check(lines == replay.MAX_STRANGERS + 1, "stranger lines capped, got " .. lines)

-- Deferred save: check(..., true) records in memory only, flush() writes.
replay._reset(); files = {}
local carol = key(0xC0)
check(replay.check(carol, pt(7000, "one"), true) == "new", "deferred check accepts")
check(files[replay.SAVE_PATH] == nil, "deferred check does not write")
check(replay.check(carol, pt(7000, "one"), true) == "dup", "deferred state is live before the write")
replay.flush()
check(files[replay.SAVE_PATH] ~= nil, "flush writes the deferred state")
local written = files[replay.SAVE_PATH]
files[replay.SAVE_PATH] = "sentinel"
replay.flush()
check(files[replay.SAVE_PATH] == "sentinel", "flush without changes does not write")
files[replay.SAVE_PATH] = written
replay._reset()
check(replay.check(carol, pt(7000, "one")) == "dup", "flushed state survives a reload")

if failures > 0 then print(failures .. " failure(s)"); os.exit(1) end
print("dm_replay: all tests passed")
