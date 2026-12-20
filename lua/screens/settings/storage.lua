-- Settings > Storage: flash and SD totals, a per-category breakdown
-- (services/storage_usage) and actions to clear DM or channel history.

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

-- Read-only (non-focusable) so trackball focus lands on the actions.
local function row(label, value)
    return ui.info_row({ title = label, subtitle = value })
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
        tier_rows(items, "Internal flash", res.flash)
        if res.sd then
            tier_rows(items, "SD card", res.sd)
        else
            items[#items + 1] = ui.section_label("SD card")
            items[#items + 1] = muted("No SD card inserted.")
        end
    end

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
