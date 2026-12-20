-- Sharing service
-- Encodes contact and channel-invite share URLs that ride inside DM
-- text bubbles, and provides the receive-side parser + redeem flow.
--
-- URL formats:
--
-- ```text
--   https://ezme.sh/#add/v1?k=<64-hex pubkey>&n=<urlencoded name>
--   https://ezme.sh/#join/v1?t=<base64url(nonce8 || aes128_ecb(secret, blob))>
--   https://ezme.sh/#time/v1?t=<unix>
--   https://ezme.sh/#rxn/v1?h=<8-hex msg_hash>&e=<emoji_index>
--   https://ezme.sh/#gps/v1?lat=<e6>&lon=<e6>&n=<urlencoded label>    (channel)
--   https://ezme.sh/#gps/v1?t=<base64url(nonce8 || aes128_ecb(secret, blob))> (DM)
--   https://ezme.sh/#cal/v1?ts=<unix>&dur=<secs>&n=<title>[&lat=<e6>&lon=<e6>]
--   https://ezme.sh/#sigt/v1?k=<P|R>&n=<nonce hex>
--   https://ezme.sh/#vm/v1?i=<8-hex memo id>&d=<secs>               (voice memo)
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
-- Channel invites are encrypted to the recipient's identity using the
-- same X25519 shared secret the DM service uses, so a leaked URL is
-- useless to anyone other than the intended recipient. There's no
-- single-use nonce check on top of that -- it added no real security
-- (the encryption already gates "who can read this") and traded UX
-- away: joining and later leaving the channel made the bubble look
-- dead, even though the user would happily rejoin via the same
-- (still valid) password. The 8-byte nonce field stays in the wire
-- format so each invite encrypts to different ciphertext, but the
-- receive side doesn't track redemption.
--
-- Contact shares carry the sender's-known pubkey in plaintext; pubkeys
-- are public-by-design (every advert puts them on the air), so wrapping
-- them adds no security and would just bloat the URL.

local sharing = {}

local URL_PREFIX = "https://ezme.sh/#"
local CONTACT_VERB = "add/v1"
local INVITE_VERB = "join/v1"
local TIME_VERB = "time/v1"
local ACK_VERB = "ack/v1"
local REACTION_VERB = "rxn/v1"
local GPS_VERB = "gps/v1"
local CAL_VERB = "cal/v1"
local SIGT_VERB = "sigt/v1"
local VOICE_VERB = "vm/v1"

-- Longest voice memo a receiver will render, in seconds. Matches the
-- sender cap in services/voice_memo.lua with headroom.
local VOICE_DUR_MAX = 60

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

-- Build the 8-byte nonce that prefixes the ciphertext. Since we no
-- longer track redemption, the only job is to make repeat invites for
-- the same channel produce different tokens (otherwise re-sharing the
-- same channel would emit byte-identical URLs and chat dedup would
-- collapse them). esp_fill_random gives us 8 hardware-seeded bytes
-- directly, so the prior SHA-256 wrap of millis() + math.random + our
-- pubkey is no longer needed.
local function random_nonce()
    return ez.crypto.random_bytes(NONCE_SIZE)
end

-- =========================================================================
-- Public API
-- =========================================================================

--- Kept as a no-op so existing boot.lua / call sites remain valid.
--- Earlier revisions loaded a persisted nonce-redemption set; that's
--- gone now (see header).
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

--- Encode a channel name + password into an invite URL targeted at a
--- specific recipient. Returns the URL on success, or (nil, "reason")
--- on failure (recipient unknown, channel too long, no shared secret).
---
--- The encrypted token = nonce(8) || AES-128-ECB(secret_with_recipient,
--- [name_len:1][name][pwd_len:1][password] padded to 16 bytes). Anyone
--- who picks up the URL but doesn't share an ECDH secret with the
--- sender (i.e. anyone other than the intended recipient) cannot
--- decrypt the token.
--- @function encode_channel_invite(recipient_pub_key_hex, channel_name, channel_password)
function sharing.encode_channel_invite(recipient_pub_key_hex, channel_name, channel_password)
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

    -- Pad to AES-128 block boundary with zero bytes; the redeemer
    -- recovers the exact lengths from the embedded length prefixes,
    -- so trailing zero bytes are unambiguous.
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
    v = v or 0
    if v < 0 then v = v + 0x100000000 end
    return string.char(v & 0xFF, (v >> 8) & 0xFF,
                       (v >> 16) & 0xFF, (v >> 24) & 0xFF)
end

local function unpack_i32_le(s, o)
    local b1, b2, b3, b4 = s:byte(o, o + 3)
    local v = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
    if v >= 0x80000000 then v = v - 0x100000000 end
    return v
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

--- Encode a voice-memo announcement. The audio itself travels as a file
--- transfer named vm_<id>.ezvm; this URL is the chat bubble that points
--- at it. `id_hex` is 8 lowercase hex chars, `dur_s` whole seconds.
--- @function encode_voice(id_hex, dur_s)
function sharing.encode_voice(id_hex, dur_s)
    if type(id_hex) ~= "string" or not id_hex:match("^%x%x%x%x%x%x%x%x$") then
        return nil, "bad memo id"
    end
    dur_s = tonumber(dur_s)
    if not dur_s or dur_s < 1 or dur_s > VOICE_DUR_MAX then
        return nil, "bad duration"
    end
    return URL_PREFIX .. VOICE_VERB .. "?i=" .. id_hex:lower()
        .. "&d=" .. tostring(math.floor(dur_s))
end

--- Parse arbitrary text and return a structured share descriptor if it
--- contains a recognised share URL, or nil otherwise. Looks for the
--- URL prefix anywhere in the text -- bubbles can have leading words
--- (e.g. "look at this https://ezme.sh/#...") and we still detect.
---
--- Returned shape:
---   { kind = "contact", pub_key_hex = "...", name = "..." }
---   { kind = "channel_invite", token = "<base64url>" }
---   { kind = "time", timestamp = <unix_ts> }
---   { kind = "cal", timestamp, duration, title, lat?, lon? }
---   { kind = "voice", id = "<8 hex>", duration = <secs> }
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
    elseif verb == VOICE_VERB then
        local id = params.i
        local dur = tonumber(params.d)
        if not id or not id:match("^%x%x%x%x%x%x%x%x$") then return nil end
        if not dur or dur < 1 or dur > VOICE_DUR_MAX then return nil end
        return { kind = "voice", id = id:lower(), duration = math.floor(dur) }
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

--- Decrypt a channel-invite token from a known sender. Returns the
--- recovered { name, password } on success, or (nil, "reason") on
--- cryptographic failure (bad pubkey, MAC fail, malformed plaintext).
--- The 8-byte nonce in the wire format is consumed but not exposed:
--- it exists to make every invite produce different ciphertext, not
--- to gate redemption.
--- @function decode_channel_invite(token, sender_pub_key_hex)
function sharing.decode_channel_invite(token, sender_pub_key_hex)
    if not token or not sender_pub_key_hex or #sender_pub_key_hex ~= PUBKEY_HEX_LEN then
        return nil, "bad input"
    end

    local raw = base64url_decode(token)
    if not raw or #raw < NONCE_SIZE + AES_BLOCK_SIZE then return nil, "token too short" end
    if (#raw - NONCE_SIZE) % AES_BLOCK_SIZE ~= 0 then return nil, "token misaligned" end

    -- Skip the nonce -- it's a uniqueness salt, not a redeem token.
    local ciphertext = raw:sub(NONCE_SIZE + 1)

    local sender_pub = hex_to_bytes(sender_pub_key_hex)
    if not sender_pub or #sender_pub ~= 32 then return nil, "bad sender key" end

    local secret = ez.mesh.calc_shared_secret(sender_pub)
    if not secret or #secret ~= 32 then return nil, "no shared secret" end
    local key = secret:sub(1, 16)

    local plaintext = ez.crypto.aes128_ecb_decrypt(key, ciphertext)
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

    return { name = name, password = password }
end


--- @field ACK_DELIVERED
--- Delivery receipt kind constant.

--- @field ACK_READ
--- Read receipt kind constant.

return sharing
