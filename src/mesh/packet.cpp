#include "packet.h"
#include <cstring>
#include <Arduino.h>

// Debug logging - define MESH_DEBUG in platformio.ini to enable verbose mesh output
#ifdef MESH_DEBUG
#define MESH_LOG(...) Serial.printf(__VA_ARGS__)
#else
#define MESH_LOG(...) do {} while(0)
#endif

void MeshPacket::clear() {
    header = 0;
    transportCodes[0] = 0;
    transportCodes[1] = 0;
    pathLen = 0;
    pathHashSize = PATH_HASH_SIZE;
    memset(path, 0, sizeof(path));
    payloadLen = 0;
    memset(payload, 0, sizeof(payload));
}

size_t MeshPacket::serialize(uint8_t* buffer, size_t maxLen) const {
    size_t offset = 0;

    // Header byte
    if (offset >= maxLen) return 0;
    buffer[offset++] = header;

    // Transport codes (optional, 4 bytes if present)
    if (hasTransportCodes()) {
        if (offset + 4 > maxLen) return 0;
        buffer[offset++] = transportCodes[0] & 0xFF;
        buffer[offset++] = (transportCodes[0] >> 8) & 0xFF;
        buffer[offset++] = transportCodes[1] & 0xFF;
        buffer[offset++] = (transportCodes[1] >> 8) & 0xFF;
    }

    // Path length (1 byte)
    if (offset >= maxLen) return 0;
    if (pathHashSize < 1 || pathHashSize > MAX_PATH_HASH_SIZE || pathLen % pathHashSize) return 0;
    buffer[offset++] = ((pathHashSize - 1) << 6) | (pathLen / pathHashSize);

    // Path data
    if (pathLen > 0) {
        if (offset + pathLen > maxLen) return 0;
        memcpy(buffer + offset, path, pathLen);
        offset += pathLen;
    }

    // Payload data
    if (payloadLen > 0) {
        if (offset + payloadLen > maxLen) return 0;
        memcpy(buffer + offset, payload, payloadLen);
        offset += payloadLen;
    }

    return offset;
}

size_t MeshPacket::deserialize(const uint8_t* buffer, size_t len) {
    if (len < 2) {
        return 0;  // Minimum: header + path_len
    }

    clear();
    size_t offset = 0;

    // Header byte
    header = buffer[offset++];

    // Transport codes (optional)
    if (hasTransportCodes()) {
        if (offset + 4 > len) return 0;
        transportCodes[0] = buffer[offset] | (buffer[offset + 1] << 8);
        offset += 2;
        transportCodes[1] = buffer[offset] | (buffer[offset + 1] << 8);
        offset += 2;
    }

    // Path length
    if (offset >= len) return 0;
    uint8_t encodedPathLen = buffer[offset++];
    pathHashSize = (encodedPathLen >> 6) + 1;
    if (pathHashSize > MAX_PATH_HASH_SIZE) {
        MESH_LOG("Reserved path hash size: %d\n", pathHashSize);
        return 0;
    }
    size_t pathBytes = (size_t)(encodedPathLen & 0x3F) * pathHashSize;
    if (pathBytes > MAX_PATH_SIZE) {
        MESH_LOG("Path too long: %d > %d\n", (int)pathBytes, (int)MAX_PATH_SIZE);
        return 0;
    }
    pathLen = pathBytes;

    // Path data
    if (pathLen > 0) {
        if (offset + pathLen > len) return 0;
        memcpy(path, buffer + offset, pathLen);
        offset += pathLen;
    }

    // Remaining bytes are payload
    payloadLen = len - offset;
    if (payloadLen > MAX_PACKET_PAYLOAD) {
        MESH_LOG("Payload too long: %d > %d\n", payloadLen, MAX_PACKET_PAYLOAD);
        return 0;
    }

    if (payloadLen > 0) {
        memcpy(payload, buffer + offset, payloadLen);
        offset += payloadLen;
    }

    return offset;
}

bool MeshPacket::isValid() const {
    // Check route type is valid
    uint8_t rt = getRouteType();
    if (rt > RouteType::TRANSPORT_DIRECT) return false;

    // Check payload type is valid (0x00-0x0F)
    uint8_t pt = getPayloadType();
    if (pt > 0x0F) return false;

    // Check path length
    if (pathLen > MAX_PATH_SIZE) return false;
    if (pathHashSize < 1 || pathHashSize > MAX_PATH_HASH_SIZE) return false;
    if (pathLen % pathHashSize) return false;

    // Check payload length
    if (payloadLen > MAX_PACKET_PAYLOAD) return false;

    return true;
}

bool MeshPacket::addToPath(const uint8_t* pubKey) {
    if (pathLen + pathHashSize > MAX_PATH_SIZE) {
        return false;
    }
    // The wire format stores the hop count in 6 bits. With 1-byte hashes the
    // byte limit (64) would allow 64 hops, which serialize() would encode as
    // 0 hops with a bumped hash-size field.
    if ((pathLen + pathHashSize) / pathHashSize > MAX_PATH_HOPS) {
        return false;
    }
    memcpy(path + pathLen, pubKey, pathHashSize);
    pathLen += pathHashSize;
    return true;
}

bool MeshPacket::isInPath(const uint8_t* pubKey) const {
    for (size_t i = 0; i + pathHashSize <= pathLen; i += pathHashSize) {
        if (memcmp(path + i, pubKey, pathHashSize) == 0) {
            return true;
        }
    }
    return false;
}
