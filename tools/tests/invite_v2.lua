-- Host tests for join/v2 channel invites in services.sharing: round
-- trip, forged / altered tokens, replay of an accepted invite, expiry,
-- wrong recipient, reflection back to the issuer, and v1 refusal.
-- Crypto primitives are stand-ins (XOR "cipher", FNV-style "HMAC") that
-- keep the properties the code relies on: deterministic and sensitive
-- to every input byte. The real primitives are covered by bindings tests.
-- Run: lua tools/tests/invite_v2.lua
package.path = 'lua/?.lua;' .. package.path

local function hash32(s)
    local out, h = {}, 0x1C9DC5
    for r = 1, 32 do
        for i = 1, #s do h = ((h ~ s:byte(i)) * 16777619 + r) & 0x7FFFFFFF; h = h ~ (h >> 15) end
        out[r] = string.char(h & 0xFF)
    end
    return table.concat(out)
end
local function xor(key, data)
    local out = {}
    for i = 1, #data do out[i] = string.char(data:byte(i) ~ key:byte((i - 1) % #key + 1)) end
    return table.concat(out)
end
local b64c = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local function b64e(s)
    return ((s:gsub('.', function(x)
        local r, b = '', x:byte()
        for i = 8, 1, -1 do r = r .. (b % 2 ^ i - b % 2 ^ (i - 1) > 0 and '1' or '0') end
        return r
    end) .. '0000'):gsub('%d%d%d?%d?%d?%d?', function(x)
        if #x < 6 then return '' end
        local c = 0
        for i = 1, 6 do c = c + (x:sub(i, i) == '1' and 2 ^ (6 - i) or 0) end
        return b64c:sub(c + 1, c + 1)
    end) .. ({ '', '==', '=' })[#s % 3 + 1])
end
local function b64d(s)
    s = s:gsub('[^' .. b64c .. '=]', '')
    return (s:gsub('.', function(x)
        if x == '=' then return '' end
        local r, f = '', (b64c:find(x, 1, true) - 1)
        for i = 6, 1, -1 do r = r .. (f % 2 ^ i - f % 2 ^ (i - 1) > 0 and '1' or '0') end
        return r
    end):gsub('%d%d%d?%d?%d?%d?%d?%d?', function(x)
        if #x ~= 8 then return '' end
        local c = 0
        for i = 1, 8 do c = c + (x:sub(i, i) == '1' and 2 ^ (8 - i) or 0) end
        return string.char(c)
    end))
end
local function tohex(s) return (s:gsub('.', function(c) return string.format('%02X', c:byte()) end)) end
local function fromhex(h) return (h:gsub('%x%x', function(x) return string.char(tonumber(x, 16)) end)) end

-- Three identities: A issues, B is invited, C is a bystander.
local PUB = { A = string.rep('\1', 32), B = string.rep('\2', 32), C = string.rep('\3', 32) }
local me, now, counter, files = 'A', 1800000000, 0, {}
local function secret_with(pub)
    local a, b = PUB[me], pub
    if a > b then a, b = b, a end
    return hash32('ecdh' .. a .. b)
end

ez = {
    crypto = {
        hmac_sha256 = function(k, d) return hash32(k .. '|' .. d) end,
        aes128_ecb_encrypt = function(k, d) return xor(k, d) end,
        aes128_ecb_decrypt = function(k, d) return xor(k, d) end,
        random_bytes = function(n) counter = counter + 1; return hash32('rnd' .. counter):sub(1, n) end,
        base64_encode = b64e, base64_decode = b64d,
        hex_to_bytes = fromhex, bytes_to_hex = tohex,
    },
    mesh = {
        get_public_key_hex = function() return tohex(PUB[me]) end,
        calc_shared_secret = secret_with,
    },
    system = { get_time_unix = function() return now end },
    storage = {
        write_file = function(p, d) files[p] = d; return true end,
        read_file = function(p) return files[p] end,
        exists = function(p) return files[p] ~= nil end,
        remove = function(p) files[p] = nil; return true end,
        rename = function(a, b) files[b] = files[a]; files[a] = nil; return true end,
    },
}

local sharing = require('services.sharing')
local function token_of(url) return sharing.parse(url).token end

-- Round trip, password and raw-key channels; URL fits one DM (120).
me = 'A'
local url = assert(sharing.encode_channel_invite(tohex(PUB.B), '#ops', 'hunter2'))
assert(url:find('#join/v2?t=', 1, true) and #url <= 120, url)
local long = assert(sharing.encode_channel_invite(tohex(PUB.B), string.rep('n', 29), nil, string.rep('k', 16)))
assert(#long <= 120, #long)
me = 'B'
local inv = assert(sharing.decode_channel_invite(token_of(url), tohex(PUB.A)))
assert(inv.name == '#ops' and inv.password == 'hunter2' and inv.expires == now + sharing.INVITE_TTL)
assert(#inv.nonce_hex == 16)
local raw = assert(sharing.decode_channel_invite(token_of(long), tohex(PUB.A)))
assert(raw.key == string.rep('k', 16) and raw.password == nil)

-- Two invites for the same channel differ (fresh nonce each time).
me = 'A'
local url2 = assert(sharing.encode_channel_invite(tohex(PUB.B), '#ops', 'hunter2'))
assert(url2 ~= url)

-- Forgery: flipping any byte of the token breaks the tag.
me = 'B'
local bytes = b64d((token_of(url):gsub('-', '+'):gsub('_', '/')))
for i = 1, #bytes do
    local t = bytes:sub(1, i - 1) .. string.char(bytes:byte(i) ~ 1) .. bytes:sub(i + 1)
    local enc = b64e(t):gsub('=+$', ''):gsub('%+', '-'):gsub('/', '_')
    local ok, err = sharing.decode_channel_invite(enc, tohex(PUB.A))
    assert(not ok and (err == 'invalid invite'), 'byte ' .. i .. ': ' .. tostring(err))
end
-- A token minted by C claiming to be from A does not verify.
me = 'C'
local forged = assert(sharing.encode_channel_invite(tohex(PUB.B), '#ops', 'evil'))
me = 'B'
assert(select(2, sharing.decode_channel_invite(token_of(forged), tohex(PUB.A))) == 'invalid invite')
assert(select(2, sharing.decode_channel_invite('AAAA', tohex(PUB.A))) == 'token too short')

-- Wrong target: C cannot open B's invite, and B cannot reflect A's
-- invite back to A (the issuer/target order is in the tag).
me = 'C'
assert(select(2, sharing.decode_channel_invite(token_of(url), tohex(PUB.A))) == 'invalid invite')
me = 'A'
assert(select(2, sharing.decode_channel_invite(token_of(url), tohex(PUB.B))) == 'invalid invite')

-- Replay: once accepted, the same token is refused; others still work.
me = 'B'
assert(sharing.mark_invite_used(inv))
assert(sharing.is_invite_used(inv.nonce_hex))
assert(select(2, sharing.decode_channel_invite(token_of(url), tohex(PUB.A))) == 'invite already used')
assert(sharing.decode_channel_invite(token_of(url2), tohex(PUB.A)))

-- Expiry, and the used set forgets entries once they expire.
now = now + sharing.INVITE_TTL
assert(select(2, sharing.decode_channel_invite(token_of(url2), tohex(PUB.A))) == 'invite expired')
assert(not sharing.is_invite_used(inv.nonce_hex))
-- Unset clock: cannot send, cannot check expiry.
now = 0
assert(select(2, sharing.encode_channel_invite(tohex(PUB.B), '#ops', 'x')) == 'set the clock before sending invites')
now = 1800000000
local fresh = (function() me = 'A'; local u = sharing.encode_channel_invite(tohex(PUB.B), '#ops', 'x'); me = 'B'; return u end)()
now = 0
assert(select(2, sharing.decode_channel_invite(token_of(fresh), tohex(PUB.A))) == 'clock not set')
now = 1800000000

-- The used set is bounded.
for i = 1, 80 do sharing.mark_invite_used({ nonce_hex = string.format('%016x', i), expires = now + i }) end
local lines = 0
for _ in files['/fs/inv_used.txt']:gmatch('\n') do lines = lines + 1 end
assert(lines == 64, lines)

-- v1 is recognised only to be refused, and nothing produces it.
local v1 = sharing.parse('https://ezme.sh/#join/v1?t=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA')
assert(v1 and v1.kind == 'channel_invite_v1' and v1.token == nil)
assert(sharing.INVITE_V1_MESSAGE == 'Invite from older ezOS, ask for a new one')
assert(not sharing.INVITE_V1_MESSAGE:find('[^ -~]'))

print('invite v2 tests passed')
