-- ezui.load_state: shared pieces for screens that load something
-- asynchronously (a file, a map archive, an answer from another node).
--
-- Every async load must end in one of three visible outcomes: the
-- content, an error, or an empty state. A load that never reports back
-- (missing file, unanswered request, a task that raised) must not leave
-- "Loading..." on screen forever, so screens arm a watchdog when they
-- start the load and render the outcome with the helpers below.
--
--   local ls = require("ezui.load_state")
--   local settle = ls.watchdog(10000, function()
--       inst:set_state({ error = "Timed out" })
--   end)
--   async.task(function()
--       local data = async_read(path)
--       if not settle() then return end   -- watchdog already fired
--       inst:set_state({ data = data })
--   end)

local ui = require("ezui")

local M = {}

M.DEFAULT_TIMEOUT_MS = 10000

--- Arm a one-shot watchdog for an async load.
--- Returns `settle()`: call it when the load finishes. It returns true
--- the first time it is called before the timeout (apply the result),
--- and false once the watchdog has fired or settle ran before (drop the
--- late result). `on_timeout` runs at most once, only if settle() was
--- not called within `timeout_ms`.
--- @param timeout_ms number  milliseconds before on_timeout fires (default 10000)
--- @param on_timeout function  called with no arguments on timeout
--- @return function settle
--- @function watchdog(timeout_ms, on_timeout)
function M.watchdog(timeout_ms, on_timeout)
    local done = false
    local timer_id
    if ez and ez.system and ez.system.set_timer then
        timer_id = ez.system.set_timer(timeout_ms or M.DEFAULT_TIMEOUT_MS, function()
            if done then return end
            done = true
            if on_timeout then on_timeout() end
        end)
    end
    return function()
        if done then return false end
        done = true
        if timer_id and ez.system.cancel_timer then
            pcall(ez.system.cancel_timer, timer_id)
        end
        return true
    end
end

--- One-line "work in progress" row: a spinner plus muted text. Use it
--- instead of an accent-coloured text line, which the theme renders as
--- an upper-case section label.
--- @param text string  short status, e.g. "Asking the node..."
--- @return table node
--- @function status(text)
function M.status(text)
    return ui.padding({ 6, 8, 2, 8 }, ui.hbox({ gap = 6 }, {
        ui.spinner({ size = 12 }),
        ui.text_widget(text or "Loading...", { color = "TEXT_MUTED", font = "ark12" }),
    }))
end

--- Full-body outcome view for a load: "loading", "error" or "empty".
--- `opts` fields: kind, title, body (one line, truncated), icon (pixel
--- icon name), actions (list of { label, on_press, variant }). Loading
--- shows a spinner with the title; error and empty show the shared
--- empty_state tile followed by the action buttons, so the user always
--- has somewhere to go.
--- @param opts table
--- @return table node
--- @function view(opts)
function M.view(opts)
    opts = opts or {}
    if (opts.kind or "loading") == "loading" then
        local node = ui.padding({ 60, 20, 20, 20 }, ui.hbox({ gap = 8 }, {
            ui.spinner({ size = 16 }),
            ui.text_widget(opts.title or "Loading...", { color = "TEXT_MUTED", font = "ark12" }),
        }))
        node.grow = 1
        return node
    end
    local items = {
        ui.empty_state({
            icon  = opts.icon or (opts.kind == "error" and "info" or "search"),
            title = opts.title or (opts.kind == "error" and "Could not load" or "Nothing here"),
            body  = opts.body,
        }),
    }
    if opts.actions and #opts.actions > 0 then
        local row = { ui.spacer({ grow = 1 }) }
        for i, a in ipairs(opts.actions) do
            row[#row + 1] = ui.button(a.label, {
                variant = a.variant or (i == 1 and "primary" or nil),
                on_press = a.on_press,
            })
        end
        row[#row + 1] = ui.spacer({ grow = 1 })
        items[#items + 1] = ui.padding({ 4, 8, 8, 8 }, ui.hbox({ gap = 8 }, row))
    end
    local node = ui.vbox({ gap = 0 }, items)
    node.grow = 1
    return node
end

return M
