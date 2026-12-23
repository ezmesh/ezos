// Host stand-in for the Arduino-ESP32 Preferences library on top of
// host_nvs.h. Only the calls prefs_bindings.cpp makes are provided, with
// the return values and type rules of the real library (core 4.x): put*
// returns the bytes written or 0 on failure, get* returns the default when
// the key is missing or holds another type, putBool stores a uint8 and
// putFloat stores a 4-byte blob.
#pragma once
#include <string>
#include "host_nvs.h"

typedef std::string String;

enum PreferenceType { PT_I8, PT_U8, PT_I16, PT_U16, PT_I32, PT_U32, PT_I64, PT_U64, PT_STR, PT_BLOB, PT_INVALID };

class Preferences {
public:
    bool begin(const char*, bool = false) { _started = true; return true; }

    bool clear() {
        if (!_started || host_nvs::store().failWrites) return false;
        host_nvs::store().entries.clear();
        return true;
    }
    bool remove(const char* key) {
        if (!_started || !key || host_nvs::store().failWrites) return false;
        return host_nvs::store().entries.erase(key) > 0;
    }

    size_t putUChar(const char* k, uint8_t v) { return put(k, host_nvs::U8, &v, 1); }
    size_t putBool(const char* k, bool v) { return putUChar(k, v ? 1 : 0); }
    size_t putInt(const char* k, int32_t v) { return put(k, host_nvs::I32, &v, 4); }
    size_t putFloat(const char* k, float v) { return put(k, host_nvs::BLOB, &v, sizeof(v)); }
    size_t putString(const char* k, const char* v) {
        if (!v) return 0;
        // Like the real library this reports strlen, so storing "" returns 0
        // even though the entry was written.
        return put(k, host_nvs::STR, v, strlen(v)) ? strlen(v) : 0;
    }

    PreferenceType getType(const char* key) {
        if (!_started || !key || strlen(key) > host_nvs::kMaxKey) return PT_INVALID;
        auto it = host_nvs::store().entries.find(key);
        if (it == host_nvs::store().entries.end()) return PT_INVALID;
        return static_cast<PreferenceType>(it->second.type);
    }
    bool isKey(const char* key) { return getType(key) != PT_INVALID; }

    int8_t getChar(const char* k, int8_t d = 0) { return get(k, host_nvs::I8, d); }
    uint8_t getUChar(const char* k, uint8_t d = 0) { return get(k, host_nvs::U8, d); }
    int16_t getShort(const char* k, int16_t d = 0) { return get(k, host_nvs::I16, d); }
    uint16_t getUShort(const char* k, uint16_t d = 0) { return get(k, host_nvs::U16, d); }
    int32_t getInt(const char* k, int32_t d = 0) { return get(k, host_nvs::I32, d); }
    uint32_t getUInt(const char* k, uint32_t d = 0) { return get(k, host_nvs::U32, d); }
    int64_t getLong64(const char* k, int64_t d = 0) { return get(k, host_nvs::I64, d); }
    uint64_t getULong64(const char* k, uint64_t d = 0) { return get(k, host_nvs::U64, d); }
    bool getBool(const char* k, bool d = false) { return getUChar(k, d ? 1 : 0) == 1; }
    size_t getBytesLength(const char* k) {
        const host_nvs::Entry* e = _started ? host_nvs::find(k, host_nvs::BLOB) : nullptr;
        return e ? e->bytes.size() : 0;
    }
    float getFloat(const char* k, float d = 0) {
        // The real library copies the blob only when it fits in a float.
        const host_nvs::Entry* e = _started ? host_nvs::find(k, host_nvs::BLOB) : nullptr;
        if (!e || e->bytes.empty() || e->bytes.size() > sizeof(float)) return d;
        float v = d;
        memcpy(&v, e->bytes.data(), e->bytes.size());
        return v;
    }
    String getString(const char* k, const char* d = "") {
        const host_nvs::Entry* e = _started ? host_nvs::find(k, host_nvs::STR) : nullptr;
        return e ? e->bytes : String(d);
    }

private:
    size_t put(const char* k, host_nvs::Type t, const void* v, size_t n) {
        if (!_started) return 0;
        return host_nvs::set(k, t, v, n) ? n : 0;
    }
    template <typename T>
    T get(const char* k, host_nvs::Type t, T d) {
        const host_nvs::Entry* e = _started ? host_nvs::find(k, t) : nullptr;
        if (!e || e->bytes.size() != sizeof(T)) return d;
        T v;
        memcpy(&v, e->bytes.data(), sizeof(T));
        return v;
    }
    bool _started = false;
};
