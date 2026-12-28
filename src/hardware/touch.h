#pragma once

#include <Arduino.h>
#include <Wire.h>
#include <stdint.h>

// Goodix GT911 capacitive touch driver for the LilyGo T-Deck Plus.
//
// The GT911 lives on the same I2C bus as the keyboard (Wire on SDA=18,
// SCL=8). Its reset line is tied to the board-wide power rail rather
// than a dedicated GPIO, so we can't drive the address-select dance
// from firmware -- the address is fixed at 0x5D on this board.
//
// 16-bit register addressing, big-endian on the wire. Status byte at
// 0x814E carries the data-ready flag (bit 7) and the touch count
// (bits 0..3); after we've read the points we MUST write 0 back to
// 0x814E or the controller never refreshes the buffer.
//
// The driver is poll-based: read() probes the status byte and, if data
// is ready, copies up to 5 points out and clears the buffer flag.
// `available()` is a cheap check (single I2C transaction) so callers
// can skip the per-frame point copy when the panel is idle.
//
// The INT line (TOUCH_INT) tells the caller when a poll is worth making:
// the GT911 pulses it for every new sample, an edge interrupt latches
// that (takeIrq()) and ends the main loop's wait. Callers still poll at a
// slow safety rate, because an unread sample stays latched in the status
// byte and is never lost, only read later.
//
// sleep() puts the controller in its sleep mode (about 3 mA less): it
// stops scanning and does not answer on I2C until wake() pulses INT. The
// host has to drive INT low for the whole sleep, so the line is an output
// then and cannot report touches or wake the processor.

class Touch {
public:
    static constexpr uint8_t MAX_POINTS = 5;

    struct Point {
        uint8_t  id;     // GT911 track id (0..15)
        uint16_t x;      // pixels, 0..319 (raw, no rotation applied)
        uint16_t y;      // pixels, 0..239
        uint16_t size;   // GT911 contact size (signal strength proxy)
    };

    bool init();
    bool ready() const { return _ok; }

    // Returns the number of points currently down (0..MAX_POINTS) and
    // fills `out` with them. Returns -1 when the controller has no
    // fresh sample queued (the buffer-ready flag is clear); callers
    // that need to track lift transitions must skip processing on -1
    // because the GT911 alternates "no new data" frames with real
    // sample frames -- treating -1 the same as "0 fingers down" would
    // generate spurious release events mid-drag. Clears the buffer
    // flag only when a fresh sample was consumed.
    int read(Point* out);

    // True if the GT911 has flagged "buffer ready" since we last read.
    // Cheap (single 3-byte I2C exchange) so it's safe to call once per
    // frame to gate the more expensive read().
    bool available();

    // Put the controller to sleep. Returns false (and leaves it awake)
    // when the command was not acknowledged. No-op when already asleep.
    bool sleep();

    // Start waking the controller: a 3 ms high pulse on INT, after which
    // it needs kWakeSettleMs before it answers. The wake is completed by
    // the first read() / service() after that time; until then read()
    // returns -1. No-op when awake.
    void wake();

    // Finish a pending wake once its settle time has passed. Cheap to
    // call on every loop pass.
    void service();

    // True while sleeping or still waking: nothing can be read.
    bool asleep() const { return _state != State::Awake; }

    // Wake pulse on INT, done before returning. With `settle` it also
    // waits for the controller to come up and hands INT back to it; that
    // form works before init() has found the controller.
    static void wakeBlocking(bool settle);

    // Call before a deliberate restart: leaves the controller awake.
    void prepareForRestart();

    // Number of wakes that needed more than one INT pulse, and wakes
    // after which the controller still did not answer (touch stays off
    // until the next sleep/wake cycle or reboot).
    uint16_t wakeRetries() const  { return _wakeRetries; }
    uint16_t wakeFailures() const { return _wakeFailures; }

    // Level the INT line rests at between samples (0 or 1), from the
    // controller's configuration.
    int intIdleLevel() const { return _intIdleLevel; }

    // True once since the last call if INT signalled a new sample.
    bool takeIrq();
    // Mark a sample as possibly pending (used after a light-sleep GPIO
    // wake, where the edge itself was not seen by the interrupt).
    void noteIrq();
    // Total INT interrupts since boot (diagnostics).
    uint32_t irqCount() const;

    // While armed, the INT interrupt is level-triggered for light-sleep
    // wakeup and its handler switches the interrupt off after the first
    // hit (a level interrupt would otherwise fire continuously). Called
    // by the loop pacer around a sleep wait.
    static void setLevelArmed(bool armed);

    const char* productId() const     { return _productId; }
    uint16_t    firmwareVersion() const { return _fwVersion; }

    static constexpr uint32_t kWakeSettleMs = 50;

private:
    enum class State : uint8_t { Awake, Asleep, Waking };
    State     _state     = State::Awake;
    uint32_t  _wakeAt    = 0;        // millis() of the last wake pulse
    uint8_t   _wakeTries = 0;
    uint16_t  _wakeRetries  = 0;
    uint16_t  _wakeFailures = 0;
    int       _intIdleLevel = 0;
    void wakePulse();
    void attachIrq();

    bool      _ok        = false;
    uint8_t   _addr      = 0;        // resolved I2C address (0x14 or 0x5D)
    char      _productId[5] = {0};   // 4 ASCII chars + null
    uint16_t  _fwVersion = 0;

    bool readReg16(uint16_t reg, uint8_t* buf, size_t len);
    bool writeReg16(uint16_t reg, const uint8_t* buf, size_t len);
    bool clearStatus();
};

// Global instance, initialised in main.cpp after the keyboard has
// brought up the shared Wire bus.
extern Touch* touch;
