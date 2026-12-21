-- Settings > Storage: an overview of every storage and memory pool with
-- percentages (app slot, LittleFS, SD, NVS, internal RAM, PSRAM, Lua
-- heap), the per-category and per-directory flash breakdown
-- (services/storage_usage), and actions to clear the cache or DM /
-- channel history.

local ui = require("ezui")
local usage = require("services.storage_usage")

local Storage = { title = "Storage" }

function Storage.initial_state()
    return { res = usage.get(), scanning = false }
end

local function muted(text)
    return ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(text, { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
end

-- Focusable rows without an action: the scroll view follows focus, so
-- non-focusable info rows above the first action could never be
-- scrolled into view with the keyboard or trackball.
local function row(label, value)
    return ui.list_item({ title = label, subtitle = value })
end

local fmt, pct = usage.fmt, usage.pct

-- "<used> of <total> (NN%)" for a used/total pair.
local function of(used, total)
    return fmt(used) .. " of " .. fmt(total) .. "  (" .. pct(used, total) .. ")"
end

-- Heap pools: show used share, free bytes and the largest free block
-- (fragmentation decides whether a big allocation still fits).
local function heap_row(label, h)
    if not h or not h.total or h.total == 0 then return row(label, "n/a") end
    local used = h.total - h.free
    return row(label, fmt(h.free) .. " free of " .. fmt(h.total)
        .. "  (" .. pct(used, h.total) .. " used), largest " .. fmt(h.largest))
end

local function overview_rows(out, res)
    local m = res.mem or {}
    out[#out + 1] = ui.section_label("Overview")
    local app = m.app or {}
    if app.slot_size and (app.image_size or 0) > 0 then
        out[#out + 1] = row("Firmware (" .. (app.label or "app") .. ")",
            of(app.image_size, app.slot_size))
    end
    out[#out + 1] = row("Flash files (LittleFS)", of(res.flash.used, res.flash.total))
    if res.sd then
        out[#out + 1] = row("SD card", of(res.sd.used, res.sd.total))
    end
    if m.nvs then
        out[#out + 1] = row("Settings store (NVS)", string.format(
            "%d of %d entries  (%s)", m.nvs.used, m.nvs.total, pct(m.nvs.used, m.nvs.total)))
    end
    out[#out + 1] = heap_row("Internal RAM", m.internal)
    out[#out + 1] = heap_row("PSRAM", m.psram)
    if m.lua_heap then out[#out + 1] = row("Lua heap", fmt(m.lua_heap)) end
end

-- Top-level directories by size, biggest first (at most `max`).
local function dir_rows(out, t, max)
    local list = {}
    for d, v in pairs(t.dirs or {}) do list[#list + 1] = { d, v } end
    table.sort(list, function(a, b) return a[2] > b[2] end)
    for i = 1, math.min(#list, max) do
        out[#out + 1] = row(list[i][1], fmt(list[i][2]) .. "  ("
            .. pct(list[i][2], t.used) .. ")")
    end
end

local function tier_rows(out, title, t)
    out[#out + 1] = ui.section_label(title)
    out[#out + 1] = row("Used", usage.fmt(t.used) .. " of " .. usage.fmt(t.total)
        .. "  (" .. usage.fmt(t.free) .. " free)")
    for _, c in ipairs(usage.CATEGORIES) do
        local v = t.by_cat[c.id] or 0
        if v > 0 or c.id == "dm" then
            out[#out + 1] = row(c.label, usage.fmt(v))
        end
        if c.id == "channels" then
            local names = {}
            for n in pairs(t.channels) do names[#names + 1] = n end
            table.sort(names)
            for _, n in ipairs(names) do
                out[#out + 1] = row("  " .. n, usage.fmt(t.channels[n]))
            end
        end
    end
    out[#out + 1] = muted("Largest folders")
    dir_rows(out, t, 6)
end

local function confirm_clear(self, title, message, fn)
    require("ezui.dialog").confirm({
        title = title, message = message, ok_label = "Delete",
    }, function()
        fn()
        usage.scan()
        self:set_state({ scanning = true })
    end)
end

function Storage:build(state)
    local items = {}
    local res = state.res
    if state.scanning or not res then
        items[#items + 1] = muted("Measuring storage...")
    end
    if res then
        overview_rows(items, res)
        tier_rows(items, "Internal flash", res.flash)
        if res.sd then
            tier_rows(items, "SD card", res.sd)
        else
            items[#items + 1] = ui.section_label("SD card")
            items[#items + 1] = muted("No SD card inserted.")
        end
    end

    local cache_bytes = res and res.flash.dirs[usage.CACHE_DIR] or 0
    items[#items + 1] = ui.list_item({
        title = "Clear cache",
        subtitle = cache_bytes > 0 and (fmt(cache_bytes) .. " in " .. usage.CACHE_DIR)
            or "Nothing cached",
        on_press = function()
            spawn(function()
                usage.clear_cache(true)
                usage.scan()
            end)
            self:set_state({ scanning = true })
        end,
    })

    items[#items + 1] = ui.section_label("History")
    items[#items + 1] = muted("Messages are saved encrypted with a key derived "
        .. "from this device's identity. DMs are saved by default; "
        .. "channels only when turned on in their settings.")
    local dm = require("services.direct_messages")
    items[#items + 1] = ui.list_item({
        title = "Clear DM history",
        subtitle = dm.history_loaded() and "All conversations" or "Locked",
        on_press = function()
            confirm_clear(self, "Clear DM history?",
                "Delete every direct message on flash and SD?",
                function() dm.clear_all_history() end)
        end,
    })
    local channels = require("services.channels")
    local shown = 0
    for _, c in ipairs(channels.get_list() or {}) do
        local n = c.name
        -- Channels without saved history (pref off, no files in the last
        -- scan on either tier) have nothing to clear.
        local files = (res and res.flash.channels[n])
            or (res and res.sd and res.sd.channels[n])
        local saved = channels.is_history_saved(n)
        if saved or files then
            shown = shown + 1
            items[#items + 1] = ui.list_item({
                title = "Clear " .. n,
                subtitle = saved and "Saved history" or "Leftover history",
                on_press = function()
                    confirm_clear(self, "Clear history?",
                        "Delete all messages of " .. n .. "?",
                        function() channels.clear_history(n) end)
                end,
            })
        end
    end
    if shown == 0 then
        items[#items + 1] = muted("No channel history is saved.")
    end
    items[#items + 1] = ui.list_item({
        title = "Rescan",
        on_press = function()
            usage.scan()
            self:set_state({ scanning = true })
        end,
    })

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Storage", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Storage:on_enter()
    if not self._sub then
        self._sub = ez.bus.subscribe("storage/usage", function(_, res)
            self:set_state({ res = res or usage.get(), scanning = false })
        end)
    end
    if not usage.get() then
        usage.scan()
        self:set_state({ scanning = true })
    end
end

function Storage:on_exit()
    if self._sub then
        ez.bus.unsubscribe(self._sub)
        self._sub = nil
    end
end

function Storage:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return Storage
