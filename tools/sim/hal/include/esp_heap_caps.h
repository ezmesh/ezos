// Simulator stand-in for ESP-IDF heap_caps: every capability is served by
// the host allocator.
#pragma once
#include <cstdlib>
#include <cstddef>
#include <cstdint>
#define MALLOC_CAP_EXEC (1 << 0)
#define MALLOC_CAP_32BIT (1 << 1)
#define MALLOC_CAP_8BIT (1 << 2)
#define MALLOC_CAP_DMA (1 << 3)
#define MALLOC_CAP_SPIRAM (1 << 10)
#define MALLOC_CAP_INTERNAL (1 << 11)
#define MALLOC_CAP_DEFAULT (1 << 12)
#define MALLOC_CAP_IRAM_8BIT (1 << 13)
#define MALLOC_CAP_RETENTION (1 << 14)
inline void* heap_caps_malloc(size_t n, uint32_t) { return malloc(n); }
inline void* heap_caps_calloc(size_t n, size_t s, uint32_t) { return calloc(n, s); }
inline void* heap_caps_realloc(void* p, size_t n, uint32_t) { return realloc(p, n); }
inline void* heap_caps_aligned_alloc(size_t a, size_t n, uint32_t) { return aligned_alloc(a, (n + a - 1) / a * a); }
inline void heap_caps_free(void* p) { free(p); }
inline size_t heap_caps_get_free_size(uint32_t caps) { return (caps & MALLOC_CAP_SPIRAM) ? 6u << 20 : 200u << 10; }
inline size_t heap_caps_get_total_size(uint32_t caps) { return (caps & MALLOC_CAP_SPIRAM) ? 8u << 20 : 320u << 10; }
inline size_t heap_caps_get_largest_free_block(uint32_t caps) { return (caps & MALLOC_CAP_SPIRAM) ? 4u << 20 : 100u << 10; }
inline size_t heap_caps_get_minimum_free_size(uint32_t caps) { return heap_caps_get_free_size(caps); }
inline void heap_caps_malloc_extmem_enable(size_t) {}
inline bool heap_caps_check_integrity_all(bool) { return true; }
typedef struct { size_t total_free_bytes, total_allocated_bytes, largest_free_block, minimum_free_bytes, allocated_blocks, free_blocks, total_blocks; } multi_heap_info_t;
inline void heap_caps_get_info(multi_heap_info_t* i, uint32_t caps) {
    *i = multi_heap_info_t{heap_caps_get_free_size(caps), 1u << 20, heap_caps_get_largest_free_block(caps),
                           heap_caps_get_free_size(caps), 100, 10, 110};
}
inline size_t esp_get_free_heap_size() { return 200u << 10; }
inline size_t esp_get_minimum_free_heap_size() { return 150u << 10; }
