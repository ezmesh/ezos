-- Host test for signal-test flood mode and coverage logging:
-- lua/util/hop_path.lua, lua/services/coverage_log.lua and the reply
-- data codec in lua/services/signal_test.lua.
package.path = "lua/?.lua;" .. package.path

local fails = 0
local function eq(got, want, what)
    if got ~= want then
        fails = fails + 1
        print(("FAIL %s: got %s, want %s"):format(what, tostring(got), tostring(want)))
    end
end

-- Minimal ez.* stubs: an in-memory file system and a settable clock.
local files, clock_ms, unix = {}, 1000, 1766800000
local fix = nil
_G.ez = {
    system = {
        millis = function() return clock_ms end,
        get_time_unix = function() return unix end,
    },
    storage = {
        mkdir = function() return true end,
        write_file = function(p, d) files[p] = d return true end,
        append_file = function(p, d)
            if not files[p] then return false end
            files[p] = files[p] .. d
            return true
        end,
        read_file = function(p) return files[p] end,
        list_dir = function()
            local out = {}
            for p, d in pairs(files) do
                out[#out + 1] = { name = p:match("[^/]+$"), size = #d, is_dir = false }
            end
            return out
        end,
    },
    gps = {
        get_location = function() return fix end,
        get_satellites = function() return { count = 7 } end,
    },
    bus = { post = function() end },
    log = function() end,
}
_G.spawn = function(f) f() end

-- hop_path ------------------------------------------------------------------
local hp = require("util.hop_path")
eq(hp.join(hp.split("\xA1\x3F\x07", 1)), "A1.3F.07", "split 1-byte")
eq(hp.join(hp.split("\xA1\xB2\x3F\x00", 2)), "A1B2.3F00", "split 2-byte")
eq(#hp.split("", 1), 0, "empty path")
eq(#hp.split(nil, 1), 0, "nil path")
eq(hp.join(hp.parse("a1.3f")), "A1.3F", "parse upper-cases")
eq(#hp.parse("A1.3F00"), 0, "mixed hash sizes rejected")
eq(#hp.parse("A1,3F"), 0, "comma rejected")
eq(#hp.parse("ZZ"), 0, "non-hex rejected")
local nodes = {
    { name = "Chat", pub_key_hex = "a1ffff", role = 1 },
    { name = "Rep", pub_key_hex = "A1eeee", role = 2 },
    { name = "Solo", pub_key_hex = "3f0000", role = 2 },
}
local names = hp.names({ "A1", "3F", "07" }, nodes)
eq(names[1], "Rep?", "repeater preferred, ambiguous marked")
eq(names[2], "Solo", "unique name")
eq(names[3], nil, "unknown hash")
eq(hp.describe({ "3F", "07" }, nodes), "3F Solo > 07 ?", "describe")
eq(hp.describe({}, nodes), "direct", "describe no hops")

-- signal_test reply codec ---------------------------------------------------
package.loaded["services.custom_packets"] = { register = function() end, send = function() end }
package.loaded["services.sharing"] = { parse = function() end, encode_sigt = function() end }
local st = require("services.signal_test")
local meta = { rssi = -97.4, snr = -5.5, hop_count = 3, path = "\xA1\x3F\x07", path_hash_size = 1 }
eq(st.reply_data("ab12", meta, false), "Rab12;-97;-55;3", "direct reply data")
eq(st.reply_data("ab12", meta, true), "Rab12;-97;-55;3;A1.3F.07", "flood reply data")
eq(st.reply_data("ab12", meta, true, 20), "Rab12;-97;-55;3;A1", "path cut to whole hops")
local d = st.parse_data("Rab12;-97;-55;3;A1.3F")
eq(d.kind, "R", "kind")
eq(d.nonce, "ab12", "nonce")
eq(d.up_rssi, -97, "up_rssi")
eq(d.up_snr, -5.5, "up_snr")
eq(d.up_hops, 3, "up_hops")
eq(hp.join(d.up_path), "A1.3F", "up_path")
d = st.parse_data("Pab12")
eq(d.kind .. d.nonce, "Pab12", "plain ping")
eq(d.up_rssi, nil, "no up fields")
eq(st.parse_data("X1"), nil, "bad kind")
eq(st.parse_data("R"), nil, "no nonce")
d = st.parse_data("Rab;-1;2;0;")
eq(#d.up_path, 0, "empty path field")

-- coverage_log --------------------------------------------------------------
local cl = require("services.coverage_log")
eq(cl.slug("home-a (attic)!"), "home-a-attic", "slug")
eq(cl.slug(""), "peer", "empty slug")
eq(cl.file_name(1766800000, "home-a"), "1766800000-home-a.csv", "file name")

local rows = {}
local s = cl.open("A1B2C3D4E5", "home-a, attic", { lazy = true, on_row = function(r) rows[#rows + 1] = r end })
eq(s.path, nil, "lazy: no file before the first probe")
fix = { valid = true, lat = 52.5, lon = 4.25, age = 500 }
s:probe("n1", "flood", cl.fix())
eq(s.path, "/sd/coverage/1766800000-home-a-attic.csv", "file created at first probe")
clock_ms = 3000
s:on_sample({ kind = "R", nonce = "n1", pub_key_hex = "a1b2c3d4e5", rssi = -90, snr = 4.25, hops = 2,
    path = { "3F", "07" }, up_rssi = -95, up_snr = -1.5, up_hops = 2, up_path = { "07", "3F" } })
s:on_sample({ kind = "R", nonce = "n1", pub_key_hex = "a1b2c3d4e5" })  -- duplicate: ignored
s:on_sample({ kind = "R", nonce = "zz", pub_key_hex = "ffff" })       -- other peer
s:probe("n2", "flood", nil)
clock_ms = 3000 + cl.TIMEOUT_MS.flood + 1
eq(s:sweep(), 1, "timeout resolves lost probe")
s:probe("n3", "direct", cl.fix())
s:close()
eq(s.stats.sent, 3, "sent")
eq(s.stats.ok, 1, "ok")
eq(s.stats.lost, 2, "lost")
eq(#rows, 3, "on_row per row")
eq(s.stats.no_fix, 1, "probe without fix counted")
eq(#s.points, 2, "points only with a position")
eq(#cl.live_points(), 2, "live points")
eq(cl.live_running(), false, "closed")

local body = files[s.path]
local lines = {}
for l in body:gmatch("[^\n]+") do lines[#lines + 1] = l end
eq(lines[1], cl.HEADER:sub(1, -2), "header row")
eq(lines[2], "1766800000,A1B2C3D4,home-a  attic,flood,1,52.500000,4.250000,500,7,-90,4.2,2,3F.07,-95,-1.5,2,07.3F,2000",
    "reply row")
eq(lines[3], "1766800000,A1B2C3D4,home-a  attic,flood,0,,,,,,,,,,,,,", "lost row without fix")
eq(#lines, 4, "row count")
eq(body:match("[^\32-\126\n]"), nil, "ASCII only")

local pts = cl.load(s.path)
eq(#pts, 2, "load: rows with position")
eq(pts[1].ok, true, "load ok")
eq(pts[1].hops, 2, "load hops")
eq(hp.join(pts[1].path), "3F.07", "load path")
eq(pts[2].ok, false, "load lost")

-- Freshness: the receiver keeps valid=true after losing the sky; the age
-- decides. Coordinates are never part of the status line.
fix = { valid = true, lat = 52.5, lon = 4.25, age = 10001 }
eq(cl.fix(), nil, "stale fix rejected")
eq(cl.gps_status().state, "stale", "stale status")
eq(cl.gps_line(), "GPS no fresh fix (last 10 s ago, 7 sats)", "stale line")
fix = { valid = true, lat = 52.5, lon = 4.25, age = 22 * 60000 }
eq(cl.gps_line(), "GPS no fresh fix (last 22 min ago, 7 sats)", "stale line minutes")
fix = { valid = true, lat = 52.5, lon = 4.25, age = -1 }
eq(cl.fix(), nil, "negative age rejected")
fix = { valid = false, age = -1 }
eq(cl.gps_status().state, "searching", "searching")
fix = { valid = true, lat = 52.5, lon = 4.25, age = 1500 }
eq(cl.gps_line(), "GPS fix 1 s old, 7 sats", "fresh line")
eq(cl.gps_line({ state = "off" }), "GPS receiver off", "off line")

-- Older walk files (first header) still load.
files["/sd/coverage/20261224-101010.csv"] =
    "time,mode,ok,lat,lon,fix_age,sats,rssi,snr,hops,up_rssi,up_snr,up_hops,rtt_ms\n" ..
    "1,direct,1,52.000000,4.000000,10,5,-80,5.0,0,-82,4.0,0,900\n"
pts = cl.load("/sd/coverage/20261224-101010.csv")
eq(#pts, 1, "legacy load")
eq(pts[1].rssi, -80, "legacy rssi")
eq(pts[1].mode, "direct", "legacy mode")
eq(cl.parse("a,b\n1,2\n"), nil, "not a coverage log")

local list = cl.list()
eq(list[1].name, "1766800000-home-a-attic.csv", "newest first")
eq(list[2].name, "20261224-101010.csv", "legacy sorts older")

if fails > 0 then
    print(fails .. " failure(s)")
    os.exit(1)
end
print("coverage_log: ok")
