local M = {}
--- Return the saved repeater mode (default off).
--- @function mode()
function M.mode() return ez.storage.get_pref("repeat_mode", "off") end
--- Apply off, charging or always policy to ez.mesh.repeater; called by the mesh loop.
--- @function update()
function M.update()
    local mode = M.mode()
    local wanted = mode == "always" or (mode == "charging" and ez.system.is_charging())
    local state = ez.mesh.repeater()
    if state.active ~= wanted then return ez.mesh.repeater(wanted) end
    return state
end
--- Persist a valid off, charging or always mode and apply it; return the repeater state table or nil, error. Invalid modes assert.
--- @function set_mode(mode)
function M.set_mode(mode)
    assert(mode == "off" or mode == "charging" or mode == "always")
    if not ez.storage.set_pref("repeat_mode", mode) then return nil, "Could not save repeater mode" end
    return M.update()
end

--- @pref repeat_mode
--- off (default), charging or always; applied before mesh update.

return M
