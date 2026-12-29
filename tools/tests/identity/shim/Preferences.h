// Host stand-in for Arduino-ESP32 Preferences: one in-memory namespace
// map, enough for src/mesh/identity.cpp (bytes + strings).
#pragma once
#include <cstdint>
#include <cstring>
#include <map>
#include <string>
#include <vector>

typedef std::string String;

namespace fake_nvs {
struct Entry { bool isStr; std::vector<uint8_t> bytes; };
inline std::map<std::string, Entry>& store() { static std::map<std::string, Entry> m; return m; }
inline std::string key(const char* ns, const char* k) { return std::string(ns) + "/" + k; }
}  // namespace fake_nvs

class Preferences {
public:
    bool begin(const char* ns, bool readOnly = false) { _ns = ns; _ro = readOnly; return true; }
    void end() {}
    bool isKey(const char* k) { return fake_nvs::store().count(fake_nvs::key(_ns.c_str(), k)) > 0; }
    bool remove(const char* k) {
        if (_ro) return false;
        return fake_nvs::store().erase(fake_nvs::key(_ns.c_str(), k)) > 0;
    }
    size_t putBytes(const char* k, const void* v, size_t n) {
        if (_ro) return 0;
        auto p = static_cast<const uint8_t*>(v);
        fake_nvs::store()[fake_nvs::key(_ns.c_str(), k)] = {false, std::vector<uint8_t>(p, p + n)};
        return n;
    }
    size_t getBytesLength(const char* k) {
        auto* e = find(k, false);
        return e ? e->bytes.size() : 0;
    }
    size_t getBytes(const char* k, void* out, size_t max) {
        auto* e = find(k, false);
        if (!e || e->bytes.size() > max) return 0;
        memcpy(out, e->bytes.data(), e->bytes.size());
        return e->bytes.size();
    }
    size_t putString(const char* k, const char* v) {
        if (_ro || !v) return 0;
        fake_nvs::store()[fake_nvs::key(_ns.c_str(), k)] = {true, std::vector<uint8_t>(v, v + strlen(v))};
        return strlen(v);
    }
    String getString(const char* k, const char* d = "") {
        auto* e = find(k, true);
        return e ? String(e->bytes.begin(), e->bytes.end()) : String(d);
    }
private:
    fake_nvs::Entry* find(const char* k, bool str) {
        auto it = fake_nvs::store().find(fake_nvs::key(_ns.c_str(), k));
        if (it == fake_nvs::store().end() || it->second.isStr != str) return nullptr;
        return &it->second;
    }
    std::string _ns;
    bool _ro = false;
};
