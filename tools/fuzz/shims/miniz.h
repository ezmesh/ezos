// Host stand-in for the ESP32 ROM miniz header, covering the tinfl calls that
// ez.compression.inflate makes. zlib does the actual inflating.
#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <zlib.h>

typedef uint8_t mz_uint8;
enum tinfl_status {
    TINFL_STATUS_FAILED_CANNOT_MAKE_PROGRESS = -4,
    TINFL_STATUS_BAD_PARAM = -3,
    TINFL_STATUS_ADLER32_MISMATCH = -2,
    TINFL_STATUS_FAILED = -1,
    TINFL_STATUS_DONE = 0,
    TINFL_STATUS_NEEDS_MORE_INPUT = 1,
    TINFL_STATUS_HAS_MORE_OUTPUT = 2
};
#define TINFL_FLAG_PARSE_ZLIB_HEADER 1
#define TINFL_FLAG_HAS_MORE_INPUT 2
#define TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF 4
#define TINFL_FLAG_COMPUTE_ADLER32 8

struct tinfl_decompressor { int unused; };
inline void tinfl_init(tinfl_decompressor* d) { d->unused = 0; }

inline tinfl_status tinfl_decompress(tinfl_decompressor*, const mz_uint8* in, size_t* inLen,
                                     mz_uint8* outBase, mz_uint8* outNext, size_t* outLen, int flags) {
    z_stream s;
    memset(&s, 0, sizeof(s));
    if (inflateInit2(&s, (flags & TINFL_FLAG_PARSE_ZLIB_HEADER) ? 15 : -15) != Z_OK)
        return TINFL_STATUS_FAILED;
    s.next_in = const_cast<Bytef*>(in);
    s.avail_in = (uInt)*inLen;
    s.next_out = outNext;
    s.avail_out = (uInt)*outLen;
    int rc = inflate(&s, Z_FINISH);
    *inLen = s.total_in;
    *outLen = s.total_out;
    inflateEnd(&s);
    (void)outBase;
    if (rc == Z_STREAM_END) return TINFL_STATUS_DONE;
    if (rc == Z_BUF_ERROR) return s.avail_out == 0 ? TINFL_STATUS_HAS_MORE_OUTPUT
                                                   : TINFL_STATUS_NEEDS_MORE_INPUT;
    return TINFL_STATUS_FAILED;
}
