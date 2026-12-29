// Host test for src/hardware/radio_profile.h: the Meshtastic profile
// against the upstream LONG_FAST values, and the receive-only rule.
//
// Upstream values, meshtastic/firmware at eaaaa1b:
//   src/mesh/MeshRadio.h          modemPresetToParams(): LONG_FAST is the
//                                 default branch, BW 250 kHz / SF 11 / CR 4/5
//   src/mesh/RadioLibInterface.h  syncWord = 0x2b
//   src/mesh/RadioInterface.h     preambleLengthDefault = 16

#include "hardware/radio_profile.h"

#include <cstdio>
#include <cstdlib>

static int failures = 0;

#define CHECK(cond)                                                     \
    do {                                                                \
        if (!(cond)) {                                                  \
            std::printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            failures++;                                                 \
        }                                                               \
    } while (0)

int main() {
    RadioConfig cfg;
    cfg.frequency = 869.525f;
    cfg.txPower = 14;

    applyRadioProfile(cfg, RadioProfile::MESHTASTIC);
    CHECK(cfg.profile == RadioProfile::MESHTASTIC);
    CHECK(cfg.bandwidth == 250.0f);
    CHECK(cfg.spreadingFactor == 11);
    CHECK(cfg.codingRate == 5);
    CHECK(cfg.syncWord == 0x2B);
    CHECK(cfg.preambleLength == 16);
    // Frequency and power are the user's, not the profile's.
    CHECK(cfg.frequency == 869.525f);
    CHECK(cfg.txPower == 14);

    applyRadioProfile(cfg, RadioProfile::MESHCORE);
    CHECK(cfg.profile == RadioProfile::MESHCORE);
    CHECK(cfg.bandwidth == LORA_BW_DEFAULT);
    CHECK(cfg.spreadingFactor == LORA_SF_DEFAULT);
    CHECK(cfg.codingRate == LORA_CR_DEFAULT);
    CHECK(cfg.syncWord == 0x12);
    CHECK(cfg.preambleLength == meshcorePreambleForSF(LORA_SF_DEFAULT));
    CHECK(cfg.frequency == 869.525f);

    CHECK(meshcorePreambleForSF(7) == 32);
    CHECK(meshcorePreambleForSF(8) == 32);
    CHECK(meshcorePreambleForSF(9) == 16);

    RadioProfile p = RadioProfile::MESHCORE;
    CHECK(radioProfileFromName("meshtastic", p) && p == RadioProfile::MESHTASTIC);
    CHECK(radioProfileFromName("meshcore", p) && p == RadioProfile::MESHCORE);
    CHECK(!radioProfileFromName("Meshtastic", p));
    CHECK(!radioProfileFromName("", p));
    CHECK(!radioProfileFromName(nullptr, p));
    CHECK(std::strcmp(radioProfileName(RadioProfile::MESHTASTIC), "meshtastic") == 0);
    CHECK(std::strcmp(radioProfileName(RadioProfile::MESHCORE), "meshcore") == 0);

    // MeshCore frames must never go out with Meshtastic modulation.
    CHECK(radioProfileAllowsMeshTx(RadioProfile::MESHCORE));
    CHECK(!radioProfileAllowsMeshTx(RadioProfile::MESHTASTIC));

    if (failures) return 1;
    std::printf("radio_profile tests passed\n");
    return 0;
}
