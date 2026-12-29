#pragma once

#include <Arduino.h>
#include "request_parser.h"
#include <cstdint>

// Remote control protocol commands
namespace RemoteCmd {
    constexpr uint8_t PING = 0x01;
    constexpr uint8_t SCREENSHOT = 0x02;
    constexpr uint8_t KEY_CHAR = 0x03;
    constexpr uint8_t KEY_SPECIAL = 0x04;
    constexpr uint8_t SCREEN_INFO = 0x05;
    constexpr uint8_t WAIT_FRAME_TEXT = 0x06;       // Wait for frame and return rendered text
    constexpr uint8_t LUA_EXEC = 0x07;              // Execute Lua code and return result
    constexpr uint8_t WAIT_FRAME_PRIMITIVES = 0x08; // Wait for frame and return draw primitives
    constexpr uint8_t WRITE_FILE = 0x09;            // Write file: [path_len:2][path][data]
    constexpr uint8_t READ_FILE = 0x0A;             // Read file:  [path_len:2][path][offset:4][length:4]
    constexpr uint8_t WRITE_AT = 0x0B;              // Patch file: [path_len:2][path][offset:4][data]
    constexpr uint8_t UNLOCK = 0x0C;                // Unlock the session: [secret]; empty = status only
}

// Framed responses (issue #460). A request whose command byte has
// FRAMED_BIT set is answered as
//   [0xEB][0x90][STATUS:1][LEN:4 LE][DATA:LEN][CRC16:2 LE]
// with CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF) over STATUS..DATA,
// so a host can tell responses from log text reliably. Requests without
// the bit get the legacy [STATUS][LEN][DATA] form. USB serial only; the
// WiFi transport has its own framing and ignores the bit.
namespace RemoteFrame {
    constexpr uint8_t FRAMED_BIT = 0x80;
    constexpr uint8_t MAGIC0 = 0xEB;
    constexpr uint8_t MAGIC1 = 0x90;
}

// Response status codes
namespace RemoteStatus {
    constexpr uint8_t OK = 0x00;
    constexpr uint8_t ERROR = 0x01;
}

// Special key codes for remote control (matching protocol spec)
namespace RemoteSpecialKey {
    constexpr uint8_t UP = 0x01;
    constexpr uint8_t DOWN = 0x02;
    constexpr uint8_t LEFT = 0x03;
    constexpr uint8_t RIGHT = 0x04;
    constexpr uint8_t ENTER = 0x05;
    constexpr uint8_t ESCAPE = 0x06;
    constexpr uint8_t TAB = 0x07;
    constexpr uint8_t BACKSPACE = 0x08;
    constexpr uint8_t DELETE_KEY = 0x09;
    constexpr uint8_t HOME = 0x0A;
    constexpr uint8_t END = 0x0B;
}

// Modifier bit flags
namespace RemoteModifier {
    constexpr uint8_t SHIFT = 0x01;
    constexpr uint8_t CTRL = 0x02;
    constexpr uint8_t ALT = 0x04;
    constexpr uint8_t FN = 0x08;
}

class RemoteControl {
public:
    static RemoteControl& instance();

    // Called from main loop to process incoming serial commands
    void update();

    // Session-lock gate. While the lockscreen or the identity lock is up,
    // only PING, SCREEN_INFO and UNLOCK are served. Starts locked when a
    // lockscreen mode is saved in NVS, so a boot that fails before Lua
    // arms the lockscreen still refuses commands; services/lockscreen
    // updates it through ez.remote.set_session_locked().
    void setSessionLocked(bool locked) { _sessionLocked = locked; }
    bool commandsLocked();

    // True while a command that arrived over WiFi is being handled. The
    // ez.remote bindings use it to refuse security changes from a WiFi
    // session (enable, pairing, host list).
    bool inWifiCommand() const { return _toWifi; }

private:
    RemoteControl() = default;

    void updateFrameWait();
    void pollUsb();
    void pollWifi();

    // Command handlers
    void processCommand(uint8_t cmd, const uint8_t* payload, uint16_t len);
    void sendResponse(uint8_t status, const uint8_t* data, uint32_t len);

    void handlePing();
    void handleScreenshot();
    void handleKeyChar(uint8_t ch, uint8_t modifiers);
    void handleKeySpecial(uint8_t special, uint8_t modifiers);
    void handleScreenInfo();
    void handleWaitFrameText();
    void handleWaitFramePrimitives();
    void handleLuaExec(const uint8_t* code, uint16_t len);
    void handleFileWrite(const uint8_t* payload, uint16_t len);
    void handleFileRead(const uint8_t* payload, uint16_t len);
    void handleWriteAt(const uint8_t* payload, uint16_t len);
    void handleUnlock(const uint8_t* payload, uint16_t len);

    // Frame capture state
    enum class CaptureMode { NONE, TEXT, PRIMITIVES };
    CaptureMode _captureMode = CaptureMode::NONE;
    bool _sessionLocked = false;
    bool _sessionLockLoaded = false;
    bool _waitingForFrame = false;
    uint32_t _frameWaitStart = 0;
    static constexpr uint32_t FRAME_WAIT_TIMEOUT_MS = 2000;

    RequestParser _parser;
    // WiFi requests get their own parser and payload buffer so a USB frame
    // in flight is never overwritten. _toWifi routes sendResponse() to the
    // WiFi session while a WiFi command runs; _frameToWifi remembers it
    // for a frame capture that completes in a later update().
    RequestParser _wifiParser;
    uint8_t* _wifiPayload = nullptr;
    bool _toWifi = false;
    // The USB request being answered asked for a framed response.
    bool _framed = false;
    bool _frameToWifi = false;
    uint32_t _wifiSession = 0;
    // Lazily allocated in PSRAM on first use. Used to be a 16 KiB
    // inline array which sat in internal DRAM forever -- that's
    // 5% of the chip's total internal RAM dedicated to a buffer
    // the user only touches when running tools/remote/ez_remote.py.
    // PSRAM is fine: we only memcpy from the USB CDC RX path into
    // it, no DMA, no time-critical access.
    static constexpr size_t PAYLOAD_CAP = RequestParser::PAYLOAD_CAP;
    uint8_t* _payload = nullptr;
    bool ensurePayload();

};
