-- Voice memo bubbles (vm/v1 share URLs) for DM conversations: the card
-- descriptor drawn by chat_bubble and the context-menu actions (play,
-- save, delete). Nothing here fires from a bare tap on the bubble;
-- playback blocks the UI, so it always sits behind the menu.

local ui = require("ezui")
local sharing_svc = require("services.sharing")
local voice = require("services.voice_memo")
local notifications = require("services.notifications")

local voice_share = {}

local function fmt_dur(secs)
    return string.format("%d:%02d", secs // 60, secs % 60)
end

--- Card descriptor for a message that carries a vm/v1 URL, else nil.
--- @function card_for_message(msg)
function voice_share.card_for_message(msg)
    local share = sharing_svc.parse(msg.text or "")
    if not share or share.kind ~= "voice" then return nil end
    local have = voice.has(share.id)
    return {
        kind_label = "VOICE",
        title = fmt_dur(share.duration),
        action_hint = have and "Open menu to play" or "Audio not on this device",
        disabled = not have,
    }
end

local function toast(title, body)
    notifications.post({ title = title, body = body, source = "voice", ttl_ms = 3000 })
end

--- Context-menu items for a vm/v1 message, empty for other messages.
--- @function build_actions(msg)
function voice_share.build_actions(msg)
    local share = sharing_svc.parse(msg.text or "")
    if not share or share.kind ~= "voice" then return {} end
    local screen_mod = require("ezui.screen")
    local id = share.id
    local out = {}

    out[#out + 1] = ui.list_item({
        title = "Voice memo " .. fmt_dur(share.duration),
        subtitle = voice.has(id) and "Stored on the SD card"
            or "Not on this device (deleted or not received)",
        disabled = true,
    })
    if not voice.has(id) then return out end

    out[#out + 1] = ui.list_item({
        title = "Play",
        subtitle = "Blocks the screen until it ends",
        on_press = function()
            screen_mod.pop()
            local ok, err = voice.play(id)
            if not ok then toast("Cannot play memo", err) end
        end,
    })
    out[#out + 1] = ui.list_item({
        title = "Save to recordings",
        subtitle = "Copy as a WAV into /sd/recordings",
        on_press = function()
            local path, err = voice.save_to_recordings(id)
            screen_mod.pop()
            if path then toast("Saved", path) else toast("Save failed", err) end
        end,
    })
    out[#out + 1] = ui.list_item({
        title = "Delete audio",
        subtitle = "Keeps the chat bubble",
        on_press = function()
            voice.delete(id)
            screen_mod.pop()
        end,
    })
    return out
end

return voice_share
