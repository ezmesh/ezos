-- After joining a channel, ask whether its history should be saved
-- (opt-in, see services/channels ch_p_<name>). Yes is never preselected
-- for #Public, which is shared with every MeshCore user nearby.

local M = {}

function M.ask(name)
    local channels_svc = require("services.channels")
    if channels_svc.is_history_saved(name) then return end
    require("ezui.dialog").confirm({
        title = "Save history?",
        message = "Keep messages of " .. name .. " after a reboot? "
            .. "They are stored encrypted on this device.",
        ok_label = "Save",
        cancel_label = "No",
    }, function()
        channels_svc.set_history_saved(name, true)
    end)
end

return M
