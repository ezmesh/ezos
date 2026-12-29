// Simulator FS: LittleFS and SD as host directories (sim::config().fsDir /
// sdDir). Behaviour follows Arduino-ESP32's VFS-backed FS where the
// firmware depends on it: open("w") truncates, open("a") appends, a file
// opened with create=true gets its parent directories, a directory handle
// lists its entries through openNextFile(), and name() is the last path
// component.
#include <cerrno>
#include <FS.h>
#include <LittleFS.h>
#include <SD.h>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include <algorithm>
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>
#include "sim_config.h"

fs::LittleFSFS LittleFS;
fs::SDFS SD;

namespace fs {

struct FileImpl {
    FILE* fp = nullptr;
    bool isDir = false;
    std::string path;   // path on the FS, "/a/b.txt"
    std::string host;   // host path
    std::string name;   // last component
    std::vector<std::string> entries;  // directory listing
    size_t next = 0;
    FS* owner = nullptr;
    ~FileImpl() { if (fp) fclose(fp); }
};

static std::string normalise(const char* path) {
    std::string p = path ? path : "/";
    if (p.empty() || p[0] != '/') p = "/" + p;
    // Collapse "//" and drop a trailing slash (except root).
    std::string out;
    for (char c : p) {
        if (c == '/' && !out.empty() && out.back() == '/') continue;
        out += c;
    }
    if (out.size() > 1 && out.back() == '/') out.pop_back();
    return out;
}

static bool mkdirs(const std::string& dir) {
    if (dir.empty()) return true;
    struct stat st;
    if (stat(dir.c_str(), &st) == 0) return S_ISDIR(st.st_mode);
    size_t slash = dir.find_last_of('/');
    if (slash != std::string::npos && slash > 0 && !mkdirs(dir.substr(0, slash))) return false;
    return ::mkdir(dir.c_str(), 0755) == 0 || errno == EEXIST;
}

static bool mounted(int which) {
    return which == 0 || sim::config().sdPresent;
}

std::string FS::hostPath(const char* path) const {
    const std::string& root = _which == 0 ? sim::config().fsDir : sim::config().sdDir;
    std::string p = normalise(path);
    return p == "/" ? root : root + p;
}

File FS::open(const char* path, const char* mode, bool create) {
    if (!mounted(_which) || !path) return File();
    auto impl = std::make_shared<FileImpl>();
    impl->path = normalise(path);
    impl->host = hostPath(path);
    impl->owner = this;
    size_t slash = impl->path.find_last_of('/');
    impl->name = impl->path.substr(slash + 1);
    struct stat st;
    bool exists = stat(impl->host.c_str(), &st) == 0;
    const char m = mode && *mode ? mode[0] : 'r';
    if (exists && S_ISDIR(st.st_mode)) {
        if (m != 'r') return File();
        impl->isDir = true;
        if (DIR* d = opendir(impl->host.c_str())) {
            while (dirent* e = readdir(d)) {
                if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
                impl->entries.push_back(e->d_name);
            }
            closedir(d);
        }
        std::sort(impl->entries.begin(), impl->entries.end());
        return File(impl);
    }
    if (m == 'r' && !exists) return File();
    if (m != 'r') {
        std::string parent = impl->host.substr(0, impl->host.find_last_of('/'));
        struct stat ps;
        if (stat(parent.c_str(), &ps) != 0) {
            if (!create) return File();
            mkdirs(parent);
        }
    }
    std::string fm = m == 'w' ? "wb" : m == 'a' ? "ab" : "rb";
    if (mode && strchr(mode, '+')) fm = m == 'w' ? "w+b" : m == 'a' ? "a+b" : "r+b";
    impl->fp = fopen(impl->host.c_str(), fm.c_str());
    if (!impl->fp) return File();
    return File(impl);
}

bool FS::exists(const char* path) {
    if (!mounted(_which)) return false;
    struct stat st;
    return stat(hostPath(path).c_str(), &st) == 0;
}

bool FS::remove(const char* path) {
    if (!mounted(_which)) return false;
    struct stat st;
    std::string h = hostPath(path);
    if (stat(h.c_str(), &st) != 0 || S_ISDIR(st.st_mode)) return false;
    return unlink(h.c_str()) == 0;
}

bool FS::rename(const char* from, const char* to) {
    if (!mounted(_which)) return false;
    return ::rename(hostPath(from).c_str(), hostPath(to).c_str()) == 0;
}

bool FS::mkdir(const char* path) {
    if (!mounted(_which)) return false;
    return ::mkdir(hostPath(path).c_str(), 0755) == 0 || errno == EEXIST;
}

bool FS::rmdir(const char* path) {
    if (!mounted(_which)) return false;
    return ::rmdir(hostPath(path).c_str()) == 0;
}

// ---- File ----------------------------------------------------------------

size_t File::write(uint8_t c) { return write(&c, 1); }
size_t File::write(const uint8_t* buf, size_t n) {
    if (!_p || !_p->fp) return 0;
    return fwrite(buf, 1, n, _p->fp);
}
int File::available() {
    if (!_p || !_p->fp) return 0;
    long pos = ftell(_p->fp);
    return pos < 0 ? 0 : (int)(size() - (size_t)pos);
}
int File::read() {
    if (!_p || !_p->fp) return -1;
    int c = fgetc(_p->fp);
    return c == EOF ? -1 : c;
}
int File::peek() {
    if (!_p || !_p->fp) return -1;
    int c = fgetc(_p->fp);
    if (c == EOF) return -1;
    ungetc(c, _p->fp);
    return c;
}
void File::flush() { if (_p && _p->fp) fflush(_p->fp); }
size_t File::read(uint8_t* buf, size_t n) {
    if (!_p || !_p->fp) return 0;
    return fread(buf, 1, n, _p->fp);
}
bool File::seek(uint32_t pos, SeekMode mode) {
    if (!_p || !_p->fp) return false;
    int whence = mode == SeekCur ? SEEK_CUR : mode == SeekEnd ? SEEK_END : SEEK_SET;
    return fseek(_p->fp, (long)pos, whence) == 0;
}
size_t File::position() const {
    if (!_p || !_p->fp) return 0;
    long p = ftell(_p->fp);
    return p < 0 ? 0 : (size_t)p;
}
size_t File::size() const {
    if (!_p) return 0;
    if (_p->fp) fflush(_p->fp);
    struct stat st;
    return stat(_p->host.c_str(), &st) == 0 ? (size_t)st.st_size : 0;
}
void File::close() { _p.reset(); }
File::operator bool() const { return _p && (_p->fp || _p->isDir); }
time_t File::getLastWrite() {
    struct stat st;
    return _p && stat(_p->host.c_str(), &st) == 0 ? st.st_mtime : 0;
}
const char* File::path() const { return _p ? _p->path.c_str() : ""; }
const char* File::name() const { return _p ? _p->name.c_str() : ""; }
bool File::isDirectory() const { return _p && _p->isDir; }

File File::openNextFile(const char* mode) {
    if (!_p || !_p->isDir) return File();
    while (_p->next < _p->entries.size()) {
        std::string child = (_p->path == "/" ? "" : _p->path) + "/" + _p->entries[_p->next++];
        File f = _p->owner->open(child.c_str(), mode);
        if (f) return f;
    }
    return File();
}

String File::getNextFileName() {
    bool d;
    return getNextFileName(&d);
}

String File::getNextFileName(bool* isDir) {
    if (!_p || !_p->isDir || _p->next >= _p->entries.size()) return String();
    std::string child = (_p->path == "/" ? "" : _p->path) + "/" + _p->entries[_p->next++];
    struct stat st;
    std::string h = _p->owner->hostPath(child.c_str());
    if (isDir) *isDir = stat(h.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
    return String(child);
}

void File::rewindDirectory() { if (_p) _p->next = 0; }

// ---- mounts --------------------------------------------------------------

// Sum of file sizes under a host directory.
static uint64_t duBytes(const std::string& dir) {
    uint64_t total = 0;
    DIR* d = opendir(dir.c_str());
    if (!d) return 0;
    while (dirent* e = readdir(d)) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        std::string p = dir + "/" + e->d_name;
        struct stat st;
        if (stat(p.c_str(), &st) != 0) continue;
        total += S_ISDIR(st.st_mode) ? duBytes(p) : (uint64_t)st.st_size;
    }
    closedir(d);
    return total;
}

bool LittleFSFS::begin(bool, const char*, uint8_t, const char*) { return mkdirs(sim::config().fsDir); }
bool LittleFSFS::format() { return false; }
// The T-Deck's LittleFS partition size (partitions_16MB.csv).
size_t LittleFSFS::totalBytes() { return 3u << 20; }
size_t LittleFSFS::usedBytes() { return (size_t)duBytes(sim::config().fsDir); }

bool SDFS::begin(uint8_t, SPIClass&, uint32_t, const char*, uint8_t, bool) {
    return sim::config().sdPresent && mkdirs(sim::config().sdDir);
}
void SDFS::end() {}
sdcard_type_t SDFS::cardType() { return sim::config().sdPresent ? CARD_SDHC : CARD_NONE; }
uint64_t SDFS::cardSize() { return sim::config().sdPresent ? (8ull << 30) : 0; }
uint64_t SDFS::totalBytes() { return cardSize(); }
uint64_t SDFS::usedBytes() { return sim::config().sdPresent ? duBytes(sim::config().sdDir) : 0; }

}  // namespace fs
