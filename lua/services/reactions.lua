-- services/reactions: tiny-emoji reactions sent as ezOS META requests.
--
-- The payload is a sharing-service URL (`https://ezme.sh/#rxn/v1?h=...&e=...`)
-- carried in a MeshCore REQ (services/mesh_req, type 0xE3) via
-- dm.send(..., {meta = true}). REQ is relayed like a DM and encrypted the
-- same way, but stock clients never display it. Delivery is best effort.
--
-- On the receive side, the META handler in services.direct_messages calls
-- `reactions.try_handle_inbound`. If the text parses as a reaction URL
-- the reactions store is updated and a `chat/reaction` bus event fires;
-- the reaction surfaces as a footer pill on the target bubble (or as a
-- toast when the conversation isn't on top).
--
-- Storage shape (in-RAM, not persisted across reboots in v1):
--   reactions[target_pub_hex][target_msg_hash] = {
--       [sender_pub_hex] = emoji_index,
--   }
--
-- Lookup keys both ways:
--   * For an inbound DM you sent ("self bubble"), target_pub_hex is the
--     conversation partner -- the reaction comes FROM them and is ABOUT a
--     message you sent, so the bucket is indexed by their pubkey.
--   * For an inbound DM you received, the reaction (from you) goes into
--     the bucket indexed by your conversation partner -- same key.
--   * For your own outbound reaction, target_pub_hex is the partner.
--
-- target_msg_hash is `sha256([sender_pubkey:32][timestamp:4 LE][text])[:4]`.
-- Both peers can reproduce it: the original sender's pubkey is known to
-- both sides (it's in the conversation key on receive, our own pubkey on
-- self-sent). The fields fed to the hash are exactly the ones the bubble
-- carries; no extra metadata required.

local M = {}

local dm = require("services.direct_messages")
local sharing = require("services.sharing")

-- Reaction palette. The wire format (rxn/v1) carries the one-based index,
-- never the glyph, so these strings can change without breaking peers:
-- index 1 is still "thumbs up" to firmware that shows it as "+1". Keep the
-- order and meaning of existing entries; append new ones at the end (an
-- older peer ignores an index it doesn't know). Index 0 is reserved as
-- "unset" so we never send it. Every entry must have a glyph in the emoji
-- table (tools/gen_emoji.py); EMOJI_ASCII is the old text form, used
-- where emoji can't be drawn.
M.EMOJI_PALETTE = {
    [1] = "\u{1F44D}",          -- thumbs up        (was "+1")
    [2] = "\u{2764}\u{FE0F}",   -- red heart        (was "<3")
    [3] = "\u{1F600}",          -- grinning face    (was ":D")
    [4] = "\u{1F641}",          -- frowning face    (was ":(")
    [5] = "\u{1F60A}",          -- smiling eyes     (was "^_^")
    [6] = "\u{203C}\u{FE0F}",   -- double !!        (was "!!")
    [7] = "\u{2753}",           -- question mark    (was "??")
    [8] = "\u{1F44C}",          -- OK hand          (was "OK")
}

M.EMOJI_ASCII = { "+1", "<3", ":D", ":(", "^_^", "!!", "??", "OK" }

-- target_pub_hex -> target_msg_hash (raw 4 bytes) -> sender_pub_hex -> idx
local reactions = {}

-- Map a pubkey hex into the unique 32-byte bytestring used in the hash
-- input.
local function hex_to_bytes(hex)
    return ez.crypto.hex_to_bytes(hex)
end

local function pack_u32_le(v)
    -- Low 32 bits as unsigned: `& 0xFFFFFFFF` is a no-op on the device's
    -- 32-bit integers and masks on 64-bit host Lua, so negative values
    -- and values above 2^31 both encode their two's-complement bits.
    return string.pack("<I4", (v or 0) & 0xFFFFFFFF)
end

--- Stable 4-byte hash over the message's signed-by-the-original-sender
--- fields. Receivers can recompute the same hash without any extra wire
--- bits because the components (sender pubkey, timestamp, exact text)
--- are already present in their copy of the message.
--- @function compute_msg_hash(sender_pub_hex, timestamp, text)
function M.compute_msg_hash(sender_pub_hex, timestamp, text)
    if not sender_pub_hex or #sender_pub_hex ~= 64 then return nil end
    local pk = hex_to_bytes(sender_pub_hex)
    if not pk or #pk ~= 32 then return nil end
    local input = pk .. pack_u32_le(math.floor(timestamp or 0)) .. (text or "")
    local digest = ez.crypto.sha256(input)
    if not digest or #digest < 4 then return nil end
    return digest:sub(1, 4)
end

-- Map raw 4-byte hash to a stable hex key for the inner table -- using
-- raw bytes as Lua table keys is fine but harder to inspect.
local function hex(h)
    if not h or #h ~= 4 then return nil end
    return string.format("%02X%02X%02X%02X",
        h:byte(1), h:byte(2), h:byte(3), h:byte(4))
end

-- Hard cap on distinct message hashes per peer bucket. try_handle_inbound
-- admits any ADVERT-cached peer (not just explicit contacts), so a single
-- misbehaving node could otherwise flood the table with randomised h=
-- values and OOM the device. 50 is well above any realistic conversation
-- and turns the OOM vector into a bounded "we ignore further hashes from
-- this peer this session" failure.
local MAX_HASHES_PER_PEER = 50

-- Record a (sender, target_msg, emoji) tuple. Posting the same emoji
-- from the same sender is a no-op (idempotent); posting a different
-- emoji replaces the previous one (the receiver only sees the latest).
local function record(target_pub_hex, target_msg_hash, sender_pub_hex, emoji_index)
    if not target_pub_hex or not sender_pub_hex then return end
    if not target_msg_hash or #target_msg_hash ~= 4 then return end
    if not M.EMOJI_PALETTE[emoji_index] then return end

    local target_bucket = reactions[target_pub_hex]
    if not target_bucket then
        target_bucket = {}
        reactions[target_pub_hex] = target_bucket
    end

    local hex_key = hex(target_msg_hash)
    local per_msg = target_bucket[hex_key]
    if not per_msg then
        -- Cap distinct hashes per peer before allocating. Counts both
        -- live and previously-allocated entries (Lua tables don't free
        -- on key removal anyway).
        local count = 0
        for _ in pairs(target_bucket) do count = count + 1 end
        if count >= MAX_HASHES_PER_PEER then return end
        per_msg = {}
        target_bucket[hex_key] = per_msg
    end

    per_msg[sender_pub_hex] = emoji_index
end

--- Returns the per-message reactions table or nil. Map is keyed by sender
--- pubkey hex (so callers can render counts + de-duplicate by sender).
--- @function get_for(target_pub_hex, target_msg_hash)
function M.get_for(target_pub_hex, target_msg_hash)
    if not target_pub_hex or not target_msg_hash then return nil end
    local target_bucket = reactions[target_pub_hex]
    if not target_bucket then return nil end
    return target_bucket[hex(target_msg_hash)]
end

--- Render the per-message reactions as a "compressed" view: a list of
--- { emoji, count, senders } entries sorted by descending count so the
--- most-popular reaction paints first. Returns an empty list for no
--- reactions (so callers don't have to special-case).
--- @function compress(target_pub_hex, target_msg_hash)
function M.compress(target_pub_hex, target_msg_hash)
    local per_msg = M.get_for(target_pub_hex, target_msg_hash)
    if not per_msg then return {} end
    local counts = {}      -- emoji_index -> count
    local senders = {}     -- emoji_index -> list of sender_pub_hex
    for sender, idx in pairs(per_msg) do
        counts[idx] = (counts[idx] or 0) + 1
        senders[idx] = senders[idx] or {}
        senders[idx][#senders[idx] + 1] = sender
    end
    local out = {}
    for idx, count in pairs(counts) do
        out[#out + 1] = {
            emoji_index = idx,
            emoji       = M.EMOJI_PALETTE[idx],
            count       = count,
            senders     = senders[idx],
        }
    end
    table.sort(out, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return a.emoji_index < b.emoji_index
    end)
    return out
end

--- Send a reaction to `target_pub_hex` about the message whose hash is
--- `target_msg_hash`. The reaction goes out as an ezOS META request
--- (multi-hop, end-to-end encrypted, best effort). The local record is updated synchronously so the UI can refresh without
--- waiting on the radio.
--- @function send(target_pub_hex, target_msg_hash, emoji_index)
function M.send(target_pub_hex, target_msg_hash, emoji_index)
    if not target_pub_hex or not target_msg_hash then return false end
    if not M.EMOJI_PALETTE[emoji_index] then return false end

    local url = sharing.encode_reaction(target_msg_hash, emoji_index)
    if not url then return false end

    -- Optimistically reflect our own reaction locally so the user sees
    -- their tap immediately.
    local self_pub = ez.mesh.get_public_key_hex()
    if self_pub then
        record(target_pub_hex, target_msg_hash, self_pub, emoji_index)
        ez.bus.post("chat/reaction", {
            target_pub  = target_pub_hex,
            target_hash = target_msg_hash,
            sender_pub  = self_pub,
            emoji_index = emoji_index,
            is_self     = true,
        })
    end

    -- meta = true so the raw rxn/v1 URL doesn't show up as an
    -- outgoing text bubble on the sender's side; the optimistic
    -- record() above is the only local UI surface for our reaction.
    return dm.send(target_pub_hex, url, { meta = true })
end

--- Try to interpret an inbound DM text as a reaction. Called by
--- services.direct_messages before the bubble is stored. Returns true
--- when the text parsed as a reaction URL (and was recorded); in that
--- case direct_messages should NOT add it to conversation history.
--- A reaction "about" a message you sent is keyed by the sender of the
--- reaction (== the conversation partner). v1 only emits reactions for
--- the partner's bubbles you can see, so target_pub_hex == sender for
--- inbound reactions.
--- @function try_handle_inbound(sender_pub_hex, text, sender_name)
function M.try_handle_inbound(sender_pub_hex, text, sender_name)
    if not sender_pub_hex or not text then return false end
    local share = sharing.parse(text)
    if not share or share.kind ~= "reaction" then return false end
    -- Unknown index (forward-compat: a peer running newer firmware
    -- with palette entries we don't have yet). Fall through to the
    -- normal text-bubble path rather than silently dropping the DM.
    if not M.EMOJI_PALETTE[share.emoji_index] then return false end

    record(sender_pub_hex, share.msg_hash, sender_pub_hex, share.emoji_index)
    ez.bus.post("chat/reaction", {
        target_pub  = sender_pub_hex,
        target_hash = share.msg_hash,
        sender_pub  = sender_pub_hex,
        emoji_index = share.emoji_index,
        sender_name = sender_name,
        is_self     = false,
    })
    return true
end

local initialized = false
--- Initialize the reaction service once after sharing and direct_messages. Reactions are held in RAM.
--- @function init()
function M.init()
    if initialized then return end
    initialized = true
    -- Transport is dm.send{meta=true}; direct_messages owns the META
    -- request handler, so there is nothing to register here.
end


--- @bus chat/reaction
--- Reaction state updated locally or from a valid received carrier.
--- @payload {target_pub, target_hash, sender_pub, emoji_index, is_self, sender_name?}


--- @field EMOJI_PALETTE
--- Ordered reaction emoji (UTF-8); wire emoji_index is a one-based index into it, so older peers that show ASCII tokens stay compatible. Treat as read-only.

--- @field EMOJI_ASCII
--- ASCII form of each palette entry (same index), as older firmware displays it.

return M
