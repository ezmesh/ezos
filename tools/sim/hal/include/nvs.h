// Simulator stand-in for the part of ESP-IDF's <nvs.h> the firmware uses:
// the entry iterator and usage statistics, over sim_nvs.h.
#pragma once
#include <string>
#include <vector>
#include "esp_err.h"
#include "sim_nvs.h"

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

struct sim_nvs_iterator {
    std::vector<nvs_entry_info_t> items;
    size_t pos = 0;
};
typedef sim_nvs_iterator* nvs_iterator_t;

typedef struct {
    size_t used_entries, free_entries, available_entries, total_entries, namespace_count;
} nvs_stats_t;

esp_err_t nvs_entry_find(const char* part, const char* ns, nvs_type_t type, nvs_iterator_t* out);
esp_err_t nvs_entry_next(nvs_iterator_t* it);
esp_err_t nvs_entry_info(nvs_iterator_t it, nvs_entry_info_t* out);
inline void nvs_release_iterator(nvs_iterator_t it) { delete it; }
esp_err_t nvs_get_stats(const char* part, nvs_stats_t* out);
