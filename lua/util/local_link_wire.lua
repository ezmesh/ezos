-- Wire format and session crypto for the ESP-NOW local link (issue #336).
--
-- Pure: every crypto primitive comes in through `C` (sha256, gcm_enc,
-- gcm_dec), so tools/tests/local_link.lua can run this on the host.
--
-- Every frame starts with [magic:2 "EN"][version:1 = 2][type:1].
--
--   HELLO  1  [hdr][pub:32][flags:1][name_len:1][name]
--             Broadcast presence beacon. Unauthenticated: only shown in
--             the Nearby list, never acted on.
--   OPEN   2  [hdr][pub:32][to:4][commit:16]
--             Initiator A asks B (first 4 bytes of B's pubkey) for a
--             session. commit = SHA-256("ezos-espnow-c1" || nonce_a)[1..16];
--             A keeps nonce_a back until B has chosen nonce_b.
--   ACCEPT 3  [hdr][pub:32][to:4][commit:16][nonce_b:16]
--             B's answer, echoing A's commit.
--   REVEAL 5  [hdr][pub:32][to:4][nonce_b:16][nonce_a:16][confirm:16]
--             A opens the commit. `confirm` is the GCM tag of an empty
--             message under A's send key (k_ab) with seq 0, so B knows A
--             derived the same keys. B answers with a DATA ping, which
--             shows A that B holds the key for its `pub`.
--   DATA   4  [hdr][sid:4][seq:4 LE][ciphertext][tag:16]
--             AAD = the first 12 bytes. sid names the sender's
--             direction of one session; seq starts at 1.
--
-- Commit-then-reveal keeps the short code honest: A fixes nonce_a before
-- it sees nonce_b and B fixes nonce_b before it sees nonce_a, so a device
-- relaying between two others cannot steer either side's code to match.
--
-- Keys: secret = X25519 shared secret of the two MeshCore identities
-- (the DM ECDH). ikm = SHA-256("ezos-espnow-v1" || secret || nonce_a ||
-- nonce_b || pub_a || pub_b). Per direction ("ab" = initiator to
-- responder, "ba" back): key = SHA-256(ikm || dir)[1..16], sid =
-- SHA-256(ikm || "sid" || dir)[1..4]. Fresh nonces from both sides make
-- every session's keys new, so frames from an old session never verify.
-- Nonce for GCM = seq (4 LE) || 8 zero bytes; keys are per direction and
-- per session, so (key, nonce) never repeats while seq only rises.
-- The short code both screens show for first contact is
-- SHA-256(ikm || "code") as 6 decimal digits.

local M = {}

M.MAGIC = "EN\2"
M.T_HELLO, M.T_OPEN, M.T_ACCEPT, M.T_DATA, M.T_REVEAL = 1, 2, 3, 4, 5
M.HDR = 4
M.DATA_OVERHEAD = 12 + 16
M.MAX_FRAME = 1470
M.MAX_PLAIN = M.MAX_FRAME - M.DATA_OVERHEAD
M.WINDOW = 64            -- replay window (frames)
M.MAX_SEQ = 0x7FFFFFFF   -- lua_Integer is 32-bit on the device

local function u32le(v)
    return string.char(v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF)
end
local function rd32(s, o)
    local a, b, c, d = s:byte(o, o + 3)
    return a | (b << 8) | (c << 16) | (d << 24)
end
M.u32le, M.rd32 = u32le, rd32

local function hdr(t) return M.MAGIC .. string.char(t) end

--- Frame type of `f`, or nil when it is not a local-link frame.
--- @function frame_type(f)
function M.frame_type(f)
    if type(f) ~= "string" or #f < M.HDR or f:sub(1, 3) ~= M.MAGIC then return nil end
    return f:byte(4)
end

--- Build a HELLO beacon.
--- @function hello(pub, name, flags)
function M.hello(pub, name, flags)
    name = (name or ""):sub(1, 32)
    return hdr(M.T_HELLO) .. pub .. string.char(flags or 0, #name) .. name
end

--- Parse a HELLO: returns {pub, flags, name} or nil.
--- @function parse_hello(f)
function M.parse_hello(f)
    if M.frame_type(f) ~= M.T_HELLO or #f < 4 + 34 then return nil end
    local n = f:byte(38)
    if #f < 38 + n then return nil end
    return { pub = f:sub(5, 36), flags = f:byte(37), name = f:sub(39, 38 + n) }
end

--- Commitment to nonce_a carried by OPEN and ACCEPT.
--- @function commit(C, nonce_a)
function M.commit(C, nonce_a)
    return C.sha256("ezos-espnow-c1" .. nonce_a):sub(1, 16)
end

--- Build an OPEN from `pub` to the peer `to_pub` with commit (16 bytes).
--- @function open(pub, to_pub, commit)
function M.open(pub, to_pub, commit)
    return hdr(M.T_OPEN) .. pub .. to_pub:sub(1, 4) .. commit
end

--- Parse an OPEN: returns {pub, to, commit} or nil.
--- @function parse_open(f)
function M.parse_open(f)
    if M.frame_type(f) ~= M.T_OPEN or #f ~= 4 + 32 + 4 + 16 then return nil end
    return { pub = f:sub(5, 36), to = f:sub(37, 40), commit = f:sub(41, 56) }
end

--- Derive the session material. Returns a table with ikm, k_ab, k_ba,
--- sid_ab, sid_ba and code (6-digit string).
--- @function derive(C, secret, nonce_a, nonce_b, pub_a, pub_b)
function M.derive(C, secret, nonce_a, nonce_b, pub_a, pub_b)
    local ikm = C.sha256("ezos-espnow-v1" .. secret .. nonce_a .. nonce_b .. pub_a .. pub_b)
    local c = C.sha256(ikm .. "code")
    local code = rd32(c, 1) % 1000000
    if code < 0 then code = -code end
    return {
        ikm = ikm,
        k_ab = C.sha256(ikm .. "ab"):sub(1, 16),
        k_ba = C.sha256(ikm .. "ba"):sub(1, 16),
        sid_ab = C.sha256(ikm .. "sid" .. "ab"):sub(1, 4),
        sid_ba = C.sha256(ikm .. "sid" .. "ba"):sub(1, 4),
        code = string.format("%06d", code),
    }
end

local function nonce(seq) return u32le(seq) .. string.rep("\0", 8) end

local function confirm_tag(C, keys)
    local ct = C.gcm_enc(keys.k_ab, nonce(0), "", M.MAGIC .. "confirm")
    return ct and ct:sub(-16)
end

--- Build an ACCEPT (responder B).
--- @function accept(pub_b, to_pub, commit, nonce_b)
function M.accept(pub_b, to_pub, commit, nonce_b)
    return hdr(M.T_ACCEPT) .. pub_b .. to_pub:sub(1, 4) .. commit .. nonce_b
end

--- Parse an ACCEPT: returns {pub, to, commit, nonce_b} or nil.
--- @function parse_accept(f)
function M.parse_accept(f)
    if M.frame_type(f) ~= M.T_ACCEPT or #f ~= 4 + 32 + 4 + 16 + 16 then return nil end
    return { pub = f:sub(5, 36), to = f:sub(37, 40), commit = f:sub(41, 56),
             nonce_b = f:sub(57, 72) }
end

--- Build a REVEAL (initiator A) once `keys` are derived.
--- @function reveal(C, pub_a, to_pub, nonce_b, nonce_a, keys)
function M.reveal(C, pub_a, to_pub, nonce_b, nonce_a, keys)
    local tag = confirm_tag(C, keys)
    if not tag then return nil end
    return hdr(M.T_REVEAL) .. pub_a .. to_pub:sub(1, 4) .. nonce_b .. nonce_a .. tag
end

--- Parse a REVEAL: returns {pub, to, nonce_b, nonce_a, confirm} or nil.
--- @function parse_reveal(f)
function M.parse_reveal(f)
    if M.frame_type(f) ~= M.T_REVEAL or #f ~= 4 + 32 + 4 + 16 + 16 + 16 then return nil end
    return { pub = f:sub(5, 36), to = f:sub(37, 40), nonce_b = f:sub(41, 56),
             nonce_a = f:sub(57, 72), confirm = f:sub(73, 88) }
end

--- True when a REVEAL's confirm tag matches the derived keys.
--- @function check_confirm(C, keys, tag)
function M.check_confirm(C, keys, tag)
    return C.gcm_dec(keys.k_ab, nonce(0), tag, M.MAGIC .. "confirm") ~= nil
end

--- Seal `plain` into a DATA frame with key/sid/seq.
--- @function seal(C, key, sid, seq, plain)
function M.seal(C, key, sid, seq, plain)
    local head = hdr(M.T_DATA) .. sid .. u32le(seq)
    local ct = C.gcm_enc(key, nonce(seq), plain, head)
    if not ct then return nil end
    return head .. ct
end

--- Split a DATA frame header: returns sid, seq or nil.
--- @function data_header(f)
function M.data_header(f)
    if M.frame_type(f) ~= M.T_DATA or #f < 12 + 16 then return nil end
    return f:sub(5, 8), rd32(f, 9)
end

--- Open a DATA frame with `key`; returns plaintext or nil.
--- @function unseal(C, key, f)
function M.unseal(C, key, f)
    local seq = rd32(f, 9)
    return C.gcm_dec(key, nonce(seq), f:sub(13), f:sub(1, 12))
end

--- New replay window state.
--- @function new_window()
function M.new_window() return { top = 0, seen = {} } end

--- Check and record `seq` in window `w`; returns true when the frame is
--- new. Call only after the tag verified.
--- @function accept_seq(w, seq)
function M.accept_seq(w, seq)
    if seq < 1 or seq > M.MAX_SEQ then return false end
    if seq > w.top then
        if seq - w.top > M.WINDOW then w.seen = {} end
        for s in pairs(w.seen) do
            if s <= seq - M.WINDOW then w.seen[s] = nil end
        end
        w.top = seq
        w.seen[seq] = true
        return true
    end
    if seq <= w.top - M.WINDOW or w.seen[seq] then return false end
    w.seen[seq] = true
    return true
end

return M
