-- ez.storage.json_encode / json_decode (src/lua/bindings/json_codec.cpp,
-- real ArduinoJson).

local enc, dec = ez.storage.json_encode, ez.storage.json_decode

t.test("encodes scalars", function()
    t.eq(enc("text"), '"text"')
    t.eq(enc(42), "42")
    t.eq(enc(-7), "-7")
    t.eq(enc(true), "true")
    t.eq(enc(false), "false")
    t.eq(enc(nil), "null")
    t.eq(enc(1.5), "1.5")
    t.eq(enc('quote " and \\ and \n'), '"quote \\" and \\\\ and \\n"')
end)

t.test("a sequence becomes an array, anything else an object", function()
    t.eq(enc({ 1, 2, 3 }), "[1,2,3]")
    t.eq(enc({ "a", { "b" } }), '["a",["b"]]')
    t.eq(enc({ key = "v" }), '{"key":"v"}')
    t.eq(enc({ nested = { n = 1 } }), '{"nested":{"n":1}}')
end)

t.test("decodes into the matching Lua types", function()
    t.eq(dec('{"s":"x","i":3,"f":2.5,"b":true,"n":null,"a":[1,"two",false],"o":{"k":"v"}}'),
        { s = "x", i = 3, f = 2.5, b = true, a = { 1, "two", false }, o = { k = "v" } })
    t.eq(dec("[]"), {})
    t.eq(dec("7"), 7)
    t.eq(math.type(dec("7")), "integer")
    t.eq(math.type(dec("7.5")), "float")
end)

t.test("integers beyond 32 bits decode as floats instead of wrapping", function()
    t.eq(math.type(dec("2147483647")), "integer")
    local big = dec("4294967296")
    t.eq(math.type(big), "float")
    t.ok(big > 4.29e9, "no wrap to a small or negative value")
    t.ok(dec("-4294967296") < -4.29e9)
end)

t.test("round trip of a settings-like table", function()
    local value = { name = "node", list = { 1, 2, 3 }, on = true, sub = { depth = { 2 } } }
    t.eq(dec(enc(value)), value)
end)

t.test("malformed JSON returns nil and an error name", function()
    for _, bad in ipairs({ "{", '{"a":}', "[1,", "nope", "" }) do
        local res, err = dec(bad)
        t.eq(res, nil, bad)
        t.eq(type(err), "string")
        t.ok(#err > 0)
    end
    t.raises(function() dec() end, "Expected 1 arguments")
    t.raises(function() enc() end, "Expected 1 arguments")
end)

t.test("a table that contains itself does not hang or overflow", function()
    local loop = {}
    loop.self = loop
    t.eq(type(enc(loop)), "string")
    local deep = {}
    local cur = deep
    for _ = 1, 200 do cur.next = {}; cur = cur.next end
    t.eq(type(enc(deep)), "string")
end)

t.test("functions and userdata encode as null", function()
    t.eq(enc({ f = print }), '{"f":null}')
end)
