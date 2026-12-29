// ez.remote module: remote control over WiFi (issue #320).
//
// The USB remote needs no bindings. These control the WiFi listener in
// src/remote/wifi_remote.cpp. Every call that changes security state
// (enable, pairing, host list) errors while a command that arrived over
// WiFi is running, so a session cannot widen its own access.

#include "remote_bindings.h"
#include "../lua_bindings.h"
#include "../../remote/remote_control.h"
#include "../../remote/wifi_remote.h"

#include <WiFi.h>

// @module ez.remote
// @brief Remote control over WiFi: listener, pairing, paired hosts
// @description
// Runs the USB remote-control protocol over TCP port 5003 on the LAN,
// encrypted and limited to paired hosts. Off at boot; only the device
// turns it on. Settings > Remote control is the UI; tools/remote/
// ez_remote.py --ip / --pair is the host side.
// @end

namespace remote_bindings {
namespace {

int refuseFromWifi(lua_State* L) {
    return luaL_error(L, "not allowed from a WiFi remote session");
}

#define GUARD() if (RemoteControl::instance().inWifiCommand()) return refuseFromWifi(L)

// @lua ez.remote.wifi_enable(on, idle_minutes) -> boolean, string|nil
// @brief Start or stop the WiFi listener
// @param on  true to listen, false to stop
// @param idle_minutes  Auto-off after this many minutes without a request (default 30)
// @return true on success; false and a reason when WiFi is down or the identity is locked
LUA_FUNCTION(l_wifi_enable) {
    GUARD();
    bool on = lua_toboolean(L, 1);
    WifiRemote& w = WifiRemote::instance();
    if (!on) {
        w.disable("off");
        lua_pushboolean(L, 1);
        return 1;
    }
    const char* err = nullptr;
    bool ok = w.enable((uint32_t)luaL_optintegerdefault(L, 2, 30), &err);
    lua_pushboolean(L, ok);
    if (ok) return 1;
    lua_pushstring(L, err ? err : "failed");
    return 2;
}

// @lua ez.remote.wifi_active() -> boolean
// @brief True while the listener is on (cheap; used by the status bar)
LUA_FUNCTION(l_wifi_active) {
    lua_pushboolean(L, WifiRemote::instance().enabled());
    return 1;
}

// @lua ez.remote.wifi_status() -> table
// @brief Listener state
// @return { enabled, ip, port, client, client_ip, pairing, pair_code, idle_min, idle_left_s, hosts }
LUA_FUNCTION(l_wifi_status) {
    WifiRemote& w = WifiRemote::instance();
    lua_newtable(L);
    lua_pushboolean(L, w.enabled());
    lua_setfield(L, -2, "enabled");
    lua_pushstring(L, w.enabled() ? WiFi.localIP().toString().c_str() : "");
    lua_setfield(L, -2, "ip");
    lua_pushinteger(L, ezremote::kPort);
    lua_setfield(L, -2, "port");
    lua_pushboolean(L, w.sessionActive());
    lua_setfield(L, -2, "client");
    lua_pushstring(L, w.clientIp());
    lua_setfield(L, -2, "client_ip");
    lua_pushboolean(L, w.pairWindowOpen());
    lua_setfield(L, -2, "pairing");
    uint32_t code;
    if (w.pairPending(code)) {
        char buf[8];
        snprintf(buf, sizeof(buf), "%06u", (unsigned)code);
        lua_pushstring(L, buf);
        lua_setfield(L, -2, "pair_code");
    }
    lua_pushinteger(L, w.idleMinutes());
    lua_setfield(L, -2, "idle_min");
    lua_pushinteger(L, w.idleLeftMs() / 1000);
    lua_setfield(L, -2, "idle_left_s");
    lua_pushinteger(L, w.hosts().count());
    lua_setfield(L, -2, "hosts");
    return 1;
}

// @lua ez.remote.wifi_pair(open) -> nil
// @brief Open (120 s) or close the pairing window
// @param open  true to accept one pair request, false to close
LUA_FUNCTION(l_wifi_pair) {
    GUARD();
    if (lua_toboolean(L, 1)) WifiRemote::instance().openPairWindow(120000);
    else WifiRemote::instance().closePairWindow();
    return 0;
}

// @lua ez.remote.wifi_pair_decide(accept) -> nil
// @brief Accept or reject the pending pair request
// @param accept  true stores the host key
LUA_FUNCTION(l_wifi_pair_decide) {
    GUARD();
    WifiRemote::instance().pairDecide(lua_toboolean(L, 1));
    return 0;
}

// @lua ez.remote.wifi_hosts() -> table
// @brief Paired host keys as fingerprints
// @return Array of { fp = first 8 bytes of the host public key, hex }
LUA_FUNCTION(l_wifi_hosts) {
    const ezremote::HostList& h = WifiRemote::instance().hosts();
    lua_newtable(L);
    for (size_t i = 0; i < h.count(); i++) {
        char fp[17];
        for (int j = 0; j < 8; j++) snprintf(fp + 2 * j, 3, "%02x", h.at(i)[j]);
        lua_newtable(L);
        lua_pushstring(L, fp);
        lua_setfield(L, -2, "fp");
        lua_rawseti(L, -2, (lua_Integer)i + 1);
    }
    return 1;
}

// @lua ez.remote.wifi_forget(index) -> boolean
// @brief Remove a paired host (1-based index from wifi_hosts)
// @param index  Host index
LUA_FUNCTION(l_wifi_forget) {
    GUARD();
    lua_Integer i = luaL_checkinteger(L, 1);
    lua_pushboolean(L, i >= 1 && WifiRemote::instance().forgetHost((size_t)(i - 1)));
    return 1;
}

}  // namespace

// @bus remote/changed
// @brief The WiFi listener or its session changed state
// @payload { enabled: bool, client: bool, reason: string }
// reason is one of enabled, off, idle, wifi, network, connected,
// disconnected, paired, pair_rejected.

// @bus remote/pair_request
// @brief A host asked to pair; show the code and ask the user
// @payload { code: string }

// @lua ez.remote.set_session_locked(locked) -> nil
// @brief Tell the remote-control protocol whether the lockscreen is up
// @description While locked, USB and WiFi remote commands other than
// PING, SCREEN_INFO and UNLOCK are refused. services/lockscreen calls
// this; it starts locked when a lockscreen mode is saved. A WiFi session
// may lock but not unlock.
// @param locked  true while the session lockscreen is engaged
LUA_FUNCTION(l_set_session_locked) {
    bool locked = lua_toboolean(L, 1);
    if (!locked) GUARD();
    RemoteControl::instance().setSessionLocked(locked);
    return 0;
}

void registerBindings(lua_State* L) {
    static const luaL_Reg funcs[] = {
        {"wifi_enable", l_wifi_enable},
        {"wifi_active", l_wifi_active},
        {"wifi_status", l_wifi_status},
        {"wifi_pair", l_wifi_pair},
        {"wifi_pair_decide", l_wifi_pair_decide},
        {"wifi_hosts", l_wifi_hosts},
        {"wifi_forget", l_wifi_forget},
        {"set_session_locked", l_set_session_locked},
        {nullptr, nullptr},
    };
    lua_register_module(L, "remote", funcs);
}

}  // namespace remote_bindings
