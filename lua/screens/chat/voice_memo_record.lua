-- One-shot voice memo recorder for DM conversations. Starts capturing
-- as soon as the screen opens; Enter (or the MIC side key) stops and
-- sends the memo to the contact, Back discards it. Recording also
-- stops and sends by itself at services.voice_memo.MAX_SECONDS.

local ui = require("ezui")
local screen_mod = require("ezui.screen")
local voice = require("services.voice_memo")
local notifications = require("services.notifications")

local Rec = { title = "Voice memo" }

function Rec.initial_state(contact_key)
    return { contact_key = contact_key }
end

local function elapsed_secs(self)
    local started = self._state.started
    if not started then return 0 end
    return math.max(0, math.floor((ez.system.millis() - started) / 1000))
end

local function fail(self, why)
    notifications.post({
        title = "Voice memo failed", body = why, source = "voice",
        ttl_ms = 3000,
    })
    self._done = true
    screen_mod.pop()
end

local function stop_and_send(self)
    if self._done then return end
    self._done = true
    local ok, err = voice.finish_and_send(self._state.contact_key)
    if not ok then
        notifications.post({
            title = "Voice memo not sent", body = err, source = "voice",
            ttl_ms = 3000,
        })
    else
        notifications.post({
            title = "Sending voice memo",
            body = "The bubble appears once it is delivered",
            source = "voice", ttl_ms = 3000,
        })
    end
    screen_mod.pop()
end

function Rec:on_enter()
    local ok, err = voice.start_recording()
    if not ok then return fail(self, err) end
    self:set_state({ started = ez.system.millis() })
    local me = self
    self._tick = ez.system.set_interval(250, function()
        if me._done then return end
        if elapsed_secs(me) >= voice.MAX_SECONDS then
            stop_and_send(me)
            return
        end
        me:_rebuild()
        screen_mod.invalidate()
    end)
    self._mic_sub = ez.bus.subscribe("key/down", function(_, k)
        if k and k.special == "MIC" then stop_and_send(me) end
    end)
    -- The recorder's own safety cap can end the session first.
    self._stop_sub = ez.bus.subscribe("audio/recording_stopped", function()
        if not me._done then fail(me, "Recording stopped") end
    end)
end

function Rec:on_exit()
    if self._tick then ez.system.cancel_timer(self._tick); self._tick = nil end
    if self._mic_sub then ez.bus.unsubscribe(self._mic_sub); self._mic_sub = nil end
    if self._stop_sub then ez.bus.unsubscribe(self._stop_sub); self._stop_sub = nil end
    -- Backing out (or any other exit) before sending discards the take.
    if not self._done then
        self._done = true
        voice.cancel_recording()
    end
end

function Rec:build(state)
    local secs = elapsed_secs(self)
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Voice memo", { back = true }),
        ui.padding({ 16, 12, 12, 12 }, ui.vbox({ gap = 8 }, {
            ui.text_widget(string.format("Recording... %d / %d s",
                secs, voice.MAX_SECONDS), { color = "ERROR" }),
            ui.text_widget("Press Enter to stop and send. Back discards it.",
                { wrap = true, color = "TEXT_MUTED", font = "ark12" }),
        })),
        ui.spacer({ grow = 1 }),
        ui.hint_bar({ { "Enter", "send" }, { "back", "discard" } }),
    })
end

function Rec:handle_key(key)
    if key.special == "ENTER" then
        stop_and_send(self)
        return "handled"
    end
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return Rec
