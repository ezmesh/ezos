-- Simulator probe: push one screen and report draw calls that reach
-- outside the panel. Run by tools/tests/sim_smoke/screens.sh through the
-- simulator's --lua option, with SIM_MOD set to the screen module name.
--
-- Wraps the rectangle and text calls of ez.display. A call counts as
-- out of bounds when the part of it left after the active clip rect
-- (if any) still extends past 0..SCREEN_W-1 / 0..SCREEN_H-1. Lists that
-- draw rows below a clipped viewport are therefore fine; a fixed layout
-- that assumes 320x240 on a smaller panel is not.
--
-- Prints SIM_PUSH_ERR=<msg> if the screen fails to load, and
-- SIM_OOB=<call> x y w h for the first 10 offending calls.
local d = ez.display
local W, H = d.get_width(), d.get_height()
local clip = nil
local reported = 0

local function check(name, x, y, w, h)
    if type(x) ~= "number" or type(y) ~= "number" then return end
    if w <= 0 or h <= 0 then return end
    local x0, y0, x1, y1 = x, y, x + w, y + h
    if clip then
        x0 = math.max(x0, clip[1]); y0 = math.max(y0, clip[2])
        x1 = math.min(x1, clip[1] + clip[3]); y1 = math.min(y1, clip[2] + clip[4])
        if x1 <= x0 or y1 <= y0 then return end
    end
    if x0 < 0 or y0 < 0 or x1 > W or y1 > H then
        if reported < 10 then
            print(string.format("SIM_OOB=%s %d %d %d %d", name, x, y, w, h))
        end
        reported = reported + 1
    end
end

local function wrap_rect(name)
    local f = d[name]
    if not f then return end
    d[name] = function(x, y, w, h, ...)
        check(name, x, y, w or 0, h or 0)
        return f(x, y, w, h, ...)
    end
end
for _, n in ipairs({ "fill_rect", "draw_rect", "fill_rect_alpha",
    "fill_rect_dithered", "draw_round_rect", "fill_round_rect" }) do
    wrap_rect(n)
end

local hline = d.draw_hline
d.draw_hline = function(x, y, w, ...)
    check("draw_hline", x, y, w or 0, 1)
    return hline(x, y, w, ...)
end

local text = d.draw_text
d.draw_text = function(x, y, s, ...)
    if type(s) == "string" and s ~= "" then
        check("draw_text '" .. s:sub(1, 20) .. "'", x, y, d.text_width(s), 1)
    end
    return text(x, y, s, ...)
end

local set_clip, clear_clip = d.set_clip_rect, d.clear_clip_rect
d.set_clip_rect = function(x, y, w, h)
    clip = { x, y, w, h }
    return set_clip(x, y, w, h)
end
d.clear_clip_rect = function()
    clip = nil
    return clear_clip()
end

local s = require("ezui.screen")
if SIM_MOD ~= "screens.desktop" then
    local ok, err = pcall(function()
        local def = require(SIM_MOD)
        s.push(s.create(def, def.initial_state and def.initial_state() or {}))
    end)
    if not ok then print("SIM_PUSH_ERR=" .. tostring(err)) end
else
    s.invalidate()
end
