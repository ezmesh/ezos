-- Coverage walk: ping a fixed peer every 20 s while walking and log where
-- replies come back. See services/coverage_walk.lua for the protocol and
-- the CSV format; the Map screen shows the results.

local ui           = require("ezui")
local screen_mod   = require("ezui.screen")
local contacts_svc = require("services.contacts")
local walk         = require("services.coverage_walk")

local Screen = { title = "Coverage walk" }

function Screen.initial_state()
    local key, name = walk.peer()
    if not key then
        -- Default to the paired home node: always on, so it is the natural
        -- fixed end of a coverage test.
        local ok, hn = pcall(require, "services.home_node")
        local n = ok and hn.get_node() or nil
        if n then key, name = n.pub_hex, (n.name ~= "" and n.name or "Home node") end
    end
    return { peer_key = key, peer_name = name, error = nil }
end

local function pick_peer(self)
    local walker = self
    local contacts = contacts_svc.get_all()
    local Picker = { title = "Ping which node?" }
    function Picker:build()
        local items = {}
        for _, c in ipairs(contacts) do
            items[#items + 1] = ui.list_item({
                title = c.name, subtitle = c.pub_key_hex:sub(1, 16),
                on_press = function()
                    walker:set_state({ peer_key = c.pub_key_hex, peer_name = c.name })
                    screen_mod.pop()
                end,
            })
        end
        if #items == 0 then
            items[1] = ui.padding({ 20, 10, 10, 10 },
                ui.text_widget("No contacts yet", { color = "MUTED" }))
        end
        return ui.vbox({ gap = 0, bg = "BG" }, {
            ui.title_bar("Ping which node?", { back = true }),
            ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items)),
        })
    end
    function Picker:handle_key(k)
        if k.special == "BACKSPACE" or k.special == "ESCAPE" then return "pop" end
    end
    screen_mod.push(screen_mod.create(Picker, {}))
end

-- Counters and measurements go in mono so the digits align (issue #513);
-- status sentences and errors use the word font via `sentence`.
local function line(text, color)
    return ui.padding({ 1, 8, 1, 8 }, ui.text_widget(text, { color = color or "TEXT", font = "mono" }))
end

local function sentence(text, color)
    return ui.padding({ 1, 8, 1, 8 }, ui.text_widget(text, { color = color or "TEXT", wrap = true }))
end

local function fmt_dbm(v) return v and string.format("%d", math.floor(v + 0.5)) or "--" end

local function describe(row)
    if not row then return "no result yet" end
    if not row.ok then return row.mode .. ": no reply" end
    local s = string.format("%s: %s dBm (%s hop)", row.mode, fmt_dbm(row.rssi), tostring(row.hops or 0))
    if row.up_rssi then s = s .. " | node heard " .. fmt_dbm(row.up_rssi) end
    return s
end

function Screen:build(state)
    local running = walk.is_running()
    local st = walk.stats()
    local fix = walk.fix()
    local rows = {}

    rows[#rows + 1] = ui.list_item({
        compact = true,
        title = "Node: " .. (state.peer_name or "<pick>"),
        trailing = state.peer_key and state.peer_key:sub(1, 8) or nil,
        on_press = function() if not running then pick_peer(self) end end,
    })

    rows[#rows + 1] = ui.padding({ 4, 8, 2, 8 }, ui.button(
        running and "Stop walk" or (state.peer_key and "Start walk" or "Pick node first"), {
            on_press = function()
                if running then
                    walk.stop()
                    self:set_state({ error = nil })
                elseif not state.peer_key then
                    pick_peer(self)
                else
                    local ok, err = walk.start(state.peer_key, state.peer_name)
                    self:set_state({ error = (not ok) and err or nil })
                end
            end,
        }))

    if state.error then rows[#rows + 1] = sentence(state.error, "RED") end

    rows[#rows + 1] = sentence(fix
        -- The receiver updates the position every second, so the age is
        -- only worth showing once updates have stopped coming in.
        and ((fix.age or 0) < 2000 and string.format("GPS fix, %s sats", tostring(fix.sats or "?"))
            or string.format("GPS fix, last update %ds ago", math.floor(fix.age / 1000)))
        or (walk.waiting_for_fix() and "Waiting for GPS fix: hold it under open sky"
            or "GPS: no fix (pings still count, no map dot)"),
        fix and "MUTED" or "AMBER")
    rows[#rows + 1] = line(string.format("sent %d | direct %d ok %d lost",
        st.sent, st.direct_ok, st.direct_lost))
    rows[#rows + 1] = line(string.format("via mesh %d ok %d lost", st.dm_ok, st.dm_lost))
    rows[#rows + 1] = line("last " .. describe(walk.last()), "MUTED")
    if walk.path() then rows[#rows + 1] = line(walk.path(), "MUTED") end
    if walk.write_error() then rows[#rows + 1] = sentence(walk.write_error(), "RED") end

    rows[#rows + 1] = ui.list_item({
        compact = true, title = "Open map",
        subtitle = "Green: direct | amber: via mesh only | red: nothing",
        on_press = function()
            local Loader = require("screens.tools.map_loader")
            screen_mod.push(screen_mod.create(Loader, Loader.initial_state()))
        end,
    })

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Coverage walk", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, rows)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Screen:on_enter(resumed)
    -- resumed = true when an overlay on top was popped. The subscriptions
    -- and timers from the first show are still live until on_exit.
    if resumed then return end
    self._sub = ez.bus.subscribe("coverage_walk/changed", function() self:set_state({}) end)
    -- Refresh the GPS line while the screen is open.
    self._timer = ez.system.set_interval(2000, function() self:set_state({}) end)
end

function Screen:on_exit()
    -- The walk keeps running after leaving the screen; only the view stops.
    if self._sub then ez.bus.unsubscribe(self._sub) end
    if self._timer then ez.system.cancel_timer(self._timer) end
    self._sub, self._timer = nil, nil
end
Screen.on_leave = Screen.on_exit

function Screen:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
end

return Screen
