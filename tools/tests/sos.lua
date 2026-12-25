package.path = 'lua/?.lua;' .. package.path
local prefs, sent, alerts, ms = {}, {}, {}, 0
local key = string.rep('a',64)
local loc
package.loaded['services.contacts']={get=function(k) return k==key end}
package.loaded['services.direct_messages']={send=function(k,t) sent[#sent+1]=t; return true end}
package.loaded['services.notifications']={post=function(v) alerts[#alerts+1]=v end}
local unix=0
package.loaded['services.notifications']={post=function(v) alerts[#alerts+1]=v end,dismiss_source=function(s) alerts.dismissed=s end}
ez={storage={get_pref=function(k,d) return prefs[k] or d end,set_pref=function(k,v) prefs[k]=v;return true end,remove_pref=function(k) prefs[k]=nil;return true end},system={millis=function() return ms end,get_time_unix=function() return unix end,set_interval=function() end},bus={subscribe=function() end},gps={get_location=function() return loc end}}
local s=require('services.sos')
assert(not s.start())
assert(s.toggle_contact(key))
assert(s.start()); assert(#sent==1 and sent[1]:find('no position',1,true))
ms=299999;s.tick();assert(#sent==1)
loc={valid=true,lat=52,lon=5,age=90000}
ms=300000;s.tick();assert(#sent==2 and sent[2]:find('age=90s',1,true));assert(#sent[2]<=120)
assert(not s.toggle_contact(key))
s.stop();ms=900000;s.tick();assert(#sent==2)
s.receive({sender_key=key,text=sent[2]});assert(#alerts==1 and alerts[1].sticky and alerts[1].bypass_dnd and alerts[1].action)
s.receive({sender_key='unknown',text=sent[2]});assert(#alerts==1)
s.receive({sender_key=key,is_self=true,text=sent[2]});assert(#alerts==1)
s.receive({sender_key=key,text='SOS/v1 999,5 age=0s help'});assert(not alerts[2].action)
-- 0xFFFFFED8 = 2^32-296: wraps to -296 on 32-bit Lua like the real millis().
ms=0xFFFFFED8;s.start();local n=#sent;ms=300000;s.tick();assert(#sent==n+1)
s.stop()
assert(prefs.sos_state==nil, 'stop clears persisted state')

-- Persistence: a started session is written to NVS and resumes after a
-- fresh module load (simulated reboot) with a sticky banner.
local function reboot()
    package.loaded['services.sos']=nil
    return require('services.sos')
end
unix=1800000000; ms=0
assert(s.start()); assert(prefs.sos_state=='1800000000,0')
ms=300000; s.tick(); assert(prefs.sos_state=='1800000000,300')
alerts={}; s=reboot(); ms=0; s.init()
assert(s.active(), 'resumed after reboot')
assert(alerts[1] and alerts[1].title=='SOS still active' and alerts[1].sticky)
local n0=#sent; ms=29999; s.tick(); assert(#sent==n0); ms=30000; s.tick(); assert(#sent==n0+1)
-- Clear after reboot removes the record and the banner.
s.stop(); assert(prefs.sos_state==nil and alerts.dismissed=='sos_self')
s=reboot(); s.init(); assert(not s.active())

-- Wall-clock expiry: a record older than 24 h is dropped at boot.
prefs.sos_state='1800000000,600'; unix=1800000000+86400
s=reboot(); s.init(); assert(not s.active() and prefs.sos_state==nil)
-- Expiry while running.
unix=1800000000; ms=0; s=reboot(); assert(s.start())
unix=1800000000+86399; ms=1000; s.tick(); assert(s.active())
unix=1800000000+86400; ms=2000; s.tick(); assert(not s.active() and prefs.sos_state==nil)
-- Clock never set: accumulated active time enforces the limit.
unix=0; prefs.sos_state='0,86399'; s=reboot(); ms=0; s.init(); assert(s.active())
ms=1000; s.tick(); assert(not s.active() and prefs.sos_state==nil)
-- Malformed record is cleared.
prefs.sos_state='junk'; s=reboot(); s.init(); assert(not s.active() and prefs.sos_state==nil)
print('SOS tests passed')
