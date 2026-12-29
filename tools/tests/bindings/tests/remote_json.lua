-- JSON rendering of remote-control LUA_EXEC results
-- (src/remote/lua_result_json.cpp), through host.remote_json(cap, ...).
-- The buffer is exactly `cap` bytes, so the ASan build fails on any write
-- past it; the cases below also check the output stays valid JSON.

local rj = host.remote_json

local function valid(s)
    local ok = pcall(ez.storage.json_decode, s)
    return ok and ez.storage.json_decode(s) ~= nil or s == "null"
end

t.test("scalars and strings", function()
    t.eq(rj(64, nil), "null")
    t.eq(rj(64, true), "true")
    t.eq(rj(64, 42), "42")
    t.eq(rj(64, "a\"b\n\1"), '"a\\"b\\n\\u0001"')
    t.eq(rj(64, 1, "x"), '[1,"x"]')
end)

t.test("arrays and objects", function()
    t.eq(rj(64, { 1, 2, 3 }), "[1,2,3]")
    t.eq(rj(64, { a = 1 }), '{"a":1}')
    t.eq(rj(64, { [5] = true }), '{"5":true}')
end)

t.test("deep nesting is capped", function()
    local v = {}
    local cur = v
    for _ = 1, 20 do cur[1] = {}; cur = cur[1] end
    local out = rj(4096, v)
    t.ok(out:find("<nested>", 1, true), out)
    local self = {}; self.me = self
    t.ok(valid(rj(4096, self)))
end)

t.test("output never exceeds cap and stays valid JSON", function()
    local wide = {}
    for i = 1, 200 do wide["key" .. i] = string.rep("v", i) end
    local arr = {}
    for i = 1, 300 do arr[i] = { i, "s" .. i, { x = i } } end
    local nest = {}
    local cur = nest
    for i = 1, 8 do cur.k = { string.rep("z", 50), i }; cur = cur.k end
    local long = string.rep("\1\"", 3000)
    for _, v in ipairs({ wide, arr, nest, long }) do
        for cap = 0, 160 do
            local out = rj(cap, v)
            t.ok(#out <= cap, "cap " .. cap)
            if #out > 0 then t.ok(valid(out), "cap " .. cap .. ": " .. out) end
        end
        local out = rj(4096, v, v, v)
        t.ok(#out <= 4096)
        t.ok(valid(out))
    end
end)
