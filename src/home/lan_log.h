// LAN logging push for the home node (issue #576). Channel messages on
// allow-listed channels and DMs to the node's identities (main and extra,
// idents.h) are queued in a 32-entry RAM ring (oldest dropped when full)
// and POSTed as JSON batches (format in lan_api_proto.h) with
// `Authorization: Bearer <token>`. A worker task does the HTTP request, so
// the radio loop never waits on the network; failures retry with backoff
// (5 s doubling to 5 min).
//
// Delivered events stay in the ring until pushed out by newer ones, so a
// receiver that noticed a gap in the seq numbers (lan_api_proto.h) can
// fetch them again with GET /events (lan_api.h). With `log nodes on`,
// every ADVERT the node table accepts is also queued as a heard-node
// event: on the first sighting of a node and then at most once per
// 5 minutes per node, unless its name, role or location changed. When 24
// or more of the 32 slots are still waiting (receiver down), node events
// are not queued, so they cannot push out messages; their seq numbers are
// still used up, so the receiver sees the gap and fetches the node table
// with GET /nodes instead.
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
//   log nodes on|off           NVS log_nodes, default off: heard-node
//                              events (ADVERTs)
//   log stats on|off           NVS log_stats, default off: one stats
//                              event per 5 minutes (stats_proto.h)
//
// Stats events (`log stats on`) carry the RF noise floor (min / avg / max
// of the once-a-second empty-channel RSSI samples), rx / tx / relay / LAN
// / duplicate / malformed / CRC counts, airtime, duty cycle, the received
// packet-type histogram and free heap for the last 5 minutes. They are
// queued like messages (not deferred like node events), at most 12 an
// hour, so they stay in the ring for GET /events?since= catch-up.
//
// With stats on, every packet first heard over RF is also counted per
// source hash, channel hash, entry / last / any path hash and ADVERT
// origin (traffic_proto.h). The counts go out as kTraffic events when
// the stats interval closes (at most 8 per interval, 24 rows each),
// deferred like node events while the ring is backed up. Header fields
// only, nothing decrypted. ANON_REQ (logins) is also counted per sender
// key prefix (8 bytes, sent in clear) and dest hash, as kAnon events.
//
// Region scope (scope_tag.h): node, channel and DM events carry the
// packet's route, transport code and the region it matches; stats events
// count the RF floods first heard in the interval as unscoped / known
// region / unknown code. Regions are recognised from the forwarding
// table plus a watch list that never affects forwarding:
//   region watch               list watched regions
//   region watch <name>|clear  add (max 16) / empty; NVS rg_watch
//   region unwatch <name>
// Listing is open to admins, changes are owner-only.
//
// NVS log_boot counts starts; it is the "boot" member of every event.
#pragma once

#include <Arduino.h>

#include <string>

class MeshCore;
struct MeshPacket;
struct NodeInfo;
struct ParsedPacket;
struct RxMetadata;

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

// Every valid packet on its first sighting (MeshCore FirstSeenHook, via
// mailbox.cpp): counts RF floods by scope for the stats event.
void noteFirstSeen(const MeshPacket& packet, bool fromLan);

// ADVERT accepted by the node table (MeshCore::setAdvertHook).
void logNode(const NodeInfo& node, const MeshPacket& packet, const RxMetadata& meta, bool fromLan);

// A DM for the owner was stored in the mailbox; n = entries now held.
// Pushed when logging is on (no sender or content).
void logMailbox(size_t n);

// Planned WiFi-off (power.h): the node switches WiFi off on purpose
// (off = true, queued just before it does) or has it back. `reason` is
// the homewifi::Mode value, maxS the longest the off period can last
// (0 = unknown). Pushed when logging is on.
void logWifi(bool off, uint8_t reason, uint32_t maxS);
// True when nothing waits to be POSTed and no POST is in flight.
bool idle();

// GET /events body (lanapi::encodeSince) for events after `since`.
void eventsSince(uint32_t since, std::string& out);
// Boot counter sent with every event.
uint32_t bootId();

bool handleCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok);
String statusText();
// Events waiting to be POSTed.
size_t queued();

}  // namespace lanlog
