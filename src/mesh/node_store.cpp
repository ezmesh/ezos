#include "node_store.h"
#include "node_info.h"
#include "../hardware/sd_manager.h"

#include <Arduino.h>
#include <Preferences.h>
#include <SD.h>
#include <FS.h>

#include <algorithm>
#include <cstring>
#include <ctime>

NodeStore::Backend NodeStore::chooseBackend() {
    // ensureMounted() is cheap when the card is already up; on a device
    // booted without SD it returns false on first call and we fall back
    // to NVS. The decision is re-made on every save/load to handle
    // late-insert (the SD takes precedence the moment it appears).
    return SDManager::ensureMounted() ? Backend::Sd : Backend::Nvs;
}

// -----------------------------------------------------------------------------
// SD backend
// -----------------------------------------------------------------------------

bool NodeStore::loadFromSd(std::vector<NodeInfo>& nodes) {
    SDManager::ScopedLock lk;
    if (!SD.exists(kSdPath)) return false;
    File f = SDManager::openWithRetry(&SD, kSdPath, FILE_READ);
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

    return deserialize(buf.data(), sz, nodes);
}

bool NodeStore::saveToSd(const std::vector<NodeInfo>& nodes) {
    SDManager::ScopedLock lk;
    auto buf = serialize(nodes, kSdMaxNodes);

    // Write to a tmp file then rename to make the swap atomic. A
    // power loss mid-write only loses the *previous* save, never
    // corrupts the active blob.
    const char* tmpPath = "/sd/nodes.bin.tmp";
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
