-- services/power: battery-aware radio + display duty cycle.
--
-- Three tiers based on battery percentage with hysteresis:
--
--   normal   -- default; everything runs at full cadence.
--   frugal   -- enter at <= 30 %, leave at >= 35 %.
--              ADVERT period halved, hourly GPS sync skipped, NTP
--              poll interval stretched, screensaver dim faster.
--   survival -- enter at <= 10 %, leave at >= 15 %.
--              ADVERT period quartered, GPS/NTP suppressed, non-DM
--              custom packets suppressed, display brightness clamped
--              to <= 30 %, radio TX power dropped one notch.
--
-- Two prefs gate the policy from settings:
--   pwr_always_norm  "0"/"1"  Pin to normal regardless of battery.
--   pwr_force_surv   "0"/"1"  Pin to survival regardless of battery.
--
-- The two prefs cannot both be on; the setter clears the other.
--
-- On a transition, the service:
--   * applies the new policy to mesh / radio / display knobs,
--   * posts a one-shot notification (source = "power"),
--   * emits the bus event "power/mode_changed" with the new mode.
--
-- Consumers that need to react in their own loops (gps, ntp,
-- custom_packets) read `power.gps_allowed()` / `power.ntp_allowed()`
-- / `power.allow_non_dm()` rather than subscribing to the event --
-- they already poll their own state; an extra subscription would
-- duplicate the gate.
--
-- The status bar reads `power.short_indicator()` to render a small
-- "lp" / "LP" badge so the user sees the active tier without having
-- to open Settings.

local power = {}

-- Tier definitions. `enter` is "<= this and the next-tier exit didn't
-- already fire"; `exit` is the hysteresis floor when leaving the tier.
local TIERS = {
    survival = { enter = 10, exit = 15 },
    frugal   = { enter = 30, exit = 35 },
}

local NORMAL_TX_POWER_DBM  = 22           -- max
local FRUGAL_TX_POWER_DBM  = 22           -- unchanged in frugal
local SURVIVAL_TX_POWER_DBM = 17          -- one notch down from max
local SURVIVAL_BRIGHT_CAP  = 80           -- 80/255 ~ 30 %

local POLL_MS = 30 * 1000

-- Auto power off (issue #375). Pref `pwr_off_pct` holds the level in
-- percent; "0" (default) turns it off. Without a charger:
--   * at level + AUTO_OFF_WARN_MARGIN or less, one "Battery critical"
--     toast (re-armed once the battery climbs back or a charger is in);
--   * AUTO_OFF_POLLS polls in a row (~1 min) at or below the level, so
--     one noisy ADC reading can't switch the device off, push a
--     countdown sheet (AUTO_OFF_COUNTDOWN_S); any key cancels it and
--     snoozes auto power off for AUTO_OFF_SNOOZE_MS. At zero,
--     services.power_off.run() saves state and powers off.
local AUTO_OFF_LEVELS      = { 0, 2, 3, 5 }
local AUTO_OFF_WARN_MARGIN = 2
local AUTO_OFF_POLLS       = 2
local AUTO_OFF_COUNTDOWN_S = 20
local AUTO_OFF_SNOOZE_MS   = 5 * 60 * 1000
local _low_polls    = 0
local _warned       = false
local _countdown    = false
local _snooze_until = nil

local _mode       = "normal"
local _started    = false
local _normal_brightness = nil  -- cached on entry to survival so we can restore

local function pref_bool(key, default)
    if not (ez and ez.storage and ez.storage.get_pref) then return default end
    local v = ez.storage.get_pref(key, default and "1" or "0")
    return v == "1" or v == 1 or v == true
end

local function set_pref_bool(key, v)
    if not (ez and ez.storage and ez.storage.set_pref) then return end
    ez.storage.set_pref(key, v and "1" or "0")
end

local function safe_set_announce(ms)
    if ez and ez.mesh and ez.mesh.set_announce_interval then
        pcall(ez.mesh.set_announce_interval, ms)
    end
end

-- Auto-advert interval for `mode`. The base is the user's Settings > Radio
-- choice (`adv_interval_ms`); unset or 0 means off, because these are
-- FLOOD adverts that every repeater re-broadcasts, so ezOS doesn't spend
-- shared airtime on them unless the user opts in. Frugal and survival
-- stretch the chosen interval 2x / 4x; off stays off in every tier.
local ANNOUNCE_FACTOR = { normal = 1, frugal = 2, survival = 4 }

local function announce_ms_for(mode)
    local raw = ez and ez.storage and ez.storage.get_pref
        and ez.storage.get_pref("adv_interval_ms", "") or ""
    local base = tonumber(raw) or 0
    return math.floor(base * (ANNOUNCE_FACTOR[mode] or 1))
end

local function safe_set_tx_power(dbm)
    if ez and ez.radio and ez.radio.set_tx_power then
        pcall(ez.radio.set_tx_power, dbm)
    end
end

local function user_brightness()
    if not (ez and ez.storage and ez.storage.get_pref) then return 200 end
    local v = ez.storage.get_pref("screen_bright", 200)
    return tonumber(v) or 200
end

-- While the idle ladder has the backlight dimmed or off (stage 1-3, the
-- panel may be asleep), only change the level the next wake restores to:
-- setting it now would light a dark or sleeping panel.
local function safe_set_brightness(level)
    local scr = package.loaded["ezui.screen"]
    if scr and scr.idle_stage and scr.idle_stage ~= 0 then
        scr._normal_brightness = level
        return
    end
    if ez and ez.display and ez.display.set_brightness then
        pcall(ez.display.set_brightness, level)
    end
end

-- Read battery; returns nil when the read is unavailable so the
-- evaluator can treat "unknown" as "stay where we are".
local function read_battery()
    if not (ez and ez.system and ez.system.get_battery_percent) then return nil end
    local pct = ez.system.get_battery_percent()
    if not pct or pct < 0 then return nil end
    return pct
end

local function is_charging()
    if not (ez and ez.system and ez.system.is_charging) then return false end
    return ez.system.is_charging() and true or false
end

-- Decide which tier the device should be in given current battery,
-- charging state, manual prefs, and the current tier (for hysteresis).
local function decide(pct, charging, current)
    if pref_bool("pwr_always_norm", false) then return "normal" end
    if pref_bool("pwr_force_surv",  false) then return "survival" end
    -- Plugged in: act as if the battery is full. Don't snap straight to
    -- normal if we were in survival -- treat the transition like the
    -- normal exit so any one-shot notification path still fires.
    if charging then
        if current == "survival" then return "frugal" end
        return "normal"
    end
    if pct == nil then return current end
    -- Hysteresis: only enter a more-severe tier when we cross the entry
    -- threshold; only leave when we cross the higher exit threshold.
    if current == "survival" then
        if pct >= TIERS.survival.exit then
            -- left survival; pick frugal or normal based on the frugal
            -- entry threshold so we don't immediately re-trip if we
            -- popped just barely above 15 %.
            if pct < TIERS.frugal.exit then return "frugal" end
            return "normal"
        end
        return "survival"
    elseif current == "frugal" then
        if pct <= TIERS.survival.enter then return "survival" end
        if pct >= TIERS.frugal.exit then return "normal" end
        return "frugal"
    else  -- normal
        if pct <= TIERS.survival.enter then return "survival" end
        if pct <= TIERS.frugal.enter   then return "frugal" end
        return "normal"
    end
end

local function safe_ntp_stop()
    local ok, ntp = pcall(require, "services.ntp")
    if ok and ntp and ntp.stop then pcall(ntp.stop) end
end

local function safe_ntp_start()
    local ok, ntp = pcall(require, "services.ntp")
    if ok and ntp and ntp.start_if_enabled then pcall(ntp.start_if_enabled) end
end

-- Apply the side effects of being in `mode`. Called on every
-- transition; idempotent within a tier so re-applying is harmless.
local function apply(mode)
    if mode == "survival" then
        safe_set_announce(announce_ms_for("survival"))
        safe_set_tx_power(SURVIVAL_TX_POWER_DBM)
        safe_ntp_stop()
        local cur = user_brightness()
        if _normal_brightness == nil then _normal_brightness = cur end
        if cur > SURVIVAL_BRIGHT_CAP then
            safe_set_brightness(SURVIVAL_BRIGHT_CAP)
        end
    elseif mode == "frugal" then
        safe_set_announce(announce_ms_for("frugal"))
        safe_set_tx_power(FRUGAL_TX_POWER_DBM)
        safe_ntp_start()      -- in case we just left survival
        if _normal_brightness then
            safe_set_brightness(_normal_brightness)
            _normal_brightness = nil
        end
    else  -- normal
        safe_set_announce(announce_ms_for("normal"))
        safe_set_tx_power(NORMAL_TX_POWER_DBM)
        safe_ntp_start()
        if _normal_brightness then
            safe_set_brightness(_normal_brightness)
            _normal_brightness = nil
        end
    end
end

local function describe(mode)
    if mode == "survival" then
        return "Survival mode",
               "Battery low. Radio, GPS, and NTP backed off; display dimmed."
    elseif mode == "frugal" then
        return "Low power mode",
               "Battery low. ADVERT and NTP cadence reduced; GPS sync paused."
    end
    return nil
end

local function notify_transition(new_mode, charging)
    if new_mode == "normal" then
        -- Don't toast on the way back to normal; the user already
        -- knows they plugged in or charged up.
        return
    end
    if charging then
        -- Charging-induced step-up (e.g. survival -> frugal because
        -- the user plugged in). The "Battery low" framing would be
        -- misleading right after a plug-in, and the next 30 s tick
        -- will step us up to normal anyway.
        return
    end
    local ok, notifications = pcall(require, "services.notifications")
    if not ok or not notifications then return end
    local title, body = describe(new_mode)
    if not title then return end
    notifications.dismiss_source("power")
    notifications.post({
        title  = title,
        body   = body,
        source = "power",
    })
end

local function transition_to(new_mode, charging)
    if new_mode == _mode then return end
    _mode = new_mode
    apply(new_mode)
    notify_transition(new_mode, charging)
    if ez and ez.bus and ez.bus.post then
        ez.bus.post("power/mode_changed", { mode = new_mode })
    end
end

--- Re-evaluate the tier and apply any transition. Safe to call at any
--- time; the consumers (gps/ntp/custom_packets) consult predicates
--- rather than reacting to the event, so a missed evaluation just
--- means a stretched-by-30s policy update, not a stuck mode.
--- @function evaluate()
function power.evaluate()
    local pct = read_battery()
    local chg = is_charging()
    local next_mode = decide(pct, chg, _mode)
    transition_to(next_mode, chg)
    power._check_auto_off(pct, chg)
end

local function now_ms()
    return ez.system.millis and ez.system.millis() or 0
end

local function start_countdown(pct)
    _countdown = true
    local function cancel()
        _countdown = false
        _low_polls = 0
        _snooze_until = now_ms() + AUTO_OFF_SNOOZE_MS
        ez.log("[Power] auto power off cancelled, snoozed 5 min")
    end
    local function fire()
        ez.log("[Power] battery " .. tostring(pct) .. "%, auto power off")
        require("services.power_off").run()
        _countdown = false  -- only reached off-hardware
    end
    local ok_s, screen = pcall(require, "ezui.screen")
    local ok_d, def = pcall(require, "screens.dialog.power_countdown")
    if not (ok_s and ok_d and screen.push and screen.create) then
        fire()
        return
    end
    -- Light the panel so the warning is seen; the countdown is short.
    if screen.notify_input then pcall(screen.notify_input) end
    -- screen.create() takes the state table as-is, so the options go
    -- through initial_state() to become the screen's `left` counter.
    screen.push(screen.create(def, def.initial_state({
        seconds = AUTO_OFF_COUNTDOWN_S, pct = pct,
        on_cancel = cancel, on_fire = fire })))
end

-- Auto power off state machine, fed one reading per poll. Separate from
-- evaluate() so tests can feed it readings directly.
function power._check_auto_off(pct, chg)
    local level = power.auto_off_level()
    if level <= 0 or pct == nil or chg then
        _low_polls, _warned, _snooze_until = 0, false, nil
        return
    end
    if pct > level + AUTO_OFF_WARN_MARGIN + 1 then _warned = false end
    if pct <= level + AUTO_OFF_WARN_MARGIN and not _warned then
        _warned = true
        local ok, notifications = pcall(require, "services.notifications")
        if ok and notifications then
            notifications.dismiss_source("power")
            notifications.post({
                title  = "Battery critical",
                body   = "Charge now. Powers off at " .. level .. "%.",
                source = "power",
            })
        end
    end
    if pct > level then _low_polls = 0; return end
    _low_polls = _low_polls + 1
    if _low_polls < AUTO_OFF_POLLS or _countdown then return end
    if _snooze_until and now_ms() < _snooze_until then return end
    _snooze_until = nil
    start_countdown(pct)
end

--- Auto power off level in percent (pref `pwr_off_pct`); 0 = off.
--- Reads the old on/off pref `pwr_auto_off` as 3 % while the new one is unset.
--- @function auto_off_level()
function power.auto_off_level()
    local get = ez and ez.storage and ez.storage.get_pref
    if not get then return 0 end
    local v = get("pwr_off_pct", "")
    if v == "" or v == nil then
        return pref_bool("pwr_auto_off", false) and 3 or 0
    end
    local n = math.floor(tonumber(v) or 0)
    if n < 0 then n = 0 elseif n > 20 then n = 20 end
    return n
end

--- Levels offered in Settings > Power (0 = off).
--- @function auto_off_levels()
function power.auto_off_levels() return AUTO_OFF_LEVELS end

--- Persist the auto power off level (0 = off).
--- @function set_auto_off_level(pct)
function power.set_auto_off_level(pct)
    pct = math.max(0, math.min(20, math.floor(tonumber(pct) or 0)))
    if ez and ez.storage and ez.storage.set_pref then
        ez.storage.set_pref("pwr_off_pct", tostring(pct))
    end
    _low_polls, _warned, _snooze_until = 0, false, nil
end

--- Whether auto power off is on (level > 0).
--- @function auto_off_on()
function power.auto_off_on() return power.auto_off_level() > 0 end

--- Return normal, frugal or survival.
--- @function current_mode()
function power.current_mode()
    return _mode
end

-- Predicates consumed by other services. Single-place truth table so
-- gps/ntp/custom_packets don't have to know the tier names.

--- Per-fix GPS reads are fine in every tier (the user might be looking
--- at the Map screen at 5 %). Only the periodic *clock sync* is gated.
--- @function gps_sync_allowed()
function power.gps_sync_allowed()
    return _mode == "normal"
end

--- NTP is suppressed in survival; frugal stretches the interval rather
--- than blocking it outright. The reserved policy multiplier is exposed
--- via `ntp_interval_factor()`; current SNTP integration does not consume it.
--- @function ntp_allowed()
function power.ntp_allowed()
    return _mode ~= "survival"
end

--- Return 6 in frugal and 1 otherwise. Reserved multiplier; current SNTP integration only uses ntp_allowed.
--- @function ntp_interval_factor()
function power.ntp_interval_factor()
    if _mode == "frugal" then return 6 end
    return 1
end

--- True when non-essential RAW_CUSTOM packets (signal test, gps share,
--- ping) are allowed in the current tier. DM traffic is NEVER
--- gated by power; people in trouble might be on 4 %.
--- @function allow_non_dm()
function power.allow_non_dm()
    return _mode ~= "survival"
end

--- "" / "lp" / "LP". Status bar renders this verbatim. Tiny on
--- purpose -- the bar is crowded already.
--- @function short_indicator()
function power.short_indicator()
    if     _mode == "frugal"   then return "lp"
    elseif _mode == "survival" then return "LP"
    end
    return ""
end

--- Settings sets these. Mutually exclusive: flipping one on flips the
--- other off so we never end up with both pref bits set and a confusing
--- "which one wins" question.
--- @function set_always_normal(on)
function power.set_always_normal(on)
    set_pref_bool("pwr_always_norm", on and true or false)
    if on then set_pref_bool("pwr_force_surv", false) end
    power.evaluate()
end

--- Persist the survival override, clear always-normal when enabling, then reevaluate policy.
--- @function set_force_survival(on)
function power.set_force_survival(on)
    set_pref_bool("pwr_force_surv", on and true or false)
    if on then set_pref_bool("pwr_always_norm", false) end
    power.evaluate()
end

--- Return whether the always-normal override is enabled.
--- @function always_normal_on()
function power.always_normal_on() return pref_bool("pwr_always_norm", false) end
--- Return whether the force-survival override is enabled.
--- @function force_survival_on()
function power.force_survival_on() return pref_bool("pwr_force_surv",  false) end

--- Whether the CPU drops to 80 MHz while the main loop idles (pref
--- `cpu_idle_low`, default on; issue #309).
--- @function cpu_idle_low_on()
function power.cpu_idle_low_on() return pref_bool("cpu_idle_low", true) end

--- Persist and apply the idle CPU clock setting.
--- @function set_cpu_idle_low(on)
--- @param on true to slow the CPU when idle
function power.set_cpu_idle_low(on)
    set_pref_bool("cpu_idle_low", on and true or false)
    if ez.system.set_cpu_scaling then ez.system.set_cpu_scaling(on and true or false) end
end

--- Whether the chip may light-sleep between tasks while idle (pref
--- `light_sleep`, default on; issue #309). ezui.screen reads the pref
--- itself and opens the sleep window, also with the screen on.
--- @function light_sleep_on()
function power.light_sleep_on() return pref_bool("light_sleep", true) end

--- Store a new user screen brightness (pref `screen_bright`, 10..255)
--- and show it, respecting the tier: in survival the level is kept as
--- the one to restore on leaving survival and the panel stays clamped.
--- Used by services.power_profiles.
--- @function set_user_brightness(level)
--- @param level backlight level 10..255
function power.set_user_brightness(level)
    level = math.max(10, math.min(255, math.floor(tonumber(level) or 200)))
    if ez and ez.storage and ez.storage.set_pref then
        ez.storage.set_pref("screen_bright", level)
    end
    if _mode == "survival" then
        _normal_brightness = level
        safe_set_brightness(math.min(level, SURVIVAL_BRIGHT_CAP))
    else
        safe_set_brightness(level)
    end
end

--- Persist the light-sleep setting; takes effect within a second.
--- @function set_light_sleep(on)
--- @param on true to allow light sleep while idle
function power.set_light_sleep(on)
    set_pref_bool("light_sleep", on and true or false)
end

--- Spawn the polling loop. Idempotent.
--- Re-apply the advert interval for the current tier. Called at start
--- (the tier begins as "normal", so no transition fires to set it); also
--- usable after the user changes the interval in Settings > Radio.
--- @function apply_announce()
function power.apply_announce()
    safe_set_announce(announce_ms_for(_mode or "normal"))
end

--- Apply announcement policy and start one 30-second battery poll; repeated calls are harmless.
--- @function start()
function power.start()
    if _started then return end
    _started = true
    power.apply_announce()
    if ez.system.set_cpu_scaling then
        ez.system.set_cpu_scaling(power.cpu_idle_low_on())
    end

    -- Initial evaluation right away so the very first reading applies
    -- the policy. Subsequent ticks are quick (one ADC + one bool).
    power.evaluate()

    local set_timer = ez and ez.system and ez.system.set_timer
    if not set_timer then return end
    -- Aligned (third argument): the poll shares its wake from light sleep
    -- with the other slow timers.
    local function tick()
        power.evaluate()
        set_timer(POLL_MS, tick, true)
    end
    set_timer(POLL_MS, tick, true)
end


--- @pref pwr_always_norm
--- String 0/1, default 0; pin normal mode.

--- @pref cpu_idle_low
--- String 0/1, default 1; run the CPU at 80 MHz while the main loop idles.

--- @pref light_sleep
--- String 0/1, default 1; light-sleep between deadlines while idle (screen on or off).

--- @pref pwr_off_pct
--- String percent, default 0 (off); power off (rail cut + deep sleep) after ~1 min at or below this level without a charger, after a toast at level + 2 and a 20 s countdown any key cancels.

--- @pref pwr_auto_off
--- Legacy String 0/1; read as pwr_off_pct = 3 while pwr_off_pct is unset.

--- @pref pwr_force_surv
--- String 0/1, default 0; force survival. Mutually exclusive with always-normal.

--- @bus power/mode_changed
--- Battery policy tier changed.
--- @payload {mode="normal"|"frugal"|"survival"}

return power
