#include "remote/request_parser.h"
#include <cassert>
#include <cstdlib>
#include <cstring>
extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    // First pass: uninterrupted wire stream. Second: timing and allocation failures.
    for (int timed = 0; timed < 2; ++timed) {
        RequestParser parser;
        uint8_t* payload = nullptr;
        uint32_t now = 0xfffffff0;
        for (size_t i = 0; i < size; ++i) {
            now += timed ? data[i] : 1;
            parser.expire(now, !timed || (data[i] & 1));
            parser.feed(data[i], now, payload,
                [&]() {
                    if (timed && (data[i] & 1)) return false;
                    if (!payload) payload = static_cast<uint8_t*>(malloc(RequestParser::PAYLOAD_CAP));
                    return payload != nullptr;
                },
                [&](uint8_t, const uint8_t* p, uint16_t n) {
                    assert(n <= RequestParser::PAYLOAD_CAP);
                    if (n) {
                        assert(p == payload);
                        assert(i + 1 >= n);
                        assert(!memcmp(p, data + i + 1 - n, n));
                    } else assert(!p);
                },
                [](const char* p, uint16_t n) { assert(strlen(p) == n); });
        }
        parser.expire(now + 101, false);
        free(payload);
    }
    return 0;
}
