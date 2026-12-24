#include "meshcore.h"
#include "spam_filter.h"
#include <time.h>
#include "advert_data.h"
#ifndef EZ_NO_LUA
#include "../lua/bindings/bus_bindings.h"
#endif
#include "../util/ez_crypto.h"
#include <Arduino.h>
#include <Preferences.h>
#include <cstring>
#include <ctime>
#include <vector>
#include <algorithm>

// Debug logging - define MESH_DEBUG in platformio.ini to enable verbose mesh output
#ifdef MESH_DEBUG
#define MESH_LOG(...) Serial.printf(__VA_ARGS__)
#else
#define MESH_LOG(...) do {} while(0)
#endif

// Default announce interval removed - now configurable via setAnnounceInterval()
// Default is 0 (disabled), can be set to: 1h, 4h, 8h, 12h, 24h via settings

MeshCore::MeshCore(Radio& radio) : _radio(radio) {
}

// =============================================================================
// Initialization
// =============================================================================

bool MeshCore::init() {
    if (!_identity.init()) {
        Serial.println("Failed to initialize identity");
        return false;
    }

    char fullId[16];
    _identity.getFullId(fullId);
    Serial.printf("Node ID: %s\n", fullId);
    Serial.printf("Node Name: %s\n", _identity.getNodeName());

    // Load persisted node list from /sd/nodes.bin (or NVS fallback) so
    // the Map screen / "browse nodes" UI shows last-known peers
    // immediately after a cold boot, instead of waiting up to 15 min
    // for the next ADVERT round. See node_store.h for the rationale.
    if (_nodeStore.load(_nodes)) {
        Serial.printf("Mesh: restored %u known nodes\n",
                      (unsigned)_nodes.size());
    }

    // Channel management is now handled by Lua (scripts/services/channels.lua)
    // The Lua Channels service will call on_group_packet() to receive raw packets
    // and send_group_packet() to transmit encrypted messages

    // Note: Auto-advert is disabled by default. The user can enable periodic
    // announces via Settings > Radio > Auto Advert, or trigger manual announces
    // via tdeck.mesh.send_advert() from Lua.

    return true;
}

// =============================================================================
// Main Update Loop
// =============================================================================

void MeshCore::update() {
    // Process radio transmit queue (throttled)
    _radio.processQueue();

    // Check for incoming packets
    if (_radio.available()) {
        // 255 bytes is the longest LoRa frame, and a Meshtastic frame can
        // be that long. MeshCore packets stop at MeshPacket::MAX_SIZE.
        uint8_t buffer[255];
        RxMetadata meta;

        int len = _radio.receive(buffer, sizeof(buffer), meta);
        if (len > 0) {
            _rxCount++;

            // When the radio is parked on a non-MeshCore profile (e.g.
            // Meshtastic), MeshCore's deserializer would just drop the
            // frame. Instead, hand it off to Lua via a raw bus event so
            // a separate decoder service can interpret it. MeshCore's
            // own pipeline is bypassed entirely until the user switches
            // back -- the radio is single-tuner, not a dual-listen.
#ifndef EZ_NO_LUA
            if (_radio.getProfile() != RadioProfile::MESHCORE) {
                std::vector<uint8_t> bytes(buffer, buffer + len);
                float rssi = meta.rssi;
                float snr  = meta.snr;
                uint32_t ts = meta.timestamp;
                const char* profile = radioProfileName(_radio.getProfile());
                MessageBus::instance().postTable("radio/raw_rx",
                    [bytes, rssi, snr, ts, profile](lua_State* L) {
                        lua_newtable(L);
                        lua_pushlstring(L, reinterpret_cast<const char*>(bytes.data()), bytes.size());
                        lua_setfield(L, -2, "data");
                        lua_pushnumber(L, rssi);
                        lua_setfield(L, -2, "rssi");
                        lua_pushnumber(L, snr);
                        lua_setfield(L, -2, "snr");
                        lua_pushinteger(L, ts);
                        lua_setfield(L, -2, "timestamp");
                        lua_pushstring(L, profile);
                        lua_setfield(L, -2, "profile");
                    });
            } else
#endif
            {
                if (len > (int)MeshPacket::MAX_SIZE) len = MeshPacket::MAX_SIZE;
                if (!_rfMute) handlePacket(buffer, len, meta);
            }
        }
    }

    // Process pending rebroadcasts
    processRebroadcasts();

    // Periodic announce (if enabled). Suppressed on non-MeshCore
    // profiles so we don't inject MeshCore-format ADVERTs into a
    // foreign mesh while the user has switched protocols.
    if (_announceInterval > 0 && _radio.getProfile() == RadioProfile::MESHCORE) {
        uint32_t now = millis();
        if (now - _lastAnnounce >= _announceInterval) {
            _lastAnnounce = now;
            sendAnnounce();
        }
    }

    // Node-list persistence; see the _nodesDirty comment in meshcore.h
    // for the urgent / routine split.
    if (_nodesDirty) {
        const uint32_t now = millis();
        const bool due = (now - _nodesDirtyAt) >= kNodesSaveDebounceMs ||
            (_nodesUrgent && (now - _nodesLastSaveAt) >= kNodesUrgentGapMs);
        if (due) {
            _nodesLastSaveAt = now;
            if (_nodeStore.save(_nodes)) {
                _nodesDirty = false;
                _nodesUrgent = false;
            } else {
                // Retry after another full window rather than spinning
                // on a flaky backend (e.g. SD pulled out).
                _nodesDirtyAt = now;
                _nodesUrgent = false;
            }
        }
    }
}

bool MeshCore::flushNodes() {
    if (!_nodesDirty) return true;
    if (!_nodeStore.save(_nodes)) return false;
    _nodesDirty = false;
    _nodesUrgent = false;
    _nodesLastSaveAt = millis();
    return true;
}

// =============================================================================
// Packet Handling
// =============================================================================

void MeshCore::injectLanPacket(const uint8_t* data, size_t len, const RxMetadata& meta,
                               uint32_t txDelayMs) {
    if (!_repeaterMode || !data || len == 0 || len > MeshPacket::MAX_SIZE) {
        return;
    }
    _lanRxCount++;
    handlePacket(data, len, meta, true, txDelayMs);
}

// Upstream simple_repeater allowPacketForward / onRecvPacket: a flood is
// relayed only when its scope is allowed by the region table (unscoped
// FLOOD follows the wildcard entry). Non-flood routes never qualify.
static bool floodForwardAllowedImpl(const scope::RegionTable<16>& regions,
                                    const MeshPacket& packet) {
    uint8_t rt = packet.getRouteType();
    if (rt != RouteType::FLOOD && rt != RouteType::TRANSPORT_FLOOD) return false;
    return regions.floodAllowed(ezcrypto::hmacSha256, rt, packet.transportCodes[0],
                                packet.getPayloadType(), packet.payload, packet.payloadLen);
}
#define floodForwardAllowed(p) floodForwardAllowedImpl(_regions, (p))

bool MeshCore::setDefaultScope(const char* name) {
    if (!name || !*name) {
        _defaultScopeName[0] = 0;
        return true;
    }
    scope::Key key;
    if (!scope::deriveKey(ezcrypto::sha256, name, key)) return false;
    if (*name == '#') name++;
    if (!_regions.put(ezcrypto::sha256, name, true)) return false;
    _defaultScope = key;
    strncpy(_defaultScopeName, name, scope::kMaxName);
    _defaultScopeName[scope::kMaxName] = 0;
    return true;
}

void MeshCore::prepareOrigin(MeshPacket& packet, const scope::Key* key) const {
    uint8_t rt = packet.getRouteType();
    if ((rt != RouteType::FLOOD && rt != RouteType::TRANSPORT_FLOOD) || packet.pathLen != 0) return;
    packet.pathHashSize = _originHashSize;
    uint16_t code = key ? scope::transportCode(ezcrypto::hmacSha256, *key, packet.getPayloadType(),
                                               packet.payload, packet.payloadLen)
                        : 0;
    uint8_t newRoute = code ? RouteType::TRANSPORT_FLOOD : RouteType::FLOOD;
    packet.header = (uint8_t)((packet.header & ~0x03) | newRoute);
    packet.transportCodes[0] = code;
    packet.transportCodes[1] = 0;
}

void MeshCore::handlePacket(const uint8_t* data, size_t len, const RxMetadata& meta,
                            bool fromLan, uint32_t lanDelayMs) {
    MeshPacket packet;

    size_t consumed = packet.deserialize(data, len);
    if (consumed == 0) {
        return;
    }

    if (!packet.isValid()) {
        return;
    }

    uint8_t routeType = packet.getRouteType();

    // Repeater mode (home-node build): drop anything already seen, and
    // relay DIRECT packets whose next hop is us instead of handling them
    // locally. A DIRECT packet with an empty path has reached its final
    // hop and falls through to normal handling.
    uint8_t lanKey[relay::kKeyLen];
    const uint8_t* lanKeyPtr = nullptr;
    if (_repeaterMode) {
        // DIRECT packets are keyed per hop (path length mixed in): the copy
        // a previous relay sends to us must not count as a duplicate of the
        // copy we overheard on its way to that relay. Forwarding itself is
        // deduplicated by _fwdSeen with upstream's key.
        bool direct = relay::isDirectRoute(packet);
        uint8_t key[relay::kKeyLen];
        if (seenKey(packet, key, direct) && _seen.checkAndMark(key)) {
            // Heard again over RF: a LAN copy still waiting out its delay
            // is now redundant in this area.
            if (!fromLan) {
                _lanTx.cancel(key);
            }
            return;
        }
        if (_onFirstSeen) _onFirstSeen(data, len, packet, fromLan);
        if (fromLan) {
            memcpy(lanKey, key, sizeof(lanKey));
            lanKeyPtr = lanKey;
        } else if (_onRfHeard) {
            _onRfHeard(data, len, packet, meta);
        }
        if (direct && packet.getPayloadType() == PayloadType::TRACE) {
            // The path of a TRACE holds SNR bytes, not hops; the route is
            // in the payload. Only a TRACE that reached its end is handled
            // locally (upstream onTraceRecv).
            if (relay::traceStep(packet, _identity.getPublicKey()) != relay::TraceStep::EndOfPath) {
                forwardTrace(packet, meta);
                return;
            }
        } else if (direct && packet.pathLen > 0) {
            forwardDirect(packet);
            return;
        }
    } else if (_onFirstSeen) {
        _onFirstSeen(data, len, packet, fromLan);
    }

    // For FLOOD routing, check if we've already seen this packet (our hash in path)
    // For DIRECT routing, skip this check - destination hash IS in the path by design
    // This check can be disabled via settings for debugging
    // A repeater relies on the seen-table and loop detection instead, as
    // upstream does: with short path hashes another node often shares our
    // hash, and dropping its floods would cut the mesh.
    if (_pathCheckEnabled && !_repeaterMode) {
        if (routeType == RouteType::FLOOD || routeType == RouteType::TRANSPORT_FLOOD) {
            if (packet.isInPath(_identity.getPublicKey())) {
                return;
            }
            // Outside repeater mode the seen-table holds only packets we
            // originated (markOwnPacket). Our floods carry an empty path,
            // so a neighbour's repeat of one is recognised here instead.
            uint8_t ownKey[relay::kKeyLen];
            if (seenKey(packet, ownKey) && _seen.contains(ownKey)) {
                return;
            }
        }
    }

    uint8_t payloadType = packet.getPayloadType();

    // If Lua callback is registered, let it handle the packet first
    bool luaHandled = false;
    bool luaWantsRebroadcast = false;
    if (_onPacket) {
        ParsedPacket parsed;
        parsed.routeType = packet.getRouteType();
        parsed.payloadType = payloadType;
        parsed.version = packet.getVersion();
        parsed.pathLen = packet.pathLen;
        parsed.pathHashSize = packet.pathHashSize;
        parsed.transportCode = packet.hasTransportCodes() ? packet.transportCodes[0] : 0;
        parsed.path = packet.path;
        parsed.payloadLen = packet.payloadLen;
        parsed.payload = packet.payload;
        parsed.rssi = meta.rssi;
        parsed.snr = meta.snr;
        parsed.timestamp = meta.timestamp;

        auto result = _onPacket(parsed);
        luaHandled = result.first;
        luaWantsRebroadcast = result.second;
    }

    // If Lua handled it completely, just do rebroadcast if requested
    if (luaHandled) {
        if (luaWantsRebroadcast && floodForwardAllowed(packet)) {
            scheduleRebroadcast(packet, lanKeyPtr, lanDelayMs);
        }
        return;
    }

    // C++ handling for packets Lua didn't handle
    switch (payloadType) {
        case PayloadType::ADVERT:
            handleAdvertPacket(packet, meta);
            break;
        case PayloadType::TXT_MSG:
            handleTextPacket(packet, meta);
            break;
        case PayloadType::GRP_TXT:
            handleGroupTextPacket(packet, meta);
            break;
        case PayloadType::RESPONSE:
            // Response packets - dump for debugging
            MESH_LOG("RESPONSE payload (%d bytes): ", packet.payloadLen);
            #ifdef MESH_DEBUG
            for (size_t i = 0; i < packet.payloadLen && i < 32; i++) {
                MESH_LOG("%02X ", packet.payload[i]);
            }
            Serial.println();
            #endif
            break;
        default:
            MESH_LOG("Unhandled payload type: %d\n", payloadType);
            break;
    }

    // Rebroadcast if flood routing (C++ path). RAW_CUSTOM is an
    // application-defined payload with no stack-level retry semantics;
    // the reference MeshCore firmware (ripplebiz/MeshCore Mesh.cpp:281)
    // explicitly does NOT re-flood it, and forwarding it here wastes
    // airtime and — more importantly — contends with our own response
    // packets when the receiving app wants to reply. Keep the floor
    // clear for app-initiated sends.
    if (floodForwardAllowed(packet)
            && payloadType != PayloadType::RAW_CUSTOM) {
        scheduleRebroadcast(packet, lanKeyPtr, lanDelayMs);
    }
}

void MeshCore::handleAdvertPacket(const MeshPacket& packet, const RxMetadata& meta) {
    // MeshCore ADVERT payload format:
    // [pub_key:32][timestamp:4][signature:64][app_data:variable]
    // Minimum size: 32 + 4 + 64 = 100 bytes
    constexpr size_t ADVERT_HEADER_SIZE = PUB_KEY_SIZE + 4 + ED25519_SIGNATURE_SIZE;

    MESH_LOG("ADVERT: payload %d bytes, dumping first 32: ", packet.payloadLen);
    #ifdef MESH_DEBUG
    for (size_t i = 0; i < 32 && i < packet.payloadLen; i++) {
        MESH_LOG("%02X ", packet.payload[i]);
    }
    Serial.println();
    #endif

    if (packet.payloadLen < ADVERT_HEADER_SIZE) {
        MESH_LOG("ADVERT payload too short: %d bytes (need %d)\n",
                     packet.payloadLen, ADVERT_HEADER_SIZE);
        return;
    }

    size_t offset = 0;

    // Extract public key (offset 0, 32 bytes)
    const uint8_t* pubKey = packet.payload + offset;
    uint8_t pathHash = pubKey[0];
    offset += PUB_KEY_SIZE;

    // Extract timestamp (offset 32, 4 bytes)
    uint32_t timestamp;
    memcpy(&timestamp, packet.payload + offset, 4);
    offset += 4;

    MESH_LOG("ADVERT: pathHash=%02X, timestamp=%u\n", pathHash, timestamp);

    // Extract signature (offset 36, 64 bytes)
    const uint8_t* signature = packet.payload + offset;
    offset += ED25519_SIGNATURE_SIZE;

    MESH_LOG("ADVERT: sig[0..7]: %02X %02X %02X %02X %02X %02X %02X %02X\n",
                 signature[0], signature[1], signature[2], signature[3],
                 signature[4], signature[5], signature[6], signature[7]);

    // Extract app_data (offset 100, variable) - contains node name
    const uint8_t* appData = packet.payload + offset;
    size_t appDataLen = packet.payloadLen - offset;

    MESH_LOG("ADVERT: appDataLen=%d, offset=%d\n", (int)appDataLen, (int)offset);
    #ifdef MESH_DEBUG
    if (appDataLen > 0) {
        MESH_LOG("ADVERT: appData: ");
        for (size_t i = 0; i < appDataLen && i < 32; i++) {
            MESH_LOG("%02X ", appData[i]);
        }
        Serial.println();
    }
    #endif

    // Verify signature over (pub_key + timestamp + app_data)
    // This is the MeshCore reference format
    // Buffer must fit: pubkey(32) + timestamp(4) + appdata(up to 32) = 68 bytes max
    constexpr size_t MAX_ADVERT_DATA = 32;
    uint8_t signedMessage[PUB_KEY_SIZE + 4 + MAX_ADVERT_DATA];
    size_t msgLen = 0;
    memcpy(signedMessage + msgLen, pubKey, PUB_KEY_SIZE);
    msgLen += PUB_KEY_SIZE;
    memcpy(signedMessage + msgLen, &timestamp, 4);
    msgLen += 4;
    if (appDataLen > 0) {
        size_t copyLen = (appDataLen > MAX_ADVERT_DATA) ? MAX_ADVERT_DATA : appDataLen;
        memcpy(signedMessage + msgLen, appData, copyLen);
        msgLen += copyLen;
    }

    bool sigValid = Identity::verify(signedMessage, msgLen, signature, pubKey);

    const auto advert = parseAdvertData(appData, appDataLen);
    const auto& name = advert.name;
    const auto role = advert.role;
    const auto hasLocation = advert.hasLocation;
    const auto latitude = advert.latitude;
    const auto longitude = advert.longitude;

    const char* roleStr = "unknown";
    switch (role) {
        case ROLE_CLIENT: roleStr = "client"; break;
        case ROLE_REPEATER: roleStr = "repeater"; break;
        case ROLE_ROUTER: roleStr = "room"; break;
        case ROLE_SENSOR: roleStr = "sensor"; break;
    }

    if (!sigValid) {
        MESH_LOG("ADVERT from %02X: %s [%s] (sig INVALID)\n", pathHash, name, roleStr);
        // Still add the node (marked sigValid=false) so unsigned peers
        // stay visible; updateNode() refuses to let an unsigned ADVERT
        // overwrite an entry whose identity was already established.
    } else {
        MESH_LOG("ADVERT from %02X: %s [%s] (verified)\n", pathHash, name, roleStr);
    }

    // A verified peer ADVERT time bootstraps our on-air clock when the
    // wall clock is unset (upstream bootstrapRTCfromContacts).
    if (sigValid) {
        loadWireClock();
        _wireClock.observePeer(timestamp, millis() / 1000);
    }

    // Update node info with role, ADVERT timestamp, and location
    updateNode(pathHash, name, pubKey, meta, packet.hopCount(), role, timestamp, hasLocation, latitude, longitude, sigValid);
}

void MeshCore::handleTextPacket(const MeshPacket& packet, const RxMetadata& meta) {
    // Direct text message - handled by Lua DirectMessages service
}

void MeshCore::handleGroupTextPacket(const MeshPacket& packet, const RxMetadata& meta) {
    // Minimum: channel_hash(1) + MAC(2) + one AES block(16) = 19 bytes
    if (packet.payloadLen < 19) {
        Serial.printf("GRP_TXT payload too short: %d bytes\n", packet.payloadLen);
        return;
    }

    uint8_t channelIdx = packet.payload[0];
    const uint8_t* encryptedData = packet.payload + 1;  // MAC + ciphertext
    size_t encryptedLen = packet.payloadLen - 1;

    // Get sender from path (first byte is the originator)
    uint8_t senderHash = packet.pathLen > 0 ? packet.path[0] : 0;

    // Pass to Lua callback for decryption and handling
    if (_onGroupPacket) {
        _onGroupPacket(channelIdx, encryptedData, encryptedLen, senderHash, meta.rssi, meta.snr,
                       packet.hopCount());
    }
}

// =============================================================================
// Rebroadcast
// =============================================================================

void MeshCore::scheduleRebroadcast(const MeshPacket& packet, const uint8_t* lanKey,
                                   uint32_t lanDelayMs) {
    if (!_repeaterMode) return;
    // Upstream allowPacketForward: flood hop limits and loop detection are
    // checked on the path as received, before we append ourselves.
    if (!relay::floodForwardPolicyAllows(packet, _identity.getPublicKey(), _policy)) {
        MESH_LOG("Flood not repeated: hop limit or loop\n");
        return;
    }
    if (!spamAllows(packet)) return;
    // Add our hash to path and rebroadcast
    MeshPacket rebroadcast = packet;

    if (!rebroadcast.addToPath(_identity.getPublicKey())) {
        Serial.println("Path full, not rebroadcasting");
        return;
    }

    PendingRebroadcast rb;
    rb.len = rebroadcast.serialize(rb.data, sizeof(rb.data));
    if (rb.len == 0) {
        Serial.println("Failed to serialize for rebroadcast");
        return;
    }

    if (lanKey) {
        if (!_lanTx.push(lanKey, rb.data, rb.len, millis(), lanDelayMs)) {
            MESH_LOG("LAN tx queue full, dropping repeat\n");
        }
        return;
    }
    // Drop new arrivals when full; preserve already scheduled packets.
    if (_pendingRebroadcasts.size() >= kMaxPendingRebroadcasts) return;
    rb.sendAt = millis() + relayDelay(rebroadcast, _policy.txDelayFactor);
    // Upstream routeRecvPacket: floods from further away get lower priority.
    rb.priority = rebroadcast.hopCount();
    _pendingRebroadcasts.push_back(rb);
}

// Relay spam filter (spam_filter.h). Only consulted for packets we are
// about to repeat, never for our own sends or local handling.
bool MeshCore::spamAllows(const MeshPacket& packet) {
    time_t now = time(nullptr);
    // Wall clock before 2024 counts as unset: timed list entries stay in force.
    uint32_t unixNow = now >= 1704067200 && now < 0x7FFFFFFF ? (uint32_t)now : 0;
    spam::Verdict v = spam::instance().check(packet, millis(), unixNow);
    if (v == spam::Verdict::Pass) return true;
    MESH_LOG("Relay dropped by spam filter: %s\n", spam::verdictName(v));
    return false;
}

uint32_t MeshCore::relayDelay(const MeshPacket& packet, float factor) {
    uint32_t airtime = _radio.getEstAirtimeFor(relay::delayAirtimeBytes(packet));
    uint32_t bound = relay::retransmitDelayBound(airtime, factor);
    // Hardware RNG: retransmit timing must not be predictable by peers.
    return bound ? esp_random() % (bound + 1) : 0;
}

void MeshCore::queueRelay(const MeshPacket& packet, uint32_t delayMs, uint8_t priority) {
    if (_pendingRebroadcasts.size() >= kMaxPendingRebroadcasts) return;
    PendingRebroadcast rb;
    rb.len = packet.serialize(rb.data, sizeof(rb.data));
    if (rb.len == 0) return;
    rb.sendAt = millis() + delayMs;
    rb.priority = priority;
    _pendingRebroadcasts.push_back(rb);
}

bool MeshCore::seenKey(const MeshPacket& packet, uint8_t key[relay::kKeyLen], bool withPathLen) {
    // Upstream Packet::calculatePacketHash: payload type (+ path length for
    // TRACE) + payload. The path itself is excluded so the same packet
    // arriving over different routes collapses to one entry.
    uint8_t buf[2 + MAX_PACKET_PAYLOAD];
    size_t n = relay::seenKeyInput(packet, buf, withPathLen);
    uint8_t digest[32];
    if (!ezcrypto::sha256(buf, n, digest)) {
        return false;
    }
    memcpy(key, digest, relay::kKeyLen);
    return true;
}

void MeshCore::markOwnPacket(const MeshPacket& packet) {
    checkAndMarkSeen(packet);
}

bool MeshCore::checkAndMarkSeen(const MeshPacket& packet) {
    uint8_t key[relay::kKeyLen];
    return seenKey(packet, key) && _seen.checkAndMark(key);
}

// Upstream Mesh::onRecvPacket DIRECT branch (Mesh.cpp:75-110): only the
// named next hop forwards, once per packet, after stripping itself off the
// path. ACKs are re-created as plain DIRECT ACKs (routeDirectRecvAcks), a
// multipart ACK is unwrapped first (forwardMultipartDirect) and any other
// multipart is dropped. upstream's onAckRecv for passing ACKs only feeds a
// companion's own ACK table, which a repeater does not keep.
void MeshCore::forwardDirect(const MeshPacket& packet) {
    if (!relay::isNextHop(packet, _identity.getPublicKey())) return;
    if (!spamAllows(packet)) return;
    uint32_t d = relayDelay(packet, _policy.directTxDelayFactor);
    MeshPacket fwd;
    uint8_t key[relay::kKeyLen];
    uint8_t pt = packet.getPayloadType();
    if (pt == PayloadType::MULTIPART) {
        uint8_t remaining = 0;
        if (!relay::unwrapMultipartAck(packet, fwd, remaining)) return;
        d += relay::multipartAckExtraDelay(remaining);
    } else {
        fwd = packet;
        if (pt == PayloadType::ACK) relay::normaliseDirectAck(fwd);
    }
    if (!seenKey(fwd, key) || _fwdSeen.checkAndMark(key)) return;
    relay::removeFirstHop(fwd);
    queueRelay(fwd, d, 0);  // routed traffic first, as upstream
}

// Upstream Mesh.cpp:41-66: a TRACE carries its route in the payload; each
// relay named there appends its receive SNR to the path and forwards.
void MeshCore::forwardTrace(const MeshPacket& packet, const RxMetadata& meta) {
    if (relay::traceStep(packet, _identity.getPublicKey()) != relay::TraceStep::Forward) return;
    uint8_t key[relay::kKeyLen];
    if (!seenKey(packet, key) || _fwdSeen.checkAndMark(key)) return;
    MeshPacket fwd = packet;
    if (!relay::traceAppendSnr(fwd, meta.snr)) return;
    queueRelay(fwd, relayDelay(fwd, _policy.directTxDelayFactor), 5);  // upstream TRACE priority
}

void MeshCore::processRebroadcasts() {
    uint32_t now = millis();

    // Repeats scheduled before a switch to a receive-only profile are
    // MeshCore frames; drop them instead of sending them retuned.
    if (!canTransmit()) {
        _lanTx = {};
        _pendingRebroadcasts.clear();
        return;
    }

    uint8_t lanBuf[MeshPacket::MAX_SIZE];
    size_t lanLen = 0;
    while (_lanTx.popDue(now, lanBuf, lanLen)) {
        if (_radio.queueSend(lanBuf, lanLen, true, 1) == RadioResult::OK) {
            _txCount++;
            _relayCount++;
        }
    }

    auto it = _pendingRebroadcasts.begin();
    while (it != _pendingRebroadcasts.end()) {
        if (now >= it->sendAt) {
            // Use queued send for throttling (respects radio queue)
            RadioResult result = _radio.queueSend(it->data, it->len, true, it->priority);
            if (result == RadioResult::OK) {
                _txCount++;
            _relayCount++;
            }
            it = _pendingRebroadcasts.erase(it);
        } else {
            ++it;
        }
    }
}

void MeshCore::scheduleRawRebroadcast(const uint8_t* data, size_t len) {
    if (!_repeaterMode) return;
    // Drop new arrivals when full; preserve already scheduled packets.
    if (_pendingRebroadcasts.size() >= kMaxPendingRebroadcasts) return;
    if (!data || len == 0 || len > MeshPacket::MAX_SIZE) {
        return;
    }

    PendingRebroadcast rb;
    memcpy(rb.data, data, len);
    rb.len = len;
    uint32_t bound = relay::retransmitDelayBound(_radio.getEstAirtimeFor(len), _policy.txDelayFactor);
    rb.sendAt = millis() + (bound ? esp_random() % (bound + 1) : 0);
    rb.priority = 1;
    _pendingRebroadcasts.push_back(rb);
}

// =============================================================================
// Node Management
// =============================================================================

void MeshCore::updateNode(uint8_t pathHash, const char* name, const uint8_t* publicKey,
                          const RxMetadata& meta, uint8_t hops, uint8_t role,
                          uint32_t advertTimestamp, bool hasLocation,
                          float latitude, float longitude, bool sigValid) {
    // Helper: stamp the dirty flag the first time a save-worthy change
    // happens, but leave _nodesDirtyAt alone if we're already dirty so
    // the routine debounce in update() measures from the first change.
    // urgent marks changes worth saving within seconds (see meshcore.h);
    // only signed ADVERTs qualify so unsigned spam cannot force writes.
    auto markDirty = [&](bool urgent = false) {
        if (!_nodesDirty) {
            _nodesDirty = true;
            _nodesDirtyAt = millis();
        }
        if (urgent && sigValid) _nodesUrgent = true;
    };

    // Look for existing node
    for (auto& node : _nodes) {
        if (node.pathHash == pathHash) {
            // An ADVERT with a bad signature must not rewrite an entry
            // that a signed ADVERT already vouched for, nor swap in a
            // different public key under the same path hash. Either case
            // would let a forger rename / relocate / re-key a known peer.
            if (!sigValid && node.hasPublicKey &&
                (node.sigValid || !publicKey ||
                 memcmp(node.publicKey, publicKey, ED25519_PUBLIC_KEY_SIZE) != 0)) {
                MESH_LOG("ADVERT for %02X ignored: unsigned update to known identity\n", pathHash);
                return;
            }
            if (sigValid && !node.sigValid) {
                node.sigValid = true;
            }
            if (name && strlen(name) > 0) {
                if (strncmp(node.name, name, MAX_NODE_NAME) != 0) {
                    strncpy(node.name, name, MAX_NODE_NAME);
                    node.name[MAX_NODE_NAME] = '\0';
                    markDirty(true);
                }
            }
            if (publicKey) {
                if (!node.hasPublicKey ||
                    memcmp(node.publicKey, publicKey, ED25519_PUBLIC_KEY_SIZE) != 0) {
                    memcpy(node.publicKey, publicKey, ED25519_PUBLIC_KEY_SIZE);
                    node.hasPublicKey = true;
                    markDirty(true);
                }
            }
            node.lastSeen = meta.timestamp;
            node.lastRssi = meta.rssi;
            node.lastSnr = meta.snr;
            node.hopCount = hops;
            // Update role if we got a valid one
            if (role != ROLE_UNKNOWN && role != node.role) {
                node.role = role;
                markDirty();
            }
            // Store Unix timestamp from ADVERT if provided
            if (advertTimestamp > 0 && advertTimestamp != node.advertTimestamp) {
                node.advertTimestamp = advertTimestamp;
                markDirty();
            }
            // Update location if provided
            if (hasLocation) {
                if (!node.hasLocation ||
                    node.latitude != latitude ||
                    node.longitude != longitude) {
                    node.hasLocation = true;
                    node.latitude = latitude;
                    node.longitude = longitude;
                    markDirty();
                }
            }

            if (_onNode) {
                _onNode(node);
            }
            return;
        }
    }

    // Add new node
    NodeInfo node;
    node.pathHash = pathHash;
    if (name && strlen(name) > 0) {
        strncpy(node.name, name, MAX_NODE_NAME);
    } else {
        snprintf(node.name, MAX_NODE_NAME, "%02X", pathHash);
    }
    node.name[MAX_NODE_NAME] = '\0';

    if (publicKey) {
        memcpy(node.publicKey, publicKey, ED25519_PUBLIC_KEY_SIZE);
        node.hasPublicKey = true;
    } else {
        memset(node.publicKey, 0, ED25519_PUBLIC_KEY_SIZE);
        node.hasPublicKey = false;
    }

    node.lastSeen = meta.timestamp;
    node.advertTimestamp = advertTimestamp;
    node.lastRssi = meta.rssi;
    node.lastSnr = meta.snr;
    node.hopCount = hops;
    node.role = role;
    node.hasLocation = hasLocation;
    node.latitude = latitude;
    node.longitude = longitude;
    node.sigValid = sigValid;

    if (_nodes.size() >= kInMemoryCap) {
        // lastSeen is millis(), which wraps after ~49 days: compare ages
        // (now - lastSeen, unsigned) rather than raw timestamps.
        const uint32_t now = millis();
        auto oldest = std::max_element(_nodes.begin(), _nodes.end(),
            [now](const NodeInfo& a, const NodeInfo& b) {
                return (uint32_t)(now - a.lastSeen) < (uint32_t)(now - b.lastSeen);
            });
        // Replace the entire record, including key validity and location.
        *oldest = node;
    } else {
        _nodes.push_back(node);
    }
    markDirty(node.hasPublicKey);

    if (_onNode) {
        _onNode(node);
    }
}

NodeInfo* MeshCore::findNodeByHash(uint8_t hash) {
    for (auto& node : _nodes) {
        if (node.pathHash == hash) {
            return &node;
        }
    }
    return nullptr;
}

const NodeInfo* MeshCore::findNodeByHash(uint8_t hash) const {
    for (const auto& node : _nodes) {
        if (node.pathHash == hash) {
            return &node;
        }
    }
    return nullptr;
}

NodeInfo* MeshCore::findNodeByPubKey(const uint8_t* pubKey) {
    for (auto& node : _nodes) {
        if (node.hasPublicKey && memcmp(node.publicKey, pubKey, ED25519_PUBLIC_KEY_SIZE) == 0) {
            return &node;
        }
    }
    return nullptr;
}

const NodeInfo* MeshCore::findNodeByPubKey(const uint8_t* pubKey) const {
    for (const auto& node : _nodes) {
        if (node.hasPublicKey && memcmp(node.publicKey, pubKey, ED25519_PUBLIC_KEY_SIZE) == 0) {
            return &node;
        }
    }
    return nullptr;
}

// =============================================================================
// Packet Sending
// =============================================================================

bool MeshCore::canTransmit() const {
    return radioProfileAllowsMeshTx(_radio.getProfile());
}

bool MeshCore::sendPacket(MeshPacket& packet) {
    if (!canTransmit()) return false;

    // The originator leaves the path empty, as upstream does: the path
    // lists the repeaters a packet passed through. A receiver turns it
    // into its DIRECT route back to us, so our own hash in it would name
    // a hop that does not exist and stock nodes would drop the reply.
    // As sendLocal: a neighbour's repeat of our own packet is a duplicate.
    markOwnPacket(packet);

    uint8_t buffer[MeshPacket::MAX_SIZE];
    size_t len = packet.serialize(buffer, sizeof(buffer));

    if (len == 0) {
        return false;
    }

    // Use queued send for throttling
    RadioResult result = _radio.queueSend(buffer, len);
    if (result == RadioResult::OK) {
        _txCount++;
        if (_onLocalTx) {
            _onLocalTx(buffer, len);
        }
        return true;
    }

    return false;
}

bool MeshCore::sendLocal(MeshPacket& packet) {
    if (!canTransmit()) return false;
    prepareOrigin(packet, defaultScopeKey());
    uint8_t buffer[MeshPacket::MAX_SIZE];
    size_t len = packet.serialize(buffer, sizeof(buffer));
    if (len == 0) {
        return false;
    }
    // Record our own packet so a neighbour's repeat of it is dropped as a
    // duplicate instead of being handled or relayed again.
    markOwnPacket(packet);
    if (_radio.queueSend(buffer, len) != RadioResult::OK) {
        return false;
    }
    _txCount++;
    if (_onLocalTx) {
        _onLocalTx(buffer, len);
    }
    return true;
}

// Read the user's "broadcast home" lat/lon if set, and only if the
// user authored both halves. Returns true and fills `lat_e6` / `lon_e6`
// when valid; false when unset, half-set, or out of range. The values
// are stored by Lua under `ez.storage.set_pref("adv_home_lat", ...)`
// in the "lua_storage" NVS namespace as decimal-e6 strings (e.g.
// "47543968" for 47.543968 deg). See issue #127.
//
// We re-read every announce instead of caching: the user may change
// the home location at runtime and the next ADVERT should pick that
// up immediately. NVS reads are cheap and ADVERTs are infrequent.
static bool readBroadcastHome(int32_t& lat_e6, int32_t& lon_e6) {
    Preferences prefs;
    if (!prefs.begin("lua_storage", true)) return false;
    String latStr = prefs.getString("adv_home_lat", "");
    String lonStr = prefs.getString("adv_home_lon", "");
    prefs.end();
    if (latStr.length() == 0 || lonStr.length() == 0) return false;
    // Decimal-e6 strings come straight from Lua's tostring(math.floor(...)).
    // strtol caps at LONG_MAX (>= INT32_MAX on this platform); any value
    // outside the lat/lon range is a user mistake so we reject rather
    // than clamp.
    char* endLat = nullptr;
    char* endLon = nullptr;
    long lat = strtol(latStr.c_str(), &endLat, 10);
    long lon = strtol(lonStr.c_str(), &endLon, 10);
    if (endLat == latStr.c_str() || endLon == lonStr.c_str()) return false;
    if (lat <  -90000000 || lat >  90000000) return false;
    if (lon < -180000000 || lon > 180000000) return false;
    lat_e6 = (int32_t)lat;
    lon_e6 = (int32_t)lon;
    return true;
}

// NVS key (namespace "meshcore") holding the on-air timestamp high-water
// mark from wire_clock.h. Written about once per boot and once per
// wireclock::kBlock seconds/values, never per packet.
static const char* kWireTsKey = "wire_ts_hw";

void MeshCore::loadWireClock() {
    if (_wireClockLoaded) return;
    Preferences p;
    uint32_t mark = 0;
    if (p.begin("meshcore", true)) {
        mark = p.getUInt(kWireTsKey, 0);
        p.end();
    }
    _wireClock.restore(mark);
    _wireClockLoaded = true;
}

uint32_t MeshCore::nextWireTime() {
    loadWireClock();
    uint32_t persist = 0;
    uint32_t ts = _wireClock.next(_wireClockMode, (uint32_t)time(nullptr),
                                  millis() / 1000, &persist);
    if (persist) {
        Preferences p;
        // A failed write only risks a repeat after the next reboot; the
        // in-RAM sequence stays strictly increasing either way.
        if (!p.begin("meshcore", false) || p.putUInt(kWireTsKey, persist) != sizeof(uint32_t)) {
            Serial.println("wire clock: failed to persist timestamp mark");
        }
        p.end();
    }
    return ts;
}

bool MeshCore::sendAnnounce(bool flood) {
    MeshPacket packet;
    packet.clear();
    packet.header = makeHeader(flood ? RouteType::FLOOD : RouteType::DIRECT,
                               PayloadType::ADVERT, PayloadVersion::V1);

    // MeshCore ADVERT payload format:
    // [pub_key:32][timestamp:4][signature:64][app_data:variable]
    size_t offset = 0;

    // Public key (offset 0, 32 bytes)
    memcpy(packet.payload + offset, _identity.getPublicKey(), PUB_KEY_SIZE);
    offset += PUB_KEY_SIZE;

    // Timestamp (offset 32, 4 bytes): must rise strictly across reboots,
    // or stock MeshCore receivers drop the advert as a replay.
    uint32_t timestamp = nextWireTime();
    if (timestamp == 0) return false;
    memcpy(packet.payload + offset, &timestamp, 4);
    offset += 4;

    // Build app_data: [flags:1][lat:4 LE][lon:4 LE]?[name:variable]
    // Flags: 0x81 = has_name (0x80) + client role (0x01), with 0x10
    // OR'd in when the user has authored a broadcast home location.
    // Layout follows the MeshCore reference: lat/lon (when present)
    // sit between the flags byte and the name. See CLAUDE.md "App
    // Data Structure" + AdvertDataHelpers.h upstream.
    constexpr size_t MAX_ADVERT_DATA = 32;
    uint8_t appData[MAX_ADVERT_DATA];
    size_t appDataLen = 0;

    int32_t home_lat_e6 = 0, home_lon_e6 = 0;
    bool hasHome = readBroadcastHome(home_lat_e6, home_lon_e6);

    // Flags byte: 0x81 = client (0x01) + has name (0x80), plus 0x10
    // when location is included. The 32-byte cap means turning on
    // location drops the name's max length from 31 to 23, so a long
    // node name gets truncated.
    // Role bits 0-1: 0x01 chat client, 0x02 repeater (home-node build).
    uint8_t roleBits = _repeaterMode ? 0x02 : 0x01;
    appData[appDataLen++] = (uint8_t)((hasHome ? 0x90 : 0x80) | roleBits);

    if (hasHome) {
        memcpy(appData + appDataLen, &home_lat_e6, 4);
        appDataLen += 4;
        memcpy(appData + appDataLen, &home_lon_e6, 4);
        appDataLen += 4;
    }

    // Node name
    const char* name = _identity.getNodeName();
    size_t nameLen = strlen(name);
    if (nameLen > MAX_ADVERT_DATA - appDataLen) nameLen = MAX_ADVERT_DATA - appDataLen;
    memcpy(appData + appDataLen, name, nameLen);
    appDataLen += nameLen;

    // Build message to sign: pub_key + timestamp + app_data
    // This is the MeshCore reference format
    uint8_t signedMessage[PUB_KEY_SIZE + 4 + MAX_ADVERT_DATA];
    size_t msgLen = 0;
    memcpy(signedMessage + msgLen, _identity.getPublicKey(), PUB_KEY_SIZE);
    msgLen += PUB_KEY_SIZE;
    memcpy(signedMessage + msgLen, &timestamp, 4);
    msgLen += 4;
    memcpy(signedMessage + msgLen, appData, appDataLen);
    msgLen += appDataLen;

    // Generate signature (offset 36, 64 bytes)
    uint8_t signature[ED25519_SIGNATURE_SIZE];
    if (!_identity.sign(signedMessage, msgLen, signature)) {
        Serial.println("Failed to sign ADVERT");
        return false;
    }
    memcpy(packet.payload + offset, signature, ED25519_SIGNATURE_SIZE);
    offset += ED25519_SIGNATURE_SIZE;

    // App data (offset 100, variable)
    memcpy(packet.payload + offset, appData, appDataLen);
    offset += appDataLen;

    packet.payloadLen = offset;

    MESH_LOG("Sending ADVERT (pathHash=%02X, name=%s, loc=%s, %d bytes)\n",
                  _identity.getPathHash(), name, hasHome ? "yes" : "no",
                  (int)offset);
    if (flood) prepareOrigin(packet, defaultScopeKey());
    return flood ? sendPacket(packet) : sendLocal(packet);
}

bool MeshCore::sendGroupPacket(uint8_t channelHash, const uint8_t* encryptedData, size_t dataLen,
                                const scope::Key* scopeKey) {
    if (!encryptedData || dataLen == 0) {
        return false;
    }

    // Build packet: [channel_hash:1][encrypted_data]
    MeshPacket packet;
    packet.clear();
    packet.header = makeHeader(RouteType::FLOOD, PayloadType::GRP_TXT, PayloadVersion::V1);

    if (1 + dataLen > MAX_PACKET_PAYLOAD) {
        Serial.println("sendGroupPacket: data too large");
        return false;
    }

    packet.payload[0] = channelHash;
    memcpy(packet.payload + 1, encryptedData, dataLen);
    packet.payloadLen = 1 + dataLen;

    prepareOrigin(packet, scopeKey);
    MESH_LOG("Sending raw GRP_TXT (hash=%02X, %d bytes)\n", channelHash, (int)dataLen);
    return sendPacket(packet);
}

