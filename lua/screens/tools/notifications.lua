-- Notifications center: list of recent notifications.
--
-- Tap (or ENTER) on an entry that has an action opens a context menu
-- with the action + Dismiss as separate buttons -- earlier this fired
-- the action immediately, which meant accidentally hovering Enter on
-- the OTA "Firmware ready" notice was enough to reboot the device.
-- Notifications without an action dismiss directly (still the old
-- behaviour). BACKSPACE on the focused entry dismisses just that
-- one; the empty-list path returns the user to the previous screen
-- so the back key still feels intuitive.

local ui         = require("ezui")
local screen_mod = require("ezui.screen")
local notifications = require("services.notifications")

-- Push a small action picker so destructive notification actions
-- (reboot, etc) need a deliberate second click.
local function show_action_menu(n)
    local Menu = { title = n.title or "Notification" }

    function Menu:build(_state)
        local items = {}
        items[#items + 1] = ui.title_bar(n.title or "Notification",
            { back = true })

        if n.body and n.body ~= "" then
            items[#items + 1] = ui.padding({ 8, 12, 6, 12 },
                ui.text_widget(n.body,
                    { font = "ark10", color = "MUTED", wrap = true }))
        end

        local actions = {}
        if n.action and type(n.action.on_press) == "function" then
            actions[#actions + 1] = ui.list_item({
                title    = n.action.label or "Run",
                subtitle = "Run this notification's action",
                on_press = function()
                    -- Pop the menu first so a long action (e.g. a
                    -- reboot that returns immediately) doesn't leave
                    -- a stale menu instance focused.
                    screen_mod.pop()
                    n.action.on_press()
                end,
            })
        end
        actions[#actions + 1] = ui.list_item({
            title    = "Dismiss",
            subtitle = "Remove from this list",
            on_press = function()
                notifications.dismiss(n.id)
                screen_mod.pop()
            end,
        })
        actions[#actions + 1] = ui.list_item({
            title    = "Cancel",
            subtitle = "Keep notification, go back",
            on_press = function() screen_mod.pop() end,
        })

        items[#items + 1] = ui.scroll({ grow = 1 },
            ui.vbox({ gap = 0 }, actions))

        items[#items + 1] = ui.hint_bar({ { "enter", "select" }, { "back", "back" } })
        return ui.vbox({ gap = 0, bg = "BG" }, items)
    end

    function Menu:handle_key(k)
        if k.special == "BACKSPACE" or k.special == "ESCAPE" then
            return "pop"
        end
        return nil
    end

    screen_mod.push(screen_mod.create(Menu, {}))
end

-- no_toast: the list already shows every notification; a toast would
-- cover the newest row (see ezui.screen toast subscriber).
local Center = { title = "Notifications", no_toast = true }

local function fmt_age(ts_ms)
    local now = ez.system.millis()
    local age = math.max(0, math.floor((now - (ts_ms or now)) / 1000))
    if age < 60    then return age .. "s" end
    if age < 3600  then return math.floor(age / 60) .. "m" end
    if age < 86400 then return math.floor(age / 3600) .. "h" end
    return math.floor(age / 86400) .. "d"
end

function Center.initial_state()
    return { focus_id = nil }
end

function Center:on_enter()
    -- Mark non-sticky as read once the user actually sees the list.
    notifications.mark_all_read()

    -- on_enter also runs on resume (after an overlay is popped):
    -- subscribe only once, on_exit unsubscribes.
    if not self._sub then
        self._sub = ez.bus.subscribe("notifications/changed", function()
            self:set_state({})
        end)
    end
end

function Center:on_exit()
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
end

function Center:build(state)
    local items = notifications.list()
    local content = {}

    local dnd = ez.storage.get_pref("dnd_manual", "0") == "1"
    local hints = {
        { "D", dnd and "DND off" or "do not disturb" },
        { "back", "back" },
    }

    if #items == 0 then
        return ui.vbox({ gap = 0, bg = "BG" }, {
            ui.empty_state({
                icon  = "bell",
                title = dnd and "Do not disturb" or "All quiet",
                body  = "Mesh alerts and mentions land here.",
                grow  = 1,
            }),
            ui.hint_bar(hints),
        })
    end

    if dnd then
        content[#content + 1] = ui.section_label("Do not disturb on")
    end
    content[#content + 1] = ui.section_label("Recent", { count = #items })
    for _, n in ipairs(items) do
        local icon = "bell"
        if n.source == "ota" then icon = "upload"
        elseif n.source == "dm" then icon = "msg"
        elseif n.source == "channel" then icon = "hash"
        elseif n.source == "battery" or n.source == "power" then icon = "power"
        elseif n.source == "sd" then icon = "sd"
        elseif n.source == "file" then icon = "file"
        elseif n.source == "gps" then icon = "gps"
        end

        local sub = fmt_age(n.timestamp)
        if n.body and n.body ~= "" then sub = sub .. " | " .. n.body end

        content[#content + 1] = ui.list_item({
            title    = n.title,
            subtitle = sub,
            icon     = icon,
            trailing = (n.action and n.action.label) or nil,
            on_press = function()
                if n.action and type(n.action.on_press) == "function" then
                    -- Open an action menu instead of running the action
                    -- straight from a list-item press, so the user has to
                    -- confirm destructive ones (notably the OTA reboot).
                    show_action_menu(n)
                else
                    notifications.dismiss(n.id)
                end
            end,
        })
    end

    -- Bulk-dismiss action so users with a long list don't have to
    -- backspace through every entry.
    content[#content + 1] = ui.padding({ 8, 8, 8, 8 },
        ui.button("Dismiss all", {
            on_press = function()
                for _, n in ipairs(notifications.list()) do
                    notifications.dismiss(n.id)
                end
                self:set_state({})
            end,
        }))

    table.insert(hints, 1, { "enter", "open" })
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        ui.hint_bar(hints),
    })
end

function Center:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    -- D flips the manual Do Not Disturb override (same pref as
    -- Settings > Notifications).
    if (key.character == "d" or key.character == "D") and not key.alt then
        self:toggle_dnd()
        return "handled"
    end
    return nil
end

function Center:toggle_dnd()
    local on = ez.storage.get_pref("dnd_manual", "0") == "1"
    ez.storage.set_pref("dnd_manual", on and "0" or "1")
    self:set_state({})
end

-- Actions sheet (Alt+M or the top bar "more" icon).
function Center:menu()
    local on = ez.storage.get_pref("dnd_manual", "0") == "1"
    return {
        { title = on and "Turn off Do Not Disturb" or "Turn on Do Not Disturb",
          key = "d", on_press = function() self:toggle_dnd() end },
    }
end

return Center
