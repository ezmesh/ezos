#include "keyboard.h"
#include "keyboard_matrix.h"
#include "i2c_bus.h"
#include "../loop_pacer.h"
#include "../util/log.h"
#include <Arduino.h>
#include <cstring>
#include <esp_timer.h>
#include <driver/gpio.h>

// Set to 1 to enable verbose keyboard debug logging
#define KB_DEBUG 0

#if KB_DEBUG
#define KB_LOG(...) Serial.printf(__VA_ARGS__)
#else
#define KB_LOG(...) ((void)0)
#endif

// Volatile counters for trackball interrupt mode
static volatile int16_t tb_int_up = 0;
static volatile int16_t tb_int_down = 0;
static volatile int16_t tb_int_left = 0;
static volatile int16_t tb_int_right = 0;
static volatile bool tb_int_click = false;
static volatile uint32_t tb_int_click_time = 0;

// ISR functions for trackball (must be in IRAM for ESP32)
static void IRAM_ATTR ISR_trackball_up() {
    tb_int_up++;
}

static void IRAM_ATTR ISR_trackball_down() {
    tb_int_down++;
}

static void IRAM_ATTR ISR_trackball_left() {
    tb_int_left++;
}

static void IRAM_ATTR ISR_trackball_right() {
    tb_int_right++;
}

static void IRAM_ATTR ISR_trackball_click() {
    tb_int_click = true;
    tb_int_click_time = millis();
}

// Trackball polling mode: a periodic esp_timer samples the four
// direction pins every kTbPollUs and counts HIGH->LOW edges into the same
// tb_int_* counters the ISRs use. The pulses of a quick flick are only a
// few ms apart, so sampling once per loop() pass (tens of ms) missed most
// of them. The timer only runs in polling mode; it wakes the CPU every
// kTbPollUs, which is the price of the fallback on boards whose pins
// misbehave with GPIO interrupts.
static constexpr uint64_t kTbPollUs = 1000;
static esp_timer_handle_t tb_poll_timer = nullptr;
static uint8_t tb_poll_last = 0;  // bit set = pin was LOW at the last sample

static void tb_poll_cb(void*) {
    uint8_t cur = 0;
    if (gpio_get_level((gpio_num_t)TRACKBALL_UP) == 0)    cur |= 1;
    if (gpio_get_level((gpio_num_t)TRACKBALL_DOWN) == 0)  cur |= 2;
    if (gpio_get_level((gpio_num_t)TRACKBALL_LEFT) == 0)  cur |= 4;
    if (gpio_get_level((gpio_num_t)TRACKBALL_RIGHT) == 0) cur |= 8;
    uint8_t fell = cur & ~tb_poll_last;
    tb_poll_last = cur;
    if (!fell) return;
    noInterrupts();
    if (fell & 1) tb_int_up++;
    if (fell & 2) tb_int_down++;
    if (fell & 4) tb_int_left++;
    if (fell & 8) tb_int_right++;
    interrupts();
}

static void tb_poll_start() {
    if (!tb_poll_timer) {
        esp_timer_create_args_t args = {};
        args.callback = tb_poll_cb;
        args.name = "tb_poll";
        if (esp_timer_create(&args, &tb_poll_timer) != ESP_OK) {
            tb_poll_timer = nullptr;
            return;
        }
    }
    // Seed the previous state so pins already LOW don't count as edges.
    tb_poll_last = 0xFF;
    tb_poll_cb(nullptr);
    esp_timer_start_periodic(tb_poll_timer, kTbPollUs);
}

static void tb_poll_stop() {
    if (tb_poll_timer) esp_timer_stop(tb_poll_timer);
}

void Keyboard::pauseTrackballPoll() {
    if (_trackballMode != TrackballMode::POLLING || !tb_poll_timer) return;
    esp_timer_stop(tb_poll_timer);
}

void Keyboard::resumeTrackballPoll() {
    if (_trackballMode != TrackballMode::POLLING || !tb_poll_timer) return;
    if (esp_timer_is_active(tb_poll_timer)) return;
    // Sample now, against the levels seen before the pause (no re-seed as
    // in tb_poll_start()), so the step that ended the wait is counted.
    tb_poll_cb(nullptr);
    esp_timer_start_periodic(tb_poll_timer, kTbPollUs);
}

// Trackball click, sampled by Keyboard::sampleClick(): a press counts once
// it has stayed LOW for kClickHoldMs. Sampling it from the kb_scan task
// (every 10 ms) instead of once per loop() pass means a short click is not
// missed when a frame takes longer than the click.
static constexpr uint32_t kClickHoldMs = 30;
static volatile bool tb_click_pending = false;

// Keyboard commands (from T-Deck keyboard firmware)
namespace KBCommands {
    constexpr uint8_t CMD_BRIGHTNESS = 0x01;
    constexpr uint8_t CMD_MODE_RAW = 0x03;     // Raw mode - sends matrix state
}

Keyboard::Keyboard() : _wire(nullptr) {
    _stateMtx = xSemaphoreCreateRecursiveMutex();
}

namespace {
// Holds Keyboard::_stateMtx for the lifetime of the object.
class StateLock {
public:
    explicit StateLock(SemaphoreHandle_t m) : _m(m) {
        if (_m) xSemaphoreTakeRecursive(_m, portMAX_DELAY);
    }
    ~StateLock() { if (_m) xSemaphoreGiveRecursive(_m); }
    StateLock(const StateLock&) = delete;
    StateLock& operator=(const StateLock&) = delete;
private:
    SemaphoreHandle_t _m;
};
}  // namespace

void Keyboard::scanTaskEntry(void* arg) {
    Keyboard* kb = static_cast<Keyboard*>(arg);
    for (;;) {
        // kScanPeriodMs normally. Inside a light-sleep window the loop
        // already wakes every max_wait_ms (20 ms with the panel on, 100 ms
        // off), so scan on that cadence, capped at kScanPeriodIdleMs: a
        // tap lasts well over 20 ms, and with the panel off a press only
        // has to wake the screen.
        uint32_t period = loop_pacer::maxWaitMs();
        if (period < kScanPeriodMs) period = kScanPeriodMs;
        if (period > kScanPeriodIdleMs) period = kScanPeriodIdleMs;
        vTaskDelay(pdMS_TO_TICKS(period));
        const int64_t scanStartUs = esp_timer_get_time();
        bool queued = kb->sampleClick();
        {
            StateLock lock(kb->_stateMtx);
            uint8_t before = kb->_eventHead;
            kb->scanMatrix();
            queued = queued || kb->_eventHead != before;
        }
        loop_pacer::addSection(loop_pacer::kSecKbScan,
                               uint32_t(esp_timer_get_time() - scanStartUs));
        // End the loop task's idle wait so the key is handled now rather
        // than at its next timed pass.
        if (queued) loop_pacer::wake();
    }
}

void Keyboard::startScanTask() {
    if (_scanTask || !_stateMtx) return;
    // Same core as loop() (Arduino runs it on core 1) and one priority
    // above it, so a scan pre-empts a long Lua frame for the ~0.3 ms an
    // I2C read takes instead of waiting for the frame to finish.
    BaseType_t ok = xTaskCreatePinnedToCore(scanTaskEntry, "kb_scan", 3072,
                                            this, 2, &_scanTask, 1);
    if (ok != pdPASS) {
        _scanTask = nullptr;
        LOG("KB", "scan task not started, scanning once per loop pass");
    } else {
        LOG("KB", "matrix scan task started (%u ms)", (unsigned)kScanPeriodMs);
    }
}

bool Keyboard::init() {
    if (_initialized) {
        return true;
    }

    // Initialize I2C for keyboard - try default Wire first
    _wire = &Wire;
    _wire->begin(KB_I2C_SDA, KB_I2C_SCL, I2C_FREQ);
    _wire->setTimeout(50);  // 50ms timeout to prevent blocking on special keys like mic
    Serial.printf("Keyboard using Wire on SDA=%d, SCL=%d\n", KB_I2C_SDA, KB_I2C_SCL);

    // Configure interrupt pin if available
    if (KB_INT >= 0) {
        pinMode(KB_INT, INPUT_PULLUP);
    }

    // Check if keyboard responds
    _wire->beginTransmission(KB_I2C_ADDR);
    uint8_t error = _wire->endTransmission();

    if (error != 0) {
        Serial.printf("Keyboard not found at 0x%02X (error %d)\n", KB_I2C_ADDR, error);
        return false;
    }

    Serial.println("Keyboard initialized");

    // Scan I2C bus for all devices and probe them
    Serial.println("Scanning I2C bus for devices...");
    for (uint8_t addr = 1; addr < 127; addr++) {
        _wire->beginTransmission(addr);
        uint8_t scanError = _wire->endTransmission();
        if (scanError == 0) {
            Serial.printf("  I2C device at 0x%02X: ", addr);

            // Try to read some bytes from it
            _wire->requestFrom(addr, (uint8_t)8);
            uint8_t count = 0;
            while (_wire->available() && count < 8) {
                uint8_t b = _wire->read();
                Serial.printf("%02X ", b);
                count++;
            }
            if (count == 0) {
                Serial.print("(no data)");
            }
            Serial.println();
        }
    }

    // Check interrupt pin state
    Serial.printf("Keyboard INT pin (GPIO%d) state: %s\n", KB_INT, digitalRead(KB_INT) == LOW ? "LOW (active)" : "HIGH");

    // Initialize trackball GPIO pins (directly connected, active LOW)
    pinMode(TRACKBALL_UP, INPUT_PULLUP);
    pinMode(TRACKBALL_DOWN, INPUT_PULLUP);
    pinMode(TRACKBALL_LEFT, INPUT_PULLUP);
    pinMode(TRACKBALL_RIGHT, INPUT_PULLUP);
    pinMode(TRACKBALL_CLICK, INPUT_PULLUP);
    Serial.printf("Trackball GPIOs: UP=%d DOWN=%d LEFT=%d RIGHT=%d CLICK=%d\n",
                  TRACKBALL_UP, TRACKBALL_DOWN, TRACKBALL_LEFT, TRACKBALL_RIGHT, TRACKBALL_CLICK);

    _trackballFound = true;

    _initialized = true;

    // The driver starts in polling mode; boot.lua switches to interrupt
    // mode unless the kb_tb_intr pref says otherwise.
    if (_trackballMode == TrackballMode::POLLING) tb_poll_start();

    // Raw-matrix mode is engaged from boot.lua after services come up —
    // the C3 tends to NAK the mode-switch command this early after cold
    // boot. Until that call lands we stay in NORMAL mode and read()
    // returns nothing useful from the keyboard (trackball still works).
    return true;
}

bool Keyboard::available() {
    if (!_initialized) return false;

    // Check interrupt pin if available (active low)
    if (KB_INT >= 0) {
        return digitalRead(KB_INT) == LOW;
    }

    // Otherwise, try to read from I2C
    i2c_bus::Guard bus;
    _wire->requestFrom((uint8_t)KB_I2C_ADDR, (uint8_t)1);
    if (_wire->available()) {
        // Peek at the data without consuming it
        // Note: This actually consumes the byte, so we need a different approach
        // For now, we'll just check if data is available
        return true;
    }

    return false;
}

bool Keyboard::injectEvent(const KeyEvent& event) {
    // Add event to circular queue (thread-safe with single producer)
    size_t nextHead = (_injectHead + 1) % INJECT_QUEUE_SIZE;
    if (nextHead == _injectTail) return false;  // queue full: event dropped
    _injectQueue[_injectHead] = event;
    _injectHead = nextHead;
    return true;
}

bool Keyboard::hasKeyActivity() const {
    if (!_trackballEnabled) return false;
    // Check keyboard interrupt pin for activity
    // Note: KB_INT (GPIO 46) seems to always be LOW on T-Deck Plus, so we skip it
    // Only check trackball pins as wake sources
    bool tbClick = (digitalRead(TRACKBALL_CLICK) == LOW);
    bool tbUp = (digitalRead(TRACKBALL_UP) == LOW);
    bool tbDown = (digitalRead(TRACKBALL_DOWN) == LOW);
    bool tbLeft = (digitalRead(TRACKBALL_LEFT) == LOW);
    bool tbRight = (digitalRead(TRACKBALL_RIGHT) == LOW);

    return tbClick || tbUp || tbDown || tbLeft || tbRight;
}

KeyEvent Keyboard::read() {
    if (!_initialized) {
        return KeyEvent::invalid();
    }

    // Remote-control injections (from the USB protocol) take precedence.
    if (_injectTail != _injectHead) {
        KeyEvent event = _injectQueue[_injectTail];
        _injectTail = (_injectTail + 1) % INJECT_QUEUE_SIZE;
        return event;
    }

    // Drain any events queued from the previous matrix scan before
    // sampling again — a chord press produces multiple rising edges in
    // a single scan and we only return one per read() call.
    KeyEvent queued;
    {
        StateLock lock(_stateMtx);
        if (popEvent(queued)) return queued;

        // Scan the matrix for new edges. The keyboard is only supported
        // in raw mode: if the C3 firmware never accepted the raw-mode
        // command (engageRaw() failed), we fall through to trackball
        // handling only and character input is unavailable until the C3
        // is reflashed. With the scan task running it does the scanning;
        // this inline scan is the fallback if the task could not start.
        if (_rawEngaged && !_scanTask) {
            scanMatrix();
            if (popEvent(queued)) return queued;
        }
    }

    // Trackball handling - supports both polling and interrupt modes
    uint32_t now = millis();

    if (!_trackballEnabled) {
        // Drain anything the ISRs counted so a later re-enable starts
        // from rest instead of replaying ghost movement.
        noInterrupts();
        tb_int_up = 0;
        tb_int_down = 0;
        tb_int_left = 0;
        tb_int_right = 0;
        interrupts();
        _trackballX = 0;
        _trackballY = 0;
        return KeyEvent::invalid();
    }

    // Click: sampled by the kb_scan task when it runs, inline otherwise.
    if (!_scanTask) sampleClick();
    bool clickEvent = tb_click_pending;
    tb_click_pending = false;

    if (_trackballMode == TrackballMode::INTERRUPT_DRIVEN) {
        // Interrupt mode: read from volatile counters set by ISRs
        // Atomically read and reset counters
        noInterrupts();
        int16_t intUp = tb_int_up;
        int16_t intDown = tb_int_down;
        int16_t intLeft = tb_int_left;
        int16_t intRight = tb_int_right;
        tb_int_up = 0;
        tb_int_down = 0;
        tb_int_left = 0;
        tb_int_right = 0;
        interrupts();

        if (clickEvent) {
            _lastTrackballMs = now;
            return KeyEvent::fromSpecial(SpecialKey::ENTER, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
        }

        // Accumulate trackball movement from interrupt counters
        _trackballY -= intUp;
        _trackballY += intDown;
        _trackballX -= intLeft;
        _trackballX += intRight;
    } else {
        // Polling mode: tb_poll_cb counts edges into the same counters.
        noInterrupts();
        int16_t pUp = tb_int_up, pDown = tb_int_down;
        int16_t pLeft = tb_int_left, pRight = tb_int_right;
        tb_int_up = tb_int_down = tb_int_left = tb_int_right = 0;
        interrupts();

        if (clickEvent) {
            _lastTrackballMs = now;
            return KeyEvent::fromSpecial(SpecialKey::ENTER, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
        }

        _trackballY += pDown - pUp;
        _trackballX += pRight - pLeft;
    }

    // Generate directional keys when threshold reached
    if (_trackballY <= -_trackballThreshold) {
        _trackballY = 0;
        _lastTrackballMs = now;
        return KeyEvent::fromSpecial(SpecialKey::UP, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
    }
    if (_trackballY >= _trackballThreshold) {
        _trackballY = 0;
        _lastTrackballMs = now;
        return KeyEvent::fromSpecial(SpecialKey::DOWN, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
    }
    if (_trackballX <= -_trackballThreshold) {
        _trackballX = 0;
        _lastTrackballMs = now;
        return KeyEvent::fromSpecial(SpecialKey::LEFT, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
    }
    if (_trackballX >= _trackballThreshold) {
        _trackballX = 0;
        _lastTrackballMs = now;
        return KeyEvent::fromSpecial(SpecialKey::RIGHT, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
    }

    return KeyEvent::invalid();
}

KeyEvent Keyboard::readTrackball() {
    // T-Deck Plus trackball is integrated with keyboard at 0x55
    // Try reading from keyboard with register 0x01 for trackball data
    static uint32_t lastDebug = 0;
    static uint32_t readCount = 0;
    bool shouldDebug = (readCount < 30) || (millis() - lastDebug > 2000);

    // Method 1: Write register address first, then read
    i2c_bus::Guard bus;
    _wire->beginTransmission(KB_I2C_ADDR);
    _wire->write(0x01);  // Trackball register
    _wire->endTransmission(false);  // Don't release bus

    _wire->requestFrom((uint8_t)KB_I2C_ADDR, (uint8_t)5);

    uint8_t bytesAvail = _wire->available();

    if (bytesAvail == 0) {
        if (shouldDebug) {
            Serial.printf("Trackball from KB: no bytes\n");
            lastDebug = millis();
            readCount++;
        }
        return KeyEvent::invalid();
    }

    uint8_t data[8] = {0};
    uint8_t i = 0;
    while (_wire->available() && i < 8) {
        data[i++] = _wire->read();
    }

    // Check if any non-zero data
    bool hasData = false;
    for (uint8_t j = 0; j < bytesAvail; j++) {
        if (data[j] != 0) hasData = true;
    }

    if (shouldDebug || hasData) {
        Serial.printf("Trackball KB reg: got %d bytes: ", bytesAvail);
        for (uint8_t j = 0; j < bytesAvail && j < 8; j++) {
            Serial.printf("%02X ", data[j]);
        }
        Serial.println();
        lastDebug = millis();
        readCount++;
    }

    if (bytesAvail < 5) {
        return KeyEvent::invalid();
    }

    uint8_t left = data[0];
    uint8_t right = data[1];
    uint8_t up = data[2];
    uint8_t down = data[3];
    uint8_t click = data[4];

    // Accumulate movement
    _trackballX += (int8_t)right - (int8_t)left;
    _trackballY += (int8_t)down - (int8_t)up;

    // Handle click as Enter
    if (click) {
        return KeyEvent::fromSpecial(SpecialKey::ENTER, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
    }

    // Generate key events when threshold is reached
    if (_trackballY <= -_trackballThreshold) {
        _trackballY = 0;
        _trackballX = 0;
        return KeyEvent::fromSpecial(SpecialKey::UP, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
    }
    if (_trackballY >= _trackballThreshold) {
        _trackballY = 0;
        _trackballX = 0;
        return KeyEvent::fromSpecial(SpecialKey::DOWN, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
    }
    if (_trackballX <= -_trackballThreshold) {
        _trackballX = 0;
        _trackballY = 0;
        return KeyEvent::fromSpecial(SpecialKey::LEFT, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
    }
    if (_trackballX >= _trackballThreshold) {
        _trackballX = 0;
        _trackballY = 0;
        return KeyEvent::fromSpecial(SpecialKey::RIGHT, _shiftHeld, _ctrlHeld, _altHeld, _fnHeld);
    }

    return KeyEvent::invalid();
}

KeyEvent Keyboard::readBlocking(uint32_t timeoutMs) {
    uint32_t start = millis();

    while (true) {
        KeyEvent event = read();
        if (event.valid) {
            return event;
        }

        // Check timeout (0 means wait forever)
        if (timeoutMs > 0 && (millis() - start) >= timeoutMs) {
            return KeyEvent::invalid();
        }

        delay(10);  // Small delay to prevent busy-waiting
    }
}

void Keyboard::setBacklight(uint8_t level) {
    if (!_initialized || !_wire) return;

    _backlightLevel = level;

    // Send brightness command to keyboard controller
    i2c_bus::Guard bus;
    _wire->beginTransmission(KB_I2C_ADDR);
    _wire->write(KBCommands::CMD_BRIGHTNESS);
    _wire->write(level);
    uint8_t error = _wire->endTransmission();

    if (error != 0) {
        Serial.printf("[Keyboard] Backlight set failed (error %d)\n", error);
    } else {
        Serial.printf("[Keyboard] Backlight set to %d\n", level);
    }
}

bool Keyboard::engageRaw() {
    if (!_initialized || !_wire) return false;

    // Issue the mode-switch command and trust the keyboard to honour
    // it. A verify read is unreliable: the C3's first post-switch read
    // can return partial bytes while it finishes the change, and
    // treating that as failure would leave the host not scanning even
    // though the C3 had switched. Scans that happen before the C3 is
    // ready just return no edges; the next scan self-heals.
    uint8_t error;
    {
        i2c_bus::Guard bus;
        _wire->beginTransmission(KB_I2C_ADDR);
        _wire->write(KBCommands::CMD_MODE_RAW);
        error = _wire->endTransmission();
    }
    if (error != 0) {
        Serial.printf("[Keyboard] Raw mode switch wire error %d\n", error);
        return false;
    }

    {
        StateLock lock(_stateMtx);
        _rawEngaged = true;
        memset(_rawMatrix, 0, sizeof(_rawMatrix));
        memset(_prevMatrix, 0, sizeof(_prevMatrix));
    }

    // Short settling delay so the first caller-initiated read after
    // this doesn't race with the C3's mode swap.
    delay(10);
    startScanTask();
    return true;
}

bool Keyboard::readRawMatrix(uint8_t matrix[MATRIX_COLS]) {
    if (!_initialized || !_wire) return false;

    // Request data from keyboard; the reply is read from Wire's shared
    // buffer below, so hold the bus until then.
    i2c_bus::Guard bus;
    _wire->requestFrom((uint8_t)KB_I2C_ADDR, (uint8_t)MATRIX_COLS);

    // Read whatever bytes are available, fill rest with zeros
    uint8_t available = _wire->available();
    if (available == 0) {
        return false;
    }

    for (uint8_t col = 0; col < MATRIX_COLS; col++) {
        if (col < available) {
            matrix[col] = _wire->read();
        } else {
            matrix[col] = 0;
        }
        _rawMatrix[col] = matrix[col];
    }

    return true;
}

bool Keyboard::isKeyPressed(uint8_t col, uint8_t row) {
    if (col >= MATRIX_COLS || row >= MATRIX_ROWS) return false;

    // Use cached matrix state
    return (_rawMatrix[col] & (1 << row)) != 0;
}

uint64_t Keyboard::getRawMatrixBits() {
    uint64_t bits = 0;

    // Read fresh matrix data
    uint8_t matrix[MATRIX_COLS];
    if (!readRawMatrix(matrix)) {
        return 0;
    }

    // Pack into 64-bit value: bits 0-6 = col 0, bits 7-13 = col 1, etc. (7 bits per column)
    for (uint8_t col = 0; col < MATRIX_COLS; col++) {
        bits |= ((uint64_t)(matrix[col] & 0x7F)) << (col * 7);
    }

    return bits;
}

void Keyboard::setTrackballEnabled(bool enabled) {
    _trackballEnabled = enabled;
    noInterrupts();
    tb_int_up = 0;
        tb_int_down = 0;
        tb_int_left = 0;
        tb_int_right = 0;
    tb_int_click = false;
    interrupts();
    _trackballX = 0;
    _trackballY = 0;
}

bool Keyboard::findPosition(char c, uint8_t& col, uint8_t& row) {
    char lc = (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c;
    for (int layer = 0; layer < 2; layer++) {
        for (uint8_t cc = 0; cc < kb_matrix::COLS; cc++) {
            for (uint8_t rr = 0; rr < kb_matrix::ROWS; rr++) {
                if (kb_matrix::isModifierPosition(cc, rr)) continue;
                char k = layer == 0 ? kb_matrix::BASE[cc][rr] : kb_matrix::SYM[cc][rr];
                if (k && k == lc) { col = cc; row = rr; return true; }
            }
        }
    }
    return false;
}

bool Keyboard::guardRejectsEdge(uint8_t col, uint8_t row) {
    if (kb_matrix::isModifierPosition(col, row)) return false;
    GuardCell& g = _guardCells[col][row];
    uint32_t now = millis();
    if (g.quarantineUntil && (int32_t)(now - g.quarantineUntil) < 0) return true;
    g.quarantineUntil = 0;
    if (g.edges == 0 || now - g.winStart > GUARD_WINDOW_MS) {
        g.winStart = now;
        g.edges = 0;
    }
    if (++g.edges > GUARD_MAX_EDGES) {
        g.quarantineUntil = now + GUARD_QUARANTINE_MS;
        g.edges = 0;
        _guardTrips++;
        return true;
    }
    return false;
}

void Keyboard::setInputGuard(bool enabled) {
    StateLock lock(_stateMtx);
    _guard = enabled;
    resetGuard();
}

void Keyboard::resetGuard() {
    StateLock lock(_stateMtx);
    for (auto& col : _guardCells)
        for (auto& g : col) g = GuardCell();
    _guardTrips = 0;
}

uint8_t Keyboard::getGuardedKeys(char* out, uint8_t cap) const {
    uint8_t n = 0;
    uint32_t now = millis();
    for (uint8_t col = 0; col < kb_matrix::COLS && n < cap; col++) {
        for (uint8_t row = 0; row < kb_matrix::ROWS && n < cap; row++) {
            const GuardCell& g = _guardCells[col][row];
            bool q = g.quarantineUntil && (int32_t)(now - g.quarantineUntil) < 0;
            if (!q && !g.stuck) continue;
            char c = kb_matrix::BASE[col][row];
            out[n++] = (c >= 0x21 && c < 0x7F) ? c : '?';
        }
    }
    return n;
}

void Keyboard::clearKeyMap() {
    StateLock lock(_stateMtx);
    _remapCount = 0;
    _latched = 0;
}

bool Keyboard::addKeyRemap(char src, KeyRemap::Kind kind, char dstChar) {
    StateLock lock(_stateMtx);
    uint8_t col, row;
    if (!findPosition(src, col, row)) return false;
    // Replace an existing entry for the same position.
    for (uint8_t i = 0; i < _remapCount; i++) {
        if (_remap[i].col == col && _remap[i].row == row) {
            _remap[i].kind = kind;
            _remap[i].ch = dstChar;
            return true;
        }
    }
    if (_remapCount >= MAX_REMAPS) return false;
    _remap[_remapCount++] = KeyRemap{col, row, kind, dstChar};
    return true;
}

const KeyRemap* Keyboard::findRemap(uint8_t col, uint8_t row) const {
    for (uint8_t i = 0; i < _remapCount; i++) {
        if (_remap[i].col == col && _remap[i].row == row) return &_remap[i];
    }
    return nullptr;
}

void Keyboard::setStickyModifiers(bool enabled) {
    StateLock lock(_stateMtx);
    _stickyMods = enabled;
    _latched = 0;
}

bool Keyboard::sampleClick() {
    static bool held = false;
    static bool fired = false;
    static uint32_t since = 0;
    if (!_trackballFound) return false;
    uint32_t now = millis();
    if (digitalRead(TRACKBALL_CLICK) == LOW) {
        // Re-assert the pull-up while held: on some T-Decks the click pin
        // sticks LOW or bounces without it.
        pinMode(TRACKBALL_CLICK, INPUT_PULLUP);
        if (!held) { held = true; fired = false; since = now; }
        else if (!fired && now - since >= kClickHoldMs) {
            fired = true;
            if (_trackballEnabled) { tb_click_pending = true; return true; }
        }
    } else {
        held = false;
        fired = false;
    }
    return false;
}

void Keyboard::setTrackballMode(TrackballMode mode) {
    if (!_initialized || !_trackballFound) return;
    if (mode == _trackballMode) return;

    // Detach any existing interrupts first
    detachInterrupt(TRACKBALL_UP);
    detachInterrupt(TRACKBALL_DOWN);
    detachInterrupt(TRACKBALL_LEFT);
    detachInterrupt(TRACKBALL_RIGHT);
    tb_poll_stop();

    if (mode == TrackballMode::INTERRUPT_DRIVEN) {
        // Reset interrupt counters
        tb_int_up = 0;
        tb_int_down = 0;
        tb_int_left = 0;
        tb_int_right = 0;
        tb_int_click = false;

        // Attach directional interrupts only. Click is handled via debounced
        // polling in both modes because the stuck-pin workaround re-asserts
        // INPUT_PULLUP, which would disable an attached interrupt on ESP32.
        attachInterrupt(digitalPinToInterrupt(TRACKBALL_UP), ISR_trackball_up, FALLING);
        attachInterrupt(digitalPinToInterrupt(TRACKBALL_DOWN), ISR_trackball_down, FALLING);
        attachInterrupt(digitalPinToInterrupt(TRACKBALL_LEFT), ISR_trackball_left, FALLING);
        attachInterrupt(digitalPinToInterrupt(TRACKBALL_RIGHT), ISR_trackball_right, FALLING);

        Serial.println("[Keyboard] Trackball mode: INTERRUPT");
    } else {
        // Polling mode: interrupts detached above, edges counted by the
        // tb_poll timer.
        noInterrupts();
        tb_int_up = tb_int_down = tb_int_left = tb_int_right = 0;
        interrupts();
        tb_poll_start();
        Serial.println("[Keyboard] Trackball mode: POLLING");
    }

    // Reset trackball accumulators
    _trackballX = 0;
    _trackballY = 0;

    _trackballMode = mode;
}

// ---------------------------------------------------------------------------
// Matrix-based key scanner.
// ---------------------------------------------------------------------------
//
// Runs every read() that finds the event queue empty. Samples the 5-byte
// matrix, diffs against _prevMatrix to find rising edges, looks each edge
// up in the keymap (applying Shift/Sym layer as needed), and queues a
// KeyEvent per press. Modifier bits update state only — they don't emit
// their own events.

// Build a KeyEvent for the character or special key at (col, row) given
// the current modifier/layer state. Returns an invalid event if the
// position is a modifier or unused.
static KeyEvent eventForPosition(uint8_t col, uint8_t row,
                                 bool shift, bool alt, bool sym,
                                 bool ctrl, bool fn,
                                 const KeyRemap* remap = nullptr) {
    if (kb_matrix::isModifierPosition(col, row)) return KeyEvent::invalid();
    // A remapped position produces the replacement key instead of its
    // own. This happens before the layer lookup so the modifiers in
    // effect still apply to the replacement.
    if (remap) {
        switch (remap->kind) {
            case KeyRemap::ENTER:
                return KeyEvent::fromSpecial(SpecialKey::ENTER, shift, ctrl, alt, fn);
            case KeyRemap::BACK:
                return KeyEvent::fromSpecial(SpecialKey::BACKSPACE, shift, ctrl, alt, fn);
            case KeyRemap::CHAR: {
                char c = remap->ch;
                if (shift && c >= 'a' && c <= 'z') c = c - 'a' + 'A';
                return KeyEvent::fromChar(c, shift, ctrl, alt, fn);
            }
            default:
                return KeyEvent::invalid();  // modifiers never reach here
        }
    }
    if (col == kb_matrix::ENTER_COL && row == kb_matrix::ENTER_ROW)
        return KeyEvent::fromSpecial(SpecialKey::ENTER, shift, ctrl, alt, fn);
    if (col == kb_matrix::BACKSPACE_COL && row == kb_matrix::BACKSPACE_ROW)
        return KeyEvent::fromSpecial(SpecialKey::BACKSPACE, shift, ctrl, alt, fn);
    char c = sym ? kb_matrix::SYM[col][row] : kb_matrix::BASE[col][row];
    if (!c) return KeyEvent::invalid();
    if (shift && c >= 'a' && c <= 'z') c = c - 'a' + 'A';
    return KeyEvent::fromChar(c, shift, ctrl, alt, fn);
}

void Keyboard::scanMatrix() {
    uint8_t matrix[MATRIX_COLS];
    if (!readRawMatrix(matrix)) return;

    // Track modifier / layer state from the freshly-sampled bits.
    bool shift = (matrix[kb_matrix::SHIFT1_COL] & (1 << kb_matrix::SHIFT1_ROW)) != 0
              || (matrix[kb_matrix::SHIFT2_COL] & (1 << kb_matrix::SHIFT2_ROW)) != 0;
    bool alt   = (matrix[kb_matrix::ALT_COL]    & (1 << kb_matrix::ALT_ROW))    != 0;
    bool sym   = (matrix[kb_matrix::SYM_COL]    & (1 << kb_matrix::SYM_ROW))    != 0;
    _shiftHeld = shift;
    _altHeld   = alt;
    _symHeld   = sym;

    // Sticky modifiers: a modifier's rising edge toggles its latch. The
    // latch is OR-ed into the next non-modifier press below and then
    // cleared, so Alt-tap followed by M behaves like Alt+M.
    uint8_t mods = (shift ? 1 : 0) | (alt ? 2 : 0) | (sym ? 4 : 0);
    if (_stickyMods) {
        _latched ^= (mods & ~_prevMods);
    }
    _prevMods = mods;

    // Rising-edge bits per column: new AND NOT previous.
    for (uint8_t col = 0; col < kb_matrix::COLS; col++) {
        uint8_t rising = matrix[col] & ~_prevMatrix[col];
        if (rising == 0) continue;

        for (uint8_t row = 0; row < kb_matrix::ROWS; row++) {
            if ((rising & (1 << row)) == 0) continue;
            if (kb_matrix::isModifierPosition(col, row)) continue;
            bool lShift = shift || (_latched & 1);
            bool lAlt   = alt   || (_latched & 2);
            bool lSym   = sym   || (_latched & 4);
            if (_guard && guardRejectsEdge(col, row)) continue;
            const KeyRemap* remap = findRemap(col, row);
            if (remap && remap->isModifier()) {
                // A surviving key standing in for a dead modifier: its
                // press latches that modifier for the next key, whether
                // or not sticky_mods is on. Pressing it again clears it.
                _latched ^= remap->modBit();
                continue;
            }
            KeyEvent evt = eventForPosition(col, row, lShift, lAlt, lSym,
                                            _ctrlHeld, _fnHeld, remap);
            if (!evt.valid) continue;
            // Any real key consumes the one-shot latch, including keys
            // pressed while a modifier is physically held: that modifier
            // was already toggled on its own rising edge, so leaving the
            // latch set would apply it a second time to the next key.
            _latched = 0;
            pushEvent(evt);

            // Start/replace repeat tracking with this key.
            _heldCol         = col;
            _heldRow         = row;
            _heldPressTime   = millis();
            _heldLastRepeat  = _heldPressTime;
            _heldRepeating   = false;
        }
    }

    // Guard: a non-modifier key held past GUARD_STUCK_MS stops repeating
    // and counts as a fault; releasing it clears the flag.
    if (_guard) {
        uint32_t now = millis();
        for (uint8_t col = 0; col < kb_matrix::COLS; col++) {
            for (uint8_t row = 0; row < kb_matrix::ROWS; row++) {
                GuardCell& g = _guardCells[col][row];
                bool down = (matrix[col] & (1 << row)) != 0;
                if (!down) { g.downSince = 0; g.stuck = false; continue; }
                if (g.downSince == 0) g.downSince = now;
                if (!g.stuck && !kb_matrix::isModifierPosition(col, row)
                        && now - g.downSince >= GUARD_STUCK_MS) {
                    g.stuck = true;
                    _guardTrips++;
                    if (_heldCol == (int8_t)col && _heldRow == (int8_t)row) {
                        _heldCol = -1;
                        _heldRepeating = false;
                    }
                }
            }
        }
    }

    // Repeat: if the tracked key is still down, fire synthetic press
    // events on the delay/rate schedule. If it's released, drop tracking.
    if (_heldCol >= 0) {
        bool stillHeld = (matrix[_heldCol] & (1 << _heldRow)) != 0;
        if (!stillHeld) {
            _heldCol = -1;
            _heldRepeating = false;
        } else if (_keyRepeatEnabled) {
            uint32_t now = millis();
            if (!_heldRepeating) {
                if (now - _heldPressTime >= _keyRepeatDelay) {
                    _heldRepeating = true;
                    _heldLastRepeat = now;
                    KeyEvent rep = eventForPosition(_heldCol, _heldRow,
                                                    shift, alt, sym,
                                                    _ctrlHeld, _fnHeld,
                                                    findRemap(_heldCol, _heldRow));
                    rep.repeat = true;
                    pushEvent(rep);
                }
            } else if (now - _heldLastRepeat >= _keyRepeatRate) {
                _heldLastRepeat = now;
                KeyEvent rep = eventForPosition(_heldCol, _heldRow,
                                                shift, alt, sym,
                                                _ctrlHeld, _fnHeld,
                                                findRemap(_heldCol, _heldRow));
                rep.repeat = true;
                pushEvent(rep);
            }
        }
    }

    // Snapshot for next scan.
    memcpy(_prevMatrix, matrix, kb_matrix::COLS);
}

bool Keyboard::pushEvent(const KeyEvent& e) {
    uint8_t next = (_eventHead + 1) % MATRIX_EVENT_QUEUE;
    if (next == _eventTail) return false;  // queue full — drop
    _eventQueue[_eventHead] = e;
    _eventHead = next;
    return true;
}

bool Keyboard::popEvent(KeyEvent& out) {
    if (_eventTail == _eventHead) return false;
    out = _eventQueue[_eventTail];
    _eventTail = (_eventTail + 1) % MATRIX_EVENT_QUEUE;
    return true;
}

bool Keyboard::isHeld(char c) {
    // Find the character's matrix position in either layer. Case-insensitive
    // for alpha keys so is_held('w') and is_held('W') both work.
    char lc = (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c;
    for (uint8_t col = 0; col < kb_matrix::COLS; col++) {
        for (uint8_t row = 0; row < kb_matrix::ROWS; row++) {
            char k = kb_matrix::BASE[col][row];
            if (!k) k = kb_matrix::SYM[col][row];
            if (k && k == lc) {
                return (_prevMatrix[col] & (1 << row)) != 0;
            }
        }
    }
    return false;
}
