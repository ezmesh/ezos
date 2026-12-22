-- Run: lua tools/tests/live_location.lua
package.path = 'lua/?.lua;' .. package.path
local ms, ts, mode, fail = 0, 1800000000, 'normal', false
local sos = false
local prefs, sent = {}, {}
local loc = {valid=true, age=0, lat=52, lon=5}
local known = {alice=true, bob=true}
ez = {
    system = { millis=function() return ms end, get_time_unix=function() return ts end,
        set_interval=function(_, fn) return fn end },
    storage = { get_pref=function(k,d) return prefs[k] or d end,
        set_pref=function(k,v) if fail then return false end; prefs[k]=v; return true end },
    crypto = { random_bytes=function() return 'abcdefgh' end },
}
local function transmit(target,text,opts)
    sent[#sent+1] = { target=target, text=text, opts=opts }
    return not fail
end
package.loaded['services.contacts'] = { is_contact=function(k) return known[k] end }
package.loaded['services.channels'] = {
    get_info=function(n) if n=='private' then return {password='test-only'} end end,
    is_private=function(n) return n=='private' end,
    send=transmit,
}
package.loaded['services.direct_messages'] = {send=transmit}
package.loaded['services.sos'] = {active=function() return sos end}
package.loaded['services.power'] = {current_mode=function() return mode end}
package.loaded['services.gps'] = {get_location=function() return loc end}
local function reload()
    package.loaded['services.live_location']=nil
    return require('services.live_location')
end
local m=reload()
local function options() return { contacts={'alice','bob'}, interval=60, duration=3600, distance=25 } end
local function advance(seconds) ms=ms+seconds*1000;ts=ts+seconds;m.tick() end
assert(not m.status().active and not m.accept_incoming())
assert(not m.start({contacts={'alice'},interval=1,duration=3600,distance=25}))
local o=options();o.channel='#Public';assert(not m.start(o))
o=options();o.contacts={'unknown'};assert(not m.start(o))
o=options();o.distance=0/0;assert(not m.start(o))
o=options();o.duration=math.huge;assert(not m.start(o))
local saved_ts=ts;ts=0;assert(not m.start(options()));ts=saved_ts
assert(m.start(options()));assert(not m.start(options()))
m.tick();assert(#sent==2 and sent[1].opts.meta)
local packet=sent[1].text
m.receive(packet,{key='alice',name='Alice'});assert(#m.peers()==0)
assert(m.set_accept_incoming(true))
m.receive(packet,{key='stranger',name='No'});assert(#m.peers()==0)
m.receive(packet,{key='alice',name='Alice\255'});assert(#m.peers()==1 and m.peers()[1].name=='Alice?')
advance(60);assert(#sent==2 and m.status().text=='Waiting for movement')
assert(m.peers()[1].live_age==60)
loc.lon=5.001;advance(1);assert(#sent==4)
mode='frugal';loc.lon=5.002;advance(60);assert(#sent==4)
advance(60);assert(#sent==6)
mode='survival';loc.lon=5.003;advance(120);assert(#sent==6 and m.status().active)
assert(#m.peers()==0)
mode='normal';loc.age=5001;advance(1);assert(#sent==6)
loc.age=0;loc.lat=0/0;advance(1);assert(#sent==6)
loc.lat=52;loc.valid=false;advance(1);assert(#sent==6)
loc.valid=true;advance(1);assert(#sent==8)
m.receive(sent[7].text,{key='alice',name='Alice'});assert(#m.peers()==1)
m.stop();assert(not m.status().active and #sent==10)
m.receive(sent[9].text,{key='alice',name='Alice'});assert(#m.peers()==0)
-- A stopped session stays off; no packets when survival expires it.
advance(60);assert(#sent==10)
o=options();o.duration=60;assert(m.start(o));m.tick();local count=#sent
mode='survival';advance(60);assert(not m.status().active and #sent==count)
mode='normal'
-- Auto-stop uses elapsed time, not the wall clock, including signed millis wrap.
ms=2147483600;m=reload();o=options();o.duration=60;assert(m.start(o));m.tick()
ts=ts-500;ms=-2147423696;m.tick();assert(not m.status().active)
-- Channel sends reject Public; channel members have separately labelled pins.
ms=0;m=reload();sent={};assert(m.start({channel='private',interval=300,duration=900,distance=0}))
m.tick();assert(#sent==1 and sent[1].target=='private' and sent[1].opts.live)
m.receive(sent[1].text,{channel='#Public',name='No'});assert(#m.peers()==0)
m.receive(sent[1].text,{channel='private',name='Member'});assert(#m.peers()==1 and m.peers()[1].channel=='private')
fail=true;assert(not m.set_accept_incoming(false));assert(m.accept_incoming());fail=false
assert(m.set_accept_incoming(false));assert(#m.peers()==0)
-- Disabled input is consumed; unrelated chat remains chat. No inbound starts a session.
m.stop();assert(m.receive('[EZLIVE1]bad',{}));assert(not m.receive('hello',{}));assert(not m.status().active)
assert(m.set_accept_incoming(true))
local function wire(id,t,e,lat,lon)
    return string.format('[EZLIVE1]%016x,%d,%d,%.6f,%.6f',id,t,e,lat or 52,lon or 5)
end
local source={key='alice',name='Alice'}
for _,text in ipairs({wire(1,ts+31,ts+120),wire(1,ts-3601,ts+120),wire(1,ts,ts+3601),wire(1,ts,ts-1),wire(1,ts,ts+120,91), '[EZLIVE1]'..string.rep('x',121)}) do
    m.receive(text,source);assert(#m.peers()==0)
end
-- A slightly fast sender clock must not turn its stop marker into a (0,0) pin.
m.receive(wire(1,ts,ts+120),source);assert(#m.peers()==1)
m.receive(wire(1,ts+10,ts+10,0,0),source);assert(#m.peers()==0)
for i=1,40 do m.receive(wire(i,ts,ts+120),source) end
assert(#m.peers()==32)
-- Duplicate/stale updates do not extend expiry. Monotonic expiry survives clock rollback.
advance(60);m.receive(wire(1,ts-60,ts+120),source)
ts=ts-300;ms=ms+60000;assert(#m.peers()==0)
-- Removing a contact clears their pin.
ts=saved_ts;m.receive(wire(1,ts,ts+120),source);assert(#m.peers()==1)
known.alice=nil;assert(#m.peers()==0);known.alice=true
-- Reboot never resumes sharing or retains incoming locations.
m=reload();assert(not m.status().active and #m.peers()==0)
-- The UI-loop pump needs no firmware timer and rate-limits its work.
ms=0;m=reload();sent={};o=options();o.distance=0
assert(m.start(o));m.update();assert(#sent==2)
ms=500;m.update();assert(#sent==2)
ms=60000;ts=ts+60;m.update();assert(#sent==4)
m.stop()
-- Explicit SOS exempts only a session already started by the user.
mode='survival';sos=true;m=reload();sent={};m.tick();assert(#sent==0 and not m.status().active)
sos=false;assert(m.start(options()));m.tick();assert(#sent==0)
sos=true;m.tick();assert(#sent==2)
m.stop();assert(#sent==4 and not m.status().active)
sos=false;mode='normal'
print('live_location: all tests passed')
