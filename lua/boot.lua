-- ezOS Boot Script
-- Bootstraps the module system, loads the UI framework, and starts the shell.

-- Bootstrap: load core module infrastructure (provides load_module, spawn, run_gc)
local function bootstrap(path)
    local content = async_read(path)
    if not content then error("Failed to read: " .. path) end
    local chunk, err = load(content, "@" .. path)
    if not chunk then error("Parse error in " .. path .. ": " .. tostring(err)) end
    local ok, result = pcall(chunk)
    if not ok then error("Execute error in " .. path .. ": " .. tostring(result)) end
    return result
end

bootstrap("$core/modules.lua")

-- Hot reload: replace a module from a LittleFS file, bypassing embedded scripts.
-- Used by the remote tool during development to push changes without reflashing.
function _G.hot_reload(mod_name)
    local path = "/fs/" .. mod_name:gsub("%.", "/") .. ".lua"
    local code = ez.storage.read_file(path)
    if not code then
        return false, "file not found: " .. path
    end

    local fn, err = load(code, "@" .. path)
    if not fn then
        return false, "compile error: " .. tostring(err)
    end

    local ok, result = pcall(fn)
    if not ok then
        return false, "runtime error: " .. tostring(result)
    end

    -- Overwrite the cached module so future require() calls use this version
    package.loaded[mod_name] = result
    ez.log("[HotReload] " .. mod_name)

    -- If the reloaded module is the active screen's definition, swap it in
    local screen_ok, screen = pcall(require, "ezui.screen")
    if screen_ok and screen.peek() then
        local inst = screen.peek()
        if type(result) == "table" and result.build then
            -- Update the screen definition and rebind methods
            inst._def = result
            for k, v in pairs(result) do
                if type(v) == "function" and k ~= "new" and k ~= "build" then
                    inst[k] = v
                end
            end
        end
        inst:_rebuild()
        screen.invalidate()
    end

    return true
end

-- Start one service. A service whose require or init throws is logged and
-- skipped so the rest of boot (and the UI) still comes up; a single broken
-- service must never leave the device on the boot splash. Returns the
-- module, or nil when it failed.
local function start_service(name, fn)
    local ok, mod = pcall(require, name)
    if not ok then
        ez.log("[Boot] " .. name .. " load failed: " .. tostring(mod))
        _G._BOOT_SVC_ERRORS = _G._BOOT_SVC_ERRORS or {}
        _G._BOOT_SVC_ERRORS[name] = tostring(mod)
        return nil
    end
    local ok2, err = pcall(fn, mod)
    if not ok2 then
        ez.log("[Boot] " .. name .. " init failed: " .. tostring(err))
        _G._BOOT_SVC_ERRORS = _G._BOOT_SVC_ERRORS or {}
        _G._BOOT_SVC_ERRORS[name] = tostring(err)
    end
    return mod
end

-- The boot sequence runs inside a coroutine so load_module can yield
local function boot_sequence()
    ez.log("[Boot] Starting ezOS v2")

    -- Session lockscreen (issue #119): mark the session locked before
    -- anything else runs, so an error later in boot leaves it locked
    -- (input gates and the remote-control protocol check this state)
    -- rather than open. The screen itself is pushed at the end of boot.
    do
        local ok, lock = pcall(require, "services.lockscreen")
        if ok and lock and lock.arm_at_boot then
            local arm_ok, err = pcall(lock.arm_at_boot)
            if not arm_ok then ez.log("[Boot] lockscreen arm failed: " .. tostring(err)) end
        end
    end

    -- Clean up stale hot-reload files from LittleFS
    local function clean_hot_reload(dir)
        if not ez.storage.exists(dir) then return end
        local entries = ez.storage.list_dir(dir) or {}
        for _, e in ipairs(entries) do
            local path = dir .. "/" .. e.name
            if e.is_dir then
                clean_hot_reload(path)
                ez.storage.rmdir(path)
            elseif e.name:match("%.lua$") then
                ez.storage.remove(path)
            end
        end
    end
    clean_hot_reload("/fs/screens")
    clean_hot_reload("/fs/ezui")
    clean_hot_reload("/fs/services")
    clean_hot_reload("/fs/core")

    -- NVS prefs coerce types; normalize anything truthy-shaped to bool
    local function pref_bool(key, default)
        local v = ez.storage.get_pref(key, nil)
        if v == nil then return default end
        if type(v) == "boolean" then return v end
        if type(v) == "number"  then return v ~= 0 end
        if type(v) == "string"  then return v == "1" or v == "true" end
        return default
    end

    -- Apply saved keyboard/trackball prefs (defaults match prior behavior)
    ez.keyboard.set_repeat_enabled(pref_bool("kb_rep_enable", false))
    ez.keyboard.set_repeat_delay(tonumber(ez.storage.get_pref("kb_rep_delay", 400)) or 400)
    ez.keyboard.set_repeat_rate(tonumber(ez.storage.get_pref("kb_rep_rate", 50)) or 50)
    -- Trackball: interrupt mode unless the user turned it off. This must
    -- match the "1" default in services/prefs_registry.lua and the
    -- flasher schema; the C++ driver starts in polling mode.
    ez.keyboard.set_trackball_mode(
        pref_bool("kb_tb_intr", true) and "interrupt" or "polling")

    -- Apply saved timezone. Without this the clock runs in UTC, which
    -- makes status-bar readings confusing for users outside GMT.
    local tz = ez.storage.get_pref("tz_posix", nil)
    if tz and tz ~= "" and ez.system.set_timezone then
        ez.system.set_timezone(tz)
    end

    -- Apply saved mesh auto-advert interval (0 = disabled). Set on the
    -- mesh module so the C++ update loop starts the periodic announce
    -- right after radio init, matching what Settings > Radio reflects.
    local adv_ms = tonumber(ez.storage.get_pref("adv_interval_ms", 0)) or 0
    if adv_ms > 0 and ez.mesh and ez.mesh.set_announce_interval then
        ez.mesh.set_announce_interval(adv_ms)
    end

    -- On-air timestamp source for adverts, DMs, channel messages and
    -- REQ tags (Settings > Radio > Mesh time): "clock" (default) or
    -- "counter" for devices whose clock can't be trusted.
    if ez.mesh and ez.mesh.set_time_mode then
        ez.mesh.set_time_mode(ez.storage.get_pref("mesh_time", "clock"))
    end

    -- Apply the saved radio settings: frequency, protocol profile,
    -- bandwidth / SF / CR, path hash size and default flood scope
    -- (services/radio_params.lua; defaults are the Dutch MeshCore set).
    local rp_ok, radio_params = pcall(require, "services.radio_params")
    if rp_ok then radio_params.apply() end

    -- Apply the saved TX throttle interval (queue send spacing). The
    -- driver default is 200 ms; the Settings UI and onboarding offer
    -- 200 / 400 / 800 ms. A missing pref just leaves the driver default
    -- in place. Older firmware exposed 50 and 100 ms presets that
    -- caused TX-side collisions with the receiver's FLOOD rebroadcast
    -- of the previous packet -- migrate those values up so users on
    -- upgrade aren't stuck at a setting we no longer offer.
    local tx_throttle = tonumber(ez.storage.get_pref("tx_throttle_ms", 0)) or 0
    if tx_throttle > 0 and tx_throttle < 200 then
        tx_throttle = 200
        ez.storage.set_pref("tx_throttle_ms", tx_throttle)
    end
    if tx_throttle > 0 and ez.mesh and ez.mesh.set_tx_throttle then
        ez.mesh.set_tx_throttle(tx_throttle)
    end

    -- Hardware-defect fallbacks and input accessibility (touch off,
    -- trackball off, key remapping, sticky modifiers). Applied before
    -- the touch bridge subscribes and before any screen is pushed, so a
    -- device pre-seeded by the flasher never acts on a ghost touch or a
    -- noisy trackball, onboarding and the passphrase screen included.
    local acc_ok, acc = pcall(require, "services.accessibility")
    if acc_ok then
        local ok, err = pcall(acc.apply)
        if not ok then ez.log("[Boot] accessibility apply failed: " .. tostring(err)) end
    else
        ez.log("[Boot] accessibility load failed: " .. tostring(acc))
    end

    local ui = require("ezui")

    -- Touch -> widget bridge. Subscribes to the touch/down/move/up
    -- bus topics and turns single-finger taps into activations on
    -- whichever focusable list_item / button the user pressed, plus
    -- one-finger drag-to-scroll inside scroll containers. Loaded once
    -- at boot so it covers every screen automatically; no-ops if the
    -- GT911 didn't come up.
    local touch_input_ok, touch_input = pcall(require, "ezui.touch_input")
    if touch_input_ok then touch_input.init() end

    ez.log("[Boot] Framework loaded")

    -- Start background services
    --
    -- Log persistence runs first so every subsequent service.init()
    -- call has its log lines tee'd to flash. The init also writes a
    -- session-header line including the reset reason, which is the
    -- only post-mortem signal we have when the device crashes (the
    -- ring buffer is gone after a hard reset, but esp_reset_reason()
    -- survives).
    start_service("services.log_persist", function(m) m.init() end)

    if ez.bench and ez.bench.mark then ez.bench.mark("svc_log_persist") end

    -- Version migrations run before every other service (issue #471):
    -- they may rename prefs or rewrite files that contacts, channels, DMs
    -- and the rest read during init. Only log_persist is up, so failures
    -- are logged to flash; the notification is posted once the
    -- notifications service exists (below).
    local mig_ok, mig_result = pcall(function()
        return require("services.migrations").run()
    end)
    if not mig_ok then
        ez.log("[Boot] migrations crashed: " .. tostring(mig_result))
        mig_result = { failed = { version = "?", error = tostring(mig_result) } }
    end

    start_service("services.contacts", function(m) m.init() end)
    if ez.bench and ez.bench.mark then ez.bench.mark("svc_contacts") end

    start_service("services.channels", function(m) m.init() end)

    start_service("services.direct_messages", function(m) m.init() end)
    if ez.bench and ez.bench.mark then ez.bench.mark("svc_dm") end

    -- Sharing: encode/decode for ezme.sh share URLs that ride inside
    -- DM bubbles (contact pubkeys, channel-invite tokens). Must come
    -- after dm_svc because the receive-side action card reuses the
    -- DM ECDH cache to decrypt invite tokens; nonce-replay state is
    -- loaded here from NVS.
    start_service("services.sharing", function(m) m.init() end)
    if ez.bench and ez.bench.mark then ez.bench.mark("svc_sharing") end

    -- Reminders: 30-second sweep that fires "in 10 min" / "starting
    -- now" notifications for cal/v1 share cards the user accepted.
    -- Persisted to NVS so they survive a reboot. See
    -- services/reminders.lua for the storage shape.
    start_service("services.reminders", function(m) m.init() end)

    -- MeshCore REQ / RESPONSE transport for ezOS peer data, and the
    -- capability handshake on top of it. Both borrow the DM crypto, so
    -- they start after direct_messages.
    start_service("services.mesh_req", function(m) m.init() end)
    start_service("services.peer_caps", function(m) m.init() end)

    -- Custom packets: P2P extension layer on MeshCore REQ (still
    -- accepts RAW_CUSTOM from older ezOS firmware).
    -- register_demos() installs PING / PONG / GPS\0 handlers; remove
    -- that call to strip the demo subtypes in a production build.
    start_service("services.custom_packets", function(m) m.init(); m.register_demos() end)

    -- Chat reactions: tiny-emoji ACKs that ride inside a normal DM
    -- TXT_MSG as a sharing-service `https://ezme.sh/#rxn/v1` URL.
    -- direct_messages intercepts inbound reaction URLs before they
    -- bubble, so reactions inherit flood routing + MeshCore retries
    -- without cluttering the conversation as visible messages.
    start_service("services.reactions", function(m) m.init() end)

    -- File transfer rides on custom_packets+ACK. Registers its "FILE"
    -- subtype and listens for delivered/undelivered events so the
    -- sender pipeline advances chunk by chunk.
    start_service("services.file_transfer", function(m) m.init() end)

    start_service("services.ui_sounds", function(m) m.init() end)
    if ez.bench and ez.bench.mark then ez.bench.mark("svc_files_sounds") end

    -- Notifications service + integrations. The service is just an
    -- in-memory queue; the toast overlay in ezui.screen subscribes to
    -- "notifications/changed" and shows the latest one for a few
    -- seconds. Hooking events here means they announce themselves
    -- wherever the user happens to be.
    local notifications = require("services.notifications")
    if type(mig_result) == "table" and mig_result.failed then
        notifications.post({
            title  = "Update step failed",
            body   = "Migration " .. tostring(mig_result.failed.version)
                .. " failed; it will retry next boot. See the log.",
            source = "system",
        })
    end
    start_service("services.clock", function(m) m.init() end)
    start_service("services.sos", function(m) m.init() end)
    if ez.bench and ez.bench.mark then ez.bench.mark("svc_notifications") end

    -- ---- OTA ----
    ez.bus.subscribe("ota/progress", function(_topic, data)
        if type(data) ~= "table" then return end
        if data.phase == "end" and not data.error then
            notifications.dismiss_source("ota")
            notifications.post({
                title  = "Firmware ready",
                body   = "Reboot to apply the new firmware.",
                source = "ota",
                sticky = true,
                action = {
                    label    = "Reboot",
                    on_press = function() ez.system.restart() end,
                },
            })
        elseif data.phase == "error" then
            notifications.post({
                title  = "OTA failed",
                body   = data.error or "unknown error",
                source = "ota",
            })
        end
    end)

    -- ---- Direct messages ----
    -- Skip the toast when the user is already in the conversation
    -- with that contact -- the screen itself shows the new bubble.
    ez.bus.subscribe("dm/message", function(_topic, msg)
        if type(msg) ~= "table" or msg.is_self then return end
        -- Protocol-carrier DMs (signal-test pingpong) decrypt
        -- successfully but aren't messages the user wrote, so they
        -- must not raise a notification toast.
        if require("services.sharing").is_protocol_message(msg) then return end
        local key  = msg.sender_key
        local name = msg.sender_name or "Unknown"
        local body = msg.text and msg.text:sub(1, 80) or nil
        notifications.post_unless_focused({
            title  = name,
            body   = body,
            source = "dm",
            sound  = "dm",
            action = {
                label    = "Open",
                on_press = function()
                    local screen   = require("ezui.screen")
                    local DMConv   = require("screens.chat.dm_conversation")
                    screen.push(screen.create(DMConv, { contact_key = key }))
                end,
            },
        }, function(inst)
            -- Suppress when the active screen is the DM conversation
            -- with this very contact.
            return inst._state and inst._state.contact_key == key
        end)
    end)
    -- Chat reactions: surface inbound reactions as a separate toast
    -- source (`rxn`) so muting reactions doesn't have to mute DM
    -- traffic. Suppress when the conversation is already on top -- the
    -- chat bubble updates itself via its own subscriber and a toast on
    -- the same screen would just clutter.
    ez.bus.subscribe("chat/reaction", function(_topic, info)
        if type(info) ~= "table" or info.is_self then return end
        local emoji = info.emoji_index
            and require("services.reactions").EMOJI_PALETTE[info.emoji_index]
            or "?"
        local who = info.sender_name
            or (info.sender_pub and info.sender_pub:sub(1, 8)) or "someone"
        notifications.post_unless_focused({
            title  = "Reaction " .. emoji,
            body   = "From " .. who,
            source = "rxn",
            action = {
                label    = "Open",
                on_press = function()
                    local screen = require("ezui.screen")
                    local DMConv = require("screens.chat.dm_conversation")
                    screen.push(screen.create(DMConv,
                        { contact_key = info.target_pub }))
                end,
            },
        }, function(inst)
            return inst._state and inst._state.contact_key == info.target_pub
        end)
    end)

    ez.bus.subscribe("dm/status", function(_topic, data)
        if type(data) ~= "table" then return end
        if data.status ~= "unconfirmed" then return end
        notifications.post({
            title  = "DM not delivered",
            body   = "No ACK received -- recipient may be offline.",
            source = "dm",
        })
    end)

    -- ---- File transfer ----
    local function open_transfer_screen()
        local screen = require("ezui.screen")
        local FT     = require("screens.tools.file_transfer")
        screen.push(screen.create(FT, {}))
    end
    ez.bus.subscribe("file/offer", function(_topic, data)
        if type(data) ~= "table" then return end
        local who = data.sender_name or (data.sender_pub
                       and data.sender_pub:sub(1, 8)) or "someone"
        notifications.post({
            title  = "File offered",
            body   = string.format("%s -- %s", data.name or "?", who),
            source = "file",
            action = { label = "Open", on_press = open_transfer_screen },
        })
    end)
    ez.bus.subscribe("file/done", function(_topic, data)
        -- Only RX completions are user-facing -- the sender already
        -- saw their progress bar fill.
        if type(data) ~= "table" or data.role ~= "rx" then return end
        local name = data.path and data.path:match("([^/]+)$") or "file"
        notifications.post({
            title  = "Received " .. name,
            body   = data.bytes and (data.bytes .. " bytes") or nil,
            source = "file",
            action = { label = "Open", on_press = open_transfer_screen },
        })
    end)
    ez.bus.subscribe("file/error", function(_topic, data)
        if type(data) ~= "table" or data.role ~= "rx" then return end
        notifications.post({
            title  = "File transfer failed",
            body   = data.error or data.reason,
            source = "file",
        })
    end)

    -- ---- GPS shares over custom packets ----
    -- The binary GPS\0 custom-packet path (services/custom_packets)
    -- fires custom/gps_fix when a peer pushes us their location. The
    -- chat-bubble share-card flow covers the URL-shaped variant; this
    -- handler surfaces the binary one as a toast so the user still
    -- knows. Mute via `notify_gps` pref ("0" = silent).
    ez.bus.subscribe("custom/gps_fix", function(_topic, data)
        if type(data) ~= "table" then return end
        local who  = data.name or (data.sender_pub
                        and data.sender_pub:sub(1, 8)) or "peer"
        local body = string.format("%.4f, %.4f", data.lat or 0, data.lon or 0)
        notifications.post({
            title  = "Location from " .. who,
            body   = body,
            source = "gps",
        })
    end)

    -- ---- Battery + SD polling ----
    -- One periodic timer covers both: cheap polls (one ADC + one
    -- bool), and there's no driver-side bus event for either today.
    -- 30 s is fast enough that an SD swap or a steep battery drop
    -- surfaces well before the user notices a missing map tile.
    local battery_state = { last_threshold = nil }   -- last crossed threshold int
    local sd_state      = { present = nil }          -- nil until the first poll
    local function check_battery()
        if not (ez.system and ez.system.get_battery_percent) then return end
        local pct = ez.system.get_battery_percent()
        if not pct or pct < 0 then return end
        local charging = ez.system.is_charging and ez.system.is_charging() or false
        -- Climbing back up (or plugged in) clears the latch so a
        -- subsequent dip will warn again.
        if charging or pct > 25 then
            battery_state.last_threshold = nil
            return
        end
        -- Check most-severe (lowest %) first. A new toast only
        -- fires when crossing into a *more-severe* threshold than
        -- the one currently latched -- ratcheting downward, never
        -- back up. Without that gate, partial recovery from 4% to
        -- 7% (still below 25, still discharging) would replace the
        -- sticky 5% warning with a non-sticky 10% one. Iteration
        -- always stops at the first matching threshold so we
        -- don't fall through to a less-severe row.
        local thresholds = { 5, 10, 20 }
        for _, t in ipairs(thresholds) do
            if pct <= t then
                local last = battery_state.last_threshold
                if last == nil or last > t then
                    battery_state.last_threshold = t
                    notifications.dismiss_source("battery")
                    notifications.post({
                        title  = "Battery low",
                        body   = string.format("%d%% remaining", pct),
                        source = "battery",
                        sticky = (t <= 5),
                    })
                end
                return
            end
        end
    end
    local function check_sd()
        if not (ez.storage and ez.storage.is_sd_available) then return end
        local now = ez.storage.is_sd_available()
        if sd_state.present == nil then
            sd_state.present = now
            return                          -- seed only; no notification
        end
        if now == sd_state.present then return end
        sd_state.present = now
        -- History stores merge into / extend onto the card on this.
        ez.bus.post("storage/sd_changed", { present = now })
        if now then
            notifications.post({
                title  = "SD card connected",
                source = "sd",
            })
        else
            notifications.post({
                title  = "SD card removed",
                body   = "Maps and large transfers will be unavailable.",
                source = "sd",
            })
        end
    end
    local POLL_MS = 30000
    local function poll_tick()
        check_battery()
        check_sd()
        -- Aligned to the whole-second timer grid: shares its wake from
        -- light sleep with the other slow timers.
        ez.system.set_timer(POLL_MS, poll_tick, true)
    end
    -- First poll at +5 s so the value isn't read mid-init while the
    -- ADC is still settling, then every POLL_MS thereafter.
    ez.system.set_timer(5000, poll_tick)

    -- ---- Reset reason ----
    -- Surface a panic / brownout from the previous boot once. The
    -- log_persist init wrote the reset reason to flash; here we just
    -- raise a sticky toast that takes the user to the on-device log
    -- so they can see what happened. Action loads the screen lazily
    -- to avoid pulling it into memory at boot.
    if ez.system.get_reset_reason then
        local reason = ez.system.get_reset_reason()
        if reason == "panic" or reason == "brownout" then
            notifications.post({
                title  = (reason == "panic") and "Recovered from crash"
                                              or "Recovered from brownout",
                body   = "Tap to view the log.",
                source = "system",
                sticky = true,
                action = {
                    label    = "Logs",
                    on_press = function()
                        local screen = require("ezui.screen")
                        local Logs   = require("screens.tools.logs")
                        screen.push(screen.create(Logs, {}))
                    end,
                },
            })
        end
    end

    -- ---- Channel messages ----
    -- Honour the per-channel notify mode (none / mentions / all).
    -- A message mentions the user when it carries `@[<node name>]`
    -- (MeshCore mention format, util.mentions -- the same parser the
    -- chat bubbles use to highlight the user's own name) or matches a
    -- trigger word from Settings -> Notifications.
    local channels_svc = require("services.channels")
    local mentions = require("util.mentions")
    ez.bus.subscribe("channel/message", function(_topic, msg)
        if type(msg) ~= "table" or msg.is_self or msg.is_repeat or msg.blocked then return end
        local name = msg.channel
        if not name then return end
        local mode = channels_svc.get_notify_mode(name)
        if mode == "none" then return end
        local my = ez.mesh and ez.mesh.get_node_name and ez.mesh.get_node_name()
        local is_mention = mentions.mentions_name(msg.text, my)
        if not is_mention and msg.text then
            -- Trigger-word list from Settings -> Notifications.
            is_mention = notifications.matches_trigger_words(msg.text)
        end
        if mode == "mentions" and not is_mention then return end
        notifications.post_unless_focused({
            title  = name,
            body   = string.format("%s: %s",
                                   msg.sender_name or "?",
                                   (msg.text or ""):sub(1, 80)),
            source = "channel",
            sound  = is_mention and "mention" or "channel",
            -- Pass the mention hint through to the DND evaluator so a
            -- user with "Allow channel mentions during quiet hours"
            -- on still hears the ping.
            dnd_mention = is_mention,
            action = {
                label    = "Open",
                on_press = function()
                    local screen = require("ezui.screen")
                    local Chat   = require("screens.chat.channel_chat")
                    screen.push(screen.create(Chat, { channel = name }))
                end,
            },
        }, function(inst)
            -- Suppress only when the channel-chat screen for this
            -- exact channel is on top. Gate on the screen *type*,
            -- not just `_state.channel`, because the channel
            -- settings sheet also carries the channel name in its
            -- state and would otherwise eat notifications.
            local Chat = require("screens.chat.channel_chat")
            return inst._def == Chat
                   and inst._state
                   and inst._state.channel == name
        end)
    end)

    -- Apps registry: file-type → handler for the file manager. Built-in
    -- handlers register themselves here; screens opened from the registry
    -- are loaded lazily on first `open()` so unused apps don't pull their
    -- screen module into memory at boot.
    local apps = require("services.apps")
    apps.register({
        id = "reader", label = "Reader", exts = { "txt", "md" },
        open = function(path) require("screens.tools.reader").open(path) end,
    })
    apps.register({
        id = "wiki", label = "Wiki", exts = { "ezwiki" },
        open = function(path) require("screens.tools.wiki").open_path(path) end,
    })
    apps.register({
        id    = "text_editor",
        label = "Text Editor",
        exts  = { "md", "txt", "log", "csv", "lua", "json", "ini", "conf" },
        open  = function(path)
            local ed = require("screens.apps.editor")
            ed.open(path)
        end,
    })

    -- Installed packages (.ezpkg, issue #206): register the pkg.*
    -- require searcher and repair any install interrupted mid-swap.
    -- Opening an .ezpkg in the file manager goes to the same install
    -- confirmation as Settings -> Apps.
    local pk_ok, pk_err = pcall(function() require("services.packages").init() end)
    if not pk_ok then ez.log("[boot] packages init failed: " .. tostring(pk_err)) end
    apps.register({
        id    = "pkg_install",
        label = "Install package",
        exts  = { "ezpkg" },
        open  = function(path)
            require("screens.settings.apps").confirm_install(path)
        end,
    })

    -- Engage raw matrix mode (the only supported keyboard mode). The C3
    -- keyboard controller sometimes refuses the mode-switch command during
    -- the first ~200 ms after cold boot, so we retry with a short sleep
    -- between attempts. If it never accepts, character input stays
    -- unavailable until the C3 is reflashed; the trackball still works.
    _G._BOOT_KB_STATE = { attempts = 0, ok = false }
    for attempt = 1, 8 do
        _G._BOOT_KB_STATE.attempts = attempt
        if ez.keyboard.engage_raw() then
            _G._BOOT_KB_STATE.ok = true
            break
        end
        ez.system.delay(60)
    end
    if not _G._BOOT_KB_STATE.ok then
        ez.log("[boot] Keyboard raw mode unavailable: reflash the keyboard controller")
    end

    -- GPS: power state machine, then the background clock-sync loop
    -- (never / at boot / hourly; does nothing if GPS is disabled).
    -- Power on demand (#327): the receiver sleeps unless something holds it.
    start_service("services.gps", function(m) m.init_power() end)
    start_service("services.gps", function(m) m.start_sync_loop() end)
    start_service("services.gps", function(m) m.start_db_backup() end)
    if ez.bench and ez.bench.mark then ez.bench.mark("svc_gps") end

    -- Reap any track recording session that didn't finalise its file
    -- (power loss / hard reset). The reaper just sets the closed bit so
    -- the track viewer doesn't keep showing "(in progress)" forever.
    -- Cheap operation: it only touches files under /sd/tracks/.
    spawn(function()
        local gps_track = require("services.gps_track")
        gps_track.reap_unfinalised()
    end)

    -- Per-peer RSSI ring buffer (issue #121). Subscribes to
    -- mesh/node_discovered; the map's coverage overlay reads it via
    -- link_quality.get_quality(pub_key_hex). Passive; in-memory only.
    start_service("services.link_quality", function(m) m.init() end)

    -- Power policy: poll battery every 30 s and back off radio / GPS /
    -- NTP / display in two tiers as the battery drains. See
    -- lua/services/power.lua for the truth table. Starts after the
    -- services it gates (gps, ntp, custom_packets) so the predicates
    -- have someone listening from the first evaluation.
    start_service("services.power", function(m) m.start() end)

    -- Moving mode: samples the GPS (only while it is already on) and
    -- tells direct_messages when cached return paths may be stale.
    start_service("services.motion", function(m) m.start() end)

    -- Battery logger (off unless pref bat_log = "1"): one CSV row per
    -- minute to /sd/batlog/ for comparing battery life between builds.
    start_service("services.battery_log", function(m) m.init() end)

    -- Home node client (issue #185): admin channel to a paired Heltec
    -- home node, contact sync, away/back check-ins and mailbox
    -- collection. Idle until a node is paired.
    start_service("services.home_node", function(m) m.init() end)
    -- Relay spam filter (ez.mesh.spam_*): restores /fs/spam.bin and keeps
    -- contacts in the trusted set. Only matters while repeating.
    start_service("services.spam_filter", function(m) m.init() end)
    start_service("services.update_check", function(m) m.init() end)
    start_service("services.wifi_power", function(m) m.init() end)

    -- Remote control over WiFi (issue #320): pairing confirm dialog and
    -- auto-off notifications. The listener itself stays off until the
    -- user turns it on in Settings.
    local rw_ok, remote_wifi = pcall(require, "services.remote_wifi")
    if rw_ok then remote_wifi.init() end

    -- Bluetooth LE link for the MeshCore phone apps (issue #258). Starts
    -- the stack only when pref ble_on is "1"; off costs nothing.
    start_service("services.ble_companion", function(m) m.init() end)
    start_service("services.meshtastic", function(m) m.init() end)

    ez.log("[Boot] Services started")
    if ez.bench and ez.bench.mark then ez.bench.mark("svc_done") end


    -- Apply saved display settings
    local brightness = ez.storage.get_pref("screen_bright", 200)
    ez.display.set_brightness(brightness)
    -- Keyboard light: off, then lit at the kb_backlight level with the
    -- kb_bl_secs auto-off timer (ezui.screen.kb_light_wake).
    ez.keyboard.set_backlight(0)
    require("ezui.screen").kb_light_wake()

    -- Apply saved audio volume. The settings screen persists this pref
    -- when the slider moves, but the audio driver always boots at 100;
    -- without this restore, every reboot resets the user's choice.
    if ez.audio and ez.audio.set_volume then
        local volume = tonumber(ez.storage.get_pref("audio_volume", 100)) or 100
        ez.audio.set_volume(volume)
    end

    -- Auto-connect to the last successful WiFi network if one was saved
    -- in Settings -> WiFi. Fire-and-forget: the connect call returns
    -- immediately, the radio reassociates in the background. We don't
    -- block boot waiting for it -- a network that's gone shouldn't keep
    -- the user staring at the splash.
    local saved_ssid = ez.storage.get_pref("wifi_ssid", "")
    if saved_ssid and saved_ssid ~= "" and ez.wifi and ez.wifi.connect then
        local saved_pass = ez.storage.get_pref("wifi_password", "")
        ez.log("[Boot] Auto-connecting WiFi: " .. saved_ssid)
        ez.wifi.connect(saved_ssid, saved_pass)
    end

    -- Kick the SNTP client once WiFi is up. Service polls the link
    -- itself so we don't block boot waiting for an association.
    do
        local ok, ntp_svc = pcall(require, "services.ntp")
        if ok and ntp_svc and ntp_svc.kick_after_wifi then
            ntp_svc.kick_after_wifi()
        end
    end

    -- Restore the Dev OTA push server if the user left it enabled.
    -- WiFi association takes a few seconds after connect(), so poll
    -- every 2s up to 30s; once the link is up we hand off to
    -- dev_server_start which itself loads the persisted bearer token.
    if pref_bool("dev_ota_enabled", false) and ez.ota and ez.ota.dev_server_start then
        local attempts_left = 15
        local function try_start()
            if ez.wifi and ez.wifi.is_connected and ez.wifi.is_connected() then
                ez.ota.dev_server_start()
                ez.log("[Boot] Dev OTA auto-started (persisted toggle)")
                return
            end
            attempts_left = attempts_left - 1
            if attempts_left <= 0 then
                ez.log("[Boot] Dev OTA: WiFi never came up, skipping auto-start")
                return
            end
            ez.system.set_timer(2000, try_start)
        end
        ez.system.set_timer(2000, try_start)
    end

    -- Load and push the desktop home screen
    local Desktop = require("screens.desktop")
    require("services.ota_confirm").set_desktop(Desktop)
    local desktop = ui.create_screen(Desktop, {})
    ui.push(desktop)

    -- First-run gate: if the user hasn't completed onboarding yet,
    -- push the wizard on top of the desktop. The wizard pops itself
    -- after the done step so the user lands directly on the desktop.
    local onboarding = require("screens.onboarding")
    local onboarded = onboarding.is_onboarded()
    if not onboarded then
        ez.log("[Boot] First run — entering onboarding wizard")
        onboarding.start()
    end

    -- UI restore (issue #384): decide now, before anything else is
    -- pushed, whether the last session ended unexpectedly. Never while
    -- onboarding is open. The snapshot is deleted when the answer is no.
    local ui_restore = require("services.ui_restore")
    local restore_snapshot, restore_mode, restore_why = ui_restore.check_boot({ onboarding = not onboarded })
    ez.log("[Boot] UI restore: " .. tostring(restore_mode) .. " (" .. tostring(restore_why) .. ")")
    -- After a power cut the Desktop offers a resume card instead.
    if restore_mode ~= "restore" then restore_snapshot = nil end

    -- Start the framework main loop. Honour the saved theme so the
    -- choice made in the wizard (or Settings → Display) survives a
    -- reboot; default to dark when no pref has been written yet.
    local theme_name = ez.storage.get_pref("theme", "dark")
    if theme_name ~= "dark" and theme_name ~= "light" then theme_name = "dark" end
    ui.start({ theme = theme_name })

    -- With a locked identity the restore waits for the passphrase, so
    -- restored screens never open (or run on_enter) before unlock.
    local identity_locked = ez.identity and ez.identity.is_locked and ez.identity.is_locked()
    if restore_snapshot and not identity_locked then
        -- A failed restore must not stop boot before the locks below.
        local r_ok, r_err = pcall(ui_restore.restore, restore_snapshot)
        if not r_ok then ez.log("[Boot] UI restore failed: " .. tostring(r_err)) end
        restore_snapshot = nil
    end

    -- Identity lock (issue #118): if the device booted with a wrapped
    -- private key, push the unlock screen on top of whatever else is
    -- on the stack. C++ Identity::init() loaded the public key but
    -- left _hasKeypair=false, so any mesh signing path is inert until
    -- ez.identity.unlock_with_passphrase() loads the keys. The unlock
    -- screen swallows all back / cancel keys -- there is no way to
    -- dismiss it from the user side except by entering the right
    -- passphrase.
    if ez.identity and ez.identity.is_locked and ez.identity.is_locked() then
        ez.log("[Boot] Identity locked -- pushing unlock screen")
        local screen_mod  = require("ezui.screen")
        local Passphrase  = require("screens.onboarding.passphrase")
        local def_state = Passphrase.initial_state({
            mode = "unlock",
            on_done = function()
                -- After unlock, the mesh layer regains signing
                -- capability via the C++ Identity::unlock() call. No
                -- service re-init is required: the running services
                -- were already polling / subscribing and start
                -- working as keys appear in RAM. We pop the unlock
                -- screen so the desktop / onboarding wizard shows.
                screen_mod.pop()
                ez.log("[Boot] Identity unlocked")
                -- Restore only onto a bare Desktop: if something
                -- (the session lockscreen) sits above it, leave it be.
                if restore_snapshot and screen_mod.depth() == 1 then
                    local snap = restore_snapshot
                    restore_snapshot = nil
                    spawn(function() ui_restore.restore(snap) end)
                else
                    restore_snapshot = nil
                end
                -- Kick a fresh ADVERT so the mesh re-announces us.
                if ez.mesh and ez.mesh.send_announce then
                    ez.mesh.send_announce()
                end
            end,
            -- No on_cancel: this screen is the only path forward.
        })
        screen_mod.push(screen_mod.create(Passphrase, def_state))
    end

    -- Session lockscreen (issue #119). Two-way wiring: a bus topic
    -- pushes the lockscreen screen when something locks the session,
    -- and the boot-time arm runs immediately if a mode is configured.
    do
        local lock_ok, lock = pcall(require, "services.lockscreen")
        if lock_ok and lock then
            local screen_mod = require("ezui.screen")
            ez.bus.subscribe("lockscreen/locked", function()
                local def = require("screens.tools.lockscreen")
                local top = screen_mod.peek()
                if top and top._def == def then return end
                local init = def.initial_state and def.initial_state() or {}
                screen_mod.push(screen_mod.create(def, init))
            end)
            -- arm_at_boot() already marked the session locked at the
            -- start of boot; push the screen for it now that the UI runs.
            if lock.is_locked() then
                local def = require("screens.tools.lockscreen")
                local init = def.initial_state and def.initial_state() or {}
                screen_mod.push(screen_mod.create(def, init))
            elseif lock.is_armed() then
                lock.lock()  -- emits lockscreen/locked
            end
        end
    end

    -- After a fresh OTA the new image boots in the "pending verify"
    -- state and the bootloader rolls back if it resets before
    -- mark_valid(). services.ota_confirm marks it once services are up
    -- (here) and the Desktop has flushed a frame (screen.lua).
    require("services.ota_confirm").services_ready()

    ez.log("[Boot] Boot complete")
    if ez.bench and ez.bench.mark then ez.bench.mark("boot_complete") end
end

-- Run boot in a coroutine — async_read needs coroutine context for filesystem I/O
local co = coroutine.create(boot_sequence)
local ok, err = coroutine.resume(co)
if not ok then
    _G._BOOT_ERROR = tostring(err)
    ez.log("[Boot] FATAL: " .. _G._BOOT_ERROR)
elseif coroutine.status(co) == "suspended" then
    _G._BOOT_ERROR = "boot coroutine suspended (stuck on yield)"
    ez.log("[Boot] WARNING: " .. _G._BOOT_ERROR)
end
