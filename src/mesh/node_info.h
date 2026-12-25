#pragma once
#include "identity.h"

// Node role constants (matches MeshCore ADV_TYPE values)
enum NodeRole : uint8_t {
    ROLE_UNKNOWN = 0,
    ROLE_CLIENT = 1,    // ADV_TYPE_CHAT (0x81)
    ROLE_REPEATER = 2,  // ADV_TYPE_REPEATER (0x82)
    ROLE_ROUTER = 3,    // ADV_TYPE_ROOM (0x83)
    ROLE_SENSOR = 4,    // ADV_TYPE_SENSOR (0x84)
    ROLE_GATEWAY = 5
};

// MeshCore ADV_TYPE values in app_data first byte
constexpr uint8_t ADV_TYPE_CHAT = 0x81;
constexpr uint8_t ADV_TYPE_REPEATER = 0x82;
constexpr uint8_t ADV_TYPE_ROOM = 0x83;
constexpr uint8_t ADV_TYPE_SENSOR = 0x84;

// Known node information
struct NodeInfo {
    uint8_t pathHash;                            // 1-byte path hash (first byte of pubkey)
    char name[MAX_NODE_NAME + 1];
    uint8_t publicKey[ED25519_PUBLIC_KEY_SIZE];  // Node's public key
    bool hasPublicKey;                           // True if we've received their public key
    uint32_t lastSeen;                           // millis() timestamp
    uint32_t advertTimestamp;                    // Unix timestamp from ADVERT packet
    float lastRssi;
    float lastSnr;
    uint8_t hopCount;                            // Hops to reach this node
    uint8_t role;                                // Node role (client, repeater, etc.)
    bool hasLocation;                            // True if node has GPS location
    float latitude;                              // GPS latitude (degrees)
    float longitude;                             // GPS longitude (degrees)
    // True when the entry's identity fields came from an ADVERT with a
    // valid Ed25519 signature. Persisted by the Node Store (flags bit 2);
    // stores written by older firmware restore as false until the peer
    // re-advertises.
    bool sigValid = false;
    // Wall-clock time (unix seconds) the node was last heard, as read from
    // the Node Store at boot. Non-zero only until the node is heard again
    // (NodeTable clears it). serialize() writes this value back unchanged,
    // so a node that is never re-heard keeps its original age and still
    // expires after NodeStore::kMaxAgeSeconds instead of being re-stamped
    // with each boot time.
    uint32_t restoredSeenUnix = 0;
};

