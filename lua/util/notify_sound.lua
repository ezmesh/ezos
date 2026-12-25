--- Which sound a notification plays, if any. Pure Lua, no ez.* calls.
---
--- notifications.post() calls choose() after it has applied the
--- per-source mute and Do Not Disturb, and only posts that reach it can
--- sound: a muted source, a channel whose notify mode filtered the
--- message, or a post suppressed by post_unless_focused() (the
--- conversation is already on screen) never gets this far.

local M = {}

-- Notification kind -> SND01 sample stem (data/sounds/snd01/<stem>.pcm).
-- Three different samples so DMs, mentions and channel traffic can be
-- told apart without looking at the screen.
M.SAMPLES = {
    dm      = "notification",
    mention = "caution",
    channel = "select",
}

--- Pick the sample for a post. `kind` is opts.sound ("dm", "mention",
--- "channel" or nil); `silent` is the DND verdict for the post;
--- `enabled` is the "Notification sounds" pref. Returns a sample stem
--- or nil for no sound.
--- @function choose(kind, silent, enabled)
function M.choose(kind, silent, enabled)
    if not enabled or silent then return nil end
    return M.SAMPLES[kind]
end

--- Sound kind for a channel message: "mention" when it mentions the
--- user (name or trigger word), otherwise "channel".
--- @function channel_kind(is_mention)
function M.channel_kind(is_mention)
    return is_mention and "mention" or "channel"
end

return M
