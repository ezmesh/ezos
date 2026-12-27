// Pairing and authenticated admin commands for the home node (issue
// #185, phase 3). Wire format: admin_proto.h. Transports: UDP port 5002
// on the LAN (INFO_REQ may be broadcast for discovery) and MeshCore
// ezOS REQ datagrams over the mesh (fed in by companion.cpp).
//
// Pairing: a PAIR_REQ is only considered when the node is unpaired or
// the pairing window is open (`pair` on the UART or a press of the PRG
// button, 120 s). It becomes a pending request; the node shows a 6-digit
// code on the OLED and the UART, the client shows the same code, and the
// user accepts it on the node with the PRG button or `pair ok`. The first
// key paired becomes the owner; later keys become admins. Owners can make
// other keys owners; the first owner in list order is the primary owner
// (ownerPub(), the mailbox's owner). Nothing about
// the pairing is decided by the radio or the LAN alone.
//
// Commands (plaintext inside the sealed frame, one line):
//   status | name <n> | txpower <dBm> | rfmute on|off | repeat on|off
//   link <secret>|off | reboot | admins | pair (re-confirm, no-op)
//   owner only: unpair | admin add <pubkey hex> [owner|admin] |
//               admin role <id hex> owner|admin | admin del <id hex> |
//               admin primary <id hex>   (never removes / demotes the
//               last owner)
//   mailbox (mailbox.h): contacts <bitmap hex> | away | back | mbox |
//                        collect [max] | ack <id hex> ...
//   feeds (feeds.h): feeds | feed <name> [since] | wx [now|loc <lat> <lon>|off]
#pragma once

#include <Arduino.h>

class MeshCore;

namespace homeadmin {

constexpr uint16_t kUdpPort = 5002;

void begin(MeshCore* mesh);
// UDP, PRG button, pending-pair expiry, deferred reboot.
void loop();


// Sends an admin reply frame back as the RESPONSE(s) to the ezOS REQ that
// carried the request. Returns false when it cannot (too large).
typedef bool (*ReqReplyFn)(const uint8_t* frame, size_t len, void* ctx);

// Admin frame that arrived inside an ezOS REQ (type 0xE2, already
// MAC-verified by companion.cpp). multi: the REQ asked for multi-part
// replies (datagram::kReqExtMulti), so replies may be up to kMaxPlain
// and `send` splits them. Returns true if it was for this node.
bool onReqFrame(const uint8_t* frame, size_t len, ReqReplyFn send, void* ctx, bool multi = false);

bool paired();
size_t adminCount();
// Pubkey of admin i (owner included), nullptr past the end.
const uint8_t* adminPubAt(size_t i);
// Primary owner public key (32 bytes) or nullptr when unpaired.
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
