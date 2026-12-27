// Powerbank keep-alive of the Heltec V3 home node.
//
// Many USB powerbanks switch their output off when the load stays below
// ~50-100 mA for a while. A home node with a full LiPo and WiFi in
// modem-sleep draws less than that, so the bank turns off and the node
// runs from its cell until that is empty. The keep-alive raises the draw:
//
//   off              default, no change
//   on               WiFi power save off all the time (steady draw)
//   pulse            every period_s (default 10 s), for burst_ms (default
//                    1500 ms): WiFi power save off plus a busy-loop task on
//                    core 0 (keepalive.cpp has the current estimates)
//
// Commands (UART and admin; reading is open to every admin, changes need
// the owner):
//   power                                 keep-alive mode, pwrloss count
//   power keepalive off|on|<period_s> [<burst_ms>]
//                                         set it (NVS "ezhome" key
//                                         "keepalive": off | on | 10/1500)
// period_s 2..600, burst_ms 100..3000 and shorter than the period.
#pragma once

#include <Arduino.h>

#include "keepalive_proto.h"

namespace keepalive {

void begin();
// Runs the pulse schedule. Non-blocking; call from loop().
void loop();

const homeka::Config& config();
// "ka=pulse:10/1500 pwrloss=0", appended to the status lines.
String statusFragment();
// Short mode text for JSON ("off", "on", "pulse:10/1500").
String modeText();

bool handleCommand(const String& args, bool owner, String& reply);

}  // namespace keepalive
