// The simulator's USB serial. Output goes to stdout, or to the remote
// pseudo-terminal while one is open (sim_main --remote-pty), so the
// remote-control protocol and log text share one byte stream exactly as
// they do on the USB CDC port. Input comes from that pseudo-terminal.
#pragma once
#include <cstddef>
#include <cstdint>
#include <deque>
#include <string>

namespace sim {
std::deque<uint8_t>& serialRx();
void serialTx(const uint8_t* buf, size_t n);
void serialFlush();
// Opens a pseudo-terminal and symlinks it at linkPath (if not empty).
// Returns the slave's path, or "" when not supported (Emscripten).
std::string serialOpenPty(const std::string& linkPath);
// Moves bytes from the pseudo-terminal into serialRx(). Once per loop pass.
void serialPump();
}  // namespace sim
