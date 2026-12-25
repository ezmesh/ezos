// Bluetooth LE peripheral for the MeshCore phone apps (issue #258).
//
// Exposes the upstream companion BLE transport: the Nordic UART-style
// service 6E400001-B5A3-F393-E0A9-E50E24DCCA9E with an RX characteristic
// (6E400002, the app writes one companion frame per write) and a TX
// characteristic (6E400003, one frame per notification). Both need an
// encrypted, MITM-authenticated link: the app pairs with the 6-digit
// passkey shown on the T-Deck (we are DisplayOnly), and the bond is kept
// in NVS by NimBLE (namespace "nimble_bond"). New phones can pair only
// while the user has opened the pairing window (openPairWindow); every
// attempt gets a fresh random passkey and three failures close the window.
// Bonded phones reconnect without it.
//
// The stack (NimBLE host + controller) only exists while enabled:
// enable() initialises it, disable() deinitialises it, so a disabled
// BLE costs no RAM besides the controller's static memory, no advertising
// and holds no power-management lock. The controller's static memory is
// handed back to the heap at boot when the pref `ble_on` is off (see
// bleInUse() in ble_link.cpp); enabling later then needs a restart.
//
// Threading: NimBLE callbacks run on the NimBLE host task. They only
// copy frames into PSRAM rings and set flags under a spinlock; pump()
// (loop task) posts the bus events and sends queued notifications.
#pragma once

#include <cstddef>
#include <cstdint>

namespace ble_link {

constexpr size_t kMaxFrame = 172;  // upstream companion MAX_FRAME_SIZE

enum class State : uint8_t { Off, Advertising, Connected, Secured };

// Starts the stack and advertises as `<prefix><name>`. Returns false with
// a reason in *err ("restart" when the controller memory was released at
// boot, "init" when the stack failed to start).
// minFree: internal heap that must be free before starting (0 = the
// default 40 KB). services/ble_companion.resume() passes a lower value to
// restart after an OTA pause, back to the state the device was in before.
bool enable(const char* name, const char** err, size_t minFree = 0);
void disable();
bool enabled();
// True when the controller memory was kept at boot, so enable() can work
// without a restart.
bool available();

State state();
const char* stateName();
// Passkey of the pairing attempt in progress (6 digits), 0 when none or
// the pairing window is closed.
uint32_t passkey();
// Open the pairing window for `ms` (0 closes it). Resets the failure count.
void openPairWindow(uint32_t ms);
// Milliseconds left in the pairing window, 0 when closed.
uint32_t pairWindowLeftMs();
// Address of the connected peer ("" when none), "AA:BB:..".
const char* peerAddr();

// Queue one frame for notification. False when not secured / not
// subscribed or the queue is full.
bool send(const uint8_t* data, size_t len);
// Pop one received frame; returns its length, 0 when empty.
size_t recv(uint8_t* out, size_t cap);

// Bonded peers (identity addresses) as "AA:BB:CC:DD:EE:FF" strings.
// Only works while enabled. Returns the count written.
int bonds(char out[][18], int max);
bool forget(const char* addr);
// Drop the current connection (the peer may reconnect).
void disconnect();

struct Stats {
    uint32_t rx, tx, txDrop, rxDrop, connects;
};
Stats stats();

// Loop-task hook: posts `ble/rx` and `ble/state`, sends queued frames.
void pump();

}  // namespace ble_link
