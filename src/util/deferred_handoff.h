#pragma once

// Hand-off of a heap-allocated request between an AsyncTCP handler
// (the producer, which waits) and the Lua main loop (the consumer,
// which fills in the response).
//
// The producer gives up after a timeout, but only while the request is
// still queued: once the main loop has claimed it, the producer keeps
// waiting until it is completed, because the consumer may be reading
// the AsyncWebServerRequest it points at. Whoever finishes last frees
// the object:
//   - completed normally: the producer deletes it after sending;
//   - abandoned while queued: the consumer deletes it when it dequeues.

#include <atomic>
#include <Arduino.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

struct DeferredHandoff {
    enum : int { QUEUED = 0, CLAIMED = 1, ABANDONED = 2, COMPLETED = 3 };
    std::atomic<int> state{QUEUED};

    // Consumer: take the request. False means the producer gave up; the
    // consumer must then delete the object and touch nothing else.
    bool claim() {
        int expected = QUEUED;
        return state.compare_exchange_strong(expected, CLAIMED);
    }

    // Consumer: response fields are written; hand the object back.
    void complete() { state.store(COMPLETED, std::memory_order_release); }

    // Producer: wait for completion. Returns false if it gave up while
    // the request was still queued; ownership then passes to the
    // consumer and the caller must not touch the object again.
    bool waitOrAbandon(uint32_t timeout_ms) {
        uint32_t start = millis();
        for (;;) {
            if (state.load(std::memory_order_acquire) == COMPLETED) return true;
            if (millis() - start >= timeout_ms) {
                int expected = QUEUED;
                if (state.compare_exchange_strong(expected, ABANDONED)) return false;
            }
            vTaskDelay(pdMS_TO_TICKS(10));
        }
    }
};
