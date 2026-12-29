-- ez.storage.get_pref / set_pref / remove_pref / clear_prefs / list_prefs
-- (src/lua/bindings/prefs_bindings.cpp) against the fake NVS in
-- shims/host_nvs.h, which keeps the real store's type and key rules.
--
-- Values read back with the Lua type they were stored with. The NVS type
-- decides: uint8 is a boolean, a 4-byte blob is a float. Entries written by
-- older firmware use the same NVS types, so they read the same way.

local st = ez.storage

t.test("a missing key returns the default, or nil without one", function()
    t.eq(st.get_pref("nope"), nil)
    t.eq(st.get_pref("nope", "fallback"), "fallback")
    t.eq(st.get_pref("nope", 7), 7)
    t.eq(st.get_pref("nope", false), false)
    local tbl = {}
    t.ok(rawequal(st.get_pref("nope", tbl), tbl), "the default is returned as is")
end)

t.test("a stored value wins over the default", function()
    t.eq(st.set_pref("theme", "light"), true)
    t.eq(st.get_pref("theme", "dark"), "light")
end)

t.test("strings round trip and stay strings", function()
    for _, s in ipairs({ "hello", "1", "0", "true", "3.5", " spaced ", "a|b;c%d" }) do
        t.eq(st.set_pref("s", s), true)
        t.eq(st.get_pref("s"), s)
    end
    t.eq(host.nvs_type("s"), "string")
end)

t.test("integers round trip as integers over the whole 32-bit range", function()
    for _, n in ipairs({ 0, 1, -1, 200, 65536, math.maxinteger, math.mininteger }) do
        t.eq(st.set_pref("n", n), true)
        t.eq(st.get_pref("n"), n)
    end
    t.eq(host.nvs_type("n"), "int32")
end)

t.test("booleans are stored as uint8 and read back as booleans", function()
    t.eq(st.set_pref("flag", true), true)
    t.eq(host.nvs_type("flag"), "uint8")
    t.eq(st.get_pref("flag"), true)
    t.eq(st.set_pref("flag", false), true)
    t.eq(st.get_pref("flag"), false)
    t.eq(st.get_pref("flag", true), false, "a stored false wins over the default")
end)

t.test("a uint8 written by older firmware reads as a boolean", function()
    host.nvs_seed("old_on", "uint8", 1)
    t.eq(st.get_pref("old_on"), true)
    host.nvs_seed("old_off", "uint8", 0)
    t.eq(st.get_pref("old_off"), false)
end)

t.test("an int8 0/1 seeded by the flasher stays an integer", function()
    host.nvs_seed("touch_off", "int8", 1)
    t.eq(st.get_pref("touch_off"), 1)
end)

t.test("floats are stored as a 4-byte blob and read back as floats", function()
    t.eq(st.set_pref("ratio", 1.5), true)
    t.eq(host.nvs_type("ratio"), "blob")
    t.eq(st.get_pref("ratio"), 1.5)
    t.eq(math.type(st.get_pref("ratio")), "float")
    t.eq(st.get_pref("ratio", 9.9), 1.5, "the stored value wins over the default")
    t.eq(st.set_pref("neg", -0.25), true)
    t.eq(st.get_pref("neg"), -0.25)
    -- A float with an integral value is still a float to Lua.
    t.eq(st.set_pref("whole", 2.0), true)
    t.eq(host.nvs_type("whole"), "blob")
    t.eq(math.type(st.get_pref("whole")), "float")
end)

t.test("a float written by older firmware reads back", function()
    host.nvs_seed("oldf", "blob", string.pack("<f", 0.5))
    t.eq(st.get_pref("oldf"), 0.5)
end)

t.test("an empty string is stored and set_pref reports true", function()
    t.eq(st.set_pref("empty", ""), true)
    t.eq(host.nvs_type("empty"), "string")
    t.eq(st.get_pref("empty", "default"), "")
end)

t.test("an empty string reports false when NVS refuses the write", function()
    st.set_pref("e", "old")
    host.nvs_fail_writes(true)
    t.eq(st.set_pref("e", ""), false)
    host.nvs_fail_writes(false)
    t.eq(st.get_pref("e"), "old")
end)

t.test("nil deletes the key", function()
    st.set_pref("gone", "value")
    t.eq(st.set_pref("gone", nil), true)
    t.eq(st.get_pref("gone"), nil)
    t.eq(st.get_pref("gone", "dflt"), "dflt")
    t.eq(st.set_pref("never", nil), true, "deleting an absent key succeeds")
end)

t.test("tables are stored as their tostring form", function()
    t.eq(st.set_pref("tbl", setmetatable({}, { __tostring = function() return "custom" end })), true)
    t.eq(st.get_pref("tbl"), "custom")
end)

t.test("writing another type replaces the value", function()
    st.set_pref("k", "text")
    st.set_pref("k", 5)
    t.eq(st.get_pref("k"), 5)
    st.set_pref("k", true)
    t.eq(st.get_pref("k"), true)
    st.set_pref("k", "back")
    t.eq(st.get_pref("k"), "back")
    t.eq(#st.list_prefs(), 1)
end)

t.test("a 15-character key works, a 16-character key is refused", function()
    local k15 = "abcdefghijklmno"
    local k16 = "abcdefghijklmnop"
    t.eq(st.set_pref(k15, "fits"), true)
    t.eq(st.get_pref(k15), "fits")
    host.logs()
    t.eq(st.set_pref(k16, "too long"), false)
    t.ok(table.concat(host.logs(), ""):find("key too long for NVS", 1, true), "the refusal is logged")
    t.eq(st.get_pref(k16, "default"), "default")
    t.eq(#st.list_prefs(), 1, "nothing was stored under a cut-off key")
    t.eq(st.get_pref(k15), "fits", "the 15-character prefix is untouched")
    t.eq(st.remove_pref(k16), false)
end)

t.test("remove_pref deletes one key", function()
    st.set_pref("a", 1)
    st.set_pref("b", 2)
    t.eq(st.remove_pref("a"), true)
    t.eq(st.get_pref("a", "gone"), "gone")
    t.eq(st.get_pref("b"), 2)
    t.eq(st.remove_pref("a"), false, "already removed")
    t.raises(function() st.remove_pref() end, "Expected 1 arguments")
end)

t.test("clear_prefs deletes everything", function()
    st.set_pref("a", 1)
    st.set_pref("b", "x")
    t.eq(st.clear_prefs(), true)
    t.eq(st.list_prefs(), {})
    t.eq(st.get_pref("a"), nil)
end)

t.test("list_prefs reports every key with its stored type", function()
    t.eq(st.list_prefs(), {})
    st.set_pref("str", "x")
    st.set_pref("int", 1)
    st.set_pref("bool", true)
    st.set_pref("float", 0.5)
    local by_key = {}
    for _, e in ipairs(st.list_prefs()) do by_key[e.key] = e.type end
    t.eq(by_key, { str = "string", int = "int32", bool = "uint8", float = "blob" })
end)

t.test("values written by firmware code with other integer widths are readable", function()
    -- C++ code and older firmware store prefs with every NVS integer type.
    local cases = {
        { "int8", -5, -5 }, { "uint8", 250, true }, { "int16", -30000, -30000 },
        { "uint16", 60000, 60000 }, { "int32", -123456, -123456 },
        { "uint32", 123456, 123456 }, { "int64", -7, -7 }, { "uint64", 99, 99 },
    }
    for _, c in ipairs(cases) do
        t.eq(host.nvs_seed("w", c[1], c[2]), true)
        t.eq(st.get_pref("w"), c[3], c[1])
        t.eq(st.list_prefs()[1].type, c[1])
    end
    -- Lua integers are 32-bit signed on the device: wider values wrap.
    host.nvs_seed("w", "uint32", 4000000000)  -- 0xEE6B2800
    t.eq(st.get_pref("w"), -294967296)
    host.nvs_seed("blob", "blob", "\1\2\3")
    t.eq(st.get_pref("blob", "default"), "", "blobs that are not a float read as an empty string")
end)

t.test("set_pref reports false when NVS refuses the write", function()
    st.set_pref("kept", "old")
    host.nvs_fail_writes(true)
    t.eq(st.set_pref("kept", "new"), false)
    t.eq(st.set_pref("num", 1), false)
    t.eq(st.set_pref("flag", true), false)
    host.nvs_fail_writes(false)
    t.eq(st.get_pref("kept"), "old")
    t.eq(st.get_pref("num"), nil)
end)

t.test("a string longer than NVS allows is refused", function()
    t.eq(st.set_pref("big", string.rep("x", 3999)), true)
    t.eq(#st.get_pref("big"), 3999)
    t.eq(st.set_pref("big", string.rep("y", 4000)), false)
    t.eq(st.get_pref("big"):sub(1, 1), "x", "the old value is kept")
end)

t.test("argument checks", function()
    t.raises(function() st.get_pref() end, "Expected 1-2 arguments")
    t.raises(function() st.get_pref("a", 1, 2) end, "Expected 1-2 arguments")
    t.raises(function() st.get_pref({}) end, "string expected")
    t.raises(function() st.set_pref("only key") end, "Expected 2 arguments")
    t.raises(function() st.set_pref({}, 1) end, "string expected")
end)

t.test("pref_writes moves on every write call and not on reads", function()
    local n = st.pref_writes()
    st.get_pref("theme"); st.get_pref("nope", 1); st.list_prefs()
    t.eq(st.pref_writes(), n, "reads leave it alone")
    st.set_pref("pw", "a")
    t.ok(st.pref_writes() ~= n, "set_pref")
    n = st.pref_writes()
    st.set_pref("pw", nil)
    t.ok(st.pref_writes() ~= n, "set_pref(nil)")
    n = st.pref_writes()
    st.remove_pref("pw")
    t.ok(st.pref_writes() ~= n, "remove_pref, also for an absent key")
end)
