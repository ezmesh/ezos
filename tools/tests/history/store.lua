-- Host test for lua/util/history_merge.lua (tier merge rules).
package.path = "lua/?.lua;" .. package.path
local hm = require("util.history_merge")

local fails = 0
local function check(c, msg)
    if not c then fails = fails + 1; print("FAIL " .. msg) end
end
local function m(t, text) return { timestamp = t, text = text, sender_name = "a" } end
local function texts(l)
    local o = {}
    for _, x in ipairs(l) do o[#o + 1] = x.text end
    return table.concat(o, ",")
end

-- Overlap: archive prefix plus recent.
local arch = { m(1, "a"), m(2, "b"), m(3, "c"), m(4, "d") }
local rec = { m(3, "c"), m(4, "d"), m(5, "e") }
check(texts(hm.merge_list(arch, rec)) == "a,b,c,d,e", "overlap merge")
-- No overlap: concatenation.
check(texts(hm.merge_list({ m(1, "a") }, { m(9, "z") })) == "a,z", "gap merge")
-- Recent window empty -> list cleared.
check(#hm.merge_list(arch, {}) == 0, "empty recent clears")
check(texts(hm.merge_list(nil, rec)) == "c,d,e", "no archive")
-- A duplicate of the first recent message earlier in the archive: the
-- last occurrence wins, so nothing is duplicated.
check(texts(hm.merge_list({ m(1, "x"), m(1, "x"), m(2, "y") }, { m(1, "x"), m(3, "z") }))
      == "x,x,z", "last match wins")

-- combine: SD newer or equal wins outright.
local flash = { gen = 5, lists = { k = { m(4, "d") } }, extra = { u = 1 } }
local sd = { gen = 5, lists = { k = arch, gone = { m(1, "q") } }, extra = { u = 2 } }
check(hm.combine(flash, sd) == sd, "equal gen -> sd")
check(hm.combine(nil, sd) == sd and hm.combine(flash, nil) == flash, "single tier")
-- Flash newer: merge, keep flash extra, drop lists deleted on flash.
flash.gen = 7
flash.lists.k = { m(4, "d"), m(5, "e") }
local c = hm.combine(flash, sd)
check(texts(c.lists.k) == "a,b,c,d,e", "flash newer merge")
check(c.lists.gone == nil, "deleted list stays deleted")
check(c.extra.u == 1 and c.gen == 7, "flash extra and gen")

-- trim keeps the newest messages.
local t = hm.trim({ k = arch, s = { m(1, "a") } }, 2)
check(texts(t.k) == "c,d" and texts(t.s) == "a", "trim")
check(#arch == 4, "trim does not mutate")

if fails > 0 then print(fails .. " failure(s)"); os.exit(1) end
print("history_merge: all tests passed")
