// Not exercised by the identity storage test; present so identity.cpp links.
#pragma once
#include <cstdint>
class Curve25519 {
public:
    static bool eval(uint8_t[32], const uint8_t[32], const uint8_t[32]) { return false; }
};
