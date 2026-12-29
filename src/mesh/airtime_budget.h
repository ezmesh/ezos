// Transmit airtime budget (duty-cycle limiter), ported from upstream MeshCore
// Dispatcher (a2921870 src/Dispatcher.cpp:22-52 begin/updateTxBudget,
// :86-108 charge after a send, :276-285 checkSend gate; window
// Dispatcher.h:174). Header-only and hardware-free so
// tools/tests/mesh_relay/ can test it on the host; Radio::processQueue()
// drives it with millis() and the measured airtime of each send.
//
// duty cycle = 1 / (1 + factor). The budget holds up to window * duty ms
// of airtime, refills at `duty` ms per elapsed ms and is charged with the
// airtime of every completed transmission. A send waits until the budget
// covers half the airtime of a maximum-size packet. All comparisons are
// millis()-wrap safe.
#pragma once

#include <cstdint>

namespace relay {

class AirtimeBudget {
public:
    static constexpr uint32_t kWindowMs = 3600000;    // upstream getDutyCycleWindowMs
    static constexpr uint32_t kMinReserveMs = 100;    // MIN_TX_BUDGET_RESERVE_MS
    static constexpr uint32_t kMinAirtimeDiv = 2;     // MIN_TX_BUDGET_AIRTIME_DIV

    // Starts with a full budget, as upstream Dispatcher::begin().
    void begin(uint32_t now, float factor) {
        _factor = factor < 0.0f ? 0.0f : factor;
        _budget = maxBudget();
        _lastUpdate = now;
        _nextTx = now;
    }

    // Changing the factor keeps the current budget, clamped to the new max.
    void setFactor(float factor) {
        _factor = factor < 0.0f ? 0.0f : factor;
        if (_budget > maxBudget()) _budget = maxBudget();
    }
    float factor() const { return _factor; }
    float dutyCycle() const { return 1.0f / (1.0f + _factor); }
    uint32_t maxBudget() const { return (uint32_t)((float)kWindowMs * dutyCycle()); }

    // Upstream updateTxBudget: only advances the timestamp when at least
    // 1 ms of budget was added, so slow refills are not lost to rounding.
    void refill(uint32_t now) {
        uint32_t elapsed = now - _lastUpdate;
        uint32_t add = (uint32_t)((float)elapsed * dutyCycle());
        if (add > 0) {
            uint32_t max = maxBudget();
            _budget = (_budget + add > max) ? max : _budget + add;
            _lastUpdate = now;
        }
    }

    // Charge a completed transmission of `airtimeMs`.
    void charge(uint32_t now, uint32_t airtimeMs) {
        refill(now);
        _budget = airtimeMs > _budget ? 0 : _budget - airtimeMs;
        if (_budget < kMinReserveMs) {
            _nextTx = now + (uint32_t)((float)(kMinReserveMs - _budget) / dutyCycle());
        } else {
            _nextTx = now;
        }
    }

    // Upstream checkSend gate. `maxPacketAirtimeMs` is the airtime of a
    // 255-byte packet at the current modulation.
    bool canSend(uint32_t now, uint32_t maxPacketAirtimeMs) {
        refill(now);
        uint32_t need = maxPacketAirtimeMs / kMinAirtimeDiv;
        if (_budget < need) {
            _nextTx = now + (uint32_t)((float)(need - _budget) / dutyCycle());
            return false;
        }
        return (int32_t)(now - _nextTx) >= 0;
    }

    uint32_t remaining() const { return _budget; }
    // ms until canSend() may pass again (0 = now).
    uint32_t waitMs(uint32_t now) const {
        int32_t d = (int32_t)(_nextTx - now);
        return d > 0 ? (uint32_t)d : 0;
    }

private:
    float _factor = 1.0f;
    uint32_t _budget = 0;
    uint32_t _lastUpdate = 0;
    uint32_t _nextTx = 0;
};

}  // namespace relay
