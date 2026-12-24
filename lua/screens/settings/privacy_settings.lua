-- Privacy settings: global toggles for signals the device sends to
-- other nodes about the user's behaviour. Issue #113 introduces the
-- first such toggle (send_read_rcpt for DM read receipts).
--
-- Per-contact overrides aren't in this panel -- they'd live on the
-- contact's detail screen alongside notification mute. v1 covers the
-- global default only.

local ui = require("ezui")

local Privacy = { title = "Privacy" }

-- Days an unconfirmed DM still accepts a late delivery ACK
-- (pref late_ack_days; read by services/direct_messages).
local LATE_DAYS   = { "1", "3", "7", "30" }
local LATE_LABELS = { "1 day", "3 days", "7 days", "30 days" }

local function pref_on(key, default_on)
    local v = ez.storage.get_pref(key, default_on and "1" or "0")
    return v == "1" or v == 1 or v == true
end

local function set_pref_bool(key, on)
    ez.storage.set_pref(key, on and "1" or "0")
end

function Privacy.initial_state()
    return {
        read_receipts = pref_on("send_read_rcpt", false),
        late_days     = tostring(ez.storage.get_pref("late_ack_days", "7")),
    }
end

function Privacy:build(state)
    local content = {}

    content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget("Outbound signals",
            { color = "ACCENT", font = "ark12" }))

    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.toggle("Send DM read receipts", state.read_receipts, {
            on_change = function(val)
                set_pref_bool("send_read_rcpt", val)
                self:set_state({ read_receipts = val })
            end,
        }))

    content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
        ui.text_widget(
            "When on, opening a DM conversation tells the sender "
            .. "their message was read. Default off -- some people "
            .. "don't want their reading habits broadcast. "
            .. "Per-contact overrides aren't here yet.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" }))

    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.toggle("Restore screens after a crash",
            ez.storage.get_pref("ui_restore", "1") ~= "0", {
            on_change = function(val)
                ez.storage.set_pref("ui_restore", val and "1" or "0")
                if not val then require("services.ui_restore").clear() end
            end,
        }))

    content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
        ui.text_widget(
            "After a crash, reopen the screens you had open, with "
            .. "unsent drafts. After a power cut the Desktop offers "
            .. "a Resume card. Drafts stay in RAM only, never in flash.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" }))

    content[#content + 1] = ui.padding({ 12, 8, 4, 8 },
        ui.text_widget("Delivery acks",
            { color = "ACCENT", font = "ark12" }))

    content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
        ui.text_widget(
            "DMs use MeshCore's protocol-level ACK to confirm "
            .. "delivery; that is always on. The square on your sent "
            .. "bubble turns accent once the ACK lands, or amber "
            .. "(unconfirmed) if none arrives in time.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" }))

    local sel = 3
    for i, v in ipairs(LATE_DAYS) do if v == state.late_days then sel = i end end
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.text_widget("Accept late ACKs for", { font = "ark12" }))
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(LATE_LABELS, {
            value = sel,
            on_change = function(idx)
                local v = LATE_DAYS[idx] or "7"
                ez.storage.set_pref("late_ack_days", v)
                self:set_state({ late_days = v })
            end,
        }))
    content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
        ui.text_widget(
            "An unconfirmed message still turns delivered if its ACK "
            .. "arrives later, e.g. when the recipient collects it "
            .. "from a home node's mailbox.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" }))

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Privacy", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Privacy:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return Privacy
