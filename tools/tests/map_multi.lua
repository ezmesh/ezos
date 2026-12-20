package.path = 'lua/?.lua;' .. package.path
local m = require('services.map_archive')
local function arc(path, lo, hi, bounds, tiles)
    return {path=path, header={min_zoom=lo,max_zoom=hi,bounds=bounds},
        find_tile=function(_,z,x,y) if tiles[z] then return {size=1,offset=0} end end,
        labels_in_bounds=function() return {{text=path}} end,
        close=function(self) self.closed=true end}
end
local b={south=-85,north=85,west=-180,east=180}
local small={south=0,north=80,west=0,east=170}
local a=arc('/sd/maps/a.tdmap',0,4,b,{[0]=true,[1]=true,[2]=true})
local c=arc('/sd/maps/c.tdmap',1,5,small,{[1]=true})
local d=arc('/sd/maps/d.tdmap',1,5,small,{[1]=true})
local opened={[a.path]=a,[c.path]=c,[d.path]=d}
ez={storage={list_dir=function() return {{name='d.tdmap'},{name='bad.tdmap'},{name='a.tdmap'},{name='c.tdmap'}} end}}
m.open=function(path) return opened[path], 'bad archive' end
d.header.max_zoom=6
local priority=assert(m.open_all(a.path))
assert(priority:find_tile(1,1,0).path==d.path)
d.header.max_zoom=5
local g=assert(m.open_all(a.path))
assert(#g.archives==3 and g.header.min_zoom==0 and g.header.max_zoom==5)
assert(g.header.bounds==b)
assert(g:find_tile(1,1,0).path==c.path) -- area, filename tie
assert(g:find_tile(2,0,3).path==a.path) -- bounds reject
assert(g:find_tile(0,0,0).path==a.path) -- zoom coverage
assert(g:find_tile(5,16,16)==nil) -- absent everywhere
assert(#g:labels_in_bounds(1,-85,85,-180,180)==3)
g:_cache_store(1,'tile'); assert(g.tile_cache[1].data=='tile')
local task
package.loaded['ezui.async']={task=function(fn) task=fn end}
ez.storage.async_read_bytes=function(path) assert(path==c.path); return 'compressed' end
ez.compression={inflate=function() return 'decoded' end}
assert(g:get_tile(1,1,0)=='pending'); task()
assert(g:get_tile(1,1,0)=='decoded')
assert(g:get_tile(0,0,0)=='pending')
g:close(); task(); assert(g:get_tile(1,1,0)==nil)
g:close(); assert(a.closed and c.closed and d.closed and next(g.tile_cache)==nil)
ez.storage.list_dir=function() return {} end
assert(m.open_all()==nil)
print('multi-map tests passed')
