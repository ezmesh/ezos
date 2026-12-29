-- meshtastic: receive (and send text on) a Meshtastic mesh.
--
-- The radio can be on one mesh at a time. While the Meshtastic radio
-- profile is active (services.radio_params.set_profile("meshtastic")),
-- C++ posts every received frame on `radio/raw_rx`; this service decodes
-- them with ez.meshtastic, keeps the heard nodes and text messages in
-- RAM, and builds outgoing text frames. MeshCore services hear and send
-- nothing meanwhile.
--
-- ezOS is an end node here: it never repeats Meshtastic packets, never
-- uplinks to MQTT, and stays silent until the user sends a message.
--
-- Direct messages use PKI like stock firmware 2.5+: our node info carries
-- a Curve25519 public key (held by ez.meshtastic, private half in C++),
-- peers' keys are learned from their node info (first key wins, as
-- upstream), and a DM to a node whose key we know is encrypted to it.
-- A node without a known key gets a channel-key DM; stock 2.5+ refuses
-- those, older firmware and older ezOS accept them. AEAD channels are
-- not supported.
--
-- Nodes that told us a name or a key are saved to /fs/mt_nodes.txt so
-- keys survive a reboot.
--
-- Prefs (strings, NVS keys <= 15 chars):
--   mt_region    Meshtastic region, default "EU_868"
--   mt_preset    modem preset, default "LongFast"
--   mt_channels  "name|base64 psk;..." first = primary. Unset = the
--                default channel with the default key ("|AQ==").
--                An empty name means "named after the preset".
--
-- Bus: `meshtastic/changed` on any state change, `meshtastic/message`
-- with the stored message table for each new text.

local M = {}

M.DEFAULT_REGION = "EU_868"
M.DEFAULT_PRESET = "LongFast"
M.MAX_CHANNELS = 8
M.MAX_MESSAGES = 100
M.MAX_NODES = 64
M.MAX_TEXT = 200          -- bytes of text per message we send
M.BROADCAST = "ffffffff"

-- How long before our node info is broadcast again ahead of a text.
local NODEINFO_INTERVAL_MS = 3 * 3600 * 1000
-- Shortest gap between node info replies to one peer.
local NODEINFO_REPLY_GAP_MS = 5 * 60 * 1000

local PORT_TEXT, PORT_NODEINFO, PORT_ROUTING = 1, 4, 5

-- Routing.Error values (mesh.proto) the UI explains.
M.ERR_NO_CHANNEL = 6          -- channel-key DM refused by stock 2.5+
M.ERR_PKI_FAILED = 34         -- could not decrypt our PKI DM
M.ERR_PKI_UNKNOWN_PUBKEY = 35 -- peer does not know our key

M.NODES_FILE = "/fs/mt_nodes.txt"

local state = {
    nodes = {},        -- hex id -> node table
    node_count = 0,
    messages = {},     -- oldest first
    stats = { frames = 0, decoded = 0, duplicates = 0, undecoded = 0, sent = 0 },
    last_nodeinfo = nil,
    replied = {},      -- hex id -> millis of our last node info reply
    info_sent = {},    -- hex id -> true once our node info went to that node
    sub = nil,
}

local function ascii(s)
    return require("util.chat_ascii").text(s or "")
end

local function emit(topic, payload)
    if ez.bus and ez.bus.post then ez.bus.post(topic, payload or {}) end
end

--- Saved region name.
--- @function region()
function M.region()
    local v = ez.storage.get_pref("mt_region", "")
    return v ~= "" and v or M.DEFAULT_REGION
end

--- Saved modem preset name.
--- @function preset()
function M.preset()
    local v = ez.storage.get_pref("mt_preset", "")
    return v ~= "" and v or M.DEFAULT_PRESET
end

--- Parse the `mt_channels` pref text into a list of { name, psk } (psk as
--- raw bytes). Invalid entries are dropped; an empty result becomes the
--- default channel.
--- @function parse_channels(text)
function M.parse_channels(text)
    local out = {}
    for entry in (text or ""):gmatch("[^;]+") do
        local name, b64 = entry:match("^([^|]*)|(.*)$")
        if name and #out < M.MAX_CHANNELS and #name < 12 then
            local ok, psk = pcall(ez.crypto.base64_decode, b64)
            if b64 == "" then ok, psk = true, "" end
            if ok and type(psk) == "string" and #psk <= 32 then
                out[#out + 1] = { name = name, psk = psk }
            end
        end
    end
    if #out == 0 then out[1] = { name = "", psk = "\1" } end
    return out
end

--- Format a channel list for the `mt_channels` pref.
--- @function format_channels(list)
function M.format_channels(list)
    local parts = {}
    for _, c in ipairs(list) do
        parts[#parts + 1] = c.name .. "|" .. (c.psk == "" and "" or ez.crypto.base64_encode(c.psk))
    end
    return table.concat(parts, ";")
end

--- Configured channels, primary first. Each is { name, psk, label }: name
--- is the on-air name (the preset name when none was given).
--- @function channels()
function M.channels()
    local list = M.parse_channels(ez.storage.get_pref("mt_channels", ""))
    local preset = M.preset()
    for _, c in ipairs(list) do
        if c.name == "" then c.name = preset end
        c.label = c.name
    end
    return list
end

--- Add a secondary channel. `key` is base64 as Meshtastic apps show it
--- ("AQ==" = default key, "" = no encryption).
--- @function add_channel(name, key)
--- @return boolean, error string
function M.add_channel(name, key)
    name = tostring(name or "")
    if name == "" or #name >= 12 or name:find("[|;]") or name:find("[^ -~]") then
        return false, "Name: 1-11 ASCII characters"
    end
    local list = M.parse_channels(ez.storage.get_pref("mt_channels", ""))
    if #list >= M.MAX_CHANNELS then return false, "Channel list is full" end
    local psk = ""
    if key and key ~= "" then
        local ok, raw = pcall(ez.crypto.base64_decode, key)
        if not ok or type(raw) ~= "string" or raw == "" or #raw > 32 then
            return false, "Key is not valid base64"
        end
        psk = raw
    end
    if not ez.meshtastic.channel_info({ name = name, psk = psk }) then
        return false, "Invalid channel"
    end
    list[#list + 1] = { name = name, psk = psk }
    ez.storage.set_pref("mt_channels", M.format_channels(list))
    emit("meshtastic/changed")
    return true
end

--- Remove a secondary channel by index (the primary, index 1, stays).
--- @function remove_channel(index)
function M.remove_channel(index)
    local list = M.parse_channels(ez.storage.get_pref("mt_channels", ""))
    if index < 2 or index > #list then return false end
    table.remove(list, index)
    ez.storage.set_pref("mt_channels", M.format_channels(list))
    emit("meshtastic/changed")
    return true
end

--- Frequency and modulation for the saved region, preset and primary
--- channel: { slot, count, mhz, bw, sf, cr }, or nil when the preset does
--- not fit the region.
--- @function radio_settings()
function M.radio_settings()
    local primary = M.parse_channels(ez.storage.get_pref("mt_channels", ""))[1]
    return ez.meshtastic.frequency(M.region(), M.preset(), primary.name)
end

--- True while the radio is on the Meshtastic profile.
--- @function is_active()
function M.is_active()
    return ez.radio.get_profile() == "meshtastic"
end

--- Our Meshtastic node number as 8 hex digits, derived from the MeshCore
--- node id so it is stable across reboots.
--- @function node_num()
function M.node_num()
    local id = ez.mesh.get_node_id and ez.mesh.get_node_id() or nil
    local hex = (id and #id >= 8) and id:sub(-8):lower() or "0000ee05"
    -- Numbers below 10 and the broadcast address are reserved upstream.
    if hex == M.BROADCAST or hex:sub(1, 7) == "0000000" then hex = "e2" .. hex:sub(3) end
    return hex
end

local function short_name(long)
    local s = (long or ""):gsub("[^%w]", ""):sub(1, 4)
    return s ~= "" and s or "ezOS"
end

local function node_for(id)
    local n = state.nodes[id]
    if n then return n end
    if state.node_count >= M.MAX_NODES then
        -- Drop the node heard longest ago, but never one whose public
        -- key we hold: losing the key would let the next node info pin
        -- any key for that number. With only keyed nodes left the
        -- packet gets a node record that is not kept.
        local oldest, oldest_id
        for k, v in pairs(state.nodes) do
            if not v.key and (not oldest or v.heard_ms - oldest.heard_ms < 0) then
                oldest, oldest_id = v, k
            end
        end
        if not oldest_id then
            return { id = id, name = "!" .. id, short = id:sub(-4), heard_ms = 0, transient = true }
        end
        state.nodes[oldest_id] = nil
        state.node_count = state.node_count - 1
    end
    n = { id = id, name = "!" .. id, short = id:sub(-4), heard_ms = 0 }
    state.nodes[id] = n
    state.node_count = state.node_count + 1
    return n
end

local function tohex(b)
    return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function fromhex(h)
    if type(h) ~= "string" or #h ~= 64 or h:find("[^0-9a-f]") then return nil end
    return (h:gsub("..", function(x) return string.char(tonumber(x, 16)) end))
end

--- Save nodes that have a name or a key, one per line:
--- `id|short|long|key hex`. Written to a temporary file and renamed.
--- @function save_nodes()
function M.save_nodes()
    local lines = {}
    for id, n in pairs(state.nodes) do
        if n.key or n.named then
            local clean = function(v) return (tostring(v or ""):gsub("[|\n]", "?")) end
            lines[#lines + 1] = table.concat({ id, clean(n.short), clean(n.named and n.name or ""),
                n.key and tohex(n.key) or "" }, "|")
        end
    end
    table.sort(lines)
    return require("util.atomic_file").write(M.NODES_FILE, table.concat(lines, "\n") .. "\n")
end

--- Load saved nodes (names and keys). heard_ms 0 marks them as not heard
--- since boot.
--- @function load_nodes()
function M.load_nodes()
    local text = require("util.atomic_file").read(M.NODES_FILE)
    if type(text) ~= "string" then return 0 end
    local count = 0
    for line in text:gmatch("[^\n]+") do
        local id, short, long, key = line:match("^(%x%x%x%x%x%x%x%x)|([^|]*)|([^|]*)|(%x*)$")
        if id and state.node_count < M.MAX_NODES and not state.nodes[id] then
            local n = { id = id, name = "!" .. id, short = id:sub(-4), heard_ms = 0, saved = true }
            if long ~= "" then n.name, n.named = ascii(long), true end
            if short ~= "" then n.short = ascii(short) end
            n.key = fromhex(key)
            n.pki = n.key ~= nil
            state.nodes[id] = n
            state.node_count = state.node_count + 1
            count = count + 1
        end
    end
    return count
end

local function new_id()
    local b = ez.crypto.random_bytes(4)
    local hex = string.format("%02x%02x%02x%02x", b:byte(1, 4))
    return hex == "00000000" and "00000001" or hex
end

local function transmit(packet)
    packet.from = M.node_num()
    packet.id = packet.id or new_id()
    local frame, err = ez.meshtastic.encode(packet)
    if not frame then return false, err end
    if not ez.meshtastic.send(frame) then return false, "radio is not on Meshtastic" end
    state.stats.sent = state.stats.sent + 1
    return true, packet.id
end

local function send_nodeinfo(channel, to, want_response)
    local name = ascii(ez.mesh.get_node_name and ez.mesh.get_node_name() or "ezOS"):sub(1, 39)
    local ok = transmit({
        to = to, channel = { name = channel.name, psk = channel.psk },
        port = PORT_NODEINFO, want_response = want_response or nil,
        payload = ez.meshtastic.user({
            id = "!" .. M.node_num(), long_name = name, short_name = short_name(name),
        }),
    })
    if ok and to then state.info_sent[to] = true end
    return ok
end

--- Send a text message. Stays silent (returns false) unless the
--- Meshtastic profile is active. The first message, and one every three
--- hours after, is preceded by our node info so receivers can show a name.
--- @function send_text(text, opts)
--- @param text string, at most 200 bytes
--- A direct message to a node whose public key we know is PKI encrypted;
--- otherwise it is encrypted with the channel key. Before the first PKI
--- message to a node, our node info goes to it directly (asking for its
--- own), so it knows our key.
--- @param opts { channel = index (default 1), to = node hex for a direct message }
--- @return boolean, packet id or error string
function M.send_text(text, opts)
    opts = opts or {}
    text = tostring(text or "")
    if text == "" then return false, "Empty message" end
    if #text > M.MAX_TEXT then return false, "Message too long" end
    if not M.is_active() then return false, "Meshtastic is off" end
    local list = M.channels()
    local ch = list[opts.channel or 1]
    if not ch then return false, "No such channel" end
    local now = ez.system.millis()
    if not state.last_nodeinfo or now - state.last_nodeinfo >= NODEINFO_INTERVAL_MS then
        if send_nodeinfo(list[1]) then state.last_nodeinfo = now end
    end
    local peer = opts.to and state.nodes[opts.to]
    local key = peer and peer.key
    if key and not state.info_sent[opts.to] then send_nodeinfo(list[1], opts.to, true) end
    local ok, id = transmit({
        to = opts.to, channel = { name = ch.name, psk = ch.psk }, pki_key = key,
        port = PORT_TEXT, payload = text, want_ack = opts.to ~= nil,
    })
    if not ok then return false, id end
    local msg = {
        from = M.node_num(), name = "Me", text = ascii(text), channel = ch.label,
        dm = opts.to ~= nil, pki = key ~= nil, to = opts.to, mine = true, id = id, ms = now,
    }
    state.messages[#state.messages + 1] = msg
    while #state.messages > M.MAX_MESSAGES do table.remove(state.messages, 1) end
    emit("meshtastic/changed")
    return true, id
end

--- Routing.error_reason from a ROUTING_APP payload: 0 = ACK, nil when the
--- payload carries no error_reason (a route request or reply).
--- @function routing_error(payload)
function M.routing_error(payload)
    if type(payload) ~= "string" then return nil end
    local pos, n = 1, #payload
    local function varint()
        local v, mul = 0, 1
        while pos <= n do
            local b = payload:byte(pos); pos = pos + 1
            v = v + (b % 128) * mul
            if b < 128 then return v end
            mul = mul * 128
            if mul > 2 ^ 28 then return nil end
        end
        return nil
    end
    while pos <= n do
        local key = varint()
        if not key then return nil end
        local field, wire = key // 8, key % 8
        if wire == 0 then
            local v = varint()
            if not v then return nil end
            if field == 3 then return v end
        elseif wire == 2 then
            local len = varint()
            if not len then return nil end
            pos = pos + len
        else
            return nil
        end
    end
    return nil
end

--- Handle one `radio/raw_rx` payload. Exposed for the host test.
--- @function on_frame(m)
function M.on_frame(m)
    if type(m) ~= "table" or m.profile ~= "meshtastic" or type(m.data) ~= "string" then return end
    local list = M.channels()
    local wire = {}
    for i, c in ipairs(list) do wire[i] = { name = c.name, psk = c.psk } end
    local keys = {}
    for id, n in pairs(state.nodes) do if n.key then keys[id] = n.key end end
    local p = ez.meshtastic.decode(m.data, wire, keys)
    if not p then return end
    local st = state.stats
    st.frames = st.frames + 1
    local me = M.node_num()
    if p.from == me then return end
    if p.duplicate then
        st.duplicates = st.duplicates + 1
        emit("meshtastic/changed")
        return
    end

    local now = ez.system.millis()
    local node = node_for(p.from)
    node.heard_ms = now
    node.rssi, node.snr, node.hops = m.rssi, m.snr, p.hops
    node.packets = (node.packets or 0) + 1

    if not p.channel then
        st.undecoded = st.undecoded + 1
        emit("meshtastic/changed")
        return
    end
    st.decoded = st.decoded + 1
    -- PKI packets (channel 0) are answered on the primary channel, as
    -- upstream does.
    local ch = p.channel == 0 and list[1] or list[p.channel]
    local to_me = p.to == me

    -- A node info carrying a different key than the pinned one is not
    -- applied at all (name included), only flagged for the UI.
    local k = p.user and p.user.public_key
    if k and node.key and k ~= node.key then
        node.key_mismatch = true
    elseif p.user then
        local long = ascii(p.user.long_name)
        if long ~= "" then node.name = long end
        local short = ascii(p.user.short_name)
        if short ~= "" then node.short = short end
        local dirty = long ~= "" and not node.named
        if long ~= "" then node.named = true end
        -- First key wins: upstream also ignores a node info whose key
        -- differs from the stored one, so a spoofed node info cannot
        -- redirect our DMs.
        if k and not node.key then
            node.key, dirty = k, true
        end
        node.pki = node.key ~= nil
        if dirty then M.save_nodes() end
    end
    if p.position then
        node.lat, node.lon, node.alt = p.position.lat, p.position.lon, p.position.alt
    end

    if p.text and (p.broadcast or to_me) then
        local msg = {
            from = p.from, name = node.name, text = ascii(p.text), channel = ch.label,
            dm = to_me, pki = p.pki_ok or nil, id = p.id, ms = now, rssi = m.rssi, snr = m.snr, hops = p.hops,
            -- A direct message under the channel key from a node whose
            -- public key we hold: anyone on the channel could have sent it.
            unverified = (to_me and node.key and not p.pki_ok) or nil,
        }
        state.messages[#state.messages + 1] = msg
        while #state.messages > M.MAX_MESSAGES do table.remove(state.messages, 1) end
        emit("meshtastic/message", msg)
    end

    -- Delivery report for a direct message we sent: Routing.error_reason
    -- 0 is an ACK, anything else a refusal. Stock firmware 2.5 and later
    -- answers a channel-key text DM with NO_CHANNEL (6), because it only
    -- accepts public-key direct messages.
    if to_me and p.port == PORT_ROUTING and p.request_id then
        local reason = M.routing_error(p.payload)
        for i = #state.messages, 1, -1 do
            local msg = state.messages[i]
            if msg.mine and msg.id == p.request_id then
                if reason == 0 then
                    msg.status = "delivered"
                elseif reason then
                    msg.status, msg.error = "rejected", reason
                    -- The peer lacks our key: send it again next time.
                    if reason == M.ERR_PKI_FAILED or reason == M.ERR_PKI_UNKNOWN_PUBKEY then
                        state.info_sent[p.from] = nil
                    end
                end
                break
            end
        end
    end

    -- A sender that asked for an ACK on a packet addressed to us retries
    -- until it gets one. Never acknowledge broadcasts or ACKs themselves.
    if to_me and p.want_ack and p.port ~= PORT_ROUTING then
        transmit({
            to = p.from, channel = { name = ch.name, psk = ch.psk },
            port = PORT_ROUTING, payload = ez.meshtastic.routing_ack(), request_id = p.id,
        })
    end
    -- Node info request addressed to us: answer, at most every 5 minutes
    -- per peer.
    if to_me and p.port == PORT_NODEINFO and p.want_response then
        local last = state.replied[p.from]
        if not last or now - last >= NODEINFO_REPLY_GAP_MS then
            state.replied[p.from] = now
            send_nodeinfo(list[1], p.from)
        end
    end
    emit("meshtastic/changed")
end

--- Heard and saved nodes, most recently heard first. Each: { id, name,
--- short, heard_ms (0 = only saved), rssi, snr, hops, packets, lat, lon,
--- alt, pki (we know its public key), key (32 bytes), key_mismatch }.
--- @function nodes()
function M.nodes()
    local out = {}
    for _, n in pairs(state.nodes) do out[#out + 1] = n end
    table.sort(out, function(a, b) return a.heard_ms - b.heard_ms > 0 end)
    return out
end

--- Text messages, oldest first. Each: { from, name, text, channel, dm,
--- mine, id, ms, rssi, snr, hops, unverified (channel-key DM from a node
--- whose public key we hold) }.
--- @function messages()
function M.messages()
    return state.messages
end

--- Counters since boot: { frames, decoded, duplicates, undecoded, sent }.
--- @function stats()
function M.stats()
    return state.stats
end

--- Forget nodes, messages and counters.
--- With opts.saved, the saved node names and keys are deleted too.
--- @function clear(opts)
function M.clear(opts)
    if opts and opts.saved and ez.storage.exists(M.NODES_FILE) then ez.storage.remove(M.NODES_FILE) end
    state.nodes, state.node_count, state.messages = {}, 0, {}
    state.stats = { frames = 0, decoded = 0, duplicates = 0, undecoded = 0, sent = 0 }
    state.replied, state.info_sent = {}, {}
    if ez.meshtastic.reset then ez.meshtastic.reset() end
    M.load_nodes()  -- keep the saved names and keys
    emit("meshtastic/changed")
end

--- Switch the radio to Meshtastic (saved region, preset, primary channel).
--- @function start()
--- @return boolean
function M.start()
    return require("services.radio_params").set_profile("meshtastic")
end

--- Switch the radio back to MeshCore.
--- @function stop()
--- @return boolean
function M.stop()
    return require("services.radio_params").set_profile("meshcore")
end

--- Save region and/or preset and retune if Meshtastic is active. Returns
--- false (nothing saved) when the preset does not fit the region.
--- @function configure(region, preset)
function M.configure(region, preset)
    region, preset = region or M.region(), preset or M.preset()
    local primary = M.parse_channels(ez.storage.get_pref("mt_channels", ""))[1]
    if not ez.meshtastic.frequency(region, preset, primary.name) then return false end
    ez.storage.set_pref("mt_region", region)
    ez.storage.set_pref("mt_preset", preset)
    if M.is_active() then require("services.radio_params").apply_profile() end
    emit("meshtastic/changed")
    return true
end

--- @bus meshtastic/changed
--- Nodes, messages, channels, counters or the region/preset changed.
--- @payload Empty table; query nodes(), messages(), stats()

--- @bus meshtastic/message
--- A text message for us or for a channel arrived.
--- @payload { from, name, text, channel, dm, id, ms, rssi, snr, hops }; name and text are ASCII-sanitised

--- @pref mt_region
--- Meshtastic region name (default EU_868).

--- @pref mt_preset
--- Meshtastic modem preset name (default LongFast).

--- @pref mt_channels
--- Channel list, `name|base64 key` joined by `;`, primary first. Unset = default channel with the default key.

--- Subscribe to `radio/raw_rx`. Called once from boot.lua.
--- @function init()
function M.init()
    if state.sub then return end
    M.load_nodes()
    state.sub = ez.bus.subscribe("radio/raw_rx", function(_, m) M.on_frame(m) end)
end

return M
