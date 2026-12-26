// Owner mailbox for the home node (issue #185, phase 4).
//
// While the owner is away the node keeps a ciphertext-only copy of every
// TXT_MSG whose dest_hash is the owner's path hash and whose src_hash is
// in the owner's contact set (a 256-bit bitmap of path hashes the owner's
// T-Deck syncs with `contacts`). The node never holds the owner's
// private key; it stores the raw packet as heard (mailbox_store.h, a
// LittleFS ring of 512 slots, entries expire after 7 days).
//
// Away detection: the owner is away after an explicit `away`, before it
// has been heard from since boot, or when it has not been heard from
// (admin command or its own ADVERT) for 15 minutes. `back` clears it.
//
// Hand-over: `collect` returns stored packets, `ack <id>...` deletes
// them. The T-Deck feeds collected packets into its normal DM receive
// path, which also sends the (late) ACK to the original sender.
//
// LAN peers share entries (link frames MBOX_PUT / MBOX_DEL, see
// link_proto.h) so the owner can collect from either node, and an ack on
// one deletes the copy on the other.
#pragma once

#include <Arduino.h>

#include <vector>

class MeshCore;
class MeshPacket;

namespace mailbox {

void begin(MeshCore* mesh);
void loop();

// Called by MeshCore for every packet seen for the first time (RF or LAN).
void onPacket(const uint8_t* raw, size_t len, const MeshPacket& pkt, bool fromLan);

// Admin command dispatch. Returns false if `cmd` is not a mailbox
// command. `body` receives up to `cap` bytes; `bodyLen` its length.
bool handleCommand(const String& cmd, const char* args, bool fromOwner, size_t cap,
                   uint8_t& status, uint8_t* body, size_t& bodyLen);

// Owner contact: admin command or ADVERT from the owner.
void noteOwnerSeen();
// The owner key changed (paired / unpaired): drop stored mail and contacts.
void ownerChanged();

size_t count();
// True when pathHash is set in the owner's synced contact bitmap.
bool isContactHash(uint8_t pathHash);
bool ownerAway();
void printDetails();

// LAN link payloads from an authenticated peer.
void onPeerPut(const uint8_t* payload, size_t len);
void onPeerDel(const uint8_t* payload, size_t len);

// Reconciliation with peers (mesh_link.h).
std::vector<uint32_t> sortedIds();
// True when `id` was deleted here recently (RAM ring of 128 ids).
bool deleted(uint32_t id);
size_t readEntry(uint32_t id, uint8_t* raw, size_t cap, uint32_t* storedAt);
bool ready();

}  // namespace mailbox
