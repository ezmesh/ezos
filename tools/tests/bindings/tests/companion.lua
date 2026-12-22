-- ez.companion frame encoders (src/lua/bindings/companion_bindings.cpp over
-- src/mesh/companion_proto.cpp). Expected frames are assembled here from
-- the MeshCore companion wire layout, field by field.

local comp = ez.companion
local code = comp.code
local hex = t.hex

local function u32(v) return string.pack("<I4", v & 0xFFFFFFFF) end
local function padded(s, width) return s .. string.rep("\0", width - #s) end
local PUB = string.rep("\xAB", 32)

t.test("protocol codes", function()
    t.eq(code.APP_START, 1)
    t.eq(code.SEND_TXT_MSG, 2)
    t.eq(code.GET_CONTACTS, 4)
    t.eq(code.DEVICE_QUERY, 22)
    t.eq(code.SET_CHANNEL, 32)
    t.eq(code.RESP_OK, 0)
    t.eq(code.RESP_ERR, 1)
    t.eq(code.RESP_CONTACT, 3)
    t.eq(code.RESP_END_OF_CONTACTS, 4)
    t.eq(code.RESP_CURR_TIME, 9)
    t.eq(code.PUSH_ADVERT, 0x80)
    t.eq(code.PUSH_SEND_CONFIRMED, 0x82)
    t.eq(code.PUSH_MSG_WAITING, 0x83)
    t.eq(code.ERR_NOT_FOUND, 2)
    t.eq(code.ERR_ILLEGAL_ARG, 6)
    t.eq(code.MAX_FRAME, 172)
    t.eq(code.MAX_TEXT, 160)
end)

t.test("ok, err, u32 and pub frames", function()
    t.eq(hex(comp.ok()), "00")
    t.eq(hex(comp.err(code.ERR_NOT_FOUND)), "0102")
    t.eq(hex(comp.u32(code.RESP_CURR_TIME, 0x65432100)), "09" .. "00214365")
    t.eq(comp.pub(code.PUSH_ADVERT, PUB), "\x80" .. PUB)
    t.eq(comp.pub(code.PUSH_ADVERT, "short"), "\x80" .. padded("short", 32), "a short key is zero padded")
    t.eq(comp.pub(code.PUSH_ADVERT, PUB .. "extra"), "\x80" .. PUB, "a long key is cut to 32 bytes")
end)

t.test("sent and send_confirmed frames", function()
    t.eq(hex(comp.sent(true, 0xAABBCCDD, 5000)), "06" .. "01" .. "ddccbbaa" .. "88130000")
    t.eq(hex(comp.sent(false, 1, 2)), "06" .. "00" .. "01000000" .. "02000000")
    t.eq(hex(comp.send_confirmed(0x01020304, 250)), "82" .. "04030201" .. "fa000000")
end)

t.test("batt frame: millivolts then used and total kB", function()
    t.eq(hex(comp.batt(4123, 100, 2000)), "0c" .. "1b10" .. "64000000" .. "d0070000")
    t.eq(hex(comp.batt(3700)), "0c" .. "740e" .. "00000000" .. "00000000", "storage is optional")
end)

t.test("channel_info frame: index, 32-byte name, 16-byte secret", function()
    local secret = string.rep("\x5A", 16)
    t.eq(comp.channel_info(2, "Public", secret), "\18\2" .. padded("Public", 32) .. secret)
    t.eq(#comp.channel_info(0), 50)
    t.eq(comp.channel_info(0), "\18\0" .. string.rep("\0", 48), "name and secret default to zeros")
    t.eq(comp.channel_info(1, "n", "abc"), "\18\1" .. padded("n", 32) .. padded("abc", 16))
    t.eq(comp.channel_info(1, string.rep("N", 40), string.rep("S", 20)),
        "\18\1" .. string.rep("N", 32) .. string.rep("S", 16), "long fields are cut")
end)

t.test("contact frame", function()
    local frame = comp.contact({
        pub = PUB, type = 2, flags = 1, out_path_len = 2, out_path = "\x11\x22",
        name = "Alice", last_advert = 1000, lat_e6 = 52370216, lon_e6 = -4895168, last_mod = 2000,
    })
    t.eq(frame, "\3" .. PUB .. "\2\1\2" .. padded("\x11\x22", 64) .. padded("Alice", 32)
        .. u32(1000) .. u32(52370216) .. u32(-4895168) .. u32(2000))
    t.eq(#frame, 148)
end)

t.test("contact frame defaults", function()
    -- Chat node, no flags, path unknown (flood), last_mod follows last_advert.
    local frame = comp.contact({ pub = PUB, name = "Bob", last_advert = 77 })
    t.eq(frame, "\3" .. PUB .. "\1\0\255" .. string.rep("\0", 64) .. padded("Bob", 32)
        .. u32(77) .. u32(0) .. u32(0) .. u32(77))
    t.eq(comp.contact({ code = code.PUSH_ADVERT, pub = PUB }):byte(1), 0x80, "code overrides the frame type")
    t.eq(comp.contact({}):sub(2, 33), string.rep("\0", 32), "a missing key is zeros")
    t.raises(function() comp.contact() end, "table expected")
end)

t.test("contact name is cut to 31 bytes and keeps its terminator", function()
    local frame = comp.contact({ pub = PUB, name = string.rep("n", 50) })
    t.eq(frame:sub(101, 132), string.rep("n", 31) .. "\0")
end)

t.test("self_info frame", function()
    local frame = comp.self_info({
        adv_type = 2, tx_power = 17, max_tx_power = 22, pub = PUB, lat_e6 = 1, lon_e6 = -1,
        freq_khz = 869618, bw_hz = 62500, sf = 8, cr = 8, name = "ezOS node",
    })
    t.eq(frame, "\5\2\17\22" .. PUB .. u32(1) .. u32(-1) .. "\0\0\0\0"
        .. u32(869618) .. u32(62500) .. "\8\8" .. "ezOS node")
end)

t.test("self_info defaults and name limit", function()
    local frame = comp.self_info({})
    t.eq(frame, "\5\1\22\22" .. string.rep("\0", 32) .. u32(0) .. u32(0) .. "\0\0\0\0" .. u32(0) .. u32(0) .. "\0\0")
    t.eq(#frame, 58)
    t.eq(comp.self_info({ name = string.rep("x", 60) }):sub(59), string.rep("x", 32), "name is cut to 32 bytes")
end)

t.test("device_info frame", function()
    local frame = comp.device_info({
        max_contacts = 64, max_channels = 8, ble_pin = 123456, build_date = "22 Dec 2026",
        model = "T-Deck Plus", version = "1.2.3", ["repeat"] = 1, path_hash_mode = 2,
    })
    -- [code 13][firmware ver code 10][contacts / 2][channels][pin:4]
    -- [date:12][model:40][version:20][repeat][path hash mode]
    t.eq(frame, "\13\10\32\8" .. u32(123456) .. padded("22 Dec 2026", 12) .. padded("T-Deck Plus", 40)
        .. padded("1.2.3", 20) .. "\1\2")
    t.eq(#frame, 82)
end)

t.test("device_info defaults and field limits", function()
    t.eq(comp.device_info({}), "\13\10\32\8" .. string.rep("\0", 4 + 12 + 40 + 20) .. "\0\0")
    local frame = comp.device_info({ build_date = string.rep("d", 30), model = string.rep("m", 60),
                                     version = string.rep("v", 40) })
    t.eq(frame:sub(9, 20), string.rep("d", 11) .. "\0")
    t.eq(frame:sub(21, 60), string.rep("m", 39) .. "\0")
    t.eq(frame:sub(61, 80), string.rep("v", 19) .. "\0")
end)

t.test("contact_msg frame", function()
    local frame = comp.contact_msg({ snr = -12, pub = "\1\2\3\4\5\6\7\8", path_len = 3, txt_type = 0,
                                     ts = 1700000000, text = "hi there" })
    -- [code 16][snr in quarter dB, signed][0][0][pub prefix:6][path_len][txt_type][ts:4][text]
    t.eq(frame, "\16\244\0\0" .. "\1\2\3\4\5\6" .. "\3\0" .. u32(1700000000) .. "hi there")
end)

t.test("channel_msg frame", function()
    local frame = comp.channel_msg({ snr = 20, channel = 4, path_len = 0, ts = 9, text = "all: hi" })
    -- [code 17][snr][0][0][channel][path_len][txt_type][ts:4][text]
    t.eq(frame, "\17\20\0\0" .. "\4" .. "\0\0" .. u32(9) .. "all: hi")
end)

t.test("message frame defaults: direct path unknown, plain text, empty text", function()
    t.eq(comp.contact_msg({}), "\16\0\0\0" .. string.rep("\0", 6) .. "\255\0" .. u32(0))
    t.eq(comp.channel_msg({}), "\17\0\0\0" .. "\0" .. "\255\0" .. u32(0))
end)

t.test("message text is cut so the frame never exceeds MAX_FRAME", function()
    local long = string.rep("t", 400)
    local dm = comp.contact_msg({ text = long })
    t.eq(#dm, 172)
    t.eq(dm:sub(17), string.rep("t", 172 - 16))
    local ch = comp.channel_msg({ text = long })
    t.eq(#ch, 172)
    t.eq(ch:sub(12), string.rep("t", 172 - 11))
end)

t.test("message text may contain NUL bytes", function()
    t.eq(comp.channel_msg({ text = "a\0b" }):sub(12), "a\0b")
end)
