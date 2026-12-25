// Simulator keyboard: the Keyboard class from hardware/keyboard.h fed by
// the simulator front end (sim::pushKey) instead of the I2C matrix and the
// trackball. Events already carry the T-Deck key model (characters with
// alt/shift flags, BACKSPACE as back, arrows for the trackball); the SDL
// mapping lives in host/sim_main.cpp.
//
// Not modelled: the raw matrix (readRawMatrix reports nothing held), key
// remaps (stored and counted, not applied: the PC keyboard has no
// physical positions to remap), the input guard, and the keyboard
// backlight.
#include "hardware/keyboard.h"
#include "sim_input.h"
#include <Arduino.h>
#include <deque>

static std::deque<KeyEvent>& queue() {
    static std::deque<KeyEvent> q;
    return q;
}
static uint32_t g_lastKeyMs = 0;

void sim::pushKey(const KeyEvent& e) {
    if (queue().size() < 64) queue().push_back(e);
    g_lastKeyMs = millis();
}

Keyboard::Keyboard() : _wire(&Wire) {}

bool Keyboard::init() {
    _initialized = true;
    _trackballFound = true;
    return true;
}

bool Keyboard::available() { return !queue().empty() || _injectHead != _injectTail; }

KeyEvent Keyboard::read() {
    if (_injectHead != _injectTail) {
        KeyEvent e = _injectQueue[_injectTail];
        _injectTail = (_injectTail + 1) % INJECT_QUEUE_SIZE;
        return e;
    }
    if (queue().empty()) return KeyEvent::invalid();
    KeyEvent e = queue().front();
    queue().pop_front();
    if (e.special == SpecialKey::UP || e.special == SpecialKey::DOWN ||
        e.special == SpecialKey::LEFT || e.special == SpecialKey::RIGHT) {
        _lastTrackballMs = millis();
    }
    return e;
}

KeyEvent Keyboard::readBlocking(uint32_t) { return read(); }

bool Keyboard::injectEvent(const KeyEvent& event) {
    size_t next = (_injectHead + 1) % INJECT_QUEUE_SIZE;
    if (next == _injectTail) return false;
    _injectQueue[_injectHead] = event;
    _injectHead = next;
    return true;
}

bool Keyboard::hasKeyActivity() const { return !queue().empty() || millis() - g_lastKeyMs < 50; }
bool Keyboard::engageRaw() { _rawEngaged = true; return true; }
void Keyboard::clearKeyMap() { _remapCount = 0; }
bool Keyboard::addKeyRemap(char, KeyRemap::Kind, char) {
    if (_remapCount >= MAX_REMAPS) return false;
    _remapCount++;
    return true;
}
bool Keyboard::readRawMatrix(uint8_t matrix[MATRIX_COLS]) {
    for (int i = 0; i < MATRIX_COLS; i++) matrix[i] = 0;
    return true;
}
bool Keyboard::isKeyPressed(uint8_t, uint8_t) { return false; }
uint64_t Keyboard::getRawMatrixBits() { return 0; }
bool Keyboard::isHeld(char) { return false; }
void Keyboard::setTrackballMode(TrackballMode mode) { _trackballMode = mode; }
void Keyboard::setTrackballEnabled(bool enabled) { _trackballEnabled = enabled; }
void Keyboard::setStickyModifiers(bool enabled) { _stickyMods = enabled; }
void Keyboard::setInputGuard(bool enabled) { _guard = enabled; }
uint8_t Keyboard::getGuardedKeys(char*, uint8_t) const { return 0; }
void Keyboard::resetGuard() {}
void Keyboard::setBacklight(uint8_t level) { _backlightLevel = level; }
