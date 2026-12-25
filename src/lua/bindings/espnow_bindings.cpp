// ez.espnow module bindings (issue #336)
//
// Raw ESP-NOW frames for the local_link service. This layer does no
// authentication or encryption: every frame is untrusted until the Lua
// session layer (services/local_link) has verified its AES-GCM tag.
//
// Frames arrive on the WiFi task. The receive callback copies them into
// a fixed ring in PSRAM under a spinlock; Lua drains it with recv(). The
// main-loop pump posts one `espnow/rx` bus message when the ring goes
// from empty to non-empty, so no Lua timer polls while nothing arrives.

#include "espnow_bindings.h"
#include "../lua_bindings.h"
#include "bus_bindings.h"
#include <Arduino.h>
#include <WiFi.h>
#include <esp_wifi.h>
#include <esp_now.h>
#include <esp_heap_caps.h>
#include <string.h>
#include <atomic>

// @module ez.espnow
// @brief Raw ESP-NOW frames between nearby ESP32 devices
// @description
// Sends and receives ESP-NOW (v2, up to 1470 bytes) frames over the
// WiFi radio, without an access point. start() powers the radio up in
// station mode if it was off; stop() turns it off again when nothing
// else uses it. While a station connection is up ESP-NOW must use the
// access point's channel. Frames are not authenticated: use
// services/local_link, which encrypts with the contact's shared secret.
// @end

namespace {

constexpr int kSlots = 32;
constexpr int kMaxLen = ESP_NOW_MAX_DATA_LEN_V2;
constexpr int kMaxPeers = 16;   // unicast peers we register (IDF max 20)

struct Slot {
    uint16_t len;
    int8_t rssi;
    uint8_t mac[6];
    uint8_t data[kMaxLen];
};

Slot* s_ring = nullptr;
volatile int s_head = 0;   // next write
volatile int s_tail = 0;   // next read
portMUX_TYPE s_mux = portMUX_INITIALIZER_UNLOCKED;

bool s_active = false;
bool s_radioOurs = false;   // start() powered the radio up
bool s_posted = false;      // espnow/rx posted, not yet drained
volatile uint32_t s_rx = 0, s_drop = 0, s_txOk = 0, s_txFail = 0;
// Frames handed to esp_now_send() whose send callback has not run yet.
// Incremented on the loop task, decremented in the WiFi task's send
// callback, so it must be atomic: a plain volatile ++/-- pair can lose an
// update and leave the count stuck above zero, which local_link reads as
// "busy" forever.
std::atomic<int32_t> s_inflight{0};

// Decrement s_inflight without going below zero (a callback that lands
// after stop() reset the count must not make it negative).
void inflightDec() {
    int32_t cur = s_inflight.load();
    while (cur > 0 && !s_inflight.compare_exchange_weak(cur, cur - 1)) {}
}
uint32_t s_tx = 0;

uint8_t s_peers[kMaxPeers][6];
uint32_t s_peerUsed[kMaxPeers];
int s_peerCount = 0;

const uint8_t kBroadcast[6] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};

void onRecv(const esp_now_recv_info_t* info, const uint8_t* data, int len) {
    if (!s_ring || len <= 0 || len > kMaxLen) return;
    portENTER_CRITICAL(&s_mux);
    int next = (s_head + 1) % kSlots;
    if (next == s_tail) {
        s_drop++;
    } else {
        Slot& s = s_ring[s_head];
        s.len = (uint16_t)len;
        s.rssi = info->rx_ctrl ? (int8_t)info->rx_ctrl->rssi : 0;
        memcpy(s.mac, info->src_addr, 6);
        memcpy(s.data, data, len);
        s_head = next;
        s_rx++;
    }
    portEXIT_CRITICAL(&s_mux);
}

void onSent(const esp_now_send_info_t*, esp_now_send_status_t status) {
    if (status == ESP_NOW_SEND_SUCCESS) s_txOk++; else s_txFail++;
    inflightDec();
}

bool ensurePeer(const uint8_t* mac) {
    if (esp_now_is_peer_exist(mac)) {
        for (int i = 0; i < s_peerCount; i++)
            if (!memcmp(s_peers[i], mac, 6)) s_peerUsed[i] = millis();
        return true;
    }
    int slot = s_peerCount;
    if (s_peerCount >= kMaxPeers) {
        slot = 0;
        for (int i = 1; i < kMaxPeers; i++)
            if (s_peerUsed[i] < s_peerUsed[slot]) slot = i;
        esp_now_del_peer(s_peers[slot]);
    } else {
        s_peerCount++;
    }
    esp_now_peer_info_t p = {};
    memcpy(p.peer_addr, mac, 6);
    p.channel = 0;              // current channel
    p.ifidx = WIFI_IF_STA;
    p.encrypt = false;
    if (esp_now_add_peer(&p) != ESP_OK) {
        if (slot == s_peerCount - 1) s_peerCount--;
        return false;
    }
    memcpy(s_peers[slot], mac, 6);
    s_peerUsed[slot] = millis();
    return true;
}

bool parseMac(lua_State* L, int idx, uint8_t* out) {
    if (lua_isnoneornil(L, idx)) { memcpy(out, kBroadcast, 6); return true; }
    size_t n = 0;
    const char* s = luaL_checklstring(L, idx, &n);
    if (n != 6) return false;
    memcpy(out, s, 6);
    return true;
}

uint8_t currentChannel() {
    uint8_t ch = 0;
    wifi_second_chan_t sec;
    if (esp_wifi_get_channel(&ch, &sec) != ESP_OK) return 0;
    return ch;
}

}  // namespace

namespace espnow_link {

bool active() { return s_active; }

void shutdown() {
    if (!s_active) return;
    esp_now_unregister_recv_cb();
    esp_now_unregister_send_cb();
    esp_now_deinit();
    s_active = false;
    s_peerCount = 0;
    s_inflight.store(0);
    portENTER_CRITICAL(&s_mux);
    s_head = s_tail = 0;
    portEXIT_CRITICAL(&s_mux);
    s_posted = false;
    Serial.println("[ESPNOW] stopped");
}

void pump() {
    if (!s_active || s_posted || s_head == s_tail) return;
    s_posted = true;
    MessageBus::instance().post("espnow/rx", "");
}

}  // namespace espnow_link

// @lua ez.espnow.start(channel?) -> boolean, string?
// @brief Start ESP-NOW, powering the WiFi radio up if needed
// @description Powers the radio up in station mode when it is off and
// initialises ESP-NOW (v2 frames, up to 1470 bytes). When the station is
// connected (or connecting) the access point's channel is kept and
// `channel` is ignored; otherwise the radio moves to `channel` (default
// 1). Calling start() while active only changes the channel. Keeps the
// radio on (and light sleep off) until stop().
// @param channel WiFi channel 1..13 (default 1, ignored while connected)
// @return true on success, or false and an error string
// @example
// if ez.espnow.start(1) then print(ez.espnow.status().channel) end
// @end
LUA_FUNCTION(l_espnow_start) {
    int ch = (int)luaL_optintegerdefault(L, 1, 1);
    if (ch < 1 || ch > 13) ch = 1;
    if (!s_ring) {
        s_ring = (Slot*)heap_caps_malloc(sizeof(Slot) * kSlots,
                                         MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
        if (!s_ring) { lua_pushboolean(L, false); lua_pushstring(L, "no memory"); return 2; }
    }
    if (!s_active) {
        if (wifiRadioEnsureOn()) s_radioOurs = true;
        if (esp_now_init() != ESP_OK) {
            if (s_radioOurs) { wifiRadioOffIfUnused(); s_radioOurs = false; }
            lua_pushboolean(L, false); lua_pushstring(L, "init failed"); return 2;
        }
        esp_now_register_recv_cb(onRecv);
        esp_now_register_send_cb(onSent);
        esp_now_peer_info_t p = {};
        memcpy(p.peer_addr, kBroadcast, 6);
        p.ifidx = WIFI_IF_STA;
        esp_now_add_peer(&p);
        s_active = true;
    }
    wl_status_t st = WiFi.status();
    bool staBusy = (st == WL_CONNECTED);
    if (!staBusy) {
        // A station that is not associated may still be scanning for
        // its AP; set the channel anyway, the scan moves it back.
        esp_wifi_set_channel((uint8_t)ch, WIFI_SECOND_CHAN_NONE);
    }
    Serial.printf("[ESPNOW] active on channel %u%s\n", currentChannel(),
                  staBusy ? " (STA)" : "");
    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.espnow.stop()
// @brief Stop ESP-NOW and power the radio down if start() powered it up
// @description Deinitialises ESP-NOW, drops queued frames and, when
// start() turned the radio on and no station link or soft AP uses it,
// turns the radio off again.
// @example
// ez.espnow.stop()
// @end
LUA_FUNCTION(l_espnow_stop) {
    espnow_link::shutdown();
    if (s_radioOurs) {
        s_radioOurs = false;
        wifiRadioOffIfUnused();
    }
    return 0;
}

// @lua ez.espnow.is_active() -> boolean
// @brief True while ESP-NOW is running
// @example
// if ez.espnow.is_active() then ez.espnow.stop() end
// @end
LUA_FUNCTION(l_espnow_is_active) {
    lua_pushboolean(L, s_active);
    return 1;
}

// @lua ez.espnow.send(mac, data) -> boolean, string?
// @brief Queue one frame to a peer MAC or broadcast
// @description `mac` is the 6-byte binary MAC, or nil for broadcast.
// Unicast frames are retried by the WiFi layer; the peer table keeps
// the 16 most recently used MACs. Returns false with "busy" when the
// driver's queue is full: retry on the next pass.
// @param mac 6-byte binary MAC or nil (broadcast)
// @param data Frame bytes, 1..1470
// @return true when queued, or false and an error string
// @example
// ez.espnow.send(nil, "hello")
// @end
LUA_FUNCTION(l_espnow_send) {
    uint8_t mac[6];
    if (!parseMac(L, 1, mac)) return luaL_error(L, "mac must be 6 bytes");
    size_t n = 0;
    const char* data = luaL_checklstring(L, 2, &n);
    if (!s_active) { lua_pushboolean(L, false); lua_pushstring(L, "inactive"); return 2; }
    if (n == 0 || n > (size_t)kMaxLen) return luaL_error(L, "bad length");
    if (memcmp(mac, kBroadcast, 6) != 0 && !ensurePeer(mac)) {
        lua_pushboolean(L, false); lua_pushstring(L, "peer"); return 2;
    }
    s_inflight.fetch_add(1);
    esp_err_t err = esp_now_send(mac, (const uint8_t*)data, n);
    if (err != ESP_OK) {
        inflightDec();
        lua_pushboolean(L, false);
        lua_pushstring(L, err == ESP_ERR_ESPNOW_NO_MEM ? "busy" : "send failed");
        return 2;
    }
    s_tx++;
    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.espnow.recv() -> string|nil, string, integer
// @brief Take the oldest received frame
// @description Returns the frame bytes, the sender's 6-byte binary MAC
// and the RSSI, or nil when the queue is empty. The data is unverified.
// @return data, mac, rssi
// @example
// local d, mac, rssi = ez.espnow.recv()
// @end
LUA_FUNCTION(l_espnow_recv) {
    if (!s_ring || s_head == s_tail) {
        s_posted = false;
        lua_pushnil(L);
        return 1;
    }
    Slot& s = s_ring[s_tail];
    lua_pushlstring(L, (const char*)s.data, s.len);
    lua_pushlstring(L, (const char*)s.mac, 6);
    lua_pushinteger(L, s.rssi);
    portENTER_CRITICAL(&s_mux);
    s_tail = (s_tail + 1) % kSlots;
    portEXIT_CRITICAL(&s_mux);
    return 3;
}

// @lua ez.espnow.inflight() -> integer
// @brief Frames handed to the driver whose send callback has not run yet
// @description Each queued frame holds an internal-RAM buffer in the WiFi
// driver, so bulk senders should keep this small (local_link stops at 4).
// @return Count of frames in flight
// @example
// if ez.espnow.inflight() < 4 then ez.espnow.send(mac, frame) end
// @end
LUA_FUNCTION(l_espnow_inflight) {
    lua_pushinteger(L, s_inflight.load());
    return 1;
}

// @lua ez.espnow.status() -> table
// @brief Link counters and channel
// @return {active, channel, mac, sta, tx, tx_ok, tx_fail, inflight, rx, drops, max_len}
// @example
// print(ez.espnow.status().channel)
// @end
LUA_FUNCTION(l_espnow_status) {
    lua_newtable(L);
    lua_pushboolean(L, s_active); lua_setfield(L, -2, "active");
    lua_pushinteger(L, s_active ? currentChannel() : 0); lua_setfield(L, -2, "channel");
    uint8_t mac[6] = {0};
    esp_wifi_get_mac(WIFI_IF_STA, mac);
    lua_pushlstring(L, (const char*)mac, 6); lua_setfield(L, -2, "mac");
    lua_pushboolean(L, WiFi.status() == WL_CONNECTED); lua_setfield(L, -2, "sta");
    lua_pushinteger(L, s_tx); lua_setfield(L, -2, "tx");
    lua_pushinteger(L, s_txOk); lua_setfield(L, -2, "tx_ok");
    lua_pushinteger(L, s_txFail); lua_setfield(L, -2, "tx_fail");
    lua_pushinteger(L, s_inflight.load()); lua_setfield(L, -2, "inflight");
    lua_pushinteger(L, s_rx); lua_setfield(L, -2, "rx");
    lua_pushinteger(L, s_drop); lua_setfield(L, -2, "drops");
    lua_pushinteger(L, kMaxLen); lua_setfield(L, -2, "max_len");
    return 1;
}

// @bus espnow/rx
// @brief Frames are waiting in the ESP-NOW queue
// @description Posted once when the queue becomes non-empty; drain it
// with ez.espnow.recv() until nil, which re-arms the post.
// @payload ""

static const luaL_Reg espnow_funcs[] = {
    {"start",     l_espnow_start},
    {"stop",      l_espnow_stop},
    {"is_active", l_espnow_is_active},
    {"send",      l_espnow_send},
    {"recv",      l_espnow_recv},
    {"status",    l_espnow_status},
    {"inflight",  l_espnow_inflight},
    {nullptr, nullptr}
};

void registerEspNowModule(lua_State* L) {
    lua_register_module(L, "espnow", espnow_funcs);
}
