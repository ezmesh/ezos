-- ezui: Declarative UI framework for ezOS
-- Entry point that loads all modules and exports the public API.

local async   = require("ezui.async")
local theme   = require("ezui.theme")
local text    = require("ezui.text")
local node    = require("ezui.node")
local layout  = require("ezui.layout")
local widgets = require("ezui.widgets")
local focus   = require("ezui.focus")
local screen  = require("ezui.screen")

local ui = {}

-- Re-export modules
ui.async   = async
ui.theme   = theme
ui.text    = text
ui.node    = node
ui.focus   = focus
ui.screen  = screen

-- Re-export layout constructors
ui.vbox    = layout.vbox
ui.hbox    = layout.hbox
ui.zstack  = layout.zstack
ui.padding = layout.padding
ui.scroll  = layout.scroll
ui.spacer  = layout.spacer
ui.divider = layout.divider

-- Re-export widget constructors
ui.text_widget = widgets.text  -- "text" is also a layout concept, use explicit name
ui.button      = widgets.button
ui.toggle      = widgets.toggle
ui.text_input  = widgets.text_input
ui.dropdown    = widgets.dropdown
ui.list_item   = widgets.list_item
ui.info_row    = widgets.info_row
ui.progress    = widgets.progress
ui.status_bar  = widgets.status_bar
ui.title_bar   = widgets.title_bar
ui.spinner     = widgets.spinner
ui.slider      = widgets.slider
ui.rich_text   = widgets.rich_text
ui.section_label = widgets.section_label
ui.paragraph   = widgets.paragraph
ui.tabs        = widgets.tabs
ui.counter     = widgets.counter
ui.badge       = widgets.badge
ui.empty_state = widgets.empty_state
ui.section     = widgets.section
ui.setting_row = widgets.setting_row
ui.setting_help = widgets.setting_help
ui.setting_status = widgets.setting_status
ui.hint_bar    = widgets.hint_bar

-- Markdown renderer (exposes ui.markdown). Loaded lazily so screens that
-- don't use it don't pay the parser's load cost.
local _markdown
--- Markdown.
--- @function markdown(source, opts)
function ui.markdown(source, opts)
    if not _markdown then _markdown = require("ezui.markdown") end
    return _markdown.render(source, opts)
end

-- Screen management
ui.push    = screen.push
ui.pop     = screen.pop
ui.replace = screen.replace

--- Create a screen instance from a screen definition + initial state
--- @function create_screen(def, state)
function ui.create_screen(def, state)
    return screen.create(def, state)
end

--- Push an embedded screen synchronously through require(), so the
--- module is compiled once per boot and cached. push_screen() instead
--- recompiles the file and runs two full GCs on every open, which made
--- the main menu take ~100-150 ms to appear and swallow keys meanwhile.
--- Only for screens whose module keeps no per-open state at file level.
--- `path` uses the push_screen form ("$screens/menu.lua").
--- @function push_cached(path)
function ui.push_cached(path)
    local mod_name = path:match("^%$(screens/.+)%.lua$")
    if not mod_name then return ui.push_screen(path) end
    mod_name = mod_name:gsub("/", ".")
    local ok, def = pcall(require, mod_name)
    if not ok or type(def) ~= "table" or def.new then
        return ui.push_screen(path)
    end
    local inst = screen.create(def, def.initial_state and def.initial_state() or {})
    inst._src_path = path
    screen.push(inst)
end

--- Convenience: load a screen module, create an instance, and push it.
--- Uses async.task so the status-bar spinner reflects LittleFS reads
--- on cold-loaded screen definitions.
--- @function push_screen(path, ...)
function ui.push_screen(path, ...)
    local args = { ... }
    async.task(function()
        local ok, def = pcall(load_module, path)
        if not ok then
            ez.log("[ezui] Load error: " .. tostring(def))
            return
        end
        local inst
        if def.new then
            inst = def.new(def, table.unpack(args))
        else
            -- Respect the screen's own initial_state() so flags like
            -- `loading = true` or a saved last-view are honoured from
            -- the very first build(), not only after a set_state cycle.
            local init = def.initial_state and def.initial_state() or {}
            inst = screen.create(def, init)
        end
        -- Remembered so services.ui_restore can reload it by path.
        inst._src_path = path
        -- Restore re-creates screens with screen.create(def, state), which
        -- can't replay a def.new(...) constructor with extra arguments.
        if def.new or #args > 0 then inst._args_enc = false end
        screen.push(inst)
    end)
end

-- ---------------------------------------------------------------------------
-- Main loop
-- ---------------------------------------------------------------------------

local running = false
-- Resolved once at ui.start() instead of a require() on every pass.
local live_location, repeater
local mesh_last = 0
-- Mesh poll cadence: once a second while the mesh has nothing to do, at
-- any idle stage, and every 50 ms while ez.mesh.has_pending() is true (RX
-- waiting, TX queued or on air, rebroadcast scheduled), so ACKs and relays
-- keep their timing. Received packets don't wait for the poll: the radio
-- interrupt ends the loop's wait (loop_pacer::wakeFromIsr) and runs this
-- loop. The idle poll only serves the periodic advert and the node-store
-- save. Polling every 50 ms regardless cost 20 Lua passes a second on a
-- screen that shows nothing new.
local MESH_FAST_MS = 50
local MESH_IDLE_MS = 1000
local mesh_interval = MESH_FAST_MS
local gc_last = 0
local gc_interval = 2000

--- Start.
--- @function start(opts)
function ui.start(opts)
    opts = opts or {}

    -- Apply theme
    if opts.theme then theme.set(opts.theme) end

    running = true
    live_location = require("services.live_location")
    repeater = require("services.repeater")

    -- Set the global main_loop that C++ calls every frame
    _G.main_loop = function()
        if not running then return end

        local now = ez.system.millis()

        live_location.update()

        -- Mesh networking update
        local mesh_on = ez.mesh.is_initialized()
        local pending = mesh_on and ez.mesh.has_pending and ez.mesh.has_pending()
        if pending or now - mesh_last >= mesh_interval then
            if mesh_on then
                repeater.poll(now)
                ez.mesh.update()
            end
            mesh_last = now
        end

        -- Drain any pending coroutines that yielded via
        -- coroutine.yield() since the last frame. Cooperative async
        -- (manual HTTP, multi-step flows that wait_ms()) lives here.
        -- Cheap no-op when nothing is pending.
        if _G.tick_coroutines then _G.tick_coroutines() end

        -- Screen manager update (input + render). Returns how long the
        -- loop may idle before the screen needs another pass.
        local idle_ms = screen.update()

        -- Incremental garbage collection
        if now - gc_last >= gc_interval then
            run_gc("step", nil, 10)
            gc_last = now
        end

        -- Tell C++ loop() how long it may block (issue #308). Pending
        -- cooperative coroutines (wait_ms) are polled each pass, so they
        -- keep the wait short; mesh housekeeping caps it at its interval.
        if _G.has_pending_coroutines and _G.has_pending_coroutines() then
            idle_ms = 0
        end
        if mesh_on and ez.mesh.has_pending and ez.mesh.has_pending() then
            mesh_interval = MESH_FAST_MS
        else
            mesh_interval = MESH_IDLE_MS
        end
        local mesh_wait = mesh_interval - (ez.system.millis() - mesh_last)
        if mesh_wait < 0 then mesh_wait = 0 end
        if (idle_ms or 0) > mesh_wait then idle_ms = mesh_wait end
        return idle_ms or 0
    end

    ez.log("[ezui] Started")
end

--- Stop.
--- @function stop()
function ui.stop()
    running = false
    _G.main_loop = nil
    ez.log("[ezui] Stopped")
end

return ui
