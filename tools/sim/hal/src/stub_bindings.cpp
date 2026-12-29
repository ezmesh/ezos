// Lua modules for hardware the simulator does not have: WiFi, raw
// sockets, ESP-NOW, Bluetooth, audio / voice, HTTP and OTA. They replace
// the firmware's wifi/net/espnow/ble/audio/http/ota binding files.
//
// Each module answers like a device whose hardware is absent or off:
// is_*/has_* return false, status getters return "off" style values, and
// every other call returns nil plus "<module>.<name>: not available in the
// simulator" (logged once per function). Functions the firmware does not
// list here still resolve through the module's __index, so Lua written
// against a newer firmware fails softly instead of raising.
#include <Arduino.h>
#include <cstring>
#include <set>
#include <string>
#include "lua/lua_bindings.h"
#include "lua/bindings/http_bindings.h"
#include "lua/bindings/ota_bindings.h"
#include "remote/wifi_remote.h"
#include "sim_demo.h"

namespace {

constexpr const char* kUnavailable = "not available in the simulator";

int unavailable(lua_State* L) {
    const char* name = lua_tostring(L, lua_upvalueindex(1));
    static std::set<std::string> warned;
    if (warned.insert(name).second) Serial.printf("[sim] %s: %s\n", name, kUnavailable);
    lua_pushnil(L);
    lua_pushfstring(L, "%s: %s", name, kUnavailable);
    return 2;
}

int returnFalse(lua_State* L) { lua_pushboolean(L, 0); return 1; }
// ez.audio.preload succeeds so UI-sound setup stays quiet; playing is a no-op.
int returnTrue(lua_State* L) { lua_pushboolean(L, 1); return 1; }
int returnZero(lua_State* L) { lua_pushinteger(L, 0); return 1; }
int returnEmptyString(lua_State* L) { lua_pushliteral(L, ""); return 1; }
int returnEmptyTable(lua_State* L) { lua_newtable(L); return 1; }
int returnNothing(lua_State*) { return 0; }

// Pushes the stub for "module.name" (the full name is its upvalue).
void pushStub(lua_State* L, const char* module, const char* name) {
    lua_pushfstring(L, "ez.%s.%s", module, name);
    lua_pushcclosure(L, unavailable, 1);
}

// __index(t, key): a stub for any name, cached in the table.
int indexStub(lua_State* L) {
    const char* module = lua_tostring(L, lua_upvalueindex(1));
    const char* key = lua_tostring(L, 2);
    if (!key) return 0;
    pushStub(L, module, key);
    lua_pushvalue(L, -1);
    lua_setfield(L, 1, key);
    return 1;
}

struct Fixed {
    const char* name;
    lua_CFunction fn;
};

// Creates ez.<module> with the given fixed answers; everything else is a stub.
void registerStubModule(lua_State* L, const char* module, const Fixed* fixed) {
    lua_getglobal(L, "ez");
    lua_newtable(L);
    for (const Fixed* f = fixed; f && f->name; f++) {
        lua_pushcfunction(L, f->fn);
        lua_setfield(L, -2, f->name);
    }
    lua_newtable(L);
    lua_pushstring(L, module);
    lua_pushcclosure(L, indexStub, 1);
    lua_setfield(L, -2, "__index");
    lua_setmetatable(L, -2);
    lua_setfield(L, -2, module);
    lua_pop(L, 1);
}

int wifiStatus(lua_State* L) { lua_pushliteral(L, "disconnected"); return 1; }

// Status getters that return tables: the shape of the device's answer
// with the hardware off, so callers can index fields without nil checks.
void setTableFn(lua_State* L, const char* module, const char* name, const char* body) {
    std::string src = std::string("ez.") + module + "." + name + " = function() return " + body + " end";
    if (luaL_dostring(L, src.c_str()) != LUA_OK) {
        Serial.printf("[sim] stub %s.%s: %s\n", module, name, lua_tostring(L, -1));
        lua_pop(L, 1);
    }
}

}  // namespace

void registerWifiModule(lua_State* L) {
    // Demo world: report a connection to a fictional network. Calls that
    // would use it (HTTP, sockets) still fail as not available.
    static const Fixed demo[] = {
        {"is_connected", [](lua_State* L) { lua_pushboolean(L, 1); return 1; }},
        {"is_enabled", [](lua_State* L) { lua_pushboolean(L, 1); return 1; }},
        {"is_ap_active", returnFalse},
        {"get_status", [](lua_State* L) { lua_pushliteral(L, "connected"); return 1; }},
        {"get_ip", [](lua_State* L) { lua_pushliteral(L, "192.168.4.20"); return 1; }},
        {"get_ssid", [](lua_State* L) { lua_pushliteral(L, "ezOS-Demo"); return 1; }},
        {"get_rssi", [](lua_State* L) { lua_pushinteger(L, -58); return 1; }},
        {"get_ap_client_count", returnZero}, {"disconnect", returnNothing},
        {"scan_results", returnEmptyTable}, {nullptr, nullptr}};
    if (sim::demo::enabled()) { registerStubModule(L, "wifi", demo); return; }
    static const Fixed f[] = {
        {"is_connected", returnFalse}, {"is_enabled", returnFalse}, {"is_ap_active", returnFalse},
        {"get_status", wifiStatus}, {"get_ip", returnEmptyString}, {"get_ssid", returnEmptyString},
        {"get_rssi", returnZero}, {"get_ap_client_count", returnZero}, {"disconnect", returnNothing},
        {"scan_results", returnEmptyTable}, {nullptr, nullptr}};
    registerStubModule(L, "wifi", f);
}

void registerNetModule(lua_State* L) { registerStubModule(L, "net", nullptr); }

void registerEspNowModule(lua_State* L) {
    static const Fixed f[] = {{"is_active", returnFalse}, {"stop", returnNothing}, {nullptr, nullptr}};
    registerStubModule(L, "espnow", f);
    setTableFn(L, "espnow", "status",
               "{active=false, channel=0, mac='', sta='', tx=0, tx_ok=0, tx_fail=0, inflight=0, rx=0,"
               " drops=0, max_len=0}");
}

void registerBleModule(lua_State* L) {
    static const Fixed f[] = {{"available", returnFalse}, {"disable", returnNothing},
                              {"bonds", returnEmptyTable}, {nullptr, nullptr}};
    registerStubModule(L, "ble", f);
    setTableFn(L, "ble", "status",
               "{enabled=false, state='off', pair_window_s=0, rx=0, tx=0, tx_drop=0, rx_drop=0, connects=0}");
}

void registerAudioModule(lua_State* L) {
    static const Fixed audio[] = {
        {"is_playing", returnFalse}, {"is_recording", returnFalse}, {"mic_available", returnFalse},
        {"get_volume", returnZero}, {"set_volume", returnNothing}, {"stop", returnNothing},
        {"stop_record", returnNothing}, {"beep", returnNothing}, {"play_tone", returnNothing},
        {"unload", returnNothing}, {"preload", returnTrue}, {"play_preloaded", returnFalse},
        {"play_preloaded_async", returnFalse}, {nullptr, nullptr}};
    registerStubModule(L, "audio", audio);
    static const Fixed voice[] = {{"rx_reset", returnNothing}, {"tx_stop", returnNothing},
                                  {nullptr, nullptr}};
    registerStubModule(L, "voice", voice);
}

// The synth bindings (real) drive the audio task through these.
extern "C" void ezAudioEnsureTask() {}
extern "C" void ezAudioSetSynthMode() {}
extern "C" void ezAudioSetOffMode() {}

namespace http_bindings {
void registerBindings(lua_State* L) { registerStubModule(L, "http", nullptr); }
void update(lua_State*) {}
void shutdown() {}
}  // namespace http_bindings

namespace ota_bindings {
void registerBindings(lua_State* L) {
    static const Fixed f[] = {{"signing_pubkey", returnNothing}, {"version_floor", returnNothing},
                              {"image_state", returnNothing}, {"mark_valid", returnNothing},
                              {"pending_partition", returnNothing}, {nullptr, nullptr}};
    registerStubModule(L, "ota", f);
    setTableFn(L, "ota", "dev_server_status", "{running=false, port=0, token='', ip='', in_progress=false, bytes_received=0, last_result=0, last_error=''}");
    setTableFn(L, "ota", "running_partition", "'app0'");
}
void update() {}
void shutdown() {}
}  // namespace ota_bindings

// ---- WiFi remote: never enabled ----------------------------------------------

WifiRemote& WifiRemote::instance() {
    static WifiRemote w;
    return w;
}
bool WifiRemote::enable(uint32_t, const char** err) {
    if (err) *err = "WiFi remote is not available in the simulator (use --remote-pty)";
    return false;
}
void WifiRemote::disable(const char*) {}
uint32_t WifiRemote::idleLeftMs() const { return 0; }
void WifiRemote::openPairWindow(uint32_t) {}
void WifiRemote::closePairWindow() {}
bool WifiRemote::pairWindowOpen() const { return false; }
bool WifiRemote::pairPending(uint32_t&) const { return false; }
void WifiRemote::pairDecide(bool) {}
bool WifiRemote::forgetHost(size_t) { return false; }
void WifiRemote::service() {}
bool WifiRemote::nextByte(uint8_t&) { return false; }
void WifiRemote::queueResponse(uint8_t, const uint8_t*, uint32_t) {}
bool WifiRemote::busy() const { return false; }
void WifiRemote::loadHosts() { _hostsLoaded = true; }
