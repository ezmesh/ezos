#pragma once

// Shared lock for the T-Deck's main I2C bus (Wire: keyboard C3, GT911
// touch, ES7210 mic codec).
//
// Arduino's TwoWire only locks inside each call: requestFrom() fills a
// shared receive buffer and releases the lock before the caller reads it
// with available()/read(). The keyboard matrix is scanned from its own
// task (see Keyboard::scanTask), so every multi-call transaction on Wire
// must hold this lock from the first call to the last read, or a scan
// running in between overwrites the other device's reply.
//
// Recursive, so a helper that takes it may call another that does too.

#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>

namespace i2c_bus {

inline SemaphoreHandle_t handle() {
    static SemaphoreHandle_t s = xSemaphoreCreateRecursiveMutex();
    return s;
}

// RAII guard: holds the bus for the lifetime of the object.
class Guard {
public:
    Guard() { xSemaphoreTakeRecursive(handle(), portMAX_DELAY); }
    ~Guard() { xSemaphoreGiveRecursive(handle()); }
    Guard(const Guard&) = delete;
    Guard& operator=(const Guard&) = delete;
};

}  // namespace i2c_bus
