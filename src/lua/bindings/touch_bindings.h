#pragma once

extern "C" {
#include <lua.h>
}

namespace touch_bindings {
    void registerBindings(lua_State* L);

    // Called on every main-loop pass. Reads the GT911 when its INT line
    // signalled a sample, while a contact is tracked, and otherwise every
    // 100 ms; posts touch/down, touch/move, and touch/up events on the
    // global bus and tracks currently-down points so a lift is noticed.
    // No I2C traffic while the controller sleeps (ez.touch.set_sleep).
    void update();
}
