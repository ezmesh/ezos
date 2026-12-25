// Simulator NVS: a typed key/value store per namespace, kept in memory and
// written to a file (sim::config().nvsPath) after changes. Shared by the
// Preferences and <nvs.h> stand-ins. Keeps the rules of the real store
// that firmware code depends on: every entry has a type and a read with
// the wrong type fails, keys are at most 15 characters, strings at most
// 3999 bytes, and a write replaces an entry of any type under that key.
#pragma once
#include <cstdint>
#include <cstring>
#include <map>
#include <string>

namespace sim_nvs {

enum Type { I8, U8, I16, U16, I32, U32, I64, U64, STR, BLOB };

struct Entry {
    Type type;
    std::string bytes;  // integers little-endian, strings without the NUL
};

using Namespace = std::map<std::string, Entry>;

constexpr size_t kMaxKey = 15;
constexpr size_t kMaxStr = 3999;

// All namespaces, keyed by name.
std::map<std::string, Namespace>& namespaces();
bool set(const std::string& ns, const char* key, Type type, const void* data, size_t len);
const Entry* find(const std::string& ns, const char* key, Type type);
bool erase(const std::string& ns, const char* key);
bool clear(const std::string& ns);
// Load from / save to the backing file. save() is cheap when nothing changed.
void load(const std::string& path);
bool save();
bool dirty();

}  // namespace sim_nvs
