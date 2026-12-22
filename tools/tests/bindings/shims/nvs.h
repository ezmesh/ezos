// Host stand-in for the part of ESP-IDF's <nvs.h> that
// ez.storage.list_prefs uses: the entry iterator, over host_nvs.h.
#pragma once
#include "host_nvs.h"

typedef int esp_err_t;
#define ESP_OK 0
#define ESP_ERR_NVS_NOT_FOUND 0x1102

enum nvs_type_t {
    NVS_TYPE_U8 = 0x01, NVS_TYPE_I8 = 0x11, NVS_TYPE_U16 = 0x02, NVS_TYPE_I16 = 0x12,
    NVS_TYPE_U32 = 0x04, NVS_TYPE_I32 = 0x14, NVS_TYPE_U64 = 0x08, NVS_TYPE_I64 = 0x18,
    NVS_TYPE_STR = 0x21, NVS_TYPE_BLOB = 0x42, NVS_TYPE_ANY = 0xff
};

struct nvs_entry_info_t {
    char namespace_name[16];
    char key[16];
    nvs_type_t type;
};

struct host_nvs_iterator {
    std::map<std::string, host_nvs::Entry>::const_iterator it;
};
typedef host_nvs_iterator* nvs_iterator_t;

inline esp_err_t nvs_entry_find(const char*, const char*, nvs_type_t, nvs_iterator_t* out) {
    auto& entries = host_nvs::store().entries;
    if (entries.empty()) { *out = nullptr; return ESP_ERR_NVS_NOT_FOUND; }
    *out = new host_nvs_iterator{entries.begin()};
    return ESP_OK;
}

inline esp_err_t nvs_entry_next(nvs_iterator_t* it) {
    if (++(*it)->it == host_nvs::store().entries.end()) {
        delete *it;
        *it = nullptr;
        return ESP_ERR_NVS_NOT_FOUND;
    }
    return ESP_OK;
}

inline esp_err_t nvs_entry_info(nvs_iterator_t it, nvs_entry_info_t* out) {
    static const nvs_type_t kTypes[] = {NVS_TYPE_I8, NVS_TYPE_U8, NVS_TYPE_I16, NVS_TYPE_U16, NVS_TYPE_I32,
                                        NVS_TYPE_U32, NVS_TYPE_I64, NVS_TYPE_U64, NVS_TYPE_STR, NVS_TYPE_BLOB};
    memset(out, 0, sizeof(*out));
    strncpy(out->namespace_name, "lua_storage", sizeof(out->namespace_name) - 1);
    strncpy(out->key, it->it->first.c_str(), sizeof(out->key) - 1);
    out->type = kTypes[it->it->second.type];
    return ESP_OK;
}

inline void nvs_release_iterator(nvs_iterator_t it) { delete it; }
