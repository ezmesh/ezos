-- Settings -> Remote control (issue #320): turn the WiFi remote-control
-- listener on or off, pick the idle auto-off, pair a host and forget
-- paired hosts. The listener and its security rules are in C++
-- (src/remote/wifi_remote.cpp); services/remote_wifi holds the prefs and
-- shows the pairing confirm dialog.

local ui     = require("ezui")
local dialog = require("ezui.dialog")
local rw     = require("services.remote_wifi")

local RemoteWifi = { title = "Remote control" }

local IDLE_LABELS = {}
for i, m in ipairs(rw.IDLE_CHOICES) do IDLE_LABELS[i] = m .. " min" end

local function snapshot()
    return {
        status = ez.remote.wifi_status(),
        hosts  = ez.remote.wifi_hosts(),
        idle   = rw.idle_minutes(),
    }
end

function RemoteWifi.initial_state()
    local s = snapshot()
    s.message = nil
    return s
end

function RemoteWifi:_refresh(extra)
    if not self._alive then return end
    local s = snapshot()
    for k, v in pairs(extra or {}) do s[k] = v end
    self:set_state(s)
end

function RemoteWifi:on_enter()
    -- Bring WiFi back if the idle timeout turned it off (services.wifi_power).
    require("services.wifi_power").need("rc_screen")
    self._alive = true
    if not self._sub then
        self._sub = ez.bus.subscribe("remote/changed", function() self:_refresh() end)
    end
    -- Status line (client, idle countdown, pairing window) changes on
    -- its own; poll once per second while the screen is open.
    if not self._timer then
        self._timer = ez.system.set_interval(1000, function() self:_refresh() end)
    end
end

function RemoteWifi:on_leave()
    self._alive = false
end

function RemoteWifi:on_exit()
    require("services.wifi_power").release("rc_screen")
    self._alive = false
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
    if self._timer then ez.system.cancel_timer(self._timer); self._timer = nil end
end

local function heading(text)
    return ui.padding({ 10, 8, 4, 8 }, ui.text_widget(text, { color = "ACCENT", font = "ark12" }))
end

local function note(text)
    return ui.padding({ 2, 8, 6, 8 },
        ui.text_widget(text, { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
end

local function status_line(st)
    -- The toggle already shows "off"; nothing to add then.
    if not st.enabled then return nil end
    local s = "Listening on " .. st.ip .. ":" .. st.port
    if st.client then s = s .. " | connected: " .. st.client_ip end
    local left = math.floor((st.idle_left_s or 0) / 60)
    return s .. " | off in " .. left .. " min"
end

function RemoteWifi:build(state)
    local st = state.status
    local c = {}

    c[#c + 1] = ui.padding({ 4, 6, 2, 6 },
        ui.toggle("Remote control over Wi-Fi", st.enabled, {
            on_change = function(val)
                local ok, err = rw.set_enabled(val)
                self:_refresh({ message = (not ok) and ("Not started: " .. tostring(err)) or nil })
            end,
        }))
    local status = status_line(st)
    if status then c[#c + 1] = note(status) end
    if state.message then c[#c + 1] = note(state.message) end
    c[#c + 1] = note("Lets a paired computer on this network run the remote "
        .. "tool (screenshots, keys, Lua, files). Always off after a reboot. "
        .. "Only private (LAN) addresses are answered.")

    local sel = 2
    for i, m in ipairs(rw.IDLE_CHOICES) do if m == state.idle then sel = i end end
    c[#c + 1] = ui.padding({ 2, 6, 2, 6 }, ui.text_widget("Turn off when idle for", { font = "ark12" }))
    c[#c + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(IDLE_LABELS, {
            value = sel,
            on_change = function(idx)
                local m = rw.IDLE_CHOICES[idx] or 30
                rw.set_idle_minutes(m)
                self:_refresh({ message = st.enabled and "Applies the next time it is turned on" or nil })
            end,
        }))

    c[#c + 1] = heading("Pairing")
    if st.pairing then
        c[#c + 1] = note("Waiting for a host (2 min). On the computer run:")
        c[#c + 1] = note("ez_remote.py --ip " .. (st.ip ~= "" and st.ip or "<ip>") .. " --pair")
        c[#c + 1] = note("Accept here only if both show the same code.")
        c[#c + 1] = ui.list_item({ title = "Stop pairing", on_press = function()
            ez.remote.wifi_pair(false)
            self:_refresh()
        end })
    else
        c[#c + 1] = ui.list_item({ title = "Pair a host",
            subtitle = st.enabled and "Opens a 2-minute window" or "Turn remote control on first",
            on_press = function()
                if not st.enabled then return end
                if #state.hosts >= 4 then
                    self:_refresh({ message = "4 hosts paired: forget one first" })
                    return
                end
                ez.remote.wifi_pair(true)
                self:_refresh()
            end })
    end

    c[#c + 1] = heading("Paired hosts")
    if #state.hosts == 0 then
        c[#c + 1] = note("None")
    end
    for i, h in ipairs(state.hosts) do
        c[#c + 1] = ui.list_item({ title = "Host " .. h.fp, subtitle = "Press to forget",
            on_press = function()
                dialog.confirm({ title = "Forget host?",
                                 message = "Host " .. h.fp .. " must pair again to connect.",
                                 ok_label = "Forget" }, function()
                    ez.remote.wifi_forget(i)
                    self:_refresh({ message = "Forgot host " .. h.fp })
                end)
            end })
    end

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Remote control", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, c)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function RemoteWifi:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return RemoteWifi
