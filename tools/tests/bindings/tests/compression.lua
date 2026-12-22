-- ez.compression.inflate (src/lua/bindings/compression_bindings.cpp).
-- The streams were produced with Python's zlib at level 9.

local inflate = ez.compression.inflate
local PLAIN = string.rep("hello hello hello hello ezOS", 4)
local ZLIB = t.unhex("78dacb48cdc9c957c8c02053abfc83336820070025db2945")
local RAW = t.unhex("cb48cdc9c957c8c02053abfc833368200700")

t.test("inflates a zlib stream", function()
    t.eq(#PLAIN, 112)
    t.eq(inflate(ZLIB, 112), PLAIN)
    t.eq(inflate(ZLIB, 112, false), PLAIN)
end)

t.test("inflates a raw deflate stream when raw is true", function()
    t.eq(inflate(RAW, 112, true), PLAIN)
end)

t.test("out_size may be larger than the data, never smaller", function()
    t.eq(inflate(ZLIB, 4096), PLAIN)
    local res, err = inflate(ZLIB, 111)
    t.eq(res, nil)
    t.ok(err:find("inflate failed", 1, true), err)
end)

t.test("the wrong container, damage and truncation are reported", function()
    for what, data in pairs({
        ["raw stream read as zlib"] = RAW,
        ["truncated"] = ZLIB:sub(1, 10),
        ["bad checksum"] = ZLIB:sub(1, -2) .. "\0",
        ["empty"] = "",
        ["not deflate"] = "plain text, not compressed",
    }) do
        local res, err = inflate(data, 112)
        t.eq(res, nil, what)
        t.ok(err:find("inflate failed", 1, true), what .. ": " .. tostring(err))
    end
    t.eq(inflate(ZLIB, 112, true), nil, "zlib stream read as raw")
end)

t.test("out_size is limited to 1 MiB", function()
    t.eq({ inflate(ZLIB, 0) }, { nil, "invalid out_size 0" })
    t.eq({ inflate(ZLIB, -5) }, { nil, "invalid out_size -5" })
    t.eq({ inflate(ZLIB, 1024 * 1024 + 1) }, { nil, "invalid out_size 1048577" })
    t.eq(inflate(ZLIB, 1024 * 1024), PLAIN)
    t.raises(function() inflate(ZLIB) end, "requires at least 2 arguments")
    t.raises(function() inflate(ZLIB, "big") end, "number expected")
end)
