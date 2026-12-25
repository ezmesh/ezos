// LAN logging push for the home node (issue #576). Channel messages on
// allow-listed channels and DMs to the node's identities (main and extra,
// idents.h) are queued in a 32-entry RAM ring (oldest dropped when full)
// and POSTed as JSON batches (format in lan_api_proto.h) with
// `Authorization: Bearer <token>`. A worker task does the HTTP request, so
// the radio loop never waits on the network; failures retry with backoff
// (5 s doubling to 5 min).
//
// Only private LAN targets: the URL host must be (or resolve to) an RFC
// 1918 / link-local IPv4 address. https:// is accepted (no certificate
// check; it only hides the token from passive listeners on the LAN).
//
// Config, NVS namespace "ezhome" (UART, or owner admin command; reading
// it is owner-only too, and the token is never echoed):
//   log                        status
//   log url <http(s)://host[:port]/path> | log url clear     NVS log_url
//   log token <bearer> | log token clear                     NVS log_token
//   log on|off                 NVS log_on, default off
//   log channels <a,b,...>|none  NVS log_chans: channel names to log;
//                              "*" = every channel except Public, which
//                              is logged only when named explicitly
//   log dms on|off             NVS log_dms, default off: DMs to this
//                              node's identities
#pragma once

#include <Arduino.h>

class MeshCore;
struct NodeInfo;
struct ParsedPacket;

namespace lanlog {

void begin(MeshCore* mesh);
void loop();

// Mailbox id of a MeshCore payload (mailbox_store.h entryId).
uint32_t packetId(const uint8_t* payload, size_t len);

// Decrypted GRP_TXT on channel `name`: plain is "<sender>: <text>".
void logChannel(const char* name, bool isPublic, const uint8_t* plain, size_t len, uint32_t ts,
                const ParsedPacket& in);
// Decrypted DM to identity `to` from a known node.
void logDm(const char* to, const NodeInfo& from, const uint8_t* text, size_t len, uint32_t ts,
           const ParsedPacket& in);

bool handleCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok);
String statusText();
// Events waiting to be POSTed.
size_t queued();

}  // namespace lanlog
