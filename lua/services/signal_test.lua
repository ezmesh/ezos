-- Signal tester: scoped responder + initiator for screens/tools/signal_test.
--
-- Not auto-installed at boot. The screen calls M.start() on on_enter and
-- M.stop() on on_exit, so the pingpong only runs while BOTH devices have
-- the tester open. That matches how the user wants to test: deliberate,
-- no background radio traffic, and nothing to clean up afterwards.
--
-- Both sides also need to have each other as contacts so ECDH can derive
-- a shared secret for the replies. The screen's contact picker enforces
-- this on the initiator side; the responder's DM / custom-packet
-- decryptors already fall back to "seen mesh node" if a contact isn't
-- present, but a contact is the reliable path and is what we recommend.
--
-- Transports
--   Direct (custom_packets SUBTYPE "SIGT")
--     Wire payload: [kind:1][nonce:N], kind='P' ping, kind='R' reply.
--     Sent as a zero-hop ezOS REQ (DIRECT with an empty path), which
--     no repeater relays, so the RSSI charted in this mode reflects raw
--     direct radio contact.
--   DM (TXT_MSG)
--     Text is a sharing URL: "https://ezme.sh/#sigt/v1?k=P&n=<nonce>"
--     for pings and "...?k=R&n=<nonce>" for replies. Goes through the
--     normal encrypted DM path, which WILL be forwarded by repeaters —
--     the chart then reflects last-hop RSSI, not end-to-end. The chat
--     screens filter these out of conversation views (the URL is a
--     protocol carrier, not user-readable chatter).
--
--   Flood (custom_packets SUBTYPE "SIGT", sent FLOOD)
--     Same frames as Direct, sent FLOOD with no stored path, scoped by
--     the contact's DM flood scope. The reply is FLOOD as well and
--     carries the hops and path the ping took (see on_custom_receive).
--
-- The `signal_test/sample` bus event fires with:
--   { mode, kind, pub_key_hex, nonce, rssi, snr, hops, path?, t_ms, name,
--     up_rssi?, up_snr?, up_hops?, up_path? }
-- path / up_path are lists of hex hop hashes (util.hop_path).
-- rssi/snr/hops describe how this device heard the packet; the up_*
-- fields are how the responder heard our ping, when it reports them.
-- regardless of which transport produced the reply, so the chart screen
-- can treat both modes uniformly.

local cp = require("services.custom_packets")
local sharing = require("services.sharing")
local hop_path = require("util.hop_path")

local M = {}

local SUBTYPE = "SIGT"
-- Legacy DM text format used before the ezme.sh URL switch. Kept so
-- purge_dm_history can still clean up stranded entries on devices
-- that upgraded mid-conversation, and so the inbound classifier
-- treats them as protocol traffic during an active test instead of
-- letting them resurface as chat bubbles.
local LEGACY_DM_PREFIX = "[SIGT]"
local LEGACY_PING_TAG = "P "
local LEGACY_PONG_TAG = "R "

local active    = false
local dm_sub_id = nil

-- Parse a DM body as a SIGT carrier. Accepts both the new ezme.sh
-- URL form emitted by sharing.encode_sigt and the legacy text form
-- ("[SIGT]P <nonce>" / "[SIGT]R <nonce>") so this firmware can sweep
-- and recognise pingpong entries that landed in history before the
-- URL change. Returns { kind, nonce } on a match or nil.
local function parse_dm(text)
    if type(text) ~= "string" or text == "" then return nil end
    local share = sharing.parse(text)
    if share and share.kind == "sigt" then
        return { kind = share.sigt_kind, nonce = share.nonce, up_rssi = share.up_rssi,
                 up_snr = share.up_snr, up_hops = share.up_hops }
    end
    if text:sub(1, #LEGACY_DM_PREFIX) == LEGACY_DM_PREFIX then
        local tag = text:sub(#LEGACY_DM_PREFIX + 1, #LEGACY_DM_PREFIX + 2)
        if tag == LEGACY_PING_TAG or tag == LEGACY_PONG_TAG then
            return {
                kind  = tag:sub(1, 1),
                nonce = text:sub(#LEGACY_DM_PREFIX + #LEGACY_PING_TAG + 1),
            }
        end
    end
    return nil
end

--- True when this device has the signal test screen open right now.
--- Used by direct_messages to decide whether a SIGT-shaped DM should
--- be stamped as a protocol carrier and hidden from the chat surface,
--- closing the silent-send vector where a peer could otherwise hand-
--- type a SIGT URL and have it disappear from the recipient's UI. The
--- predicate is scope-by-time-window rather than per-peer because the
--- responder side runs purely off incoming events and has no chosen
--- peer until the first ping arrives.
--- @function matches_protocol(msg)
function M.matches_protocol(msg)
    if not active then return false end
    if not msg or type(msg.text) ~= "string" then return false end
    return parse_dm(msg.text) ~= nil
end

-- Both kinds post a sample so BOTH peers chart a live RSSI trace:
--   P (ping)   -> responder side; RSSI is the incoming ping's reception
--   R (reply)  -> initiator side; RSSI is the incoming reply's reception
-- Both measure a radio link between the same two nodes; the values are
-- just sampled at different ends.
-- A reply's data may carry the responder's view of the ping after the
-- nonce: "R<nonce>;<rssi>;<snr x10>;<hops>[;<path>]", path in the
-- util.hop_path text form (flood replies; ezOS home nodes and T-Decks).
--
-- Flood mode: a ping that arrives FLOOD (route 0/1) is a flood-mode
-- ping. Its reply is a new REQ sent FLOOD too, never along a learned
-- route and never as a PATH return, so neither side learns or changes a
-- DM route. Flood replies are limited to one per sender per
-- FLOOD_REPLY_GAP_MS and wait FLOOD_REPLY_DELAY_MS so the repeaters'
-- re-broadcasts of the ping are over before the reply goes out.
local FLOOD_REPLY_GAP_MS   = 10000
local FLOOD_REPLY_DELAY_MS = 2500
local last_flood_reply = {}   -- [pub_hex lower] = millis

local function is_flood_route(rt) return rt == 0 or rt == 1 end

-- build_packet scope argument for floods to pub_key_hex: the per-contact
-- DM scope, so flood pings travel exactly where a DM to that peer would.
local function flood_scope_arg(pub_key_hex)
    local ok, dm = pcall(require, "services.direct_messages")
    if not ok or not dm.get_scope then return nil end
    return require("util.flood_scope").to_arg(dm.get_scope(pub_key_hex))
end

local function round(v) return math.floor((v or 0) + 0.5) end

--- Reply data for a ping heard with `meta`: "R<nonce>;rssi;snr10;hops"
--- plus ";<path>" when `with_path`. The path is cut to whole hops so the
--- data stays within `max_len` (custom_packets limit).
--- @function reply_data(nonce, meta, with_path, max_len)
function M.reply_data(nonce, meta, with_path, max_len)
    local base = string.format("R%s;%d;%d;%d", nonce, round(meta.rssi),
        round((meta.snr or 0) * 10), meta.hop_count or 0)
    if not with_path then return base end
    local list = hop_path.split(meta.path, meta.path_hash_size)
    local limit = max_len or 160
    while #list > 0 and #base + 1 + #hop_path.join(list) > limit do
        table.remove(list)
    end
    return base .. ";" .. hop_path.join(list)
end

--- Parse reply/ping data "<kind><nonce>[;rssi;snr10;hops[;path]]".
--- Returns { kind, nonce, up_rssi, up_snr, up_hops, up_path } or nil.
--- @function parse_data(data)
function M.parse_data(data)
    if type(data) ~= "string" or #data < 2 then return nil end
    local kind = data:sub(1, 1)
    if kind ~= "P" and kind ~= "R" then return nil end
    local nonce, extra = data:sub(2):match("^([^;]*);?(.*)$")
    if not nonce or nonce == "" then return nil end
    local r, sn, h, sep, rest = extra:match("^(-?%d+);(-?%d+);(%d+)(;?)(.*)$")
    local out = { kind = kind, nonce = nonce }
    if r then
        out.up_rssi, out.up_snr, out.up_hops = tonumber(r), tonumber(sn) / 10, tonumber(h)
        -- A path field, even an empty one (zero hops), marks a flood reply.
        if sep == ";" then out.up_path = hop_path.parse(rest) end
    end
    return out
end

local function on_custom_receive(sender_pub, data, meta)
    local d = M.parse_data(data)
    if not d then return end
    local flooded = is_flood_route(meta.route_type)
    local post_sample = function(k)
        ez.bus.post("signal_test/sample", {
            mode        = flooded and "flood" or "direct",
            kind        = k,
            pub_key_hex = sender_pub,
            nonce       = d.nonce,
            rssi        = meta.rssi,
            snr         = meta.snr,
            hops        = meta.hop_count,
            path        = hop_path.split(meta.path, meta.path_hash_size),
            up_rssi     = d.up_rssi,
            up_snr      = d.up_snr,
            up_hops     = d.up_hops,
            up_path     = d.up_path,
            name        = meta.name,
            t_ms        = ez.system.millis(),
        })
    end
    if d.kind == "R" then
        post_sample("R")
        return
    end
    post_sample("P")
    if not flooded then
        spawn(function()
            cp.send(sender_pub, SUBTYPE, M.reply_data(d.nonce, meta, false), { zero_hop = true })
        end)
        return
    end
    local key, now = sender_pub:lower(), ez.system.millis()
    local last = last_flood_reply[key]
    if last and now - last < FLOOD_REPLY_GAP_MS then return end
    last_flood_reply[key] = now
    local body = M.reply_data(d.nonce, meta, true)
    ez.system.set_timer(FLOOD_REPLY_DELAY_MS, function()
        spawn(function()
            cp.send(sender_pub, SUBTYPE, body, { flood = true, scope = flood_scope_arg(sender_pub) })
        end)
    end)
end

local function on_dm_message(_topic, msg)
    if not msg or msg.is_self then return end
    local parsed = parse_dm(msg.text)
    if not parsed then return end

    ez.bus.post("signal_test/sample", {
        mode        = "dm",
        kind        = parsed.kind,
        pub_key_hex = msg.sender_key,
        nonce       = parsed.nonce,
        rssi        = msg.rssi,
        snr         = msg.snr,
        hops        = msg.hop_count,
        up_rssi     = parsed.up_rssi,
        up_snr      = parsed.up_snr,
        up_hops     = parsed.up_hops,
        name        = msg.sender_name,
        t_ms        = ez.system.millis(),
    })

    if parsed.kind == "P" then
        local dm = require("services.direct_messages")
        local url = sharing.encode_sigt("R", parsed.nonce)
        if url then dm.send(msg.sender_key, url, { protocol = "sigt" }) end
    end
end

-- Install receive hooks. Each user (the Signal test screen, the coverage
-- walk) holds a named claim, and the hooks stay installed while any claim
-- is held, so one leaving cannot cut the other off. Claiming twice under
-- the same name is a no-op, so the screen can call start() from every
-- on_enter.
local claims = {}

--- Acquire responder ownership under the caller-supplied owner token and subscribe if needed.
--- @function start(owner)
function M.start(owner)
    claims[owner or "screen"] = true
    if active then return end
    active = true
    cp.register({
        id         = "signal_test",
        label      = "Signal Test",
        subtype    = SUBTYPE,
        on_receive = on_custom_receive,
    })
    dm_sub_id = ez.bus.subscribe("dm/message", on_dm_message)
    ez.log("[SignalTest] responder active")
end

--- Release owner; unsubscribe responders only when no owners remain.
--- @function stop(owner)
function M.stop(owner)
    claims[owner or "screen"] = nil
    if next(claims) ~= nil or not active then return end
    active = false
    cp.unregister(SUBTYPE)
    if dm_sub_id then
        ez.bus.unsubscribe(dm_sub_id)
        dm_sub_id = nil
    end
    ez.log("[SignalTest] responder stopped")
end

--- Return whether at least one responder owner is registered.
--- @function is_active()
function M.is_active()
    return active
end

-- Originator helpers. Callers generate a unique nonce per ping; the
-- sample event only carries that nonce back, so the caller correlates
-- send_ms to reply_ms for latency / loss tracking.

--- Send a RAW_CUSTOM signal probe to pub_key_hex with caller-supplied nonce. Spawns the send and returns nil.
--- @function ping_direct(pub_key_hex, nonce)
function M.ping_direct(pub_key_hex, nonce)
    spawn(function()
        cp.send(pub_key_hex, SUBTYPE, "P" .. nonce, { zero_hop = true })
    end)
end

--- Send a FLOOD signal probe (encrypted ezOS REQ) to pub_key_hex with
--- the caller's nonce. Never uses or stores a learned route; scoped by
--- the contact's DM flood scope. The reply comes back FLOOD with the
--- hops and path the ping took. Spawns the send and returns nil.
--- @function ping_flood(pub_key_hex, nonce)
function M.ping_flood(pub_key_hex, nonce)
    spawn(function()
        cp.send(pub_key_hex, SUBTYPE, "P" .. nonce, { flood = true, scope = flood_scope_arg(pub_key_hex) })
    end)
end

--- Send a DM signal probe URL to pub_key_hex with nonce; returns nil.
--- @function ping_dm(pub_key_hex, nonce)
function M.ping_dm(pub_key_hex, nonce)
    local dm = require("services.direct_messages")
    local url = sharing.encode_sigt("P", nonce)
    if url then dm.send(pub_key_hex, url, { protocol = "sigt" }) end
end

--- After a DM-mode run, the pings/replies sit in the regular DM history
--- with the peer. This sweeps them out so the operator's chat isn't
--- cluttered. Recognizes only strings parse_dm() accepts, so regular
--- chat text is untouched.
--- @function purge_dm_history(pub_key_hex)
function M.purge_dm_history(pub_key_hex)
    local dm = require("services.direct_messages")
    local h = dm.get_history(pub_key_hex)
    if not h then return 0 end
    local removed = 0
    for i = #h, 1, -1 do
        if parse_dm(h[i].text) then
            dm.delete_message(pub_key_hex, i)
            removed = removed + 1
        end
    end
    return removed
end


--- @bus signal_test/sample
--- Direct or DM probe response received.
--- @payload {mode="direct"|"dm"|"flood", kind="P"|"R", pub_key_hex, nonce, rssi, snr, hops, path?, up_rssi?, up_snr?, up_hops?, up_path?, name, t_ms}

return M
