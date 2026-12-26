// LAN link between home nodes (issue #185, phase 5): several home nodes on
// one LAN act as one distributed repeater. Frame format in link_proto.h.
//
// - Peers are found with mDNS (service _ezhome._tcp; the advertised port is
//   the link's UDP port) and also learned from any correctly authenticated
//   frame. Trust is a shared secret set over the UART (`link <secret>`);
//   the owner-signed peer keys from #185 are not implemented yet.
// - Mailbox entries for the owner are shared with peers (mailbox.h).
// - Every new packet heard over RF that this node would repeat (FLOOD) is
//   sent to all live peers. DIRECT packets whose next hop is a peer's path
//   hash go to that peer only; DIRECT packets on their last hop (empty
//   path) go to all peers, which only handle them locally. Packets this
//   node originates are shared too.
// - LAN packets enter MeshCore through injectLanPacket(): same seen-table,
//   never forwarded back to the LAN, FLOOD repeats wait a random delay and
//   are dropped if the packet is heard over RF meanwhile.
// - Each peer has an inbound and an outbound rate cap.
#pragma once

#include <Arduino.h>

class MeshCore;

namespace lanlink {

constexpr uint16_t kUdpPort = 5001;

void begin(MeshCore* mesh);

// Starts UDP + mDNS once WiFi is up, serves frames, sends HELLOs.
void loop();

// Store a new secret (empty = link off). Returns false if too short or
// NVS failed. Never logs the secret.
bool setSecret(const String& secret);

bool enabled();
// Peers heard from in the last 30 s.
size_t livePeers();

// Short form for the status line: "off", or the live peer count.
String summary();

// Send a mailbox frame (ezlink::kTypeMboxPut / kTypeMboxDel) to every
// live peer.
void shareMailbox(uint8_t type, const uint8_t* payload, size_t len);

// Sends one frame to the peer with this pubkey if it is live. False when
// it is not, or the LAN is off.
bool sendToPeer(const uint8_t pub[32], uint8_t type, const uint8_t* payload, size_t len);

// LAN state of the peer with this pubkey (mesh_link.h fallback decision).
struct PeerInfo {
    uint32_t lastRx;      // millis of the last authenticated frame, 0 = never
    uint32_t lastListed;  // millis of the last mDNS sighting, 0 = never
    bool live;
    const char* name;
};
bool peerInfo(const uint8_t pub[32], PeerInfo& out);

// Secret set, WiFi connected and the test switch off.
bool usable();
// Test switch (`link lanoff on|off`, not persisted): act as if the LAN
// were down so the mesh fallback can be exercised.
void setLanOff(bool on);
bool lanOff();
// This boot's link boot counter (also used by the mesh fallback).
uint32_t bootCounter();
// Key for mesh fallback frames; false when no secret is set.
bool meshKey(uint8_t out[32]);

// Packet frames sent to peers since boot (all peers together).
uint32_t packetsSent();

// Multi-line peer details for the `status` command.
void printDetails();

}  // namespace lanlink
