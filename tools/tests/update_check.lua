-- Run: lua tools/tests/update_check.lua
-- Pure helpers of services/update_check and util/notices.
package.path = 'lua/?.lua;' .. package.path
ez = { storage = { get_pref = function(_, d) return d end }, system = {} }
local u = require('services.update_check')
local notices = require('util.notices')

assert(u.compare_versions("0.1.3", "0.1.2") == 1)
assert(u.compare_versions("0.1.2+test.abc", "0.1.2") == 0)
assert(u.compare_versions("0.2.0", "0.10.0") == -1)
assert(u.compare_versions("x", "0.1.0") == nil)

local cur = { sha = "aaaaaaa111", version = "0.1.2", built_at = "2026-12-01T10:00:00Z" }
assert(not u.is_newer({ sha = "aaaaaaa999", version = "0.1.3" }, cur), "same sha prefix")
assert(u.is_newer({ sha = "bbbbbbb", version = "0.1.3" }, cur))
assert(not u.is_newer({ sha = "bbbbbbb", version = "0.1.1" }, cur), "older version")
assert(u.is_newer({ sha = "bbbbbbb", version = "0.1.2+test.bbbbbbb",
    built_at = "2026-12-02T00:00:00Z" }, cur), "newer test build")
assert(not u.is_newer({ sha = "bbbbbbb", version = "0.1.2+test.bbbbbbb",
    built_at = "2026-11-30T00:00:00Z" }, cur), "older test build")
assert(not u.is_newer({ sha = "bbbbbbb", version = "0.1.3" }, { version = "0.1.2" }),
    "local build never offered")
assert(not u.is_newer(nil, cur))
-- Local builds (issue #589): same base as CI, ordered by commit time.
local dev = { sha = "b895b3d", version = "0.1.2+dev.b895b3d", built_at = "2026-12-20T09:00:00Z" }
local rel = { sha = "8d8fc93aaaa", version = "0.1.2+test.8d8fc93", built_at = "2026-12-22T10:00:00Z" }
assert(u.is_newer(rel, dev), "release built after the local commit")
assert(not u.is_newer(rel, { sha = "b895b3d", version = "0.1.2+dev.b895b3d",
    built_at = "2026-12-23T00:00:00Z" }), "local commit newer than release")
assert(not u.is_newer(rel, { sha = "8d8fc93-dirty", version = "0.1.2+dev.8d8fc93",
    built_at = "2026-12-21T00:00:00Z" }), "dirty build of the release commit")
assert(not u.is_newer(rel, { sha = "b895b3d", version = "0.1.2" }), "pre-#589 local build")
assert(not u.is_newer({ sha = "bbbbbbb", version = "0.1.2", built_at = "2026-12-02" },
    { sha = "ccccccc", version = "0.1.2" }), "same version, no local timestamp")

assert(u.short_label({ version = "0.1.2+test.abcdef12" }) == "abcdef1")
assert(u.short_label({ version = "0.1.3" }) == "0.1.3")

local versions = {
    { version = "0.1.4", groups = {
        features = { { type = "feat", description = "desktop notices" } },
        fixes = { { type = "fix", description = "dm retry" } },
        other = { { type = "docs", description = "manual" },
                  { type = "perf", description = "faster flush" } } } },
    { version = "0.1.3", groups = { features = {
        { type = "feat", description = "calculator" } } } },
    { version = "0.1.2", groups = { features = {
        { type = "feat", description = "already installed" } } } },
}
local lines, total = u.summarize(versions, "0.1.2", 3)
assert(total == 4, total)
assert(#lines == 3)
assert(lines[1] == "New: Desktop notices", lines[1])
assert(lines[2] == "Fix: Dm retry")
assert(lines[3] == "Faster: Faster flush")
lines, total = u.summarize(versions, "0.1.2+test.x", 10)
assert(total == 4 and lines[4] == "New: Calculator")
lines, total = u.summarize(nil, "0.1.2")
assert(#lines == 0 and total == 0)

local l = notices.build({})
assert(#l == 0)
l = notices.build({ update = "0.1.3", power_mode = "frugal", battery_pct = 25,
    boot_errors = 2 })
assert(#l == 3)
assert(l[1].id == "boot" and l[1].text == "2 services failed")
assert(l[2].id == "update" and l[2].text == "Update 0.1.3")
assert(l[3].id == "power" and l[3].text == "Battery 25%")
l = notices.build({ update = "0.1.3", power_mode = "survival", battery_pct = 8 })
assert(l[1].id == "power" and l[2].id == "update")
l = notices.build({ power_mode = "survival", charging = true })
assert(#l == 0, "charging hides low battery")
l = notices.build({ update = "x", power_mode = "frugal", boot_errors = 1 }, 2)
assert(#l == 2 and l[1].text == "1 service failed")
-- Unread DMs and notifications (issue #397).
l = notices.build({ dm_unread = 2, dm_convs = 1, dm_name = "Alice", dm_key = "ab",
    notif_unread = 1 })
assert(#l == 2 and l[1].id == "dm" and l[1].text == "2 unread from Alice")
assert(l[1].action == "dm" and l[1].arg == "ab")
assert(l[2].id == "notif" and l[2].text == "1 notification")
l = notices.build({ dm_unread = 5, dm_convs = 3, dm_name = "Bob", boot_errors = 1,
    notif_unread = 4, update = "x" })
assert(l[1].id == "boot" and l[2].id == "dm" and l[2].text == "5 unread messages")
assert(l[3].id == "update", "notifications drop below the update at MAX 3")
print("update_check: ok")
