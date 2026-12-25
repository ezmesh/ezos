#pragma once
#include <cstdint>
#include <cstring>
typedef struct {
    uint32_t magic_word, secure_version, reserv1[2];
    char version[32], project_name[32], time[16], date[16], idf_ver[32];
    uint8_t app_elf_sha256[32];
} esp_app_desc_t;
inline int esp_app_get_elf_sha256(char* dst, size_t size) {
    // Stable fake hash: the simulator has no app image.
    const char* h = "5151515151515151";
    size_t n = size ? (strlen(h) < size - 1 ? strlen(h) : size - 1) : 0;
    memcpy(dst, h, n);
    if (size) dst[n] = 0;
    return (int)n;
}
const esp_app_desc_t* esp_app_get_description();
