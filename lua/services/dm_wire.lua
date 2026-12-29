-- Pure parsing helpers for MeshCore TXT_MSG / ACK wire data.
--
-- No ez.* calls, so tools/tests/dm_wire.lua can run it on the host.
-- References are to ripplebiz/MeshCore a2921870:
--   src/helpers/BaseChatMesh.cpp  onPeerDataRecv (241ff), composeMsgPacket
--                                 (470-482), sendMessage (486-500)
--   src/Mesh.cpp                  ACK (117-121), MULTIPART (300-311)
--   examples/companion_radio/MyMesh.cpp  calc*TimeoutMillisFor (875-883)

local M = {}

M.TXT_PLAIN        = 0
M.TXT_CLI_DATA     = 1
M.TXT_SIGNED_PLAIN = 2
M.TXT_CLI_COMMAND  = 3

M.PAYLOAD_ACK       = 0x03
M.PAYLOAD_MULTIPART = 0x0A
M.ACK_HASH_SIZE     = 4

--- Parse a decrypted TXT_MSG inner plaintext (AES padding included).
--- Layout: [timestamp:4 LE][flags:1][text...]. flags >> 2 is the txt
--- type, flags & 3 the attempt. SIGNED_PLAIN carries a 4-byte signer
--- pubkey prefix before the text. Text ends at the first NUL, like the
--- strlen() upstream uses (BaseChatMesh.cpp:254); attempts >= 4 append
--- "\0<attempt>" after it (composeMsgPacket, :477-479).
--- Returns a table or nil, err:
---   timestamp, flags, txt_type, attempt, text, signer_prefix (signed
---   only), hashed = the bytes the ACK hash covers (header + text).
--- @function parse_inner(plaintext)
function M.parse_inner(plaintext)
    if type(plaintext) ~= "string" or #plaintext < 6 then
        return nil, "too short"
    end
    local b1, b2, b3, b4 = plaintext:byte(1, 4)
    local flags = plaintext:byte(5)
    local txt_type = flags >> 2
    local text_ofs = (txt_type == M.TXT_SIGNED_PLAIN) and 9 or 5
    if #plaintext <= text_ofs then return nil, "too short" end
    local nul = plaintext:find("\0", text_ofs + 1, true)
    local text_end = nul and (nul - 1) or #plaintext
    local text = plaintext:sub(text_ofs + 1, text_end)
    local attempt = flags & 3
    if nul and #plaintext > nul then
        local ext = plaintext:byte(nul + 1)
        if ext and ext > 3 then attempt = ext end
    end
    return {
        timestamp = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216,
        flags = flags,
        txt_type = txt_type,
        attempt = attempt,
        text = text,
        signer_prefix = (txt_type == M.TXT_SIGNED_PLAIN) and plaintext:sub(6, 9) or nil,
        hashed = plaintext:sub(1, text_end),
    }
end

--- Whose pubkey keys the ACK hash for this message, or nil when the
--- type gets no ACK. PLAIN: the sender's (:256). SIGNED_PLAIN: ours
--- (:309). CLI_DATA / CLI_COMMAND replies are never ACKed.
--- @function ack_key_owner(txt_type)
function M.ack_key_owner(txt_type)
    if txt_type == M.TXT_PLAIN then return "sender" end
    if txt_type == M.TXT_SIGNED_PLAIN then return "self" end
    return nil
end

--- ACK payload -> 4-byte hash, or nil. Stock v1.19 sends 6 bytes
--- (hash, extended attempt, random byte; BaseChatMesh.cpp:256-258);
--- Mesh.cpp:117-121 only needs >= 4 and reads the first 4.
--- @function ack_hash_from_payload(payload)
function M.ack_hash_from_payload(payload)
    if type(payload) ~= "string" or #payload < M.ACK_HASH_SIZE then return nil end
    return payload:sub(1, M.ACK_HASH_SIZE)
end

--- MULTIPART payload -> 4-byte ACK hash, or nil if it holds no ACK.
--- [remaining:4 bits | type:4 bits][inner...] (Mesh.cpp:300-311).
--- @function ack_hash_from_multipart(payload)
function M.ack_hash_from_multipart(payload)
    if type(payload) ~= "string" or #payload < 5 then return nil end
    if (payload:byte(1) & 0x0F) ~= M.PAYLOAD_ACK then return nil end
    return payload:sub(2, 1 + M.ACK_HASH_SIZE)
end

--- LoRa time on air in ms for `len` bytes (Semtech AN1200.13; explicit
--- header, CRC on). cfg = ez.radio.get_config() fields; coding_rate is
--- the denominator (5..8).
--- @function airtime_ms(len, cfg)
function M.airtime_ms(len, cfg)
    local sf = cfg.spreading_factor or 8
    local bw = cfg.bandwidth or 62.5
    local cr = (cfg.coding_rate or 8) - 4
    local npre = cfg.preamble_length or 16
    local tsym = (2 ^ sf) / bw            -- ms
    local de = (tsym > 16) and 1 or 0
    local num = 8 * len - 4 * sf + 28 + 16
    local nsym = 8 + math.max(math.ceil(num / (4 * (sf - 2 * de))) * (cr + 4), 0)
    return math.floor((npre + 4.25 + nsym) * tsym + 0.5)
end

M.SEND_TIMEOUT_BASE_MS = 500
M.MIN_TIMEOUT_MS = 3000   -- ezOS receivers spend extra time in Lua crypto
M.MAX_TIMEOUT_MS = 60000

--- ACK wait for one attempt, like companion_radio MyMesh.cpp:875-883:
--- flood 500 + 16 * airtime; direct 500 + (airtime * 6 + 250) * (hops + 1).
--- @function ack_timeout_ms(airtime, direct, hops)
function M.ack_timeout_ms(airtime, direct, hops)
    local t
    if direct then
        t = M.SEND_TIMEOUT_BASE_MS + (airtime * 6 + 250) * ((hops or 0) + 1)
    else
        t = M.SEND_TIMEOUT_BASE_MS + 16 * airtime
    end
    t = math.floor(t)
    if t < M.MIN_TIMEOUT_MS then t = M.MIN_TIMEOUT_MS end
    if t > M.MAX_TIMEOUT_MS then t = M.MAX_TIMEOUT_MS end
    return t
end

-- Gap between our own back-to-back transmissions: listen-before-talk,
-- TX turnaround and the radio queue poll.
M.TX_GAP_MS = 250
-- Time the receiver needs per queued reply: decrypt in Lua, ACK delay and
-- the ACK or PATH_RETURN's own airtime (added to an airtime estimate).
M.REPLY_SLOT_EXTRA_MS = 600

--- ACK wait for one attempt that was queued behind other traffic.
--- `queue_wait` is how long the packet waits for our earlier queued
--- transmissions; `backlog` is how many earlier unacknowledged messages
--- the same peer still has to answer first, each costing `reply_ms`.
--- Upstream companions send one message at a time, so the plain
--- ack_timeout_ms() is enough there; a burst from ezOS is not.
--- @function burst_timeout_ms(base, queue_wait, backlog, reply_ms)
function M.burst_timeout_ms(base, queue_wait, backlog, reply_ms)
    local t = base + math.max(0, queue_wait or 0) + math.max(0, backlog or 0) * (reply_ms or 0)
    return math.floor(math.min(t, M.MAX_TIMEOUT_MS + math.max(0, queue_wait or 0)))
end

-- Extra wait before an expired ACK wait turns into a retry, and how
-- often it may be repeated while a frame sits unread in the radio.
M.ACK_GRACE_MS = 250
M.ACK_GRACE_MAX = 4

--- What the retry sweep does with one pending send. `elapsed` is the time
--- since the attempt was sent, `timeout` its ACK wait, `graces` how many
--- grace periods it already had and `rx_waiting` whether the radio holds
--- a received frame nobody has read yet.
---
--- The sweep is a timer. When something blocked the main loop (a file
--- write, a long redraw), the timer fires as soon as the loop is back and
--- before the loop has read the radio, so the ACK that arrived in the
--- meantime would be answered with a retry. The first expiry therefore
--- only starts a grace period, which gives the loop a full pass to read
--- the frame and deliver it; further ones are granted only while a frame
--- is still unread.
--- Returns "wait" (not expired), "grace" (look again in ACK_GRACE_MS) or
--- "expired" (retry or give up).
--- @function sweep_action(elapsed, timeout, graces, rx_waiting)
function M.sweep_action(elapsed, timeout, graces, rx_waiting)
    if elapsed < timeout then return "wait" end
    graces = graces or 0
    if graces == 0 then return "grace" end
    if rx_waiting and graces < M.ACK_GRACE_MAX then return "grace" end
    return "expired"
end

return M
