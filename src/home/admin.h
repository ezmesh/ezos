// Pairing and authenticated admin commands for the home node (issue
// #185, phase 3). Wire format: admin_proto.h. Transports: UDP port 5002
// on the LAN (INFO_REQ may be broadcast for discovery) and MeshCore
// RAW_CUSTOM packets over the mesh (fed in by companion.cpp).
//
// Pairing: a PAIR_REQ is only considered when the node is unpaired or
// the pairing window is open (`pair` on the UART or a press of the PRG
// button, 120 s). It becomes a pending request; the node shows a 6-digit
// code on the OLED and the UART, the client shows the same code, and the
// user accepts it on the node with the PRG button or `pair ok`. The first
// key paired becomes the owner; later keys become admins. Nothing about
// the pairing is decided by the radio or the LAN alone.
//
// Commands (plaintext inside the sealed frame, one line):
//   status | name <n> | txpower <dBm> | rfmute on|off | repeat on|off
//   link <secret>|off | reboot | admins | pair (re-confirm, no-op)
//   owner only: unpair | admin add <pubkey hex> | admin del <id hex>
//   mailbox (mailbox.h): contacts <bitmap hex> | away | back | mbox |
//                        collect [max] | ack <id hex> ...
#pragma once

#include <Arduino.h>

class MeshCore;

namespace homeadmin {

constexpr uint16_t kUdpPort = 5002;

void begin(MeshCore* mesh);
// UDP, PRG button, pending-pair expiry, deferred reboot.
void loop();

// RAW_CUSTOM payload heard over the mesh. Returns true if it was an
// admin frame for this node (the caller should not relay it).
bool onMeshFrame(const uint8_t* payload, size_t len);

// Sends an admin reply frame back as the RESPONSE to the ezOS REQ that
// carried the request. Returns false when it cannot (too large), and the
// reply then goes out as a RAW_CUSTOM flood like onMeshFrame's.
typedef bool (*ReqReplyFn)(const uint8_t* frame, size_t len, void* ctx);

// Admin frame that arrived inside an ezOS REQ (type 0xE2, already
// MAC-verified by companion.cpp). Returns true if it was for this node.
bool onReqFrame(const uint8_t* frame, size_t len, ReqReplyFn send, void* ctx);

bool paired();
size_t adminCount();
// Owner public key (32 bytes) or nullptr when unpaired.
const uint8_t* ownerPub();
// True when pub is the owner or an admin key.
bool isAdmin(const uint8_t pub[32]);
bool pairWindowOpen();
// Pending pairing confirm code, or -1 if there is none.
long pendingCode();

void openPairWindow();
bool confirmPending();
void rejectPending();
// Forget every admin key and clear the mailbox.
void unpairAll();
void printAdmins();

}  // namespace homeadmin
