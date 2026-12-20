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
