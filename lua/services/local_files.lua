-- File transfer over the ESP-NOW local link (issue #336).
--
-- services/file_transfer tries this first. It needs a confirmed
-- local_link session with a contact whose receiver is armed (File
-- manager > Receive file here, which also keeps the link listening).
-- The file streams from storage in 1.4 KB chunks, so the size is not
-- limited by RAM (cap MAX_BYTES).
--
-- App 2 payloads ([op:1][xfer_id:4 LE] then):
--   OFFER  1  [size:4][name_len:1][name]
--   ACCEPT 2
--   REJECT 3  [reason text]
--   CHUNK  4  [offset:4][data]
--   ACK    5  [next:4]            cumulative: all bytes before `next` stored
--   CANCEL 6
-- Every frame is AES-GCM authenticated by the session, so a stored byte
-- came from the peer's identity; chunks are written strictly in order.
-- Flow control: the sender keeps WINDOW chunks beyond the last ACK in
-- flight and goes back to the ACK point after STALL_MS without progress.

local link = require("services.local_link")
local W = require("util.local_link_wire")

local M = {}

local OP_OFFER, OP_ACCEPT, OP_REJECT, OP_CHUNK, OP_ACK, OP_CANCEL = 1, 2, 3, 4, 5, 6
local MAX_BYTES   = 64 * 1024 * 1024
local WINDOW      = 24
local ACK_EVERY   = 8
local STALL_MS    = 800
local PUMP_MS     = 4
local OFFER_MS    = 10000
local READ_BLOCK  = 32 * 1024
local FLUSH_BYTES = 16 * 1024
local MAX_STALLS  = 20

local u32, rd32 = W.u32le, W.rd32

local tx = {}   -- xfer_id -> state
local rx = {}

local function chunk_size() return link.max_payload() - 9 end
local function now() return ez.system.millis() end

local function frame(op, id, rest) return string.char(op) .. u32(id) .. (rest or "") end

local function post_progress(id, role, bytes, size)
    ez.bus.post("file/progress", {
        xfer_id = id, role = role, bytes = bytes, size = size,
        transport = "espnow",
    })
end

local function fail(t, role, err, tell_peer)
    if role == "tx" then tx[t.id] = nil else rx[t.id] = nil end
    if t.timer then ez.system.cancel_timer(t.timer); t.timer = nil end
    if tell_peer then link.send(t.peer, link.APP_FILE, frame(OP_CANCEL, t.id)) end
    if role == "rx" then
        if t.part then ez.storage.remove(t.part) end
        link.release("file_xfer_" .. t.id)
    else
        link.release("file_xfer_" .. t.id)
    end
    ez.bus.post("file/error", { xfer_id = t.id, role = role, error = err })
end

-- ---- sender -----------------------------------------------------------

local function read_at(t, off, n)
    if not (t.buf_off and off >= t.buf_off and off + n <= t.buf_off + #t.buf) then
        t.buf = ez.storage.read_bytes(t.path, off, math.min(READ_BLOCK, t.size - off)) or ""
        t.buf_off = off
    end
    local s = off - t.buf_off + 1
    return t.buf:sub(s, s + n - 1)
end

local function pump(t)
    t.timer = nil
    if tx[t.id] ~= t then return end
    local cs = chunk_size()
    if now() - t.progress_at > STALL_MS then
        t.stalls = t.stalls + 1
        if t.stalls > MAX_STALLS then return fail(t, "tx", "peer stopped answering", true) end
        t.next = t.acked
        t.progress_at = now()
    end
    local limit = math.min(t.size, t.acked + WINDOW * cs)
    while t.next < limit do
        local n = math.min(cs, t.size - t.next)
        local data = read_at(t, t.next, n)
        if #data ~= n then return fail(t, "tx", "read failed", true) end
        local ok, err = link.send(t.peer, link.APP_FILE,
            frame(OP_CHUNK, t.id, u32(t.next) .. data))
        if not ok then
            if err ~= "busy" then return fail(t, "tx", "link " .. tostring(err), false) end
            break
        end
        t.next = t.next + n
    end
    t.timer = ez.system.set_timer(PUMP_MS, function() pump(t) end)
end

--- Send `path` to pub_key_hex over ESP-NOW as transfer xfer_id.
--- on_unavailable(reason) runs instead when no session could be opened
--- or the peer refused before any byte was sent (caller falls back).
--- @function send(pub_key_hex, path, xfer_id, on_unavailable)
function M.send(pub_key_hex, path, xfer_id, on_unavailable)
    local size = ez.storage.file_size(path)
    if not size or size <= 0 then return on_unavailable("empty or unreadable") end
    if size > MAX_BYTES then return on_unavailable("too large") end
    local name = path:match("([^/]+)$") or "file"
    if #name > 200 then name = name:sub(-200) end
    local t = { id = xfer_id, peer = pub_key_hex, path = path, size = size,
                name = name, next = 0, acked = 0, stalls = 0, stage = "connect" }
    tx[xfer_id] = t
    link.connect(pub_key_hex, function(s, err)
        if tx[xfer_id] ~= t then return end
        if not s then
            tx[xfer_id] = nil
            return on_unavailable(err or "no session")
        end
        link.hold("file_xfer_" .. xfer_id)
        t.stage = "offered"
        t.on_unavailable = on_unavailable
        link.send(pub_key_hex, link.APP_FILE,
            frame(OP_OFFER, xfer_id, u32(size) .. string.char(#name) .. name))
        t.timer = ez.system.set_timer(OFFER_MS, function()
            t.timer = nil
            if tx[xfer_id] == t and t.stage == "offered" then
                tx[xfer_id] = nil
                link.release("file_xfer_" .. xfer_id)
                on_unavailable("no answer to offer")
            end
        end)
    end)
end

--- Cancel transfer xfer_id (either role). Returns true when it existed.
--- @function cancel(xfer_id)
function M.cancel(xfer_id)
    local t = tx[xfer_id]
    if t then fail(t, "tx", "cancelled", true); return true end
    t = rx[xfer_id]
    if t then fail(t, "rx", "cancelled", true); return true end
    return false
end

--- True while transfer xfer_id runs over ESP-NOW.
--- @function owns(xfer_id)
function M.owns(xfer_id) return tx[xfer_id] ~= nil or rx[xfer_id] ~= nil end

-- ---- receiver ---------------------------------------------------------

local function flush(t)
    if #t.pending == 0 then return true end
    local data = table.concat(t.pending)
    t.pending, t.pending_len = {}, 0
    return ez.storage.append_file(t.part, data)
end

local function send_ack(t)
    t.ack_at = now()
    t.since_ack = 0
    link.send(t.peer, link.APP_FILE, frame(OP_ACK, t.id, u32(t.next)))
end

local function on_offer(peer, id, body)
    local ft = require("services.file_transfer")
    local contacts = require("services.contacts")
    local reject = function(why)
        link.send(peer, link.APP_FILE, frame(OP_REJECT, id, why))
    end
    if rx[id] then return end
    if #body < 5 then return end
    local size, nlen = rd32(body, 1), body:byte(5)
    local name = body:sub(6, 5 + nlen):gsub("[^%w%._%-]", "_")
    if name == "" or name:match("^%.+$") then name = "file" end
    if not contacts.is_contact(peer) then return reject("not a contact") end
    if size <= 0 or size > MAX_BYTES then return reject("size") end
    if next(rx) then return reject("busy") end
    local dir = ft._claim_armed()
    if not dir then return reject("not armed") end
    if dir:sub(-1) ~= "/" then dir = dir .. "/" end
    local target = ft._unique_target_path(dir .. name)
    local t = { id = id, peer = peer, size = size, target = target,
                part = target .. ".part", next = 0, pending = {}, pending_len = 0,
                since_ack = 0, ack_at = 0 }
    ez.storage.remove(t.part)
    if not ez.storage.write_file(t.part, "") then
        return reject("cannot write")
    end
    rx[id] = t
    link.hold("file_xfer_" .. id)
    local c = contacts.get(peer)
    local saved = target:match("([^/]+)$")
    ez.bus.post("file/offer", {
        xfer_id = id, sender_pub = peer, sender_name = c and c.name,
        name = saved, original = name, renamed = saved ~= name, size = size,
        chunks = 1, target_path = target, transport = "espnow",
    })
    link.send(peer, link.APP_FILE, frame(OP_ACCEPT, id))
end

local function on_chunk(t, body)
    local off = rd32(body, 1)
    local data = body:sub(5)
    if off ~= t.next or #data == 0 or off + #data > t.size then
        -- Out of order (a lost frame): repeat the ACK so the sender rewinds.
        if now() - t.ack_at > 100 then send_ack(t) end
        return
    end
    t.pending[#t.pending + 1] = data
    t.pending_len = t.pending_len + #data
    t.next = t.next + #data
    t.since_ack = t.since_ack + 1
    if t.pending_len >= FLUSH_BYTES or t.next == t.size then
        if not flush(t) then return fail(t, "rx", "write failed", true) end
    end
    if t.next == t.size then
        send_ack(t)
        rx[t.id] = nil
        ez.storage.remove(t.target)
        if not ez.storage.rename(t.part, t.target) then
            return fail(t, "rx", "rename failed", false)
        end
        link.release("file_xfer_" .. t.id)
        post_progress(t.id, "rx", t.size, t.size)
        ez.bus.post("file/done", { xfer_id = t.id, role = "rx", path = t.target,
                                   bytes = t.size, transport = "espnow" })
        return
    end
    if t.since_ack >= ACK_EVERY then
        send_ack(t)
        post_progress(t.id, "rx", t.next, t.size)
    end
end

local function on_frame(peer, payload)
    if #payload < 5 then return end
    local op, id = payload:byte(1), rd32(payload, 2)
    local body = payload:sub(6)
    if op == OP_OFFER then return on_offer(peer, id, body) end
    local t = tx[id]
    if t and t.peer == peer then
        if op == OP_ACCEPT and t.stage == "offered" then
            t.stage = "sending"
            if t.timer then ez.system.cancel_timer(t.timer); t.timer = nil end
            t.progress_at, t.started = now(), now()
            post_progress(id, "tx", 0, t.size)
            pump(t)
        elseif op == OP_REJECT and t.stage == "offered" then
            tx[id] = nil
            if t.timer then ez.system.cancel_timer(t.timer); t.timer = nil end
            link.release("file_xfer_" .. id)
            t.on_unavailable("peer refused: " .. body:gsub("[^\32-\126]", "?"))
        elseif op == OP_ACK and #body >= 4 then
            local nxt = rd32(body, 1)
            if nxt > t.acked and nxt <= t.size then
                t.acked, t.progress_at, t.stalls = nxt, now(), 0
                if t.next < nxt then t.next = nxt end
                post_progress(id, "tx", nxt, t.size)
            elseif nxt == t.acked and t.next > nxt then
                t.next = nxt   -- receiver asks for a resend
            end
            if t.acked == t.size then
                tx[id] = nil
                if t.timer then ez.system.cancel_timer(t.timer); t.timer = nil end
                link.release("file_xfer_" .. id)
                local ms = now() - (t.started or now())
                ez.log(string.format("[local_files] sent %d bytes in %d ms", t.size, ms))
                ez.bus.post("file/done", { xfer_id = id, role = "tx", path = t.path,
                                           bytes = t.size, ms = ms, transport = "espnow" })
            end
        elseif op == OP_CANCEL then
            fail(t, "tx", "peer cancelled", false)
        end
        return
    end
    local r = rx[id]
    if r and r.peer == peer then
        if op == OP_CHUNK and #body >= 5 then on_chunk(r, body)
        elseif op == OP_CANCEL then fail(r, "rx", "peer cancelled", false) end
    end
end

ez.bus.subscribe("local_link/closed", function(_, m)
    if type(m) ~= "table" then return end
    for _, t in pairs(tx) do
        if t.peer == m.pub_key_hex and t.stage ~= "connect" then fail(t, "tx", "link closed", false) end
    end
    for _, t in pairs(rx) do
        if t.peer == m.pub_key_hex then fail(t, "rx", "link closed", false) end
    end
end)

link.register_app(link.APP_FILE, on_frame)

--- @bus file/offer
--- An ESP-NOW offer was accepted into the armed directory.
--- @payload {xfer_id, sender_pub, sender_name, name, size, target_path, transport = "espnow"}

--- @bus file/progress
--- Bytes acknowledged (tx) or stored (rx).
--- @payload {xfer_id, role, bytes, size, transport = "espnow"}

--- @bus file/done
--- Transfer complete.
--- @payload {xfer_id, role, path, bytes, ms?, transport = "espnow"}

--- @bus file/error
--- Transfer failed or was cancelled.
--- @payload {xfer_id, role, error}

return M
