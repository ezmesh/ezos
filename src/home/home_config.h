// Home-node configuration over the UART and WiFi client management
// (issue #185). Settings live in NVS namespace "ezhome":
//   wifi_ssid, wifi_pass   WiFi client credentials
//   link_secret, link_seq  LAN-link secret and sequence reservation (lan_link.h)
// The node name is the mesh identity's name (NVS namespace of Identity).
//
// UART commands, one per line (115200 baud):
//   wifi <ssid> <pass>   save credentials and connect. Quote an SSID that
//                        contains spaces: wifi "My Net" secret
//   wifi clear           forget credentials and disconnect
//   name <name>          set the node name (max 16 chars)
//   link <secret>        set the LAN-link secret (min 8 chars, same on all
//                        home nodes that should bridge)
//   link off             clear the LAN-link secret
//   status               print the status line plus WiFi / companion state
//   help                 list commands
// Secrets are never echoed or logged.
#pragma once

#include <Arduino.h>

class MeshCore;

namespace homecfg {

void begin(MeshCore* mesh);

// Read UART input and keep WiFi connected. Call from loop().
void loop();

bool wifiConnected();
// Dotted IP when connected, otherwise a short state word ("off", "join").
String wifiSummary();

// Prints the periodic one-line status (also used by the `status` command).
void printStatusLine();

}  // namespace homecfg
