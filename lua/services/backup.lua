-- SD backup lifecycle. No plaintext temporary archive or passphrase is persisted.
local M = {}
local fmt = require('util.backup_format')
local root = '/sd/backups/'
local safe = {}
for key in ('screen_bright kb_backlight accent_color ss_timeout ss_autodim ss_bright disp_off_delay '
    ..'wallpaper wallpaper_path wp_rotate text_size wall_anim boot_anim kb_rep_enable kb_rep_delay '
    ..'kb_rep_rate audio_volume ui_sounds_on gps_enabled gps_sync_mode ntp_on ntp_preset ntp_custom '
    ..'theme map_default map_peer_inf map_peer_con map_peer_all map_peer_stale tb_mode touch_mode '
    ..'late_ack_days live_in sos_interval sos_message clock_dnd'):gmatch('%S+') do safe[key]=true end
M.PREFS = safe
local function need(ok,message) if not ok then error(message,0) end end
local function path_ok(path)
    if type(path)~='string' or #path>160 or path:find('..',1,true) or path:find('//',1,true) then return false end
    if path == '/fs/dm_history.json' or path == '/fs/channel_backup.json' then return true end
    for _,prefix in ipairs({'/sd/tracks/','/sd/wallpapers/','/fs/wallpapers/','/sd/assets/','/fs/assets/'}) do
        if path:sub(1,#prefix)==prefix then
            local tail=path:sub(#prefix+1)
            if not tail:match('^[A-Za-z0-9_./ -]+$') or tail:sub(-1)=='/' then return false end
            local depth=0
            for part in tail:gmatch('[^/]+') do
                depth=depth+1
                if part:sub(1,1)=='.' or part:match('[. ]$') then return false end
            end
            return depth>0 and depth<=5
        end
    end
    return false
end
local function read(path)
    local n=ez.storage.file_size(path)
    need(type(n)=='number' and n>=0 and n<=fmt.MAX+1024,'File too large: '..path)
    if n==0 then return '' end
    local s=ez.storage.read_file(path); need(type(s)=='string' and #s==n,'Read failed: '..path); return s
end
local function write(path,s)
    -- Empty files can report zero bytes written despite succeeding.
    local ok=ez.storage.write_file(path,s)
    need(ok or (#s==0 and ez.storage.file_size(path)==0),'Write failed: '..path)
    need(read(path)==s,'Readback failed: '..path)
end
local function mkdirs(path)
    local dir=path:match('^(.*)/[^/]+$')
    local part=''
    for seg in dir:gmatch('[^/]+') do
        part=part..'/'..seg
        if part~='/sd' and part~='/fs' and not ez.storage.exists(part) then
            need(ez.storage.mkdir(part),'Cannot create '..part)
        end
    end
end
local function copy_contacts()
    local out={}
    for _,c in ipairs(require('services.contacts').get_all()) do
        out[c.pub_key_hex]={name=c.name or '',notes=c.notes or '',ack=c.ack_enabled==true}
    end
    return out
end
local function capture(opts)
    local s={version=1,identity=assert(ez.identity.backup_record(),'Identity unavailable'),
        contacts=copy_contacts(),channels=ez.storage.get_pref('joined_channels',''),prefs={},files={}}
    local registry=require('services.prefs_registry')
    for k in pairs(safe) do
        local entry=registry.get(k)
        local v=ez.storage.get_pref(k,entry and entry.default or nil)
        if v~=nil then s.prefs[k]=v end
    end
    local total=0
    local function add(path,data)
        need(path_ok(path),'Unsupported asset path: '..path)
        data=data or read(path); total=total+#data
        need(total<=400*1024,'Files exceed 400 KiB; disable history or assets')
        s.files[path]=data
    end
    if opts.history then
        local dm=require('services.direct_messages').backup_history()
        local ch=require('services.channels').backup_history()
        add('/fs/dm_history.json',dm)
        add('/fs/channel_backup.json',ch)
    end
    if opts.assets then
        local count=0
        local function walk(dir,depth)
            need(depth<=4,'Asset directory nesting limit')
            if not ez.storage.exists(dir) then return end
            for _,e in ipairs(ez.storage.list_dir(dir) or {}) do
                local path=dir..'/'..e.name
                need(path_ok(path),'Unsupported asset path: '..path)
                if e.is_dir then walk(path,depth+1)
                else count=count+1; need(count<=256,'Too many asset files'); add(path) end
            end
        end
        for _,dir in ipairs({'/sd/tracks','/sd/wallpapers','/fs/wallpapers','/sd/assets','/fs/assets'}) do walk(dir,0) end
        local wallpaper=s.prefs.wallpaper_path
        if wallpaper and wallpaper~='' and not s.files[wallpaper] then
            need(path_ok(wallpaper),'Move custom wallpaper into /sd/wallpapers before backup')
            add(wallpaper)
        end
    end
    return s
end
local function history_count(path,data)
    local decoded=ez.storage.json_decode(data)
    need(type(decoded)=='table','Invalid history JSON')
    local conversations=decoded
    if path=='/fs/dm_history.json' then
        conversations=decoded.conversations or {}
        need(type(conversations)=='table' and type(decoded.unread or {})=='table','Invalid DM history')
        for key,n in pairs(decoded.unread or {}) do
            need(#key==64 and key:match('^%x+$') and type(n)=='number' and n>=0,'Invalid unread count')
        end
    end
    local count=0
    for key,messages in pairs(conversations) do
        need(type(key)=='string' and #key<=128 and type(messages)=='table','Invalid conversation')
        if path=='/fs/dm_history.json' then need(#key==64 and key:match('^%x+$'),'Invalid DM peer') end
        for i,msg in pairs(messages) do
            count=count+1
            need(count<=2000 and type(i)=='number' and i>=1 and i<=2000 and type(msg)=='table','Invalid message list')
            need(type(msg.text)=='string' and #msg.text<=4096,'Invalid message text')
            for _,field in ipairs({'sender_name','sender_key','status'}) do
                need(msg[field]==nil or (type(msg[field])=='string' and #msg[field]<=128),'Invalid message field')
            end
            for _,field in ipairs({'timestamp','count','rssi','snr','wire_ts','rssi_min','rssi_max','snr_min','snr_max','hops_min','hops_max','hop_count'}) do
                need(msg[field]==nil or type(msg[field])=='number','Invalid message number')
            end
        end
    end
    return count
end
function M.validate(s)
    need(type(s)=='table' and s.version==1,'Unsupported bundle version')
    need(type(s.identity)=='string' and ez.identity.validate_backup(s.identity),'Invalid backup identity')
    need(type(s.contacts)=='table' and type(s.channels)=='string' and #s.channels<=3000,'Invalid contacts/channels')
    local count=0
    for key,c in pairs(s.contacts) do
        count=count+1
        need(count<=64 and #key==64 and key:match('^%x+$') and type(c)=='table','Invalid contact')
        need(type(c.name)=='string' and #c.name<=128 and type(c.notes)=='string' and #c.notes<=1024,'Invalid contact fields')
        need(type(c.ack)=='boolean','Invalid contact ACK setting')
    end
    local channel_records={}
    for channel in s.channels:gmatch('[^;]+') do
        need(channel:match('^[^|]+|[^|]*|[01]$') and not channel:find('%z'),'Invalid channel record')
        channel_records[#channel_records+1]=channel
    end
    need(table.concat(channel_records,';')==s.channels,'Invalid channel separators')
    s.prefs=s.prefs or {}; s.files=s.files or {}
    need(type(s.prefs)=='table' and type(s.files)=='table','Invalid optional fields')
    for key,v in pairs(s.prefs) do
        need(safe[key] and (type(v)=='string' or type(v)=='number' or type(v)=='boolean'),'Unsafe preference')
        need(type(v)~='string' or (#v<=1024 and not v:find('%z')),'Invalid preference value')
    end
    local files,bytes,messages=0,0,0
    for path,data in pairs(s.files) do
        need(path_ok(path) and type(data)=='string','Unsafe file path')
        files=files+1; bytes=bytes+#data
        need(files<=258 and bytes<=400*1024,'Too much file data')
        if path=='/fs/dm_history.json' or path=='/fs/channel_backup.json' then
            messages=messages+history_count(path,data)
        end
    end
    return {contacts=count,channels=#channel_records,files=files,bytes=bytes,messages=messages,
        wrapped=s.identity:byte(1)==1}
end
function M.create(pass,opts,progress)
    opts=opts or {}; progress=progress or function() end
    need(ez.storage.is_sd_available(),'Insert an SD card')
    need(not (ez.identity.backup_status().pending or ''):match('%S'),'Finish pending restore first')
    progress('Collecting',10)
    local state=capture(opts); M.validate(state)
    local created=math.max(0,os.time())
    local label=(ez.mesh.get_node_name() or 'device'):gsub('[^A-Za-z0-9_-]','_'):sub(1,16)
    progress('Encrypting',35)
    local blob=fmt.seal(state,pass,created,label)
    local suffix=ez.crypto.bytes_to_hex(assert(ez.crypto.random_bytes(4)))
    local path=root..created..'-'..label..'-'..suffix..'.ezbkp'
    mkdirs(path); need(not ez.storage.exists(path) and not ez.storage.exists(path..'.tmp'),'Backup filename collision')
    progress('Writing',65); write(path..'.tmp',blob)
    progress('Verifying',80)
    local verified=fmt.open(read(path..'.tmp'),pass)
    need(fmt.encode(verified)==fmt.encode(state),'Backup verification failed')
    need(ez.storage.rename(path..'.tmp',path),'Cannot publish backup')
    progress('Complete',100)
    return path
end
function M.inspect(path,pass)
    need(type(path)=='string' and path:match('^/sd/backups/[A-Za-z0-9_-]+%.ezbkp$'),'Choose a backup from /sd/backups')
    local s,meta=fmt.open(read(path),pass)
    return s,M.validate(s),meta
end
function M.list()
    local out={}
    for _,e in ipairs(ez.storage.list_dir('/sd/backups') or {}) do
        if not e.is_dir and e.name:match('^[A-Za-z0-9_-]+%.ezbkp$') then out[#out+1]=root..e.name end
    end
    table.sort(out); return out
end
function M.retire(path,pass)
    local s=M.inspect(path,pass)
    need(s.identity==ez.identity.backup_record(),'Backup identity no longer matches this device')
    need(ez.identity.backup_control('retire'),'Could not persist retirement')
    return true
end
-- Idempotent restore journal: interrupted writes keep RF disabled after reboot.
-- The encrypted source and passphrase are required to retry. No secret goes in NVS journal.
function M.restore(path,pass,keep,progress)
    keep=keep==true
    progress=progress or function() end
    local s=M.inspect(path,pass)
    local status=ez.identity.backup_status()
    if status.pending and status.pending~='' then
        need(status.pending==path and status.keep==keep,'Resume the pending backup with its original identity choice')
    end
    progress('Stopping radio',10)
    need(ez.identity.backup_control('begin',path,keep),'Cannot create restore journal')
    M.applying=true
    local previous_loop = _G.main_loop
    _G.main_loop = function() end
    local ok, err = pcall(function()
        progress('Restoring contacts',25)
        need(require('services.contacts').restore_backup(s.contacts),'Contact restore failed; retry this backup')
        local function pref(k,v)
            ez.storage.set_pref(k,v)
            need(ez.storage.get_pref(k,nil)==v,'Preference write failed: '..k)
        end
        pref('joined_channels',s.channels)
        for k,v in pairs(s.prefs) do pref(k,v) end
        progress('Restoring files',50)
        for path,data in pairs(s.files) do
            mkdirs(path)
            write(path..'.bkp-tmp',data)
            -- Keep the previous file until verified staging is ready. A retry can
            -- replace either interrupted step; no plaintext key material is staged.
            if ez.storage.exists(path) then
                if ez.storage.exists(path..'.bkp-old') then need(ez.storage.remove(path..'.bkp-old'),'Cannot remove stale rollback file') end
                need(ez.storage.rename(path,path..'.bkp-old'),'Cannot retain previous file')
            end
            need(ez.storage.rename(path..'.bkp-tmp',path),'Cannot install restored file')
        end
        progress('Restoring identity',85)
        if not keep then need(ez.identity.stage_backup(s.identity),'Cannot stage identity') end
        need(ez.identity.backup_control('finish'),'Could not finish restore journal')
        progress('Reboot required',100)
        -- Caller reboots immediately; RAM histories must not overwrite restored files.
        ez.system.restart()
    end)
    _G.main_loop = previous_loop
    M.applying=false
    need(ok, err)
    return true
end
return M
