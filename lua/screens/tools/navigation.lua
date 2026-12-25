-- Navigate screen (issue #263): big arrow, distance, bearing and target
-- name for the destination held by services.navigation. The arrow is
-- drawn only when a heading is known (GPS course while moving, or course
-- over ground from successive fixes); without one the screen says why
-- instead of pointing somewhere wrong. There is no compass on the T-Deck.
-- Text comes from util.geo formatters and sanitized names, so it is ASCII.
local ui = require('ezui')
local node = require('ezui.node')
local theme = require('ezui.theme')
local nav = require('services.navigation')
local geo = require('util.geo')
local screen = require('ezui.screen')

local Nav = {title='Navigate'}

-- Arrow sized from the space the layout gives it, so it shrinks to fit
-- when Large / Extra large text makes the labels taller.
node.register('navigation_arrow', {
    measure=function(n, w, h) return w, 40 end,
    draw=function(n, d, x, y, w, h)
        if not n.angle then return end
        local r = math.max(12, math.floor(math.min(w, h) / 2) - 4)
        local a = n.angle * math.pi / 180
        local cx, cy = x + w / 2, y + h / 2
        local function pt(dx, dy)
            return math.floor(cx + dx * math.cos(a) - dy * math.sin(a) + 0.5),
                   math.floor(cy + dx * math.sin(a) + dy * math.cos(a) + 0.5)
        end
        local col = theme.color('ACCENT')
        local tx, ty = pt(0, -r)
        local lx, ly = pt(-r * 0.62, r * 0.72)
        local rx, ry = pt(r * 0.62, r * 0.72)
        local nx, ny = pt(0, r * 0.32)
        -- Two triangles with a notch at the tail read as an arrow, not a cone.
        d.fill_triangle(tx, ty, lx, ly, nx, ny, col)
        d.fill_triangle(tx, ty, rx, ry, nx, ny, col)
    end,
})

--- Set p (if given) as the destination and push the Navigate screen.
function Nav.open(p)
    if p then
        local ok, err = nav.set(p)
        if not ok then
            require('services.notifications').post({title=err or 'Invalid position', source='system'})
            return
        end
    end
    screen.push(screen.create(Nav, {}))
end

-- Power the receiver while the navigation screen is on the stack.
function Nav:on_enter() require('services.gps').acquire('nav') end
function Nav:on_exit() require('services.gps').release('nav') end

function Nav:update()
    local t = ez.system.millis() // 1000
    if self._tick ~= t then self._tick = t; self:set_state({}) end
end

function Nav:handle_key(k)
    if k.special == 'BACKSPACE' or k.special == 'ESCAPE' then return 'pop' end
end

function Nav:menu()
    return {{title='Stop navigation', on_press=function() nav.stop(); self:set_state({}) end}}
end

-- Body text inset from the bezel like list rows (ui.paragraph); an
-- ACCENT line is a heading, so it keeps its colour without turning into
-- an upper-case section label.
local function txt(s, opts)
    opts = opts or {}
    if opts.wrap == nil then opts.wrap = false end
    return ui.paragraph(s, opts)
end

-- Body rows above the hint bar. The body takes the free height so the
-- bar sits on the bottom edge and the arrow row can still grow.
local function page(rows, gap)
    return ui.vbox({gap=0, bg='INK'}, {
        ui.vbox({gap=gap, grow=1}, rows),
        ui.hint_bar({{'back', 'back'}}),
    })
end

function Nav:build()
    local t = nav.target()
    local rows = {}
    if not t then
        return page({
            ui.empty_state({icon='nav', title='No destination',
                body='Pick one from Map (Alt+M) or a contact.', grow=1}),
        }, 0)
    end
    rows[#rows+1] = txt(t.name, {color='ACCENT'})
    local s, err, fs = nav.solution(require('services.gps').get_location(),
        ez.gps.get_movement(), nil, ez.system.millis())
    if not s then
        rows[#rows+1] = txt(fs == 'stale' and 'Stale GPS fix' or 'No GPS fix',
            {font='ark16', style='bold', color='AMBER'})
        rows[#rows+1] = txt(err, {wrap=true})
        rows[#rows+1] = txt(string.format('Target %.5f, %.5f', t.lat, t.lon), {color='MUTED'})
        return page(rows, theme.SP.m)
    end
    -- Extra large text leaves little room for the arrow: put distance and
    -- bearing on one line and drop the footer (the manual covers it).
    local xl = theme.text_size == 'xlarge'
    if xl then
        rows[#rows+1] = txt(geo.format_distance(s.distance) .. ' | ' .. geo.format_bearing(s.bearing))
    else
        rows[#rows+1] = txt(geo.format_distance(s.distance), {font='ark16', style='bold'})
        rows[#rows+1] = txt('Bearing ' .. geo.format_bearing(s.bearing))
    end
    if s.distance < 10 then
        rows[#rows+1] = txt('You have arrived (within GPS accuracy).', {wrap=true, color='ACCENT'})
    elseif s.turn then
        rows[#rows+1] = {type='navigation_arrow', angle=s.turn, grow=1}
        -- Separate lines so Extra large text does not truncate either one.
        rows[#rows+1] = txt(geo.format_turn(s.turn))
        if s.eta then rows[#rows+1] = txt('ETA ' .. geo.format_duration(s.eta)) end
    else
        rows[#rows+1] = txt('Not moving: no heading, so no arrow. Walk a few steps, '
            .. 'or face ' .. geo.cardinal(s.bearing) .. ' using the bearing.', {wrap=true, color='AMBER'})
    end
    if not xl then rows[#rows+1] = txt('Straight line only', {color='MUTED'}) end
    return page(rows, theme.SP.s)
end

return Nav
