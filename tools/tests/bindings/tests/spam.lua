-- ez.mesh.spam_* (src/lua/bindings/spam_bindings.cpp over
-- src/mesh/spam_filter.cpp). Blob bytes are written out from the format
-- comment in spam_filter.h. Filtering itself is covered by
-- tools/tests/spam_filter; these cases check the Lua surface.

local mesh = ez.mesh
local PUB = string.rep("ab", 32)

t.test("spam_config defaults: off, advert limit on, source limit off", function()
    t.eq(mesh.spam_config(), {
        mode = "off", chan = "all", malformed = true,
        advert_burst = 4, advert_refill_s = 600, src_burst = 0, src_per_min = 20,
    })
end)

t.test("spam_config changes only the given fields", function()
    local c = mesh.spam_config({ mode = "allow", chan = "first_hop", src_burst = 10, malformed = false })
    t.eq(c.mode, "allow")
    t.eq(c.chan, "first_hop")
    t.eq(c.src_burst, 10)
    t.eq(c.malformed, false)
    t.eq(c.advert_burst, 4)
    t.eq(mesh.spam_config().mode, "allow")
end)

t.test("spam_config rejects bad values and keeps the old ones", function()
    t.raises(function() mesh.spam_config({ mode = "deny" }) end, "invalid option")
    t.raises(function() mesh.spam_config({ src_per_min = 0 }) end, "src_per_min")
    t.raises(function() mesh.spam_config({ advert_burst = 256 }) end, "advert_burst")
    t.eq(mesh.spam_config().mode, "off")
    t.eq(mesh.spam_config().advert_burst, 4)
end)

t.test("spam_add / spam_list / spam_remove", function()
    t.eq(mesh.spam_add(PUB, "block"), true)
    t.eq(mesh.spam_add("C0FF", "allow", 0), true)
    t.eq(mesh.spam_list(), {
        { key = PUB, kind = "block", expires = 0 },
        { key = "c0ff", kind = "allow", expires = 0 },
    })
    t.eq(mesh.spam_add(PUB, "allow"), true, "re-adding replaces")
    t.eq(#mesh.spam_list(), 2)
    t.eq(mesh.spam_remove("c0ff"), true)
    t.eq(mesh.spam_remove("c0ff"), false)
    t.eq(mesh.spam_list(), { { key = PUB, kind = "allow", expires = 0 } })
end)

t.test("spam_add rejects bad keys and reports a full list", function()
    for _, k in ipairs({ "", "a", "abcdef01", string.rep("a", 62), "zz" }) do
        local ok, err = mesh.spam_add(k, "block")
        t.eq(ok, false, k)
        t.ok(err:find("hex"), k)
    end
    t.raises(function() mesh.spam_add("aa", "deny") end, "invalid option")
    t.raises(function() mesh.spam_add("aa", "block", -1) end, "hours")
    for i = 0, 31 do t.eq(mesh.spam_add(string.format("%02x01", i), "block"), true) end
    t.eq(select(2, mesh.spam_add("ffff", "block")), "list full")
end)

t.test("timed entries carry an expiry in unix seconds", function()
    local ok = mesh.spam_add("aa", "block", 2)
    t.eq(ok, true)  -- the host clock is set
    t.eq(mesh.spam_add("bb", "block", 1), true)
    local l = mesh.spam_list()
    t.ok(l[1].expires > 1704067200 + 7200)
    t.ok(math.abs((l[1].expires - l[2].expires) - 3600) <= 1, "2 h vs 1 h")
end)

t.test("spam_clear empties one kind", function()
    mesh.spam_add("01", "block")
    mesh.spam_add("02", "allow")
    mesh.spam_clear("block")
    t.eq(mesh.spam_list(), { { key = "02", kind = "allow", expires = 0 } })
end)

t.test("spam_stats counts and trusted set", function()
    local s = mesh.spam_stats()
    t.eq(s.checked, 0)
    t.eq(s.dropped, 0)
    t.eq(s.blocked, 0)
    t.eq(s.not_allowed, 0)
    t.eq(s.advert_rate, 0)
    t.eq(s.trusted, 0)
    t.eq(mesh.spam_set_trusted({ PUB, "abcd", "01", "x", 5 }), 2)
    mesh.spam_add("02", "allow")
    s = mesh.spam_stats(true)
    t.eq(s.trusted, 2)
    t.eq(s.allowed, 1)
    t.eq(s.blocked_entries, 0)
    t.eq(mesh.spam_set_trusted({}), 0)
end)

t.test("spam_export writes the documented blob", function()
    mesh.spam_config({ mode = "block", advert_refill_s = 0x0102, src_burst = 7 })
    mesh.spam_add("a1b2", "block")
    t.eq(t.hex(mesh.spam_export()),
        "534601" .. "01" .. "00" .. "01" .. "04" .. "0201" .. "07" .. "14" .. "01"
        .. "02" .. "00000000" .. "a1b2")
end)

t.test("spam_import round trip and refusal of damaged blobs", function()
    local blob = t.unhex("534601" .. "02" .. "02" .. "00" .. "03" .. "3c00" .. "00" .. "0a" .. "01"
        .. "a0" .. "00000000" .. PUB)
    t.eq(mesh.spam_import(blob), true)
    t.eq(mesh.spam_config().mode, "allow")
    t.eq(mesh.spam_config().chan, "first_hop")
    t.eq(mesh.spam_config().advert_refill_s, 60)
    t.eq(mesh.spam_list(), { { key = PUB, kind = "allow", expires = 0 } })
    t.eq(mesh.spam_export(), blob)
    t.eq(mesh.spam_import(blob:sub(1, -2)), false)
    t.eq(mesh.spam_import("SF\2" .. blob:sub(4)), false)
    t.eq(mesh.spam_import(""), false)
    t.eq(mesh.spam_config().mode, "allow", "unchanged after refusal")
end)

t.test("spam channel rules: add, match, remove, persist as blob v2", function()
    t.eq(mesh.spam_rules("name"), {})
    t.eq(mesh.spam_rule_add("name", "Robin#"), true)
    t.eq(mesh.spam_rule_add("name", "ROBIN#"), true)
    t.eq(mesh.spam_rules("name"), { "ROBIN#" })
    local ok, err = mesh.spam_rule_add("name", " bad")
    t.eq(ok, false)
    t.eq(err, "invalid rule")
    t.eq(mesh.spam_rule_add("text", "buy*now"), true)
    t.eq(mesh.spam_rule_add("text", "x"), false)
    t.raises(function() mesh.spam_rules("other") end, "invalid option")
    t.eq({ mesh.spam_chan_match("Robin629  ", "hello") }, { "ROBIN#", "name" })
    t.eq({ mesh.spam_chan_match("Robin", "BUY it n\195\179w") }, { "buy*now", "text" })
    t.eq(mesh.spam_chan_match("Robin", "hello"), nil)
    t.eq(mesh.spam_chan_match(nil, nil), nil)
    local blob = mesh.spam_export()
    t.eq(blob:byte(3), 2)
    t.eq(t.hex(blob:sub(-17)), "01" .. "06" .. t.hex("ROBIN#") .. "01" .. "07" .. t.hex("buy*now"))
    t.eq(mesh.spam_rule_remove("name", "robin#"), true)
    t.eq(mesh.spam_rule_remove("name", "robin#"), false)
    t.eq(mesh.spam_rule_remove("text", "BUY*NOW"), true)
    t.eq(mesh.spam_export():byte(3), 1)
    t.eq(mesh.spam_import(blob), true)
    t.eq(mesh.spam_rules("name"), { "ROBIN#" })
    t.eq(mesh.spam_rules("text"), { "buy*now" })
    mesh.spam_rule_remove("name", "Robin#")
    mesh.spam_rule_remove("text", "buy*now")
end)

t.test("spam_set_chan_keys keeps well-formed entries only", function()
    t.eq(mesh.spam_set_chan_keys({ { hash = 0x11, key = string.rep("k", 16) },
        { hash = 1, key = "short" }, "junk" }), 1)
    t.eq(mesh.spam_set_chan_keys({}), 0)
end)

t.test("spam_stats reports name drops", function()
    t.eq(mesh.spam_stats().name, 0)
end)
