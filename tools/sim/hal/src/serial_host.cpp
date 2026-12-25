// Simulator USB serial: stdout, or a pseudo-terminal for tools/remote.
#include "sim_serial.h"
#include <cstdio>
#include <cstring>
#include <unistd.h>
#ifndef __EMSCRIPTEN__
#include <fcntl.h>
#include <termios.h>
#include <cerrno>
#endif

namespace sim {

static int g_ptyFd = -1;
// Bytes the pseudo-terminal could not take yet (its buffer is a few KB, a
// screenshot frame is 225 KB). Flushed by serialPump(); capped so output
// with no reader attached cannot grow without bound.
static std::deque<uint8_t> g_txBacklog;
static constexpr size_t kMaxBacklog = 8u << 20;

static void drainBacklog() {
#ifndef __EMSCRIPTEN__
    uint8_t chunk[4096];
    while (!g_txBacklog.empty()) {
        size_t n = 0;
        while (n < sizeof(chunk) && n < g_txBacklog.size()) { chunk[n] = g_txBacklog[n]; n++; }
        ssize_t w = ::write(g_ptyFd, chunk, n);
        if (w <= 0) break;
        g_txBacklog.erase(g_txBacklog.begin(), g_txBacklog.begin() + w);
    }
#endif
}

std::deque<uint8_t>& serialRx() {
    static std::deque<uint8_t> q;
    return q;
}

void serialTx(const uint8_t* buf, size_t n) {
    if (g_ptyFd >= 0) {
        if (g_txBacklog.size() + n > kMaxBacklog) return;  // nobody reading: drop
        g_txBacklog.insert(g_txBacklog.end(), buf, buf + n);
        drainBacklog();
        return;
    }
    fwrite(buf, 1, n, stdout);
}

void serialFlush() { fflush(stdout); }

std::string serialOpenPty(const std::string& linkPath) {
#ifdef __EMSCRIPTEN__
    (void)linkPath;
    return "";
#else
    int fd = posix_openpt(O_RDWR | O_NOCTTY);
    if (fd < 0 || grantpt(fd) != 0 || unlockpt(fd) != 0) return "";
    const char* slave = ptsname(fd);
    if (!slave) return "";
    std::string path = slave;
    // Raw mode on the slave side so no byte of a binary frame is translated.
    int s = open(slave, O_RDWR | O_NOCTTY);
    if (s >= 0) {
        struct termios t;
        if (tcgetattr(s, &t) == 0) { cfmakeraw(&t); tcsetattr(s, TCSANOW, &t); }
        close(s);
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    g_ptyFd = fd;
    if (!linkPath.empty()) {
        unlink(linkPath.c_str());
        if (symlink(slave, linkPath.c_str()) == 0) path = linkPath;
    }
    return path;
#endif
}

void serialPump() {
#ifndef __EMSCRIPTEN__
    if (g_ptyFd < 0) return;
    drainBacklog();
    uint8_t buf[512];
    for (;;) {
        ssize_t n = ::read(g_ptyFd, buf, sizeof(buf));
        if (n <= 0) break;
        serialRx().insert(serialRx().end(), buf, buf + n);
    }
#endif
}

}  // namespace sim
