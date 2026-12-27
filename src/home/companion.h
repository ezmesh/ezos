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

#include <Arduino.h>

class MeshCore;
struct ParsedPacket;

namespace companion {

constexpr uint16_t kTcpPort = 5000;

// Install the packet hook on the mesh and load channels from NVS. Call
// once after mesh init.
void begin(MeshCore* mesh);

// Channel messages dropped since boot because they matched a spam name
// or text rule (not queued for the app, not logged to the hub).
uint32_t nameHiddenCount();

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

// Channels ch0..ch7 (issue #576). findChannel matches the exact name;
// isPublic is true for the MeshCore public key.
bool findChannel(const char* name, uint8_t& idx, bool& isPublic);
// Name of the first configured channel whose on-air hash is `hash`, or
// nullptr (traffic attribution, lan_log.cpp).
const char* channelNameForHash(uint8_t hash);
// Sends "<sender>: <text>" as GRP_TXT on channel idx (text capped to the
// MeshCore text limit at a UTF-8 boundary). idOut gets the mailbox id.
bool sendChannelText(uint8_t idx, const char* sender, const char* text, size_t len, uint32_t* idOut);
// `chan [list] | chan add <name> [hex32] | chan del <name>` for the UART
// and the admin channel (changes owner-only). Returns false for other
// commands.
bool handleChanCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok);

}  // namespace companion
