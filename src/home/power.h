// Power management of the Heltec V3 home node.
//
// The node runs at a fixed 80 MHz through esp_pm (APB, and with it SPI,
// UART and WiFi, is 80 MHz either way) and its loop blocks between passes
// until the SX1262 DIO1 interrupt, UART input or a timeout. Two opt-in
// settings lower the idle draw further (NVS namespace "ezhome"):
//
//   pm_sleep  "1": automatic light sleep. While the loop is blocked and
//             nothing else runs, the chip light-sleeps (CPU and most
//             clocks stopped, RAM kept). WiFi stays associated: the
//             modem wakes the chip for the beacons it listens to. The
//             SX1262 keeps receiving on its own and wakes the chip
//             through DIO1, so no LoRa packet is missed. The idle loop
//             pass stretches from 10 ms to 100 ms, so UDP / TCP requests
//             are answered up to 100 ms later.
//             Cost: the UART is stopped while asleep. Its RX line wakes
//             the chip, but the first bytes of a line are lost; after any
//             UART input the node stays awake for 30 s. Type a command
//             twice (or press Enter first) when sleep is on.
//   wifi_ps   "max": WiFi maximum modem sleep. The modem wakes every 3rd
//             beacon instead of for every DTIM, so broadcast and
//             multicast frames (ARP, mDNS) can be missed and unicast
//             replies take up to ~300 ms longer. Default "min".
//
// Light sleep never happens while: the radio transmits or the mesh has a
// packet or queued TX to handle, a firmware download runs, a keep-alive
// burst is on (keepalive.h; `power keepalive on` therefore disables sleep
// in practice), the PRG button is down, within 30 s of UART input, in the
// first minute after boot, or while WiFi is configured but not connected.
//
// Planned WiFi-off (NVS "wifi_pol", logic in wifi_policy_proto.h): WiFi
// is the largest steady consumer after the idle CPU, and with it off the
// chip can sleep almost all the time.
//   on             default
//   off            off until `power wifi on`
//   auto <pct>     off while the battery is below pct, back on at pct + 5
//   night <HH-HH>  off in that window of local time (NVS "tz", a POSIX TZ
//                  string, default CET/CEST); needs the clock from NTP
// A policy never applies in the first 3 minutes after boot, so a restart
// always opens a window to reach the node over the LAN, lets NTP set the
// clock and lets a new firmware image be confirmed. Changes are at least
// 60 s apart. Before WiFi goes off the node queues a `wifi` log event
// (lan_log.h) and waits up to 10 s for it to reach the hub, so the hub
// can tell planned silence from a fault; a second event follows when WiFi
// is back. While off: the mesh side is untouched (repeating, admin over
// the mesh, mailbox sync over mesh_link once the LAN has been quiet for
// 5 minutes); LAN link, companion TCP, LAN API, NTP, weather and OTA
// pause; log events wait in lan_log's 32-entry ring (oldest dropped). A
// keep-alive burst then only spins a core (WiFi is off), which may be too
// little to hold a powerbank on.
//
// Commands (UART and admin; reading is open to every admin, changes need
// the owner), dispatched before keepalive.h's `power keepalive`:
//   power stats             measured values, see statsText()
//   power sleep on|off      automatic light sleep (default off)
//   power wifips min|max    WiFi modem sleep mode (default min)
//   power wifi [on|off|auto <pct>|night <HH-HH>]   planned WiFi-off
//   power tz [<POSIX TZ>]   time zone for the night window
#pragma once

#include <Arduino.h>

class Radio;

namespace homepower {

// Configures esp_pm (80 MHz) and the light-sleep lock, reads the settings.
// Call from setup() on the loop task, before the radio starts. `radio` is
// asked whether a transmit is in flight and re-checked after each sleep.
void begin(Radio* radio);
// Samples the CPU load window. Call from loop().
void loop();

// End-of-pass wait of the main loop. `busy` = the mesh has time-critical
// work (MeshCore::hasPendingWork()): the wait is then short and awake.
void wait(bool busy);

// Ends the wait early. wakeFromIsr() is the Radio::setIrqHook target.
void wake();
void wakeFromIsr();
// UART input arrived (Serial.onReceive): end the wait and stay awake for
// a while so the rest of the session is not cut up by light sleep.
void noteUartInput();

// Raise the CPU clock to 160 MHz while a firmware image downloads
// (faster TLS and flash copy), and block light sleep meanwhile.
void setBoost(bool on);

// Applies the configured WiFi modem-sleep mode. keepalive.cpp calls this
// when a burst ends; home_config.cpp after every WiFi join (a reconnect
// restores Arduino's default).
void applyWifiPs();

// POSIX TZ string of the node (`power tz`), for configTzTime().
String timeZone();

bool sleepEnabled();
// Share of the last sampling window spent in light sleep, 0..100.
int sleptPercent();

// "cpu=80MHz busy=2/5% sleep=off wifips=min", appended to the UART status
// line. busy is per core over the last 10 s window.
String statusFragment();
// Longer text for `power stats`.
String statsText();

// `power ...` subcommands owned by this module. Returns false when `args`
// is not one of them (the caller then tries keepalive::handleCommand);
// otherwise `ok` tells whether the command succeeded.
bool handleCommand(const String& args, bool owner, String& reply, bool& ok);

}  // namespace homepower
