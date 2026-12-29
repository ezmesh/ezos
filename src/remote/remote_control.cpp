#include "../util/fs_reserve.h"
#include "remote_control.h"
#include "lua_result_json.h"
#include "../util/log.h"
#include "../hardware/keyboard.h"
#include "../hardware/display.h"
#include "../lua/lua_runtime.h"
#include "../config.h"
#include <lua.hpp>
#include <LittleFS.h>
#include <esp_heap_caps.h>
#include "wifi_remote.h"
#include "../loop_pacer.h"
#include "../mesh/meshcore.h"
#include <Preferences.h>

extern MeshCore* mesh;  // defined in main.cpp

// Miniz deflate compressor from LovyanGFX
extern "C" size_t tdefl_compress_mem_to_mem(
    void *pOut_buf, size_t out_buf_len,
    const void *pSrc_buf, size_t src_buf_len, int flags);

// External references to hardware instances
extern Display* display;
extern Keyboard* keyboard;

RemoteControl& RemoteControl::instance() {
    static RemoteControl instance;
    return instance;
}

bool RemoteControl::ensurePayload() {
    if (_payload) return true;
    _payload = (uint8_t*)heap_caps_malloc(PAYLOAD_CAP, MALLOC_CAP_SPIRAM);
    if (!_payload) _payload = (uint8_t*)malloc(PAYLOAD_CAP);
    return _payload != nullptr;
}

// Big scratch buffers for the dev-tool protocol. Lazily allocated
// on first use into PSRAM rather than living in BSS forever -- they
// only matter when ez_remote.py actively queries this device, but
// the BSS cost is paid every boot. Together they used to consume
// ~38 KiB of internal DRAM, against an internal-heap budget that
// pinches at ~10 KiB at runtime.
static char* getJsonBuffer() {
    static char* buf = nullptr;
    if (!buf) {
        buf = (char*)heap_caps_malloc(32768, MALLOC_CAP_SPIRAM);
        if (!buf) buf = (char*)malloc(32768);
    }
    return buf;
}
static char* getResultBuf() {
    static char* buf = nullptr;
    if (!buf) {
        buf = (char*)heap_caps_malloc(4096, MALLOC_CAP_SPIRAM);
        if (!buf) buf = (char*)malloc(4096);
    }
    return buf;
}
static char* getErrJson() {
    static char* buf = nullptr;
    if (!buf) {
        buf = (char*)heap_caps_malloc(2048, MALLOC_CAP_SPIRAM);
        if (!buf) buf = (char*)malloc(2048);
    }
    return buf;
}

void RemoteControl::update() {
    // Accept / handshake / stream WiFi traffic every pass, also while a
    // frame capture is pending, so large responses keep flowing.
    WifiRemote& wifi = WifiRemote::instance();
    wifi.service();
    if (wifi.busy()) loop_pacer::noteWork();

    // Check if we're waiting for a frame to be rendered
    if (_waitingForFrame) {
        _toWifi = _frameToWifi;
        updateFrameWait();
        _toWifi = false;
        return;
    }
    pollUsb();
    pollWifi();
}

void RemoteControl::pollWifi() {
    WifiRemote& wifi = WifiRemote::instance();
    if (wifi.sessionId() != _wifiSession) {
        // Drop any half-parsed request left by the previous session.
        _wifiParser = RequestParser();
        _wifiSession = wifi.sessionId();
    }
    uint8_t byte;
    // Stop at a frame capture so the next request is not answered before
    // the capture's response.
    while (!_waitingForFrame && wifi.nextByte(byte)) {
        _toWifi = true;
        _wifiParser.feed(byte, millis(), _wifiPayload,
            [this]() {
                if (!_wifiPayload) _wifiPayload = (uint8_t*)ps_malloc(PAYLOAD_CAP);
                return _wifiPayload != nullptr;
            },
            [this](uint8_t cmd, const uint8_t* data, uint16_t len) {
                processCommand(cmd, data, len);
                if (_waitingForFrame) _frameToWifi = true;
            },
            [this](const char* message, uint16_t len) {
                sendResponse(RemoteStatus::ERROR, reinterpret_cast<const uint8_t*>(message), len);
            });
        _toWifi = false;
    }
}

void RemoteControl::updateFrameWait() {
    {
        if (display && display->hasFrameBeenFlushed()) {
            // Frame has been rendered, send the captured data
            char* jsonBuffer = getJsonBuffer();
            constexpr size_t JSON_CAP = 32768;
            size_t len = 0;
            if (!jsonBuffer) {
                sendResponse(RemoteStatus::ERROR,
                             (const uint8_t*)"PSRAM alloc failed", 18);
                _waitingForFrame = false;
                _captureMode = CaptureMode::NONE;
                return;
            }
            if (_captureMode == CaptureMode::TEXT) {
                len = display->getCapturedTextJSON(jsonBuffer, JSON_CAP);
                display->setTextCaptureEnabled(false);
            } else if (_captureMode == CaptureMode::PRIMITIVES) {
                len = display->getCapturedPrimitivesJSON(jsonBuffer, JSON_CAP);
                display->setPrimitiveCaptureEnabled(false);
            }

            sendResponse(RemoteStatus::OK, (const uint8_t*)jsonBuffer, len);
            _waitingForFrame = false;
            _captureMode = CaptureMode::NONE;
        } else if (millis() - _frameWaitStart > FRAME_WAIT_TIMEOUT_MS) {
            // Timeout waiting for frame - no Lua rendering loop is active
            if (_captureMode == CaptureMode::TEXT) {
                display->setTextCaptureEnabled(false);
            } else if (_captureMode == CaptureMode::PRIMITIVES) {
                display->setPrimitiveCaptureEnabled(false);
            }

            // If there's a boot error, return it instead of a generic timeout
            const char* lastError = LuaRuntime::instance().getLastError();
            if (lastError && lastError[0] != '\0') {
                // Build a JSON response with the escaped error string
                char* errJson = getErrJson();
                constexpr size_t ERR_CAP = 2048;
                if (!errJson) {
                    sendResponse(RemoteStatus::ERROR,
                                 (const uint8_t*)"PSRAM alloc failed", 18);
                    _waitingForFrame = false;
                    _captureMode = CaptureMode::NONE;
                    return;
                }
                size_t pos = 0;
                const char* prefix = "[{\"x\":0,\"y\":0,\"color\":63488,\"text\":\"Boot script failed!\"},{\"x\":0,\"y\":20,\"color\":65535,\"text\":\"";
                size_t prefixLen = strlen(prefix);
                memcpy(errJson, prefix, prefixLen);
                pos = prefixLen;

                // JSON-escape the error message
                for (const char* p = lastError; *p && pos < ERR_CAP - 10; p++) {
                    char c = *p;
                    if (c == '"' || c == '\\') {
                        errJson[pos++] = '\\';
                        errJson[pos++] = c;
                    } else if (c == '\n') {
                        errJson[pos++] = '\\';
                        errJson[pos++] = 'n';
                    } else if (c == '\r') {
                        errJson[pos++] = '\\';
                        errJson[pos++] = 'r';
                    } else if (c == '\t') {
                        errJson[pos++] = '\\';
                        errJson[pos++] = 't';
                    } else {
                        errJson[pos++] = c;
                    }
                }

                const char* suffix = "\"}]";
                memcpy(errJson + pos, suffix, 3);
                pos += 3;

                sendResponse(RemoteStatus::OK, (const uint8_t*)errJson, pos);
            } else {
                sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Timeout", 7);
            }
            _waitingForFrame = false;
            _captureMode = CaptureMode::NONE;
        }
    }
}

void RemoteControl::pollUsb() {
    // Drop an incomplete command once the host has gone quiet, so noise or a
    // killed host process can't leave the parser stuck mid-frame. "Quiet"
    // means nothing new has arrived: _lastByteTime is when we last *read* a
    // byte, and a loop() frame that runs past the timeout leaves the rest of
    // a perfectly good request waiting in the RX buffer. Resetting then would
    // parse that payload as a fresh header (seen as "Payload too large").
    _parser.expire(millis(), Serial.available());
    while (Serial.available()) {
        uint8_t byte = Serial.read();
        _parser.feed(byte, millis(), _payload,
            [this]() { return ensurePayload(); },
            [this](uint8_t cmd, const uint8_t* data, uint16_t len) {
                _framed = (cmd & RemoteFrame::FRAMED_BIT) != 0;
                processCommand(cmd, data, len);
                if (_waitingForFrame) _frameToWifi = false;
            },
            [this](const char* message, uint16_t len) {
                _framed = (_parser.cmd() & RemoteFrame::FRAMED_BIT) != 0;
                sendResponse(RemoteStatus::ERROR, reinterpret_cast<const uint8_t*>(message), len);
            });
    }
}

bool RemoteControl::commandsLocked() {
    if (!_sessionLockLoaded) {
        // Same NVS namespace as ez.storage prefs; services/lockscreen
        // stores lock_mode there as a string.
        Preferences p;
        if (p.begin("lua_storage", true)) {
            String mode = p.isKey("lock_mode") ? p.getString("lock_mode", "off") : String("off");
            p.end();
            if (mode == "pin" || mode == "passphrase") _sessionLocked = true;
        }
        _sessionLockLoaded = true;
    }
    if (_sessionLocked) return true;
    return mesh && mesh->getIdentity().isLocked();
}

void RemoteControl::processCommand(uint8_t cmd, const uint8_t* payload, uint16_t len) {
    cmd &= static_cast<uint8_t>(~RemoteFrame::FRAMED_BIT);
    if (cmd != RemoteCmd::PING && cmd != RemoteCmd::SCREEN_INFO &&
        cmd != RemoteCmd::UNLOCK && commandsLocked()) {
        static const char kLocked[] = "Locked: unlock first";
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)kLocked, sizeof(kLocked) - 1);
        return;
    }
    switch (cmd) {
        case RemoteCmd::PING:
            handlePing();
            break;

        case RemoteCmd::SCREENSHOT:
            handleScreenshot();
            break;

        case RemoteCmd::KEY_CHAR:
            if (len >= 2) {
                handleKeyChar(payload[0], payload[1]);
            } else {
                sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Invalid payload", 15);
            }
            break;

        case RemoteCmd::KEY_SPECIAL:
            if (len >= 2) {
                handleKeySpecial(payload[0], payload[1]);
            } else {
                sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Invalid payload", 15);
            }
            break;

        case RemoteCmd::SCREEN_INFO:
            handleScreenInfo();
            break;

        case RemoteCmd::WAIT_FRAME_TEXT:
            handleWaitFrameText();
            break;

        case RemoteCmd::WAIT_FRAME_PRIMITIVES:
            handleWaitFramePrimitives();
            break;

        case RemoteCmd::LUA_EXEC:
            handleLuaExec(payload, len);
            break;

        case RemoteCmd::WRITE_FILE:
            handleFileWrite(payload, len);
            break;

        case RemoteCmd::READ_FILE:
            handleFileRead(payload, len);
            break;

        case RemoteCmd::WRITE_AT:
            handleWriteAt(payload, len);
            break;

        case RemoteCmd::UNLOCK:
            handleUnlock(payload, len);
            break;

        default:
            sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Unknown command", 15);
            break;
    }
}

// Write all of `data`, retrying short writes. On Arduino-ESP32 3.x,
// HWCDC::write() returns early under host backpressure; a frame with
// missing bytes leaves the host blocked waiting for the rest. Gives up
// after `deadlineMs` of no progress so a vanished host can't wedge the
// main loop.
static bool writeFully(const uint8_t* data, size_t len, uint32_t deadlineMs = 2000) {
    size_t sent = 0;
    uint32_t lastProgress = millis();
    while (sent < len) {
        size_t n = Serial.write(data + sent, len - sent);
        if (n > 0) {
            sent += n;
            lastProgress = millis();
        } else if (millis() - lastProgress > deadlineMs) {
            return false;
        } else {
            delay(1);
        }
    }
    return true;
}

// CRC-16/CCITT-FALSE update (poly 0x1021), used for framed responses.
static uint16_t crc16Ccitt(uint16_t crc, const uint8_t* data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        crc ^= (uint16_t)data[i] << 8;
        for (int b = 0; b < 8; b++)
            crc = (crc & 0x8000) ? (uint16_t)((crc << 1) ^ 0x1021) : (uint16_t)(crc << 1);
    }
    return crc;
}

void RemoteControl::sendResponse(uint8_t status, const uint8_t* data, uint32_t len) {
    if (_toWifi) {
        WifiRemote::instance().queueResponse(status, data, len);
        return;
    }
    // Hold the serial lock for the whole frame so LOG() lines from other
    // tasks can't be spliced between the header and the payload.
    SerialLockGuard lock;

    if (_framed) {
        static const uint8_t magic[2] = { RemoteFrame::MAGIC0, RemoteFrame::MAGIC1 };
        if (!writeFully(magic, sizeof(magic))) return;
    }
    // Response header: [STATUS:1][LEN:4] (little-endian)
    const uint8_t header[5] = {
        status,
        (uint8_t)(len & 0xFF),
        (uint8_t)((len >> 8) & 0xFF),
        (uint8_t)((len >> 16) & 0xFF),
        (uint8_t)((len >> 24) & 0xFF),
    };
    if (!writeFully(header, sizeof(header))) return;

    if (len > 0 && data != nullptr) {
        if (!writeFully(data, len)) return;
    }
    if (_framed) {
        uint16_t crc = crc16Ccitt(0xFFFF, header, sizeof(header));
        if (len > 0 && data != nullptr) crc = crc16Ccitt(crc, data, len);
        const uint8_t tail[2] = { (uint8_t)(crc & 0xFF), (uint8_t)(crc >> 8) };
        writeFully(tail, sizeof(tail));
    }
    Serial.flush();
}

void RemoteControl::handlePing() {
    const uint8_t pong[] = {'P', 'O', 'N', 'G'};
    sendResponse(RemoteStatus::OK, pong, 4);
}

// Payload: the PIN or passphrase, or nothing to only ask for the state.
// services/lockscreen.remote_unlock() does the work on the same paths
// (and the same retry backoff) as typing it on the device. The reply text
// is "unlocked", "pending" (identity unlock runs on a timer; ask again),
// "locked:session", "locked:identity", "cooldown", "busy" or "wrong".
// USB only: a WiFi session must not be able to lift the lock.
void RemoteControl::handleUnlock(const uint8_t* payload, uint16_t len) {
    if (_toWifi) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"USB only", 8);
        return;
    }
    LuaRuntime& lua = LuaRuntime::instance();
    lua_State* L = lua.isInitialized() ? lua.getState() : nullptr;
    if (!L) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Lua not initialized", 19);
        return;
    }
    lua_settop(L, 0);
    lua_getglobal(L, "require");
    lua_pushliteral(L, "services.lockscreen");
    bool ok = lua_pcall(L, 1, 1, 0) == LUA_OK && lua_istable(L, -1);
    if (ok) {
        lua_getfield(L, -1, "remote_unlock");
        lua_pushlstring(L, (const char*)payload, len);
        ok = lua_pcall(L, 1, 2, 0) == LUA_OK;
    }
    size_t n = 0;
    const char* msg = ok ? lua_tolstring(L, -1, &n) : nullptr;
    bool unlocked = ok && lua_toboolean(L, -2);
    if (!msg) { msg = ok ? "?" : "unlock failed"; n = strlen(msg); }
    // Copy before clearing the stack: msg points into a Lua string.
    char buf[48];
    if (n >= sizeof buf) n = sizeof buf - 1;
    memcpy(buf, msg, n);
    lua_settop(L, 0);
    sendResponse(unlocked ? RemoteStatus::OK : RemoteStatus::ERROR, (const uint8_t*)buf, n);
}

void RemoteControl::handleScreenshot() {
    if (!display) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"No display", 10);
        return;
    }

    int w = display->getWidth();
    int h = display->getHeight();

    // Build BMP file in PSRAM: header (54 bytes) + pixel data (w*h*3 bytes, bottom-up)
    size_t rowBytes = w * 3;
    // BMP rows are padded to 4-byte boundaries
    size_t rowPadded = (rowBytes + 3) & ~3;
    size_t pixelDataSize = rowPadded * h;
    size_t fileSize = 54 + pixelDataSize;

    uint8_t* bmp = (uint8_t*)ps_malloc(fileSize);
    if (!bmp) bmp = (uint8_t*)malloc(fileSize);
    if (!bmp) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Out of memory", 13);
        return;
    }
    memset(bmp, 0, 54);

    // BMP header
    bmp[0] = 'B'; bmp[1] = 'M';
    *(uint32_t*)(bmp + 2) = fileSize;
    *(uint32_t*)(bmp + 10) = 54;  // pixel data offset
    // DIB header (BITMAPINFOHEADER)
    *(uint32_t*)(bmp + 14) = 40;  // header size
    *(int32_t*)(bmp + 18) = w;
    *(int32_t*)(bmp + 22) = h;    // positive = bottom-up
    *(uint16_t*)(bmp + 26) = 1;   // planes
    *(uint16_t*)(bmp + 28) = 24;  // bits per pixel
    *(uint32_t*)(bmp + 34) = pixelDataSize;

    // Convert RGB565 framebuffer to BGR888 (BMP uses BGR, bottom-up row order)
    for (int y = 0; y < h; y++) {
        uint8_t* row = bmp + 54 + (h - 1 - y) * rowPadded;  // bottom-up
        for (int x = 0; x < w; x++) {
            uint16_t color = display->getBuffer().readPixel(x, y);
            uint8_t r = ((color >> 11) & 0x1F) << 3; r |= r >> 5;
            uint8_t g = ((color >> 5) & 0x3F) << 2;  g |= g >> 6;
            uint8_t b = (color & 0x1F) << 3;          b |= b >> 5;
            row[x * 3]     = b;  // BMP stores BGR
            row[x * 3 + 1] = g;
            row[x * 3 + 2] = r;
        }
    }

    sendResponse(RemoteStatus::OK, bmp, fileSize);
    free(bmp);
}

void RemoteControl::handleKeyChar(uint8_t ch, uint8_t modifiers) {
    if (!keyboard) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"No keyboard", 11);
        return;
    }

    // Create key event with modifiers
    bool shift = (modifiers & RemoteModifier::SHIFT) != 0;
    bool ctrl = (modifiers & RemoteModifier::CTRL) != 0;
    bool alt = (modifiers & RemoteModifier::ALT) != 0;
    bool fn = (modifiers & RemoteModifier::FN) != 0;

    KeyEvent event = KeyEvent::fromChar((char)ch, shift, ctrl, alt, fn);
    if (!keyboard->injectEvent(event)) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Key queue full", 14);
        return;
    }

    sendResponse(RemoteStatus::OK, nullptr, 0);
}

void RemoteControl::handleKeySpecial(uint8_t special, uint8_t modifiers) {
    if (!keyboard) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"No keyboard", 11);
        return;
    }

    // Map remote special key code to SpecialKey enum
    SpecialKey key = SpecialKey::NONE;
    switch (special) {
        case RemoteSpecialKey::UP:        key = SpecialKey::UP; break;
        case RemoteSpecialKey::DOWN:      key = SpecialKey::DOWN; break;
        case RemoteSpecialKey::LEFT:      key = SpecialKey::LEFT; break;
        case RemoteSpecialKey::RIGHT:     key = SpecialKey::RIGHT; break;
        case RemoteSpecialKey::ENTER:     key = SpecialKey::ENTER; break;
        case RemoteSpecialKey::ESCAPE:    key = SpecialKey::ESCAPE; break;
        case RemoteSpecialKey::TAB:       key = SpecialKey::TAB; break;
        case RemoteSpecialKey::BACKSPACE: key = SpecialKey::BACKSPACE; break;
        case RemoteSpecialKey::DELETE_KEY: key = SpecialKey::DELETE; break;
        case RemoteSpecialKey::HOME:      key = SpecialKey::HOME; break;
        case RemoteSpecialKey::END:       key = SpecialKey::END; break;
        default:
            sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Unknown key", 11);
            return;
    }

    bool shift = (modifiers & RemoteModifier::SHIFT) != 0;
    bool ctrl = (modifiers & RemoteModifier::CTRL) != 0;
    bool alt = (modifiers & RemoteModifier::ALT) != 0;
    bool fn = (modifiers & RemoteModifier::FN) != 0;

    KeyEvent event = KeyEvent::fromSpecial(key, shift, ctrl, alt, fn);
    if (!keyboard->injectEvent(event)) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Key queue full", 14);
        return;
    }

    sendResponse(RemoteStatus::OK, nullptr, 0);
}

void RemoteControl::handleScreenInfo() {
    if (!display) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"No display", 10);
        return;
    }

    // Build JSON response with screen info
    char json[128];
    int len = snprintf(json, sizeof(json),
        "{\"width\":%d,\"height\":%d,\"cols\":%d,\"rows\":%d}",
        display->getWidth(),
        display->getHeight(),
        display->getCols(),
        display->getRows()
    );

    sendResponse(RemoteStatus::OK, (const uint8_t*)json, len);
}

void RemoteControl::handleWaitFrameText() {
    if (!display) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"No display", 10);
        return;
    }

    // Enable text capture and wait for next frame
    display->setTextCaptureEnabled(true);
    _captureMode = CaptureMode::TEXT;
    _waitingForFrame = true;
    _frameWaitStart = millis();
    // Response will be sent when frame is flushed (in update())
}

void RemoteControl::handleWaitFramePrimitives() {
    if (!display) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"No display", 10);
        return;
    }

    // Enable primitive capture and wait for next frame
    display->setPrimitiveCaptureEnabled(true);
    _captureMode = CaptureMode::PRIMITIVES;
    _waitingForFrame = true;
    _frameWaitStart = millis();
    // Response will be sent when frame is flushed (in update())
}

void RemoteControl::handleLuaExec(const uint8_t* code, uint16_t len) {
    LuaRuntime& lua = LuaRuntime::instance();

    if (!lua.isInitialized()) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Lua not initialized", 19);
        return;
    }

    lua_State* L = lua.getState();
    // Requests run from loop(), outside any active Lua call.
    lua_settop(L, 0);

    if (len == 0) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Empty code", 10);
        return;
    }

    // Load the code as a chunk with "return " prefix to capture expression results
    // First try as expression (return <code>), then as statement
    String wrappedCode = "return " + String((const char*)code, len);

    int loadResult = luaL_loadbuffer(L, wrappedCode.c_str(), wrappedCode.length(), "=remote");
    if (loadResult != LUA_OK) {
        // Expression failed, try as raw statement
        lua_pop(L, 1);
        loadResult = luaL_loadbuffer(L, (const char*)code, len, "=remote");
    }

    if (loadResult != LUA_OK) {
        // Compilation error
        const char* err = lua_tostring(L, -1);
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)err, strlen(err));
        lua_pop(L, 1);
        return;
    }

    // Execute the chunk
    int callResult = lua_pcall(L, 0, LUA_MULTRET, 0);

    if (callResult != LUA_OK) {
        // Runtime error
        const char* err = lua_tostring(L, -1);
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)err, strlen(err));
        lua_pop(L, 1);
        return;
    }

    // Convert result(s) to JSON
    int nresults = lua_gettop(L);

    if (nresults == 0) {
        // No return value
        sendResponse(RemoteStatus::OK, (const uint8_t*)"null", 4);
        return;
    }

    // Build JSON result (single value or array for multiple)
    char* resultBuf = getResultBuf();
    constexpr size_t RESULT_CAP = 4096;
    if (!resultBuf) {
        sendResponse(RemoteStatus::ERROR,
                     (const uint8_t*)"PSRAM alloc failed", 18);
        lua_settop(L, 0);
        return;
    }
    size_t pos = remote_json::serialize(L, 1, nresults, resultBuf, RESULT_CAP);

    lua_settop(L, 0);
    sendResponse(RemoteStatus::OK, (const uint8_t*)resultBuf, pos);
}

void RemoteControl::handleFileWrite(const uint8_t* payload, uint16_t len) {
    // Payload: [path_len:2 LE][path:path_len][file_data:remaining]
    // Path uses /fs/ prefix which maps to LittleFS root.
    if (len < 3) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Payload too short", 17);
        return;
    }

    uint16_t pathLen = payload[0] | ((uint16_t)payload[1] << 8);
    if (pathLen == 0 || pathLen > 256 || 2 + pathLen > len) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Invalid path length", 19);
        return;
    }

    char rawPath[257];
    memcpy(rawPath, payload + 2, pathLen);
    rawPath[pathLen] = '\0';

    // Strip /fs prefix to get the LittleFS-relative path
    const char* fsPath = rawPath;
    if (strncmp(rawPath, "/fs/", 4) == 0) {
        fsPath = rawPath + 3;  // "/fs/foo/bar" -> "/foo/bar"
    }

    const uint8_t* fileData = payload + 2 + pathLen;
    uint16_t dataLen = len - 2 - pathLen;

    // Create parent directories
    String pathStr(fsPath);
    for (int i = 1; i < (int)pathStr.length(); i++) {
        if (pathStr[i] == '/') {
            String dir = pathStr.substring(0, i);
            if (!LittleFS.exists(dir)) {
                LittleFS.mkdir(dir);
            }
        }
    }

    // Write file to LittleFS. A full /fs would make LittleFS panic on
    // the create/truncate, so refuse first.
    if (!fs_reserve::littleFsHasRoom()) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Filesystem full", 15);
        return;
    }
    auto f = LittleFS.open(fsPath, "w");
    if (!f) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Cannot open file", 16);
        return;
    }

    size_t written = f.write(fileData, dataLen);
    fs_reserve::noteWrite(&LittleFS, written);
    f.close();

    char resp[32];
    int respLen = snprintf(resp, sizeof(resp), "%u", (unsigned)written);
    sendResponse(RemoteStatus::OK, (const uint8_t*)resp, respLen);
}

void RemoteControl::handleFileRead(const uint8_t* payload, uint16_t len) {
    // Payload: [path_len:2 LE][path][offset:4 LE][length:4 LE]
    if (len < 10) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Payload too short", 17);
        return;
    }

    uint16_t pathLen = payload[0] | ((uint16_t)payload[1] << 8);
    if (pathLen == 0 || pathLen > 256 || 2 + pathLen + 8 > len) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Invalid path", 12);
        return;
    }

    char rawPath[257];
    memcpy(rawPath, payload + 2, pathLen);
    rawPath[pathLen] = '\0';

    const char* fsPath = rawPath;
    if (strncmp(rawPath, "/fs/", 4) == 0) fsPath = rawPath + 3;

    const uint8_t* meta = payload + 2 + pathLen;
    uint32_t offset = meta[0] | (meta[1] << 8) | (meta[2] << 16) | (meta[3] << 24);
    uint32_t readLen = meta[4] | (meta[5] << 8) | (meta[6] << 16) | (meta[7] << 24);

    // Cap read to payload buffer size
    if (readLen > PAYLOAD_CAP) readLen = PAYLOAD_CAP;

    auto f = LittleFS.open(fsPath, "r");
    if (!f) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"File not found", 14);
        return;
    }

    if (offset > 0) f.seek(offset);
    // Own scratch buffer: _payload may hold a USB request in flight when
    // this command came over WiFi.
    uint8_t* buf = (uint8_t*)heap_caps_malloc(readLen ? readLen : 1, MALLOC_CAP_SPIRAM);
    if (!buf) buf = (uint8_t*)malloc(readLen ? readLen : 1);
    if (!buf) {
        f.close();
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Out of memory", 13);
        return;
    }
    size_t got = f.read(buf, readLen);
    f.close();

    sendResponse(RemoteStatus::OK, buf, got);
    free(buf);
}

void RemoteControl::handleWriteAt(const uint8_t* payload, uint16_t len) {
    // Payload: [path_len:2 LE][path][offset:4 LE][data]
    if (len < 7) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Payload too short", 17);
        return;
    }

    uint16_t pathLen = payload[0] | ((uint16_t)payload[1] << 8);
    if (pathLen == 0 || pathLen > 256 || 2 + pathLen + 4 > len) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Invalid path", 12);
        return;
    }

    char rawPath[257];
    memcpy(rawPath, payload + 2, pathLen);
    rawPath[pathLen] = '\0';

    const char* fsPath = rawPath;
    if (strncmp(rawPath, "/fs/", 4) == 0) fsPath = rawPath + 3;

    const uint8_t* meta = payload + 2 + pathLen;
    uint32_t offset = meta[0] | (meta[1] << 8) | (meta[2] << 16) | (meta[3] << 24);

    const uint8_t* fileData = meta + 4;
    uint16_t dataLen = len - 2 - pathLen - 4;

    if (!fs_reserve::littleFsHasRoom()) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Filesystem full", 15);
        return;
    }
    // Open for read+write without truncating
    auto f = LittleFS.open(fsPath, "r+");
    if (!f) {
        sendResponse(RemoteStatus::ERROR, (const uint8_t*)"Cannot open file", 16);
        return;
    }

    f.seek(offset);
    size_t written = f.write(fileData, dataLen);
    fs_reserve::noteWrite(&LittleFS, written);
    f.close();

    char resp[32];
    int respLen = snprintf(resp, sizeof(resp), "%u", (unsigned)written);
    sendResponse(RemoteStatus::OK, (const uint8_t*)resp, respLen);
}
