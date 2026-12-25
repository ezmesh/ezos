// Host stand-in for ESP-IDF's core dump API. identity.cpp erases the crash
// snapshot on reset; the host test has no flash, so this is a no-op.
#pragma once
typedef int esp_err_t;
inline esp_err_t esp_core_dump_image_erase() { return 0; }
