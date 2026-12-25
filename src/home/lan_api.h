// HTTP send API for LAN services (issue #576, phase 2): lets a bot or
// Home Assistant send a DM or channel message from one of the extra
// identities (idents.h). Off by default.
//
// HTTP/1.1 on TCP kPort, private LAN clients only, one request per
// connection (Connection: close), at most 2 KiB per request, served from
// loop() without blocking (a client gets 3 s to send its request).
// Every request needs `Authorization: Bearer <api token>`.
//
//   POST /send  {"identity":"<extra identity>","to":"<pubkey prefix hex>",
//                "text":"..."}  or  {"identity":"...","channel":"<name>",
//                "text":"..."}
//               200 {"id":"<mailbox id>","queued":true}
//   GET /status 200 {"queue":<radio tx queue>,"log_queue":<n>,
//                "idents":<n>,"sent":<n>,"boot":<n>,"nodes":<n>,"heap":<n>}
//   GET /nodes?offset=<n>&limit=<n>  one page (at most 16) of the node
//               table: {"node":..,"boot":..,"uptime_s":..,"total":..,
//               "offset":..,"nodes":[lanapi::encodeNodeSnap, ...]}
//   GET /events?since=<seq>  log events still in the ring after seq
//               (lanapi::encodeSince), for a receiver catching up after
//               a gap. Works with `log on`, whatever `log nodes` says.
// Errors: 400 bad request, 401 bad token, 403 not allowed (channel not in
// the allow-list, unknown identity), 404, 413, 429 rate limited, 503 radio
// queue full. The body is {"error":"..."}.
//
// Senders are the extra identities only, never the node's main identity.
// Channels must be in `api channels`; Public additionally needs
// `api public on`. Text is sanitised to UTF-8 and capped at the MeshCore
// limit (160 bytes, including "<identity>: " on a channel). Rate limit:
// 3 messages, then 1 per 10 s (one token, one bucket); wrong tokens
// have their own bucket (5, then 1 per 10 s) and get 429 once it is empty.
// Messages go through the normal TX queue, so LBT and the duty cycle apply.
//
// Config, NVS namespace "ezhome" (UART, or owner admin command; the token
// is never echoed):
//   api                    status
//   api on|off             NVS api_on, default off
//   api token <bearer>|clear   NVS api_token (16..128 chars)
//   api channels <a,b>|none    NVS api_chans ("*" = all but Public)
//   api public on|off      NVS api_public, default off
#pragma once

#include <Arduino.h>

class MeshCore;

namespace lanapi_srv {

constexpr uint16_t kPort = 5003;

void begin(MeshCore* mesh);
// Starts the listener once WiFi is up and the API is on.
void startServer();
void loop();

bool handleCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok);
String statusText();

}  // namespace lanapi_srv
