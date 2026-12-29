#include "ez_inflate.h"

#include <esp_heap_caps.h>
#include <stdlib.h>
#include <string.h>

#include <mutex>

#include "miniz.h"  // ROM miniz (tinfl only; MINIZ_NO_ZLIB_APIS in ROM build)

namespace ez_inflate {

static void* psram_alloc(size_t n) {
    void* p = heap_caps_malloc(n, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    return p ? p : malloc(n);
}

// Inflate into out[prefix_len .. prefix_len + out_len). tinfl allows
// back-references anywhere from `out` onward, so the first prefix_len bytes
// act as a preset dictionary.
static bool inflate_after(const uint8_t* in, size_t in_len, uint8_t* out,
                          size_t prefix_len, size_t out_len, bool zlib_header) {
    tinfl_decompressor* d = (tinfl_decompressor*)psram_alloc(sizeof(tinfl_decompressor));
    if (!d) return false;
    tinfl_init(d);
    size_t in_n = in_len;
    size_t out_n = out_len;
    // The whole output buffer is available, so no 32 KB wrapping
    // dictionary is needed: back-references read straight from `out`.
    int flags = TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF |
                (zlib_header ? TINFL_FLAG_PARSE_ZLIB_HEADER : 0);
    tinfl_status st = tinfl_decompress(d, in, &in_n, out, out + prefix_len, &out_n, flags);
    free(d);
    return st == TINFL_STATUS_DONE && out_n == out_len;
}

bool inflate_exact(const uint8_t* in, size_t in_len, uint8_t* out,
                   size_t out_len, bool zlib_header) {
    return inflate_after(in, in_len, out, 0, out_len, zlib_header);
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

// Dictionary loads work in one persistent PSRAM workspace: the inflated
// dictionary followed by room for a module of up to kWorkOut bytes. The
// dictionary is inflated into it once, never overwritten, and each load
// inflates after it and copies only the module out. That keeps the per-load
// cost at one module-sized copy instead of copying the 32 KB dictionary
// (measured: ~2 ms per module on the T-Deck when it was copied each time).
// Built on first use; C++ runs the initializer on one thread only (loads
// come from the Lua task and the AsyncIO task). The mutex serialises use
// of the output area; a caller that finds it busy, or a module larger than
// kWorkOut, takes the slow path through its own buffer.
static constexpr size_t kWorkOut = 64 * 1024;

struct Workspace {
    uint8_t* buf = nullptr;  // dict.size + kWorkOut bytes, dictionary first
    const Dictionary* dict = nullptr;
    std::mutex lock;
};

static Workspace* workspace(const Dictionary& dict) {
    static Workspace ws;
    static bool ready = [&]() {
        ws.buf = (uint8_t*)psram_alloc(dict.size + kWorkOut);
        if (ws.buf && !inflate_exact(dict.data, dict.csize, ws.buf, dict.size)) {
            free(ws.buf);
            ws.buf = nullptr;
        }
        ws.dict = &dict;
        return ws.buf != nullptr;
    }();
    // The firmware embeds exactly one dictionary; refuse any other.
    return ready && ws.dict == &dict ? &ws : nullptr;
}

char* inflate_alloc_dict(const uint8_t* in, size_t in_len, size_t out_len,
                         const Dictionary& dict) {
    Workspace* ws = workspace(dict);
    if (!ws) return nullptr;
    char* out = (char*)psram_alloc(out_len + 1);
    if (!out) return nullptr;

    if (out_len <= kWorkOut && ws->lock.try_lock()) {
        bool ok = inflate_after(in, in_len, ws->buf, dict.size, out_len, false);
        if (ok) memcpy(out, ws->buf + dict.size, out_len);
        ws->lock.unlock();
        if (!ok) {
            free(out);
            return nullptr;
        }
        out[out_len] = '\0';
        return out;
    }

    // Slow path: a private dictionary copy in front of the output.
    free(out);
    uint8_t* buf = (uint8_t*)psram_alloc(dict.size + out_len + 1);
    if (!buf) return nullptr;
    memcpy(buf, ws->buf, dict.size);
    if (!inflate_after(in, in_len, buf, dict.size, out_len, false)) {
        free(buf);
        return nullptr;
    }
    // Callers free() the returned pointer, so the module has to start the
    // allocation: slide it over the dictionary copy and trim the tail.
    memmove(buf, buf + dict.size, out_len);
    buf[out_len] = '\0';
    void* shrunk = heap_caps_realloc(buf, out_len + 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    return (char*)(shrunk ? shrunk : buf);
}

}  // namespace ez_inflate
