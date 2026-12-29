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
--- `charging`, `update` (short version label or nil), `dm_unread`
--- (unread private messages in total), `dm_name` / `dm_key` (sender
--- name and key of the newest conversation with unread messages),
--- `dm_convs` (conversations with unread messages), `notif_unread`
--- (unread notifications), `resume` (text of the resume card offered
--- after a power cut, services.ui_restore).
--- Returns up to `max` (default M.MAX) entries
--- `{ id, icon, text, tone, action }`, most important first; `tone` is a
--- theme token for the icon, `action` names what Enter opens and `arg`
--- is passed along to it (the DM card's conversation key).
--- @function build(sig, max)
function M.build(sig, max)
    sig = sig or {}
    max = max or M.MAX
    local list = {}
    local function add(prio, n) n.prio = prio; list[#list + 1] = n end

    if type(sig.resume) == "string" and sig.resume ~= "" then
        add(5, { id = "resume", icon = "rotate", tone = "ACCENT",
            action = "resume", text = sig.resume })
    end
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
    local dms = tonumber(sig.dm_unread) or 0
    if dms > 0 then
        local txt
        if (tonumber(sig.dm_convs) or 1) <= 1 and sig.dm_name and sig.dm_name ~= "" then
            txt = dms .. " unread from " .. sig.dm_name
        else
            txt = dms .. " unread messages"
        end
        add(15, { id = "dm", icon = "mail", tone = "ACCENT", action = "dm",
            arg = sig.dm_key, text = txt })
    end
    local nn = tonumber(sig.notif_unread) or 0
    if nn > 0 then
        add(35, { id = "notif", icon = "bell", tone = "MUTED", action = "notifications",
            text = nn == 1 and "1 notification" or (nn .. " notifications") })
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
