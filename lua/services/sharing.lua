-- Sharing service
-- Encodes contact and channel-invite share URLs that ride inside DM
-- text bubbles, and provides the receive-side parser + redeem flow.
--
-- URL formats:
--
-- ```text
--   https://ezme.sh/#add/v1?k=<64-hex pubkey>&n=<urlencoded name>
--   https://ezme.sh/#join/v2?t=<base64url(nonce8 || expiry4 || aes128_ecb(k_enc, blob) || tag8)>
--   https://ezme.sh/#time/v1?t=<unix>
--   https://ezme.sh/#rxn/v1?h=<8-hex msg_hash>&e=<emoji_index>
--   https://ezme.sh/#gps/v1?lat=<e6>&lon=<e6>&n=<urlencoded label>    (channel)
--   https://ezme.sh/#gps/v1?t=<base64url(nonce8 || aes128_ecb(secret, blob))> (DM)
--   https://ezme.sh/#cal/v1?ts=<unix>&dur=<secs>&n=<title>[&lat=<e6>&lon=<e6>]
--   https://ezme.sh/#sigt/v1?k=<P|R>&n=<nonce hex>
-- ```
--
-- The fragment-only design means non-ezOS receivers see a normal
-- clickable link; the ezme.sh landing page reads location.hash
-- client-side, so no payload data ever reaches the web server.
--
-- GPS coordinates carry two flavors. Channel posts are plaintext because
-- channel members already see each other's traffic in the clear, so
-- encrypting the URL would just bloat the payload. DM posts use the
-- same X25519-scoped envelope as channel invites so coords aren't
-- leaked in the rendezvous URL to anyone other than the intended
-- recipient.
--
-- The sigt verb is a protocol carrier for the signal tester, not a
-- user-actionable share. Chat screens filter messages whose parsed
-- share kind is "sigt" out of conversations and previews so the
-- pingpong doesn't clutter the user's chat history.
--
-- Channel invites (join/v2) are encrypted and authenticated with keys
-- derived from the X25519 shared secret the DM service uses:
--
--   k_enc = HMAC-SHA256(secret, "ezinv2-enc" || nonce)[1..16]
--   k_mac = HMAC-SHA256(secret, "ezinv2-mac")
--   tag   = HMAC-SHA256(k_mac, "ezinv2" || issuer_pub || target_pub
--                        || nonce || expiry || ciphertext)[1..8]
--
-- The tag binds the token to the issuer, the invited recipient, the
-- channel (inside the ciphertext), the expiry and the hardware-random
-- nonce. Naming both pubkeys in order stops a recipient from reflecting
-- an invite back to its issuer, since the ECDH secret itself is
-- symmetric. A MAC is used instead of an Ed25519 signature because a
-- 64-byte signature does not fit next to the channel name and password
-- in one 120-byte DM, and only the recipient needs to verify the token.
-- An invite is single-use: accepting it records its nonce until the
-- expiry passes (see INVITE_USED_PATH). join/v1 tokens (no MAC, no
-- expiry) are recognised only to tell the user to ask for a new one.
--
-- Contact shares carry the sender's-known pubkey in plaintext; pubkeys
-- are public-by-design (every advert puts them on the air), so wrapping
-- them adds no security and would just bloat the URL.

local sharing = {}

local URL_PREFIX = "https://ezme.sh/#"
local CONTACT_VERB = "add/v1"
local INVITE_VERB = "join/v2"
local INVITE_V1_VERB = "join/v1"
local TIME_VERB = "time/v1"
local ACK_VERB = "ack/v1"
local REACTION_VERB = "rxn/v1"
local GPS_VERB = "gps/v1"
local CAL_VERB = "cal/v1"
local SIGT_VERB = "sigt/v1"

-- Read-receipt / delivery-ack kinds carried inside an ACK URI.
local ACK_KIND_DELIVERED = 1
local ACK_KIND_READ      = 2
-- Exposed on `sharing` near the bottom of this file so callers can use
-- symbolic names: sharing.ACK_DELIVERED / sharing.ACK_READ.

-- Cap on the encrypted-GPS plaintext body before AES padding. 8 bytes
-- of lat+lon + 1 byte len + label keeps the resulting base64url URL
-- under DM's MAX_TEXT (120). Sender-side rejects oversize labels.
local GPS_BODY_MAX = 48

local NONCE_SIZE = 8
local AES_BLOCK_SIZE = 16
local PUBKEY_HEX_LEN = 64

-- Hard length cap on the encrypted invite plaintext (1 byte name_len +
-- name + 1 byte pwd_len + password). Combined with the 8-byte nonce
-- and base64url overhead, this keeps the resulting URL under DM's
-- MAX_TEXT (120). Sender-side validation refuses encodes that would
-- exceed it -- better a clear failure than a silently-truncated URL.
local INVITE_BODY_MAX = 48

-- join/v2 token layout: nonce(8) || expiry(4 LE) || ciphertext || tag(8).
local INVITE_TAG_SIZE = 8
local INVITE_EXPIRY_SIZE = 4
--- Lifetime of a channel invite in seconds (7 days).
sharing.INVITE_TTL = 7 * 24 * 3600
-- Redeemed invite nonces, one "<nonce hex> <expiry unix>" per line.
-- Entries are pruned once their expiry passes; capped at INVITE_USED_MAX.
local INVITE_USED_PATH = "/fs/inv_used.txt"
local INVITE_USED_MAX = 64
--- Text shown for a join/v1 invite, which this firmware no longer accepts.
sharing.INVITE_V1_MESSAGE = "Invite from older ezOS, ask for a new one"

-- cal/v1 limits. Title is sanitized to printable ASCII (fonts are
-- ASCII-only) and truncated so the full URL fits in DM's MAX_TEXT=120
-- even when lat/lon are present. Duration is capped at 24h per spec to
-- keep the payload short and discourage long-running events.
local CAL_TITLE_MAX = 32
local CAL_DUR_MAX = 86400
-- Reject ts outside +/- 1 year of "now" so a stale or fat-fingered
-- value can't pollute the reminder queue. Receivers validate too.
local CAL_TS_WINDOW = 365 * 24 * 3600

-- =========================================================================
-- Helpers
-- =========================================================================

-- Percent-encode RFC3986-unreserved-only. ASCII letters, digits, and
-- the four unreserved punctuation marks pass through untouched;
-- everything else (including `&`, `=`, `#`, space, UTF-8 bytes from
-- non-ASCII names) becomes %XX. Receivers reverse this in url_decode.
local function url_encode(s)
    if not s then return "" end
    return (s:gsub("[^A-Za-z0-9%-_%.~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function url_decode(s)
    if not s then return "" end
    local out, _ = s:gsub("+", " "):gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end)
    return out
end

-- base64url is RFC 4648 -- standard base64 with `+/` swapped to `-_`
-- and trailing `=` padding stripped. Suits URL fragments because none
-- of the surviving characters need percent-encoding.
local function base64url_encode(bytes)
    local b64 = ez.crypto.base64_encode(bytes)
    -- Strip padding, swap URL-unsafe chars
    b64 = b64:gsub("=+$", "")
    b64 = b64:gsub("%+", "-"):gsub("/", "_")
    return b64
end

local function base64url_decode(s)
    if not s then return nil end
    -- Re-add padding, swap chars back
    local b64 = s:gsub("-", "+"):gsub("_", "/")
    local pad = (4 - #b64 % 4) % 4
    if pad > 0 then b64 = b64 .. string.rep("=", pad) end
    return ez.crypto.base64_decode(b64)
end

-- Parse a URL query string ("k=A&n=Bob") into a table.
local function parse_qs(qs)
    local t = {}
    for pair in qs:gmatch("([^&]+)") do
        local k, v = pair:match("^([^=]+)=(.*)$")
        if k then t[k] = url_decode(v) end
    end
    return t
end

local function hex_to_bytes(hex)
    return ez.crypto.hex_to_bytes(hex)
end

-- 8 hardware-random bytes (esp_fill_random). Used as the invite's
-- single-use id and to derive its per-invite AES key, and as a salt for
-- encrypted GPS shares.
local function random_nonce()
    return ez.crypto.random_bytes(NONCE_SIZE)
end

-- =========================================================================
-- Public API
-- =========================================================================

--- Kept as a no-op so existing boot.lua / call sites remain valid. The
--- redeemed-invite set is read from INVITE_USED_PATH on demand.
--- @function init()
function sharing.init()
end

--- Encode a contact pubkey + display name into a share URL. No
--- encryption: the pubkey is broadcast in every ADVERT anyway.
--- @function encode_contact(pub_key_hex, name)
function sharing.encode_contact(pub_key_hex, name)
    if not pub_key_hex or #pub_key_hex ~= PUBKEY_HEX_LEN then return nil end
    local url = URL_PREFIX .. CONTACT_VERB .. "?k=" .. pub_key_hex:lower()
    if name and name ~= "" then
        url = url .. "&n=" .. url_encode(name)
    end
    return url
end

-- Leading byte of the invite password slot when it carries a raw
-- 16-byte channel key instead of a password.
local RAW_KEY_MARK = "\0"

-- Unix time, or 0 when the clock is unset (before 2020).
local function now_unix()
    local t = ez.system.get_time_unix and ez.system.get_time_unix() or 0
    if not t or t < 1577836800 then return 0 end
    return t
end

local function u32le(n)
    return string.char(n & 0xFF, (n >> 8) & 0xFF, (n >> 16) & 0xFF, (n >> 24) & 0xFF)
end

local function read_u32le(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return a | (b << 8) | (c << 16) | (d << 24)
end

-- Derive the per-invite AES key and the MAC tag input key from the
-- 32-byte ECDH secret. See the file header for the construction.
local function invite_keys(secret, nonce)
    local k_enc = ez.crypto.hmac_sha256(secret, "ezinv2-enc" .. nonce)
    local k_mac = ez.crypto.hmac_sha256(secret, "ezinv2-mac")
    if not k_enc or not k_mac then return nil end
    return k_enc:sub(1, 16), k_mac
end

local function invite_tag(k_mac, issuer_pub, target_pub, nonce, expiry_bytes, ciphertext)
    local mac = ez.crypto.hmac_sha256(k_mac, "ezinv2" .. issuer_pub .. target_pub
        .. nonce .. expiry_bytes .. ciphertext)
    return mac and mac:sub(1, INVITE_TAG_SIZE)
end

-- Constant-time comparison of two equal-length strings.
local function same_bytes(a, b)
    if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then return false end
    local diff = 0
    for i = 1, #a do diff = diff | (a:byte(i) ~ b:byte(i)) end
    return diff == 0
end

--- Encode a channel name + password into a join/v2 invite URL for one
--- recipient. Returns the URL on success, or (nil, "reason") on failure
--- (recipient unknown, channel too long, no shared secret, clock unset).
---
--- Body = [name_len:1][name][pwd_len:1][password], zero-padded to 16
--- bytes and AES-128-ECB encrypted under a per-nonce key; the token is
--- nonce(8) || expiry(4 LE) || ciphertext || tag(8). The invite expires
--- `sharing.INVITE_TTL` seconds after the sender's clock, so the clock
--- must be set before sending.
---
--- Raw-key channels (joined by their 128-bit key, no password) pass
--- `raw_key` (16 bytes) instead of a password. The password slot then
--- carries 0x00 followed by the key: a typed password never contains a
--- NUL byte, so decode_channel_invite can tell the two apart.
--- @function encode_channel_invite(recipient_pub_key_hex, channel_name, channel_password, raw_key)
function sharing.encode_channel_invite(recipient_pub_key_hex, channel_name, channel_password, raw_key)
    if (not channel_password or channel_password == "")
            and type(raw_key) == "string" and #raw_key == 16 then
        channel_password = RAW_KEY_MARK .. raw_key
    end
    if not recipient_pub_key_hex or #recipient_pub_key_hex ~= PUBKEY_HEX_LEN then
        return nil, "invalid recipient"
    end
    if not channel_name or channel_name == "" then return nil, "missing channel name" end
    if not channel_password or channel_password == "" then return nil, "channel has no password" end

    if #channel_name > 80 or #channel_password > 80 then
        return nil, "channel name/password too long"
    end

    local body = string.char(#channel_name) .. channel_name
        .. string.char(#channel_password) .. channel_password
    if #body > INVITE_BODY_MAX then
        return nil, "name + password too long for one URL"
    end

    local now = now_unix()
    if now == 0 then return nil, "set the clock before sending invites" end

    -- Pad to AES-128 block boundary with zero bytes; the redeemer
    -- recovers the exact lengths from the embedded length prefixes,
    -- so trailing zero bytes are unambiguous.
    local rem = #body % AES_BLOCK_SIZE
    if rem ~= 0 then body = body .. string.rep("\0", AES_BLOCK_SIZE - rem) end

    local recipient_pub = hex_to_bytes(recipient_pub_key_hex)
    if not recipient_pub or #recipient_pub ~= 32 then return nil, "bad recipient key" end
    local issuer_pub = hex_to_bytes(ez.mesh.get_public_key_hex() or "")
    if not issuer_pub or #issuer_pub ~= 32 then return nil, "own key unavailable" end

    local secret = ez.mesh.calc_shared_secret(recipient_pub)
    if not secret or #secret ~= 32 then return nil, "shared secret unavailable" end

    local nonce = random_nonce()
    if not nonce or #nonce ~= NONCE_SIZE then return nil, "random source failed" end
    local k_enc, k_mac = invite_keys(secret, nonce)
    if not k_enc then return nil, "key derivation failed" end

    local ciphertext = ez.crypto.aes128_ecb_encrypt(k_enc, body)
    if not ciphertext then return nil, "encrypt failed" end

    local expiry = u32le(now + sharing.INVITE_TTL)
    local tag = invite_tag(k_mac, issuer_pub, recipient_pub, nonce, expiry, ciphertext)
    if not tag then return nil, "mac failed" end
    local token = base64url_encode(nonce .. expiry .. ciphertext .. tag)
    return URL_PREFIX .. INVITE_VERB .. "?t=" .. token
end

--- Encode a reaction into a share URL. `msg_hash` is the raw 4-byte
--- digest produced by services.reactions.compute_msg_hash (hex-encoded
--- inline so the URL is plain ASCII), `emoji_index` is a 1..255 small
--- integer indexing into the reactions palette. Reaction URLs ride
--- inside a normal DM TXT_MSG to inherit flood routing, retries, and
--- ACKs; the receive side intercepts them in services.direct_messages
--- before the bubble lands in conversation history.
--- @function encode_reaction(msg_hash, emoji_index)
function sharing.encode_reaction(msg_hash, emoji_index)
    if not msg_hash or #msg_hash ~= 4 then return nil end
    if type(emoji_index) ~= "number"
            or emoji_index < 1 or emoji_index > 255 then
        return nil
    end
    local hex_hash = string.format("%02X%02X%02X%02X",
        msg_hash:byte(1), msg_hash:byte(2),
        msg_hash:byte(3), msg_hash:byte(4))
    return URL_PREFIX .. REACTION_VERB
        .. "?h=" .. hex_hash
        .. "&e=" .. tostring(emoji_index)
end

--- Encode a signal-test ping or reply. `kind` is "P" (ping) or "R"
--- (reply); nonce is the short hex string the tester uses to correlate
--- send to receive. The result rides through the normal DM path as
--- regular text but is recognised by the chat screens (and filtered
--- out of conversation views) via sharing.parse.
--- @function encode_sigt(kind, nonce)
function sharing.encode_sigt(kind, nonce)
    if kind ~= "P" and kind ~= "R" then return nil, "bad kind" end
    if not nonce or nonce == "" then return nil, "missing nonce" end
    -- The receive side restricts nonce charset on parse; keep
    -- emission to the same alphabet so the round-trip survives.
    if not nonce:match("^[A-Za-z0-9]+$") then return nil, "bad nonce" end
    return URL_PREFIX .. SIGT_VERB .. "?k=" .. kind .. "&n=" .. nonce
end

--- Encode the current unix time into a share URL.
--- @function encode_time()
function sharing.encode_time()
    local ts = ez.system.get_time_unix()
    if not ts or ts == 0 then return nil, "clock not set" end
    return URL_PREFIX .. TIME_VERB .. "?t=" .. tostring(ts)
end

--- Encode a delivery / read ACK URI. `msg_hash` is the 4-byte tag the
--- reactions service uses (sha256([sender_pub:32][timestamp:4 LE][text])
--- truncated). `kind` is sharing.ACK_DELIVERED or sharing.ACK_READ.
--- Wrapped in base64url so a non-ezOS receiver sees a normal clickable
--- link in their chat history instead of mystery bytes.
--- @function encode_ack(msg_hash, kind)
function sharing.encode_ack(msg_hash, kind)
    if not msg_hash or #msg_hash ~= 4 then return nil, "bad hash" end
    if kind ~= ACK_KIND_DELIVERED and kind ~= ACK_KIND_READ then
        return nil, "bad kind"
    end
    local payload = msg_hash .. string.char(kind)
    return URL_PREFIX .. ACK_VERB .. "?t=" .. base64url_encode(payload)
end

-- Expose the kind constants on the module table for ergonomic callers.
sharing.ACK_DELIVERED = ACK_KIND_DELIVERED
sharing.ACK_READ      = ACK_KIND_READ

-- Encode a (lat, lon) pair plus optional label as a plaintext share URL
-- suitable for channel posts. Channel members already see each other's
-- traffic in cleartext, so wrapping is pointless overhead. The label is
-- forwarded verbatim through the URL encoder; receivers must sanitize
-- to printable ASCII at render time (the on-device fonts only cover
-- 0x20..0x7E).
-- Round to nearest integer (half toward +inf). For lat/lon values that are
-- integer multiples of 1e-6 this is exact; for anything else the choice of
-- tie-break doesn't matter. Using a symmetric +/- 0.5 offset diverges at
-- exact negative boundaries (e.g. to_e6(-90.0) would yield -90000001), so
-- the encoder's lat<-90 guard then rejects what should be a valid value.
local function to_e6(v)
    return math.floor(v * 1e6 + 0.5)
end

--- Build a public-coordinate GPS share URL for decimal lat/lon and optional label. Return URL or nil, error.
--- @function encode_gps_channel(lat, lon, label)
function sharing.encode_gps_channel(lat, lon, label)
    if type(lat) ~= "number" or type(lon) ~= "number" then
        return nil, "missing coords"
    end
    if lat < -90 or lat > 90 or lon < -180 or lon > 180 then
        return nil, "coords out of range"
    end
    local url = URL_PREFIX .. GPS_VERB
        .. "?lat=" .. tostring(to_e6(lat))
        .. "&lon=" .. tostring(to_e6(lon))
    if label and label ~= "" then
        url = url .. "&n=" .. url_encode(label)
    end
    return url
end

-- Encode (lat, lon) + optional label as a DM-targeted share URL, encrypted
-- to the recipient via X25519 -> AES-128-ECB (same envelope shape as
-- channel invites). Blob = [lat_e6:4 LE i32][lon_e6:4 LE i32]
-- [label_len:1][label:N] padded to 16 bytes. The redeemer recovers the
-- exact label length from the embedded prefix, so trailing zero bytes
-- are unambiguous.
local function pack_i32_le(v)
    -- Low 32 bits as unsigned: `& 0xFFFFFFFF` is a no-op on the device's
    -- 32-bit integers and masks on 64-bit host Lua, so negative values
    -- and values above 2^31 both encode their two's-complement bits.
    return string.pack("<I4", (v or 0) & 0xFFFFFFFF)
end

local function unpack_i32_le(s, o)
    -- "<i4" is signed on both integer widths. The old `v - 0x100000000`
    -- only worked on the device by accident (the literal wraps to 0).
    return (string.unpack("<i4", s, o))
end

--- Build a recipient-sealed GPS share URL for hexadecimal recipient key, decimal lat/lon and optional label. Must run in a coroutine. Return URL or nil, error.
--- @function encode_gps_dm(recipient_pub_key_hex, lat, lon, label)
function sharing.encode_gps_dm(recipient_pub_key_hex, lat, lon, label)
    if not recipient_pub_key_hex or #recipient_pub_key_hex ~= PUBKEY_HEX_LEN then
        return nil, "invalid recipient"
    end
    if type(lat) ~= "number" or type(lon) ~= "number" then
        return nil, "missing coords"
    end
    if lat < -90 or lat > 90 or lon < -180 or lon > 180 then
        return nil, "coords out of range"
    end

    label = label or ""
    if #label > 32 then return nil, "label too long" end

    local body = pack_i32_le(to_e6(lat))
        .. pack_i32_le(to_e6(lon))
        .. string.char(#label) .. label
    if #body > GPS_BODY_MAX then
        return nil, "label too long for one URL"
    end

    local rem = #body % AES_BLOCK_SIZE
    if rem ~= 0 then body = body .. string.rep("\0", AES_BLOCK_SIZE - rem) end

    local recipient_pub = hex_to_bytes(recipient_pub_key_hex)
    if not recipient_pub or #recipient_pub ~= 32 then return nil, "bad recipient key" end

    local secret = ez.mesh.calc_shared_secret(recipient_pub)
    if not secret or #secret ~= 32 then return nil, "shared secret unavailable" end
    local key = secret:sub(1, 16)

    local ciphertext = ez.crypto.aes128_ecb_encrypt(key, body)
    if not ciphertext then return nil, "encrypt failed" end

    local nonce = random_nonce()
    local token = base64url_encode(nonce .. ciphertext)
    return URL_PREFIX .. GPS_VERB .. "?t=" .. token
end

-- Strip the title down to printable ASCII so the on-device fonts can
-- render it and url_encode doesn't blow up the URL with %XX runs of
-- multi-byte UTF-8. Anything outside 0x20..0x7E is dropped (not
-- replaced) so the trimmed string remains a tight fit for the URL.
local function cal_sanitize_title(s)
    if type(s) ~= "string" then return "" end
    s = s:gsub("[^\32-\126]", "")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if #s > CAL_TITLE_MAX then s = s:sub(1, CAL_TITLE_MAX) end
    return s
end

--- Encode an event/meetup share URL. ts is the unix start time, dur is
--- the duration in seconds (capped at 24h), title is required, lat/lon
--- are optional decimal degrees. Returns (url, nil) or (nil, reason).
---
--- The URL fits inside DM's MAX_TEXT=120 even at worst case: the prefix
--- and fixed keys take ~50 bytes, ts/dur up to ~25, lat/lon up to ~28,
--- leaving room for CAL_TITLE_MAX (32) ASCII title bytes (no
--- percent-encoding overhead because we restrict charset upstream).
--- @function encode_cal(ts, dur, title, lat, lon)
function sharing.encode_cal(ts, dur, title, lat, lon)
    ts = tonumber(ts)
    dur = tonumber(dur)
    if not ts or ts <= 0 then return nil, "missing start time" end
    if not dur or dur <= 0 then return nil, "missing duration" end
    if dur > CAL_DUR_MAX then return nil, "duration over 24h" end

    local now = ez.system.get_time_unix() or 0
    if now > 0 and math.abs(ts - now) > CAL_TS_WINDOW then
        return nil, "time outside +/-1y window"
    end

    local clean = cal_sanitize_title(title or "")
    if clean == "" then return nil, "missing title" end

    local parts = {
        "ts=" .. tostring(math.floor(ts)),
        "dur=" .. tostring(math.floor(dur)),
        "n=" .. url_encode(clean),
    }

    if lat ~= nil and lon ~= nil then
        local la = tonumber(lat)
        local lo = tonumber(lon)
        if la and lo and la >= -90 and la <= 90 and lo >= -180 and lo <= 180 then
            parts[#parts + 1] = "lat=" .. tostring(math.floor(la * 1e6))
            parts[#parts + 1] = "lon=" .. tostring(math.floor(lo * 1e6))
        end
    end

    return URL_PREFIX .. CAL_VERB .. "?" .. table.concat(parts, "&")
end

--- Parse arbitrary text and return a structured share descriptor if it
--- contains a recognised share URL, or nil otherwise. Looks for the
--- URL prefix anywhere in the text -- bubbles can have leading words
--- (e.g. "look at this https://ezme.sh/#...") and we still detect.
---
--- Returned shape:
---   { kind = "contact", pub_key_hex = "...", name = "..." }
---   { kind = "channel_invite", token = "<base64url>" }      (join/v2)
---   { kind = "channel_invite_v1" }                          (refused)
---   { kind = "time", timestamp = <unix_ts> }
---   { kind = "cal", timestamp, duration, title, lat?, lon? }
---   { kind = "sigt", sigt_kind = "P"|"R", nonce = "..." }
--- @function parse(text)
function sharing.parse(text)
    if not text or #text == 0 then return nil end

    local verb, qs = text:match("https://ezme%.sh/#([%w/]+)%?([^%s]+)")
    if not verb then return nil end
    local params = parse_qs(qs)

    if verb == CONTACT_VERB then
        local k = params.k
        if not k or #k ~= PUBKEY_HEX_LEN then return nil end
        if not k:match("^[0-9A-Fa-f]+$") then return nil end
        return {
            kind = "contact",
            pub_key_hex = k:upper(),
            name = params.n,
        }
    elseif verb == INVITE_VERB then
        if not params.t or params.t == "" then return nil end
        return {
            kind = "channel_invite",
            token = params.t,
        }
    elseif verb == INVITE_V1_VERB then
        -- Unauthenticated legacy format: surfaced only so the UI can
        -- explain why it cannot be accepted.
        return { kind = "channel_invite_v1" }
    elseif verb == TIME_VERB then
        local ts = tonumber(params.t)
        if not ts or ts < 1577836800 then return nil end  -- before 2020
        return {
            kind = "time",
            timestamp = ts,
        }
    elseif verb == ACK_VERB then
        if not params.t or params.t == "" then return nil end
        local raw = base64url_decode(params.t)
        if not raw or #raw < 5 then return nil end
        local ack_kind = raw:byte(5)
        if ack_kind ~= ACK_KIND_DELIVERED and ack_kind ~= ACK_KIND_READ then
            return nil
        end
        return {
            kind     = "ack",
            msg_hash = raw:sub(1, 4),
            ack_kind = ack_kind,
        }
    elseif verb == REACTION_VERB then
        local h = params.h
        if not h or #h ~= 8 or not h:match("^[0-9A-Fa-f]+$") then return nil end
        local e = tonumber(params.e)
        if not e or e < 1 or e > 255 or e ~= math.floor(e) then return nil end
        local msg_hash = hex_to_bytes(h)
        if not msg_hash or #msg_hash ~= 4 then return nil end
        return {
            kind        = "reaction",
            msg_hash    = msg_hash,
            emoji_index = e,
        }
    elseif verb == GPS_VERB then
        -- DM variant carries everything inside an opaque token; the
        -- channel variant exposes lat/lon plain. Receivers handle each
        -- via `decode_gps_dm` or by reading the fields directly.
        if params.t and params.t ~= "" then
            return { kind = "gps_dm", token = params.t }
        end
        local lat_e6_p = tonumber(params.lat)
        local lon_e6_p = tonumber(params.lon)
        if not lat_e6_p or not lon_e6_p then return nil end
        local lat = lat_e6_p / 1e6
        local lon = lon_e6_p / 1e6
        if lat < -90 or lat > 90 or lon < -180 or lon > 180 then return nil end
        return {
            kind = "gps",
            lat  = lat,
            lon  = lon,
            name = params.n,
        }
    elseif verb == CAL_VERB then
        local ts = tonumber(params.ts)
        local dur = tonumber(params.dur)
        local n = params.n
        if not ts or ts < 1577836800 then return nil end
        -- Enforce the +/-1y window on receive too, not just on encode.
        -- Without this a peer can craft a far-future ts that the user
        -- adds to reminders; reminders.tick() only prunes entries
        -- whose fire_done is set, which never happens for year-2286
        -- timestamps -- the queue fills up and never recovers.
        local _now = ez.system.get_time_unix() or 0
        if _now > 0 and math.abs(ts - _now) > CAL_TS_WINDOW then return nil end
        if not dur or dur <= 0 or dur > CAL_DUR_MAX then return nil end
        if not n or n == "" then return nil end
        -- Defensive: strip non-ASCII the sender may have smuggled in.
        -- Receivers display via the bitmap fonts so a stray UTF-8 byte
        -- would render as []. cal_sanitize_title also trims length, so
        -- a malicious peer can't blow up the bubble layout either.
        local title = cal_sanitize_title(n)
        if title == "" then return nil end
        local lat = tonumber(params.lat)
        local lon = tonumber(params.lon)
        local out = {
            kind = "cal",
            timestamp = math.floor(ts),
            duration = math.floor(dur),
            title = title,
        }
        -- Coordinates ride as int_e6 on the wire. Reject impossible
        -- values so an oversize int can't corrupt the bubble's "Show
        -- on map" hand-off.
        if lat and lon then
            local la = lat / 1e6
            local lo = lon / 1e6
            if la >= -90 and la <= 90 and lo >= -180 and lo <= 180 then
                out.lat = la
                out.lon = lo
            end
        end
        return out
    elseif verb == SIGT_VERB then
        local k = params.k
        local n = params.n
        if (k ~= "P" and k ~= "R") or not n or n == "" then return nil end
        if not n:match("^[A-Za-z0-9]+$") then return nil end
        -- r / s / h: how the responder heard the ping (RSSI dBm, SNR x10,
        -- hops). Sent by ezOS home nodes; absent from T-Deck replies.
        return {
            kind = "sigt",
            sigt_kind = k,
            nonce = n,
            up_rssi = tonumber(params.r),
            up_snr = tonumber(params.s) and tonumber(params.s) / 10 or nil,
            up_hops = tonumber(params.h),
        }
    end
    return nil
end

--- Decrypt an encrypted GPS share token from a known sender. Returns
--- { lat, lon, label } on success or (nil, "reason") on failure. Sender
--- key must match the recipient passed to encode_gps_dm so the same
--- shared secret resolves.
--- @function decode_gps_dm(token, sender_pub_key_hex)
function sharing.decode_gps_dm(token, sender_pub_key_hex)
    if not token or not sender_pub_key_hex
        or #sender_pub_key_hex ~= PUBKEY_HEX_LEN then
        return nil, "bad input"
    end

    local raw = base64url_decode(token)
    if not raw or #raw < NONCE_SIZE + AES_BLOCK_SIZE then
        return nil, "token too short"
    end
    if (#raw - NONCE_SIZE) % AES_BLOCK_SIZE ~= 0 then
        return nil, "token misaligned"
    end

    local ciphertext = raw:sub(NONCE_SIZE + 1)

    local sender_pub = hex_to_bytes(sender_pub_key_hex)
    if not sender_pub or #sender_pub ~= 32 then return nil, "bad sender key" end

    local secret = ez.mesh.calc_shared_secret(sender_pub)
    if not secret or #secret ~= 32 then return nil, "no shared secret" end
    local key = secret:sub(1, 16)

    local plaintext = ez.crypto.aes128_ecb_decrypt(key, ciphertext)
    if not plaintext or #plaintext < 9 then return nil, "decrypt failed" end

    local lat = unpack_i32_le(plaintext, 1) / 1e6
    local lon = unpack_i32_le(plaintext, 5) / 1e6
    if lat < -90 or lat > 90 or lon < -180 or lon > 180 then
        return nil, "coords out of range"
    end

    local label_len = plaintext:byte(9)
    if not label_len or 9 + label_len > #plaintext then
        return nil, "malformed label"
    end
    local label = label_len > 0 and plaintext:sub(10, 9 + label_len) or ""

    return { lat = lat, lon = lon, label = label }
end

--- True when a DM message is a protocol carrier that should not appear
--- in user-facing chat views. Currently only signal-test pings/replies
--- qualify; other share kinds (contact, channel invite, time) are
--- meant for the user to see as a card-style bubble.
---
--- This reads a stamped `msg.protocol` flag rather than re-parsing the
--- text every time. Stamping happens at the DM seam
--- (services/direct_messages.lua) under a scope predicate: the
--- signal_test service must be active (i.e. the signal-test screen is
--- open) for the recogniser to fire. That closes the silent-send
--- vector earlier revisions opened up -- a peer who hand-types
--- "https://ezme.sh/#sigt/v1?..." outside of an active test now
--- surfaces as a normal chat bubble (notification, unread badge,
--- conversation preview) because nothing stamped the flag. Legacy
--- "[SIGT]P/R <nonce>" history entries left over from before the URL
--- switch likewise show up as plain bubbles; users can delete them or
--- run the test screen's `p` shortcut to purge in bulk.
--- @function is_protocol_message(msg)
function sharing.is_protocol_message(msg)
    return msg ~= nil and msg.protocol == "sigt"
end

-- Load the redeemed-nonce table, dropping entries whose expiry passed.
local function load_used(now)
    local used, n = {}, 0
    local data = require("util.atomic_file").read(INVITE_USED_PATH)
    for hex, exp in (data or ""):gmatch("(%x+) (%d+)") do
        exp = tonumber(exp)
        if exp and (now == 0 or exp > now) and n < INVITE_USED_MAX then
            used[hex:lower()] = exp; n = n + 1
        end
    end
    return used
end

--- True when the invite with this nonce (hex) was already accepted on
--- this device.
--- @function is_invite_used(nonce_hex)
function sharing.is_invite_used(nonce_hex)
    if type(nonce_hex) ~= "string" then return false end
    return load_used(now_unix())[nonce_hex:lower()] ~= nil
end

--- Record a decoded invite as accepted so the same token is refused
--- afterwards. Keeps at most 64 unexpired entries, dropping the ones
--- closest to expiry first. Returns true when the record was written.
--- @function mark_invite_used(invite)
function sharing.mark_invite_used(invite)
    if type(invite) ~= "table" or type(invite.nonce_hex) ~= "string" then return false end
    local now = now_unix()
    local used = load_used(now)
    used[invite.nonce_hex:lower()] = invite.expires or (now + sharing.INVITE_TTL)
    local list = {}
    for hex, exp in pairs(used) do list[#list + 1] = { hex, exp } end
    table.sort(list, function(x, y) return x[2] > y[2] end)
    local lines = {}
    for i = 1, math.min(#list, INVITE_USED_MAX) do
        lines[i] = list[i][1] .. " " .. list[i][2]
    end
    return require("util.atomic_file").write(INVITE_USED_PATH, table.concat(lines, "\n") .. "\n")
end

--- Verify and decrypt a join/v2 channel-invite token from `sender_pub_key_hex`
--- addressed to this device. Returns { name, password } (or { name, key }
--- for a raw-key channel, key = 16 bytes) plus `nonce_hex` and `expires`
--- (unix) on success, or (nil, "reason") when the token is malformed,
--- the tag does not verify (forged, altered, or meant for someone else),
--- the invite expired, it was already accepted here, or the clock is
--- unset so expiry cannot be checked. Call mark_invite_used() after the
--- user accepts it.
--- @function decode_channel_invite(token, sender_pub_key_hex)
function sharing.decode_channel_invite(token, sender_pub_key_hex)
    if not token or not sender_pub_key_hex or #sender_pub_key_hex ~= PUBKEY_HEX_LEN then
        return nil, "bad input"
    end

    local raw = base64url_decode(token)
    local overhead = NONCE_SIZE + INVITE_EXPIRY_SIZE + INVITE_TAG_SIZE
    if not raw or #raw < overhead + AES_BLOCK_SIZE then return nil, "token too short" end
    if (#raw - overhead) % AES_BLOCK_SIZE ~= 0 then return nil, "token misaligned" end

    local nonce = raw:sub(1, NONCE_SIZE)
    local expiry_bytes = raw:sub(NONCE_SIZE + 1, NONCE_SIZE + INVITE_EXPIRY_SIZE)
    local ciphertext = raw:sub(NONCE_SIZE + INVITE_EXPIRY_SIZE + 1, #raw - INVITE_TAG_SIZE)
    local tag = raw:sub(#raw - INVITE_TAG_SIZE + 1)

    local sender_pub = hex_to_bytes(sender_pub_key_hex)
    if not sender_pub or #sender_pub ~= 32 then return nil, "bad sender key" end
    local own_pub = hex_to_bytes(ez.mesh.get_public_key_hex() or "")
    if not own_pub or #own_pub ~= 32 then return nil, "own key unavailable" end

    local secret = ez.mesh.calc_shared_secret(sender_pub)
    if not secret or #secret ~= 32 then return nil, "no shared secret" end
    local k_enc, k_mac = invite_keys(secret, nonce)
    if not k_enc then return nil, "key derivation failed" end

    local expect = invite_tag(k_mac, sender_pub, own_pub, nonce, expiry_bytes, ciphertext)
    if not same_bytes(expect, tag) then return nil, "invalid invite" end

    local expires = read_u32le(expiry_bytes, 1)
    local now = now_unix()
    if now == 0 then return nil, "clock not set" end
    if now >= expires then return nil, "invite expired" end

    local nonce_hex = ez.crypto.bytes_to_hex(nonce):lower()
    if sharing.is_invite_used(nonce_hex) then return nil, "invite already used" end

    local plaintext = ez.crypto.aes128_ecb_decrypt(k_enc, ciphertext)
    if not plaintext or #plaintext < 2 then return nil, "decrypt failed" end

    local name_len = plaintext:byte(1)
    if not name_len or name_len == 0 or 1 + name_len + 1 > #plaintext then
        return nil, "malformed name"
    end
    local name = plaintext:sub(2, 1 + name_len)
    local pwd_len = plaintext:byte(2 + name_len)
    if not pwd_len or pwd_len == 0 or 2 + name_len + pwd_len > #plaintext then
        return nil, "malformed password"
    end
    local password = plaintext:sub(3 + name_len, 2 + name_len + pwd_len)

    local out = { name = name, nonce_hex = nonce_hex, expires = expires }
    if password:sub(1, 1) == RAW_KEY_MARK then
        if #password ~= 17 then return nil, "malformed key" end
        out.key = password:sub(2)
    else
        out.password = password
    end
    return out
end


--- @field ACK_DELIVERED
--- Delivery receipt kind constant.

--- @field ACK_READ
--- Read receipt kind constant.

return sharing
