-- Voice memos in DMs.
--
-- A memo is recorded as a small WAV, compressed to IMA ADPCM
-- (`.ezvm`, 4 KB per second at 8 kHz) and handed to the file-transfer
-- service. Once the body has reached the peer, a `vm/v1` share URL is
-- sent as an ordinary DM; both sides render that URL as a "VOICE"
-- bubble whose context menu plays the memo.
--
-- Transport note: file_transfer moves the body over a short-lived
-- WiFi link between the two devices (LoRa only carries the offer), so
-- memos need the peers to be within WiFi range of each other. The
-- bubble is only sent after the body arrived, so a memo that could not
-- be delivered never leaves a dead bubble in the peer's chat.
--
-- Storage: memos live in /sd/voice/vm_<id>.ezvm on both devices. The
-- SD card is required (recording, codec and playback all use it).
--
-- Receiving: a memo offer from a saved contact is accepted without
-- arming the file manager, unless pref `vm_accept` is "0".

local sharing = require("services.sharing")
local contacts = require("services.contacts")
local ft = require("services.file_transfer")
local dm = require("services.direct_messages")

local M = {}

M.DIR = "/sd/voice"
M.SAMPLE_RATE = 8000
--- Longest memo in seconds. Playback blocks the UI until it ends, and
--- 20 s of speech is about 80 KB on the wire.
M.MAX_SECONDS = 20
M.MIN_SECONDS = 1

-- Largest .ezvm body a receiver accepts: MAX_SECONDS plus one second of
-- slack (the recorder overshoots the cap by a few tens of ms), at
-- 4 bits per sample, plus the 10-byte header.
local MAX_BODY = (M.MAX_SECONDS + 1) * M.SAMPLE_RATE // 2 + 10

local REC_TMP = M.DIR .. "/.rec.wav"
local PLAY_TMP = M.DIR .. "/.play.wav"

local pending = {}   -- [xfer_id] = { key, id, secs }
local initialized = false

local function ensure_dir()
    if not ez.storage.exists(M.DIR) then ez.storage.mkdir(M.DIR) end
end

--- True when memos can be recorded and stored on this device.
--- @function available()
function M.available()
    return ez.storage.is_sd_available() and ez.audio.mic_available()
end

--- Path of the stored memo for an 8-hex id.
--- @function path_for(id)
function M.path_for(id)
    return string.format("%s/vm_%s.ezvm", M.DIR, id)
end

--- True when the memo body is on this device.
--- @function has(id)
function M.has(id)
    return ez.storage.exists(M.path_for(id))
end

--- Start capturing a memo. Returns true, or false plus a reason.
--- @function start_recording()
function M.start_recording()
    if not ez.storage.is_sd_available() then return false, "No SD card" end
    if not ez.audio.mic_available() then return false, "No microphone" end
    ensure_dir()
    if not ez.audio.record(REC_TMP, { sample_rate = M.SAMPLE_RATE, gain_db = 24 }) then
        return false, "Could not start recording"
    end
    return true
end

--- Stop capturing and discard the temporary recording.
--- @function cancel_recording()
function M.cancel_recording()
    if ez.audio.is_recording() then ez.audio.stop_record() end
    ez.storage.remove(REC_TMP)
end

--- Stop capturing, compress and send the memo to a contact. Returns
--- true on success, or false plus a reason (too short, encode failure,
--- offer not sent). The chat bubble follows once the body is delivered.
--- @function finish_and_send(contact_key)
function M.finish_and_send(contact_key)
    if not ez.audio.is_recording() then return false, "Not recording" end
    ez.audio.stop_record()

    -- ids come from the hardware RNG: the id names the file on the
    -- peer's SD card and doubles as the bubble's lookup key.
    local id = ez.crypto.random_bytes(4):gsub(".", function(c)
        return string.format("%02x", c:byte())
    end)
    local out = M.path_for(id)
    local ms, err = ez.audio.wav_to_ezvm(REC_TMP, out)
    ez.storage.remove(REC_TMP)
    if not ms then return false, err or "encode failed" end

    local secs = math.floor((ms + 500) / 1000)
    if secs < M.MIN_SECONDS then
        ez.storage.remove(out)
        return false, "Too short"
    end
    if secs > M.MAX_SECONDS + 1 then
        ez.storage.remove(out)
        return false, "Too long"
    end

    local xfer_id, ferr = ft.send(contact_key, out)
    if not xfer_id then
        ez.storage.remove(out)
        return false, ferr or "send failed"
    end
    pending[xfer_id] = { key = contact_key, id = id, secs = secs }
    return true
end

--- Decode a memo to a temporary WAV and play it. Blocks until playback
--- ends. Returns true, or false plus a reason.
--- @function play(id)
function M.play(id)
    if not M.has(id) then return false, "Memo not received yet" end
    local ms, err = ez.audio.ezvm_to_wav(M.path_for(id), PLAY_TMP)
    if not ms then return false, err end
    local ok = ez.audio.play_wav(PLAY_TMP)
    ez.storage.remove(PLAY_TMP)
    if not ok then return false, "playback failed" end
    return true
end

--- Expand a memo into /sd/recordings/ so it shows up in Voice notes.
--- Returns the WAV path, or nil plus a reason.
--- @function save_to_recordings(id)
function M.save_to_recordings(id)
    if not M.has(id) then return nil, "Memo not received yet" end
    if not ez.storage.exists("/sd/recordings") then
        ez.storage.mkdir("/sd/recordings")
    end
    local path = string.format("/sd/recordings/vm_%s.wav", id)
    local ms, err = ez.audio.ezvm_to_wav(M.path_for(id), path)
    if not ms then return nil, err end
    return path
end

--- Delete the stored memo body.
--- @function delete(id)
function M.delete(id)
    ez.storage.remove(M.path_for(id))
    ez.bus.post("voice/changed", { id = id })
end

local function notify_fail(why)
    require("services.notifications").post({
        title = "Voice memo not sent",
        body = why,
        source = "voice",
    })
end

--- Register the receive hook and the delivery listeners. Called once at boot.
--- @function init()
function M.init()
    if initialized then return end
    initialized = true

    ft.set_auto_accept(function(sender_pub, name, size)
        if ez.storage.get_pref("vm_accept", "1") == "0" then return nil end
        if not name:match("^vm_%x%x%x%x%x%x%x%x%.ezvm$") then return nil end
        if size > MAX_BODY or size < 11 then return nil end
        if not contacts.is_contact(sender_pub) then return nil end
        if not ez.storage.is_sd_available() then return nil end
        ensure_dir()
        -- A resend of the same id replaces the old body instead of
        -- being saved under a "-1" name the bubble would not find.
        ez.storage.remove(M.DIR .. "/" .. name)
        return M.DIR
    end)

    ez.bus.subscribe("file/done", function(_topic, data)
        if type(data) ~= "table" then return end
        if data.role == "tx" then
            local p = pending[data.xfer_id]
            if not p then return end
            pending[data.xfer_id] = nil
            local url, err = sharing.encode_voice(p.id, p.secs)
            if not url then notify_fail(err); return end
            dm.send(p.key, url)
            ez.bus.post("voice/changed", { id = p.id })
        elseif data.role == "rx" and data.path
                and data.path:sub(1, #M.DIR + 1) == M.DIR .. "/" then
            local id = data.path:match("vm_(%x+)%.ezvm$")
            ez.bus.post("voice/changed", { id = id })
        end
    end)

    ez.bus.subscribe("file/error", function(_topic, data)
        if type(data) ~= "table" or data.role ~= "tx" then return end
        local p = pending[data.xfer_id]
        if not p then return end
        pending[data.xfer_id] = nil
        ez.storage.remove(M.path_for(p.id))
        notify_fail(data.error or "transfer failed")
    end)
end

--- @bus voice/changed
--- A voice memo body arrived, was sent, or was deleted.
--- @payload {id}  8-hex memo id

return M
