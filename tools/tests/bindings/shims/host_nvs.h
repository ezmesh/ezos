// In-memory stand-in for one NVS namespace, shared by the Preferences and
// <nvs.h> shims. It keeps the rules of the real store that the bindings
// depend on: every entry has a type, a read with the wrong type fails,
// keys are at most 15 characters, and a string is at most 3999 bytes.
#pragma once
#include <cstdint>
#include <cstring>
#include <map>
#include <string>

namespace host_nvs {

enum Type { I8, U8, I16, U16, I32, U32, I64, U64, STR, BLOB };

struct Entry {
    Type type;
    std::string bytes;  // integers little-endian, strings without the NUL
};

struct Store {
    std::map<std::string, Entry> entries;
    // When true every write fails, as it does on a full NVS partition.
    bool failWrites = false;
};

inline Store& store() {
    static Store s;
    return s;
}

constexpr size_t kMaxKey = 15;
constexpr size_t kMaxStr = 3999;

// Writes replace an entry of any type under the same key, as ESP-IDF does.
inline bool set(const char* key, Type type, const void* data, size_t len) {
    if (!key || !*key || strlen(key) > kMaxKey) return false;
    if (store().failWrites) return false;
    if (type == STR && len > kMaxStr) return false;
    store().entries[key] = Entry{type, std::string(static_cast<const char*>(data), len)};
    return true;
}

inline const Entry* find(const char* key, Type type) {
    if (!key || strlen(key) > kMaxKey) return nullptr;
    auto it = store().entries.find(key);
    if (it == store().entries.end() || it->second.type != type) return nullptr;
    return &it->second;
}

}  // namespace host_nvs
