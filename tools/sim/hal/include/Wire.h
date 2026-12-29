#pragma once
#include <cstdint>
#include <cstddef>
class TwoWire {
public:
    explicit TwoWire(int = 0) {}
    bool begin(int = -1, int = -1, uint32_t = 0) { return true; }
    void end() {}
    void setClock(uint32_t) {}
    void beginTransmission(uint8_t) {}
    uint8_t endTransmission(bool = true) { return 2; }  // NACK: no device
    size_t requestFrom(uint8_t, size_t, bool = true) { return 0; }
    size_t write(uint8_t) { return 1; }
    size_t write(const uint8_t*, size_t n) { return n; }
    int available() { return 0; }
    int read() { return -1; }
};
extern TwoWire Wire;
extern TwoWire Wire1;
