#pragma once

#include <functional>
#include <vector>
#include "../hardware/radio.h"
#include "packet.h"
#include "identity.h"
#include "node_store.h"
#include "relay_logic.h"
#include "relay_policy.h"
#include "region_scope.h"
#include "wire_clock.h"

#include "node_info.h"

// Received direct message
struct Message {
    uint8_t fromHash;                            // Sender's path hash
    uint8_t fromPubKey[ED25519_PUBLIC_KEY_SIZE]; // Sender's public key
    char text[MAX_PACKET_PAYLOAD + 1];
    uint32_t timestamp;
    bool isRead;
};

// Parsed packet info passed to Lua
struct ParsedPacket {
    uint8_t routeType;      // FLOOD, DIRECT, etc.
    uint8_t payloadType;    // ADVERT, GRP_TXT, TXT_MSG, etc.
    uint8_t version;
    uint8_t pathLen;        // Path length in bytes
    uint8_t pathHashSize;   // Bytes per hop hash (hops = pathLen / pathHashSize)
    uint16_t transportCode; // transport_codes[0] (region scope), 0 when absent
    const uint8_t* path;    // Path hashes (first is originator)
    uint16_t payloadLen;
    const uint8_t* payload; // Raw payload bytes
    float rssi;
    float snr;
    uint32_t timestamp;
};

// Callback types
using MessageCallback = std::function<void(const Message&)>;
using NodeCallback = std::function<void(const NodeInfo&)>;
// Raw group packet callback for Lua - receives encrypted data before
// decryption. hopCount is the outer mesh packet's hop count
// (path bytes / per-hop hash size);
// surfaced so services/channels.lua can fold per-receipt hop range
// into a duplicate-collapsed message.
using GroupPacketCallback = std::function<void(uint8_t channelHash, const uint8_t* data, size_t dataLen,
                                                uint8_t senderHash, float rssi, float snr,
                                                uint8_t hopCount)>;
// Generic packet callback - returns true if Lua handled it (skip C++ handling),
// second bool is whether to rebroadcast
using PacketCallback = std::function<std::pair<bool, bool>(const ParsedPacket& packet)>;
// Repeater-mode bridge hooks (home-node LAN link). RfHeardHook sees every
// packet heard over RF for the first time, as received, before any
// handling. LocalTxHook sees every packet this node originates.
using RfHeardHook = std::function<void(const uint8_t* raw, size_t len, const MeshPacket& packet,
                                       const RxMetadata& meta)>;
using LocalTxHook = std::function<void(const uint8_t* raw, size_t len)>;
// Home-node mailbox tap: every valid packet on its first sighting, from
// RF or the LAN, before routing (so DIRECT packets relayed toward the
// owner are seen too). With repeating off there is no seen-table and
// duplicates reach the hook; the mailbox dedups by content id.
using FirstSeenHook = std::function<void(const uint8_t* raw, size_t len, const MeshPacket& packet,
                                         bool fromLan)>;
// Home-node heard-node log: every ADVERT the node table accepted (first
// sighting or newer timestamp), with the entry as updated, the packet it
// came in (path, payload) and whether it arrived over the LAN link.
using AdvertHook = std::function<void(const NodeInfo& node, const MeshPacket& packet,
                                      const RxMetadata& meta, bool fromLan)>;

// Main MeshCore protocol handler
class MeshCore {
    bool _rfMute = false;
public:
    static constexpr size_t kInMemoryCap = 128;
    static constexpr size_t kMaxPendingRebroadcasts = 32;
    size_t getRebroadcastDepth() const { return _pendingRebroadcasts.size(); }
    // True while update() has something time-critical to do: a received
    // packet waiting, a TX queued or on air, or a delayed rebroadcast.
    // The T-Deck main loop polls the mesh slowly with the panel off and
    // falls back to the fast cadence while this is true.
    bool hasPendingWork() const {
        return _radio.available() || _radio.getQueueSize() > 0
            || _radio.isTransmitting() || !_pendingRebroadcasts.empty();
    }
    MeshCore(Radio& radio);
    // Bench aid (home node): ignore every packet heard over RF while still
    // transmitting, so a test can prove delivery over the LAN link alone.
    // In-memory only; a reboot clears it.
    void setRfMute(bool on) { _rfMute = on; }
    bool rfMute() const { return _rfMute; }
    ~MeshCore() = default;

    // Initialize the mesh protocol
    bool init();

    // Call in loop - processes radio RX/TX
    void update();

    // Write the node list now if it has unsaved changes, skipping the
    // 30 s debounce. Used before power off. Returns false on a failed save.
    bool flushNodes();

    // Send node announcement. flood=false sends a zero-hop ADVERT
    // (DIRECT route, empty path) that only direct neighbours hear.
    bool sendAnnounce(bool flood = true);

    // Transmit a locally built packet with the path exactly as the caller
    // set it, as upstream MeshCore originates: FLOOD packets start with an
    // empty path (repeaters append their hashes), DIRECT packets carry the
    // remaining hops. Unlike sendPacket(), this does not add our own hash,
    // so a stock node's return path never names us as a relay. Used by the
    // home-node companion protocol.
    bool sendLocal(MeshPacket& packet);

    // False while the radio is on a non-MeshCore profile. Every send path
    // refuses then: the mesh stack only builds MeshCore frames, and those
    // must not go out with another protocol's modulation and sync word.
    bool canTransmit() const;

    // Send raw group packet (for Lua channel handling)
    // `scopeKey` nullptr = unscoped; pass defaultScopeKey() for the default.
    bool sendGroupPacket(uint8_t channelHash, const uint8_t* encryptedData, size_t dataLen,
                         const scope::Key* scopeKey);

    // Set callbacks for incoming messages and node discovery
    void setMessageCallback(MessageCallback cb) { _onMessage = cb; }
    void setNodeCallback(NodeCallback cb) { _onNode = cb; }
    void setGroupPacketCallback(GroupPacketCallback cb) { _onGroupPacket = cb; }
    void setPacketCallback(PacketCallback cb) { _onPacket = cb; }

    // Schedule a raw packet for rebroadcast (called from Lua)
    void scheduleRawRebroadcast(const uint8_t* data, size_t len);

    // Get known nodes
    const std::vector<NodeInfo>& getNodes() const { return _nodes; }

    // Get our identity
    const Identity& getIdentity() const { return _identity; }

    // Get radio instance
    Radio* getRadio() { return &_radio; }
    const Radio* getRadio() const { return &_radio; }

    // Get statistics
    uint32_t getTxCount() const { return _txCount; }
    uint32_t getRxCount() const { return _rxCount; }
    uint32_t getPacketsSent() const { return _txCount; }
    uint32_t getPacketsReceived() const { return _rxCount; }

    // Path check setting (prevents reprocessing packets we've seen)
    void setPathCheckEnabled(bool enabled) { _pathCheckEnabled = enabled; }
    bool isPathCheckEnabled() const { return _pathCheckEnabled; }
    // Record a packet we originate in the seen-table, so a neighbour's
    // repeat of it is dropped instead of being handled or relayed again.
    void markOwnPacket(const MeshPacket& packet);

    // Auto-announce interval setting (0 = disabled)
    void setAnnounceInterval(uint32_t ms) { _announceInterval = ms; }
    uint32_t getAnnounceInterval() const { return _announceInterval; }
    // On-air timestamp source for ADVERT / DM / GRP_TXT / REQ tags: wall
    // clock (with fallbacks) or counter only. Strictly increasing and
    // unique per call, across reboots (see wire_clock.h).
    void setWireClockMode(wireclock::Mode m) { _wireClockMode = m; }
    wireclock::Mode getWireClockMode() const { return _wireClockMode; }
    uint32_t getLastWireTime() const { return _wireClock.last; }
    // Next on-air timestamp; 0 only if the 32-bit range is exhausted.
    uint32_t nextWireTime();

    // Repeater mode: advertise with the repeater role (0x02), suppress
    // duplicate packets via a seen-table, and relay DIRECT packets whose
    // next hop is this node. T-Deck power policy controls this; default off.
    void setRepeaterMode(bool enabled) {
        _repeaterMode = enabled;
        if (!enabled) {
            _pendingRebroadcasts.clear();
            _lanTx = {};
            _radio.cancelRelays();
        }
    }
    uint32_t getRelayCount() const { return _relayCount; }

    // Per-hop path hash size (1..3) for packets this node originates
    // (upstream path_hash_mode + 1). Received packets keep their own size.
    bool setOriginHashSize(uint8_t size) {
        if (size < 1 || size > MAX_PATH_HASH_SIZE) return false;
        _originHashSize = size;
        return true;
    }
    uint8_t getOriginHashSize() const { return _originHashSize; }

    // Default flood scope (region name, see region_scope.h). Every FLOOD
    // this node originates goes out as TRANSPORT_FLOOD in this region
    // unless the caller picks another scope. Empty name = unscoped.
    // Like upstream `region default`, the region is also added to the
    // forwarding table with flooding allowed.
    bool setDefaultScope(const char* name);
    const char* getDefaultScope() const { return _defaultScopeName; }
    const scope::Key* defaultScopeKey() const { return _defaultScopeName[0] ? &_defaultScope : nullptr; }

    // Prepare a packet this node originates: a FLOOD with an empty path
    // gets the origin hash size and, when `key` is non-null, is turned
    // into a TRANSPORT_FLOOD carrying the region's transport code.
    void prepareOrigin(MeshPacket& packet, const scope::Key* key) const;

    // Repeater forwarding table (upstream RegionMap).
    scope::RegionTable<16>& regions() { return _regions; }
    const scope::RegionTable<16>& regions() const { return _regions; }
    bool isRepeaterMode() const { return _repeaterMode; }

    // Forwarding policy (retransmit delay factors, flood hop limits, loop
    // detection); see relay_policy.h. The home node loads it from NVS.
    relay::Policy& relayPolicy() { return _policy; }
    const relay::Policy& relayPolicy() const { return _policy; }

    // LAN-link bridge (repeater mode only). Packets injected here go
    // through the same seen-table as RF packets, are never passed to the
    // RfHeardHook (so they cannot loop back to the LAN), and a FLOOD repeat
    // waits txDelayMs and is dropped if the same packet is heard over RF
    // in the meantime.
    void setRfHeardHook(RfHeardHook cb) { _onRfHeard = cb; }
    void setLocalTxHook(LocalTxHook cb) { _onLocalTx = cb; }
    void setFirstSeenHook(FirstSeenHook cb) { _onFirstSeen = cb; }
    void setAdvertHook(AdvertHook cb) { _onAdvert = cb; }
    void injectLanPacket(const uint8_t* data, size_t len, const RxMetadata& meta,
                         uint32_t txDelayMs);
    uint32_t getLanRxCount() const { return _lanRxCount; }
    // Packets dropped because they did not parse or failed isValid().
    uint32_t getMalformedCount() const { return _malformedCount; }
    // Repeater mode: packets dropped as already in the seen-table.
    uint32_t getDupCount() const { return _dupCount; }
    uint32_t getLanSuppressedCount() const { return _lanTx.cancelledCount(); }
    uint32_t getLanExpiredCount() const { return _lanTx.expiredCount(); }

private:
    Radio& _radio;

    bool _repeaterMode = false;
    uint8_t _originHashSize = 2;
    char _defaultScopeName[scope::kMaxName + 1] = {};
    scope::Key _defaultScope;
    scope::RegionTable<16> _regions;
    relay::SeenTable<128> _seen;
    // Upstream's seen-table for DIRECT forwarding: marked only when we are
    // the named next hop and forward, so a copy overheard earlier on the
    // route (addressed to a previous relay) does not block our forward.
    relay::SeenTable<64> _fwdSeen;
    relay::Policy _policy;
    relay::DelayedTxQueue<8, 256> _lanTx;
    RfHeardHook _onRfHeard;
    FirstSeenHook _onFirstSeen;
    AdvertHook _onAdvert;
    // Set by handlePacket for the packet being handled (AdvertHook).
    bool _rxFromLan = false;
    LocalTxHook _onLocalTx;
    uint32_t _lanRxCount = 0;
    uint32_t _malformedCount = 0;
    uint32_t _dupCount = 0;

    // Seen-table key: first 8 bytes of SHA-256 over relay::seenKeyInput()
    // (payload type, path length for TRACE or when withPathLen, payload).
    static bool seenKey(const MeshPacket& packet, uint8_t key[relay::kKeyLen],
                        bool withPathLen = false);
    // Returns true if the packet was already in the seen-table; records it otherwise.
    bool checkAndMarkSeen(const MeshPacket& packet);
    void forwardDirect(const MeshPacket& packet);
    void forwardTrace(const MeshPacket& packet, const RxMetadata& meta);
    // Queue a relay transmission `delayMs` from now.
    void queueRelay(const MeshPacket& packet, uint32_t delayMs, uint8_t priority);
    // Uniform random delay in [0, 5 * airtime * factor] (upstream
    // getRetransmitDelay / getDirectRetransmitDelay).
    bool spamAllows(const MeshPacket& packet);
    uint32_t relayDelay(const MeshPacket& packet, float factor);
    Identity _identity;

    std::vector<NodeInfo> _nodes;
    std::vector<Message> _messages;

    // Persistence: see node_store.h. Changes come in two classes so a
    // power-switch cut loses little without writing on every ADVERT:
    //  - urgent (new node with a public key, key change, rename from a
    //    signed ADVERT): saved on the next update() pass, at most once
    //    per kNodesUrgentGapMs, so a burst of new nodes is one write.
    //  - routine (advert timestamp, role, location, unsigned nodes):
    //    saved kNodesSaveDebounceMs after the first unsaved change.
    //    _nodesDirtyAt is only stamped on that first change, so a steady
    //    ADVERT stream cannot postpone the save forever.
    // Both run inside update(); no timer or extra wake is added.
    NodeStore _nodeStore;
    bool _nodesDirty = false;
    bool _nodesUrgent = false;
    uint32_t _nodesDirtyAt = 0;
    uint32_t _nodesLastSaveAt = 0;
    static constexpr uint32_t kNodesSaveDebounceMs = 10 * 60 * 1000;
    static constexpr uint32_t kNodesUrgentGapMs = 10 * 1000;

    MessageCallback _onMessage;
    NodeCallback _onNode;
    GroupPacketCallback _onGroupPacket;
    PacketCallback _onPacket;

    uint32_t _txCount = 0;
    uint32_t _relayCount = 0;
    uint32_t _rxCount = 0;
    uint32_t _lastAnnounce = 0;
    wireclock::Mode _wireClockMode = wireclock::Mode::Clock;
    wireclock::State _wireClock;
    bool _wireClockLoaded = false;
    void loadWireClock();
    uint32_t _announceInterval = 0;  // Auto-announce interval in ms (0 = disabled)
    bool _pathCheckEnabled = true;  // Skip packets where our hash is in path (flood only)

    // Pending rebroadcast
    struct PendingRebroadcast {
        uint8_t data[MeshPacket::MAX_SIZE];
        size_t len;
        uint32_t sendAt;
        uint8_t priority = 0;  // Radio queue priority, see QueuedTxPacket
    };
    std::vector<PendingRebroadcast> _pendingRebroadcasts;

    // Process received packet
    // fromLan marks packets injected by the LAN link; lanDelayMs is the
    // transmit delay for their FLOOD repeat.
    void handlePacket(const uint8_t* data, size_t len, const RxMetadata& meta,
                      bool fromLan = false, uint32_t lanDelayMs = 0);

    // Handle specific payload types
    void handleAdvertPacket(const MeshPacket& packet, const RxMetadata& meta);
    void handleTextPacket(const MeshPacket& packet, const RxMetadata& meta);
    void handleGroupTextPacket(const MeshPacket& packet, const RxMetadata& meta);

    // Schedule packet for rebroadcast (flood routing)
    // lanKey != nullptr queues the repeat in the cancellable LAN queue.
    void scheduleRebroadcast(const MeshPacket& packet, const uint8_t* lanKey = nullptr,
                             uint32_t lanDelayMs = 0);

    // Process pending rebroadcasts
    void processRebroadcasts();

    // Update or add node info. Returns the entry, or nullptr when the
    // ADVERT was ignored (unsigned over a signed entry, or not newer).
    const NodeInfo* updateNode(uint8_t pathHash, const char* name, const uint8_t* publicKey,
                   const RxMetadata& meta, uint8_t hops, uint8_t role = ROLE_UNKNOWN,
                   uint32_t advertTimestamp = 0, bool hasLocation = false,
                   float latitude = 0.0f, float longitude = 0.0f,
                   bool sigValid = false);

    // Find node by path hash
    NodeInfo* findNodeByHash(uint8_t hash);
    const NodeInfo* findNodeByHash(uint8_t hash) const;

    // Find node by public key
    NodeInfo* findNodeByPubKey(const uint8_t* pubKey);
    const NodeInfo* findNodeByPubKey(const uint8_t* pubKey) const;

    // Send raw packet
    bool sendPacket(MeshPacket& packet);
};
