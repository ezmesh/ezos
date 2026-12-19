"""Map preference round trips, including colliding archive keys."""


def test_archive_views(device):
    result = device.lua_exec("""
        local prefs = require('util.map_prefs')
        local a = '/sd/maps/ez_test_Aa.tdmap'
        local b = '/sd/maps/ez_test_BB.tdmap'
        -- Aa and BB collide in the key hash; both full paths must survive.
        local hash = 5381
        for i = 1, #a do hash = (hash * 33 + a:byte(i)) & 0xffffffff end
        local key = string.format('map_v_%08x', hash)
        local old = ez.storage.get_pref(key, nil)
        local ok, err = pcall(function()
            assert(#prefs.DEFAULT_KEY <= 15)
            assert(prefs.set_view(a, '52.100000,5.300000,6'))
            assert(prefs.set_view(b, '48.000000,2.000000,9'))
            package.loaded['util.map_prefs'] = nil
            prefs = require('util.map_prefs')
            assert(prefs.get_view(a) == '52.100000,5.300000,6')
            assert(prefs.get_view(b) == '48.000000,2.000000,9')
        end)
        if old ~= nil then ez.storage.set_pref(key, old)
        else ez.storage.remove_pref(key) end
        return {ok = ok, err = tostring(err)}
    """)
    assert result['ok'], result['err']
