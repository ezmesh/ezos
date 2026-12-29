-- Reach picker shared by channel settings, the channel chat menu and the
-- DM conversation menu. Offers the three flood scopes a channel or
-- contact can use: the default region (Settings > Radio), Everywhere
-- (unscoped), or one named region typed by the user.

local flood_scope = require("util.flood_scope")

local M = {}

local function default_region()
    local ok, rp = pcall(function() return require("services.radio_params").get() end)
    return ok and rp and rp.region or ""
end

--- Label for the current value, e.g. "Default (nl)", "Everywhere", "nl-zh".
function M.label(value)
    return flood_scope.label(value, default_region())
end

--- Push the picker. `current` is the stored value, `on_set(value)` stores
--- a new one and returns true on success; `on_done()` runs after a change.
function M.open(current, on_set, on_done)
    local screen_mod = require("ezui.screen")
    local Menu = require("screens.dialog.menu")
    local dr = default_region()
    local kind, list = flood_scope.parse(current)
    local function apply(v)
        if on_set(v) then
            if on_done then on_done() end
            return true
        end
        return false
    end
    local items = {
        {
            title = "Default (" .. (dr ~= "" and dr or "everywhere") .. ")",
            subtitle = "Region from Settings -> Radio",
            trailing = kind == "default" and "*" or nil,
            on_press = function() apply("") end,
        },
        {
            title = "Everywhere (unscoped)",
            subtitle = "Every repeater that allows untagged traffic",
            trailing = kind == "unscoped" and "*" or nil,
            on_press = function() apply("*") end,
        },
        {
            title = "Region...",
            subtitle = kind == "regions" and ("Now: " .. list[1]) or "Type a region, e.g. nl-zh",
            trailing = kind == "regions" and "*" or nil,
            on_press = function()
                require("ezui.dialog").prompt({
                    title = "Region",
                    message = "Region name, e.g. nl-zh. " .. flood_scope.HELP,
                    value = kind == "regions" and list[1] or "",
                }, function(v)
                    if v == nil then return end
                    v = tostring(v):gsub("^%s+", ""):gsub("%s+$", "")
                    if v == "" or not apply(v) then
                        local notif = require("services.notifications")
                        notif.post({ title = "Invalid region name", source = "system" })
                    end
                end)
            end,
        },
    }
    screen_mod.push(screen_mod.create(Menu, Menu.initial_state(items, "Reach")))
end

return M
