// Simulator stand-in for the Arduino-ESP32 Preferences library on top of
// sim_nvs.h, with the return values and type rules of the real library
// (core 4.x): put* returns the bytes written or 0 on failure, get* returns
// the default when the key is missing or holds another type, putBool
// stores a uint8 and putFloat/putDouble store blobs.
#pragma once
#include "Arduino.h"
#include <string>
#include "WString.h"
#include "sim_nvs.h"

enum PreferenceType { PT_I8, PT_U8, PT_I16, PT_U16, PT_I32, PT_U32, PT_I64, PT_U64, PT_STR, PT_BLOB, PT_INVALID };

class Preferences {
public:
    bool begin(const char* name, bool readOnly = false, const char* = nullptr) {
        if (!name || strlen(name) > sim_nvs::kMaxKey) return false;
        _ns = name;
        _ro = readOnly;
        _started = true;
        // A read-only open of a namespace that was never written fails on
        // the device (NVS_NOT_FOUND); keep that so callers' fallbacks run.
        if (readOnly && !sim_nvs::namespaces().count(_ns)) { _started = false; return false; }
        sim_nvs::namespaces()[_ns];
        return true;
    }
    void end() { _started = false; }
    bool clear() { return _started && !_ro && sim_nvs::clear(_ns); }
    bool remove(const char* key) { return _started && !_ro && key && sim_nvs::erase(_ns, key); }
    size_t freeEntries() { return 400; }

    size_t putChar(const char* k, int8_t v) { return put(k, sim_nvs::I8, &v, 1); }
    size_t putUChar(const char* k, uint8_t v) { return put(k, sim_nvs::U8, &v, 1); }
    size_t putShort(const char* k, int16_t v) { return put(k, sim_nvs::I16, &v, 2); }
    size_t putUShort(const char* k, uint16_t v) { return put(k, sim_nvs::U16, &v, 2); }
    size_t putInt(const char* k, int32_t v) { return put(k, sim_nvs::I32, &v, 4); }
    size_t putUInt(const char* k, uint32_t v) { return put(k, sim_nvs::U32, &v, 4); }
    size_t putLong(const char* k, int32_t v) { return putInt(k, v); }
    size_t putULong(const char* k, uint32_t v) { return putUInt(k, v); }
    size_t putLong64(const char* k, int64_t v) { return put(k, sim_nvs::I64, &v, 8); }
    size_t putULong64(const char* k, uint64_t v) { return put(k, sim_nvs::U64, &v, 8); }
    size_t putBool(const char* k, bool v) { return putUChar(k, v ? 1 : 0); }
    size_t putFloat(const char* k, float v) { return put(k, sim_nvs::BLOB, &v, sizeof(v)); }
    size_t putDouble(const char* k, double v) { return put(k, sim_nvs::BLOB, &v, sizeof(v)); }
    size_t putString(const char* k, const char* v) {
        if (!v) return 0;
        return put(k, sim_nvs::STR, v, strlen(v)) ? strlen(v) : 0;
    }
    size_t putString(const char* k, const String& v) { return putString(k, v.c_str()); }
    size_t putBytes(const char* k, const void* v, size_t n) { return put(k, sim_nvs::BLOB, v, n); }

    PreferenceType getType(const char* key) {
        if (!_started || !key || strlen(key) > sim_nvs::kMaxKey) return PT_INVALID;
        auto& ns = sim_nvs::namespaces()[_ns];
        auto it = ns.find(key);
        if (it == ns.end()) return PT_INVALID;
        return static_cast<PreferenceType>(it->second.type);
    }
    bool isKey(const char* key) { return getType(key) != PT_INVALID; }

    int8_t getChar(const char* k, int8_t d = 0) { return get(k, sim_nvs::I8, d); }
    uint8_t getUChar(const char* k, uint8_t d = 0) { return get(k, sim_nvs::U8, d); }
    int16_t getShort(const char* k, int16_t d = 0) { return get(k, sim_nvs::I16, d); }
    uint16_t getUShort(const char* k, uint16_t d = 0) { return get(k, sim_nvs::U16, d); }
    int32_t getInt(const char* k, int32_t d = 0) { return get(k, sim_nvs::I32, d); }
    uint32_t getUInt(const char* k, uint32_t d = 0) { return get(k, sim_nvs::U32, d); }
    int32_t getLong(const char* k, int32_t d = 0) { return getInt(k, d); }
    uint32_t getULong(const char* k, uint32_t d = 0) { return getUInt(k, d); }
    int64_t getLong64(const char* k, int64_t d = 0) { return get(k, sim_nvs::I64, d); }
    uint64_t getULong64(const char* k, uint64_t d = 0) { return get(k, sim_nvs::U64, d); }
    bool getBool(const char* k, bool d = false) { return getUChar(k, d ? 1 : 0) == 1; }
    size_t getBytesLength(const char* k) {
        const sim_nvs::Entry* e = _started ? sim_nvs::find(_ns, k, sim_nvs::BLOB) : nullptr;
        return e ? e->bytes.size() : 0;
    }
    size_t getBytes(const char* k, void* buf, size_t maxLen) {
        const sim_nvs::Entry* e = _started ? sim_nvs::find(_ns, k, sim_nvs::BLOB) : nullptr;
        if (!e || e->bytes.size() > maxLen) return 0;
        memcpy(buf, e->bytes.data(), e->bytes.size());
        return e->bytes.size();
    }
    float getFloat(const char* k, float d = 0) {
        const sim_nvs::Entry* e = _started ? sim_nvs::find(_ns, k, sim_nvs::BLOB) : nullptr;
        if (!e || e->bytes.empty() || e->bytes.size() > sizeof(float)) return d;
        float v = d;
        memcpy(&v, e->bytes.data(), e->bytes.size());
        return v;
    }
    double getDouble(const char* k, double d = 0) {
        const sim_nvs::Entry* e = _started ? sim_nvs::find(_ns, k, sim_nvs::BLOB) : nullptr;
        if (!e || e->bytes.size() != sizeof(double)) return d;
        double v;
        memcpy(&v, e->bytes.data(), sizeof(v));
        return v;
    }
    String getString(const char* k, const char* d = "") {
        const sim_nvs::Entry* e = _started ? sim_nvs::find(_ns, k, sim_nvs::STR) : nullptr;
        return e ? String(e->bytes) : String(d);
    }
    String getString(const char* k, const String& d) { return getString(k, d.c_str()); }
    size_t getString(const char* k, char* buf, size_t maxLen) {
        const sim_nvs::Entry* e = _started ? sim_nvs::find(_ns, k, sim_nvs::STR) : nullptr;
        if (!e || e->bytes.size() + 1 > maxLen) return 0;
        memcpy(buf, e->bytes.data(), e->bytes.size());
        buf[e->bytes.size()] = 0;
        return e->bytes.size() + 1;
    }

private:
    size_t put(const char* k, sim_nvs::Type t, const void* v, size_t n) {
        if (!_started || _ro) return 0;
        return sim_nvs::set(_ns, k, t, v, n) ? n : 0;
    }
    template <typename T>
    T get(const char* k, sim_nvs::Type t, T d) {
        const sim_nvs::Entry* e = _started ? sim_nvs::find(_ns, k, t) : nullptr;
        if (!e || e->bytes.size() != sizeof(T)) return d;
        T v;
        memcpy(&v, e->bytes.data(), sizeof(T));
        return v;
    }
    std::string _ns;
    bool _started = false;
    bool _ro = false;
};
