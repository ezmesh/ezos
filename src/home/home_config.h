// Home-node configuration over the UART and WiFi client management
// (issue #185). Settings live in NVS namespace "ezhome":
//   wifi_ssid, wifi_pass   WiFi client credentials
//   link_secret, link_boot  LAN-link secret and boot counter (lan_link.h)
// The node name is the mesh identity's name (NVS namespace of Identity).
//
// UART commands, one per line (115200 baud):
//   wifi <ssid> <pass>   save credentials and connect. Quote an SSID that
//                        contains spaces: wifi "My Net" secret
//   wifi clear           forget credentials and disconnect
//   name <name>          set the node name (max 16 chars)
//   link <secret>        set the LAN-link secret (min 8 chars, same on all
//                        home nodes that should bridge)
//   link off             clear the LAN-link secret
//   txpower <dBm>        set and save TX power (-9..22)
//   rfmute on|off        ignore RF receptions (bench aid, saved)
//   repeat on|off        enable / disable repeating (saved)
//   pathhash [1-3]       path hash size for packets we originate (saved,
//                        NVS "pathhash", default 2)
//   region ...           flood regions (upstream CommonCLI subset: put,
//                        remove, allowf, denyf, default; NVS "regions" and
//                        "scope", default scope "nl"); `region watch` /
//                        `unwatch` go to lan_log.h (log tagging only)
//   txdelay [f]          FLOOD repeat delay factor 0..2 (NVS "txdelay", 0.5)
//   dtxdelay [f]         DIRECT forward delay factor 0..2 (NVS "dtxdelay", 0.3)
//   floodmax [a u ad]    flood hop limits (NVS "floodmax", "64,64,8")
//   af [f]               airtime factor, duty = 1/(1+af) (NVS "af", 9)
//   loopdetect [mode]    off|minimal|moderate|strict (NVS "loopdet", minimal)
//   loc                  advertised position, rounded to 2 decimals
//   loc clear | loc <lat> <lon>
//                        clear / set it (NVS "lua_storage" adv_home_lat,
//                        adv_home_lon); sends one zero-hop ADVERT
//   pair                 open the 2-minute pairing window (also: PRG button)
//   pair ok | pair no    accept / reject the pending pairing request
//   admins               list paired admin keys
//   unpair               forget all admin keys, contacts and stored mail
//   mbox                 mailbox state
//   spam / block / unblock / allow / disallow
//                        relay spam filter (spam_admin.h, NVS "spam")
//   update [...]         firmware update over WiFi (home_ota.h): update,
//                        update check|now [main|test] [force],
//                        update channel main|test, update auto on|off
//   batt [ctrl auto|high|low]  battery reading / ADC_CTRL polarity
//                        (battery.h, NVS "batt_ctrl")
//   power [keepalive off|on|<period_s> [<burst_ms>]]
//                        powerbank keep-alive / power-loss count
//                        (keepalive.h, NVS "keepalive", default off)
//   power stats | power sleep on|off | power wifips min|max
//                        CPU load and sleep share; automatic light sleep
//                        and WiFi modem sleep (power.h, NVS "pm_sleep",
//                        "wifi_ps"; defaults off / min)
//   power wifi on|off|auto <pct>|night <HH-HH> | power tz [<POSIX TZ>]
//                        planned WiFi-off and the time zone of its night
//                        window (power.h, NVS "wifi_pol", "tz")
//   status               print the status line plus WiFi / companion state
//   help                 list commands
// Secrets are never echoed or logged.
#pragma once

#include <Arduino.h>

class MeshCore;

namespace homecfg {

void begin(MeshCore* mesh);

// Read UART input and keep WiFi connected. Call from loop().
void loop();

// `region` command (list / put / remove / allowf / denyf / default /
// watch / unwatch), shared by the UART and the admin channel. Listing is
// open to any caller; changes need owner. Reply is text, the table one
// line per region.
bool regionCommand(const char* args, bool owner, String& reply, bool& ok);

// `loc` command (show / clear / set the advertised position), shared by
// the UART and the admin channel. Reading is open; changes need owner.
bool locCommand(const char* args, bool owner, String& reply, bool& ok);

bool wifiConnected();
// True when WiFi credentials are saved (the OTA health check waits for
// WiFi only then).
bool wifiConfigured();
// Dotted IP when connected, otherwise a short state word ("off", "join",
// or "off(auto)" / "off(night)" / "off(manual)" while held off on purpose).
String wifiSummary();
// Planned WiFi-off (power.h `power wifi`): `reason` non-null switches WiFi
// off and keeps it off (no rejoin attempts) until called with nullptr,
// which joins again. The credentials stay saved.
void setWifiHold(const char* reason);
bool wifiHeld();

// Settings shared by the UART and the signed admin channel (admin.h).
// Each persists to NVS and returns false on a bad value or NVS failure.
bool setNodeName(const String& name);
bool setTxPower(int dbm);
bool setRfMute(bool on);
bool setRepeat(bool on);
bool setLinkSecret(const String& secret);
int txPower();

// Firmware build, "<version>+<sha7>" (scripts/build_version.py).
const char* firmwareVersion();

// OLED timeout in seconds (NVS "oled_to", UART `oled <secs>`); 0 keeps
// the display on. Default kOledTimeoutDefaultS.
constexpr uint32_t kOledTimeoutDefaultS = 60;
uint32_t oledTimeoutS();
bool setOledTimeout(uint32_t secs);

// Mark user activity (UART command, PRG button, pairing): the OLED turns
// back on and its timeout restarts. main_home.cpp owns the display.
void noteActivity();
uint32_t lastActivityMs();

// One-line key=value status used by the admin `status` command.
String statusText();

// Prints the periodic one-line status (also used by the `status` command).
void printStatusLine();

}  // namespace homecfg
