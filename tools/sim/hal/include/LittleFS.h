#pragma once
#include "FS.h"
namespace fs {
class LittleFSFS : public FS {
public:
    LittleFSFS() : FS(0) {}
    bool begin(bool formatOnFail = false, const char* basePath = "/littlefs", uint8_t maxOpen = 10,
               const char* label = "spiffs");
    void end() {}
    bool format();
    size_t totalBytes();
    size_t usedBytes();
};
}  // namespace fs
extern fs::LittleFSFS LittleFS;
