-- Desktop notice stack: turns a snapshot of device signals into a short,
-- priority-ordered list of cards. Pure (no ez.* calls) so the ordering
-- is covered by tools/tests/update_check.lua; lua/screens/desktop.lua
-- gathers the signals and draws the cards.

local M = {}

--- Maximum number of cards the Desktop shows.
--- @field MAX
M.MAX = 3

--- Build the notice list from a signal snapshot. Signals:
--- `boot_errors` (number of services that failed to start),
--- `power_mode` ("normal" | "frugal" | "survival"), `battery_pct`,
--- `charging`, `update` (short version label or nil).
--- Returns up to `max` (default M.MAX) entries
--- `{ id, icon, text, tone, action }`, most important first; `tone` is a
--- theme token for the icon and `action` names what Enter opens.
--- @function build(sig, max)
function M.build(sig, max)
    sig = sig or {}
    max = max or M.MAX
    local list = {}
    local function add(prio, n) n.prio = prio; list[#list + 1] = n end

    local errs = tonumber(sig.boot_errors) or 0
    if errs > 0 then
        add(10, { id = "boot", icon = "log", tone = "RED", action = "logs",
            text = errs == 1 and "1 service failed" or (errs .. " services failed") })
    end
    if not sig.charging and (sig.power_mode == "survival"
            or sig.power_mode == "frugal") then
        local pct = tonumber(sig.battery_pct)
        local txt = pct and ("Battery " .. math.floor(pct) .. "%")
            or "Battery low"
        add(sig.power_mode == "survival" and 20 or 40,
            { id = "power", icon = "power", tone = "AMBER", action = "power",
              text = txt })
    end
    if type(sig.update) == "string" and sig.update ~= "" then
        add(30, { id = "update", icon = "upload", tone = "ACCENT",
            action = "update", text = "Update " .. sig.update })
    end

    table.sort(list, function(a, b) return a.prio < b.prio end)
    while #list > max do table.remove(list) end
    return list
end

return M
