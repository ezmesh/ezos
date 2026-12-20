#include "util/rle.h"
#include <cstdlib>
#include <cassert>
extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    size_t len = 0;
    auto out = decodeRle(data, size, &len);
    if (out) {
        const size_t cap = size < 1024 ? size * 256 : 28672;
        assert(len <= cap);
        // Independent byte-at-a-time oracle, including legacy truncation.
        size_t pos = 0;
        for (size_t i = 0; i < size && pos < cap;) {
            size_t count = 1;
            uint8_t value = data[i++];
            if (value == 255 && i + 1 < size) {
                count = data[i++]; value = data[i++];
            }
            while (count-- && pos < cap) { assert(pos < len); assert(out[pos++] == value); }
        }
        assert(pos == len);
    }
    free(out);
    return 0;
}
