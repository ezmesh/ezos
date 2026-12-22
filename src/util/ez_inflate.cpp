#include "ez_inflate.h"

#include <esp_heap_caps.h>
#include <stdlib.h>

#include "miniz.h"  // ROM miniz (tinfl only; MINIZ_NO_ZLIB_APIS in ROM build)

namespace ez_inflate {

static void* psram_alloc(size_t n) {
    void* p = heap_caps_malloc(n, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    return p ? p : malloc(n);
}

bool inflate_exact(const uint8_t* in, size_t in_len, uint8_t* out,
                   size_t out_len, bool zlib_header) {
    tinfl_decompressor* d = (tinfl_decompressor*)psram_alloc(sizeof(tinfl_decompressor));
    if (!d) return false;
    tinfl_init(d);
    size_t in_n = in_len;
    size_t out_n = out_len;
    // The whole output buffer is available, so no 32 KB wrapping
    // dictionary is needed: back-references read straight from `out`.
    int flags = TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF |
                (zlib_header ? TINFL_FLAG_PARSE_ZLIB_HEADER : 0);
    tinfl_status st = tinfl_decompress(d, in, &in_n, out, out, &out_n, flags);
    free(d);
    return st == TINFL_STATUS_DONE && out_n == out_len;
}

char* inflate_alloc(const uint8_t* in, size_t in_len, size_t out_len) {
    char* buf = (char*)psram_alloc(out_len + 1);
    if (!buf) return nullptr;
    if (!inflate_exact(in, in_len, (uint8_t*)buf, out_len)) {
        free(buf);
        return nullptr;
    }
    buf[out_len] = '\0';
    return buf;
}

}  // namespace ez_inflate
