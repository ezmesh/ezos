#pragma once
#include "node_info.h"
struct AdvertData {
    uint8_t role = ROLE_UNKNOWN;
    bool hasLocation = false;
    float latitude = 0, longitude = 0;
    char name[MAX_NODE_NAME + 1]{};
};
AdvertData parseAdvertData(const uint8_t* appData, size_t appDataLen);
