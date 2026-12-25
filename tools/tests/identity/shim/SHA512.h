// Not exercised by the identity storage test; present so identity.cpp links.
#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>
class SHA512 {
public:
    void reset() {}
    void update(const void*, size_t) {}
    void finalize(void* out, size_t n) { memset(out, 0, n); }
};
