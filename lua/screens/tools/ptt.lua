-- Push-to-talk (issue #260): pick a contact, then hold the mic key
-- (bottom-left "0" key) or Space to talk; release to listen. Enter
-- toggles talking for hands-free use. Transport, floor and power rules
-- are in services/ptt.lua.

local ui = require("ezui")
local ptt = require("services.ptt")
local contacts = require("services.contacts")

local S = { title = "Push to talk", update_ms = 30 }

local function clean(s) return (s or ""):gsub("[^\32-\126]", "?"):sub(1, 32) end

function S:on_enter(resumed)
    -- resumed = true when an overlay on top was popped. The subscriptions
    -- and timers from the first show are still live until on_exit.
    if resumed then return end
    self._sub = ez.bus.subscribe("ptt/state", function() self:set_state({}) end)
end

function S:on_exit()
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
    ptt.close()
end

local function open(self, c)
    self:set_state({ peer = c.pub_key_hex, name = clean(c.name), status = "Connecting..." })
    ptt.open(c.pub_key_hex, function(ok, err)
        self:set_state({ status = ok and "Connected" or ("No answer: " .. tostring(err)) })
    end)
end

-- Time the talk key may be up before the transmission ends. A thumb
-- that slips off the key for a moment, or a single missed matrix scan,
-- then continues the same transmission instead of sending END and
-- starting a new one (which also flips the listener's screen between
-- "talking" and "Ready").
local RELEASE_GRACE_MS = 400

-- Hold-to-talk: polled because the keyboard sends no release events.
-- "0" is the mic key (matrix 0,6), " " the space bar.
function S:update()
    if not self._state or not self._state.peer then return end
    local held = ez.keyboard.is_held("0") or ez.keyboard.is_held(" ")
    if held then
        self._release_at = nil
        if not self._key_talk then
            self._key_talk = true
            local ok, err = ptt.talk_start()
            if not ok then self:set_state({ status = "Cannot talk: " .. tostring(err) }) end
        end
    elseif self._key_talk then
        local now = ez.system.millis()
        if not self._release_at then
            self._release_at = now + RELEASE_GRACE_MS
        elseif now - self._release_at >= 0 then
            self._release_at = nil
            self._key_talk = false
            if not self._latched then ptt.talk_stop() end
        end
    end
end

function S:build(state)
    if not state.peer then
        local rows = {}
        for _, c in ipairs(contacts.get_all()) do
            local this = self
            rows[#rows + 1] = ui.list_item({
                title = clean(c.name), subtitle = c.pub_key_hex:sub(1, 8),
                on_press = function() open(this, c) end,
            })
        end
        if #rows == 0 then
            return ui.vbox({ gap = 0, bg = "BG" }, {
                ui.title_bar("Push to talk", { back = true }),
                ui.empty_state({ icon = "mic", title = "No contacts yet",
                    body = "Add one first in Chat > Swap contacts (Wi-Fi).", grow = 1 }),
                ui.hint_bar({ { "back", "back" } }),
            })
        end
        return ui.vbox({ gap = 0, bg = "BG" }, {
            ui.title_bar("Push to talk", { back = true }),
            ui.paragraph("Pick a contact within Wi-Fi range", { color = "MUTED" }),
            ui.scroll({ grow = 1 }, ui.vbox({ gap = 2 }, rows)),
            ui.hint_bar({ { "enter", "open" }, { "back", "back" } }),
        })
    end
    local s = ptt.state()
    local big, color
    if s.talking then big, color = "TALKING", "RED"
    elseif s.peer_talking then big, color = state.name .. " is talking", "ACCENT"
    elseif s.connected then big, color = "Ready", "TEXT"
    else big, color = "Not connected", "MUTED" end
    return ui.vbox({ gap = 6, bg = "BG" }, {
        ui.title_bar("Talk: " .. state.name, { back = true }),
        ui.paragraph(big, { color = color, font = "large", wrap = false }),
        ui.paragraph(state.status or "", { color = "MUTED" }),
        ui.paragraph("Hold the mic key or Space to talk. Enter latches talk on/off.",
                     { color = "MUTED" }),
        ui.spacer(),
        ui.hint_bar({ { "space", "hold to talk" }, { "back", "back" } }),
    })
end

function S:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    if self._state and self._state.peer and key.special == "ENTER" then
        if self._latched then
            self._latched = false
            ptt.talk_stop()
        else
            local ok, err = ptt.talk_start()
            self._latched = ok
            if not ok then self:set_state({ status = "Cannot talk: " .. tostring(err) }) end
        end
        self:set_state({})
        return true
    end
end

return S
