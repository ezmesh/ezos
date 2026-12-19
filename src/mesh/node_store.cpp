#include "node_store.h"
#include "node_info.h"
#ifndef EZ_NO_SD
#include "../hardware/sd_manager.h"
#endif

#include <Arduino.h>
#include <Preferences.h>
#ifndef EZ_NO_SD
#include <SD.h>
#endif
#include <FS.h>

#include <algorithm>
#include <cstring>
#include <ctime>

NodeStore::Backend NodeStore::chooseBackend() {
    // ensureMounted() is cheap when the card is already up; on a device
    // booted without SD it returns false on first call and we fall back
    // to NVS. The decision is re-made on every save/load to handle
    // late-insert (the SD takes precedence the moment it appears).
#ifdef EZ_NO_SD
    return Backend::Nvs;
#else
    return SDManager::ensureMounted() ? Backend::Sd : Backend::Nvs;
#endif
}

// -----------------------------------------------------------------------------
// SD backend
// -----------------------------------------------------------------------------

#ifdef EZ_NO_SD
// Boards without an SD slot only ever pick the NVS backend.
bool NodeStore::loadFromSd(std::vector<NodeInfo>&) { return false; }
bool NodeStore::saveToSd(const std::vector<NodeInfo>&) { return false; }
#else
bool NodeStore::loadFromSd(std::vector<NodeInfo>& nodes) {
    SDManager::ScopedLock lk;
    // Older firmware included Lua's virtual mount prefix in native paths.
    // Prefer the root cache; only import the nested cache if it is absent.
    const char* legacyPath = "/sd/nodes.bin";
    bool legacy = !SD.exists(kSdPath);
    const char* path = legacy ? legacyPath : kSdPath;
    if (!SD.exists(path)) return false;
    File f = SDManager::openWithRetry(&SD, path, FILE_READ);
    if (!f) return false;

    size_t sz = f.size();
    if (sz == 0 || sz > 64 * 1024) {  // sanity cap
        f.close();
        return false;
    }
    std::vector<uint8_t> buf(sz);
    size_t read = f.read(buf.data(), sz);
    f.close();
    if (read != sz) return false;

    if (!deserialize(buf.data(), sz, nodes)) return false;
    // Move the validated bytes unchanged so timestamps and format survive.
    // A failed rename leaves the legacy cache available on the next boot.
    if (legacy) SD.rename(legacyPath, kSdPath);
    return true;
}

bool NodeStore::saveToSd(const std::vector<NodeInfo>& nodes) {
    SDManager::ScopedLock lk;
    auto buf = serialize(nodes, kSdMaxNodes);

    // Finish writing the replacement before touching the active cache.
    const char* tmpPath = "/nodes.bin.tmp";
    File f = SDManager::openWithRetry(&SD, tmpPath, FILE_WRITE);
    if (!f) return false;
    size_t wrote = f.write(buf.data(), buf.size());
    f.close();
    if (wrote != buf.size()) {
        SD.remove(tmpPath);
        return false;
    }

    // SD.rename() on FAT cannot overwrite an existing file; remove the
    // target first, then rename the tmp into place.
    if (SD.exists(kSdPath)) SD.remove(kSdPath);
    if (!SD.rename(tmpPath, kSdPath)) {
        SD.remove(tmpPath);
        return false;
    }
    return true;
}
#endif

// -----------------------------------------------------------------------------
// NVS backend
// -----------------------------------------------------------------------------

bool NodeStore::loadFromNvs(std::vector<NodeInfo>& nodes) {
    Preferences prefs;
    if (!prefs.begin(kNvsNamespace, true)) return false;
    size_t sz = prefs.getBytesLength(kNvsKey);
    if (sz == 0) { prefs.end(); return false; }
    std::vector<uint8_t> buf(sz);
    size_t got = prefs.getBytes(kNvsKey, buf.data(), sz);
    prefs.end();
    if (got != sz) return false;
    return deserialize(buf.data(), sz, nodes);
}

bool NodeStore::saveToNvs(const std::vector<NodeInfo>& nodes) {
    auto buf = serialize(nodes, kNvsMaxNodes);
    Preferences prefs;
    if (!prefs.begin(kNvsNamespace, false)) return false;
    size_t wrote = prefs.putBytes(kNvsKey, buf.data(), buf.size());
    prefs.end();
    return wrote == buf.size();
}

// -----------------------------------------------------------------------------
// Public API
// -----------------------------------------------------------------------------

bool NodeStore::load(std::vector<NodeInfo>& nodes) {
    switch (chooseBackend()) {
        case Backend::Sd:
            if (loadFromSd(nodes)) return true;
            // SD present but no file (or corrupt) -- try NVS in case
            // the user moved from NVS-only to SD without copying.
            return loadFromNvs(nodes);
        case Backend::Nvs:
        default:
            return loadFromNvs(nodes);
    }
}

bool NodeStore::save(const std::vector<NodeInfo>& nodes) {
    switch (chooseBackend()) {
        case Backend::Sd:  return saveToSd(nodes);
        case Backend::Nvs:
        default:           return saveToNvs(nodes);
    }
}
