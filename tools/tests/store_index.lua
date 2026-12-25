-- Run from the repository root: lua tools/tests/store_index.lua
--
-- Host test for lua/util/store_index.lua (signed index verification,
-- tamper / channel / rollback checks, revocation, api and min_firmware
-- filtering, classification) and for the chunked download in
-- lua/services/package_store.lua against stubbed ez.* bindings.
-- Crypto is stubbed with a keyed checksum: what is under test is that
-- every path consults the verifier and refuses on a mismatch, not
-- Ed25519 itself (tools/tests/pkg_store.py covers the real signatures).
package.path = 'lua/?.lua;' .. package.path

local si = require("util.store_index")

local failures = 0
local function check(cond, msg)
    if not cond then
        failures = failures + 1
        print("FAIL: " .. msg)
    end
end

-- ---------------------------------------------------------------------
-- Stubs: JSON, signing
-- ---------------------------------------------------------------------

local function json_decode(s)
    local pos = 1
    local function ws() pos = s:find('[^ \t\r\n]', pos) or #s + 1 end
    local value
    local function str()
        local out = {}
        pos = pos + 1
        while true do
            local c = s:sub(pos, pos)
            if c == '"' then pos = pos + 1 return table.concat(out) end
            if c == '\\' then out[#out + 1] = s:sub(pos + 1, pos + 1) pos = pos + 2
            elseif c == '' then error('unterminated string')
            else out[#out + 1] = c pos = pos + 1 end
        end
    end
    function value()
        ws()
        local c = s:sub(pos, pos)
        if c == '{' then
            local t = {} pos = pos + 1 ws()
            if s:sub(pos, pos) == '}' then pos = pos + 1 return t end
            while true do
                ws() local k = str() ws() assert(s:sub(pos, pos) == ':') pos = pos + 1
                t[k] = value() ws()
                local d = s:sub(pos, pos) pos = pos + 1
                if d == '}' then return t end
                assert(d == ',', 'bad object')
            end
        elseif c == '[' then
            local t = {} pos = pos + 1 ws()
            if s:sub(pos, pos) == ']' then pos = pos + 1 return t end
            while true do
                t[#t + 1] = value() ws()
                local d = s:sub(pos, pos) pos = pos + 1
                if d == ']' then return t end
                assert(d == ',', 'bad array')
            end
        elseif c == '"' then return str()
        elseif s:sub(pos, pos + 3) == 'true' then pos = pos + 4 return true
        elseif s:sub(pos, pos + 4) == 'false' then pos = pos + 5 return false
        elseif s:sub(pos, pos + 3) == 'null' then pos = pos + 4 return nil
        else
            local num = s:match('^-?%d+', pos)
            if not num then error('bad json at ' .. pos) end
            pos = pos + #num
            return math.tointeger(tonumber(num)) or tonumber(num)
        end
    end
    local v = value() ws()
    if pos <= #s then error('trailing json') end
    return v
end

-- 64-byte "signature": a position-weighted checksum of key .. message.
local function fake_sign(pub, msg)
    local a, b = 7, 13
    local data = pub .. msg
    for i = 1, #data do
        a = (a * 31 + data:byte(i) * i) % 65521
        b = (b + a) % 65521
    end
    return (string.format("%08x%08x", a, b)):rep(4)
end
local function fake_verify(pub, msg, sig) return fake_sign(pub, msg) == sig end
local DEPS = { verify = fake_verify, decode = json_decode }

local KEY = string.rep("K", 32)
local OTHER = string.rep("O", 32)
local H = string.rep("a", 64)
local H2 = string.rep("b", 64)

local function entry(id, version, extra)
    local e = string.format(
        '{"id":"%s","name":"%s","summary":"s","version":"%s","api":%d,%s' ..
        '"category":"games","url":"https://ezme.sh/packages/main/%s-0.ezpkg",' ..
        '"size":100,"sha256":"%s","manifest_sha256":"%s"}',
        id, id:upper(), version, (extra and extra.api) or 1,
        (extra and extra.min_fw) and ('"min_firmware":"' .. extra.min_fw .. '",') or "",
        id, H, (extra and extra.msha) or H)
    return e
end

local function index(channel, generated, entries, revoked)
    return string.format('{"format":1,"channel":"%s","generated":"%s","packages":[%s],"revoked":[%s]}',
        channel, generated, table.concat(entries, ","), revoked or "")
end

-- ---------------------------------------------------------------------
-- verify
-- ---------------------------------------------------------------------

local raw = index("main", "2026-12-25T10:00:00Z", {
    entry("wasteland", "1.2.0"),
    entry("shooter", "1.0.0", { api = 2 }),
    entry("newgame", "1.0.0", { min_fw = "9.0.0" }),
    entry("oldgame", "0.5.0"),
    '{"id":"BAD ID","name":"x"}',
}, '{"id":"oldgame","version":"0.5.0","reason":"crash"},{"id":"wasteland","manifest_sha256":"' .. H2 .. '"}')
local sig = fake_sign(KEY, raw)

local doc, err = si.verify(raw, sig, KEY, "main", DEPS)
check(doc ~= nil, "valid index verifies: " .. tostring(err))
check(doc and #doc.packages == 4 and doc.dropped == 1, "malformed entry dropped, rest kept")
check(doc and #doc.revoked == 2, "revoked list kept")

local d2, e2 = si.verify(raw, sig, OTHER, "main", DEPS)
check(d2 == nil and e2:find("signature"), "wrong key rejected")

local tampered = raw:gsub('"api":2', '"api":1', 1)
local d3, e3 = si.verify(tampered, sig, KEY, "main", DEPS)
check(d3 == nil and e3:find("signature"), "tampered index rejected")

local d4, e4 = si.verify(raw, sig, KEY, "test", DEPS)
check(d4 == nil and e4:find("channel"), "index for another channel rejected")

check(si.verify(raw, sig:sub(1, 63), KEY, "main", DEPS) == nil, "short signature rejected")
check(si.verify(raw, sig, nil, "main", DEPS) == nil, "no store key rejected")
check(si.verify("", sig, KEY, "main", DEPS) == nil, "empty index rejected")

local notjson = "{not json"
check(si.verify(notjson, fake_sign(KEY, notjson), KEY, "main", DEPS) == nil, "bad JSON rejected")
local fmt2 = '{"format":2,"channel":"main","generated":"x","packages":[]}'
check(si.verify(fmt2, fake_sign(KEY, fmt2), KEY, "main", DEPS) == nil, "unknown format rejected")

-- rollback
local older = { generated = "2026-12-24T10:00:00Z" }
local newer = { generated = "2026-12-26T10:00:00Z" }
check(not si.is_rollback(doc, older), "newer index accepted over cached")
check(si.is_rollback(doc, newer), "older index than cached is a rollback")
check(not si.is_rollback(doc, nil), "no cache: not a rollback")

-- ---------------------------------------------------------------------
-- revoked / compat / classify
-- ---------------------------------------------------------------------

check(si.revoked(doc, "oldgame", "0.5.0") ~= nil, "revoked by version")
check(si.revoked(doc, "oldgame", "0.5.1") == nil, "other version not revoked")
check(si.revoked(doc, "wasteland", "1.0.0", H2) ~= nil, "revoked by manifest hash")
check(si.revoked(doc, "wasteland", "1.2.0", H) == nil, "current wasteland not revoked")

check(si.compat_problem({ api = 2 }, 1, "1.0.0") ~= nil, "api above PKG_API refused")
check(si.compat_problem({ api = 1, min_firmware = "9.0.0" }, 1, "1.2.3+test.abc") ~= nil,
    "min_firmware above running firmware refused")
check(si.compat_problem({ api = 1, min_firmware = "1.0.0" }, 1, "1.2.3") == nil, "compatible entry")

local installed = {
    wasteland = { id = "wasteland", name = "Wasteland", version = "1.0.0", manifest_sha256 = H2 },
    shooter = { id = "shooter", name = "Starshot", version = "1.0.0", manifest_sha256 = H },
}
local rows = si.classify(doc, installed, 1, "1.0.0")
local by = {}
for _, r in ipairs(rows) do by[r.id] = r end
check(by.wasteland and by.wasteland.state == "update", "newer index version is an update")
check(by.wasteland and by.wasteland.revoked ~= nil, "installed revoked version is flagged")
check(by.shooter and by.shooter.state == "installed", "incompatible update is not offered")
check(by.newgame == nil, "min_firmware-incompatible package not available")
check(by.oldgame == nil, "revoked package not available")
check(rows[1].id == "wasteland", "updates sort first")
check(si.update_count(rows) == 1, "update count")

-- same version, rebuilt (different manifest hash) counts as an update
local same = si.classify(doc, { wasteland = { id = "wasteland", name = "W", version = "1.2.0",
    manifest_sha256 = H2 } }, 1, "1.0.0")
check(same[1].state == "update", "same version with new manifest hash is an update")
local same2 = si.classify(doc, { wasteland = { id = "wasteland", name = "W", version = "1.2.0",
    manifest_sha256 = H } }, 1, "1.0.0")
check(same2[1].state == "installed", "identical install is up to date")

-- installed package unknown to the index stays listed
local extra = si.classify(doc, { mine = { id = "mine", name = "Mine", version = "0.1.0" } }, 1, "1.0.0")
local found = false
for _, r in ipairs(extra) do if r.id == "mine" and r.state == "installed" then found = true end end
check(found, "sideloaded package not in index still listed as installed")

-- ---------------------------------------------------------------------
-- package_store.download: chunked Range download + digest check
-- ---------------------------------------------------------------------

local files = {}
local function hex(s) return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end
local function fake_sha(data) return fake_sign(KEY, data):sub(1, 32) end
local served = string.rep("0123456789", 1500) -- 15000 bytes
local requests = {}
_G.wait_ms = function() end
_G.ez = {
    log = function() end,
    storage = {
        exists = function(p) return files[p] ~= nil or p:match("^/fs") ~= nil end,
        mkdir = function() return true end,
        remove = function(p) files[p] = nil return true end,
        write_file = function(p, d) files[p] = d return true end,
        append_file = function(p, d) files[p] = (files[p] or "") .. d return true end,
        read_file = function(p) return files[p] end,
        get_pref = function(_, d) return d end,
        list_dir = function() return {} end,
        json_decode = json_decode,
    },
    crypto = {
        sha256 = fake_sha, bytes_to_hex = hex,
        store_pubkey = function() return KEY, false end,
        ed25519_verify = fake_verify,
    },
    http = {
        fetch = function(url, opts)
            local range = opts and opts.headers and opts.headers.Range
            requests[#requests + 1] = range or "none"
            if url:find("norange") or not range then
                return { ok = true, status = 200, body = served }
            end
            local a, b = range:match("bytes=(%d+)-(%d+)")
            return { ok = true, status = 206, body = served:sub(tonumber(a) + 1, tonumber(b) + 1) }
        end,
    },
}
package.loaded["services.packages"] = {
    dev_build = function() return false end, store_pubkey = function() return KEY end,
    STORE_CACHE_DIR = "/fs/pkg/store", list = function() return {} end, PKG_API = 1,
    firmware_version = function() return "1.0.0" end,
}
local store = require("services.package_store")
store.CHUNK = 4096

local e = { id = "demo", url = "https://ezme.sh/packages/main/demo-0.ezpkg", size = #served,
    sha256 = hex(fake_sha(served)) }
local progress = {}
local path, derr = store.download(e, function(done, total) progress[#progress + 1] = done end)
check(path == "/fs/pkg/incoming/demo.ezpkg", "chunked download succeeds: " .. tostring(derr))
check(files[path] == served, "chunks reassembled in order")
check(#requests == 4 and requests[1] == "bytes=0-4095" and requests[4] == "bytes=12288-14999",
    "Range requests cover the file in CHUNK steps")
check(#progress == 4 and progress[4] == #served, "progress reported per chunk")

e.url = "https://ezme.sh/packages/main/norange.ezpkg"
check(store.download(e) ~= nil, "server ignoring Range (200 full body) accepted")

e.sha256 = H
local p2, err2 = store.download(e)
check(p2 == nil and err2:find("checksum") and files["/fs/pkg/incoming/demo.ezpkg"] == nil,
    "digest mismatch refused and the partial file removed")

e.size = #served + 1
local p3 = store.download(e)
check(p3 == nil, "size mismatch refused")

check(store.url_for("test", "index.json") == "https://ezme.sh/packages/test/index.json",
    "index URL per channel")

if failures > 0 then
    print(failures .. " store_index test(s) failed")
    os.exit(1)
end
print("store_index tests passed")
