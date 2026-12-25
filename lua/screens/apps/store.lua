-- App Store (issue #206 phase 3): browse and install store packages.
--
-- Needs WiFi. On open it fetches the signed index for the device's
-- release channel (Settings -> Firmware update, pref ota_channel) via
-- services.package_store, verifies it with the store key and lists
--   Update available / Installed / Available
-- Available hides packages this firmware can not run (api, min_firmware)
-- and revoked versions. Installing downloads the archive to
-- /fs/pkg/incoming/<id>.ezpkg, checks its sha256 against the index and
-- hands it to services.packages.install_file, which checks the package
-- signature and every file again. Store packages are signed, so they
-- install with sideloading off.
--
-- Keys: Enter = install / update / open, Alt+M = actions (Install,
-- Update, Open, Uninstall, Details, Refresh), Backspace = back.
-- Bluetooth is paused while the screen is open: with BLE and WiFi both
-- up there is too little internal RAM for a TLS connect (issue #382).

local ui         = require("ezui")
local screen_mod = require("ezui.screen")
local dialog     = require("ezui.dialog")
local packages   = require("services.packages")
local store      = require("services.package_store")

local ascii = require("util.charset").ascii

local Store = { title = "App Store", no_restore = true }

local WIFI_TAG = "pkg_store"

local function kb(n) return math.floor((n or 0) / 1024 + 0.5) .. " KB" end

local function muted(text)
    return ui.padding({ 0, 10, 6, 10 },
        ui.text_widget(text, { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
end

local function body(text)
    return ui.padding({ 6, 10, 4, 10 },
        ui.text_widget(text, { wrap = true, color = "TEXT", font = "ark12" }))
end

local function heading(text)
    return ui.padding({ 10, 10, 2, 10 },
        ui.text_widget(text, { color = "ACCENT", font = "ark12" }))
end

function Store.initial_state()
    return { loading = true, channel = store.channel() }
end

-- ---------------------------------------------------------------------
-- Network
-- ---------------------------------------------------------------------

function Store:_refresh()
    local me = self
    self:set_state({ loading = true, error = false, channel = store.channel() })
    require("services.wifi_power").when_connected(WIFI_TAG, function(ok)
        if me._closed then return end
        if not ok then
            me:set_state({ loading = false,
                error = "Wi-Fi not connected. Connect in Settings -> Wi-Fi, then Refresh." })
            return
        end
        spawn(function()
            local doc, err = store.fetch_index(me._state.channel)
            if me._closed then return end
            if not doc then
                me:set_state({ loading = false, error = ascii(err) })
            else
                me:set_state({ loading = false, error = false, doc = doc })
            end
        end)
    end, 15000)
end

function Store:on_enter(resumed)
    if resumed then
        -- Back from Details or a dialog: the installed set may have changed.
        self:set_state({})
        return
    end
    self._closed = false
    if not self._ble_paused then
        local ok, ble = pcall(require, "services.ble_companion")
        self._ble_paused = ok and ble.pause() or false
    end
    self:_refresh()
end

function Store:on_exit()
    self._closed = true
    require("services.wifi_power").release(WIFI_TAG)
    if self._ble_paused then
        self._ble_paused = false
        pcall(function() require("services.ble_companion").resume() end)
    end
end

-- ---------------------------------------------------------------------
-- Actions
-- ---------------------------------------------------------------------

local function find_row(self, id)
    local doc = self._state.doc
    if not doc then return nil end
    for _, r in ipairs(store.rows(doc)) do
        if r.id == id then return r end
    end
    return nil
end

-- Font-safe text that keeps line breaks (ascii() turns them into "?").
local function lines_ascii(text)
    local out = {}
    for line in (tostring(text) .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = ascii(line) end
    return table.concat(out, "\n")
end

local function show_message(title, text)
    dialog.confirm({ title = title, message = lines_ascii(text), ok_label = "OK",
        cancel_label = "Close" })
end

local function open_app(id)
    local ok, err = packages.launch(id)
    if not ok then show_message("Cannot open", tostring(err)) end
end

function Store:_install(row)
    local e = row.entry
    if not e or self._state.busy then return end
    local me = self
    self:set_state({ busy = e.name, progress = 0, phase = "Downloading" })
    spawn(function()
        local rec, err = store.install(e, function(done, total)
            if me._closed then return end
            me:set_state({ progress = total > 0 and done / total or 0,
                phase = done >= total and "Installing" or "Downloading" })
        end, me._state.doc)
        if me._closed then return end
        me:set_state({ busy = false, progress = false, phase = false })
        if rec then
            dialog.confirm({ title = "Installed",
                message = ascii(rec.name .. " " .. rec.version ..
                    " is installed. Find it in the Menu, or open it now."),
                ok_label = "Open", cancel_label = "Close" },
                function() open_app(rec.id) end)
        else
            dialog.confirm({ title = "Install failed", message = lines_ascii(err),
                ok_label = "Retry", cancel_label = "Close" },
                function() me:_install(row) end)
        end
    end)
end

function Store:_confirm_install(row)
    local e = row.entry
    if not e then return end
    local lines = {
        e.name .. " " .. e.version,
        e.summary or "",
        "Download: " .. kb(e.size),
    }
    if row.rec then
        lines[#lines + 1] = "Replaces installed version " .. row.rec.version .. "."
    end
    lines[#lines + 1] = "Signed by the ezOS store."
    local me = self
    dialog.confirm({
        title    = row.rec and ("Update " .. e.name .. "?") or ("Install " .. e.name .. "?"),
        message  = lines_ascii(table.concat(lines, "\n")),
        ok_label = row.rec and "Update" or "Install",
    }, function() me:_install(row) end)
end

local function confirm_uninstall(self, row)
    local rec = row.rec
    if not rec then return end
    local me = self
    dialog.confirm({
        title = "Uninstall " .. rec.name .. "?",
        message = "Removes the app's files. Saved scores and settings are kept.",
        ok_label = "Uninstall",
    }, function()
        local ok, err = packages.uninstall(rec.id)
        if not ok then show_message("Uninstall failed", tostring(err)) end
        me:set_state({})
    end)
end

-- Primary action for Enter on a row.
function Store:_activate(row)
    if self._state.busy then return end
    if row.state == "installed" then
        open_app(row.id)
    else
        self:_confirm_install(row)
    end
end

-- ---------------------------------------------------------------------
-- Details
-- ---------------------------------------------------------------------

local Details = { title = "App details", no_restore = true }

function Details:build(state)
    local row = state.store_inst and find_row(state.store_inst, state.id)
    local items = {}
    if not row then
        items[#items + 1] = body("This app is no longer listed.")
    else
        local e, rec = row.entry, row.rec
        self.title = ascii(row.name)
        items[#items + 1] = body(ascii((e and e.summary) or (rec and rec.summary) or "No description."))
        items[#items + 1] = heading("Details")
        if e then
            items[#items + 1] = muted("Store version " .. e.version .. " | API " .. e.api ..
                " | " .. kb(e.size))
            if e.min_firmware then
                items[#items + 1] = muted("Needs firmware " .. e.min_firmware .. " or newer")
            end
            items[#items + 1] = muted("Category: " .. (e.category or "apps"))
        else
            items[#items + 1] = muted("Not in the " .. state.store_inst._state.channel ..
                " store index (sideloaded or withdrawn).")
        end
        if rec then
            items[#items + 1] = muted("Installed " .. rec.version .. " | " ..
                (rec.signed and "signed" or "unsigned (sideload)") ..
                " | via " .. (rec.source or "?"))
        end
        if row.revoked then
            items[#items + 1] = body("The installed version was withdrawn from the store" ..
                (type(row.revoked.reason) == "string" and (": " .. ascii(row.revoked.reason)) or "") ..
                ". Update or uninstall it.")
        end
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar(self.title, { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items)),
        ui.hint_bar({ { "back", "back" } }),
    })
end

function Details:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

local function show_details(self, row)
    screen_mod.push(screen_mod.create(Details, { id = row.id, store_inst = self }))
end

-- ---------------------------------------------------------------------
-- View
-- ---------------------------------------------------------------------

local function row_subtitle(row)
    local e, rec = row.entry, row.rec
    if row.state == "update" then
        return "Update: " .. rec.version .. " -> " .. e.version
    end
    if row.state == "installed" then
        local s = "Installed " .. rec.version
        if row.revoked then s = s .. " | withdrawn" end
        if not rec.signed then s = s .. " | sideload" end
        return s
    end
    return e.version .. " | " .. kb(e.size) .. " | " .. (e.summary or "")
end

function Store:build(state)
    local items = {}
    local hints = { { "back", "back" } }
    if state.busy then
        items[#items + 1] = heading(state.phase or "Working")
        items[#items + 1] = body(state.busy)
        items[#items + 1] = ui.padding({ 4, 14, 4, 14 }, ui.progress(state.progress or 0))
        items[#items + 1] = muted("Keep Wi-Fi in range until the install finishes.")
    elseif state.loading then
        items[#items + 1] = body("Loading the " .. state.channel .. " store...")
    elseif state.error then
        items[#items + 1] = body(state.error)
        items[#items + 1] = ui.padding({ 6, 14, 4, 14 }, ui.button("Retry", {
            on_press = function() self:_refresh() end,
        }))
        hints = { { "enter", "retry" }, { "back", "back" } }
    else
        local rows = store.rows(state.doc)
        local groups = {
            { state = "update",    label = "Update available" },
            { state = "installed", label = "Installed" },
            { state = "available", label = "Available" },
        }
        for _, g in ipairs(groups) do
            local any = false
            for _, row in ipairs(rows) do
                if row.state == g.state then
                    if not any then items[#items + 1] = heading(g.label) any = true end
                    local me = self
                    items[#items + 1] = ui.list_item({
                        title = ascii(row.name),
                        subtitle = ascii(row_subtitle(row)),
                        icon = "package",
                        store_id = row.id,
                        on_press = function() me:_activate(row) end,
                    })
                end
            end
        end
        if #rows == 0 then
            items[#items + 1] = body("No apps in the " .. state.channel .. " store yet.")
        end
        items[#items + 1] = muted("Channel: " .. state.channel ..
            " (Settings -> Firmware update) | index " .. ascii(state.doc.generated or "?"))
        hints = { { "enter", "install/open" }, { "Alt+M", "actions" }, { "back", "back" } }
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("App Store", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items)),
        ui.hint_bar(hints),
    })
end

function Store:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        -- Leaving mid-install would hide the result; the install itself
        -- would still finish in the background.
        if self._state.busy then return "handled" end
        return "pop"
    end
    return nil
end

function Store.menu(inst)
    local items = {}
    if inst._state.busy then return items end
    local f = require("ezui.focus").current()
    local row = f and f.store_id and find_row(inst, f.store_id)
    if row then
        if row.state == "available" then
            items[#items + 1] = { title = "Install", on_press = function() inst:_confirm_install(row) end }
        elseif row.state == "update" then
            items[#items + 1] = { title = "Update", on_press = function() inst:_confirm_install(row) end }
        end
        if row.rec then
            items[#items + 1] = { title = "Open", on_press = function() open_app(row.id) end }
            items[#items + 1] = { title = "Uninstall", on_press = function() confirm_uninstall(inst, row) end }
        end
        items[#items + 1] = { title = "Details", on_press = function() show_details(inst, row) end }
    end
    items[#items + 1] = { title = "Refresh", on_press = function() inst:_refresh() end }
    return items
end

return Store
