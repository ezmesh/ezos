local M = {}
function M.mode() return ez.storage.get_pref("repeat_mode", "off") end
function M.update()
    local mode = M.mode()
    local wanted = mode == "always" or (mode == "charging" and ez.system.is_charging())
    local state = ez.mesh.repeater()
    if state.active ~= wanted then return ez.mesh.repeater(wanted) end
    return state
end
function M.set_mode(mode)
    assert(mode == "off" or mode == "charging" or mode == "always")
    if not ez.storage.set_pref("repeat_mode", mode) then return nil, "Could not save repeater mode" end
    return M.update()
end
return M
