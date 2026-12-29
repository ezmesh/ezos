-- ez.mesh.req_pack / req_unpack / resp_pack / resp_unpack / caps_pack /
-- caps_unpack (src/lua/bindings/mesh_codec_bindings.cpp over
-- src/mesh/datagram.cpp). Expected bytes are written out from the wire
-- format in src/mesh/datagram.h, not produced by the code under test.

local mesh = ez.mesh
local REQ, FEAT = mesh.EZ_REQ, mesh.EZ_FEAT

t.test("request type and feature constants", function()
    t.eq(REQ, { CUSTOM = 0xE0, CAPS = 0xE1, ADMIN = 0xE2, META = 0xE3 })
    t.eq(FEAT, { CUSTOM = 1, META = 2, ADMIN = 4, HOME_NODE = 8 })
end)

t.test("req_pack writes [tag:4 LE][type][len][data]", function()
    t.eq(t.hex(mesh.req_pack(0x11223344, REQ.CUSTOM, "abc")), "44332211" .. "e0" .. "03" .. "616263")
    t.eq(t.hex(mesh.req_pack(1, REQ.CAPS)), "01000000" .. "e1" .. "00", "data is optional")
    t.eq(t.hex(mesh.req_pack(0, 0xEF, "\0\255")), "00000000" .. "ef" .. "02" .. "00ff")
end)

t.test("req_unpack reverses req_pack", function()
    for _, c in ipairs({ { 0x11223344, REQ.CUSTOM, "abc" }, { 0, REQ.META, "" }, { -1, 0xEF, "\0bin\0" } }) do
        t.eq(mesh.req_unpack(mesh.req_pack(c[1], c[2], c[3])),
            { tag = c[1], type = c[2], data = c[3], multi = false, mask = 0 })
    end
end)

t.test("req_unpack accepts AES zero padding and ignores it", function()
    local padded = mesh.req_pack(5, REQ.ADMIN, "xy") .. string.rep("\0", 8)
    t.eq(#padded, 16)
    t.eq(mesh.req_unpack(padded), { tag = 5, type = REQ.ADMIN, data = "xy", multi = false, mask = 0 })
end)

t.test("req_pack accepts only the ezOS type range 0xE0..0xEF", function()
    for _, ty in ipairs({ 0x00, 0x09, 0xDF, 0xF0, 0xFF, -1, 256, 0x1E0 }) do
        t.eq(mesh.req_pack(1, ty, "x"), nil, string.format("type 0x%X", ty))
    end
    for ty = 0xE0, 0xEF do
        t.eq(#mesh.req_pack(1, ty, "x"), 7)
    end
end)

t.test("req_pack data limit is 170 bytes", function()
    t.eq(#mesh.req_pack(1, REQ.CUSTOM, string.rep("d", 170)), 176)
    t.eq(mesh.req_pack(1, REQ.CUSTOM, string.rep("d", 171)), nil)
end)

t.test("req_unpack rejects what is not an ezOS request", function()
    t.eq(mesh.req_unpack(""), nil)
    t.eq(mesh.req_unpack("\1\0\0\0\224"), nil, "shorter than the header")
    t.eq(mesh.req_unpack(t.unhex("01000000" .. "02" .. "00")), nil, "upstream request type")
    t.eq(mesh.req_unpack(t.unhex("01000000" .. "f0" .. "00")), nil, "type above the range")
    t.eq(mesh.req_unpack(t.unhex("01000000" .. "e0" .. "05" .. "6162")), nil, "length past the buffer")
    t.raises(function() mesh.req_unpack() end, "string expected")
end)

t.test("resp_pack writes [tag:4 LE][len][data] and resp_unpack reverses it", function()
    t.eq(t.hex(mesh.resp_pack(0x01020304, "ok")), "04030201" .. "02" .. "6f6b")
    t.eq(t.hex(mesh.resp_pack(7)), "07000000" .. "00")
    t.eq(mesh.resp_unpack(mesh.resp_pack(0x01020304, "ok")), { tag = 0x01020304, data = "ok" })
    t.eq(mesh.resp_unpack(mesh.resp_pack(-2, "") .. string.rep("\0", 11)), { tag = -2, data = "" })
end)

t.test("resp data limit is 171 bytes", function()
    local full = mesh.resp_pack(1, string.rep("r", 171))
    t.eq(#full, 176)
    t.eq(#mesh.resp_unpack(full).data, 171)
    t.eq(mesh.resp_pack(1, string.rep("r", 172)), nil)
end)

t.test("resp_unpack rejects short and overlong records", function()
    t.eq(mesh.resp_unpack("\1\0\0\0"), nil)
    t.eq(mesh.resp_unpack(t.unhex("01000000" .. "03" .. "6162")), nil, "length past the buffer")
    t.eq(mesh.resp_unpack(t.unhex("01000000" .. "ff") .. string.rep("x", 255)), nil, "length above 171")
end)

t.test("caps_pack writes [proto=1][features:4 LE][len][version]", function()
    t.eq(t.hex(mesh.caps_pack(FEAT.CUSTOM | FEAT.META, "1.2.3")), "01" .. "03000000" .. "05" .. "312e322e33")
    t.eq(t.hex(mesh.caps_pack(0)), "01" .. "00000000" .. "00")
end)

t.test("caps_unpack reverses caps_pack", function()
    local rec = mesh.caps_pack(FEAT.ADMIN | FEAT.HOME_NODE, "0.9.1-test")
    t.eq(mesh.caps_unpack(rec), { proto = 1, features = 12, version = "0.9.1-test" })
    t.eq(mesh.caps_unpack(rec .. "\0\0\0"), { proto = 1, features = 12, version = "0.9.1-test" })
end)

t.test("caps version is cut to 32 characters and must be printable ASCII", function()
    local long = string.rep("v", 40)
    t.eq(mesh.caps_unpack(mesh.caps_pack(1, long)).version, string.rep("v", 32))
    t.eq(mesh.caps_pack(1, "bad\1"), nil)
    t.eq(mesh.caps_pack(1, "caf\195\169"), nil)
end)

t.test("caps_unpack sanitises the version and rejects malformed records", function()
    -- A peer's record reaches draw_text, so unprintable bytes become '?'.
    t.eq(mesh.caps_unpack(t.unhex("01" .. "01000000" .. "03" .. "41ff0a")).version, "A??")
    t.eq(mesh.caps_unpack(t.unhex("02" .. "ffffffff" .. "00")), { proto = 2, features = -1, version = "" })
    t.eq(mesh.caps_unpack(""), nil)
    t.eq(mesh.caps_unpack(t.unhex("00" .. "01000000" .. "00")), nil, "proto 0")
    t.eq(mesh.caps_unpack(t.unhex("01" .. "01000000" .. "05" .. "4142")), nil, "length past the buffer")
    t.eq(mesh.caps_unpack(t.unhex("01" .. "01000000" .. "21") .. string.rep("A", 33)), nil, "version above 32")
end)

t.test("req_pack multi-part trailer: [ext:1][mask:2 LE]", function()
    t.eq(t.hex(mesh.req_pack(1, REQ.ADMIN, "ab", true)), "01000000" .. "e2" .. "02" .. "6162" .. "01")
    t.eq(t.hex(mesh.req_pack(1, REQ.ADMIN, "ab", true, 0x0105)),
        "01000000" .. "e2" .. "02" .. "6162" .. "03" .. "0501")
    local padded = mesh.req_pack(7, REQ.ADMIN, "x", true, 6) .. string.rep("\0", 5)
    t.eq(mesh.req_unpack(padded), { tag = 7, type = REQ.ADMIN, data = "x", multi = true, mask = 6 })
    t.eq(mesh.req_unpack(mesh.req_pack(7, REQ.ADMIN, "x", true)).mask, 0, "no mask = every part")
    -- No room after 170 data bytes: sent without the trailer.
    t.eq(#mesh.req_pack(1, REQ.ADMIN, string.rep("d", 170), true), 176)
    t.eq(mesh.req_unpack(mesh.req_pack(1, REQ.ADMIN, string.rep("d", 170), true)).multi, false)
    t.eq(mesh.req_pack(1, REQ.ADMIN, "x", true, 0x10000), nil, "mask above 16 bits")
end)

t.test("resp_part_pack splits a reply into 168-byte parts", function()
    local reply = string.rep("a", 168) .. string.rep("b", 168) .. "c"
    local p0, total = mesh.resp_part_pack(9, reply, 0)
    t.eq(total, 3)
    t.eq(t.hex(p0:sub(1, 5)), "09000000" .. "a8")
    t.eq(t.hex(p0:sub(-3)), "010003")
    local p2 = mesh.resp_part_pack(9, reply, 2)
    t.eq(t.hex(p2), "09000000" .. "01" .. "63" .. "010203")
    t.eq(mesh.resp_unpack(p2 .. string.rep("\0", 7)), { tag = 9, data = "c", part = 2, total = 3 })
    t.eq(mesh.resp_unpack(p0).data, string.rep("a", 168))
    t.eq(mesh.resp_part_pack(9, reply, 3), nil, "past the last part")
    t.eq(mesh.resp_part_pack(9, reply, -1), nil)
    t.eq(mesh.resp_part_pack(9, string.rep("z", 16 * 168 + 1), 0), nil, "more than 16 parts")
    local one, n = mesh.resp_part_pack(1, "", 0)
    t.eq(n, 1); t.eq(t.hex(one), "01000000" .. "00" .. "010001")
end)

t.test("resp_unpack ignores a malformed part trailer", function()
    t.eq(mesh.resp_unpack(t.unhex("01000000" .. "01" .. "41" .. "01" .. "02" .. "02")), { tag = 1, data = "A" })
    t.eq(mesh.resp_unpack(t.unhex("01000000" .. "01" .. "41" .. "01" .. "00" .. "00")), { tag = 1, data = "A" })
    t.eq(mesh.resp_unpack(t.unhex("01000000" .. "01" .. "41" .. "01" .. "00" .. "11")), { tag = 1, data = "A" })
end)
