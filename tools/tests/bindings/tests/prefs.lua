-- ez.storage.get_pref / set_pref / remove_pref / clear_prefs / list_prefs
-- (src/lua/bindings/prefs_bindings.cpp) against the fake NVS in
-- shims/host_nvs.h, which keeps the real store's type and key rules.
--
-- Some cases pin behaviour that is surprising but is what the device does
-- today (marked "as stored today"). Lua code depends on it; change the
-- binding and these cases together, on purpose.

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

t.test("booleans are stored as uint8 and read back as 1 or 0 (as stored today)", function()
    t.eq(st.set_pref("flag", true), true)
    t.eq(host.nvs_type("flag"), "uint8")
    t.eq(st.get_pref("flag"), 1)
    t.eq(st.set_pref("flag", false), true)
    t.eq(st.get_pref("flag"), 0)
    -- 0 is truthy in Lua: callers must compare, not test, the result.
    t.eq(st.get_pref("flag", true), 0)
end)

t.test("floats are stored as a blob and read back as an empty string (as stored today)", function()
    t.eq(st.set_pref("ratio", 1.5), true)
    t.eq(host.nvs_type("ratio"), "blob")
    t.eq(st.get_pref("ratio"), "")
    t.eq(st.get_pref("ratio", 9.9), "", "the default is not used either")
    -- A float with an integral value is still a float to Lua.
    t.eq(st.set_pref("whole", 2.0), true)
    t.eq(host.nvs_type("whole"), "blob")
end)

t.test("an empty string is stored but set_pref reports false (as stored today)", function()
    -- Preferences.putString returns the string length, and the binding
    -- treats 0 as failure.
    t.eq(st.set_pref("empty", ""), false)
    t.eq(host.nvs_type("empty"), "string")
    t.eq(st.get_pref("empty", "default"), "")
end)

t.test("nil and tables are stored as their tostring form", function()
    t.eq(st.set_pref("nothing", nil), true)
    t.eq(st.get_pref("nothing"), "nil")
    t.eq(st.set_pref("tbl", setmetatable({}, { __tostring = function() return "custom" end })), true)
    t.eq(st.get_pref("tbl"), "custom")
end)

t.test("writing another type replaces the value", function()
    st.set_pref("k", "text")
    st.set_pref("k", 5)
    t.eq(st.get_pref("k"), 5)
    st.set_pref("k", true)
    t.eq(st.get_pref("k"), 1)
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
        { "int8", -5, -5 }, { "uint8", 250, 250 }, { "int16", -30000, -30000 },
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
    t.eq(st.get_pref("blob", "default"), "", "blobs read as an empty string")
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
