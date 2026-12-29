#pragma once

// Keyboard prefetch for the paced main loop (issue #308).
//
// loop() calls poll() once per pass, which reads at most one event from
// the keyboard / trackball driver into a small queue, so loop() can tell
// whether there is input without running the Lua main_loop.
// ez.keyboard.read() and read_blocking() return queued events first.
namespace keyboard_bindings {
    void poll();
    bool pending();
}
