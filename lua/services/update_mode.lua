-- Update mode: a lean device state for the firmware download.
--
-- The OTA download (ez.ota.apply_full_url) needs a socket, lwIP and
-- WiFi buffers in internal RAM, which after some uptime has only a
-- few tens of KB free. enter() releases what the UI can give back
-- before the download starts; leave() undoes the reversible parts when
-- the update fails or is cancelled. On success the device reboots, so
-- nothing needs restoring.
--
-- What enter() does, and why:
--   * Closes every screen between the root and the caller. Their widget
--     trees, map tile caches and history lists are released and their
--     on_exit hooks stop screen-owned timers and subscriptions. Closed
--     screens are not reopened by leave(); the user lands back on the
--     caller with the root below it.
--   * Stops the audio engine (I2S DMA buffers live in internal RAM).
--   * Turns off display DMA flushing, whose two bounce buffers are
--     internal DMA memory (7.5 KB). Restored by leave().
--   * Pauses Bluetooth (services.ble_companion.pause): the NimBLE host
--     and controller hold ~25-30 KB of internal RAM, and with BLE and
--     WiFi both on only ~15 KB is left, too little for the download
--     task. The phone sees a normal disconnect. leave() resumes it; the
--     ble_on pref is never touched, so after a successful update the
--     reboot brings Bluetooth back as before.
--   * Holds a wakelock so the progress stays visible.
--   * Runs two full Lua GC cycles.
--   * Subscribes to ota/progress and calls leave() itself when the
--     download ends ("end" or "error"), so the ota wakelock and the
--     paused Bluetooth never outlive the download even if no screen is
--     listening any more (issue #443). "confirm" keeps update mode: the
--     caller finishes it with ez.ota.confirm_system_write.
-- The LoRa radio keeps receiving: its buffers are allocated at boot and
-- are not returned by pausing RX, and DMs should still arrive.

local M = {}

local active = nil   -- saved state while in update mode, nil otherwise

local function heap()
    return ez.system.get_free_heap() or 0
end

--- True while the device is in update mode.
--- @function is_active()
--- @return boolean
function M.is_active() return active ~= nil end

--- Put the device in update mode. Calling it again while active returns
--- the first report.
--- @function enter(keep)
--- @param keep Screen instance that stays on top (the firmware update screen)
--- @return Table { before_free, after_free }, bytes of free internal heap
function M.enter(keep)
    if active then return active.report end
    local screen = require("ezui.screen")
    local bf = heap()
    active = {}

    -- Close every screen between the root (index 1) and `keep`.
    local stack = screen.stack
    for i = #stack - 1, 2, -1 do
        local inst = stack[i]
        if inst ~= keep then
            table.remove(stack, i)
            if inst.on_exit then pcall(inst.on_exit, inst) end
            inst._tree = nil
        end
    end

    local ok_ae, ae = pcall(require, "engine.audio_engine")
    if ok_ae and ae and ae.stop then pcall(ae.stop) end

    local st = ez.display.flush_stats and ez.display.flush_stats() or {}
    if st.dma then
        active.restore_dma = true
        ez.display.set_flush_mode({ dma = false })
    end

    local ok_ble, ble = pcall(require, "services.ble_companion")
    if ok_ble and ble.pause and ble.pause() then active.resume_ble = true end

    screen.acquire_wakelock("ota")

    active.after = {}
    active.sub = ez.bus.subscribe("ota/progress", function(_topic, data)
        if type(data) ~= "table" then return end
        if data.phase == "end" or data.phase == "error" then M.leave() end
    end)

    collectgarbage("collect")
    collectgarbage("collect")

    local af = heap()
    active.report = {
        before_free = bf, after_free = af,
    }
    ez.log(string.format("[update_mode] enter: internal free %d -> %d", bf, af))
    return active.report
end

--- Leave update mode after the download ends, fails or is cancelled: restores display
--- DMA flushing, resumes Bluetooth if enter() paused it and releases the
--- wakelock. No-op when not active.
--- @function leave()
function M.leave()
    if not active then return end
    local st = active
    active = nil
    if st.sub then ez.bus.unsubscribe(st.sub) end
    if st.restore_dma then ez.display.set_flush_mode({ dma = true }) end
    if st.resume_ble then
        pcall(function() require("services.ble_companion").resume() end)
    end
    require("ezui.screen").release_wakelock("ota")
    for _, fn in ipairs(st.after or {}) do pcall(fn) end
    ez.log("[update_mode] leave")
end

--- Run fn when update mode ends (leave()), or now when it is not active.
--- The firmware update screen uses this to defer its own cleanup (WiFi
--- hold, Bluetooth resume) when it closes while a download still runs.
--- @function after_leave(fn)
--- @param fn Function called with no arguments
function M.after_leave(fn)
    if not active then pcall(fn); return end
    active.after[#active.after + 1] = fn
end

return M
