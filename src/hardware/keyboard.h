#pragma once

#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include <freertos/task.h>

#include <cstdint>
#include <Wire.h>
#include "../config.h"

// Special keys that don't map to printable characters
enum class SpecialKey : uint8_t {
    NONE = 0,
    UP,
    DOWN,
    LEFT,
    RIGHT,
    ENTER,
    ESCAPE,
    TAB,
    BACKSPACE,
    DELETE,
    HOME,
    END,
    SHIFT,
    CTRL,
    ALT,
    FN,
    SPEAKER,    // Speaker/media key
    MIC         // Microphone key
};

// Physical-key remap entry. The key at (col, row) produces `kind`
// instead of its own character. Applied inside the matrix scan, before
// layer/character translation, so a dead Enter/Back/Alt/Shift/Sym can be
// recovered by a surviving key. The modifier kinds latch one-shot.
struct KeyRemap {
    enum Kind : uint8_t { CHAR = 0, ENTER, BACK, SHIFT, ALT, SYM };
    uint8_t col = 0;
    uint8_t row = 0;
    Kind kind = CHAR;
    char ch = 0;  // replacement character when kind == CHAR

    bool isModifier() const { return kind == SHIFT || kind == ALT || kind == SYM; }
    // Bit in Keyboard::getLatchedModifiers(): 1 = shift, 2 = alt, 4 = sym.
    uint8_t modBit() const { return kind == SHIFT ? 1 : kind == ALT ? 2 : kind == SYM ? 4 : 0; }
};

// Trackball input mode
enum class TrackballMode : uint8_t {
    POLLING = 0,           // Poll GPIO pins each read() call (default)
    INTERRUPT_DRIVEN = 1   // Use GPIO interrupts, accumulate in ISRs
};

// Keyboard event structure
struct KeyEvent {
    char character;         // ASCII character, or 0 if special key
    SpecialKey special;     // Special key type, or NONE if regular char
    bool shift;             // Shift modifier held
    bool ctrl;              // Ctrl modifier held
    bool alt;               // Alt modifier held
    bool fn;                // Fn modifier held
    bool valid;             // Whether this is a valid key event
    bool repeat;            // Synthesised by key repeat while a key is held

    KeyEvent() : character(0), special(SpecialKey::NONE),
                 shift(false), ctrl(false), alt(false), fn(false), valid(false),
                 repeat(false) {}

    // Check if this is a printable character
    bool isPrintable() const {
        return valid && character >= 32 && character < 127;
    }

    // Check if this is a special key
    bool isSpecial() const {
        return valid && special != SpecialKey::NONE;
    }

    // Static factory for invalid event
    static KeyEvent invalid() {
        return KeyEvent();
    }

    // Static factory for character event
    static KeyEvent fromChar(char c, bool shft = false, bool ctl = false, bool al = false, bool function = false) {
        KeyEvent e;
        e.character = c;
        e.special = SpecialKey::NONE;
        e.shift = shft;
        e.ctrl = ctl;
        e.alt = al;
        e.fn = function;
        e.valid = true;
        return e;
    }

    // Static factory for special key event
    static KeyEvent fromSpecial(SpecialKey key, bool shft = false, bool ctl = false, bool al = false, bool function = false) {
        KeyEvent e;
        e.character = 0;
        e.special = key;
        e.shift = shft;
        e.ctrl = ctl;
        e.alt = al;
        e.fn = function;
        e.valid = true;
        return e;
    }
};

class Keyboard {
public:
    Keyboard();
    ~Keyboard() = default;

    // Prevent copying
    Keyboard(const Keyboard&) = delete;
    Keyboard& operator=(const Keyboard&) = delete;

    // Initialization
    bool init();

    // Check if a key is available (non-blocking)
    bool available();

    // Read key event (non-blocking, returns invalid event if no key)
    KeyEvent read();

    // Blocking read with timeout (returns invalid if timeout)
    KeyEvent readBlocking(uint32_t timeoutMs = 0);  // 0 = wait forever

    // Inject a synthetic key event (for remote control)
    // Returns false when the inject queue is full and the event was dropped.
    bool injectEvent(const KeyEvent& event);

    // Check if keyboard interrupt pin indicates key activity (for wake detection)
    // Returns true if a key press is detected via hardware interrupt pin
    bool hasKeyActivity() const;

    // Check modifier states
    bool isShiftHeld() const { return _shiftHeld; }
    bool isCtrlHeld() const { return _ctrlHeld; }
    bool isAltHeld() const { return _altHeld; }
    bool isFnHeld() const { return _fnHeld; }

    // Switch the keyboard controller into raw-matrix mode. The keyboard is
    // only supported in raw mode: key events are derived on the host from
    // the matrix. Returns false if the controller NAKs the command (the
    // C3 sometimes does within ~200 ms of cold boot, so callers retry).
    bool engageRaw();
    bool isRawEngaged() const { return _rawEngaged; }

    // Physical-key remapping (accessibility fallback for dead keys).
    // `src` is any character printed on the surviving key (either layer,
    // case-insensitive). Returns false if the key does not exist, is a
    // modifier, or the table is full.
    static constexpr uint8_t MAX_REMAPS = 32;
    void clearKeyMap();
    bool addKeyRemap(char src, KeyRemap::Kind kind, char dstChar);

    // T-Deck keyboard is 5 columns × 7 rows
    // Space is at [0][5], Mic is at [0][6]
    static constexpr uint8_t MATRIX_COLS = 5;
    static constexpr uint8_t MATRIX_ROWS = 7;

    // Read raw matrix state (7 bytes, one per column, bits = rows)
    // Returns true if successful, fills matrix array
    bool readRawMatrix(uint8_t matrix[MATRIX_COLS]);

    // Check if a specific key is pressed in raw mode (col 0-6, row 0-6)
    bool isKeyPressed(uint8_t col, uint8_t row);

    // Get the full matrix as a 64-bit value for easy Lua access
    // Bits 0-6 = col 0, bits 7-13 = col 1, etc. (7 bits per column)
    uint64_t getRawMatrixBits();

    // Transparent hold-detection for character keys.
    // The T-Deck keyboard firmware doesn't emit release events for character
    // keys, so hold state can't be inferred from the normal event stream.
    // isHeld() bridges the gap: on the first press of each character, we
    // briefly switch to raw matrix mode to discover its (col,row) position.
    // Subsequent isHeld() calls check the cached matrix state directly.
    // Returns false for unknown characters (never pressed yet in this session).
    bool isHeld(char c);

    // Trackball state
    bool hasTrackball() const { return _trackballFound; }

    // Trackball sensitivity (1-10, lower = more sensitive)
    int8_t getTrackballSensitivity() const { return _trackballThreshold; }
    void setTrackballSensitivity(int8_t threshold) {
        if (threshold < 1) threshold = 1;
        if (threshold > 10) threshold = 10;
        _trackballThreshold = threshold;
    }

    // Trackball input mode (polling vs interrupt)
    TrackballMode getTrackballMode() const { return _trackballMode; }
    void setTrackballMode(TrackballMode mode);
    // Polling mode only (no-ops in interrupt mode): stop the 1 ms
    // direction-pin sampler for the length of a light-sleep wait and start
    // it again afterwards. A timer that fires every millisecond leaves the
    // chip no time to sleep; during the wait the direction pins are armed
    // as GPIO wake sources instead (loop_pacer sleepWait), so the first
    // step still ends the wait and is counted on resume.
    void pauseTrackballPoll();
    void resumeTrackballPoll();

    // millis() of the last directional/click event produced by the
    // trackball. 0 if none yet. Used by the touch bridge to gate a
    // brief bottom-strip deadzone, since the trackball ball sits right
    // below the touchscreen and a finger sliding off the ball lands
    // back on the panel.
    uint32_t getLastTrackballMs() const { return _lastTrackballMs; }

    // Hardware-defect fallback: when disabled, the trackball's movement
    // and click produce no key events and no wake activity. Keyboard
    // matrix scanning and remote-injected keys are unaffected. Disabling
    // also drops any movement accumulated so far.
    bool getTrackballEnabled() const { return _trackballEnabled; }
    void setTrackballEnabled(bool enabled);

    // Sticky (one-shot) modifiers. When enabled, tapping Shift, Alt or
    // Sym on its own latches that modifier for the next key press, so
    // chords can be typed one key at a time. Tapping the same modifier
    // again before another key clears the latch. Holding a modifier
    // while pressing a key still works as a normal chord.
    bool getStickyModifiers() const { return _stickyMods; }
    void setStickyModifiers(bool enabled);
    // Bitmask of currently latched modifiers: 1 = shift, 2 = alt, 4 = sym.
    uint8_t getLatchedModifiers() const { return _latched; }

    // Input guard (opt-in fault filter). A key that registers more than
    // GUARD_MAX_EDGES presses within GUARD_WINDOW_MS (contact chatter /
    // ghost key) is ignored for GUARD_QUARANTINE_MS; a key held longer
    // than GUARD_STUCK_MS stops auto-repeating. Quarantine lapses on its
    // own and can be cleared with resetGuard(). Only matrix keys are
    // guarded: the trackball has its own enable switch, and the last
    // usable input is never disabled silently.
    static constexpr uint32_t GUARD_WINDOW_MS = 1000;
    static constexpr uint8_t  GUARD_MAX_EDGES = 8;
    static constexpr uint32_t GUARD_QUARANTINE_MS = 30000;
    static constexpr uint32_t GUARD_STUCK_MS = 10000;
    void setInputGuard(bool enabled);
    bool getInputGuard() const { return _guard; }
    // Total number of times the guard tripped since boot / reset.
    uint16_t getGuardTrips() const { return _guardTrips; }
    // Fill `out` with the printable base-layer char (or '?') of each
    // currently quarantined or stuck key; returns the count (max `cap`).
    uint8_t getGuardedKeys(char* out, uint8_t cap) const;
    void resetGuard();

    // Key repeat settings
    bool getKeyRepeatEnabled() const { return _keyRepeatEnabled; }
    void setKeyRepeatEnabled(bool enabled) { _keyRepeatEnabled = enabled; }

    uint16_t getKeyRepeatDelay() const { return _keyRepeatDelay; }
    void setKeyRepeatDelay(uint16_t delayMs) { _keyRepeatDelay = delayMs; }

    uint16_t getKeyRepeatRate() const { return _keyRepeatRate; }
    void setKeyRepeatRate(uint16_t rateMs) { _keyRepeatRate = rateMs; }

    // Keyboard backlight control (0-255, 0 = off)
    uint8_t getBacklight() const { return _backlightLevel; }
    void setBacklight(uint8_t level);

private:
    TwoWire* _wire;
    bool _initialized = false;
    bool _trackballFound = false;
    uint8_t _trackballAddr = 0;

    bool _rawEngaged = false;

    struct GuardCell {
        uint32_t winStart = 0;
        uint32_t quarantineUntil = 0;
        uint32_t downSince = 0;
        uint8_t edges = 0;
        bool stuck = false;
    };
    bool _guard = false;
    uint16_t _guardTrips = 0;
    GuardCell _guardCells[MATRIX_COLS][MATRIX_ROWS];

    KeyRemap _remap[MAX_REMAPS];
    uint8_t _remapCount = 0;
    static bool findPosition(char c, uint8_t& col, uint8_t& row);
    bool guardRejectsEdge(uint8_t col, uint8_t row);
    const KeyRemap* findRemap(uint8_t col, uint8_t row) const;

    // Cached raw matrix state (updated on each read in raw mode)
    uint8_t _rawMatrix[MATRIX_COLS] = {0};

    // Event injection queue for remote control
    static constexpr size_t INJECT_QUEUE_SIZE = 16;
    KeyEvent _injectQueue[INJECT_QUEUE_SIZE];
    volatile size_t _injectHead = 0;
    volatile size_t _injectTail = 0;

    // Modifier key states
    bool _shiftHeld = false;
    bool _ctrlHeld = false;
    bool _altHeld = false;
    bool _fnHeld = false;

    // Backlight state
    uint8_t _backlightLevel = 0;

    // Trackball accumulator for generating key events
    int8_t _trackballX = 0;
    int8_t _trackballY = 0;
    int8_t _trackballThreshold = 2;  // Movement threshold (1-10, lower = more sensitive)

    // Trackball mode
    TrackballMode _trackballMode = TrackballMode::POLLING;

    // millis() timestamp of the most recent trackball-originated event
    // (UP/DOWN/LEFT/RIGHT or click ENTER). Exposed via
    // getLastTrackballMs() for the touch bridge's bottom-strip
    // deadzone.
    uint32_t _lastTrackballMs = 0;

    bool _trackballEnabled = true;

    // Sticky modifier state. _latched uses the bit layout documented on
    // getLatchedModifiers(); _prevMods holds the same bits for the
    // physically-held modifiers in the previous scan, for edge detection.
    bool _stickyMods = false;
    uint8_t _latched = 0;
    uint8_t _prevMods = 0;

    // Key repeat settings — retained as configuration surface but no
    // longer functional. With always-on raw matrix scanning the host
    // already sees every physical press, so software-generated repeats
    // aren't necessary. Settings UI still reads/writes these values.
    bool _keyRepeatEnabled = false;
    uint16_t _keyRepeatDelay = 400;
    uint16_t _keyRepeatRate = 50;

    // Previous matrix snapshot for edge detection in the main read()
    // path. Updated each scan; rising edges (new & ~prev) become
    // press events.
    uint8_t _prevMatrix[MATRIX_COLS] = {0};

    // Layer state (tracked locally from matrix bits).
    bool _symHeld = false;

    // Repeat tracking for the most-recently-pressed non-modifier key.
    // On each scan we check whether the tracked bit is still set; while
    // it is, the usual delay/rate timers fire synthetic press events
    // (the rising edge itself still emits the initial one). If a
    // different key is pressed, tracking moves to the new one.
    int8_t _heldCol = -1;
    int8_t _heldRow = -1;
    uint32_t _heldPressTime = 0;
    uint32_t _heldLastRepeat = 0;
    bool _heldRepeating = false;

    // FIFO of press events produced by a single matrix scan. One scan
    // can produce multiple presses (e.g. chord of Backspace + 'a'), but
    // read() returns one event per call; the rest wait here.
    // Sized for a burst of taps that arrive while the loop task is busy
    // with a long frame; the scan task fills it, read() drains it.
    static constexpr size_t MATRIX_EVENT_QUEUE = 32;
    KeyEvent _eventQueue[MATRIX_EVENT_QUEUE];
    uint8_t _eventHead = 0;
    uint8_t _eventTail = 0;

    // Read and process trackball.
    KeyEvent readTrackball();

    // Background matrix scanning. A press shorter than one loop() pass
    // (a long frame can take 50+ ms) used to be missed entirely, and two
    // quick taps of the same key merged into one, because the matrix was
    // only sampled once per pass. The scan task samples it every
    // kScanPeriodMs instead (longer inside a light-sleep window, see
    // scanTaskEntry) and queues the edges for read().
    // _stateMtx guards the scan state (_prevMatrix, modifiers, latch,
    // guard cells, remaps, repeat tracking) and _eventQueue between the
    // scan task and the loop task.
    static constexpr uint32_t kScanPeriodMs = 10;
    static constexpr uint32_t kScanPeriodIdleMs = 50;
    SemaphoreHandle_t _stateMtx = nullptr;
    TaskHandle_t _scanTask = nullptr;
    void startScanTask();
    // Samples the trackball click pin; true when a click was just queued.
    bool sampleClick();
    static void scanTaskEntry(void* arg);

    // Scan the matrix, update modifier state, and queue rising-edge
    // events into _eventQueue. Called from read() whenever the queue
    // is empty.
    void scanMatrix();

    bool pushEvent(const KeyEvent& e);
    bool popEvent(KeyEvent& out);
};
