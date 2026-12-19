#include "rle.h"
#include <Arduino.h>
#include <cstdlib>
#include <cstring>
uint8_t* decodeRle(const uint8_t* data, size_t len, size_t* outLen) {
    // Single-pass RLE decompression with pre-allocated buffer
    // For map tiles, output is always 24576 bytes (256*256*3/8)
    // We allocate generously to handle any compressed data

    // Estimate max output size: worst case is no compression (1:1)
    // but RLE runs can expand, so use input * 256 as absolute max
    // In practice, map tiles decompress to ~24KB
    constexpr size_t MAP_TILE_SIZE = 256 * 256 * 3 / 8;  // 24576 bytes
    size_t maxOutput = (len < 1024) ? len * 256 : MAP_TILE_SIZE + 4096;

    // Allocate output buffer in PSRAM
    uint8_t* output = (uint8_t*)ps_malloc(maxOutput);
    if (!output) {
        output = (uint8_t*)malloc(maxOutput);
    }
    if (!output) {
        *outLen = 0;
        return nullptr;
    }

    // Single-pass decompress with memset optimization for runs
    size_t outIdx = 0;
    size_t i = 0;
    while (i < len && outIdx < maxOutput) {
        if (data[i] == 0xFF && i + 2 < len) {
            uint8_t count = data[i + 1];
            uint8_t value = data[i + 2];
            // Use memset for runs (faster than byte-by-byte loop)
            size_t runLen = (outIdx + count <= maxOutput) ? count : (maxOutput - outIdx);
            memset(output + outIdx, value, runLen);
            outIdx += runLen;
            i += 3;
        } else {
            output[outIdx++] = data[i++];
        }
    }

    *outLen = outIdx;
    return output;
}

