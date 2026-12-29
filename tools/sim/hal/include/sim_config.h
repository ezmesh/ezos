// Runtime settings of the simulator, filled from the command line (native)
// or the page URL (WebAssembly) before setup() runs.
#pragma once
#include <cstdint>
#include <string>

namespace sim {

struct Config {
    int width = 320;           // panel size in landscape, pixels
    int height = 240;
    int zoom = 2;              // integer window scale
    std::string fsDir;         // host directory mapped to /fs (LittleFS)
    std::string sdDir;         // host directory mapped to /sd (SD card)
    std::string nvsPath;       // file backing NVS
    bool sdPresent = true;     // false: SD.begin() fails, as with no card
    std::string screenshot;    // write a BMP here before exiting
    uint32_t exitAfterMs = 0;  // 0 = run until the window closes
    std::string luaAtExit;     // Lua chunk run just before the screenshot
    uint32_t luaWaitMs = 1000; // loop time after luaAtExit
    std::string keys;          // key script, see README ("Scripted input")
    bool headless = false;     // no window (SDL dummy driver)
    std::string remotePty;     // symlink to a PTY serving the remote-control protocol
};

Config& config();

// Monotonic simulator clock.
uint64_t nowUs();

}  // namespace sim
