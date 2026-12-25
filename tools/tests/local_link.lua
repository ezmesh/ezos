-- Host tests for util.local_link_wire (ESP-NOW local link, issue #336).
-- Run: lua tools/tests/local_link.lua
-- Crypto is stubbed: sha256 is an FNV-based stand-in, and the "GCM" is
-- plaintext || sha256(key, nonce, plaintext, aad)[1..16]. That checks
-- framing, key/direction pairing, AAD binding and the replay window,
-- not AES itself (covered by the crypto bindings' fuzzers).
package.path = 'lua/?.lua;' .. package.path
local W = require('util.local_link_wire')

-- Not SHA-256: eight FNV-1a lanes with different seeds give a
-- deterministic 32-byte digest that changes with every input byte, which
-- is all these structural tests need. Runs on the 32-bit firmware Lua.
local function sha256(s)
    local out = {}
    for lane = 1, 8 do
        local h = (0x811C9DC5 ~ (lane * 0x9E3779B1)) & 0xFFFFFFFF
        for i = 1, #s do
            h = ((h ~ s:byte(i)) * 0x01000193) & 0xFFFFFFFF
        end
        out[lane] = string.char(h & 0xFF, (h >> 8) & 0xFF, (h >> 16) & 0xFF, (h >> 24) & 0xFF)
    end
    return table.concat(out)
end
local C = {
    sha256 = sha256,
    gcm_enc = function(k, n, p, a) return p .. sha256(k .. n .. p .. (a or '')):sub(1, 16) end,
    gcm_dec = function(k, n, c, a)
        if #c < 16 then return nil end
        local p = c:sub(1, -17)
        if sha256(k .. n .. p .. (a or '')):sub(1, 16) ~= c:sub(-16) then return nil end
        return p
    end,
}

local pubA, pubB = string.rep('A', 32), string.rep('B', 32)
local secret = string.rep('s', 32)
local na, nb = string.rep('1', 16), string.rep('2', 16)

-- HELLO round trip; truncated frames are rejected.
local h = W.parse_hello(W.hello(pubA, 'Node-1', 3))
assert(h.pub == pubA and h.name == 'Node-1' and h.flags == 3)
assert(W.parse_hello(W.hello(pubA, 'Node-1'):sub(1, -2)) == nil)
assert(W.frame_type('XX\1\1') == nil)

-- OPEN / ACCEPT / REVEAL (commit-then-reveal).
local cm = W.commit(C, na)
assert(#cm == 16 and cm ~= W.commit(C, nb))
local o = W.parse_open(W.open(pubA, pubB, cm))
assert(o.pub == pubA and o.to == 'BBBB' and o.commit == cm)
assert(W.parse_open(W.open(pubA, pubB, cm):sub(1, -2)) == nil)
local acc = W.parse_accept(W.accept(pubB, pubA, o.commit, nb))
assert(acc.to == 'AAAA' and acc.nonce_b == nb and acc.commit == cm)
local ka = W.derive(C, secret, na, acc.nonce_b, pubA, acc.pub)
local rv = W.parse_reveal(W.reveal(C, pubA, pubB, nb, na, ka))
assert(rv.to == 'BBBB' and rv.nonce_a == na and rv.nonce_b == nb)
-- B checks the reveal against the commit from OPEN, then the confirm tag.
assert(W.commit(C, rv.nonce_a) == o.commit)
assert(W.commit(C, string.rep('9', 16)) ~= o.commit)
local kb = W.derive(C, secret, rv.nonce_a, rv.nonce_b, rv.pub, pubB)
assert(W.check_confirm(C, kb, rv.confirm))
assert(ka.code == kb.code and #ka.code == 6 and ka.code:match('^%d+$'))
-- A different secret (someone without A's key) fails the confirm.
local bad = W.derive(C, string.rep('x', 32), na, nb, pubA, pubB)
assert(not W.check_confirm(C, bad, rv.confirm))
-- Fresh nonces give fresh keys.
assert(W.derive(C, secret, na, string.rep('3', 16), pubA, pubB).k_ab ~= ka.k_ab)
assert(ka.k_ab ~= ka.k_ba and ka.sid_ab ~= ka.sid_ba)

-- DATA: A -> B with k_ab; B opens with the same key, AAD covers sid/seq.
local f = W.seal(C, ka.k_ab, ka.sid_ab, 7, 'payload')
local sid, seq = W.data_header(f)
assert(sid == kb.sid_ab and seq == 7)
assert(W.unseal(C, kb.k_ab, f) == 'payload')
assert(W.unseal(C, kb.k_ba, f) == nil)
local tampered = f:sub(1, 8) .. W.u32le(8) .. f:sub(13)   -- seq changed
assert(W.unseal(C, kb.k_ab, tampered) == nil)
assert(#W.seal(C, ka.k_ab, ka.sid_ab, 1, string.rep('x', W.MAX_PLAIN)) == W.MAX_FRAME)

-- Replay window.
local w = W.new_window()
assert(W.accept_seq(w, 1) and not W.accept_seq(w, 1))
assert(W.accept_seq(w, 5) and W.accept_seq(w, 3) and not W.accept_seq(w, 3))
assert(W.accept_seq(w, 100))
assert(not W.accept_seq(w, 36))       -- 100 - 64: outside the window
assert(W.accept_seq(w, 37))
assert(not W.accept_seq(w, 0) and not W.accept_seq(w, W.MAX_SEQ + 1))

print('local_link: ok')
