// Simulator NVS store (sim_nvs.h) and the <nvs.h> iterator over it.
//
// File format, one entry per line: <namespace> <key> <type> <hex bytes>.
// Keys and namespaces never contain spaces (NVS limits them to 15
// printable characters), so the line splits on whitespace.
#include "sim_nvs.h"
#include <nvs.h>
#include <cstdio>
#include <fstream>
#include <sstream>

namespace sim_nvs {

static std::string g_path;
static bool g_dirty = false;

std::map<std::string, Namespace>& namespaces() {
    static std::map<std::string, Namespace> m;
    return m;
}

bool set(const std::string& ns, const char* key, Type type, const void* data, size_t len) {
    if (!key || !*key || strlen(key) > kMaxKey) return false;
    if (type == STR && len > kMaxStr) return false;
    Entry e{type, std::string(static_cast<const char*>(data), len)};
    auto& n = namespaces()[ns];
    auto it = n.find(key);
    if (it != n.end() && it->second.type == e.type && it->second.bytes == e.bytes) return true;
    n[key] = std::move(e);
    g_dirty = true;
    return true;
}

const Entry* find(const std::string& ns, const char* key, Type type) {
    if (!key || strlen(key) > kMaxKey) return nullptr;
    auto nit = namespaces().find(ns);
    if (nit == namespaces().end()) return nullptr;
    auto it = nit->second.find(key);
    if (it == nit->second.end() || it->second.type != type) return nullptr;
    return &it->second;
}

bool erase(const std::string& ns, const char* key) {
    auto nit = namespaces().find(ns);
    if (nit == namespaces().end()) return false;
    bool removed = nit->second.erase(key) > 0;
    g_dirty |= removed;
    return removed;
}

bool clear(const std::string& ns) {
    namespaces()[ns].clear();
    g_dirty = true;
    return true;
}

void load(const std::string& path) {
    g_path = path;
    std::ifstream in(path);
    std::string line;
    while (std::getline(in, line)) {
        std::istringstream ls(line);
        std::string ns, key, hex;
        int type = -1;
        if (!(ls >> ns >> key >> type)) continue;
        ls >> hex;  // empty for "" strings and blobs
        if (type < I8 || type > BLOB || hex.size() % 2) continue;
        std::string bytes;
        for (size_t i = 0; i < hex.size(); i += 2) bytes += (char)std::stoi(hex.substr(i, 2), nullptr, 16);
        namespaces()[ns][key] = Entry{(Type)type, bytes};
    }
    g_dirty = false;
}

bool dirty() { return g_dirty; }

bool save() {
    if (!g_dirty || g_path.empty()) return true;
    std::string tmp = g_path + ".tmp";
    FILE* f = fopen(tmp.c_str(), "w");
    if (!f) return false;
    for (auto& [ns, entries] : namespaces()) {
        for (auto& [key, e] : entries) {
            fprintf(f, "%s %s %d ", ns.c_str(), key.c_str(), (int)e.type);
            for (unsigned char c : e.bytes) fprintf(f, "%02x", c);
            fputc('\n', f);
        }
    }
    bool ok = fclose(f) == 0 && rename(tmp.c_str(), g_path.c_str()) == 0;
    if (ok) g_dirty = false;
    return ok;
}

}  // namespace sim_nvs

static nvs_type_t toNvsType(sim_nvs::Type t) {
    static const nvs_type_t kTypes[] = {NVS_TYPE_I8, NVS_TYPE_U8, NVS_TYPE_I16, NVS_TYPE_U16, NVS_TYPE_I32,
                                        NVS_TYPE_U32, NVS_TYPE_I64, NVS_TYPE_U64, NVS_TYPE_STR, NVS_TYPE_BLOB};
    return kTypes[t];
}

esp_err_t nvs_entry_find(const char*, const char* ns, nvs_type_t type, nvs_iterator_t* out) {
    auto* it = new sim_nvs_iterator;
    for (auto& [name, entries] : sim_nvs::namespaces()) {
        if (ns && name != ns) continue;
        for (auto& [key, e] : entries) {
            if (type != NVS_TYPE_ANY && toNvsType(e.type) != type) continue;
            nvs_entry_info_t info{};
            snprintf(info.namespace_name, sizeof(info.namespace_name), "%s", name.c_str());
            snprintf(info.key, sizeof(info.key), "%s", key.c_str());
            info.type = toNvsType(e.type);
            it->items.push_back(info);
        }
    }
    if (it->items.empty()) {
        delete it;
        *out = nullptr;
        return ESP_ERR_NVS_NOT_FOUND;
    }
    *out = it;
    return ESP_OK;
}

esp_err_t nvs_entry_next(nvs_iterator_t* it) {
    if (!*it) return ESP_ERR_NVS_NOT_FOUND;
    if (++(*it)->pos >= (*it)->items.size()) {
        delete *it;
        *it = nullptr;
        return ESP_ERR_NVS_NOT_FOUND;
    }
    return ESP_OK;
}

esp_err_t nvs_entry_info(nvs_iterator_t it, nvs_entry_info_t* out) {
    if (!it) return ESP_ERR_INVALID_ARG;
    *out = it->items[it->pos];
    return ESP_OK;
}

esp_err_t nvs_get_stats(const char*, nvs_stats_t* out) {
    size_t used = 0;
    for (auto& [name, entries] : sim_nvs::namespaces()) used += entries.size() + 1;
    // 20 KiB partition = 5 pages x 126 entries.
    out->total_entries = 630;
    out->used_entries = used;
    out->free_entries = used < 630 ? 630 - used : 0;
    out->available_entries = out->free_entries;
    out->namespace_count = sim_nvs::namespaces().size();
    return ESP_OK;
}
