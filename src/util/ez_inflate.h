// One-shot raw-deflate / zlib inflate on top of the ESP32 ROM miniz
// (tinfl). Used by the firmware-embedded Lua bytecode and docs, which the
// build stores deflated (scripts/embed_lua_scripts.py).
#pragma once

#include <cstddef>
#include <cstdint>

namespace ez_inflate {

// Inflate `in` (raw deflate, or zlib when `zlib_header`) into `out`, which
// must be exactly `out_len` bytes: the stream has to produce that many bytes
// and end there. The decompressor state (~11 KB) is heap-allocated in PSRAM,
// never on the caller's stack. Returns false on a corrupt stream, a size
// mismatch or out of memory.
bool inflate_exact(const uint8_t* in, size_t in_len, uint8_t* out,
                   size_t out_len, bool zlib_header = false);

// Allocate `out_len + 1` bytes (PSRAM preferred), inflate into it and
// NUL-terminate. Returns nullptr on failure. Release with free().
char* inflate_alloc(const uint8_t* in, size_t in_len, size_t out_len);

// A shared deflate dictionary as embedded by scripts/embed_lua_scripts.py:
// `size` bytes (at most 32 KB), stored raw-deflated in `data`/`csize`.
struct Dictionary {
    const uint8_t* data;
    size_t csize;
    size_t size;
};

// Like inflate_alloc(), for a stream compressed with `dict` as preset
// dictionary (zlib zdict). The first call inflates the dictionary into a
// persistent PSRAM workspace (dictionary + 64 KB, kept for the rest of the
// run); modules are inflated after it and copied out.
char* inflate_alloc_dict(const uint8_t* in, size_t in_len, size_t out_len,
                         const Dictionary& dict);

}  // namespace ez_inflate
