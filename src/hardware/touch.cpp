#include "touch.h"
#include "../config.h"

// GT911 register map (subset; see datasheet "Real-time Information" page).
//
// 0x8140 .. 0x8143 : product ID, 4 ASCII bytes ("911\0" on this part).
// 0x8144 .. 0x8145 : firmware version, little-endian u16.
// 0x814E           : status byte. bit7 = buffer ready, bits 0..3 = count.
// 0x814F + n*8     : point n (n=0..4), 8 bytes each:
//                      [track_id][x_lo][x_hi][y_lo][y_hi][size_lo][size_hi][reserved]
namespace {
    // Command register: 0x05 = screen off (sleep mode).
    constexpr uint16_t REG_COMMAND      = 0x8040;
    constexpr uint8_t  CMD_SLEEP        = 0x05;
    // Module switch 1: bits 0..1 select how INT signals a sample
    // (0 rising edge, 1 falling edge, 2 low level, 3 high level).
    constexpr uint16_t REG_MODULE_SW1   = 0x804D;
    constexpr uint16_t REG_PRODUCT_ID   = 0x8140;
    constexpr uint16_t REG_FW_VERSION   = 0x8144;
    constexpr uint16_t REG_STATUS       = 0x814E;
    constexpr uint16_t REG_POINT_BASE   = 0x814F;
    constexpr size_t   POINT_STRIDE     = 8;
}

#include "i2c_bus.h"
#include "../loop_pacer.h"
#include "driver/gpio.h"

Touch* touch = nullptr;

// INT interrupt state. The handler only latches "a sample may be ready"
// and ends the main loop's wait; the I2C read happens on the loop task.
static volatile bool s_touchIrq = false;
static volatile uint32_t s_touchIrqCount = 0;
static volatile bool s_levelArmed = false;

static void IRAM_ATTR touchIsr() {
    // Armed for light-sleep wakeup the interrupt is level-triggered:
    // switch it off after the first hit, the pacer restores the edge
    // interrupt when the wait ends.
    if (s_levelArmed) gpio_intr_disable(gpio_num_t(TOUCH_INT));
    s_touchIrq = true;
    s_touchIrqCount = s_touchIrqCount + 1;
    loop_pacer::wakeFromIsr();
}

void Touch::setLevelArmed(bool armed) { s_levelArmed = armed; }

bool Touch::takeIrq() {
    bool v = s_touchIrq;
    s_touchIrq = false;
    return v;
}

void Touch::noteIrq() { s_touchIrq = true; }

uint32_t Touch::irqCount() const { return s_touchIrqCount; }

void Touch::attachIrq() {
    pinMode(TOUCH_INT, INPUT);
    attachInterrupt(TOUCH_INT, touchIsr, _intIdleLevel ? FALLING : RISING);
}

void Touch::wakePulse() {
    // GT911 wake: the host drives INT high for 2..5 ms, then low, and
    // releases the line once the controller has restarted its scan
    // (kWakeSettleMs later, in service()).
    pinMode(TOUCH_INT, OUTPUT);
    digitalWrite(TOUCH_INT, HIGH);
    delay(3);
    digitalWrite(TOUCH_INT, LOW);
    _wakeAt = millis();
    _state = State::Waking;
}

void Touch::wakeBlocking(bool settle) {
    pinMode(TOUCH_INT, OUTPUT);
    digitalWrite(TOUCH_INT, HIGH);
    delay(3);
    digitalWrite(TOUCH_INT, LOW);
    if (settle) {
        delay(kWakeSettleMs);
        pinMode(TOUCH_INT, INPUT);
    }
}

void Touch::prepareForRestart() {
    // The controller keeps its state across a restart of the ESP32 (its
    // reset line is not on a GPIO). Wake it so firmware that does not
    // know about touch sleep still finds it on the bus after the restart.
    if (_ok && _state == State::Asleep) wakeBlocking(false);
}

bool Touch::sleep() {
    if (!_ok) return false;
    if (_state == State::Asleep) return true;
    if (_state == State::Waking) {
        // A wake is still settling; finish it first so the sleep command
        // reaches a controller that listens.
        uint32_t since = millis() - _wakeAt;
        if (since < kWakeSettleMs) delay(kWakeSettleMs - since);
        service();
        if (_state != State::Awake) return false;
    }
    detachInterrupt(TOUCH_INT);
    // INT must be held low by the host before and during sleep; a floating
    // or high INT wakes the controller again.
    pinMode(TOUCH_INT, OUTPUT);
    digitalWrite(TOUCH_INT, LOW);
    uint8_t cmd = CMD_SLEEP;
    if (!writeReg16(REG_COMMAND, &cmd, 1)) {
        attachIrq();
        return false;
    }
    s_touchIrq = false;
    _state = State::Asleep;
    return true;
}

void Touch::wake() {
    if (!_ok || _state != State::Asleep) return;
    _wakeTries = 1;
    wakePulse();
}

void Touch::service() {
    if (_state != State::Waking) return;
    if (millis() - _wakeAt < kWakeSettleMs) return;
    // Release INT, then check that the controller answers again. A
    // missed pulse is retried; the reset line is not wired to a GPIO on
    // this board, so the pulse is the only way to wake it.
    pinMode(TOUCH_INT, INPUT);
    uint8_t pid[4] = {0};
    if (!readReg16(REG_PRODUCT_ID, pid, 4)) {
        if (_wakeTries < 4) {
            _wakeTries++;
            _wakeRetries++;
            wakePulse();
            return;
        }
        _wakeFailures++;
        Serial.println("Touch: GT911 did not answer after wake");
    }
    clearStatus();
    _state = State::Awake;
    attachIrq();
    // One poll after waking picks up a sample taken before the interrupt
    // was attached.
    s_touchIrq = true;
}

bool Touch::readReg16(uint16_t reg, uint8_t* buf, size_t len) {
    i2c_bus::Guard bus;
    Wire.beginTransmission(_addr);
    Wire.write((uint8_t)(reg >> 8));
    Wire.write((uint8_t)(reg & 0xFF));
    if (Wire.endTransmission(false) != 0) return false;

    size_t got = Wire.requestFrom((uint8_t)_addr, (uint8_t)len);
    if (got != len) return false;
    for (size_t i = 0; i < len; ++i) {
        if (!Wire.available()) return false;
        buf[i] = Wire.read();
    }
    return true;
}

bool Touch::writeReg16(uint16_t reg, const uint8_t* buf, size_t len) {
    i2c_bus::Guard bus;
    Wire.beginTransmission(_addr);
    Wire.write((uint8_t)(reg >> 8));
    Wire.write((uint8_t)(reg & 0xFF));
    for (size_t i = 0; i < len; ++i) Wire.write(buf[i]);
    return Wire.endTransmission(true) == 0;
}

bool Touch::clearStatus() {
    uint8_t zero = 0x00;
    return writeReg16(REG_STATUS, &zero, 1);
}

bool Touch::init() {
    // INT starts as an input: that avoids misreading the boot-time
    // address-select pulse. The edge interrupt is attached at the end of
    // init, once the controller's INT mode is known.
    pinMode(TOUCH_INT, INPUT);

    // The shared Wire bus is brought up by the keyboard initialiser
    // before us; if that never ran the controller won't answer. Probe
    // the high address first (observed on real hardware) and fall
    // back to the low address so a different board revision still
    // works without a code change.
    _addr = 0;
    const uint8_t candidates[] = { TOUCH_I2C_ADDR_H, TOUCH_I2C_ADDR_L };
    // A controller that was asleep when the ESP32 reset (crash, watchdog,
    // flashing while the panel was off) is still asleep now and does not
    // answer on I2C: wake it and probe again before giving up.
    for (int attempt = 0; attempt < 3 && _addr == 0; attempt++) {
        if (attempt > 0) wakeBlocking(true);
        for (uint8_t a : candidates) {
            Wire.beginTransmission(a);
            if (Wire.endTransmission() == 0) { _addr = a; break; }
        }
        if (_addr != 0 && attempt > 0) {
            Serial.println("Touch: GT911 was asleep at boot, woken");
        }
    }
    if (_addr == 0) {
        Serial.println("Touch: GT911 not responding on I2C (tried 0x14 + 0x5D)");
        return false;
    }

    uint8_t pid[4] = {0};
    if (!readReg16(REG_PRODUCT_ID, pid, 4)) {
        Serial.printf("Touch: read product id failed at 0x%02X\n", _addr);
        return false;
    }
    memcpy(_productId, pid, 4);
    _productId[4] = 0;

    uint8_t fw[2] = {0};
    if (readReg16(REG_FW_VERSION, fw, 2)) {
        _fwVersion = (uint16_t)fw[0] | ((uint16_t)fw[1] << 8);
    }

    // How INT signals a sample decides the edge to listen for and the
    // level the line rests at (used as the light-sleep wake level).
    uint8_t sw1 = 0;
    if (readReg16(REG_MODULE_SW1, &sw1, 1)) {
        uint8_t mode = sw1 & 0x03;
        _intIdleLevel = (mode == 1 || mode == 2) ? 1 : 0;
    }

    // Make sure the buffer-ready flag is cleared so the first read()
    // after boot sees a fresh sample rather than a stale one captured
    // during pre-boot self-test.
    clearStatus();

    Serial.printf("Touch GT911 OK -- addr=0x%02X id=\"%s\" fw=0x%04X int_idle=%d\n",
                  _addr, _productId, _fwVersion, _intIdleLevel);
    _ok = true;
    attachIrq();
    return true;
}

bool Touch::available() {
    if (!_ok || _state != State::Awake) return false;
    uint8_t status = 0;
    if (!readReg16(REG_STATUS, &status, 1)) return false;
    return (status & 0x80) != 0;
}

int Touch::read(Point* out) {
    if (!_ok || out == nullptr) return -1;
    if (_state != State::Awake) {
        service();
        if (_state != State::Awake) return -1;
    }

    uint8_t status = 0;
    if (!readReg16(REG_STATUS, &status, 1)) return -1;
    // Bit 7 = "buffer ready". When clear the controller has no fresh
    // sample yet; return -1 so the caller skips the diff pass instead
    // of treating the missing data as "all fingers lifted" and firing
    // a spurious touch/up that would chop a continuous drag into a
    // string of rapid down/up pairs.
    if ((status & 0x80) == 0) return -1;

    int count = status & 0x0F;
    if (count > MAX_POINTS) count = MAX_POINTS;

    // Read all points in a single burst. The GT911 auto-increments the
    // address after the first byte so this is fewer round-trips than
    // 5 separate read() calls and keeps the I2C arbitration window
    // small (the keyboard polls the same bus from another task).
    if (count > 0) {
        uint8_t buf[POINT_STRIDE * MAX_POINTS] = {0};
        if (readReg16(REG_POINT_BASE, buf, POINT_STRIDE * count)) {
            for (int i = 0; i < count; ++i) {
                const uint8_t* p = buf + i * POINT_STRIDE;
                uint16_t raw_x = (uint16_t)p[1] | ((uint16_t)p[2] << 8);
                uint16_t raw_y = (uint16_t)p[3] | ((uint16_t)p[4] << 8);

                // The GT911 reports coordinates in the panel's native
                // portrait frame (240 wide x 320 tall). The display is
                // configured for landscape via LovyanGFX rotation 1
                // (90 deg clockwise), so a touch at the right edge of
                // the visible screen comes back as a high *raw_y*, not
                // a high raw_x. Apply the matching rotation here so
                // every consumer sees screen-space pixels (0..319 X,
                // 0..239 Y). If the display rotation ever becomes
                // user-configurable this will need to read from the
                // Display singleton instead of being hard-coded.
                static constexpr uint16_t PANEL_NATIVE_W = 240;
                uint16_t screen_x = raw_y;
                uint16_t screen_y = (raw_x < PANEL_NATIVE_W)
                    ? (PANEL_NATIVE_W - 1 - raw_x)
                    : 0;

                out[i].id   = p[0];
                out[i].x    = screen_x;
                out[i].y    = screen_y;
                out[i].size = (uint16_t)p[5] | ((uint16_t)p[6] << 8);
            }
        } else {
            count = 0;
        }
    }

    // Critical: clearing the status byte tells the controller it can
    // overwrite the next sample into the same registers. Skip this
    // and we'd see the same coordinates frame after frame even as the
    // user moves their finger.
    clearStatus();
    return count;
}
