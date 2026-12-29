// Mailbox sync over MeshCore when the LAN link to a peer is down. Frame
// format, replay rules and the fallback decision: mesh_link_proto.h.
//
// - Only the owner mailbox is synced (new entries, deletes). Packets are
//   never bridged over the mesh: the home nodes already repeat each other.
// - A peer is a home node whose pubkey this node learned from a LAN HELLO;
//   up to 4 are kept in NVS (`lm_peers`, with the highest boot counter
//   accepted from each) so the fallback works after a reboot without LAN.
// - Frames are RAW_CUSTOM packets, DIRECT when a path to the peer is known
//   (learned from its signed ADVERTs and from its frames, reversed), FLOOD
//   otherwise. RAW_CUSTOM floods are not repeated by MeshCore repeaters,
//   so a flood only reaches the peer when it is a direct neighbour.
// - While a peer is not live on the LAN, new entries and deletes are
//   queued for it. They go out over the mesh once the fallback is active,
//   at most 6 frames a minute (burst 3) for all peers together, deletes
//   first and batched. A stored packet that does not fit one frame goes
//   in two parts.
// - Every 30 minutes in fallback, and when a queue overflowed, a digest of
//   the id list is sent; a peer with another digest answers with its id
//   list and both sides push what the other lacks.
// - When the peer is live on the LAN again the queue is dropped and both
//   sides exchange id lists over the LAN (link frame MBOX_IDS) instead.
// - `link mesh on|off` (NVS `lm_mesh`, default on) switches the fallback.
#pragma once

#include <Arduino.h>

#include <cstdint>

class MeshCore;
struct MeshPacket;
struct ParsedPacket;

namespace meshlink {

void begin(MeshCore* mesh);
void loop();

// From lanlink: a HELLO from an authenticated peer (learns its pubkey),
// the peer became live, and a LAN MBOX_IDS frame.
void onLanHello(const uint8_t pub[32]);
void onLanPeerUp(const uint8_t pub[32]);
void onLanIds(const uint8_t pub[32], const uint8_t* payload, size_t len);

// From mailbox: an entry was stored / ids were deleted here.
void notePut(uint32_t id);
void noteDel(const uint32_t* ids, size_t n);

// From the mailbox first-seen hook: learns paths from peer ADVERTs.
void onFirstSeen(const MeshPacket& pkt);
// From companion's packet hook. True if the packet was a mesh-link frame.
bool onRawCustom(const ParsedPacket& in);

bool setEnabled(bool on);
bool enabled();

// One line for `link` and the admin command; printDetails adds peers.
String statusText();
void printDetails();

}  // namespace meshlink
