local ui = require('ezui')
local node = require('ezui.node')
local theme = require('ezui.theme')
local nav = require('services.navigation')
local screen = require('ezui.screen')
local Nav = {title='Navigate'}
node.register('navigation_arrow', {
    measure=function(n,w,h) return w,90 end,
    draw=function(n,d,x,y,w,h)
        if not n.angle then return end
        local a=n.angle*math.pi/180
        local cx,cy=x+w/2,y+h/2
        local function pt(dx,dy) return math.floor(cx+dx*math.cos(a)-dy*math.sin(a)),math.floor(cy+dx*math.sin(a)+dy*math.cos(a)) end
        local ax,ay=pt(0,-38); local bx,by=pt(-24,28); local cx2,cy2=pt(24,28)
        d.fill_triangle(ax,ay,bx,by,cx2,cy2,theme.color('ACCENT'))
    end,
})
function Nav.open(p)
    if p then nav.set(p) end
    screen.push(screen.create(Nav,{}))
end
function Nav:update()
    local t=ez.system.millis()//1000
    if self._tick~=t then self._tick=t; self:set_state({}) end
end
function Nav:handle_key(k) if k.special=='BACKSPACE' or k.special=='ESCAPE' then return 'pop' end end
function Nav:menu() return {{title='Stop navigation',on_press=function() nav.stop(); self:set_state({}) end}} end
function Nav:build()
    local t=nav.target()
    local s,err=nav.solution(require('services.gps').get_location(),ez.gps.get_movement())
    local rows={ui.text_widget(t and t.name or 'No destination',{color='ACCENT'})}
    if s then
        rows[#rows+1]=ui.text_widget(string.format('%.0f m | Bearing %03.0f deg',s.distance,s.bearing))
        rows[#rows+1]={type='navigation_arrow',angle=s.turn,height=90}
        rows[#rows+1]=ui.text_widget(s.eta and string.format('ETA %.0f min at current speed',s.eta/60) or 'Stationary: bearing and distance only',{wrap=true})
        rows[#rows+1]=ui.text_widget('Straight line; check terrain',{color='MUTED'})
    else rows[#rows+1]=ui.text_widget(err) end
    return ui.vbox({gap=8},rows)
end
return Nav
