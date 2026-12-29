#pragma once
#include <cstdint>
#include <cstddef>
#define SPI_MODE0 0
#define MSBFIRST 1
#define FSPI 1
#define HSPI 2
struct SPISettings { SPISettings(uint32_t = 0, uint8_t = 0, uint8_t = 0) {} };
class SPIClass {
public:
    explicit SPIClass(uint8_t = 0) {}
    void begin(int8_t = -1, int8_t = -1, int8_t = -1, int8_t = -1) {}
    void end() {}
    void beginTransaction(SPISettings) {}
    void endTransaction() {}
    uint8_t transfer(uint8_t) { return 0xFF; }
    void transfer(void*, size_t) {}
    void setFrequency(uint32_t) {}
};
extern SPIClass SPI;
