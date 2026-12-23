#pragma once

// Air-protocol radio profiles: which LoRa modulation parameters and sync
// word the SX1262 uses, and what the mesh stack may do while a profile is
// active. Kept free of RadioLib and Arduino headers so the table is
// covered by the host test in tools/tests/meshtastic/.

#include <cstdint>
#include <cstring>
#include "../config.h"

// The chip has one receiver, so only one profile is active at a time;
// switching is a hard re-tune. Frequency is not part of a profile: it
// stays on whatever the user picked in Settings > Radio.
enum class RadioProfile {
    MESHCORE = 0,    // LORA_*_DEFAULT from config.h, sync 0x12
    MESHTASTIC = 1,  // Meshtastic "LongFast" preset: SF11 / BW250 / CR4/5 / sync 0x2B
};

// Radio configuration structure
struct RadioConfig {
    float frequency = LORA_FREQ_DEFAULT;       // MHz
    float bandwidth = LORA_BW_DEFAULT;         // kHz
    uint8_t spreadingFactor = LORA_SF_DEFAULT;
    uint8_t codingRate = LORA_CR_DEFAULT;
    uint8_t syncWord = LORA_SYNC_DEFAULT;
    int8_t txPower = LORA_POWER_DEFAULT;       // dBm
    uint16_t preambleLength = LORA_PREAMBLE_DEFAULT;
    RadioProfile profile = RadioProfile::MESHCORE;
};

// Preamble length (symbols) upstream MeshCore transmits at a given SF:
// 32 at SF <= 8, 16 above (RadioLibWrapper::preambleLengthForSF in
// src/helpers/radiolib/RadioLibWrappers.h). A longer preamble gives
// receivers more time to lock on at low SF. Receivers accept any preamble
// at least as long as their own setting, so this stays wire compatible
// with nodes still sending 8.
inline uint16_t meshcorePreambleForSF(uint8_t sf) { return sf <= 8 ? 32 : 16; }

// Apply a profile's modulation params to a config, leaving frequency
// and txPower untouched (those are user/region choices, not protocol).
inline void applyRadioProfile(RadioConfig& cfg, RadioProfile profile) {
    cfg.profile = profile;
    switch (profile) {
        case RadioProfile::MESHTASTIC:
            // Meshtastic LONG_FAST, the stock default preset
            // (modemPresetToParams() in meshtastic/firmware
            // src/mesh/MeshRadio.h; sync word and preamble in
            // src/mesh/RadioLibInterface.h and RadioInterface.h).
            cfg.bandwidth        = 250.0f;
            cfg.spreadingFactor  = 11;
            cfg.codingRate       = 5;     // 4/5
            cfg.syncWord         = 0x2B;
            cfg.preambleLength   = 16;
            break;
        case RadioProfile::MESHCORE:
        default:
            cfg.bandwidth        = LORA_BW_DEFAULT;
            cfg.spreadingFactor  = LORA_SF_DEFAULT;
            cfg.codingRate       = LORA_CR_DEFAULT;
            cfg.syncWord         = LORA_SYNC_DEFAULT;
            cfg.preambleLength   = meshcorePreambleForSF(cfg.spreadingFactor);
            break;
    }
}

// Convert profile <-> name for prefs / Lua bindings.
inline const char* radioProfileName(RadioProfile profile) {
    switch (profile) {
        case RadioProfile::MESHTASTIC: return "meshtastic";
        case RadioProfile::MESHCORE:
        default:                       return "meshcore";
    }
}

inline bool radioProfileFromName(const char* name, RadioProfile& out) {
    if (!name) return false;
    if (strcmp(name, "meshcore")   == 0) { out = RadioProfile::MESHCORE;   return true; }
    if (strcmp(name, "meshtastic") == 0) { out = RadioProfile::MESHTASTIC; return true; }
    return false;
}

// Whether the MeshCore stack may transmit while `profile` is active.
// Everything the mesh stack sends is a MeshCore frame. Sent with another
// protocol's modulation and sync word, no MeshCore node can hear it, and
// that protocol's nodes receive it as a packet with a garbage header
// (Meshtastic routers repeat packets they cannot decrypt). There is no
// encoder for any other protocol, so a foreign profile is receive-only.
inline bool radioProfileAllowsMeshTx(RadioProfile profile) {
    return profile == RadioProfile::MESHCORE;
}
