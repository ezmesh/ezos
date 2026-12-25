// MeshCore companion protocol over TCP for the home node (issue #185,
// phase 2). Speaks the frame format of upstream
// ripplebiz/MeshCore examples/companion_radio so meshcore-cli can connect
// with `meshcli -t <ip>`:
//
//   client -> node:  '<' [len:2 LE] [frame]
//   node -> client:  '>' [len:2 LE] [frame]
//
// The first byte of a frame is a command (client) or response/push code
// (node). Only the subset listed in kSupported (companion.cpp) is
// implemented; everything else gets ERR(UNSUPPORTED_CMD).
//
// The protocol has no authentication, so the server is off unless enabled
// with `companion on` (UART or owner admin command, NVS key `companion`),
// accepts clients from private LAN addresses only, and does not let a
// client move a clock that NTP has already set by more than a few minutes.
#pragma once

#include <cstddef>
#include <cstdint>

class MeshCore;
struct ParsedPacket;

namespace companion {

constexpr uint16_t kTcpPort = 5000;

// Install the packet hook on the mesh and load channels from NVS. Call
// once after mesh init.
void begin(MeshCore* mesh);

// Start the TCP listener if it is enabled. Safe to call repeatedly; only
// the first call after WiFi comes up does anything.
void startServer();

// Persisted opt-in for the TCP server. Disabling drops a connected client.
bool enabled();
bool setEnabled(bool on);

// Accept/serve the TCP client and drain queued work. Call from loop().
void loop();

bool clientConnected();
size_t queuedMessages();

}  // namespace companion
