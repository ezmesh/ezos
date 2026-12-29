#include "ble_link.h"

#include <Arduino.h>
#include <esp_heap_caps.h>
#include <esp_random.h>
#include <nvs.h>

#include <cstdio>
#include <cstring>

#include "host/ble_gap.h"
#include "host/ble_hs.h"
#include "host/ble_store.h"
#include "host/util/util.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"

#include "../lua/bindings/bus_bindings.h"

extern "C" void ble_store_config_init(void);

// Arduino's initArduino() hands the BLE controller's static memory back to
// the heap unless bleInUse() returns true; afterwards the controller can
// not start until the next boot. Keep it only when the user has Bluetooth
// switched on (pref ble_on = "1"), so a device with Bluetooth off loses no
// internal RAM. NVS is already initialised when this runs.
static bool s_memKept = false;

extern "C" bool bleInUse(void) {
    nvs_handle_t h;
    bool on = false;
    if (nvs_open("lua_storage", NVS_READONLY, &h) == ESP_OK) {
        char buf[4] = {};
        size_t n = sizeof(buf);
        int8_t i8 = 0;
        int32_t i32 = 0;
        if (nvs_get_str(h, "ble_on", buf, &n) == ESP_OK) on = buf[0] == '1';
        else if (nvs_get_i8(h, "ble_on", &i8) == ESP_OK) on = i8 != 0;
        else if (nvs_get_i32(h, "ble_on", &i32) == ESP_OK) on = i32 != 0;
        nvs_close(h);
    }
    s_memKept = on;
    return on;
}

namespace ble_link {
namespace {

constexpr const char* kNamePrefix = "MeshCore-";
constexpr int kRxSlots = 8;
constexpr int kTxSlots = 16;
// Gap between notifications, as upstream SerialBLEInterface
// (BLE_WRITE_MIN_INTERVAL): some phone stacks drop back-to-back frames.
constexpr uint32_t kTxSpacingMs = 60;
constexpr size_t kMinInternalFree = 40 * 1024;

// 6E400001-B5A3-F393-E0A9-E50E24DCCA9E and its RX (..02) / TX (..03)
// characteristics, little endian as NimBLE stores them.
const ble_uuid128_t kSvcUuid = BLE_UUID128_INIT(0x9E, 0xCA, 0xDC, 0x24, 0x0E, 0xE5, 0xA9, 0xE0,
                                                0x93, 0xF3, 0xA3, 0xB5, 0x01, 0x00, 0x40, 0x6E);
const ble_uuid128_t kRxUuid = BLE_UUID128_INIT(0x9E, 0xCA, 0xDC, 0x24, 0x0E, 0xE5, 0xA9, 0xE0,
                                               0x93, 0xF3, 0xA3, 0xB5, 0x02, 0x00, 0x40, 0x6E);
const ble_uuid128_t kTxUuid = BLE_UUID128_INIT(0x9E, 0xCA, 0xDC, 0x24, 0x0E, 0xE5, 0xA9, 0xE0,
                                               0x93, 0xF3, 0xA3, 0xB5, 0x03, 0x00, 0x40, 0x6E);

struct Frame {
    uint16_t len;
    uint8_t data[kMaxFrame];
};

struct Ring {
    Frame* slots = nullptr;
    int size = 0;
    volatile int head = 0;
    volatile int tail = 0;
};

portMUX_TYPE s_mux = portMUX_INITIALIZER_UNLOCKED;
Ring s_rx, s_tx;

bool s_enabled = false;
// Set by disable() while it terminates the connection, so the disconnect
// and adv-complete events do not start advertising again just before the
// stack goes down. Written on the loop task, read on the host task.
volatile bool s_stopping = false;
volatile State s_state = State::Off;
volatile uint16_t s_conn = BLE_HS_CONN_HANDLE_NONE;
volatile bool s_subscribed = false;
uint16_t s_txHandle = 0;
uint8_t s_ownAddrType = 0;
uint32_t s_passkey = 0;  // passkey of the pairing in progress, 0 = none
// New phones may pair only while the user has the pairing window open
// (millis deadline, 0 = closed). Bonded phones reconnect at any time.
volatile uint32_t s_pairUntil = 0;
volatile uint8_t s_pairFailures = 0;
// Failed attempts in one window before it closes: every wrong guess at a
// passkey is a fresh random passkey, and this caps how many guesses fit.
constexpr uint8_t kMaxPairFailures = 3;
char s_name[48] = {};
char s_peer[18] = {};
uint32_t s_lastTx = 0;
Stats s_stats = {};


// Pending bus events, set on the host task and posted by pump().
constexpr uint8_t EVT_STATE = 0x01;
constexpr uint8_t EVT_PASSKEY = 0x02;
constexpr uint8_t EVT_PAIR_FAIL = 0x04;
constexpr uint8_t EVT_PAIR_CLOSED = 0x08;  // a phone tried to pair outside the window
volatile uint8_t s_events = 0;
bool s_rxPosted = false;

bool pairWindowOpenNow() {
    uint32_t until = s_pairUntil;
    return until != 0 && (int32_t)(until - millis()) > 0;
}

void raise(uint8_t evt) {
    portENTER_CRITICAL(&s_mux);
    s_events |= evt;
    portEXIT_CRITICAL(&s_mux);
}

void setState(State st) {
    s_state = st;
    raise(EVT_STATE);
}

bool ringAlloc(Ring& r, int slots) {
    if (r.slots) return true;
    r.slots = (Frame*)heap_caps_malloc(sizeof(Frame) * slots, MALLOC_CAP_SPIRAM);
    if (!r.slots) return false;
    r.size = slots;
    r.head = r.tail = 0;
    return true;
}

bool ringPush(Ring& r, const uint8_t* data, size_t len) {
    bool ok = false;
    portENTER_CRITICAL(&s_mux);
    int next = (r.head + 1) % r.size;
    if (next != r.tail) {
        r.slots[r.head].len = (uint16_t)len;
        memcpy(r.slots[r.head].data, data, len);
        r.head = next;
        ok = true;
    }
    portEXIT_CRITICAL(&s_mux);
    return ok;
}

void ringClear(Ring& r) {
    portENTER_CRITICAL(&s_mux);
    r.head = r.tail = 0;
    portEXIT_CRITICAL(&s_mux);
}

void fmtAddr(const ble_addr_t& a, char out[18]) {
    snprintf(out, 18, "%02X:%02X:%02X:%02X:%02X:%02X", a.val[5], a.val[4], a.val[3], a.val[2],
             a.val[1], a.val[0]);
}

bool parseAddr(const char* s, ble_addr_t* out) {
    unsigned v[6];
    if (sscanf(s, "%x:%x:%x:%x:%x:%x", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5]) != 6) return false;
    for (int i = 0; i < 6; i++) out->val[5 - i] = (uint8_t)v[i];
    return true;
}

int gapEvent(struct ble_gap_event* event, void* arg);

void startAdvertising() {
    if (s_stopping) return;
    ble_hs_adv_fields fields = {};
    fields.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    fields.uuids128 = &kSvcUuid;
    fields.num_uuids128 = 1;
    fields.uuids128_is_complete = 1;
    if (ble_gap_adv_set_fields(&fields) != 0) return;

    // The name does not fit next to a 128-bit UUID in 31 bytes: send it in
    // the scan response.
    ble_hs_adv_fields rsp = {};
    rsp.name = (const uint8_t*)s_name;
    rsp.name_len = strlen(s_name);
    rsp.name_is_complete = 1;
    ble_gap_adv_rsp_set_fields(&rsp);

    ble_gap_adv_params params = {};
    params.conn_mode = BLE_GAP_CONN_MODE_UND;
    params.disc_mode = BLE_GAP_DISC_MODE_GEN;
    // 400-500 ms: slower than the stack default (30-60 ms) to save power;
    // phones still find the device within a second or two.
    params.itvl_min = 640;
    params.itvl_max = 800;
    if (ble_gap_adv_start(s_ownAddrType, nullptr, BLE_HS_FOREVER, &params, gapEvent, nullptr) == 0) {
        setState(State::Advertising);
    }
}

int gapEvent(struct ble_gap_event* event, void*) {
    switch (event->type) {
        case BLE_GAP_EVENT_CONNECT:
            if (event->connect.status == 0) {
                s_conn = event->connect.conn_handle;
                s_subscribed = false;
                ble_gap_conn_desc desc;
                if (ble_gap_conn_find(s_conn, &desc) == 0) fmtAddr(desc.peer_id_addr, s_peer);
                s_stats.connects++;
                setState(State::Connected);
            } else {
                startAdvertising();
            }
            return 0;
        case BLE_GAP_EVENT_DISCONNECT:
            s_conn = BLE_HS_CONN_HANDLE_NONE;
            s_subscribed = false;
            s_peer[0] = '\0';
            ringClear(s_tx);
            setState(State::Off);
            startAdvertising();
            return 0;
        case BLE_GAP_EVENT_ADV_COMPLETE:
            if (s_conn == BLE_HS_CONN_HANDLE_NONE) startAdvertising();
            return 0;
        case BLE_GAP_EVENT_ENC_CHANGE:
            if (event->enc_change.status == 0) {
                ble_gap_conn_desc desc;
                if (ble_gap_conn_find(event->enc_change.conn_handle, &desc) == 0) {
                    fmtAddr(desc.peer_id_addr, s_peer);
                    if (desc.sec_state.authenticated) {
                        // A completed pairing ends the window; a bonded
                        // reconnect leaves it as it was.
                        if (s_passkey) s_pairUntil = 0;
                        s_passkey = 0;
                        setState(State::Secured);
                    }
                }
            } else {
                s_passkey = 0;
                if (++s_pairFailures >= kMaxPairFailures) s_pairUntil = 0;
                raise(EVT_PAIR_FAIL);
            }
            return 0;
        case BLE_GAP_EVENT_SUBSCRIBE:
            if (event->subscribe.attr_handle == s_txHandle) {
                s_subscribed = event->subscribe.cur_notify;
            }
            return 0;
        case BLE_GAP_EVENT_PASSKEY_ACTION:
            if (!pairWindowOpenNow()) {
                // Pairing a new phone needs the window opened on the device.
                ble_gap_terminate(event->passkey.conn_handle, BLE_ERR_AUTH_FAIL);
                raise(EVT_PAIR_CLOSED);
                return 0;
            }
            if (event->passkey.params.action == BLE_SM_IOACT_DISP) {
                // Fresh passkey for every attempt, so a failed attempt
                // tells the other side nothing about the next one.
                s_passkey = 100000 + esp_random() % 900000;
                ble_sm_io io = {};
                io.action = BLE_SM_IOACT_DISP;
                io.passkey = s_passkey;
                ble_sm_inject_io(event->passkey.conn_handle, &io);
                raise(EVT_PASSKEY);
            }
            return 0;
        case BLE_GAP_EVENT_REPEAT_PAIRING: {
            // The phone forgot its bond but we still have ours. Only while
            // the pairing window is open is ours dropped so it can pair
            // again; otherwise an unauthenticated request could erase it.
            if (!pairWindowOpenNow()) return BLE_GAP_REPEAT_PAIRING_IGNORE;
            ble_gap_conn_desc desc;
            if (ble_gap_conn_find(event->repeat_pairing.conn_handle, &desc) == 0) {
                ble_store_util_delete_peer(&desc.peer_id_addr);
            }
            return BLE_GAP_REPEAT_PAIRING_RETRY;
        }
        default:
            return 0;
    }
}

int chrAccess(uint16_t, uint16_t attrHandle, struct ble_gatt_access_ctxt* ctxt, void*) {
    if (ctxt->op == BLE_GATT_ACCESS_OP_WRITE_CHR) {
        uint16_t len = OS_MBUF_PKTLEN(ctxt->om);
        if (len == 0 || len > kMaxFrame) return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        uint8_t buf[kMaxFrame];
        uint16_t got = 0;
        if (ble_hs_mbuf_to_flat(ctxt->om, buf, sizeof(buf), &got) != 0) return BLE_ATT_ERR_UNLIKELY;
        if (ringPush(s_rx, buf, got)) s_stats.rx++;
        else s_stats.rxDrop++;
        return 0;
    }
    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR) return 0;  // TX reads as empty
    return BLE_ATT_ERR_UNLIKELY;
}

const ble_gatt_chr_def kChrs[] = {
    {
        .uuid = &kRxUuid.u,
        .access_cb = chrAccess,
        .flags = BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_ENC | BLE_GATT_CHR_F_WRITE_AUTHEN,
    },
    {
        .uuid = &kTxUuid.u,
        .access_cb = chrAccess,
        .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC | BLE_GATT_CHR_F_READ_AUTHEN |
                 BLE_GATT_CHR_F_NOTIFY,
        .val_handle = &s_txHandle,
    },
    {},
};

const ble_gatt_svc_def kSvcs[] = {
    {
        .type = BLE_GATT_SVC_TYPE_PRIMARY,
        .uuid = &kSvcUuid.u,
        .characteristics = kChrs,
    },
    {},
};

void onSync() {
    ble_hs_util_ensure_addr(0);
    ble_hs_id_infer_auto(0, &s_ownAddrType);
    startAdvertising();
}

void onReset(int) {
    s_conn = BLE_HS_CONN_HANDLE_NONE;
    s_subscribed = false;
}

void hostTask(void*) {
    nimble_port_run();  // returns after nimble_port_stop()
    nimble_port_freertos_deinit();
}

}  // namespace

bool available() { return s_memKept; }

bool enable(const char* name, const char** err, size_t minFree) {
    if (s_enabled) return true;
    if (!s_memKept) {
        if (err) *err = "restart";
        return false;
    }
    if (!ringAlloc(s_rx, kRxSlots) || !ringAlloc(s_tx, kTxSlots)) {
        if (err) *err = "memory";
        return false;
    }
    // The controller and host task take ~30 KB of internal RAM (measured:
    // 44.8 KB free with WiFi up before, 14.8 KB after). Refuse when that
    // would leave WiFi/LoRa/display too little.
    if (heap_caps_get_free_size(MALLOC_CAP_INTERNAL) < (minFree ? minFree : kMinInternalFree)) {
        if (err) *err = "memory";
        return false;
    }
    if (nimble_port_init() != ESP_OK) {
        if (err) *err = "init";
        return false;
    }
    ble_hs_cfg.sync_cb = onSync;
    ble_hs_cfg.reset_cb = onReset;
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;
    ble_hs_cfg.sm_io_cap = BLE_HS_IO_DISPLAY_ONLY;
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_mitm = 1;
    ble_hs_cfg.sm_sc = 1;
    ble_hs_cfg.sm_our_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;

    ble_svc_gap_init();
    ble_svc_gatt_init();
    if (ble_gatts_count_cfg(kSvcs) != 0 || ble_gatts_add_svcs(kSvcs) != 0) {
        nimble_port_deinit();
        if (err) *err = "gatt";
        return false;
    }
    snprintf(s_name, sizeof(s_name), "%s%s", kNamePrefix, name && name[0] ? name : "ezOS");
    ble_svc_gap_device_name_set(s_name);
    ble_att_set_preferred_mtu(kMaxFrame + 3);
    ble_store_config_init();

    // The passkey is drawn per pairing attempt (PASSKEY_ACTION); pairing
    // stays closed until openPairWindow().
    s_passkey = 0;
    s_pairUntil = 0;
    ringClear(s_rx);
    ringClear(s_tx);
    s_rxPosted = false;
    s_enabled = true;
    nimble_port_freertos_init(hostTask);
    Serial.printf("[BLE] on as %s\n", s_name);
    return true;
}

void disable() {
    if (!s_enabled) return;
    // Terminate the link first so the phone gets a proper disconnect
    // (reason "remote user terminated") instead of waiting for the
    // supervision timeout after the controller goes silent. Wait up to
    // 500 ms for the host task to see the DISCONNECT event.
    s_stopping = true;
    if (s_conn != BLE_HS_CONN_HANDLE_NONE &&
        ble_gap_terminate(s_conn, BLE_ERR_REM_USER_CONN_TERM) == 0) {
        uint32_t t0 = millis();
        while (s_conn != BLE_HS_CONN_HANDLE_NONE && millis() - t0 < 500) delay(10);
    }
    ble_gap_adv_stop();
    s_enabled = false;
    // nimble_port_deinit() also disables and deinitialises the controller
    // (esp_bt_controller_disable/deinit), which returns its ~25 KB of
    // internal RAM; enable() can start it again without a reboot as long
    // as the memory was kept at boot (bleInUse()).
    nimble_port_stop();
    nimble_port_deinit();
    s_conn = BLE_HS_CONN_HANDLE_NONE;
    s_subscribed = false;
    s_peer[0] = '\0';
    ringClear(s_rx);
    ringClear(s_tx);
    s_rxPosted = false;
    setState(State::Off);
    s_stopping = false;
    Serial.printf("[BLE] off, internal free %u\n",
        (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
}

bool enabled() { return s_enabled; }

State state() { return s_enabled ? s_state : State::Off; }

const char* stateName() {
    if (!s_enabled) return "off";
    switch (s_state) {
        case State::Advertising: return "advertising";
        case State::Connected: return "connected";
        case State::Secured: return "secured";
        default: return "idle";
    }
}

uint32_t passkey() { return s_enabled && pairWindowOpenNow() ? s_passkey : 0; }

void openPairWindow(uint32_t ms) {
    s_pairFailures = 0;
    if (ms == 0) {
        s_pairUntil = 0;
        s_passkey = 0;
        return;
    }
    uint32_t until = millis() + ms;
    s_pairUntil = until ? until : 1;
}

uint32_t pairWindowLeftMs() {
    if (!s_enabled || !pairWindowOpenNow()) return 0;
    return s_pairUntil - millis();
}
const char* peerAddr() { return s_peer; }

bool send(const uint8_t* data, size_t len) {
    if (!s_enabled || len == 0 || len > kMaxFrame) return false;
    if (s_state != State::Secured || !s_subscribed) return false;
    if (!ringPush(s_tx, data, len)) {
        s_stats.txDrop++;
        return false;
    }
    return true;
}

size_t recv(uint8_t* out, size_t cap) {
    size_t n = 0;
    portENTER_CRITICAL(&s_mux);
    if (s_rx.slots && s_rx.tail != s_rx.head) {
        const Frame& f = s_rx.slots[s_rx.tail];
        n = f.len < cap ? f.len : cap;
        memcpy(out, f.data, n);
        s_rx.tail = (s_rx.tail + 1) % s_rx.size;
    }
    portEXIT_CRITICAL(&s_mux);
    if (n == 0) s_rxPosted = false;  // drained: the next frame posts again
    return n;
}

int bonds(char out[][18], int max) {
    if (!s_enabled || max <= 0) return 0;
    ble_addr_t addrs[8];
    int n = 0;
    if (ble_store_util_bonded_peers(addrs, &n, 8) != 0) return 0;
    if (n > max) n = max;
    for (int i = 0; i < n; i++) fmtAddr(addrs[i], out[i]);
    return n;
}

bool forget(const char* addr) {
    if (!s_enabled || !addr) return false;
    ble_addr_t a = {};
    if (!parseAddr(addr, &a)) return false;
    // Bonds are stored under the identity address; try both types.
    a.type = BLE_ADDR_PUBLIC;
    bool ok = ble_gap_unpair(&a) == 0;
    a.type = BLE_ADDR_RANDOM;
    ok = (ble_gap_unpair(&a) == 0) || ok;
    return ok;
}

void disconnect() {
    if (s_enabled && s_conn != BLE_HS_CONN_HANDLE_NONE) {
        ble_gap_terminate(s_conn, BLE_ERR_REM_USER_CONN_TERM);
    }
}

Stats stats() { return s_stats; }

void pump() {
    if (!s_enabled && !s_events) return;
    uint8_t evts;
    portENTER_CRITICAL(&s_mux);
    evts = s_events;
    s_events = 0;
    portEXIT_CRITICAL(&s_mux);
    if (evts & EVT_STATE) MessageBus::instance().post("ble/state", stateName());
    if (evts & EVT_PASSKEY) {
        char pk[8];
        snprintf(pk, sizeof(pk), "%06u", (unsigned)s_passkey);
        MessageBus::instance().post("ble/passkey", pk);
    }
    if (evts & EVT_PAIR_FAIL) MessageBus::instance().post("ble/pair_failed", "");
    if (evts & EVT_PAIR_CLOSED) MessageBus::instance().post("ble/pair_failed", "closed");
    if (!s_enabled) return;

    if (!s_rxPosted && s_rx.head != s_rx.tail) {
        s_rxPosted = true;
        MessageBus::instance().post("ble/rx", "");
    }

    if (s_tx.head != s_tx.tail && millis() - s_lastTx >= kTxSpacingMs) {
        if (s_conn == BLE_HS_CONN_HANDLE_NONE || !s_subscribed) {
            ringClear(s_tx);
            return;
        }
        const Frame& f = s_tx.slots[s_tx.tail];
        os_mbuf* om = ble_hs_mbuf_from_flat(f.data, f.len);
        if (!om) return;  // out of mbufs: retry next pass
        int rc = ble_gatts_notify_custom(s_conn, s_txHandle, om);
        if (rc == 0) s_stats.tx++;
        else s_stats.txDrop++;
        portENTER_CRITICAL(&s_mux);
        s_tx.tail = (s_tx.tail + 1) % s_tx.size;
        portEXIT_CRITICAL(&s_mux);
        s_lastTx = millis();
    }
}

}  // namespace ble_link
