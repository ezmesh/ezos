#pragma once
#include "FS.h"
#include "SPI.h"
typedef enum { CARD_NONE, CARD_MMC, CARD_SD, CARD_SDHC, CARD_UNKNOWN } sdcard_type_t;
namespace fs {
class SDFS : public FS {
public:
    SDFS() : FS(1) {}
    bool begin(uint8_t ssPin = 0, SPIClass& spi = SPI, uint32_t frequency = 4000000,
               const char* mountpoint = "/sd", uint8_t max_files = 5, bool format_if_empty = false);
    void end();
    sdcard_type_t cardType();
    uint64_t cardSize();
    uint64_t totalBytes();
    uint64_t usedBytes();
    size_t numSectors() { return (size_t)(cardSize() / 512); }
    size_t sectorSize() { return 512; }
    // The card is a host directory: raw sector writes (used to force a
    // reformat) are refused, so "format SD" reports no card.
    bool writeRAW(const uint8_t*, uint32_t) { return false; }
};
}  // namespace fs
extern fs::SDFS SD;
