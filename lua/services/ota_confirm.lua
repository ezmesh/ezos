-- services.ota_confirm: confirms a freshly installed OTA image once the
-- UI is up.
--
-- After an OTA the new image boots in ESP-IDF's PENDING_VERIFY state
-- (verifyRollbackLater() in ota_bindings.cpp stops the Arduino core from
-- confirming it early). If the device resets before ez.ota.mark_valid()
-- runs, the bootloader rolls back to the previous slot.
--
-- The image is marked valid when both of these have happened, in either
-- order:
--   * services_ready(): boot.lua finished starting services.
--   * on_frame(stack): screen.lua flushed a frame with the Desktop at the
--     root of the screen stack.
-- A crash before the first Desktop frame therefore still rolls back,
-- while a power cycle a moment after the Desktop appears keeps the new
-- image (the earlier fixed 5 s timer rolled back in that case).

local M = {}

local services_up = false
local frame_seen = false
local done = false
local desktop_def = nil

local function try_confirm()
    if done or not (services_up and frame_seen) then return end
    done = true
    -- mark_valid() is a no-op on an image that is already valid but
    -- also raises the OTA version floor, so it runs on every boot.
    if ez.ota and ez.ota.mark_valid then
        local state = ez.ota.image_state and ez.ota.image_state()
        local ok = ez.ota.mark_valid()
        if state == "pending_verify" then
            ez.log("[OTA] new image confirmed after first Desktop frame: " .. tostring(ok))
        end
    end
end

--- Registers the Desktop screen definition that counts as "UI up".
--- @function set_desktop(def)
function M.set_desktop(def)
    desktop_def = def
end

--- Called by boot.lua once every service has started.
--- @function services_ready()
function M.services_ready()
    services_up = true
    try_confirm()
end

--- Called by screen.lua after each flushed frame with the screen stack.
-- Cheap after the first confirmation: a single boolean test.
--- @function on_frame(stack)
function M.on_frame(stack)
    if done or frame_seen then return end
    local root = stack and stack[1]
    if root and desktop_def and root._def == desktop_def then
        frame_seen = true
        try_confirm()
    end
end

--- True once mark_valid() has been called this boot.
--- @function confirmed()
function M.confirmed()
    return done
end

return M
