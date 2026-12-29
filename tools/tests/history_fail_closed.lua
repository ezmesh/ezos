-- Host test for issue #445: a history tier that exists but cannot be
-- read (read error, short read, bad seal, file over the read cap) must
-- never be overwritten by a later save. The store goes read-only for
-- that tier, reports it through degraded(), and tells the user.
-- Run from the repo root: lua tools/tests/history_fail_closed.lua
package.path = "lua/?.lua;" .. package.path

local files, fail_read, short_size = {}, {}, {}
local notes, events = {}, {}
local sd_present = true

_G.ez = {
    log = function() end,
    bus = { post = function(t, d) events[#events + 1] = { t, d } end },
    crypto = {
        sha256 = function(s) return s end,
        bytes_to_hex = function(s) return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end,
    },
    identity = {
        history_available = function() return true end,
        history_seal = function(_, json) return "SEAL" .. json end,
        history_open = function(_, blob)
            if blob:sub(1, 4) ~= "SEAL" then return nil, "auth" end
            return blob:sub(5)
        end,
    },
    storage = {
        is_sd_available = function() return sd_present end,
        exists = function(p) return files[p] ~= nil or p == "/fs/hist" or p == "/sd/ezos" or p == "/sd/ezos/hist" end,
        mkdir = function() return true end,
        read_file = function(p)
            if fail_read[p] then return nil, "I/O error" end
            local d = files[p]
            if not d then return nil, "File not found" end
            if short_size[p] then return d:sub(1, short_size[p]) end
            return d
        end,
        file_size = function(p) return files[p] and #files[p] or nil end,
        write_file = function(p, d) files[p] = d; return true end,
        rename = function(a, b) files[b] = files[a]; files[a] = nil; return true end,
        remove = function(p) files[p] = nil; return true end,
        json_encode = function(t)
            -- Tiny encoder for the shape history_store writes.
            local function enc(v)
                if type(v) == "table" then
                    local parts = {}
                    for k, x in pairs(v) do parts[#parts + 1] = string.format("[%q]=%s", k, enc(x)) end
                    return "{" .. table.concat(parts, ",") .. "}"
                elseif type(v) == "string" then return string.format("%q", v)
                else return tostring(v) end
            end
            return enc(t)
        end,
        json_decode = function(s)
            local f = load("return " .. s, "j", "t", {})
            return f and f() or nil
        end,
    },
}
package.loaded["services.notifications"] = {
    post = function(o) notes[#notes + 1] = o; return #notes end,
}

local hs = require("services.history_store")
local fpath, spath = hs.paths("dm")

local fails = 0
local function check(c, msg) if not c then fails = fails + 1; print("FAIL " .. msg) end end
local function msgs(n)
    local l = {}
    for i = 1, n do l[i] = { timestamp = i, text = "m" .. i, sender_name = "a" } end
    return l
end
local function reset()
    files, fail_read, short_size, notes, events = {}, {}, {}, {}, {}
    sd_present = true
    package.loaded["services.history_store"] = nil
    hs = require("services.history_store")
end

-- Seed an SD archive of 500 messages and a 50-message flash window.
local function seed()
    files[spath] = ez.identity.history_seal("dm", ez.storage.json_encode({ v = 1, gen = 3, lists = { k = msgs(500) } }))
    files[fpath] = ez.identity.history_seal("dm", ez.storage.json_encode({ v = 1, gen = 3, lists = { k = msgs(50) } }))
end

-- Each way the SD read can fail must keep the archive byte for byte.
local cases = {
    { "read error", function() fail_read[spath] = true end },
    { "short read", function() short_size[spath] = 100 end },
    { "bad seal",   function() files[spath] = "XXXX" .. files[spath] end },
}
for _, c in ipairs(cases) do
    reset(); seed(); c[2]()
    local before = files[spath]
    local data = hs.load("dm")
    check(data ~= nil and hs.is_loaded("dm"), c[1] .. ": load still returns the readable tier")
    local d = hs.degraded("dm")
    check(d and d.sd and not d.flash, c[1] .. ": SD tier marked degraded")
    check(#notes == 1, c[1] .. ": user notified once")
    -- Two saves (the debounced one and a later one) must both skip SD.
    hs.save("dm", { k = msgs(51) }, nil, 50)
    hs.save("dm", { k = msgs(52) }, nil, 50)
    check(files[spath] == before, c[1] .. ": SD archive not overwritten")
    check(#notes == 1, c[1] .. ": no repeated notification per save")
    check(files[fpath]:find("m52", 1, true) ~= nil, c[1] .. ": flash still saved")
    local saw = false
    for _, e in ipairs(events) do if e[1] == "history/degraded" then saw = true end end
    check(saw, c[1] .. ": history/degraded posted")
end

-- Unreadable flash tier: flash kept, full SD archive still saved.
reset(); seed(); fail_read[fpath] = true
local fbefore = files[fpath]
hs.load("dm")
check(hs.degraded("dm").flash, "flash degraded")
hs.save("dm", { k = msgs(501) }, nil, 50)
check(files[fpath] == fbefore, "flash copy not overwritten")
check(files[spath]:find("m501", 1, true) ~= nil, "SD archive still written")

-- A transient SD error that goes away: the next save re-reads, merges
-- the archive and writes it again.
reset(); seed(); fail_read[spath] = true
hs.load("dm")
fail_read[spath] = nil
local window = {}
for i = 451, 500 do window[#window + 1] = { timestamp = i, text = "m" .. i, sender_name = "a" } end
local lists = { k = window }
lists.k[51] = { timestamp = 501, text = "new", sender_name = "a" }
hs.save("dm", lists, nil, 50)
check(hs.degraded("dm") == nil, "recovered after transient error")
check(#lists.k == 501, "archive merged back before writing")
check(files[spath]:find('"new"', 1, true) ~= nil, "SD written after recovery")

-- Missing files are not errors: a fresh store saves both tiers.
reset()
hs.load("dm")
check(hs.degraded("dm") == nil and #notes == 0, "missing is not degraded")
hs.save("dm", { k = msgs(3) }, nil, 50)
check(files[fpath] and files[spath], "fresh store writes both tiers")

-- An explicit clear is allowed to replace a degraded store.
reset(); seed(); fail_read[spath] = true
hs.load("dm")
fail_read[spath] = nil
check(hs.clear("dm"), "clear writes flash")
check(files[spath] == nil and hs.degraded("dm") == nil, "clear removes SD copy and degraded mark")

if fails > 0 then print(fails .. " failure(s)"); os.exit(1) end
print("history_fail_closed: all tests passed")
