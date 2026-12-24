-- ezui.dialog: helpers for pushing modal-style dialog screens.
--
-- dialog.prompt pushes a single-line text prompt and invokes
-- `on_submit(value)` or `on_cancel()`; dialog.confirm pushes a two-button
-- confirm. Both are full screens in the stack (so the back key and focus
-- work as usual) but draw as a sheet over the caller: the caller's last
-- frame is redrawn under a translucent dim (dl.dim) and the dialog sits in a
-- stepped-corner panel above the hint bar (screens.dialog.sheet).
--
-- Example:
--
--     local dialog = require("ezui.dialog")
--     dialog.prompt({
--         title       = "Save",
--         message     = "Path:",
--         value       = "/fs/scripts/scratch.lua",
--         placeholder = "/fs/scripts/...",
--     }, function(path) ... end, function() ... end)
--
-- The caller keeps its own state alive (ezui.screen stack preserves
-- the caller under the pushed dialog), so callbacks can freely mutate
-- fields on the caller's state table — the changes are picked up when
-- the dialog pops and the caller rebuilds.

local dialog = {}

--- Push a prompt screen. opts shape:
--- { title, message, value, placeholder, password }
--- password = true masks the value as '*' (Alt+Enter reveals).
--- Callbacks are passed positionally.
--- @function prompt(opts, on_submit, on_cancel)
function dialog.prompt(opts, on_submit, on_cancel)
    local screen_mod = require("ezui.screen")
    local PromptDef  = require("screens.dialog.prompt")

    opts = opts or {}
    local state = {
        title       = opts.title,
        message     = opts.message,
        value       = opts.value or "",
        placeholder = opts.placeholder,
        password    = opts.password,
        on_submit   = on_submit,
        on_cancel   = on_cancel,
    }
    screen_mod.push(screen_mod.create(PromptDef, state))
end

--- Push a yes/no confirm screen. opts shape:
--- { title, message, ok_label = "OK", cancel_label = "Cancel",
--- ok_variant = "destructive" | "primary" }
--- on_ok runs after the dialog pops; on_cancel runs after a cancel
--- press OR a Back/ESC key. Either is optional. Used by the editor
--- and paint apps for "leave without saving?" prompts.
--- @function confirm(opts, on_ok, on_cancel)
function dialog.confirm(opts, on_ok, on_cancel)
    local screen_mod = require("ezui.screen")
    local ConfirmDef = require("screens.dialog.confirm")
    screen_mod.push(screen_mod.create(ConfirmDef,
        ConfirmDef.initial_state(opts, on_ok, on_cancel)))
end

return dialog
