-- Weather forecast from the paired home node (issue #267). The node
-- fetches it over its WiFi; this screen shows the cached copy and asks
-- the node for a newer one on entry (rate-limited in services.home_feeds)
-- or on demand.
local ui = require("ezui")
local feeds = require("services.home_feeds")

local Weather = { title = "Weather" }

function Weather.initial_state() return { msg = "" } end

local function age_text(fetched)
    local now = ez.system.get_time_unix()
    if now == 0 or fetched == 0 then return "age unknown" end
    local s = now - fetched
    if s < 0 then s = 0 end
    if s < 3600 then return (s // 60) .. " min ago" end
    if s < 2 * 86400 then return (s // 3600) .. " h ago" end
    return (s // 86400) .. " days ago"
end

local function hour_label(t)
    local tz = ez.system.get_timezone() or 0
    local h = ((t + math.floor(tz * 3600)) // 3600) % 24
    return string.format("%02d:00", h)
end

local function temp_text(t) return t and (t .. "C") or "?C" end

function Weather:refresh(force)
    self:set_state({ msg = "Asking home node..." })
    feeds.refresh_wx(function(ok, msg)
        local text
        if not ok then text = msg
        elseif msg == "updated" then text = "Updated"
        elseif msg == "unchanged" then text = "Up to date"
        else text = "" end
        self:set_state({ msg = text })
    end, { force = force })
end

function Weather:on_enter()
    local wx = feeds.get_wx()
    local now = ez.system.get_time_unix()
    -- Only ask when the copy is missing or older than an hour.
    if not wx or now == 0 or now - wx.fetched > 3600 then self:refresh(false) end
end

function Weather:build(state)
    local rows = {}
    local wx = feeds.get_wx()
    local function actions()
        if state.msg ~= "" then
            rows[#rows + 1] = ui.text_widget(state.msg, { wrap = true, color = "AMBER" })
        end
        rows[#rows + 1] = ui.list_item({ title = "Refresh", subtitle = "Ask the home node now",
            on_press = function() self:refresh(true) end })
        rows[#rows + 1] = ui.list_item({ title = "Set location from GPS",
            subtitle = "Owner only, rounded to about 11 km",
            on_press = function()
                self:set_state({ msg = "Setting location..." })
                feeds.set_location_from_gps(function(ok, msg)
                    self:set_state({ msg = ok and "Location set; refresh in a minute" or msg })
                end)
            end })
    end
    if not wx then
        rows[#rows + 1] = ui.text_widget(
            "No forecast yet. The home node needs Wi-Fi and a location (owner: Set location from GPS).",
            { wrap = true, color = "MUTED" })
        actions()
    else
        -- First hour that has not ended yet.
        local now = ez.system.get_time_unix()
        local first = 1
        if now > 0 then
            for i, h in ipairs(wx.hours) do
                if h.time + 3600 > now then first = i; break end
                first = i + 1
            end
        end
        local cur = wx.hours[first]
        if cur then
            rows[#rows + 1] = ui.text_widget(temp_text(cur.temp) .. "  " .. feeds.wmo_label(cur.code),
                { color = "TEXT" })
            rows[#rows + 1] = ui.text_widget(string.format("Wind %s km/h  Rain %s mm",
                cur.wind or "?", cur.precip and string.format("%.1f", cur.precip) or "?"))
        else
            rows[#rows + 1] = ui.text_widget("Forecast has expired", { color = "AMBER" })
        end
        rows[#rows + 1] = ui.text_widget(string.format("Area %.1f, %.1f | %s",
            wx.lat, wx.lon, age_text(wx.fetched)), { color = "MUTED" })
        actions()
        for i = first + 1, #wx.hours do
            local h = wx.hours[i]
            local rain = (h.precip and h.precip > 0) and string.format("  %.1fmm", h.precip) or ""
            rows[#rows + 1] = ui.text_widget(string.format("%s  %4s  %s%s",
                hour_label(h.time), temp_text(h.temp), feeds.wmo_label(h.code), rain))
        end
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Weather", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 2 }, rows)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Weather:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
end

return Weather
