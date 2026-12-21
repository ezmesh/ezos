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

}  // namespace ez_inflate
