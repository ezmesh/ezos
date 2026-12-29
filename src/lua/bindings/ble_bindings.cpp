// ez.ble module bindings (issue #258): the Bluetooth LE companion link.
// Transport only; services/ble_companion speaks the protocol on top.

#include "../lua_bindings.h"
#include "../../hardware/ble_link.h"

// @module ez.ble
// @brief Bluetooth LE link for the MeshCore phone apps
// @description
// A BLE peripheral with the upstream MeshCore companion service (Nordic
// UART-style UUIDs 6E400001/2/3-B5A3-F393-E0A9-E50E24DCCA9E). Frames are
// whole companion frames: one write from the app is one frame, one
// notification to the app is one frame. Both characteristics require an
// encrypted, authenticated (passkey) link. New phones pair only while
// ez.ble.pair_window() is open; the passkey is random per attempt and
// shown on screen. The stack only runs between enable() and
// disable(). Bus events: `ble/state`, `ble/passkey`, `ble/pair_failed`,
// `ble/rx`. Use services/ble_companion rather than this module directly.
// @end

// @lua ez.ble.enable(name, min_free?) -> boolean, string?
// @brief Start the BLE stack and advertise as "MeshCore-<name>"
// @description Fails with "restart" when Bluetooth was off at boot: the
// controller memory is returned to the heap then, and the device must
// restart with pref ble_on = "1".
// @param name Node name used in the advertised name
// @param min_free Optional internal heap (bytes) that must be free before
// starting; default 40960. The stack itself takes ~30 KB.
// @return true, or false and a reason ("restart", "init", "gatt", "memory")
// @example
// local ok, err = ez.ble.enable(ez.mesh.get_node_name())
// @end
LUA_FUNCTION(l_ble_enable) {
    const char* name = luaL_optstring(L, 1, "");
    const char* err = nullptr;
    lua_Integer minFree = luaL_optinteger(L, 2, 0);
    if (minFree < 0) minFree = 0;
    bool ok = ble_link::enable(name, &err, (size_t)minFree);
    lua_pushboolean(L, ok);
    if (ok) return 1;
    lua_pushstring(L, err ? err : "error");
    return 2;
}

// @lua ez.ble.disable()
// @brief Stop advertising, drop any connection and shut the stack down
// @example
// ez.ble.disable()
// @end
LUA_FUNCTION(l_ble_disable) {
    ble_link::disable();
    return 0;
}

// @lua ez.ble.available() -> boolean
// @brief True when enable() can work without a restart
// @description The BLE controller memory is kept at boot only when pref
// ble_on was "1".
// @example
// if not ez.ble.available() then print("restart needed") end
// @end
LUA_FUNCTION(l_ble_available) {
    lua_pushboolean(L, ble_link::available());
    return 1;
}

// @lua ez.ble.status() -> table
// @brief Link state, passkey, peer and counters
// @return { enabled, state ("off"/"idle"/"advertising"/"connected"/"secured"),
// passkey (6-digit string while a phone is pairing, else nil),
// pair_window_s (seconds left in the pairing window, 0 = closed),
// peer (address or nil), rx, tx, tx_drop, rx_drop, connects }
// @example
// local s = ez.ble.status(); print(s.state, s.passkey)
// @end
LUA_FUNCTION(l_ble_status) {
    lua_newtable(L);
    lua_pushboolean(L, ble_link::enabled());
    lua_setfield(L, -2, "enabled");
    lua_pushstring(L, ble_link::stateName());
    lua_setfield(L, -2, "state");
    if (ble_link::passkey()) {
        char pk[8];
        snprintf(pk, sizeof(pk), "%06u", (unsigned)ble_link::passkey());
        lua_pushstring(L, pk);
        lua_setfield(L, -2, "passkey");
    }
    lua_pushinteger(L, (lua_Integer)((ble_link::pairWindowLeftMs() + 999) / 1000));
    lua_setfield(L, -2, "pair_window_s");
    const char* peer = ble_link::peerAddr();
    if (peer && peer[0]) {
        lua_pushstring(L, peer);
        lua_setfield(L, -2, "peer");
    }
    ble_link::Stats st = ble_link::stats();
    lua_pushinteger(L, st.rx); lua_setfield(L, -2, "rx");
    lua_pushinteger(L, st.tx); lua_setfield(L, -2, "tx");
    lua_pushinteger(L, st.txDrop); lua_setfield(L, -2, "tx_drop");
    lua_pushinteger(L, st.rxDrop); lua_setfield(L, -2, "rx_drop");
    lua_pushinteger(L, st.connects); lua_setfield(L, -2, "connects");
    return 1;
}

// @lua ez.ble.send(frame) -> boolean
// @brief Queue one companion frame (<= 172 bytes) for the connected app
// @description Only works on a secured link with notifications enabled.
// Frames go out at least 60 ms apart, as upstream does.
// @param frame Binary string
// @return false when not secured, not subscribed, too long or the queue is full
// @example
// ez.ble.send(ez.companion.ok())
// @end
LUA_FUNCTION(l_ble_send) {
    size_t n = 0;
    const char* data = luaL_checklstring(L, 1, &n);
    lua_pushboolean(L, ble_link::send((const uint8_t*)data, n));
    return 1;
}

// @lua ez.ble.recv() -> string|nil
// @brief Pop one frame written by the app
// @description Drain until nil after each `ble/rx` event; that re-arms it.
// @example
// local f = ez.ble.recv()
// while f do handle(f); f = ez.ble.recv() end
// @end
LUA_FUNCTION(l_ble_recv) {
    uint8_t buf[ble_link::kMaxFrame];
    size_t n = ble_link::recv(buf, sizeof(buf));
    if (n == 0) { lua_pushnil(L); return 1; }
    lua_pushlstring(L, (const char*)buf, n);
    return 1;
}

// @lua ez.ble.bonds() -> table
// @brief Bonded (paired) devices as address strings
// @description Empty while Bluetooth is off.
// @example
// for _, a in ipairs(ez.ble.bonds()) do print(a) end
// @end
LUA_FUNCTION(l_ble_bonds) {
    char addrs[8][18];
    int n = ble_link::bonds(addrs, 8);
    lua_createtable(L, n, 0);
    for (int i = 0; i < n; i++) {
        lua_pushstring(L, addrs[i]);
        lua_rawseti(L, -2, i + 1);
    }
    return 1;
}

// @lua ez.ble.forget(addr) -> boolean
// @brief Delete the bond with a device (it must pair again)
// @param addr Address as returned by bonds()
// @example
// ez.ble.forget(ez.ble.bonds()[1])
// @end
LUA_FUNCTION(l_ble_forget) {
    lua_pushboolean(L, ble_link::forget(luaL_checkstring(L, 1)));
    return 1;
}

// @lua ez.ble.pair_window(seconds) -> nil
// @brief Allow a new phone to pair for `seconds` (0 closes the window)
// @description Outside the window only already bonded phones can connect.
// Each pairing attempt shows a new random passkey (`ble/passkey`); three
// failed attempts close the window early.
// @param seconds 0..600
// @example
// ez.ble.pair_window(120)
// @end
LUA_FUNCTION(l_ble_pair_window) {
    lua_Integer secs = luaL_checkinteger(L, 1);
    if (secs < 0) secs = 0;
    if (secs > 600) secs = 600;
    ble_link::openPairWindow((uint32_t)secs * 1000);
    return 0;
}

// @lua ez.ble.disconnect()
// @brief Drop the current connection
// @example
// ez.ble.disconnect()
// @end
LUA_FUNCTION(l_ble_disconnect) {
    ble_link::disconnect();
    return 0;
}

// @bus ble/state
// @brief The BLE link state changed
// @payload state name: "off", "idle", "advertising", "connected" or "secured"

// @bus ble/passkey
// @brief A phone is pairing: show this 6-digit passkey
// @payload passkey string

// @bus ble/pair_failed
// @brief Pairing or encryption with the connected phone failed
// @payload "" after a failed attempt, "closed" when a phone tried to pair
// while the pairing window was closed

// @bus ble/rx
// @brief Frames from the app are waiting; drain with ez.ble.recv()
// @payload ""

static const luaL_Reg ble_funcs[] = {
    {"enable",     l_ble_enable},
    {"disable",    l_ble_disable},
    {"available",  l_ble_available},
    {"status",     l_ble_status},
    {"send",       l_ble_send},
    {"recv",       l_ble_recv},
    {"bonds",      l_ble_bonds},
    {"forget",     l_ble_forget},
    {"disconnect", l_ble_disconnect},
    {"pair_window", l_ble_pair_window},
    {nullptr, nullptr}
};

void registerBleModule(lua_State* L) {
    lua_register_module(L, "ble", ble_funcs);
}
