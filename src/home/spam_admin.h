// Home-node surface of the relay spam filter (src/mesh/spam_filter.h):
// NVS persistence, the trusted set and the commands shared by the UART
// and the admin channel.
//
// Settings, lists and name rules live in NVS namespace "ezhome", blob
// "spam" (format in spam_filter.h, at most 32 entries and 32 name
// rules). The trusted set is rebuilt every 10 s from the owner, the admins and the mailbox contact bitmap, so
// those are always relayed in allow mode and never blocked by hash.
//
// Commands (UART and admin; changes are owner-only over admin):
//   spam                       status line with counters
//   spam mode off|block|allow
//   spam chan all|none|firsthop   allow mode: channel floods to relay
//   spam advert <burst> <secs>    ADVERTs per pubkey (burst 0 = off)
//   spam src <burst> <per_min>    packets per source (burst 0 = off)
//   spam malformed on|off
//   spam reset                 zero the counters
//   spam list                  list entries
//   spam name list|add|del <rule>  channel sender-name rules: "Name" (exact)
//                              or "Prefix#" (prefix + digits); case and
//                              surrounding spaces ignored, max 32 x 24 chars
//   spam text list|add|del <phrase>  channel text rules: substring of the
//                              folded body, * = any run, "word" = whole
//                              word; max 32 x 32 chars
//   block <hex> [hours]        block a pubkey (64 hex) or path hash (2-6 hex)
//   unblock <hex>
//   allow <hex> [hours]        allow-list a pubkey or path hash
//   disallow <hex>
#pragma once

#include <Arduino.h>

namespace homespam {

void begin();
void loop();

// Runs one command. Returns false when `cmd` is not a spam command.
// `owner` gates changes; reading is open to every admin.
bool handleCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok);

// One line for `status`.
String statusText();

}  // namespace homespam
