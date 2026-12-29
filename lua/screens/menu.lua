-- Main menu screen (accessible from desktop via Tab or More icon)
--
-- Top-level layout: a horizontal tab strip below the title bar (same
-- visual style as the Messages Private/Channels tabs -- SURFACE
-- background, ACCENT underline on the active tab, BORDER hairline at
-- the bottom -- but with horizontal scroll so we can fit more than
-- two labels), and the items of the active tab listed vertically
-- below it.
-- Navigation:
--   LEFT / RIGHT  : switch tab (also wraps around the ends)
--   UP   / DOWN   : move focus through the items of the current tab
--   ENTER         : open the focused item
--   ESC / BKSP    : back to desktop
-- The current tab + focus + scroll (and the focus + scroll of every
-- other visited tab) are persisted in the transient
-- store so re-opening the menu lands you back where you were, and so
-- does coming back from a sub-screen (on_leave/on_exit save).

local ui        = require("ezui")
local theme     = require("ezui.theme")
local node_mod  = require("ezui.node")
local transient = require("ezui.transient")
local focus_mod = require("ezui.focus")
local dl        = require("ezui.dl")
local text_mod  = require("ezui.text")

-- Fullscreen: the menu draws its own top bar and tab strip.
local Menu = { title = "Menu", fullscreen = true }

-- Transient key for "last place the user was at in the menu" — the
-- focused item, the scroll offset, and the active tab.
local MENU_STATE_KEY = "menu"

-- Categories drive both the tab strip and the item list. Keep the
-- definitions data-only here so adding/moving an entry is one line.
-- Each entry has a `mod` (Lua module path) or a `screen` (LittleFS
-- path), the same shape _make_item already understood.
local ALL_CATEGORIES = {
    {
        id    = "comm",
        short = "CHAT",
        label = "Chat",
        title = "Chat",
        entries = {
            { title = "Messages", subtitle = "Private & channels",
              icon = "mail",  screen = "$screens/chat/messages.lua" },
            { title = "Contacts", subtitle = "Known nodes",
              icon = "users", mod = "screens.chat.contacts" },
            { title = "Notifications", subtitle = "Recent system events",
              icon = "bell", mod = "screens.tools.notifications" },
            { title = "Push to talk", subtitle = "Voice with a contact in Wi-Fi range",
              icon = "mic", mod = "screens.tools.ptt" },
            { title = "Swap contacts (Wi-Fi)", subtitle = "With ezOS devices in Wi-Fi range",
              icon = "swap", mod = "screens.tools.nearby" },
            { title = "SOS", subtitle = "Emergency contact alerts", icon = "sos", mod = "screens.tools.sos" },
            { title = "Network", subtitle = "Repeaters, room servers, unsaved nodes",
              icon = "radio_tower", mod = "screens.tools.network" },
        },
    },
    {
        id    = "apps",
        short = "APPS",
        label = "Apps",
        title = "Apps",
        -- Productivity-style apps with their own document model
        -- (canvas, text buffer, file tree, map archive). Files and
        -- Map were previously under Tools but conceptually belong
        -- here -- they're persistent-state apps the user spends time
        -- inside, not one-shot diagnostics.
        entries = {
            { title = "Map", subtitle = "Offline maps",
              icon = "map", mod = "screens.tools.map_loader" },
            { title = "Live location", subtitle = "Share GPS with selected recipients",
              icon = "nav", mod = "screens.tools.live_location" },
            { title = "Coverage walk", subtitle = "Map where your home node can be reached",
              icon = "steps", mod = "screens.tools.coverage_walk" },
            { title = "Files", subtitle = "Flash & SD browser",
              icon = "folder", mod = "screens.tools.file_manager" },
            { title = "Editor", subtitle = "Edit text & Lua files on flash / SD",
              icon = "square_pen", mod = "screens.apps.editor" },
            { title = "Calculator", subtitle = "Expressions, functions and session history",
              icon = "hash", mod = "screens.apps.calculator" },
            { title = "Paint", subtitle = "Draw with palette, brush, eraser, fill",
              icon = "paintbrush", mod = "screens.apps.paint" },
            { title = "Get more apps", subtitle = "App Store: install and update apps (Wi-Fi)",
              icon = "package", mod = "screens.apps.store" },
        },
    },
    {
        id    = "tools",
        short = "TOOLS",
        label = "Tools",
        title = "Tools",
        entries = {
            { title = "Search", subtitle = "Find contacts, messages, settings",
              icon = "search", mod = "screens.tools.search" },
            { title = "Clock", subtitle = "Timers, stopwatch and daily alarms",
              icon = "clock", mod = "screens.tools.clock" },
            { title = "Weather", subtitle = "Forecast from your home node",
              icon = "cloud", mod = "screens.tools.weather" },
            { title = "Meshtastic", subtitle = "Listen to and text a Meshtastic mesh",
              icon = "radio", mod = "screens.tools.meshtastic" },
            { title = "Screensaver", subtitle = "Mesh radar with clock and unread count",
              icon = "monitor", action = function()
                  local ss = require("ezui.screensaver")
                  ss.start()
              end },
            { title = "Pixel fix", subtitle = "Clear screen ghosting",
              icon = "monitor", mod = "screens.tools.pixel_fix" },
            { title = "Help", subtitle = "On-device manual + API",
              icon = "help", mod = "screens.tools.help" },
            { title = "Terminal", subtitle = "Shell: cd, ls, run",
              icon = "terminal", mod = "screens.tools.terminal" },
        },
    },
    {
        id    = "games",
        short = "GAMES",
        label = "Games",
        title = "Games",
        entries = {
            { title = "Solitaire", subtitle = "Klondike card game",
              icon = "spade", mod = "screens.games.solitaire" },
            { title = "Minesweeper", subtitle = "Classic puzzle",
              icon = "bomb", mod = "screens.games.minesweeper" },
            { title = "Sudoku", subtitle = "Number puzzle",
              icon = "sudoku", mod = "screens.games.sudoku" },
            { title = "Wasteland", subtitle = "Install the Wasteland package",
              icon = "skull", moved_pkg = "wasteland" },
            { title = "Breakout", subtitle = "Paddle bricks across 5 levels",
              icon = "ball", mod = "screens.games.breakout" },
            { title = "Tetris", subtitle = "Top-5 high scores (local)",
              icon = "blocks", mod = "screens.games.tetris" },
            { title = "Starshot", subtitle = "Install the Starshot package",
              icon = "rocket", moved_pkg = "shooter" },
            { title = "Snake", subtitle = "Classic snake on a 26x17 grid",
              icon = "snake", mod = "screens.games.snake" },
        },
    },
    {
        id    = "system",
        short = "SETTINGS",
        label = "Settings",
        title = "Settings",
        -- End-user settings, grouped under section labels (entries with
        -- `section` render as a non-focusable accent label). The id stays
        -- "system" so saved tab positions and package categories keep
        -- working. Developer tools (Dev OTA, prefs editor, ...) live on
        -- the Dev tab, shown only with Developer mode on.
        entries = {
            { section = "CONNECTIONS" },
            { title = "Wi-Fi", subtitle = "Scan, connect, save credentials",
              icon = "wifi", mod = "screens.settings.wifi_settings" },
            { title = "Bluetooth", subtitle = "MeshCore phone app, pairing",
              icon = "radio", mod = "screens.settings.bluetooth" },
            { title = "Radio", subtitle = "Mesh advert, announce cadence",
              icon = "radio_tower", mod = "screens.settings.radio_settings" },
            { title = "GPS", subtitle = "Power, clock sync",
              icon = "gps", mod = "screens.settings.gps_settings" },
            { title = "Home node", subtitle = "Pair, repeater, mailbox",
              icon = "home", mod = "screens.settings.home_node" },
            { title = "Remote control", subtitle = "Remote tool over Wi-Fi, paired hosts",
              icon = "terminal", mod = "screens.settings.remote_wifi" },
            { section = "DEVICE" },
            { title = "Display", subtitle = "Brightness, theme, wallpaper, accent",
              icon = "sun", mod = "screens.settings.display_settings" },
            { title = "Sound", subtitle = "UI feedback, volume",
              icon = "volume", mod = "screens.settings.sound_settings" },
            { title = "Notification settings", subtitle = "Do Not Disturb, mentions, sources",
              icon = "bell",
              mod = "screens.settings.notifications" },
            { title = "Power", subtitle = "Battery-aware tier policy",
              icon = "power",
              mod = "screens.settings.power_settings" },
            { title = "Time", subtitle = "Timezone, 12 / 24h format, NTP",
              icon = "clock", mod = "screens.settings.time_settings" },
            { title = "Keyboard", subtitle = "Repeat, trackball",
              icon = "keyboard", mod = "screens.settings.keyboard_settings" },
            { title = "Accessibility", subtitle = "Broken touch / trackball, remap keys, contrast",
              icon = "acc", mod = "screens.settings.accessibility_settings" },
            { title = "Map settings", subtitle = "Peer pins, staleness",
              icon = "map", mod = "screens.settings.map_settings" },
            { title = "Storage", subtitle = "Flash and SD usage, clear history",
              icon = "folder", mod = "screens.settings.storage" },
            { section = "PRIVACY AND SECURITY" },
            { title = "Privacy", subtitle = "Read receipts and other outbound signals",
              icon = "eye_off", mod = "screens.settings.privacy_settings" },
            { title = "Screen lock", subtitle = "PIN or passphrase to unlock the screen",
              icon = "lock",
              mod = "screens.settings.lockscreen_settings" },
            { title = "Identity passphrase", subtitle = "Encrypt your identity key at rest",
              icon = "shield",
              mod = "screens.settings.security" },
            { section = "SYSTEM" },
            { title = "Apps", subtitle = "Installed packages, install from SD",
              icon = "package", mod = "screens.settings.apps" },
            { title = "Firmware", subtitle = "Check rolling-main update + install OTA",
              icon = "cloud_upload", mod = "screens.settings.firmware_update" },
            { title = "Rollback firmware", subtitle = "Revert to the previous OTA slot and reboot",
              icon = "rotate_ccw", action = function()
                  -- Lives under Settings (not the developer tabs) so a
                  -- user stuck on a broken update can still go back.
                  -- Pushes a confirm screen, runs rollback_and_reboot
                  -- on OK, and shows a "no other slot" failure if the
                  -- API returns instead of rebooting.
                  local screen_mod = require("ezui.screen")
                  local function confirm(title, body, ok_label, on_ok)
                      local Confirm = { title = title }
                      function Confirm:build(_s)
                          return ui.vbox({ gap = 0, bg = "BG" }, {
                              ui.title_bar(title, { back = true }),
                              ui.padding({ 14, 14, 8, 14 },
                                  ui.text_widget(body,
                                      { color = "TEXT", wrap = true })),
                              ui.padding({ 6, 14, 4, 14 },
                                  ui.button(ok_label, { on_press = function()
                                      screen_mod.pop()
                                      on_ok()
                                  end })),
                              ui.padding({ 4, 14, 4, 14 },
                                  ui.button("Cancel", { on_press = function()
                                      screen_mod.pop()
                                  end })),
                          })
                      end
                      function Confirm:handle_key(k)
                          if k.special == "BACKSPACE" or k.special == "ESCAPE" then
                              return "pop"
                          end
                          return nil
                      end
                      screen_mod.push(screen_mod.create(Confirm, {}))
                  end
                  local running = ez.ota and ez.ota.running_partition
                      and ez.ota.running_partition() or "?"
                  confirm("Rollback firmware",
                      "Marks the running image (" .. running .. ") bad and " ..
                      "reboots into the previous slot. Use this if the " ..
                      "current build is broken.",
                      "Rollback and reboot",
                      function()
                          if ez.ota and ez.ota.rollback_and_reboot then
                              ez.ota.rollback_and_reboot()
                              -- Returns only on failure.
                              confirm("Rollback failed",
                                  "No other valid firmware slot is available. " ..
                                  "Push a fresh image via Dev OTA first.",
                                  "OK", function() end)
                          end
                      end)
              end },
            { title = "Developer mode", subtitle = "Show the Diagnostics and Dev tabs",
              icon = "terminal", action = function()
                  local on = ez.storage.get_pref("dev_mode", "0") == "1"
                  ez.storage.set_pref("dev_mode", on and "0" or "1")
                  local cur = require("ezui.screen").peek()
                  if cur and cur._dev_mode_changed then cur:_dev_mode_changed() end
              end },
            { title = "What's new", subtitle = "Changelog for this firmware",
              icon = "info", mod = "screens.settings.whats_new" },
            { title = "Repeat onboarding", subtitle = "Walk through the first-run wizard again",
              icon = "rotate_cw", action = function()
                  require("screens.onboarding").start()
              end },
            { title = "About", subtitle = "Credits, attributions, version",
              icon = "info", mod = "screens.about" },
            { title = "Power off", subtitle = "Turn off; hold trackball click to wake",
              icon = "power", action = function()
                  require("services.power_off").confirm()
              end },
        },
    },
    {
        id    = "diag",
        short = "DIAG",
        label = "Diagnostics",
        title = "Diagnostics",
        entries = {
            { title = "Signal test", subtitle = "RSSI pingpong vs time",
              icon = "signal", mod = "screens.tools.signal_test" },
            { title = "Radio monitor", subtitle = "Airtime and listening noise", icon = "signal", mod = "screens.tools.radio_monitor" },
            { title = "Wi-Fi test", subtitle = "SoftAP host + join UDP RTT",
              icon = "wifi", mod = "screens.tools.wifi_test" },
            { title = "HTTP test", subtitle = "Host a status page on :80",
              icon = "globe", mod = "screens.tools.http_test" },
            { title = "Channel sniffer", subtitle = "Live GRP_TXT channel hashes seen on the air",
              icon = "radio", mod = "screens.tools.channel_sniffer" },
            { title = "Packet sniffer", subtitle = "Every packet the radio decodes (ADVERT, DM, ACK, ...)",
              icon = "signal", mod = "screens.tools.packet_sniffer" },
            { title = "System log", subtitle = "Persistent log tail (boot history, crashes, ez.log)",
              icon = "log", mod = "screens.tools.logs" },
            { title = "Touch test", subtitle = "GT911 multi-touch coordinates + trails",
              icon = "ball", mod = "screens.tools.touch_test" },
        },
    },
    {
        id    = "dev",
        short = "DEV",
        label = "Dev",
        title = "Developer",
        entries = {
            { title = "Dev OTA", subtitle = "Push firmware over Wi-Fi from a host",
              icon = "cloud_upload", mod = "screens.settings.dev_ota" },
            { title = "Widget kitchen sink", subtitle = "Every widget on one screen",
              icon = "grid", mod = "screens.dev.kitchen_sink" },
            { title = "Prefs editor", subtitle = "Browse, edit, reset, or add NVS prefs",
              icon = "sliders", mod = "screens.dev.prefs_editor" },
        },
    },
}

-- Tabs shown only while Settings -> Developer mode (pref dev_mode) is
-- on. They sit after Settings so hiding them never shifts the index
-- of a visible tab, which keeps saved tab positions valid.
local DEV_TABS = { diag = true, dev = true }

local function dev_mode_on()
    return ez.storage.get_pref("dev_mode", "0") == "1"
end

-- Visible tabs, recomputed on every build and tab switch so toggling
-- Developer mode takes effect without reopening the menu.
local CATEGORIES = ALL_CATEGORIES
local function refresh_categories()
    if dev_mode_on() then
        CATEGORIES = ALL_CATEGORIES
        return
    end
    local out = {}
    for _, c in ipairs(ALL_CATEGORIES) do
        if not DEV_TABS[c.id] then out[#out + 1] = c end
    end
    CATEGORIES = out
end

-- Entries with `moved_pkg` stand in for an app that moved out of the
-- firmware into a package (issue #389). They are hidden once that
-- package is installed (its own entry then takes over) and otherwise
-- open the install instructions in Settings -> Apps.
local function package_installed(id)
    local ok, rec = pcall(function() return require("services.packages").get(id) end)
    return ok and rec ~= nil
end

-- Installed packages (services.packages) are appended to the tab
-- named by their manifest `category`; anything that doesn't match a
-- tab id lands under Apps. A broken registry must never take the menu
-- down, so the lookup is wrapped in pcall.
local function package_entries(cat_id)
    local ok, list = pcall(function()
        return require("services.packages").list_launchable()
    end)
    if not ok or type(list) ~= "table" then return {} end
    local known = {}
    -- Module basenames of the built-in entries (screens.games.wasteland
    -- -> "wasteland"). A package with the same id is the sideloaded
    -- copy of a built-in app; listing both shows the app twice, so the
    -- built-in entry wins until the built-in is retired.
    local builtin = {}
    for _, c in ipairs(CATEGORIES) do
        known[c.id] = true
        for _, e in ipairs(c.entries or {}) do
            if type(e.mod) == "string" then
                builtin[e.mod:match("([^.]+)$")] = true
            end
        end
    end
    local out = {}
    for _, e in ipairs(list) do
        local cat = known[e.category] and e.category or "apps"
        if cat == cat_id and not builtin[e.id] then
            out[#out + 1] = {
                title = e.title, subtitle = e.subtitle,
                icon = (e.icon and dl.has_icon(e.icon)) and e.icon or "package",
                mod = e.mod,
            }
        end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Menu board of the design language: top bar with back + title, a mono
-- tab strip, 28 px rows (icon tile, title, grey current value, chevron)
-- and the key-hint bar.
-- ---------------------------------------------------------------------------

local function strip_h() return theme.M.TOP_H end
local STRIP_PAD  = 6    -- horizontal padding on each side of a label
local STRIP_PAD_MIN = 2 -- padding the strip shrinks to before it scrolls
local TAB_MIN_W  = 40   -- narrowest tab, so short labels stay tappable

-- Tab widths for `tabs` in the current font within `avail` px. Each tab
-- gets its label plus STRIP_PAD on both sides, at least TAB_MIN_W.
-- When that overflows (Large text) the free space is shared out evenly
-- between the tabs instead, so they all stay visible; only if even
-- STRIP_PAD_MIN per side does not fit does the strip scroll.
-- Returns the widths and their total.
local function tab_widths(tabs, avail)
    local n = #tabs
    local tw, sum = {}, 0
    for i, t in ipairs(tabs) do
        tw[i] = theme.text_width(t)
        sum = sum + tw[i]
    end
    local widths, total = {}, 0
    for i = 1, n do
        widths[i] = math.max(tw[i] + STRIP_PAD * 2, TAB_MIN_W)
        total = total + widths[i]
    end
    if total <= avail or n == 0 then return widths, total end
    local spare = avail - sum
    local extra = spare >= n * STRIP_PAD_MIN * 2 and spare // n or STRIP_PAD_MIN * 2
    widths, total = {}, 0
    for i = 1, n do
        widths[i] = tw[i] + extra
        total = total + widths[i]
    end
    return widths, total
end

-- Current value shown right-aligned on a row, for settings where it is
-- cheap to read. Returns nil when there is nothing useful to show.
local VALUES = {
    Display = function()
        local t = ez.storage.get_pref("theme", "dark")
        return t == "light" and "Light" or "Dark"
    end,
    ["Wi-Fi"] = function()
        if not (ez.wifi and ez.wifi.is_connected) then return nil end
        if ez.wifi.is_connected() then
            local ssid = ez.wifi.get_ssid and ez.wifi.get_ssid() or nil
            if ssid and ssid ~= "" then return dl.ascii(ssid) end
            return "On"
        end
        return "Off"
    end,
    GPS = function()
        local ok, gps = pcall(require, "services.gps")
        if ok and gps and gps.is_enabled then
            local m = gps.get_mode and gps.get_mode()
            if m then return ({ demand = "Demand", always = "On", off = "Off" })[m] end
            return gps.is_enabled() and "On" or "Off"
        end
        return nil
    end,
    ["Developer mode"] = function()
        return dev_mode_on() and "On" or "Off"
    end,
    Time = function()
        return ez.storage.get_pref("time_format", "24h") == "12h" and "12h" or "24h"
    end,
    Radio = function()
        local p = ez.radio and ez.radio.get_profile and ez.radio.get_profile() or nil
        if p and p ~= "" then return dl.ascii(p):upper():gsub("_", " ") end
        return nil
    end,
}

if not node_mod.handler("dl_tab_strip") then
    node_mod.register("dl_tab_strip", {
        measure = function(n, max_w, max_h)
            return max_w, strip_h()
        end,
        draw = function(n, d, x, y, w, h)
            d.fill_rect(x, y, w, h, dl.c("INK"))
            d.draw_hline(x, y + h - 1, w, dl.c("LINE"))
            local tabs = n.tabs or {}
            dl.font("mono")
            local ty = y + (h - 1 - theme.font_height()) // 2
            local widths, total = tab_widths(tabs, w - 4)
            n._widths = widths
            -- Scroll so the active tab is visible; strip starts at the
            -- 8 px margin when everything fits.
            local active = n.active or 1
            local start = 0
            for i = 1, active - 1 do start = start + widths[i] end
            -- Only pull the active tab into view on the first draw or
            -- after a tab switch (_scroll_dirty); otherwise keep the
            -- offset a finger drag or fling left, clamped to the content.
            local scroll = n._scroll
            if scroll == nil or n._scroll_dirty then
                scroll = scroll or 0
                if start + widths[active] > scroll + w - 4 then
                    scroll = start + widths[active] - (w - 4)
                end
                if start < scroll then scroll = start end
                n._scroll_dirty = false
            end
            n._max_scroll = math.max(0, total - (w - 4))
            if scroll > n._max_scroll then scroll = n._max_scroll end
            if scroll < 0 then scroll = 0 end
            n._scroll = scroll
            n._x0 = x + 2 - scroll
            dl.font("mono")
            local cx = n._x0
            -- A partly visible tab at either end is cut at the strip edge.
            d.set_clip_rect(x, y, w, h)
            for i, t in ipairs(tabs) do
                local tw = widths[i]
                if cx + tw > x and cx < x + w then
                    -- Centre the label: tabs widened to TAB_MIN_W have
                    -- more than `pad` on each side.
                    local lw = theme.text_width(t)
                    local lx = cx + (tw - lw) // 2
                    if i == active then
                        d.draw_text(lx, ty, t, dl.c("MINT"))
                        d.fill_rect(lx, y + h - 3, lw, 2, dl.c("MINT"))
                    else
                        d.draw_text(lx, ty, t, dl.c("MUTED"))
                    end
                end
                cx = cx + tw
            end
            d.clear_clip_rect()
            -- Edge indicators when tabs are hidden past either edge: an
            -- INK gutter with a solid triangle pointing outwards, sized
            -- from the strip height (5 px wide at 20 px, more in Large).
            local mid = y + (h - 1) // 2
            local aw = math.max(5, h // 4)
            local function arrow(ax, dir)
                d.fill_rect(ax - aw, y, aw * 2 + 1, h - 1, dl.c("INK"))
                for k = 0, aw - 1 do
                    -- Column k of the triangle, tip at the edge.
                    local col = dir > 0 and (ax - aw // 2 + k) or (ax + aw // 2 - k)
                    local half = aw - 1 - k
                    d.fill_rect(col, mid - half, 1, half * 2 + 1, dl.c("MUTED"))
                end
            end
            if scroll > 0 then arrow(x + aw, -1) end
            if total - scroll > w - 4 then arrow(x + w - 1 - aw, 1) end
        end,
    })

    -- One row (28 px, 34 in Large text). Focus: S2 fill with a 2 px
    -- accent ring; the icon tile then switches to an accent fill.
    node_mod.register("dl_menu_row", {
        focusable = true,
        measure = function(n, max_w, max_h)
            return max_w, theme.M.ROW_H
        end,
        draw = function(n, d, x, y, w, h)
            local focused = n._focused
            local rx, rw = x + 4, w - 8
            if focused then dl.focus_box(d, rx, y + 1, rw, h - 2, 2) end
            local ts = theme.M.TILE
            local ix = rx + 6
            dl.icon_tile(d, n.icon or "grid", ix, y + (h - ts) // 2, focused, ts)

            -- Chevron and value, right-aligned.
            local cx = rx + rw - 8 - 4
            dl.chevron(d, cx, y + h // 2 - 2, focused and dl.c("MINT") or dl.c("MUTED"))
            local right = cx - 8
            if n.value and n.value ~= "" then
                dl.font("body")
                local v = n.value
                local maxw = math.floor(rw * 0.4)
                if theme.text_width(v) > maxw then v = text_mod.truncate(v, maxw) end
                local vw = theme.text_width(v)
                right = right - vw
                d.draw_text(right, y + (h - theme.font_height()) // 2, v, dl.c("MUTED"))
                right = right - 8
            end

            dl.font("body")
            local tx = ix + ts + 8
            local title = n.title or ""
            if theme.text_width(title) > right - tx then
                title = text_mod.truncate(title, right - tx)
            end
            d.draw_text(tx, y + (h - theme.font_height()) // 2, title,
                n.disabled and dl.c("MUTED") or dl.c("TEXT"))
        end,
        on_activate = function(n, key)
            local ok, sounds = pcall(require, "services.ui_sounds")
            if ok and sounds and sounds.play then sounds.play("tap") end
            if n.on_press then n.on_press() end
            return "handled"
        end,
    })
end

local HINTS_NEW = {
    { "enter", "open" },
    { "lr",    "tab" },
    { "a-z",   "jump", "jump" },
    { "back",  "back" },
}

function Menu:_build_new(state, active_idx)
    local active_cat = CATEGORIES[active_idx]
    if not self._tab_strip_node or self._tab_strip_node.type ~= "dl_tab_strip"
        or #self._tab_strip_node.tabs ~= #CATEGORIES then
        local labels = {}
        for i, c in ipairs(CATEGORIES) do labels[i] = c.short or c.label:upper() end
        self._tab_strip_node = { type = "dl_tab_strip", tabs = labels }
    end
    self._tab_strip_node.active = active_idx

    local rows = {}
    local entries = {}
    for _, e in ipairs(active_cat.entries) do
        if not (e.moved_pkg and package_installed(e.moved_pkg)) then
            entries[#entries + 1] = e
        end
    end
    for _, e in ipairs(package_entries(active_cat.id)) do entries[#entries + 1] = e end
    for _, entry in ipairs(entries) do
        if entry.section then
            -- Section label: a single-line ACCENT text node, which ezui
            -- renders as a section label. Not focusable, so the focus
            -- chain (and the saved per-tab focus index) only counts rows.
            rows[#rows + 1] = ui.padding({ #rows == 0 and 4 or 8, 12, 2, 12 },
                ui.text_widget(entry.section, { color = "ACCENT", font = "mono" }))
        else
            local item = self:_make_item(entry)
            local vf = VALUES[entry.title]
            local ok, v = false, nil
            if vf then ok, v = pcall(vf) end
            rows[#rows + 1] = {
                type = "dl_menu_row",
                title = entry.title,
                icon = entry.icon,
                value = ok and v or nil,
                disabled = entry.disabled,
                on_press = item.on_press,
            }
        end
    end

    return ui.vbox({ gap = 0, bg = "INK" }, {
        { type = "dl_top_bar", back = true, title = "Menu",
          mesh_count = (ez.mesh and ez.mesh.is_initialized and ez.mesh.is_initialized()
              and ez.mesh.get_node_count) and ez.mesh.get_node_count() or nil },
        self._tab_strip_node,
        ui.scroll({ grow = 1, scroll_offset = state.scroll or 0 },
            ui.vbox({ gap = 0, padding = { 2, 0, 0, 0 } }, rows)),
        { type = "dl_hint_bar", hints = HINTS_NEW },
    })
end

function Menu:build(state)
    refresh_categories()
    local idx = state.tab_idx or 1
    if idx < 1 or idx > #CATEGORIES then idx = 1 end
    return self:_build_new(state, idx)
end

function Menu.initial_state()
    local saved = transient.load(MENU_STATE_KEY, {})
    return {
        scroll  = saved.scroll or 0,
        tab_idx = saved.tab_idx or 1,
    }
end

-- Capture the focused item, scroll offset and active tab so returning
-- to the menu lands back on the same row the user launched a sub-
-- screen from. Called both when the menu pauses under a pushed screen
-- (on_leave) and when it's popped off the stack (on_exit).
-- Per-tab position memory, scoped to one boot. Maps tab index to
-- { focus = <focus chain index>, scroll = <scroll offset> } so that
-- switching tabs, or leaving the menu and reopening it, lands on the
-- row the user last had focused in each tab. Kept in the transient
-- store (RAM only) rather than NVS: it is cheap to lose on reboot and
-- not worth a flash write per tab switch.
local function tab_positions()
    local saved = transient.load(MENU_STATE_KEY)
    if not saved then
        saved = {}
        transient.save(MENU_STATE_KEY, saved)
    end
    saved.tabs = saved.tabs or {}
    return saved.tabs
end

-- Current vertical scroll offset of the item list. The scroll node is
-- a direct child of the root vbox; walk instead of hard-coding the
-- index in case the layout grows another header.
function Menu:_scroll_offset()
    if self._tree and self._tree.children then
        for _, c in ipairs(self._tree.children) do
            if c and c.type == "scroll" then
                return c.scroll_offset or 0
            end
        end
    end
    return 0
end

-- Record the focus + scroll of the active tab in the per-tab memory.
function Menu:_store_tab_pos()
    local idx = (self._state and self._state.tab_idx) or 1
    tab_positions()[idx] = {
        focus  = focus_mod.index,
        scroll = self:_scroll_offset(),
    }
end

-- Capture the focused item, scroll offset and active tab so returning
-- to the menu lands back on the same row the user launched a sub-
-- screen from. Called both when the menu pauses under a pushed screen
-- (on_leave) and when it's popped off the stack (on_exit).
function Menu:_remember()
    self:_store_tab_pos()
    local tabs = tab_positions()
    transient.save(MENU_STATE_KEY, {
        focus   = focus_mod.index,
        scroll  = self:_scroll_offset(),
        tab_idx = (self._state and self._state.tab_idx) or 1,
        tabs    = tabs,
    })
end

function Menu:on_leave() self:_remember() end

-- UI restore hooks (services.ui_restore, issue #384): the active tab
-- and the per-tab row memory. The focused row itself is restored by
-- the service from the saved focus index.
function Menu.save_state(inst)
    local tabs = {}
    for i, p in pairs(tab_positions()) do
        if type(i) == "number" then tabs[i] = { focus = p.focus, scroll = p.scroll } end
    end
    return { tab_idx = (inst._state and inst._state.tab_idx) or 1, tabs = tabs }
end

function Menu.restore_state(inst, t)
    refresh_categories()
    local idx = tonumber(t.tab_idx) or 1
    if idx < 1 or idx > #CATEGORIES then idx = 1 end
    transient.save(MENU_STATE_KEY, { tab_idx = idx, tabs = type(t.tabs) == "table" and t.tabs or {} })
    inst:set_state({ tab_idx = idx, scroll = 0 })
end
-- on_exit is defined below; it cleans up touch subscriptions in
-- addition to remembering the selected tab.

function Menu:on_enter()
    local saved = transient.load(MENU_STATE_KEY)
    if saved then
        if saved.focus then
            -- focus.rebuild runs after this method (via _rebuild) and
            -- will clamp against the fresh chain length, so a value
            -- out of range after menu restructuring degrades
            -- gracefully.
            focus_mod.index = saved.focus
        end
    end

    -- Tap / drag for the tab strip. The strip is non-focusable so the
    -- global touch_input bridge can't translate taps there; we handle
    -- it locally using the node's recorded screen rect (set during
    -- draw) and the same per-tab width math the strip's draw uses.
    --
    -- Two gestures are supported:
    --   * Tap (down + up under TAP_SLOP px of drift): switch to the
    --     tab whose label rect contains the down point.
    --   * Horizontal drag: translate the strip's horizontal scroll
    --     offset by the finger delta. Mirrors the auto-scroll the
    --     strip does when LEFT/RIGHT cycles past the visible window.
    --
    -- Strip drag/tap thresholds.
    --  TAB_TAP_SLOP : px the finger may drift before the gesture is
    --                 reclassified as a drag. Kept tight so a real
    --                 swipe engages quickly; an honest tap rarely
    --                 drifts more than 2-3 px.
    --  STRIP_HIT_PAD: the dilated band below the visual
    --                 strip. Touches landing here still claim the
    --                 gesture for the strip (so a horizontal swipe
    --                 that grazes the top of the row beneath doesn't
    --                 activate it). More than
    --                 STRIP_TAP_BELOW px below it they are drag-only.
    -- 8 px: capacitive jitter alone often exceeds 4 px on this panel.
    local TAB_TAP_SLOP  = 8
    local STRIP_HIT_PAD = 12
    local touch_input   = require("ezui.touch_input")
    self._touch_subs = self._touch_subs or {}
    if #self._touch_subs == 0 then
        local me = self
        local pending = nil

        local kinetic = require("util.kinetic")

        -- The tap rect is the strip plus STRIP_TAP_BELOW px of the row
        -- beneath, so a 20 px strip still gives a 28 px tall target.
        -- Those px are inside the drag band below, which claims the
        -- touch anyway, so the row under it never sees the tap.
        local STRIP_TAP_BELOW = 8
        local function in_strip_visual(strip, x, y)
            if not strip or not strip._x then return false end
            return y >= strip._y
                and y < strip._y + (strip._ah or 0) + STRIP_TAP_BELOW
                and x >= strip._x
                and x < strip._x + (strip._aw or 0)
        end

        -- Inflated band below the visual strip; touches here
        -- claim the gesture but only the tap rect switches tabs.
        local function in_strip_hit(strip, x, y)
            if not strip or not strip._x then return false end
            -- The band does not reach up into the top bar: a touch there
            -- belongs to the back chevron (ezui.touch_input), and claiming
            -- it here would cancel that Back tap.
            return y >= strip._y
                and y < strip._y + (strip._ah or 0) + STRIP_HIT_PAD
                and x >= strip._x
                and x < strip._x + (strip._aw or 0)
        end

        table.insert(self._touch_subs, ez.bus.subscribe("touch/down",
            function(_, data)
                if type(data) ~= "table" then return end
                -- Drop input while the global lock is on; the bus
                -- broadcasts to every subscriber so this bridge has
                -- to opt in just like is_wake_event.
                if touch_input.is_locked() then
                    pending = nil
                    return
                end
                -- A touch that just woke the screensaver shouldn't
                -- also start a tab-strip drag. The bridge has already
                -- bumped the idle timer; we just bail.
                if touch_input.is_wake_event() then
                    pending = nil
                    return
                end
                local strip = me._tab_strip_node
                if not in_strip_hit(strip, data.x, data.y) then
                    pending = nil
                    return
                end
                -- Claim the gesture: prevents the global bridge from
                -- firing the topmost list_item if the user's finger
                -- glanced into the dilated band a few pixels below
                -- the strip.
                touch_input.claim()
                pending = {
                    track   = kinetic.tracker(),
                    x0      = data.x,
                    y0      = data.y,
                    scroll0 = strip._scroll or 0,
                    dragged = false,
                    -- Tap activation (i.e. switch tabs on lift) only
                    -- fires when the down landed on the visual strip
                    -- itself. Touches that came down in the dilated
                    -- band can drag-scroll but never switch tabs.
                    tappable = in_strip_visual(strip, data.x, data.y),
                }
            end))

        table.insert(self._touch_subs, ez.bus.subscribe("touch/move",
            function(_, data)
                if touch_input.blocked(me) then return end
                if not pending or type(data) ~= "table" then return end
                local strip = me._tab_strip_node
                if not strip then return end
                local dx = data.x - pending.x0
                if math.abs(dx) > TAB_TAP_SLOP then
                    pending.dragged = true
                    local max_off  = strip._max_scroll or 0
                    local new_off  = pending.scroll0 - dx
                    kinetic.add(pending.track, ez.system.millis(), new_off)
                    if new_off < 0 then new_off = 0 end
                    if new_off > max_off then new_off = max_off end
                    if strip._scroll ~= new_off then
                        strip._scroll = new_off
                        require("ezui.screen").invalidate()
                    end
                end
            end))

        table.insert(self._touch_subs, ez.bus.subscribe("touch/up",
            function(_, data)
                if touch_input.blocked(me) then
                    pending = nil
                    return
                end
                local p = pending
                pending = nil
                local strip = me._tab_strip_node
                if not p or not strip or type(data) ~= "table" then return end
                if p.dragged then
                    touch_input.start_fling(
                        kinetic.release(p.track, ez.system.millis()),
                        function() return strip._scroll or 0 end,
                        function(off) strip._scroll = off end,
                        function() return strip._max_scroll or 0 end)
                    return
                end
                if not p.tappable or not strip._widths or not strip._x0 then
                    return
                end
                -- Labels are laid out from _x0 (strip x + 2 - scroll)
                -- with no gap between them, exactly as draw() does.
                local cursor = strip._x0
                for i, w in ipairs(strip._widths) do
                    if p.x0 < cursor + w then
                        if p.x0 >= cursor then me:_set_tab(i) end
                        return
                    end
                    cursor = cursor + w
                end
            end))
    end
end

function Menu:on_exit()
    self:_remember()
    if self._touch_subs then
        for _, id in ipairs(self._touch_subs) do
            ez.bus.unsubscribe(id)
        end
        self._touch_subs = nil
    end
end

-- Called by the Developer mode row after it flips the pref: rebuild
-- so the tab strip and the row's On/Off value update in place.
function Menu:_dev_mode_changed()
    self:set_state({})
end

function Menu:_set_tab(idx)
    refresh_categories()
    if idx < 1 then idx = #CATEGORIES end
    if idx > #CATEGORIES then idx = 1 end
    if idx == (self._state and self._state.tab_idx) then return end
    -- Click feedback. The same "tap" sound list_item plays on
    -- activate so a tab switch sounds the same as a row tap. Lazy
    -- require because the ui_sounds service may not be ready at
    -- module-load order.
    local ok, sounds = pcall(require, "services.ui_sounds")
    if ok and sounds and sounds.play then sounds.play("tap") end
    -- Save where the user was in the tab being left, then restore the
    -- remembered row of the new tab (top of the list on first visit).
    -- focus.rebuild clamps the index against the new chain, so a tab
    -- whose entry list shrank (e.g. an uninstalled package) degrades
    -- to its last row instead of an invalid focus.
    self:_store_tab_pos()
    local pos = tab_positions()[idx] or {}
    focus_mod.index = pos.focus or 1
    -- Tell the strip its auto-scroll-to-active calculation should run
    -- on the next draw. The strip otherwise leaves the user-set
    -- scroll alone so a finger drag isn't fighting the auto-centre
    -- on every frame.
    if self._tab_strip_node then
        self._tab_strip_node._scroll_dirty = true
    end
    self:set_state({ tab_idx = idx, scroll = pos.scroll or 0 })
    -- The rebuild copies scroll_offset over from the previous tree
    -- (screen.lua _persist_state), which would keep the old tab's
    -- offset. Set the new tab's offset on the rebuilt node directly.
    if self._tree and self._tree.children then
        for _, c in ipairs(self._tree.children) do
            if c and c.type == "scroll" then
                c.scroll_offset = pos.scroll or 0
                break
            end
        end
    end
end

function Menu:handle_key(key)
    if key.special == "LEFT" then
        self:_set_tab((self._state.tab_idx or 1) - 1)
        return "handled"
    elseif key.special == "RIGHT" then
        self:_set_tab((self._state.tab_idx or 1) + 1)
        return "handled"
    end
    -- First-letter jump: a bare letter moves focus to the next row in
    -- the current tab whose title starts with it, wrapping at the end.
    -- The menu has no text entry, so letters are free here.
    local ch = key.character
    if ch and not key.alt and ch:match("^%a$") then
        ch = ch:lower()
        local chain = focus_mod.chain or {}
        local n = #chain
        for step = 1, n do
            local node = chain[((focus_mod.index or 1) - 1 + step) % n + 1]
            if node and type(node.title) == "string" and node.title:sub(1, 1):lower() == ch then
                focus_mod.set(node)
                require("ezui.screen").invalidate()
                return "handled"
            end
        end
        return "handled"
    end
    return nil
end

function Menu:_make_item(entry)
    local on_press
    if entry.action then
        -- Direct callback. Lets the System tab's "Repeat onboarding"
        -- and "Rollback firmware" rows fire arbitrary Lua without
        -- pretending to be a sub-screen route.
        on_press = entry.action
    elseif entry.moved_pkg then
        on_press = function()
            require("screens.settings.apps").show_moved(entry.moved_pkg, entry.title)
        end
    elseif entry.screen then
        on_press = function()
            local u = require("ezui")
            u.push_screen(entry.screen)
        end
    elseif entry.mod and entry.mod:sub(1, 4) == "pkg:" then
        -- Installed package: resolve through services.packages so a
        -- missing SD card, API mismatch or Lua error shows a message
        -- instead of crashing the launcher.
        on_press = function()
            local ok, err = require("services.packages").launch(entry.mod:sub(5))
            if not ok then
                require("ezui.dialog").confirm({
                    title = "Cannot open " .. entry.title,
                    message = (tostring(err):gsub("[^\32-\126]", "?")),
                    ok_label = "OK",
                })
            end
        end
    elseif entry.mod then
        on_press = function()
            local screen_mod = require("ezui.screen")
            local ScreenDef = require(entry.mod)
            local init = ScreenDef.initial_state and ScreenDef.initial_state() or {}
            local inst = screen_mod.create(ScreenDef, init)
            screen_mod.push(inst)
        end
    end
    return ui.list_item({
        title = entry.title,
        subtitle = entry.subtitle,
        icon = entry.icon,
        disabled = entry.disabled,
        on_press = on_press,
    })
end

return Menu
