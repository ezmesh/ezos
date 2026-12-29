// Input state the simulator front end (SDL events, or scripted keys) hands
// to the keyboard and touch drivers in hal/src.
#pragma once
#include <cstdint>
#include "hardware/keyboard.h"

namespace sim {
// Queue a key event for Keyboard::read(), as the matrix scan would.
void pushKey(const KeyEvent& e);
// Mouse / finger state in screen pixels.
void setTouch(bool down, int x, int y);
}  // namespace sim
