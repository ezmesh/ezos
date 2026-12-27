-- Channel message service
-- Manages joined channels, handles decryption, message storage, and persistence.

local channels = {}
local chat_ascii = require("util.chat_ascii")

-- Constants
local PREF_KEY = "joined_channels"  -- Preferences key for persistence

-- Per-channel preferences live under their own keys so the joined-list
-- format above (a single packed string) doesn't have to grow. NVS
-- caps key length at 15 characters, so the prefixes must be short
-- (`ch_h` / `ch_n`). A name that fits and has only letters and digits
-- after an optional leading '#' maps to "<prefix>_<name with # as _>".
-- Any other name (too long, or with characters the key cannot hold)
-- gets a truncated form plus a 4-hex hash of the full name, so two
-- such channels do not share settings. Keys written by older firmware
-- (plain truncation) are still read as a fallback.
local NVS_KEY_MAX = 15
local function legacy_pref_key(prefix, name)
    local sanitized = (name or ""):gsub("[^%w]", "_")
    local budget = NVS_KEY_MAX - #prefix - 1   -- 1 for the separator
    if budget < 1 then return prefix end       -- shouldn't happen
    if #sanitized > budget then
        sanitized = sanitized:sub(1, budget)
    end
    return prefix .. "_" .. sanitized
end

-- FNV-1a over the name, 16 bits as 4 hex digits. Masked every step so
-- 32-bit and 64-bit Lua builds agree.
local function name_hash4(name)
    local h = 0x811C9DC5
    for i = 1, #name do
        h = ((h ~ name:byte(i)) * 0x01000193) & 0xFFFFFFFF
    end
    return string.format("%04x", (h ~ (h >> 16)) & 0xFFFF)
end

local function pref_key(prefix, name)
    name = name or ""
    local body = name:gsub("^#", "", 1)
    local budget = NVS_KEY_MAX - #prefix - 1
    if not body:find("[^%w]") and #name <= budget then
        return legacy_pref_key(prefix, name)
    end
    local sanitized = name:gsub("[^%w]", "_")
    return prefix .. "_" .. sanitized:sub(1, budget - 4) .. name_hash4(name)
end

-- Read a per-channel pref, falling back to the key older firmware used.
local function get_channel_pref(prefix, name, default)
    if not (ez.storage and ez.storage.get_pref) then return default end
    local v = ez.storage.get_pref(pref_key(prefix, name), nil)
    if v == nil or v == "" then
        local old = legacy_pref_key(prefix, name)
        if old ~= pref_key(prefix, name) then v = ez.storage.get_pref(old, nil) end
    end
    if v == nil then return default end
    return v
end

-- History limit options + lookup helpers. The actual setter that mutates
-- live history lives further down (after `history` is declared);
-- store_message references the getter via the local below.
local HISTORY_OPTIONS = { 0, 50, 200, 500, 1000 }
local NOTIFY_MODES    = { "all", "mentions", "none" }
local function default_history_limit(name)
    if name == "#Public" then return 50 end
    return 200
end
local function get_history_limit(name)
    local raw = get_channel_pref("ch_h", name, nil)
    if raw == nil or raw == "" then return default_history_limit(name) end
    local n = tonumber(raw)
    if not n or n < 0 then return default_history_limit(name) end
    return math.floor(n)
end
local function default_notify_mode(name)
    if name == "#Public" then return "mentions" end
    return "all"
end

-- State
--   key    -- 16-byte AES-128 key (the actual cipher key)
--   secret -- 32-byte HMAC key. MeshCore stores GroupChannel.secret as
--             uint8_t[PUB_KEY_SIZE=32] and HMACs over the full 32 bytes
--             (Utils::encryptThenMAC). For 128-bit channel keys the
--             upper 16 bytes are zero, which we mirror here so wire
--             format stays compatible with the reference firmware.
-- raw_key is true for channels joined by their 128-bit key (stock
-- MeshCore share format) instead of a password; password is nil then.
local joined = {}       -- { [name] = { key=16B, secret=32B, hash=int, hidden=bool, password=str|nil, raw_key=bool } }
local channel_key = require("util.channel_key")
local history = {}      -- { [name] = { messages... } }
local unread = {}       -- { [name] = count }
local initialized = false

local MAC_SIZE = 2
local AES_BLOCK_SIZE = 16

local function pack_u32le(v)
    return string.char(v % 256,
                       math.floor(v / 256) % 256,
                       math.floor(v / 65536) % 256,
                       math.floor(v / 16777216) % 256)
end

-- Expand a 16-byte channel key into the 32-byte secret MeshCore HMACs
-- against. MeshCore::Utils::encryptThenMAC keys HMAC-SHA256 with
-- PUB_KEY_SIZE=32 bytes; 128-bit channel keys live in the lower half
-- with zero padding above.
local function key_to_secret(key)
    return key .. string.rep('\0', 32 - #key)
end

-- Track running signal-quality ranges across collapsed duplicates so
-- the bubble's context menu can show e.g. "RSSI: -110..-90 dBm" instead
-- of just the most recent value. Called both when a fresh msg first
-- lands (seed from its own values) and when a duplicate is folded in
-- (extend the range).
local function fold_signal(target, src)
    if src.rssi then
        target.rssi_min = math.min(target.rssi_min or src.rssi, src.rssi)
        target.rssi_max = math.max(target.rssi_max or src.rssi, src.rssi)
    end
    if src.snr then
        target.snr_min = math.min(target.snr_min or src.snr, src.snr)
        target.snr_max = math.max(target.snr_max or src.snr, src.snr)
    end
    if src.hop_count then
        target.hops_min = math.min(target.hops_min or src.hop_count, src.hop_count)
        target.hops_max = math.max(target.hops_max or src.hop_count, src.hop_count)
    end
end

-- Re-send folding. Some MeshCore clients repeat a channel message by
-- adding one more trailing space to the sender name, with a new
-- timestamp, so repeaters do not drop the copy as a duplicate. A copy
-- with the same sender and text (trailing whitespace ignored, sender
-- names are stripped on receive) whose timestamp is within FOLD_WINDOW
-- seconds of an earlier message joins that message: `sent` counts the
-- transmissions and `copies` keeps up to COPY_CAP records of them
-- ({ ts, rx, rssi, snr, hops }, first transmission first). The home hub
-- applies the same rule (server/homehub fold_messages).
local FOLD_WINDOW = 1800
local FOLD_SCAN = 32     -- how many recent messages a re-send may join
local COPY_CAP = 8

local function rstrip(s) return ((s or ""):gsub("%s+$", "")) end

-- Our wall clock (unix seconds), nil when unavailable.
local function now_unix()
    return ez.system and ez.system.get_time_unix and ez.system.get_time_unix() or nil
end

local function copy_record(m)
    return { ts = m.timestamp, rx = now_unix(), rssi = m.rssi, snr = m.snr, hops = m.hop_count }
end

-- The earlier message `msg` re-sends, or nil.
local function find_resend_group(h, msg)
    if not msg.timestamp or msg.is_self then return nil end
    local text = rstrip(msg.text)
    for i = #h, math.max(1, #h - FOLD_SCAN + 1), -1 do
        local g = h[i]
        if g.timestamp and math.abs(msg.timestamp - g.timestamp) <= FOLD_WINDOW
                and g.sender_name == msg.sender_name and (g.is_self or false) == (msg.is_self or false)
                and rstrip(g.text) == text then
            return g
        end
    end
    return nil
end

-- Folds `msg` into group `g` (see FOLD_WINDOW). A relay copy of a
-- transmission already recorded only extends the signal range.
local function fold_resend(g, msg)
    if not g.copies then
        g.copies = { { ts = g.timestamp, rx = g.rx, rssi = g.rssi, snr = g.snr, hops = g.hop_count } }
    end
    for _, c in ipairs(g.copies) do
        if c.ts == msg.timestamp then
            fold_signal(g, msg)
            return
        end
    end
    g.sent = (g.sent or 1) + 1
    g.copies[#g.copies + 1] = copy_record(msg)
    -- Keep the first transmission and the newest ones.
    while #g.copies > COPY_CAP do table.remove(g.copies, 2) end
    fold_signal(g, msg)
end

-- Store a decoded message into history, grouping consecutive duplicates
-- and folding re-sends. Returns true when msg joined an earlier message.
-- scope_arg is assigned near set_scope; declared here so send() sees it.
local scope_arg
local schedule_history_save   -- defined with the persistence helpers below
local function store_message(channel_name, msg)
    if schedule_history_save then schedule_history_save(channel_name) end
    chat_ascii.message(msg)
    if not history[channel_name] then
        history[channel_name] = {}
    end
    local h = history[channel_name]

    -- Another relayed copy of the previous packet (same timestamp).
    local last = h[#h]
    if last and last.sender_name == msg.sender_name and last.text == msg.text
            and last.timestamp == msg.timestamp then
        last.count = (last.count or 1) + 1
        last.rssi = msg.rssi
        fold_signal(last, msg)
        return true
    end

    local g = find_resend_group(h, msg)
    if g then
        fold_resend(g, msg)
        return true
    end

    msg.rx = msg.rx or now_unix()
    msg.count = 1
    fold_signal(msg, msg)
    h[#h + 1] = msg
    -- Trim to max(limit, 1): with limit=0 ("None"), the chat screen
    -- still rebuilds from get_history() on the channel/message bus
    -- event, so we have to keep the just-added message around for at
    -- least the current frame. The next store_message call will
    -- evict it, matching the "no retention beyond the next message"
    -- intent. set_history_limit drains all the way down -- that's an
    -- explicit user action on pre-existing history.
    local limit = math.max(get_history_limit(channel_name), 1)
    while #h > limit do
        table.remove(h, 1)
    end
end

-- -------------------------------------------------------------------------
-- Encrypted history persistence (opt-in per channel, pref ch_p_<name>).
-- Stores are named "ch/<name>" in services/history_store; flash keeps the
-- newest FLASH_CAP messages (or fewer when the channel limit is lower),
-- the SD archive up to the channel limit.
-- -------------------------------------------------------------------------
local history_store = require("services.history_store")
local FLASH_CAP = 50
local SAVE_DELAY = 5000
local remove_channel_prefs   -- defined next to leave(); used there only
local save_timers = {}   -- [name] = timer id while a save is pending

local function store_name(name) return "ch/" .. name end

local function is_saved(name)
    return get_channel_pref("ch_p", name, "0") == "1"
end

local function save_history_now(name)
    local sname = store_name(name)
    if not is_saved(name) or not history_store.is_loaded(sname) then return end
    local h = history[name] or {}
    local list = {}
    for _, m in ipairs(h) do
        list[#list + 1] = {
            text = m.text, sender_name = m.sender_name, sender_key = m.sender_key,
            timestamp = m.timestamp, is_self = m.is_self, count = m.count,
            rssi = m.rssi, snr = m.snr, channel = m.channel, blocked = m.blocked,
            hop_count = m.hop_count, rx = m.rx, sent = m.sent, copies = m.copies,
        }
    end
    local lists = { msgs = list }
    history_store.save(sname, lists, nil,
        math.min(FLASH_CAP, get_history_limit(name)))
    -- The first save after an SD card appears merges the archive in.
    if #lists.msgs > #h then
        local limit = math.max(get_history_limit(name), 1)
        local merged = lists.msgs
        while #merged > limit do table.remove(merged, 1) end
        history[name] = merged
    end
end

schedule_history_save = function(name)
    if not is_saved(name) or save_timers[name] then return end
    save_timers[name] = ez.system.set_timer(SAVE_DELAY, function()
        save_timers[name] = nil
        save_history_now(name)
    end)
end

-- Load a saved channel's history, putting saved messages before any
-- that arrived while locked. No-op when not opted in or still locked.
local function load_history(name)
    if not is_saved(name) then return end
    local sname = store_name(name)
    if history_store.is_loaded(sname) then return end
    local data = history_store.load(sname)
    if not data then return end
    local list = {}
    for _, m in ipairs((data.lists and data.lists.msgs) or {}) do
        chat_ascii.message(m)
        list[#list + 1] = m
    end
    for _, m in ipairs(history[name] or {}) do list[#list + 1] = m end
    local limit = math.max(get_history_limit(name), 1)
    while #list > limit do table.remove(list, 1) end
    history[name] = list
end

-- Escaping for the joined-channel pref (same %XX scheme as contacts).
local function pref_escape(value)
    return (value:gsub("[%%|;%z]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function pref_unescape(value)
    return (value:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- Save joined channels to persistent storage (excludes #Public which is always present)
local function save_channels()
    local data = {}
    for name, info in pairs(joined) do
        if name ~= "#Public" then
            data[#data + 1] = {
                name = name,
                password = info.password,
                hidden = info.hidden or false,
                key_hex = info.raw_key and channel_key.to_hex(info.key) or nil,
            }
        else
            -- Only save hidden state for Public
            if info.hidden then
                data[#data + 1] = { name = "#Public", hidden = true }
            end
        end
    end
    -- Encode as simple string: "name|password|hidden;name|password|hidden;..."
    -- Raw-key channels add a fourth field and leave the password empty:
    -- "name||hidden|<32 hex key>". Password channels keep the original
    -- three-field form, so existing prefs load unchanged.
    --
    -- Version 2 starts with a "2" entry and %XX-escapes '%', '|', ';' and
    -- NUL in names and passwords, so a password or invite name holding a
    -- separator survives a reboot. The marker entry has no '|', so older
    -- firmware skips it; prefs without the marker are read unescaped.
    local parts = { "2" }
    for _, ch in ipairs(data) do
        local entry = pref_escape(ch.name or "") .. "|" .. pref_escape(ch.password or "")
            .. "|" .. (ch.hidden and "1" or "0")
        if ch.key_hex then entry = entry .. "|" .. ch.key_hex end
        parts[#parts + 1] = entry
    end
    ez.storage.set_pref(PREF_KEY, table.concat(parts, ";"))
end

-- Load joined channels from persistent storage
local function load_channels()
    local raw = ez.storage.get_pref(PREF_KEY, "")
    if raw == "" then return end
    local escaped = raw:sub(1, 2) == "2;" or raw == "2"
    for entry in raw:gmatch("[^;]+") do
        local name, password, hidden_str = entry:match("^([^|]*)|([^|]*)|([^|]*)$")
        local raw
        if not name then
            name, password, hidden_str, raw = entry:match("^([^|]*)|([^|]*)|([^|]*)|(%x+)$")
            raw = raw and channel_key.parse_hex(raw)
            if not raw then name = nil end
        end
        if name and escaped then
            name = pref_unescape(name)
            password = pref_unescape(password)
        end
        if name and name ~= "" and name ~= "#Public" then
            local key = raw or ez.crypto.derive_channel_key(password)
            local hash = ez.crypto.channel_hash(key)
            joined[name] = {
                key = key,
                secret = key_to_secret(key),
                hash = hash,
                password = (not raw) and password or nil,
                raw_key = raw ~= nil,
                hidden = hidden_str == "1",
            }
            if not history[name] then history[name] = {} end
            if not unread[name] then unread[name] = 0 end
        elseif name == "#Public" then
            -- Restore hidden state for Public
            if joined["#Public"] then
                joined["#Public"].hidden = hidden_str == "1"
            end
        end
    end
end

-- =========================================================================
-- Public API
-- =========================================================================

--- Join a channel. For Public, pass nil password.
--- @function join(name, password)
function channels.join(name, password)
    local key
    if name == "#Public" then
        key = ez.crypto.public_channel_key()
    else
        if not password or password == "" then return false end
        key = ez.crypto.derive_channel_key(password)
    end

    local hash = ez.crypto.channel_hash(key)
    joined[name] = {
        key = key,
        secret = key_to_secret(key),
        hash = hash,
        password = password,
        hidden = false,
    }
    if not history[name] then history[name] = {} end
    if not unread[name] then unread[name] = 0 end

    if name ~= "#Public" then
        save_channels()
    end

    ez.log("[Channels] Joined: " .. name .. " (hash=" .. hash .. ")")
    ez.bus.post("channel/list_changed", name)
    return true
end

--- Join a channel by its raw 16-byte AES key (the key itself, as
--- stock MeshCore apps share it; see util/channel_key for the hex
--- form). The key is stored as-is, no password is involved.
--- @function join_with_key(name, key)
function channels.join_with_key(name, key)
    if not name or name == "" or name == "#Public" then return false end
    if type(key) ~= "string" or #key ~= channel_key.KEY_LEN then return false end
    local hash = ez.crypto.channel_hash(key)
    joined[name] = {
        key = key,
        secret = key_to_secret(key),
        hash = hash,
        raw_key = true,
        hidden = false,
    }
    if not history[name] then history[name] = {} end
    if not unread[name] then unread[name] = 0 end
    save_channels()
    ez.log("[Channels] Joined by key: " .. name .. " (hash=" .. hash .. ")")
    ez.bus.post("channel/list_changed", name)
    return true
end

--- The channel's 128-bit key as 32 lowercase hex digits, the format
--- stock MeshCore apps and meshcore-cli use to share a channel.
--- Works for password and raw-key channels alike; nil if not joined.
--- @function get_key_hex(name)
function channels.get_key_hex(name)
    local info = joined[name]
    return info and channel_key.to_hex(info.key) or nil
end

--- True for a joined channel other than #Public (has a password or a
--- raw key), i.e. one that can be shared by invite.
--- @function is_private(name)
function channels.is_private(name)
    local info = joined[name]
    if not info or name == "#Public" then return false end
    return info.raw_key == true or (type(info.password) == "string" and #info.password > 0)
end

-- Per-channel pref prefixes, all built with pref_key(): history limit,
-- history-saving opt-in, notify mode and region scope. A new per-channel
-- pref must be added here so leave() and the orphan sweep remove it.
local CHANNEL_PREF_PREFIXES = { "ch_h", "ch_p", "ch_n", "ch_s" }

-- Set of pref keys owned by the currently joined channels, including
-- the legacy keys they still read (which older firmware could share
-- between channels); a key in this set must never be removed.
local function keys_in_use()
    local used = {}
    local function add(n)
        for _, prefix in ipairs(CHANNEL_PREF_PREFIXES) do
            used[pref_key(prefix, n)] = true
            used[legacy_pref_key(prefix, n)] = true
        end
    end
    for jname in pairs(joined) do add(jname) end
    add("#Public")
    return used
end

-- Remove a left channel's per-channel prefs. Must run after the channel
-- is dropped from `joined`. Keys still shared with another joined
-- channel (name truncation collision) are kept.
remove_channel_prefs = function(name)
    local used = keys_in_use()
    for _, prefix in ipairs(CHANNEL_PREF_PREFIXES) do
        for _, k in ipairs({ pref_key(prefix, name), legacy_pref_key(prefix, name) }) do
            if not used[k] then ez.storage.remove_pref(k) end
        end
    end
end

-- One-time sweep for per-channel prefs left behind by firmware whose
-- leave() only removed ch_p. Only keys of the exact form
-- "<prefix>_<rest>" for the prefixes above are considered, and any key
-- a joined channel (or #Public) maps to is kept.
local ORPHAN_SWEEP_PREF = "chpref_gc1"
local function sweep_orphan_prefs()
    if not (ez.storage.list_prefs and ez.storage.remove_pref) then return end
    if ez.storage.get_pref(ORPHAN_SWEEP_PREF, "0") == "1" then return end
    local used = keys_in_use()
    local ok, list = pcall(ez.storage.list_prefs)
    if not ok or type(list) ~= "table" then return end
    local removed = 0
    for _, e in ipairs(list) do
        local k = type(e) == "table" and e.key or e
        if type(k) == "string" and not used[k] then
            for _, prefix in ipairs(CHANNEL_PREF_PREFIXES) do
                if k:sub(1, #prefix + 1) == prefix .. "_" and #k > #prefix + 1 then
                    ez.storage.remove_pref(k)
                    removed = removed + 1
                    break
                end
            end
        end
    end
    ez.storage.set_pref(ORPHAN_SWEEP_PREF, "1")
    if removed > 0 and ez.log then
        ez.log("[channels] removed " .. removed .. " orphaned channel prefs")
    end
end

--- Leave/delete a channel (cannot delete Public)
--- @function leave(name)
function channels.leave(name)
    if name == "#Public" then return false end
    joined[name] = nil
    history[name] = nil
    unread[name] = nil
    if save_timers[name] then
        ez.system.cancel_timer(save_timers[name])
        save_timers[name] = nil
    end
    history_store.remove(store_name(name))
    remove_channel_prefs(name)
    save_channels()
    ez.bus.post("channel/list_changed", name)
    return true
end

--- Toggle hidden state for a channel
--- @function set_hidden(name, hidden)
function channels.set_hidden(name, hidden)
    if joined[name] then
        joined[name].hidden = hidden
        save_channels()
        ez.bus.post("channel/list_changed", name)
    end
end

--- Check if a channel exists
--- @function is_joined(name)
function channels.is_joined(name)
    return joined[name] ~= nil
end

--- Get info about a channel
--- @function get_info(name)
function channels.get_info(name)
    return joined[name]
end

--- Get message history for a channel
--- @function get_history(name)
function channels.get_history(name)
    return history[name] or {}
end

--- Get unread count for a channel
--- @function get_unread(name)
function channels.get_unread(name)
    return unread[name] or 0
end

--- Mark a channel as read
--- @function mark_read(name)
function channels.mark_read(name)
    unread[name] = 0
end

--- Send a text message to a channel. Builds the MeshCore GRP_TXT
--- plaintext ([ts:4 LE][type:1=0x00 plain][sender: text]), AES-encrypts
--- under the channel's 16-byte key, prepends a 2-byte HMAC truncation
--- (Utils::encryptThenMAC), and ships it via send_group_packet. The
--- bubble is also stored locally with is_self=true so the chat screen
--- can paint it immediately -- the wire packet itself isn't echoed back
--- (MeshCore filters our own path hash before posting), so without this
--- self-store the sender wouldn't see their own messages.
--- @function send(name, text, opts)
function channels.send(name, text, opts)
    local info = joined[name]
    if not info then return false end
    if not text or text == "" then return false end
    if not ez.mesh.is_initialized() then return false end

    local sender = ez.mesh.get_node_name() or "?"
    local content = sender .. ": " .. text

    -- Real time when known so receivers can render "x mins ago";
    -- unique per message so identical texts don't collide in seen
    -- tables (see src/mesh/wire_clock.h).
    local timestamp = ez.mesh.wire_time()

    local plaintext = pack_u32le(timestamp) .. string.char(0x00) .. content
    local rem = #plaintext % AES_BLOCK_SIZE
    if rem ~= 0 then
        plaintext = plaintext .. string.rep('\0', AES_BLOCK_SIZE - rem)
    end

    local ciphertext = ez.crypto.aes128_ecb_encrypt(info.key, plaintext)
    if not ciphertext or #ciphertext == 0 then return false end

    local mac = ez.crypto.hmac_sha256(info.secret, ciphertext):sub(1, MAC_SIZE)
    local data = mac .. ciphertext

    local sent = ez.mesh.send_group_packet(info.hash, data, scope_arg(name))
    if not sent then return false end

    if opts and opts.live then return true end

    local msg = {
        channel = name,
        sender_hash = ez.mesh.get_path_hash(),
        sender_name = sender,
        text = text,
        timestamp = timestamp,
        is_self = true,
    }
    store_message(name, msg)
    ez.bus.post("channel/message", msg)
    return true
end

--- Get ordered list of channel info for display
--- @function get_list()
function channels.get_list()
    local result = {}
    -- Public always first
    if joined["#Public"] then
        local info = joined["#Public"]
        local msgs = history["#Public"] or {}
        result[#result + 1] = {
            name = "#Public",
            hidden = info.hidden or false,
            unread = unread["#Public"] or 0,
            last_msg = msgs[#msgs],
            is_public = true,
        }
    end
    -- Other channels sorted by name
    local others = {}
    for name, _ in pairs(joined) do
        if name ~= "#Public" then
            others[#others + 1] = name
        end
    end
    table.sort(others)
    for _, name in ipairs(others) do
        local info = joined[name]
        local msgs = history[name] or {}
        result[#result + 1] = {
            name = name,
            hidden = info.hidden or false,
            unread = unread[name] or 0,
            last_msg = msgs[#msgs],
            is_public = false,
        }
    end
    return result
end

-- Per-channel history limit. 0 disables retention beyond the next
-- store_message call. Setting trims live history immediately so the
-- user sees the new cap without waiting for fresh traffic.
channels.HISTORY_OPTIONS = HISTORY_OPTIONS
--- Return retained messages per channel (default 50 for Public, 200 for private channels; 0 disables retention).
--- @function get_history_limit(name)
function channels.get_history_limit(name) return get_history_limit(name) end
--- Persist a nonnegative message limit and trim the current channel history.
--- @function set_history_limit(name, limit)
function channels.set_history_limit(name, limit)
    limit = tonumber(limit) or 0
    if limit < 0 then limit = 0 end
    ez.storage.set_pref(pref_key("ch_h", name), tostring(math.floor(limit)))
    local h = history[name]
    if h then
        while #h > limit do table.remove(h, 1) end
    end
    schedule_history_save(name)
end

--- True when the channel's history is saved (encrypted) across reboots.
--- @function is_history_saved(name)
function channels.is_history_saved(name) return is_saved(name) end

--- Opt a channel in or out of saved history. Turning it off deletes the
--- saved files; turning it on saves the current messages. Returns false
--- while the history key is locked.
--- @function set_history_saved(name, on)
function channels.set_history_saved(name, on)
    local sname = store_name(name)
    if on then
        if not history_store.available() then return false end
        ez.storage.set_pref(pref_key("ch_p", name), "1")
        load_history(name)
        save_history_now(name)
    else
        ez.storage.set_pref(pref_key("ch_p", name), "0")
        history_store.remove(sname)
    end
    return true
end

--- Delete a channel's messages from RAM, flash and SD.
--- @function clear_history(name)
function channels.clear_history(name)
    history[name] = {}
    unread[name] = 0
    if history_store.is_loaded(store_name(name)) then
        history_store.clear(store_name(name))
    else
        history_store.remove(store_name(name))
    end
    ez.bus.post("channel/list_changed", name)
end

--- Store name used by services/history_store for a channel.
--- @function history_store_name(name)
function channels.history_store_name(name) return store_name(name) end

-- Per-channel notification mode: "all" / "mentions" / "none". Read by
-- the boot-side channel/message subscriber that posts into
-- services.notifications. Defaults: "mentions" for #Public,
-- "all" for everything else.
channels.NOTIFY_MODES = NOTIFY_MODES
--- Return all, mentions or none for the named channel; default mentions for Public and all for private channels.
--- @function get_notify_mode(name)
function channels.get_notify_mode(name)
    local v = get_channel_pref("ch_n", name, nil)
    if v == "all" or v == "mentions" or v == "none" then return v end
    return default_notify_mode(name)
end
--- Persist all, mentions or none for the named channel; invalid modes are ignored.
--- @function set_notify_mode(name, mode)
function channels.set_notify_mode(name, mode)
    if mode ~= "all" and mode ~= "mentions" and mode ~= "none" then return end
    ez.storage.set_pref(pref_key("ch_n", name), mode)
end

-- Per-channel flood scope (MeshCore region), stored under ch_s_<name>
-- in the util.flood_scope form: "" (or unset) = the default region from
-- Settings > Radio, "*" = unscoped, otherwise a comma-separated region
-- list of which only the first entry is used on air.
--- Return the channel's stored scope: "" for the default region, "*" for unscoped, or a region list.
--- @function get_scope(name)
function channels.get_scope(name)
    local v = get_channel_pref("ch_s", name, nil)
    if type(v) ~= "string" then return "" end
    return v
end
--- Persist the channel's scope: "" = default region, "*" = unscoped, or region name(s). Returns false for an invalid name.
--- @function set_scope(name, scope)
function channels.set_scope(name, scope)
    local v = require("util.flood_scope").normalize(scope, ez.mesh.region_valid)
    if not v then return false end
    ez.storage.set_pref(pref_key("ch_s", name), v)
    return true
end
-- Scope argument for ez.mesh.send_group_packet: nil = default region.
scope_arg = function(name)
    return require("util.flood_scope").to_arg(channels.get_scope(name))
end

--- Initialize: set up group packet handler and join public channel
--- @function init()
function channels.init()
    if initialized then return end
    initialized = true

    -- Join the default public channel
    channels.join("#Public", nil)

    -- Load saved channels from storage
    load_channels()
    sweep_orphan_prefs()

    -- Saved histories load now, or after a passphrase unlock.
    local function load_all()
        for name in pairs(joined) do load_history(name) end
    end
    load_all()
    ez.bus.subscribe("identity/unlocked", load_all)
    ez.bus.subscribe("storage/sd_changed", function(_, d)
        if d and d.present then
            for name in pairs(joined) do schedule_history_save(name) end
        end
    end)

    -- Register the group packet callback to enable reception
    ez.mesh.on_group_packet(function(pkt)
        -- The 1-byte channel hash can collide; try the MAC of every
        -- joined channel with this hash, like upstream companion_radio
        -- (MyMesh.cpp searchChannelsByHash + the per-channel MAC loop).

        -- pkt.data wire format: [MAC:2][ciphertext:N*16]. MeshCore
        -- (Utils::MACThenDecrypt) authenticates with HMAC-SHA256 keyed
        -- by the channel's full 32-byte secret over the ciphertext, then
        -- truncates to 2 bytes; reject anything whose recomputed MAC
        -- doesn't match. Drops random AES-aligned noise that would
        -- otherwise be "decrypted" into garbage and stored as messages.
        if #pkt.data <= MAC_SIZE then return end
        local received_mac = pkt.data:sub(1, MAC_SIZE)
        local ciphertext = pkt.data:sub(MAC_SIZE + 1)
        if #ciphertext == 0 or #ciphertext % AES_BLOCK_SIZE ~= 0 then return end

        local target_name, target_info
        for name, info in pairs(joined) do
            if info.hash == pkt.channel_hash
                    and ez.crypto.hmac_sha256(info.secret, ciphertext):sub(1, MAC_SIZE)
                        == received_mac then
                target_name, target_info = name, info
                break
            end
        end
        if not target_name then return end

        local plaintext = ez.crypto.aes128_ecb_decrypt(target_info.key, ciphertext)
        if not plaintext or #plaintext == 0 then return end

        -- Strip trailing null bytes from AES padding
        plaintext = plaintext:gsub("\0+$", "")
        if #plaintext == 0 then return end

        -- MeshCore plaintext format: [timestamp:4][type:1][sendername: text]
        -- Minimum: 4 (timestamp) + 1 (type) + 3 (at least "x: y") = 8 bytes
        if #plaintext < 8 then return end

        -- Extract 4-byte timestamp (little-endian) and 1-byte type flag
        local b1, b2, b3, b4 = plaintext:byte(1, 4)
        local msg_timestamp = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
        local msg_type = plaintext:byte(5)
        local content = plaintext:sub(6)

        -- Parse "sendername: messagetext" from content
        local sender_name, text
        local colon_pos = content:find(": ", 1, true)
        local outer_sender
        if colon_pos then
            sender_name = content:sub(1, colon_pos - 1)
            outer_sender = sender_name
            text = content:sub(colon_pos + 2)
        else
            sender_name = nil
            text = content
        end

        if not text or text == "" then return end

        -- Handle room server relays: the text may contain a nested
        -- [timestamp:4][type:1][original_sender: original_text] structure.
        -- Detect by checking if text starts with 5+ bytes where byte 5
        -- is a valid type (0-2) followed by another "sender: text" pattern.
        if #text > 8 then
            local inner_type = text:byte(5)
            if inner_type and inner_type <= 2 then
                local inner_content = text:sub(6)
                local inner_colon = inner_content:find(": ", 1, true)
                if inner_colon and inner_colon <= 32 then
                    -- Check that the inner sender name is printable ASCII
                    local inner_sender = inner_content:sub(1, inner_colon - 1)
                    local printable = true
                    for i = 1, #inner_sender do
                        local c = inner_sender:byte(i)
                        if c < 0x20 or c > 0x7E then
                            printable = false
                            break
                        end
                    end
                    if printable and #inner_sender > 0 then
                        -- Unwrap the relay: use inner sender and text
                        local ib1, ib2, ib3, ib4 = text:byte(1, 4)
                        msg_timestamp = ib1 + ib2 * 256 + ib3 * 65536 + ib4 * 16777216
                        sender_name = inner_sender
                        text = inner_content:sub(inner_colon + 2)
                    end
                end
            end
        end

        if not text or text == "" then return end

        -- GRP_TXT carries no sender identity outside the plaintext.
        -- pkt.sender_hash is path[0], the first repeater (or nil for a
        -- zero-hop packet), so it is neither used to detect our own
        -- messages nor to name the sender.
        local is_self = false
        -- Trailing spaces are how some clients mark a re-send; the name
        -- is shown and compared without them (see FOLD_WINDOW).
        sender_name = sender_name and rstrip(sender_name)
        if not sender_name or sender_name == "" then
            sender_name = "Unknown"
        end

        local msg = {
            channel = target_name,
            sender_name = sender_name,
            text = text,
            timestamp = msg_timestamp,
            rssi = pkt.rssi,
            snr = pkt.snr,
            -- Outer-packet hop count. Surfaced by mesh_bindings.cpp's
            -- group-packet callback (pkt.hop_count == pathLen, which
            -- equals hops because PATH_HASH_SIZE=1).
            hop_count = pkt.hop_count or 0,
            is_self = is_self,
        }

        -- Channel spam rules (Settings > Radio > Spam filter): drop, or
        -- keep marked while "show blocked" is on. Both the relay sender
        -- and a room server's inner sender are checked.
        local spam = require("services.spam_filter")
        local senders = { outer_sender }
        if sender_name ~= outer_sender then senders[#senders + 1] = sender_name end
        if spam.check_channel(target_name, senders, text) then
            if not spam.show_blocked() then return end
            msg.blocked = true
            store_message(target_name, msg)
            ez.bus.post("channel/message", msg)
            return
        end

        if require("services.live_location").receive(text, { channel = target_name, name = sender_name }) then return end

        -- A repeat of the previous message (another copy relayed by a
        -- different repeater) or a re-send (FOLD_WINDOW) folds into its
        -- bubble. It is still posted on the bus, flagged is_repeat, so
        -- open chat screens refresh the "(xN)" / "sent Nx" badge, but it
        -- is not a new unread message and does not notify again.
        if store_message(target_name, msg) then
            msg.is_repeat = true
        else
            unread[target_name] = (unread[target_name] or 0) + 1
        end

        -- Post decoded message to bus for any listening screens
        ez.bus.post("channel/message", msg)
    end)

    ez.log("[Channels] Service initialized, " .. #channels.get_list() .. " channel(s)")
end


--- @pref joined_channels
--- Serialized joined private channels; Public is reconstructed at boot.

--- @pref ch_h_<name>
--- Per-channel history limit; non-word name bytes become underscores and the suffix is truncated to 10 bytes.

--- @pref ch_p_<name>
--- "1" saves the channel's history encrypted on flash (and SD); default "0" (opt-in).

--- @pref ch_n_<name>
--- Sanitized/truncated channel-name key for all/mentions/none mode; Public defaults to mentions, others all.

--- @bus channel/list_changed
--- Joined/hidden channel list changed.
--- @payload Channel name string

--- @bus channel/message
--- A sent or received visible channel message was stored.
--- @payload Message record: channel, sender_name, text, timestamp, is_self, plus receive metadata when present; is_repeat = true when it was another copy of the previous message or a re-send of a recent one (folded into its bubble, not counted as unread)


--- @field HISTORY_OPTIONS
--- Array of UI history limits: 0, 50, 200, 500, 1000.

--- @field NOTIFY_MODES
--- Array all, mentions, none.

--- Write every channel history with a pending save now. Used before
--- power off.
--- @function flush_pending()
function channels.flush_pending()
    local names = {}
    for name, id in pairs(save_timers) do
        ez.system.cancel_timer(id)
        names[#names + 1] = name
    end
    for _, name in ipairs(names) do
        save_timers[name] = nil
        save_history_now(name)
    end
end

-- Test hook: the pref key a channel setting is stored under.
channels._pref_key = pref_key
-- Test hook: store a received message as the packet handler does.
channels._store_message = store_message

return channels
