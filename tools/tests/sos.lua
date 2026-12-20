package.path = 'lua/?.lua;' .. package.path
local prefs, sent, alerts, ms = {}, {}, {}, 0
local key = string.rep('a',64)
local loc
package.loaded['services.contacts']={get=function(k) return k==key end}
package.loaded['services.direct_messages']={send=function(k,t) sent[#sent+1]=t; return true end}
package.loaded['services.notifications']={post=function(v) alerts[#alerts+1]=v end}
ez={storage={get_pref=function(k,d) return prefs[k] or d end,set_pref=function(k,v) prefs[k]=v;return true end},system={millis=function() return ms end},gps={get_location=function() return loc end}}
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
ms=4294967000;s.start();local n=#sent;ms=300000;s.tick();assert(#sent==n+1)
s.stop()
print('SOS tests passed')
