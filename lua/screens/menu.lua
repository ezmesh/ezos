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
-- The current tab + focus + scroll are persisted in the transient
-- store so re-opening the menu lands you back where you were, and so
-- does coming back from a sub-screen (on_leave/on_exit save).

local ui        = require("ezui")
local icons     = require("ezui.icons")
local theme     = require("ezui.theme")
local node_mod  = require("ezui.node")
local transient = require("ezui.transient")
local focus_mod = require("ezui.focus")
local dl        = require("ezui.dl")
local text_mod  = require("ezui.text")

local Menu = { title = "Menu" }

-- Transient key for "last place the user was at in the menu" — the
-- focused item, the scroll offset, and the active tab.
local MENU_STATE_KEY = "menu"

-- Categories drive both the tab strip and the item list. Keep the
-- definitions data-only here so adding/moving an entry is one line.
-- Each entry has a `mod` (Lua module path) or a `screen` (LittleFS
-- path), the same shape _make_item already understood.
local CATEGORIES = {
    {
        id    = "comm",
        short = "COMMS",
        label = "Communication",
        title = "Communication",
        entries = {
            { title = "Messages", solid = "messages", subtitle = "Private & channels",
              icon = icons.mail,  screen = "$screens/chat/messages.lua" },
            { title = "Contacts", solid = "contacts", subtitle = "Known nodes",
              icon = icons.users, mod = "screens.chat.contacts" },
            { title = "Network", solid = "radio", subtitle = "Repeaters, room servers, unsaved nodes",
              icon = icons.radio_tower, mod = "screens.tools.network" },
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
            { title = "Paint", subtitle = "Draw with palette, brush, eraser, fill",
              icon = icons.paintbrush, mod = "screens.apps.paint" },
            { title = "Editor", subtitle = "Edit text & Lua files on flash / SD",
              icon = icons.square_pen, mod = "screens.apps.editor" },
            { title = "Files", subtitle = "Flash & SD browser",
              icon = icons.folder, mod = "screens.tools.file_manager" },
            { title = "Map", solid = "pin", subtitle = "Offline maps",
              icon = icons.map, mod = "screens.tools.map_loader" },
            { title = "Voice notes", subtitle = "Record clips with the onboard mic",
              icon = icons.volume, mod = "screens.tools.voice_notes" },
        },
    },
    {
        id    = "tools",
        short = "TOOLS",
        label = "Tools",
        title = "Tools",
        entries = {
            { title = "Search", solid = "search", subtitle = "Find contacts, messages, settings",
              icon = icons.help, mod = "screens.tools.search" },
            { title = "Notifications", solid = "bell", subtitle = "Recent system events",
              icon = icons.bell, mod = "screens.tools.notifications" },
            { title = "Help", subtitle = "On-device manual + API",
              icon = icons.help, mod = "screens.tools.help" },
            { title = "Terminal", subtitle = "Shell: cd, ls, run",
              icon = icons.terminal, mod = "screens.tools.terminal" },
        },
    },
    {
        id    = "games",
        short = "GAMES",
        label = "Games",
        title = "Games",
        entries = {
            { title = "Solitaire", subtitle = "Klondike card game",
              icon = icons.spade, mod = "screens.games.solitaire" },
            { title = "Minesweeper", subtitle = "Classic puzzle",
              icon = icons.bomb, mod = "screens.games.minesweeper" },
            { title = "Sudoku", subtitle = "Number puzzle",
              icon = icons.grid, mod = "screens.games.sudoku" },
            { title = "Wasteland", subtitle = "Outdoor zombie 3D shooter",
              icon = icons.skull, mod = "screens.games.wasteland" },
            { title = "Breakout", subtitle = "Paddle bricks across 5 levels",
              icon = icons.blocks, mod = "screens.games.breakout" },
            { title = "Tetris", subtitle = "Top-5 high scores (local)",
              icon = icons.blocks, mod = "screens.games.tetris" },
            { title = "Starshot", subtitle = "Space shooter, guns + pickups",
              icon = icons.rocket, mod = "screens.games.shooter" },
            { title = "Snake", subtitle = "Classic snake on a 26x17 grid",
              icon = icons.circle_dot, mod = "screens.games.snake" },
        },
    },
    {
        id    = "diag",
        short = "DIAG",
        label = "Diagnostics",
        title = "Diagnostics",
        entries = {
            { title = "Signal Test", solid = "radio", subtitle = "RSSI pingpong vs time",
              icon = icons.signal, mod = "screens.tools.signal_test" },
            { title = "WiFi Test", solid = "wifi", subtitle = "SoftAP host + join UDP RTT",
              icon = icons.wifi, mod = "screens.tools.wifi_test" },
            { title = "HTTP Test", subtitle = "Host a status page on :80",
              icon = icons.globe, mod = "screens.tools.http_test" },
            { title = "Channel Sniffer", solid = "radio", subtitle = "Live GRP_TXT channel hashes seen on the air",
              icon = icons.radio, mod = "screens.tools.channel_sniffer" },
            { title = "Packet Sniffer", solid = "radio", subtitle = "Every packet the radio decodes (ADVERT, DM, ACK, ...)",
              icon = icons.signal, mod = "screens.tools.packet_sniffer" },
            { title = "System Log", subtitle = "Persistent log tail (boot history, crashes, ez.log)",
              icon = icons.info, mod = "screens.tools.logs" },
            { title = "Touch Test", subtitle = "GT911 multi-touch coordinates + trails",
              icon = icons.circle_dot, mod = "screens.tools.touch_test" },
            { title = "Pixel Fix", subtitle = "Clear screen ghosting",
              icon = icons.monitor, mod = "screens.tools.pixel_fix" },
            { title = "Screensaver", subtitle = "Animated pixel exerciser",
              icon = icons.monitor, action = function()
                  local ss = require("screens.tools.screensaver")
                  ss.start()
              end },
        },
    },
    {
        id    = "system",
        short = "SYSTEM",
        label = "System",
        title = "System",
        -- Settings used to be a separate sub-page (screens/settings/
        -- settings.lua); we flattened those rows directly into this
        -- tab so users only need one tap to reach Display / WiFi /
        -- etc. The dev-flavoured operations (Dev OTA, Rollback) sit
        -- on the Dev tab below; this tab is just the end-user
        -- "settings" view plus Repeat-onboarding / About.
        entries = {
            { title = "Display", solid = "sun", subtitle = "Brightness, theme, wallpaper, accent",
              icon = icons.palette, mod = "screens.settings.display_settings" },
            { title = "WiFi", solid = "wifi", subtitle = "Scan, connect, save credentials",
              icon = icons.wifi, mod = "screens.settings.wifi_settings" },
            { title = "Keyboard", solid = "keyboard", subtitle = "Repeat, trackball",
              icon = icons.keyboard, mod = "screens.settings.keyboard_settings" },
            { title = "Accessibility", subtitle = "Broken touch / trackball, remap keys, contrast",
              icon = icons.keyboard, mod = "screens.settings.accessibility_settings" },
            { title = "GPS", solid = "gps", subtitle = "Power, clock sync",
              icon = icons.navigation, mod = "screens.settings.gps_settings" },
            { title = "Map", solid = "pin", subtitle = "Peer pins, staleness",
              icon = icons.map, mod = "screens.settings.map_settings" },
            { title = "Time", subtitle = "Timezone, 12 / 24h format, NTP",
              icon = icons.clock, mod = "screens.settings.time_settings" },
            { title = "Radio", solid = "radio", subtitle = "Mesh advert, announce cadence",
              icon = icons.radio_tower, mod = "screens.settings.radio_settings" },
            { title = "Sound", subtitle = "UI feedback, volume",
              icon = icons.volume, mod = "screens.settings.sound_settings" },
            { title = "Notifications", solid = "bell", subtitle = "Do Not Disturb / quiet hours",
              icon = icons.bell or icons.info,
              mod = "screens.settings.notifications" },
            { title = "Privacy", subtitle = "Read receipts and other outbound signals",
              icon = icons.bell, mod = "screens.settings.privacy_settings" },
            { title = "Security", solid = "lock", subtitle = "Encrypt identity key at rest",
              icon = icons.settings or icons.info,
              mod = "screens.settings.security" },
            { title = "Lockscreen", solid = "lock", subtitle = "PIN / passphrase for session lock",
              icon = icons.settings or icons.info,
              mod = "screens.settings.lockscreen_settings" },
            { title = "Power", subtitle = "Battery-aware tier policy",
              icon = icons.sliders or icons.signal or icons.info,
              mod = "screens.settings.power_settings" },
            { title = "Apps", subtitle = "Installed packages, install from SD",
              icon = icons.grid, mod = "screens.settings.apps" },
            { title = "Firmware", subtitle = "Check rolling-main update + install OTA",
              icon = icons.cloud_upload, mod = "screens.settings.firmware_update" },
            { title = "What's New", subtitle = "Changelog for this firmware",
              icon = icons.info, mod = "screens.settings.whats_new" },
            { title = "Repeat onboarding", subtitle = "Walk through the first-run wizard again",
              icon = icons.rotate_cw, action = function()
                  require("screens.onboarding").start()
              end },
            { title = "About", subtitle = "Credits, attributions, version",
              icon = icons.info, mod = "screens.about" },
        },
    },
    {
        id    = "dev",
        short = "DEV",
        label = "Dev",
        title = "Developer",
        entries = {
            { title = "Dev OTA", subtitle = "Push firmware over WiFi from a host",
              icon = icons.cloud_upload, mod = "screens.settings.dev_ota" },
            { title = "Rollback firmware", subtitle = "Revert to the previous OTA slot and reboot",
              icon = icons.rotate_ccw, action = function()
                  -- Pulled inline from the old system_settings.lua so
                  -- removing that submenu didn't lose the confirm
                  -- dialog. Same flow: push a small modal asking the
                  -- user to confirm, run rollback_and_reboot on OK,
                  -- and surface a "no other slot" failure if the API
                  -- returns rather than rebooting.
                  local screen_mod = require("ezui.screen")
                  local function confirm(title, body, ok_label, on_ok)
                      local Confirm = { title = title }
                      function Confirm:build(_s)
                          return ui.vbox({ gap = 0, bg = "BG" }, {
                              ui.title_bar(title, { back = true }),
                              ui.padding({ 14, 14, 8, 14 },
                                  ui.text_widget(body,
                                      { font = "small_aa", color = "TEXT", wrap = true })),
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
            { title = "Widget kitchen sink", subtitle = "Every widget on one screen",
              icon = icons.layers, mod = "screens.dev.kitchen_sink" },
            { title = "Prefs Editor", subtitle = "Browse, edit, reset, or add NVS prefs",
              icon = icons.sliders, mod = "screens.dev.prefs_editor" },
        },
    },
}

-- ---------------------------------------------------------------------------
-- Scrollable tab bar node
--
-- Modeled on the Messages screen's tab_bar (full-width SURFACE strip,
-- ACCENT underline on the active tab, BORDER hairline at the bottom)
-- but with two changes:
--   * tabs are sized to their label width plus padding, not split
--     equally, so longer labels stay readable;
--   * a horizontal scroll offset shifts the strip when the active tab
--     would otherwise sit off-screen. The offset is recomputed every
--     draw so a tab change always brings the new tab into view, and
--     it stays clamped to the natural [0 .. content_w - viewport_w]
--     range so we don't paint a gap at either end.
-- The node itself is non-focusable; the host screen handles LEFT /
-- RIGHT to advance the active index, then triggers a rebuild and the
-- node redraws with the new selection.
-- ---------------------------------------------------------------------------

local TAB_PAD_X      = 12   -- horizontal padding inside each tab
local TAB_GAP        = 0    -- gap between adjacent tabs (0 keeps the
                            -- underline strip continuous)
local TAB_BAR_FONT   = "medium_aa"
-- Strip height: 22 px feels right with the trackball, but on a
-- touch device the same strip is too narrow to hit reliably. Bump
-- to MIN_TARGET_H when the GT911 is up so a finger gets a row that
-- matches the rest of the touch-friendly UI.
local TAB_BAR_HEIGHT_KEYS  = 22
local TAB_BAR_HEIGHT_TOUCH = 32

if not node_mod.handler("scroll_tab_bar") then
    -- Compute per-tab pixel widths from the label list. Returns the
    -- accumulated array so a draw can find each tab's x-range with a
    -- single subtraction.
    local function compute_widths(tabs)
        theme.set_font(TAB_BAR_FONT)
        local widths = {}
        local total = 0
        for i, label in ipairs(tabs) do
            local lw = theme.text_width(label)
            local tw = lw + TAB_PAD_X * 2
            widths[i] = tw
            total = total + tw + (i < #tabs and TAB_GAP or 0)
        end
        return widths, total
    end

    node_mod.register("scroll_tab_bar", {
        measure = function(n, max_w, max_h)
            local touch_input = require("ezui.touch_input")
            local h = touch_input.touch_enabled()
                and TAB_BAR_HEIGHT_TOUCH
                or  TAB_BAR_HEIGHT_KEYS
            return max_w, h
        end,

        draw = function(n, d, x, y, w, h)
            local tabs   = n.tabs   or {}
            local active = n.active or 1
            if #tabs == 0 then return end

            local widths, total = compute_widths(tabs)
            local max_scroll = math.max(0, total - w)

            -- Auto-scroll-to-active: keep the active tab on screen
            -- when LEFT/RIGHT cycles past the viewport edge. We only
            -- run this when `n._scroll_dirty` is set (the field is
            -- set by the host screen on _set_tab() and after the
            -- first build). A user finger drag intentionally moves
            -- the strip away from the active tab, so this block must
            -- NOT run on every frame -- otherwise the next render
            -- would snap the scroll back and the drag would feel
            -- broken.
            local scroll = n._scroll or 0
            if n._scroll_dirty then
                local active_x = 0
                for i = 1, active - 1 do
                    active_x = active_x + widths[i] + TAB_GAP
                end
                local active_w = widths[active] or 0
                if active_x + active_w > scroll + w then
                    scroll = active_x + active_w - w
                end
                if active_x < scroll then
                    scroll = active_x
                end
                n._scroll_dirty = nil
            end
            -- Always re-clamp -- the user's drag handler may have
            -- pushed scroll past the new bounds if widths shrunk
            -- between rebuilds.
            if scroll < 0 then scroll = 0 end
            if scroll > max_scroll then scroll = max_scroll end
            n._scroll = scroll

            -- Backdrop: full-width SURFACE behind every tab so the
            -- inactive labels read as part of the same strip even when
            -- the active underline is the only colour accent.
            d.fill_rect(x, y, w, h, theme.color("SURFACE"))

            theme.set_font(TAB_BAR_FONT)
            local fh = theme.font_height()
            local cx = x - scroll
            for i, label in ipairs(tabs) do
                local tw = widths[i]
                -- Skip tabs entirely off-screen on either side; we
                -- still need to walk the index to keep cx aligned.
                local tab_right = cx + tw
                if tab_right > x and cx < x + w then
                    local lw = theme.text_width(label)
                    local lx = cx + math.floor((tw - lw) / 2)
                    local ly = y + math.floor((h - fh) / 2)
                    if i == active then
                        d.draw_text(lx, ly, label, theme.color("TEXT"))
                        d.fill_rect(cx + 4, y + h - 2, tw - 8, 2,
                            theme.color("ACCENT"))
                    else
                        d.draw_text(lx, ly, label, theme.color("TEXT_MUTED"))
                    end
                end
                cx = cx + tw + TAB_GAP
            end

            -- BORDER hairline at the bottom, drawn last so the active
            -- accent underline still reads above it.
            d.fill_rect(x, y + h - 1, w, 1, theme.color("BORDER"))

            -- Edge gradients to hint at scrollable content. Cheap
            -- single-pixel SURFACE_ALT seam on whichever side has more
            -- tabs hidden.
            if scroll > 0 then
                d.fill_rect(x, y, 1, h - 1, theme.color("BORDER"))
            end
            if scroll < max_scroll then
                d.fill_rect(x + w - 1, y, 1, h - 1, theme.color("BORDER"))
            end
        end,
    })
end

local function build_tab_strip(menu_self, active_idx)
    -- Persist the strip node on the screen instance so the touch
    -- handler attached at on_enter can read its drawn rect (_x/_y/
    -- _ah) and current scroll offset (_scroll). Without persistence
    -- every rebuild would orphan the previous node and the touch
    -- handler would point at stale geometry.
    if not menu_self._tab_strip_node then
        local labels = {}
        for i, c in ipairs(CATEGORIES) do labels[i] = c.label end
        menu_self._tab_strip_node = {
            type = "scroll_tab_bar",
            tabs = labels,
            -- First draw should auto-centre on whatever tab the
            -- transient store restored, even if no _set_tab call has
            -- happened in this open.
            _scroll_dirty = true,
        }
    end
    menu_self._tab_strip_node.active = active_idx
    return menu_self._tab_strip_node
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
    for _, c in ipairs(CATEGORIES) do known[c.id] = true end
    local out = {}
    for _, e in ipairs(list) do
        local cat = known[e.category] and e.category or "apps"
        if cat == cat_id then
            out[#out + 1] = {
                title = e.title, subtitle = e.subtitle,
                icon = icons[e.icon or ""] or icons.grid,
                mod = e.mod,
            }
        end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- "new" style (desk_style pref, shared with the Desktop): the Menu board
-- of the design proposal. 20 px top bar with back + title, a Cozette tab
-- strip, 28 px rows with a solid icon tile, title, grey current value and
-- a chevron, and the key-hint bar. "classic" keeps the layout above.
-- ---------------------------------------------------------------------------

local function new_style()
    return ez.storage.get_pref("desk_style", "new") ~= "classic"
end

local STRIP_H    = 20
local STRIP_PAD  = 6    -- horizontal padding on each side of a label

-- Current value shown right-aligned on a row, for settings where it is
-- cheap to read. Returns nil when there is nothing useful to show.
local VALUES = {
    Display = function()
        local t = ez.storage.get_pref("theme", "dark")
        return t == "light" and "Light" or "Dark"
    end,
    WiFi = function()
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
            return gps.is_enabled() and "On" or "Off"
        end
        return nil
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
            return max_w, STRIP_H
        end,
        draw = function(n, d, x, y, w, h)
            d.fill_rect(x, y, w, h, dl.c("INK"))
            d.draw_hline(x, y + h - 1, w, dl.c("LINE"))
            local tabs = n.tabs or {}
            local widths, total = {}, 0
            for i, t in ipairs(tabs) do
                widths[i] = #t * 6 + STRIP_PAD * 2
                total = total + widths[i]
            end
            n._widths = widths
            -- Scroll so the active tab is visible; strip starts at the
            -- 8 px margin when everything fits.
            local active = n.active or 1
            local start = 0
            for i = 1, active - 1 do start = start + widths[i] end
            local scroll = n._scroll or 0
            if start + widths[active] > scroll + w - 4 then
                scroll = start + widths[active] - (w - 4)
            end
            if start < scroll then scroll = start end
            if total <= w - 4 then scroll = 0 end
            n._scroll = scroll
            n._x0 = x + 2 - scroll
            dl.font("mono")
            local cx = n._x0
            for i, t in ipairs(tabs) do
                local tw = widths[i]
                if cx + tw > x and cx < x + w then
                    if i == active then
                        d.draw_text(cx + STRIP_PAD, y + 3, t, dl.c("MINT"))
                        d.fill_rect(cx + STRIP_PAD, y + h - 3, tw - STRIP_PAD * 2, 2,
                            dl.c("MINT"))
                    else
                        d.draw_text(cx + STRIP_PAD, y + 3, t, dl.c("MUTED"))
                    end
                end
                cx = cx + tw
            end
        end,
    })

    -- One 28 px row. Focus: surface 2 fill with a 2 px inset accent ring
    -- (radius 4); the icon tile then switches to an accent fill.
    node_mod.register("dl_menu_row", {
        focusable = true,
        measure = function(n, max_w, max_h)
            return max_w, dl.ROW_H
        end,
        draw = function(n, d, x, y, w, h)
            local focused = n._focused
            local rx, rw = x + 4, w - 8
            local bg = dl.c("INK")
            if focused then
                bg = dl.c("S2")
                d.fill_round_rect(rx, y + 1, rw, h - 2, 4, dl.c("MINT"))
                d.fill_round_rect(rx + 2, y + 3, rw - 4, h - 6, 3, bg)
            end
            -- Icon tile 22 x 22, radius 4.
            local ix, iy = rx + 6, y + 3
            local tile = focused and dl.c("MINT") or dl.c("S1")
            d.fill_round_rect(ix, iy, 22, 22, 4, tile)
            local fg = focused and dl.c("MINT_INK") or dl.c("MINT")
            local drew = n.solid and dl.icon(d, n.solid, ix + 3, iy + 3, fg, tile)
            if not drew and n.icon and n.icon.sm then
                d.draw_png(ix + 3, iy + 3, n.icon.sm)
            end

            -- Chevron and value, right-aligned.
            dl.font("mono")
            local cx = rx + rw - 8 - 6
            d.draw_text(cx, y + 7, "\u{203A}", dl.c("MUTED"))
            local right = cx - 6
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
            local tx = ix + 22 + 8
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
    { "back",  "back" },
}

function Menu:_build_new(state, active_idx)
    local active_cat = CATEGORIES[active_idx]
    if not self._tab_strip_node or self._tab_strip_node.type ~= "dl_tab_strip" then
        local labels = {}
        for i, c in ipairs(CATEGORIES) do labels[i] = c.short or c.label:upper() end
        self._tab_strip_node = { type = "dl_tab_strip", tabs = labels }
    end
    self._tab_strip_node.active = active_idx

    local rows = {}
    for _, entry in ipairs(active_cat.entries) do
        local item = self:_make_item(entry)
        local vf = VALUES[entry.title]
        local ok, v = false, nil
        if vf then ok, v = pcall(vf) end
        rows[#rows + 1] = {
            type = "dl_menu_row",
            title = entry.title,
            solid = entry.solid,
            icon = entry.icon,
            value = ok and v or nil,
            disabled = entry.disabled,
            on_press = item.on_press,
        }
    end

    -- DESK_HINT is the design's ink (#0A0E10).
    return ui.vbox({ gap = 0, bg = "DESK_HINT" }, {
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
    local is_new = new_style()
    -- The new style draws its own top bar, so it hides the global one.
    Menu.fullscreen = is_new
    if is_new then
        local idx = state.tab_idx or 1
        if idx < 1 or idx > #CATEGORIES then idx = 1 end
        return self:_build_new(state, idx)
    end
    if self._tab_strip_node and self._tab_strip_node.type ~= "scroll_tab_bar" then
        self._tab_strip_node = nil
    end
    local items = {}
    items[#items + 1] = ui.title_bar("Menu", { back = true })

    local active_idx = state.tab_idx or 1
    if active_idx < 1 or active_idx > #CATEGORIES then active_idx = 1 end
    local active_cat = CATEGORIES[active_idx]

    items[#items + 1] = build_tab_strip(self, active_idx)

    -- The tab strip already labels the current category, so the
    -- old in-list section header would just repeat what's pinned a
    -- few pixels above. Skip it and let the first row sit flush
    -- against the tab bar's bottom border.
    local content_items = {}
    for _, entry in ipairs(active_cat.entries) do
        content_items[#content_items + 1] = self:_make_item(entry)
    end
    for _, entry in ipairs(package_entries(active_cat.id)) do
        content_items[#content_items + 1] = self:_make_item(entry)
    end

    local content = ui.vbox({ gap = 0 }, content_items)
    items[#items + 1] = ui.scroll(
        { grow = 1, scroll_offset = state.scroll or 0 }, content)

    return ui.vbox({ gap = 0, bg = "BG" }, items)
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
function Menu:_remember()
    local scroll_off = 0
    -- The scroll node is now at children[3] (title bar, tab strip,
    -- scroll). Walk defensively rather than hard-coding the index in
    -- case the layout grows another header.
    if self._tree and self._tree.children then
        for _, c in ipairs(self._tree.children) do
            if c and c.type == "scroll" then
                scroll_off = c.scroll_offset or 0
                break
            end
        end
    end
    transient.save(MENU_STATE_KEY, {
        focus   = focus_mod.index,
        scroll  = scroll_off,
        tab_idx = (self._state and self._state.tab_idx) or 1,
    })
end

function Menu:on_leave() self:_remember() end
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
    --  STRIP_HIT_PAD: the dilated band above and below the visual
    --                 strip. Touches landing here still claim the
    --                 gesture for the strip (so a horizontal swipe
    --                 that grazes the top of the row beneath doesn't
    --                 activate it) but they're drag-only -- a tap
    --                 here doesn't switch tabs because the user
    --                 didn't really mean to land on the strip.
    local TAB_TAP_SLOP  = 4
    local STRIP_HIT_PAD = 12
    local touch_input   = require("ezui.touch_input")
    self._touch_subs = self._touch_subs or {}
    if #self._touch_subs == 0 then
        local me = self
        local pending = nil

        local function strip_widths(strip)
            if strip._widths and strip.type == "dl_tab_strip" then
                local total = 0
                for _, w in ipairs(strip._widths) do total = total + w end
                return strip._widths, total
            end
            theme.set_font(TAB_BAR_FONT)
            local widths, total = {}, 0
            for i, label in ipairs(strip.tabs) do
                widths[i] = theme.text_width(label) + TAB_PAD_X * 2
                total = total + widths[i]
                            + ((i < #strip.tabs) and TAB_GAP or 0)
            end
            return widths, total
        end

        local function in_strip_visual(strip, x, y)
            if not strip or not strip._x then return false end
            return y >= strip._y
                and y < strip._y + (strip._ah or 0)
                and x >= strip._x
                and x < strip._x + (strip._aw or 0)
        end

        -- Inflated band above + below the visual strip; touches here
        -- claim the gesture but only the visual rect lets a tap
        -- switch tabs.
        local function in_strip_hit(strip, x, y)
            if not strip or not strip._x then return false end
            return y >= strip._y - STRIP_HIT_PAD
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
                if touch_input.is_locked() or touch_input.is_wake_event() then return end
                if not pending or type(data) ~= "table" then return end
                local strip = me._tab_strip_node
                if not strip then return end
                local dx = data.x - pending.x0
                if math.abs(dx) > TAB_TAP_SLOP then
                    pending.dragged = true
                    local _, total = strip_widths(strip)
                    local viewport = strip._aw or 0
                    local max_off  = math.max(0, total - viewport)
                    local new_off  = pending.scroll0 - dx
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
                if touch_input.is_locked() or touch_input.is_wake_event() then
                    pending = nil
                    return
                end
                local p = pending
                pending = nil
                if not p or p.dragged or not p.tappable
                        or type(data) ~= "table" then
                    return
                end
                local strip = me._tab_strip_node
                if not strip then return end
                local widths = strip_widths(strip)
                local scroll = strip._scroll or 0
                local rel_x  = (p.x0 - strip._x) + scroll
                local cursor = 0
                for i, w in ipairs(widths) do
                    if rel_x < cursor + w then
                        me:_set_tab(i)
                        return
                    end
                    cursor = cursor + w + TAB_GAP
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

function Menu:_set_tab(idx)
    if idx < 1 then idx = #CATEGORIES end
    if idx > #CATEGORIES then idx = 1 end
    if idx == (self._state and self._state.tab_idx) then return end
    -- Click feedback. The same "tap" sound list_item plays on
    -- activate so a tab switch sounds the same as a row tap. Lazy
    -- require because the ui_sounds service may not be ready at
    -- module-load order.
    local ok, sounds = pcall(require, "services.ui_sounds")
    if ok and sounds and sounds.play then sounds.play("tap") end
    -- Reset focus + scroll to the top of the new tab; keeping the old
    -- focus index would land us on a row that no longer exists once
    -- the entry list is replaced, and silently scrolled-down content
    -- looks like a stuck screen on a fresh tab open.
    focus_mod.index = 1
    -- Tell the strip its auto-scroll-to-active calculation should run
    -- on the next draw. The strip otherwise leaves the user-set
    -- scroll alone so a finger drag isn't fighting the auto-centre
    -- on every frame.
    if self._tab_strip_node then
        self._tab_strip_node._scroll_dirty = true
    end
    self:set_state({ tab_idx = idx, scroll = 0 })
end

function Menu:handle_key(key)
    if key.special == "LEFT" then
        self:_set_tab((self._state.tab_idx or 1) - 1)
        return "handled"
    elseif key.special == "RIGHT" then
        self:_set_tab((self._state.tab_idx or 1) + 1)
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
