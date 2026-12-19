#include "advert_data.h"
#include <cstring>
#include <Arduino.h>
#ifdef MESH_DEBUG
#define MESH_LOG(...) Serial.printf(__VA_ARGS__)
#else
#define MESH_LOG(...) do {} while(0)
#endif
AdvertData parseAdvertData(const uint8_t* appData, size_t appDataLen) {
    AdvertData result;
    // Parse role and name from app_data
    // Format: [flags:1][lat:4?][lon:4?][feat1:2?][feat2:2?][name:variable?]
    // Flags byte:
    //   bits 0-1: role (0x01=chat, 0x02=repeater, 0x03=room)
    //   bit 2 (0x04): sensor
    //   bit 4 (0x10): has location (8 bytes lat+lon follow)
    //   bit 5 (0x20): has feature1 (2 bytes follow)
    //   bit 6 (0x40): has feature2 (2 bytes follow)
    //   bit 7 (0x80): has name (at end)
    const uint8_t* nameData = nullptr;
    size_t nameLen = 0;
    auto& role = result.role;
    auto& hasLocation = result.hasLocation;
    auto& latitude = result.latitude;
    auto& longitude = result.longitude;

    if (appDataLen > 0) {
        uint8_t flags = appData[0];
        size_t dataOffset = 1;  // Skip flags byte

        // Parse role from bits 0-1
        uint8_t roleVal = flags & 0x03;
        switch (roleVal) {
            case 0x01: role = ROLE_CLIENT; break;
            case 0x02: role = ROLE_REPEATER; break;
            case 0x03: role = ROLE_ROUTER; break;
            default: role = ROLE_UNKNOWN; break;
        }
        // Check sensor bit
        if (flags & 0x04) {
            role = ROLE_SENSOR;
        }

        // Extract location if present (8 bytes: lat + lon as int32_le * 1,000,000)
        if ((flags & 0x10) && dataOffset + 8 <= appDataLen) {
            int32_t latRaw, lonRaw;
            memcpy(&latRaw, appData + dataOffset, 4);
            memcpy(&lonRaw, appData + dataOffset + 4, 4);
            latitude = latRaw / 1000000.0f;
            longitude = lonRaw / 1000000.0f;
            hasLocation = true;
            dataOffset += 8;
            MESH_LOG("ADVERT: location=%.6f, %.6f\n", latitude, longitude);
        }
        // Skip optional feature1 (2 bytes)
        if (flags & 0x20) {
            dataOffset += 2;
        }
        // Skip optional feature2 (2 bytes)
        if (flags & 0x40) {
            dataOffset += 2;
        }

        // Extract name if present
        if ((flags & 0x80) && dataOffset < appDataLen) {
            nameData = appData + dataOffset;
            nameLen = appDataLen - dataOffset;
        }

        MESH_LOG("ADVERT: flags=%02X role=%d hasLoc=%d hasName=%d nameOffset=%d\n",
                     flags, role, hasLocation ? 1 : 0, (flags & 0x80) ? 1 : 0, (int)dataOffset);
    }

    if (nameLen > MAX_NODE_NAME) nameLen = MAX_NODE_NAME;

    // Extract name
    auto& name = result.name;
    if (nameLen > 0) {
        memcpy(name, nameData, nameLen);
    }
    name[nameLen] = '\0';

    return result;
}
