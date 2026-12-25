// Extra identities hosted on the home node (issue #576): up to 4 extra
// keypairs, each a MeshCore chat node of its own (for example a "logbot"
// contact). DMs to them are decrypted, ACKed like a stock companion
// would, logged through lan_log.h, and they are the only senders the send
// API (lan_api.h) may use; the node's main identity never sends for it.
//
// Keys are generated on the node from the hardware RNG and kept in NVS
// namespace "ezhome", blob `idents`:
//   [n:1] then n x [name:17 NUL padded][seed:32][pub:32][advert_min:2 LE]
// The seed (private key) is never printed, exported or sent anywhere.
// Each identity has its own replay ring (lan_api_proto.h ReplayRing) and
// learns DIRECT paths from the PATH returns of its peers (RAM only).
//
// Commands (UART, or owner admin command):
//   ident [list]                   name, pubkey prefix, advert interval
//   ident add <name>               new keypair ([A-Za-z0-9_.-], max 16)
//   ident del <name>               forget it (key wiped)
//   ident advert <name> [now|<min>]  flood ADVERT now, or set the auto
//                                  advert interval in minutes (0 = off,
//                                  the default; minimum 30)
#pragma once

#include <Arduino.h>

class MeshCore;
struct ParsedPacket;

namespace idents {

void begin(MeshCore* mesh);
// Auto adverts.
void loop();

// TXT_MSG / PATH addressed to an extra identity. Return true when one of
// them decrypted it (the packet is then handled, not relayed).
bool onTextMsg(const ParsedPacket& in);
bool onPath(const ParsedPacket& in);

size_t count();
// True when `name` is an extra identity.
bool exists(const char* name);

// Sends a plain DM from identity `name` to the heard node whose pubkey
// starts with prefix (prefixLen >= 2 bytes, must be unique). Text must be
// valid UTF-8; it is capped at the MeshCore limit. Returns an error
// string, empty on success; idOut gets the mailbox id of the packet.
String sendDm(const char* name, const uint8_t* prefix, size_t prefixLen, const char* text,
              size_t len, uint32_t* idOut);

bool handleCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok);
String statusText();

}  // namespace idents
