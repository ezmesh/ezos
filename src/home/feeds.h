// Small internet feeds the home node fetches over WiFi and serves to
// paired T-Decks through the admin channel (issue #267). Only one feed
// today, "wx": an hourly 24-hour weather forecast from Open-Meteo
// (format: feed_wx.h). New feeds add a name to `feed` and `feeds`.
//
// Airtime: the node never pushes. A T-Deck asks with `feed <name>
// [since]` (over the LAN or as one mesh REQ); when the node's copy is not
// newer than `since` the reply body is empty, so a poll that finds
// nothing new costs one small frame each way.
//
// Location: owner-set, stored rounded to 0.1 degree (about 11 km) in NVS
// (`wx_lat`, `wx_lon`, namespace ezhome). Nothing is fetched until it is
// set. Fetches run hourly in a worker task (TLS needs a deep stack),
// retrying after 10 minutes on failure; the forecast lives in RAM only.
//
// Admin commands (any admin unless noted):
//   feeds                 one line per feed: name, age, location, error
//   feed wx [since]       binary forecast, empty if not newer than since
//   wx                    same line as `feeds` for wx
//   wx now                fetch now (at most once a minute)
//   wx loc <lat> <lon>    owner only: set the location (rounded)
//   wx off                owner only: forget the location and forecast
#pragma once

#include <Arduino.h>

namespace feeds {

void begin();
void loop();

// Admin command hook, same contract as mailbox::handleCommand.
bool handleCommand(const String& cmd, const char* args, bool fromOwner, size_t cap,
                   uint8_t& status, uint8_t* body, size_t& bodyLen);

// UART `wx ...` (same sub-commands as the admin `wx`).
void uartCommand(const char* args);
String statusText();

}  // namespace feeds
