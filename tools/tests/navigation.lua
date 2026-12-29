package.path='lua/?.lua;'..package.path
local nav=require('services.navigation')
local function near(a,b,e) assert(math.abs(a-b)<e,tostring(a)..' vs '..b) end
local p={lat=0,lon=0,valid=true,age=0}
assert(nav.set({lat=0,lon=1,name='East'}))
local s=assert(nav.solution(p,{speed=0,course=123}))
near(s.distance,111195,2); near(s.bearing,90,0.01); assert(not s.turn and not s.eta)
s=nav.solution(p,{speed=36,course=350,valid=true}); near(s.turn,100,0.01); near(s.eta,s.distance/10,0.01)
p.age=5001; assert(not nav.solution(p,{})); p.age=0
assert(not nav.set({lat=0/0,lon=0})); assert(not nav.set({lat=91,lon=0}))
nav.set({lat=0,lon=-179}); p.lon=179
near(nav.solution(p,{}).distance,222390,4)
nav.set(p); near(nav.solution(p,{}).distance,0,0.01)
local files={}; local fail=false
ez={storage={exists=function(p) return files[p]~=nil end,read_file=function(p) return files[p] end,
write_file=function(p,v) if fail then return false end files[p]=v; return true end,
remove=function(p) files[p]=nil; return true end,
rename=function(a,b) if files[b] then return false end files[b]=files[a]; files[a]=nil; return true end}}
assert(nav.save(p,'A\tB')); assert(#nav.waypoints()==1); assert(nav.waypoints()[1].name=='A?B')
assert(nav.save(p,'Second')); assert(#nav.waypoints()==2)
fail=true; assert(not nav.save(p,'Failed')); assert(#nav.waypoints()==2)
files['/sd/waypoints-v1.txt.bak']=files['/sd/waypoints-v1.txt']; files['/sd/waypoints-v1.txt']=nil
assert(#nav.waypoints()==2)
fail=false; assert(nav.save(p,'Recovered')); assert(#nav.waypoints()==3)
files['/sd/waypoints-v1.txt']='broken'; assert(not nav.waypoints()); assert(not nav.save(p,'No overwrite'))
nav.stop(); assert(not nav.target())
print('navigation tests passed')
-- Fix states and course over ground from successive fixes while GPS
-- course is unavailable (stationary or invalid movement data).
nav.set({lat=52.001,lon=5,name='North'})
local _,err,fs=nav.solution({lat=52,lon=5,valid=false},{}); assert(fs=='none' and err)
_,err,fs=nav.solution({lat=52,lon=5,valid=true,age=9000},{}); assert(fs=='stale' and err:find('9 s'))
s=nav.solution({lat=52,lon=5,valid=true,age=0},{speed=0},nil,1000); assert(not s.heading and not s.turn)
s=nav.solution({lat=52,lon=5.0005,valid=true,age=0},{speed=0},nil,6000)
assert(s.heading_src=='cog'); near(s.heading,90,1); assert(s.turn < -45 and not s.eta)
print('navigation cog tests passed')
-- The course over ground is held between fixes, then expires.
s=nav.solution({lat=52,lon=5.0005,valid=true,age=0},{speed=0},nil,7000)
assert(s.heading_src=='cog')
s=nav.solution({lat=52,lon=5.0005,valid=true,age=0},{speed=0},nil,6000+nav.COG_HOLD+1)
assert(not s.heading)
print('navigation cog hold tests passed')
