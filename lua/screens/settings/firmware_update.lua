-- Firmware update: pull the rolling-main or rolling-test manifest from
-- GitHub Releases, verify its Ed25519 signature against the embedded
-- ez.ota.signing_pubkey(), and stream firmware-full.bin.zz (the zlib-
-- compressed bootloader + partition table + app) into the inactive OTA
-- partition via ez.ota.apply_full_url, which inflates while downloading.
-- The signature decides what gets installed; TLS (certificates checked
-- against the bundled public roots) adds transport authenticity.
--
-- Flow:
--   on_enter: fetch manifest.json + manifest.json.sig, verify, compare
--             current build_sha against manifest.sha.
--   Install:  call ez.ota.apply_full_url with the raw signed manifest;
--             the firmware re-verifies it and reads the download
--             parameters (full_z_url, sizes, hashes) from it.
--             Progress arrives via the "ota/progress" bus topic.
--   On end:   ez.ota.pending_partition() flips non-nil; surface a
--             "Reboot to apply" button.

local ui     = require("ezui")
local dialog = require("ezui.dialog")
local whats_new = require("screens.settings.whats_new")
local screen_mod = require("ezui.screen")
local update_check = require("services.update_check")
local update_mode = require("services.update_mode")

local FirmwareUpdate = { title = "Firmware Update", no_restore = true }


local CHANNELS = update_check.CHANNELS
local url_for = update_check.url_for

local function format_bytes(n)
    n = n or 0
    if n < 1024 then return tostring(n) .. " B" end
    if n < 1024 * 1024 then return string.format("%.1f KB", n / 1024) end
    return string.format("%.2f MB", n / (1024 * 1024))
end


local function current_sha()
    local info = update_check.firmware_info() or {}
    return info.build_sha
end

local function current_build_at()
    local info = update_check.firmware_info() or {}
    return info.build_at
end

local function is_downgrade(state)
    if not state.manifest then return false end
    local cur_at = current_build_at()
    -- The firmware keeps the newest build time that has run here; a
    -- manifest older than that is a downgrade even if the running build
    -- is older still.
    local floor = ez.ota.version_floor and ez.ota.version_floor()
    if floor and (not cur_at or cur_at == "" or floor > cur_at) then cur_at = floor end
    local m_at   = state.manifest.built_at
    if not cur_at or cur_at == "" or not m_at or m_at == "" then
        return false
    end
    return m_at < cur_at
end

local function short(s, n)
    n = n or 7
    if not s or s == "" then return "?" end
    return s:sub(1, n)
end

function FirmwareUpdate.initial_state()
    local saved = tonumber(ez.storage.get_pref("ota_channel", 1)) or 1
    if saved < 1 or saved > #CHANNELS then saved = 1 end
    return {
        channel       = saved,
        loading       = true,
        error         = nil,
        manifest      = nil,
        verified      = false,
        installing    = false,
        progress_bytes = 0,
        progress_phase = nil,
        progress_error = nil,
        wifi_connected = ez.wifi.is_connected and ez.wifi.is_connected() or false,
        remote_versions = nil,
    }
end

-- Fetch and verify a manifest for the given channel tag. `self` is the
-- screen instance; the result lands via set_state.
local function fetch_manifest(self, tag)
    self:set_state({
        loading       = true,
        error         = nil,
        manifest      = nil,
        verified      = false,
        installing    = false,
        progress_bytes = 0,
        progress_phase = nil,
        progress_error = nil,
        remote_versions = false,
    })

    local this = self
    spawn(function()
        local manifest, err = update_check.fetch_verified(tag)
        if not manifest then
            this:set_state({ loading = false, error = err })
            return
        end
        -- Share the verified result with the Desktop notice stack.
        update_check.record(manifest, tag)

        this:set_state({
            loading  = false,
            verified = true,
            manifest = manifest,
        })

        -- Best-effort fetch of remote changelog (non-blocking, no error on failure)
        -- versions.json itself is unsigned; only show it when it matches
        -- the hash in the signed manifest.
        local vres = ez.http.fetch(url_for(tag, "versions.json"), { timeout = 10000 })
        local want = manifest.versions_sha256
        if vres.ok and vres.status == 200 and vres.body and type(want) == "string"
                and ez.crypto.bytes_to_hex(ez.crypto.sha256(vres.body)):lower()
                    == want:lower() then
            local versions = whats_new.parse_versions(vres.body)
            if versions then
                this:set_state({ remote_versions = versions })
            end
        end
    end)
end

function FirmwareUpdate:on_enter()
    -- Bring WiFi back if the idle timeout turned it off (services.wifi_power).
    require("services.wifi_power").need("fw_screen")
    -- With Bluetooth and WiFi both on only ~5 KB of internal RAM is free,
    -- too little even for the TLS connect of the manifest fetch (measured
    -- on hardware, issue #382). Pause Bluetooth while this screen is open;
    -- on_exit resumes it. After a successful install the device reboots
    -- and starts Bluetooth from the unchanged ble_on pref.
    if not self._ble_paused then
        local ok, ble = pcall(require, "services.ble_companion")
        self._ble_paused = ok and ble.pause() or false
    end
    if not self._sub then
        self._sub = ez.bus.subscribe("ota/progress", function(_topic, data)
            if type(data) ~= "table" then return end
            if data.phase == "error" then update_mode.leave() end
            self:set_state({
                progress_phase = data.phase,
                progress_bytes = data.bytes or 0,
                progress_error = data.error,
                bl_differs     = data.bootloader_differs,
                pt_differs     = data.partitions_differ,
                -- nil on firmware older than issue #442: treat as allowed
                -- so the C++ side stays the one that refuses.
                pt_write_ok    = data.write_allowed ~= false,
                pt_refusal     = data.write_refusal,
                installing     = data.phase ~= "error" and data.phase ~= "confirm"
                                 and self._state.installing or false,
            })
        end)
    end

    local s = self:get_state()
    if s.manifest or s.error or s.installing then return end

    local ch = CHANNELS[s.channel] or CHANNELS[1]
    fetch_manifest(self, ch.tag)
end

function FirmwareUpdate:on_exit()
    if self._sub then
        ez.bus.unsubscribe(self._sub)
        self._sub = nil
    end
    -- Back is refused while a download runs (handle_key), but the screen
    -- can still be closed by other paths (a fault, "exit"). The download
    -- task cannot be stopped, so keep WiFi and Bluetooth as they are until
    -- update mode ends with the download, then undo them (issue #443).
    local ble_paused = self._ble_paused
    self._ble_paused = false
    update_mode.after_leave(function()
        require("services.wifi_power").release("fw_screen")
        if ble_paused then
            pcall(function() require("services.ble_companion").resume() end)
        end
    end)
    -- With nothing running (no install, "end", "error"), make sure the
    -- wakelock and lean mode go with the screen. A prompt left open at
    -- "confirm" by a non-Back exit is cancelled first. While the download
    -- runs this is skipped: update_mode leaves by itself when it ends.
    local st = self._state or {}
    local phase = st.progress_phase
    local running = st.installing and phase ~= "end" and phase ~= "error"
        and phase ~= "confirm"
    if not running then
        if phase == "confirm" then pcall(ez.ota.confirm_system_write, "cancel") end
        update_mode.leave()
    end
end

local function install(self, allow_downgrade)
    local m = self._state.manifest
    if not m or not m.full_z_url or not m.full_z_sha256 or not m.full_sha256
        or not m.full_z_size or not m.full_size then
        self:set_state({
            progress_phase = "error",
            progress_error = "manifest missing full_z_url -- republish " ..
                "the rolling-" .. (CHANNELS[self._state.channel] or {}).label
                .. " release",
        })
        return
    end
    -- Show the busy state (and hide the Install button) right away; the
    -- update-mode cleanup and the task start run one frame later, after
    -- this state has been drawn.
    self:set_state({
        installing     = true,
        back_blocked   = false,
        progress_phase = "start",
        progress_bytes = 0,
        progress_error = nil,
    })
    local me = self
    spawn(function()
        defer()
        update_mode.enter(me)
        local res = ez.ota.apply_full_url({
            manifest = m._raw, signature = m._sig,
            channel = m.tag, allow_downgrade = allow_downgrade == true,
        })
        if not res.ok then
            update_mode.leave()
            me:set_state({
                installing     = false,
                progress_phase = "error",
                progress_error = res.error or "failed to start",
            })
        end
    end)
end

local function status_section(state)
    local nodes = {}
    nodes[#nodes + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget("Current build", { color = "ACCENT", font = "ark12" }))

    local info = update_check.firmware_info() or {}
    local cur = current_sha() or "(no SHA embedded)"
    local is_local_build = (cur == "(no SHA embedded)")
    local cur_ver = info.version or ""
    local cur_label = cur
    if cur_ver ~= "" then cur_label = cur_ver .. "  " .. cur end
    nodes[#nodes + 1] = ui.padding({ 0, 8, 6, 8 },
        ui.text_widget(cur_label, { font = "default" }))

    if is_local_build then
        nodes[#nodes + 1] = ui.padding({ 0, 8, 6, 8 },
            ui.text_widget(
                "Local dev build -- no downgrade detection.",
                { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
    end

    if state.manifest then
        local ch = CHANNELS[state.channel] or CHANNELS[1]
        nodes[#nodes + 1] = ui.padding({ 4, 8, 4, 8 },
            ui.text_widget("Latest on " .. ch.tag,
                { color = "ACCENT", font = "ark12" }))

        local latest = state.manifest.short_sha or short(state.manifest.sha)
        local m_ver = state.manifest.version or ""
        -- Download size: the compressed full image.
        local size_str = format_bytes(state.manifest.full_z_size or state.manifest.size or 0)
        local built = state.manifest.built_at or ""
        local latest_label = latest
        if m_ver ~= "" then latest_label = m_ver .. "  " .. latest_label end
        nodes[#nodes + 1] = ui.padding({ 0, 8, 2, 8 },
            ui.text_widget(latest_label, { font = "default" }))
        -- Size on its own line: next to the version it was cut off at
        -- larger text sizes.
        local meta = size_str
        if built ~= "" then meta = meta .. ", built " .. built:gsub("T", " "):gsub("Z$", "") end
        nodes[#nodes + 1] = ui.padding({ 0, 8, 6, 8 },
            ui.text_widget(meta, { wrap = true, color = "TEXT_MUTED", font = "ark12" }))

        local up_to_date = (cur ~= "(no SHA embedded)") and
                           (cur:sub(1, 7) == latest:sub(1, 7))
        if up_to_date then
            nodes[#nodes + 1] = ui.padding({ 4, 8, 4, 8 },
                ui.text_widget("Up to date.",
                    { color = "TEXT_MUTED", font = "ark12" }))
        elseif is_downgrade(state) then
            nodes[#nodes + 1] = ui.padding({ 4, 8, 4, 8 },
                ui.text_widget(
                    "! Older build than running firmware.\n" ..
                    "Installing will downgrade. Could also be a " ..
                    "MITM serving an old signed manifest.",
                    { wrap = true, color = "ACCENT", font = "ark12" }))
        end
    end

    return nodes
end

-- Short "what's new" list for the offered build, from the release's
-- versions.json (the same file "What's changed" shows in full). Only
-- shown when the manifest is a different build from the one running.
local function summary_section(state)
    local nodes = {}
    local m = state.manifest
    if not m or not state.remote_versions then return nodes end
    local cur = update_check.current()
    if cur.sha and m.sha and cur.sha:sub(1, 7) == m.sha:sub(1, 7) then
        return nodes
    end
    local lines, total = update_check.summarize(state.remote_versions,
        cur.version, 5, whats_new.ascii_safe)
    if #lines == 0 then return nodes end
    nodes[#nodes + 1] = ui.padding({ 6, 8, 2, 8 },
        ui.text_widget("What's new", { color = "ACCENT", font = "ark12" }))
    for _, l in ipairs(lines) do
        nodes[#nodes + 1] = ui.padding({ 0, 8, 2, 12 },
            ui.text_widget("- " .. l, { wrap = true, font = "ark12" }))
    end
    if total > #lines then
        nodes[#nodes + 1] = ui.padding({ 0, 8, 2, 12 },
            ui.text_widget("and " .. (total - #lines) .. " more",
                { color = "TEXT_MUTED", font = "ark12" }))
    end
    return nodes
end

-- Finish an install parked at the "confirm" phase. The new app is
-- already on flash, so this does not download anything again.
local function confirm_system(self, choice)
    local res = ez.ota.confirm_system_write(choice)
    if choice == "cancel" then
        update_mode.leave()
        self:set_state({ installing = false, progress_phase = nil })
    elseif not res.ok then
        update_mode.leave()
        self:set_state({
            installing     = false,
            progress_phase = "error",
            progress_error = res.error or "failed",
        })
    end
end

-- Shown when the downloaded image's bootloader and/or partition table
-- differ from what's on flash. Overwriting those from the running app
-- can brick the device on power loss, so the user decides.
local function confirm_section(self, state)
    local me = self
    local nodes = {}
    local what
    if state.pt_differs and state.bl_differs then
        what = "This update changes the bootloader and the partition table."
    elseif state.pt_differs then
        what = "This update changes the partition table."
    else
        what = "This update comes with a different bootloader."
    end
    nodes[#nodes + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget(what .. " The new firmware is downloaded and verified.",
            { wrap = true, color = "ACCENT", font = "ark12" }))

    if not state.pt_differs then
        nodes[#nodes + 1] = ui.padding({ 0, 8, 4, 8 },
            ui.text_widget("Keeping the current bootloader is safe; the new " ..
                "firmware runs on it.",
                { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
        nodes[#nodes + 1] = ui.padding({ 4, 8, 4, 8 },
            ui.button("Keep bootloader (safe)", {
                on_press = function() confirm_system(me, "keep") end,
            }))
    else
        nodes[#nodes + 1] = ui.padding({ 0, 8, 4, 8 },
            ui.text_widget("The new firmware needs the new layout. The safe " ..
                "route is the USB web flasher.",
                { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
    end

    -- The new partition table moves an app slot or otadata, so writing
    -- it from here would leave nothing bootable (issue #442). Only the
    -- USB flasher can install this update.
    if state.pt_differs and not state.pt_write_ok then
        nodes[#nodes + 1] = ui.padding({ 0, 8, 4, 8 },
            ui.text_widget("It cannot be installed over the air (" ..
                tostring(state.pt_refusal or "layout moves") ..
                "). Use the web flasher at ezme.sh/console over USB.",
                { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
        nodes[#nodes + 1] = ui.padding({ 4, 8, 8, 8 },
            ui.button("Cancel update", {
                on_press = function() confirm_system(me, "cancel") end,
            }))
        return nodes
    end

    nodes[#nodes + 1] = ui.padding({ 4, 8, 4, 8 },
        ui.button("Write anyway (at own risk)", {
            on_press = function()
                dialog.confirm({
                    title    = "Write at your own risk?",
                    message  = "If power is lost during this step the " ..
                        "device will not boot until it is reflashed over " ..
                        "USB. Keep it charged and plugged in. Continue?",
                    ok_label     = "Write",
                    cancel_label = "Back",
                }, function() confirm_system(me, "write") end)
            end,
        }))
    nodes[#nodes + 1] = ui.padding({ 4, 8, 8, 8 },
        ui.button("Cancel update", {
            on_press = function() confirm_system(me, "cancel") end,
        }))
    return nodes
end

-- True while an update is downloading, verifying or writing (not while
-- parked at the "confirm" prompt, which needs its own buttons, nor after
-- "end" / "error"). The device is slow to respond then, so controls that
-- cannot usefully act are left out of the tree entirely.
local function is_busy(state)
    if state.progress_phase == "confirm" or state.progress_phase == "error"
            or state.progress_phase == "end" then
        return false
    end
    return state.installing == true
end

local function progress_section(state)
    if not state.installing and not state.progress_phase then return {} end

    local phase = state.progress_phase or ""
    local nodes = {}

    if phase == "error" then
        nodes[#nodes + 1] = ui.padding({ 8, 8, 4, 8 },
            ui.text_widget("Update failed: " .. (state.progress_error or "?"),
                { wrap = true, color = "ACCENT", font = "ark12" }))
    elseif phase == "end" then
        nodes[#nodes + 1] = ui.padding({ 8, 8, 2, 8 },
            ui.progress(1.0, { height = 10 }))
        nodes[#nodes + 1] = ui.padding({ 2, 8, 4, 8 },
            ui.text_widget("Download complete -- " ..
                format_bytes(state.progress_bytes) ..
                ". Reboot to apply.",
                { wrap = true, color = "ACCENT", font = "ark12" }))
    else
        -- Progress bytes count the compressed download (full_z_size).
        local total = state.manifest and state.manifest.full_z_size or 0
        local frac = 0
        if total > 0 then
            frac = math.min(1, state.progress_bytes / total)
        end
        nodes[#nodes + 1] = ui.padding({ 8, 8, 2, 8 },
            ui.progress(frac, { height = 10 }))
        local label = (phase == "write") and "Downloading and writing: "
            or (phase == "connect") and "Connecting... "
            or (phase == "retry") and "Connection lost, retrying: "
            or "Preparing update... "
        nodes[#nodes + 1] = ui.padding({ 2, 8, 4, 8 },
            ui.text_widget(label ..
                format_bytes(state.progress_bytes) ..
                (total > 0 and (" / " .. format_bytes(total)) or ""),
                { color = "TEXT_MUTED", font = "ark12" }))
        if phase == "retry" and state.progress_error then
            nodes[#nodes + 1] = ui.padding({ 0, 8, 4, 8 },
                ui.text_widget(state.progress_error,
                    { wrap = true, color = "AMBER", font = "ark12" }))
        end
        nodes[#nodes + 1] = ui.padding({ 0, 8, 4, 8 },
            ui.text_widget("Updating. The device may respond slowly; " ..
                "keep it powered until it finishes.",
                { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
        if state.back_blocked then
            nodes[#nodes + 1] = ui.padding({ 0, 8, 4, 8 },
                ui.text_widget("Back is disabled until the update " ..
                    "finishes; it cannot be stopped once started.",
                    { wrap = true, color = "AMBER", font = "ark12" }))
        end
    end

    return nodes
end

function FirmwareUpdate:build(state)
    local content = {}
    -- pending_partition() flips non-nil only after the C++ side has
    -- moved the boot slot, so it's the source of truth for "ready to
    -- reboot" -- both for a fresh install and for resuming a session
    -- where the OTA finished before the screen was opened.
    local pending = ez.ota.pending_partition()

    if not state.installing and not pending and state.progress_phase ~= "confirm" then
        content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
            ui.text_widget("Release channel", { color = "ACCENT", font = "ark12" }))
        local me = self
        content[#content + 1] = ui.padding({ 2, 8, 6, 8 },
            ui.dropdown(CHANNELS, {
                value = state.channel,
                on_change = function(idx)
                    ez.storage.set_pref("ota_channel", idx)
                    local ch = CHANNELS[idx] or CHANNELS[1]
                    me._state.channel = idx
                    fetch_manifest(me, ch.tag)
                end,
            }))
    end

    if state.loading then
        local ch = CHANNELS[state.channel] or CHANNELS[1]
        content[#content + 1] = ui.padding({ 12, 12, 12, 12 },
            ui.text_widget("Checking " .. ch.tag .. "...",
                { color = "TEXT_MUTED", font = "ark12" }))
    elseif state.error then
        content[#content + 1] = ui.padding({ 12, 12, 12, 12 },
            ui.text_widget(state.error,
                { wrap = true, color = "ACCENT", font = "ark12" }))
    else
        for _, n in ipairs(status_section(state)) do
            content[#content + 1] = n
        end
        if not is_busy(state) and state.progress_phase ~= "confirm" then
            for _, n in ipairs(summary_section(state)) do
                content[#content + 1] = n
            end
        end
        if state.progress_phase == "confirm" then
            for _, n in ipairs(confirm_section(self, state)) do
                content[#content + 1] = n
            end
        else
            for _, n in ipairs(progress_section(state)) do
                content[#content + 1] = n
            end
        end

        if state.remote_versions and #state.remote_versions > 0
                and not is_busy(state) then
            content[#content + 1] = ui.padding({ 4, 8, 4, 8 },
                ui.button("What's changed", {
                    on_press = function()
                        local cur_sha = current_sha()
                        local WN = { title = "What's Changed", granular_scroll = true }
                        function WN:build(s)
                            local items = whats_new.build_version_list(
                                state.remote_versions, cur_sha)
                            return ui.vbox({ gap = 0, bg = "BG" }, {
                                ui.title_bar("What's Changed", { back = true }),
                                ui.scroll({ grow = 1 },
                                    ui.vbox({ gap = 0 }, items)),
                                ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
                            })
                        end
                        function WN:handle_key(k)
                            if k.special == "BACKSPACE" or k.special == "ESCAPE" then
                                return "pop"
                            end
                        end
                        screen_mod.push(screen_mod.create(WN, {}))
                    end,
                }))
        end

        if state.manifest and not state.installing and not pending
                and state.progress_phase ~= "confirm" then
            local downgrade  = is_downgrade(state)
            local btn_label  = downgrade and "Install (downgrade)"
                                          or "Install update"
            local me = self
            content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
                ui.button(btn_label, {
                    on_press = function()
                        if downgrade then
                            dialog.confirm({
                                title    = "Downgrade firmware?",
                                message  = "This manifest is older " ..
                                    "than the running build. Install " ..
                                    "anyway?",
                                ok_label     = "Downgrade",
                                cancel_label = "Cancel",
                            }, function() install(me, true) end)
                        else
                            install(me)
                        end
                    end,
                }))
        end

        if pending then
            content[#content + 1] = ui.padding({ 4, 8, 8, 8 },
                ui.button("Reboot now", {
                    on_press = function() ez.system.restart() end,
                }))
        end
    end

    if not is_busy(state) then
        local me = self
        content[#content + 1] = ui.padding({ 8, 8, 8, 8 },
            ui.toggle("Check in background", update_check.enabled(), {
                on_change = function(v)
                    update_check.set_enabled(v)
                    me:set_state({})
                end,
            }))
    end

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Firmware Update", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        ui.hint_bar(is_busy(state) and { { "back", "disabled while updating" } }
            or { { "enter", "select" }, { "back", "back" } }),
    })
end

function FirmwareUpdate:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        local st = self._state
        -- The download and flash write cannot be cancelled, so Back is
        -- refused until it ends (issue #443). The progress text says why.
        if is_busy(st) then
            self:set_state({ back_blocked = true })
            return "handled"
        end
        -- Parked at the bootloader / partition prompt: leaving means
        -- "cancel", which frees the PSRAM copy and leaves update mode.
        if st.progress_phase == "confirm" then
            confirm_system(self, "cancel")
        end
        return "pop"
    end
    return nil
end

return FirmwareUpdate
