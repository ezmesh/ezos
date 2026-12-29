// Simulator stand-in for the Arduino-ESP32 FS layer. Each filesystem object
// is rooted at a host directory (sim::config: --fs-dir / --sd-dir), so
// LittleFS "/x" is <fs-dir>/x and SD "/x" is <sd-dir>/x. Under Emscripten
// the same code runs against MEMFS / IDBFS.
#pragma once
#include <cstdint>
#include <cstddef>
#include <ctime>
#include <memory>
#include <string>
#include "Print.h"
#include "WString.h"

namespace fs {

enum SeekMode { SeekSet = 0, SeekCur = 1, SeekEnd = 2 };

struct FileImpl;
using FileImplPtr = std::shared_ptr<FileImpl>;

class File : public Stream {
public:
    File() = default;
    explicit File(FileImplPtr p) : _p(std::move(p)) {}
    size_t write(uint8_t c) override;
    size_t write(const uint8_t* buf, size_t n) override;
    using Print::write;
    int available() override;
    int read() override;
    int peek() override;
    void flush() override;
    size_t read(uint8_t* buf, size_t n);
    size_t readBytes(char* buf, size_t n) { return read((uint8_t*)buf, n); }
    size_t readBytes(uint8_t* buf, size_t n) { return read(buf, n); }
    bool seek(uint32_t pos, SeekMode mode);
    bool seek(uint32_t pos) { return seek(pos, SeekSet); }
    size_t position() const;
    size_t size() const;
    bool setBufferSize(size_t) { return true; }
    void close();
    operator bool() const;
    time_t getLastWrite();
    const char* path() const;
    const char* name() const;
    bool isDirectory() const;
    File openNextFile(const char* mode = "r");
    String getNextFileName();
    String getNextFileName(bool* isDir);
    void rewindDirectory();
private:
    FileImplPtr _p;
};

class FS {
public:
    explicit FS(int which) : _which(which) {}
    File open(const char* path, const char* mode = "r", bool create = false);
    File open(const String& path, const char* mode = "r", bool create = false) { return open(path.c_str(), mode, create); }
    bool exists(const char* path);
    bool exists(const String& path) { return exists(path.c_str()); }
    bool remove(const char* path);
    bool remove(const String& path) { return remove(path.c_str()); }
    bool rename(const char* from, const char* to);
    bool rename(const String& a, const String& b) { return rename(a.c_str(), b.c_str()); }
    bool mkdir(const char* path);
    bool mkdir(const String& path) { return mkdir(path.c_str()); }
    bool rmdir(const char* path);
    bool rmdir(const String& path) { return rmdir(path.c_str()); }
    // Host path for a path on this filesystem.
    std::string hostPath(const char* path) const;
protected:
    int _which;  // 0 = LittleFS, 1 = SD
};

}  // namespace fs

using fs::File;
using fs::FS;
using fs::SeekSet;
using fs::SeekCur;
using fs::SeekEnd;
#define FILE_READ "r"
#define FILE_WRITE "w"
#define FILE_APPEND "a"
