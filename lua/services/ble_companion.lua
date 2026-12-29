-- MeshCore companion protocol over Bluetooth LE (issue #258).
--
-- Lets the official MeshCore phone apps use the T-Deck the way they use a
-- stock companion node. The BLE transport is C++ (ez.ble, one frame per
-- write / notification); the frame layouts come from ez.companion, the
-- encoders the home node's TCP companion uses too. This module maps the
-- commands onto the ezOS services, so the app and the device share one
-- state:
--
--   contacts  -> services.contacts (+ ez.mesh.get_nodes() for adverts)
--   channels  -> services.channels, index = position in get_list()
--   DMs       -> services.direct_messages; app sends land in the same
--                conversation as messages typed on the device
--   messages  -> received DMs / channel messages are queued for
--                SYNC_NEXT_MESSAGE while Bluetooth is on (32 max)
--
-- Supported commands: APP_START, DEVICE_QUERY, GET_CONTACTS,
-- GET_CONTACT_BY_KEY, ADD_UPDATE_CONTACT, REMOVE_CONTACT, RESET_PATH,
-- SEND_TXT_MSG, SEND_CHANNEL_TXT_MSG, SYNC_NEXT_MESSAGE, GET/SET_DEVICE_TIME,
-- SEND_SELF_ADVERT, SET_ADVERT_NAME, GET_BATT_AND_STORAGE, GET/SET_CHANNEL.
-- Everything else answers ERR UNSUPPORTED_CMD.

local M = {}

local C = ez.companion and ez.companion.code or {}
local MAX_CHANNELS = 8
local QUEUE_MAX = 32
local CONTACTS_MAX = 64

local subs = {}
local queue = {}          -- frames waiting for SYNC_NEXT_MESSAGE
local acks = {}           -- { pub_hex, ack, sent_at } awaiting dm/status
local passkey_note = nil  -- notification id of the pairing passkey

local function u32le(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return a + b * 256 + c * 65536 + d * 16777216
end

local function to_hex(bin)
    return (bin:gsub(".", function(ch) return string.format("%02x", ch:byte()) end))
end

local function from_hex(hex)
    return (hex:gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end))
end

local function send(frame)
    if frame then ez.ble.send(frame) end
end

local function err(code) send(ez.companion.err(code)) end

-- Node-store record for a pubkey (advert timestamp, role, location).
local function node_for(pub_hex)
    for _, n in ipairs(ez.mesh.get_nodes() or {}) do
        if n.pub_key_hex == pub_hex then return n end
    end
    return nil
end

local function contact_frame(c, code)
    local n = node_for(c.pub_key_hex) or {}
    local path, hs = require("services.direct_messages").get_return_path_bytes(c.pub_key_hex, true)
    hs = hs or 1
    local ts = n.advert_timestamp or 0
    return ez.companion.contact({
        code = code,
        pub = from_hex(c.pub_key_hex),
        type = (n.role and n.role >= 1 and n.role <= 4) and n.role or 1,
        -- Upstream path_len byte (hops | (hash size - 1) << 6); 0xFF = no
        -- learned route, the app floods.
        out_path_len = path and ((hs - 1) * 64 + (#path // hs)) or 0xFF,
        out_path = path,
        name = c.name or "",
        last_advert = ts,
        lat_e6 = n.lat and math.floor(n.lat * 1e6 + 0.5) or 0,
        lon_e6 = n.lon and math.floor(n.lon * 1e6 + 0.5) or 0,
        last_mod = ts,
    })
end

-- Contact whose pubkey starts with `prefix` (binary, 6 or 32 bytes).
local function find_contact(prefix)
    local hex = to_hex(prefix)
    for _, c in ipairs(require("services.contacts").get_all()) do
        if c.pub_key_hex:sub(1, #hex) == hex then return c end
    end
    return nil
end

local function channel_names()
    local names = {}
    for _, ch in ipairs(require("services.channels").get_list()) do
        if #names >= MAX_CHANNELS then break end
        names[#names + 1] = ch.name
    end
    return names
end

local function channel_index(name)
    for i, n in ipairs(channel_names()) do
        if n == name then return i - 1 end
    end
    return nil
end

local function enqueue(frame)
    if #queue >= QUEUE_MAX then table.remove(queue, 1) end
    queue[#queue + 1] = frame
    send(string.char(C.PUSH_MSG_WAITING))
end

-- Command handlers ---------------------------------------------------------

local function cmd_app_start()
    local cfg = ez.radio.get_config() or {}
    send(ez.companion.self_info({
        adv_type = 1,
        tx_power = cfg.tx_power or 22,
        max_tx_power = 22,
        pub = ez.mesh.get_public_key(),
        freq_khz = math.floor((cfg.frequency or 0) * 1000 + 0.5),
        bw_hz = math.floor((cfg.bandwidth or 0) * 1000 + 0.5),
        sf = cfg.spreading_factor or 0,
        cr = cfg.coding_rate or 0,
        name = ez.mesh.get_node_name() or "",
    }))
end

local function cmd_device_query()
    local info = ez.system.get_firmware_info and ez.system.get_firmware_info() or {}
    send(ez.companion.device_info({
        max_contacts = CONTACTS_MAX,
        max_channels = MAX_CHANNELS,
        build_date = "",
        model = "LilyGo T-Deck Plus (ezOS)",
        version = "ezOS " .. tostring(info.version or "dev"),
        ["repeat"] = 0,
        path_hash_mode = 0,
    }))
end

local function cmd_get_contacts(f)
    local since = #f >= 5 and u32le(f, 2) or 0
    local list = require("services.contacts").get_all()
    send(ez.companion.u32(C.RESP_CONTACTS_START, #list))
    local newest = 0
    for _, c in ipairs(list) do
        local frame = contact_frame(c, C.RESP_CONTACT)
        local ts = u32le(frame, 1 + 1 + 32 + 3 + 64 + 32)
        if ts > since or since == 0 then
            send(frame)
            if ts > newest then newest = ts end
        end
    end
    send(ez.companion.u32(C.RESP_END_OF_CONTACTS, newest))
end

local function cmd_send_txt(f)
    -- [2][txt_type][attempt][ts:4][pub_prefix:6][text]
    if f:byte(2) ~= 0 then return err(C.ERR_UNSUPPORTED_CMD) end
    local c = find_contact(f:sub(8, 13))
    if not c then return err(C.ERR_NOT_FOUND) end
    local text = f:sub(14)
    if #text == 0 or #text > C.MAX_TEXT then return err(C.ERR_ILLEGAL_ARG) end
    local dm = require("services.direct_messages")
    if not dm.send(c.pub_key_hex, text) then return err(C.ERR_TABLE_FULL) end
    -- The on-air ACK is tracked by direct_messages; give the app its own
    -- id and confirm it when the conversation reports "delivered".
    local ack = ez.crypto.random_int(1, 0x7FFFFFFF)
    acks[#acks + 1] = { pub = c.pub_key_hex, ack = ack, sent_at = ez.system.millis() }
    if #acks > 16 then table.remove(acks, 1) end
    local direct = dm.get_return_path_bytes(c.pub_key_hex, true) ~= nil
    send(ez.companion.sent(not direct, ack, direct and 8000 or 15000))
end

local function cmd_send_channel(f)
    -- [3][txt_type][channel_idx][ts:4][text]
    if f:byte(2) ~= 0 then return err(C.ERR_UNSUPPORTED_CMD) end
    local name = channel_names()[f:byte(3) + 1]
    if not name then return err(C.ERR_NOT_FOUND) end
    local text = f:sub(8)
    if #text == 0 then return err(C.ERR_ILLEGAL_ARG) end
    if require("services.channels").send(name, text) then
        send(ez.companion.ok())
    else
        err(C.ERR_TABLE_FULL)
    end
end

local function cmd_get_channel(f)
    local idx = f:byte(2)
    if idx >= MAX_CHANNELS then return err(C.ERR_NOT_FOUND) end
    local name = channel_names()[idx + 1]
    local info = name and require("services.channels").get_info(name)
    send(ez.companion.channel_info(idx, name or "", info and info.key or nil))
end

local function cmd_set_channel(f)
    -- [32][idx][name:32][secret:16]; 32-byte secrets are not supported.
    if #f >= 2 + 32 + 32 then return err(C.ERR_UNSUPPORTED_CMD) end
    local idx = f:byte(2)
    if idx >= MAX_CHANNELS then return err(C.ERR_NOT_FOUND) end
    local name = f:sub(3, 34):gsub("%z.*$", "")
    local secret = f:sub(35, 50)
    local channels = require("services.channels")
    local current = channel_names()[idx + 1]
    if name == "" then
        -- Clearing a slot leaves the channel; #Public stays.
        if current and current ~= "#Public" then channels.leave(current) end
        return send(ez.companion.ok())
    end
    if channels.get_info(name) and channels.get_info(name).key == secret then
        return send(ez.companion.ok())
    end
    if channels.join_with_key(name, secret) then send(ez.companion.ok())
    else err(C.ERR_ILLEGAL_ARG) end
end

local function cmd_add_contact(f)
    -- [9][pub:32][type][flags][path_len][path:64][name:32]...
    if #f < 1 + 32 + 3 + 64 + 32 then return err(C.ERR_ILLEGAL_ARG) end
    local hex = to_hex(f:sub(2, 33))
    local name = f:sub(101, 132):gsub("%z.*$", ""):gsub("[^\32-\126]", "?")
    local contacts = require("services.contacts")
    local ok
    if contacts.is_contact(hex) then
        ok = contacts.update(hex, { name = name })
    else
        ok = contacts.add(hex, name)
    end
    if ok == false then err(C.ERR_TABLE_FULL) else send(ez.companion.ok()) end
end

local function cmd_with_contact(f, fn)
    if #f < 33 then return err(C.ERR_ILLEGAL_ARG) end
    local c = find_contact(f:sub(2, 33))
    if not c then return err(C.ERR_NOT_FOUND) end
    fn(c)
end

local handlers = {}

local function build_handlers()
    handlers[C.APP_START] = cmd_app_start
    handlers[C.DEVICE_QUERY] = cmd_device_query
    handlers[C.GET_CONTACTS] = cmd_get_contacts
    handlers[C.SEND_TXT_MSG] = function(f)
        if #f < 14 then return err(C.ERR_ILLEGAL_ARG) end
        cmd_send_txt(f)
    end
    handlers[C.SEND_CHANNEL_TXT_MSG] = function(f)
        if #f < 8 then return err(C.ERR_ILLEGAL_ARG) end
        cmd_send_channel(f)
    end
    handlers[C.SYNC_NEXT_MESSAGE] = function()
        if #queue > 0 then send(table.remove(queue, 1))
        else send(string.char(C.RESP_NO_MORE_MESSAGES)) end
    end
    handlers[C.GET_DEVICE_TIME] = function()
        send(ez.companion.u32(C.RESP_CURR_TIME, ez.system.get_time_unix() or 0))
    end
    handlers[C.SET_DEVICE_TIME] = function(f)
        if #f < 5 then return err(C.ERR_ILLEGAL_ARG) end
        if ez.system.set_time_unix(u32le(f, 2)) then send(ez.companion.ok())
        else err(C.ERR_ILLEGAL_ARG) end
    end
    handlers[C.SEND_SELF_ADVERT] = function()
        if ez.mesh.send_announce() then send(ez.companion.ok())
        else err(C.ERR_TABLE_FULL) end
    end
    handlers[C.SET_ADVERT_NAME] = function(f)
        local name = f:sub(2):gsub("[^\32-\126]", "")
        if name ~= "" and ez.mesh.set_node_name(name) then send(ez.companion.ok())
        else err(C.ERR_ILLEGAL_ARG) end
    end
    handlers[C.GET_BATT_AND_STORAGE] = function()
        send(ez.companion.batt(ez.system.get_battery_mv() or 0, 0, 0))
    end
    handlers[C.GET_CONTACT_BY_KEY] = function(f)
        cmd_with_contact(f, function(c) send(contact_frame(c, C.RESP_CONTACT)) end)
    end
    handlers[C.RESET_PATH] = function(f)
        cmd_with_contact(f, function(c)
            require("services.direct_messages").clear_return_path(c.pub_key_hex)
            send(ez.companion.ok())
        end)
    end
    handlers[C.REMOVE_CONTACT] = function(f)
        cmd_with_contact(f, function(c)
            require("services.contacts").remove(c.pub_key_hex)
            send(ez.companion.ok())
        end)
    end
    handlers[C.ADD_UPDATE_CONTACT] = cmd_add_contact
    handlers[C.GET_CHANNEL] = function(f)
        if #f < 2 then return err(C.ERR_ILLEGAL_ARG) end
        cmd_get_channel(f)
    end
    handlers[C.SET_CHANNEL] = function(f)
        if #f < 2 + 32 + 16 then return err(C.ERR_ILLEGAL_ARG) end
        cmd_set_channel(f)
    end
end

--- Handle one frame from the app (exposed for tests).
--- @function handle_frame(frame)
function M.handle_frame(frame)
    if not frame or #frame == 0 then return end
    local fn = handlers[frame:byte(1)]
    if not fn then return err(C.ERR_UNSUPPORTED_CMD) end
    local ok, e = pcall(fn, frame)
    if not ok then
        ez.log("[BLE] command " .. frame:byte(1) .. " failed: " .. tostring(e))
        err(C.ERR_BAD_STATE)
    end
end

-- Mesh events -> app ------------------------------------------------------

local function on_dm(_, msg)
    if type(msg) ~= "table" or msg.is_self or not msg.sender_key then return end
    if require("services.sharing").is_protocol_message(msg) then return end
    enqueue(ez.companion.contact_msg({
        snr = math.floor((msg.snr or 0) * 4),
        pub = from_hex(msg.sender_key:sub(1, 12)),
        path_len = msg.hop_count or 0xFF,
        ts = msg.timestamp or 0,
        text = msg.text or "",
    }))
end

-- A flood message arrives once per repeater that relays it, and
-- services.channels posts channel/message for every copy (its own
-- history folds them into one bubble with a count). The app has no
-- such folding, so forward each (channel, timestamp, sender, text)
-- only once; the last SEEN_MAX keys are remembered.
local SEEN_MAX = 32
local seen_ring, seen_set = {}, {}

local function first_copy(msg)
    local key = table.concat({ msg.channel, tostring(msg.timestamp or 0),
        msg.sender_name or "", msg.text or "" }, "\0")
    if seen_set[key] then return false end
    seen_set[key] = true
    seen_ring[#seen_ring + 1] = key
    if #seen_ring > SEEN_MAX then
        seen_set[table.remove(seen_ring, 1)] = nil
    end
    return true
end

local function on_channel(_, msg)
    if type(msg) ~= "table" or msg.is_self or not msg.channel then return end
    local idx = channel_index(msg.channel)
    if not idx then return end
    if not first_copy(msg) then return end
    enqueue(ez.companion.channel_msg({
        snr = math.floor((msg.snr or 0) * 4),
        channel = idx,
        path_len = msg.hop_count or 0xFF,
        ts = msg.timestamp or 0,
        text = (msg.sender_name or "?") .. ": " .. (msg.text or ""),
    }))
end

local function on_dm_status(_, st)
    if type(st) ~= "table" or st.status ~= "delivered" then return end
    for i, a in ipairs(acks) do
        if a.pub == st.pub_key_hex then
            table.remove(acks, i)
            send(ez.companion.send_confirmed(a.ack, ez.system.millis() - a.sent_at))
            return
        end
    end
end

local function clear_passkey_note()
    if passkey_note then
        require("services.notifications").dismiss(passkey_note)
        passkey_note = nil
    end
end

local function on_passkey(_, pk)
    clear_passkey_note()
    passkey_note = require("services.notifications").post({
        title = "Bluetooth pairing",
        body = "Enter " .. tostring(pk) .. " on the phone",
        source = "ble",
        sticky = true,
    })
end

local function on_state(_, state)
    if state == "secured" or state == "advertising" or state == "off" then
        clear_passkey_note()
    end
    if state == "advertising" or state == "off" then acks = {} end
end

local function on_rx()
    local f = ez.ble.recv()
    while f do
        M.handle_frame(f)
        f = ez.ble.recv()
    end
end

local function subscribe()
    if #subs > 0 then return end
    subs = {
        ez.bus.subscribe("ble/rx", on_rx),
        ez.bus.subscribe("ble/passkey", on_passkey),
        ez.bus.subscribe("ble/state", on_state),
        ez.bus.subscribe("dm/message", on_dm),
        ez.bus.subscribe("dm/status", on_dm_status),
        ez.bus.subscribe("channel/message", on_channel),
    }
end

local function unsubscribe()
    for _, id in ipairs(subs) do ez.bus.unsubscribe(id) end
    subs = {}
    queue = {}
    acks = {}
    seen_ring, seen_set = {}, {}
    clear_passkey_note()
end

-- Public API ----------------------------------------------------------------

--- True when the user has Bluetooth switched on.
--- @function is_enabled()
function M.is_enabled()
    return ez.storage.get_pref("ble_on", "0") == "1"
end

--- Switch Bluetooth on or off and persist the choice (pref ble_on).
--- Returns true, or false and "restart" when the stack can only start
--- after a reboot (Bluetooth was off at boot).
--- @function set_enabled(on)
function M.set_enabled(on)
    ez.storage.set_pref("ble_on", on and "1" or "0")
    paused = false
    if not on then
        ez.ble.disable()
        unsubscribe()
        return true
    end
    return M.start()
end

--- Start the stack if the pref is on (boot and set_enabled).
--- @function start()
function M.start()
    if not ez.ble then return false, "unsupported" end
    build_handlers()
    local ok, e = ez.ble.enable(ez.mesh.get_node_name() or "ezOS")
    if ok then subscribe() end
    return ok, e
end

local paused = false
local RESUME_MIN_FREE = 32 * 1024

--- Stop the Bluetooth stack for a while without changing the ble_on pref,
--- to give its ~25 KB of internal RAM to something that needs it (the
--- firmware download, see services.update_mode). The phone gets a normal
--- disconnect. Messages queued for the app are kept. Returns true when
--- Bluetooth was running and is now paused.
--- @function pause()
function M.pause()
    if paused or not ez.ble then return false end
    local st = ez.ble.status()
    if not (st and st.enabled) then return false end
    ez.ble.disable()
    paused = true
    ez.log("[BLE] paused, internal free " .. tostring(ez.system.get_free_heap()))
    return true
end

--- Undo pause(): start the stack again if the user still has Bluetooth
--- on. When it cannot start (less than 32 KB internal RAM free), a notification asks
--- for a restart; the pref stays on, so Bluetooth is back after it.
--- @function resume()
function M.resume()
    if not paused then return true end
    paused = false
    if not M.is_enabled() then return true end
    -- The default 40 KB guard is for a user switching Bluetooth on. Here
    -- the stack ran before the pause (measured: ~5 KB internal free with
    -- BLE + WiFi on, ~35 KB paused), so only require room for the stack
    -- itself (~30 KB) plus a small margin.
    local ok, e = ez.ble.enable(ez.mesh.get_node_name() or "ezOS", RESUME_MIN_FREE)
    ez.log("[BLE] resume: " .. tostring(ok) .. " " .. tostring(e or "")
        .. ", internal free " .. tostring(ez.system.get_free_heap()))
    if not ok then
        require("services.notifications").post({
            title = "Bluetooth paused",
            body = "Could not restart Bluetooth after the update. Restart the device to use it again.",
            source = "ble",
        })
    end
    return ok, e
end

--- True while pause() holds Bluetooth off.
--- @function is_paused()
function M.is_paused() return paused end

--- Number of messages waiting for the app.
--- @function queued()
function M.queued() return #queue end

--- Boot hook: start when the pref is on.
--- @function init()
function M.init()
    if M.is_enabled() then
        local ok, e = M.start()
        if not ok then ez.log("[BLE] not started: " .. tostring(e)) end
    end
end

--- @pref ble_on
--- "1" turns Bluetooth (MeshCore app link) on at boot; default "0".

--- @bus ble/state
--- See ez.ble.

return M
