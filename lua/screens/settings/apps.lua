-- Settings -> Apps: installed packages, sideload toggle, install from SD.
--
-- Packages are .ezpkg archives handled by services/packages.lua. This
-- screen is the user-facing side of phase 1 of issue #206:
--   * list installed packages; Enter opens a details page with Open
--     and Uninstall;
--   * "Allow sideloading" gates every unsigned install (pref
--     pkg_sideload, default off, so a stray file on an SD card can't
--     install itself);
--   * "Install from SD" lists .ezpkg files in /sd/pkg/inbox/.
-- Every install goes through M.confirm_install(path), which shows what
-- the package is, whether it is signed, and any downgrade / replace
-- warning before anything is written. The file manager's .ezpkg
-- handler (boot.lua) calls the same function.

local ui         = require("ezui")
local screen_mod = require("ezui.screen")
local dialog     = require("ezui.dialog")
local packages   = require("services.packages")

local M = { title = "Apps" }

local function back_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

-- File names and errors can come from an SD card; keep them drawable.
local ascii = require("util.charset").ascii

local function body(text)
    return ui.padding({ 4, 10, 4, 10 },
        ui.text_widget(text, { wrap = true, color = "TEXT", font = "ark12" }))
end

local function muted(text)
    return ui.padding({ 0, 10, 6, 10 },
        ui.text_widget(text, { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
end

local function heading(text)
    return ui.padding({ 10, 10, 2, 10 },
        ui.text_widget(text, { color = "ACCENT", font = "ark12" }))
end

local function push(def, state)
    screen_mod.push(screen_mod.create(def, state or {}))
end

-- One-button message screen for results and errors.
local Message = { title = "Apps" }
function Message:build(state)
    self.title = state.title
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar(state.title, { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, {
            ui.padding({ 10, 4, 4, 4 }, body(state.message)),
            ui.padding({ 6, 14, 4, 14 },
                ui.button("OK", { on_press = function() screen_mod.pop() end })),
        })),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end
Message.handle_key = function(_, key) return back_key(key) end

local function message(title, text)
    push(Message, { title = title, message = ascii(text) })
end

local function permissions_text(list)
    if type(list) ~= "table" or #list == 0 then return "none declared" end
    return table.concat(list, ", ")
end

-- Inspect an archive and ask the user to confirm the install. Shows
-- an explanation instead when the package can't be installed.
function M.confirm_install(path, on_done)
    local info, err = packages.inspect_file(path)
    if not info then
        message("Cannot install", err)
        return
    end
    local m = info.manifest
    if info.problem then
        message("Cannot install", m.name .. " " .. m.version .. ": " .. info.problem)
        return
    end
    local unsigned = info.trust ~= "signed"
    if unsigned and not packages.sideload_enabled() then
        message("Sideloading is off",
            m.name .. " is not signed by the ezOS store. Turn on " ..
            "'Allow sideloading' in Settings -> Apps to install it.")
        return
    end

    local lines = {
        m.name .. " " .. m.version,
        m.summary or "",
        "Size: " .. math.floor((m.install_size or 0) / 1024 + 0.5) .. " KB",
        "Uses: " .. permissions_text(m.permissions),
    }
    if info.existing then
        lines[#lines + 1] = "Replaces installed version " .. info.existing.version .. "."
    end
    if info.downgrade then
        lines[#lines + 1] = "This is OLDER than the installed version."
    end
    if info.replaces_signed then
        lines[#lines + 1] = "The installed copy is signed; this one is not."
    end
    if unsigned then
        lines[#lines + 1] = "Unsigned package. It can run any code on this device."
    else
        lines[#lines + 1] = "Signed by the ezOS store."
    end

    dialog.confirm({
        title    = unsigned and "Install unsigned?" or "Install package?",
        message  = table.concat(lines, "\n"),
        ok_label = "Install",
    }, function()
        local rec, ierr = packages.install_file(path, {
            source         = unsigned and "sideload" or "store",
            allow_unsigned = unsigned,
            allow_replace  = true,
        })
        if rec then
            message("Installed", rec.name .. " " .. rec.version ..
                " is installed. Find it in the Menu under " ..
                (rec.category or "apps") .. ".")
        else
            message("Install failed", ierr)
        end
        if on_done then on_done() end
    end)
end

-- ---------------------------------------------------------------------
-- Details page for one installed package
-- ---------------------------------------------------------------------

local Details = { title = "App" }

function Details:build(state)
    local rec = packages.get(state.id)
    if not rec then
        return ui.vbox({ gap = 0, bg = "BG" }, {
            ui.title_bar("App", { back = true }),
            body("This package is no longer installed."),
            ui.spacer({ grow = 1 }),
            ui.hint_bar({ { "back", "back" } }),
        })
    end
    self.title = rec.name
    local problem = packages.launch_problem(rec)
    local items = {
        body((rec.summary or "") ~= "" and rec.summary or "No description."),
        heading("Details"),
        muted("Version " .. rec.version .. " | API " .. rec.api),
        muted("Installed on " .. (rec.location == "sd" and "SD card" or "flash") ..
              " | " .. (rec.signed and "signed" or "unsigned (sideload)") ..
              " | via " .. (rec.source or "?")),
        muted("Uses: " .. permissions_text(rec.permissions)),
    }
    if problem then items[#items + 1] = body("Cannot open: " .. problem) end
    items[#items + 1] = ui.padding({ 8, 14, 4, 14 }, ui.button("Open", {
        on_press = function()
            local ok, err = packages.launch(rec.id)
            if not ok then message("Cannot open", err) end
        end,
    }))
    items[#items + 1] = ui.padding({ 4, 14, 4, 14 }, ui.button("Uninstall", {
        on_press = function()
            dialog.confirm({
                title = "Uninstall " .. rec.name .. "?",
                message = "Removes the app's files. Saved scores and settings are kept.",
                ok_label = "Uninstall",
            }, function()
                local ok, err = packages.uninstall(rec.id)
                if ok then
                    screen_mod.pop()
                else
                    message("Uninstall failed", err)
                end
            end)
        end,
    }))
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar(rec.name, { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end
Details.handle_key = function(_, key) return back_key(key) end
function Details:on_enter() self:set_state({}) end

-- ---------------------------------------------------------------------
-- SD inbox
-- ---------------------------------------------------------------------

local Inbox = { title = "Install from SD" }

function Inbox:build(_state)
    local items = {}
    if not (ez.storage.is_sd_available and ez.storage.is_sd_available()) then
        items[#items + 1] = body("No SD card.")
    else
        local list = packages.list_inbox()
        if #list == 0 then
            items[#items + 1] = body("No packages found.")
            items[#items + 1] = muted("Copy .ezpkg files to " .. packages.INBOX_DIR .. "/ on the SD card.")
        end
        for _, f in ipairs(list) do
            items[#items + 1] = ui.list_item({
                title = ascii(f.name),
                subtitle = math.floor((f.size or 0) / 1024 + 0.5) .. " KB",
                on_press = function() M.confirm_install(f.path) end,
            })
        end
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Install from SD", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end
Inbox.handle_key = function(_, key) return back_key(key) end
function Inbox:on_enter() self:set_state({}) end

-- ---------------------------------------------------------------------
-- "Moved to a package" page
-- ---------------------------------------------------------------------
-- Apps that used to ship in firmware (Wasteland, Starshot; issue #389)
-- keep a menu row while their package is not installed. The row opens
-- this page, which explains where to get the .ezpkg and offers a
-- one-press install when the file is already in the SD inbox.

local Moved = { title = "Install app" }

-- Inbox entry whose file name starts with the package id, or nil.
local function inbox_file_for(id)
    for _, f in ipairs(packages.list_inbox()) do
        if f.name:sub(1, #id) == id then return f end
    end
    return nil
end

function Moved:build(state)
    self.title = state.name
    if packages.get(state.id) then
        return ui.vbox({ gap = 0, bg = "BG" }, {
            ui.title_bar(state.name, { back = true }),
            body(state.name .. " is installed. Open it from the Menu."),
            ui.hint_bar({ { "back", "back" } }),
        })
    end
    local items = {
        body(state.name .. " is no longer built into the firmware. It is an "
            .. "optional package now, so it only takes space when you want it. "
            .. "High scores are kept."),
    }
    local f = inbox_file_for(state.id)
    if f then
        items[#items + 1] = muted("Found " .. ascii(f.name) .. " on the SD card.")
        items[#items + 1] = ui.padding({ 4, 14, 4, 14 }, ui.button("Install", {
            on_press = function() M.confirm_install(f.path) end,
        }))
    else
        items[#items + 1] = ui.padding({ 4, 14, 4, 14 }, ui.button("Get from App Store", {
            on_press = function() M.open_store() end,
        }))
        items[#items + 1] = heading("Or install from SD")
        items[#items + 1] = body("1. Download " .. state.id .. ".ezpkg from the "
            .. "ezOS release page (github.com/ezmesh/ezos/releases).")
        items[#items + 1] = body("2. Copy it to " .. packages.INBOX_DIR
            .. "/ on the SD card.")
        items[#items + 1] = body("3. Come back here, or open Settings -> Apps "
            .. "-> Install from SD.")
    end
    items[#items + 1] = ui.padding({ 4, 14, 4, 14 }, ui.button("Open Apps", {
        on_press = function() push(M, M.initial_state()) end,
    }))
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar(state.name, { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end
Moved.handle_key = function(_, key) return back_key(key) end
function Moved:on_enter() self:set_state({}) end

-- Open the on-device App Store (screens/apps/store.lua).
function M.open_store()
    local Store = require("screens.apps.store")
    push(Store, Store.initial_state())
end

-- Open the "moved to a package" page for package `id` (display `name`).
function M.show_moved(id, name)
    push(Moved, { id = id, name = name })
end

-- ---------------------------------------------------------------------
-- Main Apps screen
-- ---------------------------------------------------------------------

function M.initial_state()
    return { sideload = packages.sideload_enabled() }
end

function M:on_enter()
    -- An install or uninstall on a pushed screen changes the list.
    self:set_state({})
end

function M:build(state)
    local items = {}
    items[#items + 1] = heading("Installed")
    local list = packages.list()
    if #list == 0 then
        items[#items + 1] = muted("No apps installed yet.")
    end
    for _, rec in ipairs(list) do
        local sub = "v" .. rec.version
        if not rec.signed then sub = sub .. " | sideload" end
        if rec.location == "sd" then sub = sub .. " | SD" end
        local problem = packages.launch_problem(rec)
        if problem then sub = sub .. " | " .. problem end
        items[#items + 1] = ui.list_item({
            title = rec.name, subtitle = sub,
            on_press = function() push(Details, { id = rec.id }) end,
        })
    end

    items[#items + 1] = heading("Install")
    items[#items + 1] = ui.list_item({
        title = "Get more apps",
        subtitle = "App Store: signed apps over Wi-Fi",
        on_press = function() M.open_store() end,
    })
    items[#items + 1] = ui.list_item({
        title = "Install from SD",
        subtitle = ".ezpkg files in " .. packages.INBOX_DIR,
        on_press = function() push(Inbox, {}) end,
    })
    items[#items + 1] = ui.padding({ 6, 8, 2, 8 },
        ui.toggle("Allow sideloading", state.sideload, {
            on_change = function(v)
                packages.set_sideload(v)
                self:set_state({ sideload = v })
            end,
        }))
    items[#items + 1] = muted(
        "Store packages are signed and install without this. It lets you " ..
        "install packages that are not signed by the ezOS store. " ..
        "An unsigned package can run any code on this device; only " ..
        "install packages from people you trust.")

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Apps", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

M.handle_key = function(_, key) return back_key(key) end

return M
