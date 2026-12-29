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

-- msg_tone colours the status line: MUTED for progress and success,
-- AMBER when something needs the user's attention (a failed request).
function Weather:refresh(force)
    self:set_state({ msg = "Asking home node...", msg_tone = "MUTED" })
    feeds.refresh_wx(function(ok, msg, via)
        local text
        if not ok then text = msg
        elseif msg == "updated" then text = "Updated"
        elseif msg == "unchanged" then text = "Up to date"
        else text = "" end
        if text ~= "" and via then text = text .. (via == "lan" and " (via LAN)" or " (via mesh)") end
        self:set_state({ msg = text, msg_tone = ok and "MUTED" or "AMBER" })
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
            rows[#rows + 1] = ui.paragraph(state.msg, { color = state.msg_tone or "MUTED" })
        end
        rows[#rows + 1] = ui.list_item({ title = "Refresh", subtitle = "Ask the home node now",
            on_press = function() self:refresh(true) end })
        rows[#rows + 1] = ui.list_item({ title = "Set location from GPS",
            subtitle = "Owner only, rounded to about 11 km",
            on_press = function()
                self:set_state({ msg = "Setting location...", msg_tone = "MUTED" })
                feeds.set_location_from_gps(function(ok, msg)
                    self:set_state({ msg = ok and "Location set; refresh in a minute" or msg,
                        msg_tone = ok and "MUTED" or "AMBER" })
                end)
            end })
    end
    if not wx then
        rows[#rows + 1] = ui.empty_state({ icon = "sun", title = "No forecast yet",
            body = "The home node needs Wi-Fi and a location.", h = 110 })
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
            local head = feeds.wmo_label(cur.code)
            if cur.temp then head = temp_text(cur.temp) .. "  " .. head end
            rows[#rows + 1] = ui.paragraph(head, { font = "ark16", wrap = false })
            -- Leave out values the feed did not provide rather than print "?".
            local parts = {}
            if cur.wind then parts[#parts + 1] = "Wind " .. cur.wind .. " km/h" end
            if cur.precip then parts[#parts + 1] = string.format("Rain %.1f mm", cur.precip) end
            if #parts > 0 then rows[#rows + 1] = ui.paragraph(table.concat(parts, "  "), { wrap = false, font = "mono" }) end
        else
            rows[#rows + 1] = ui.paragraph("Forecast has expired", { color = "AMBER", wrap = false })
        end
        rows[#rows + 1] = ui.paragraph(string.format("Area %.1f, %.1f | %s",
            wx.lat, wx.lon, age_text(wx.fetched)), { color = "MUTED", wrap = false, font = "mono" })
        actions()
        for i = first + 1, #wx.hours do
            local h = wx.hours[i]
            local rain = (h.precip and h.precip > 0) and string.format("  %.1fmm", h.precip) or ""
            -- Hourly rows are a table: mono keeps the time and temperature
            -- columns aligned from row to row.
            rows[#rows + 1] = ui.paragraph(string.format("%s  %4s  %s%s",
                hour_label(h.time), h.temp and temp_text(h.temp) or "", feeds.wmo_label(h.code), rain),
                { wrap = false, font = "mono" })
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
