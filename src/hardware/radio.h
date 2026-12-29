#pragma once

#include <cstdint>
#include <cstddef>
#include <deque>
#include <RadioLib.h>
#include "radio_monitor.h"
#include "../mesh/airtime_budget.h"
#include "../config.h"
#include "radio_profile.h"

// Radio operation result codes
enum class RadioResult {
    OK = 0,
    ERROR_INIT,
    ERROR_TX,
    ERROR_RX,
    ERROR_TIMEOUT,
    ERROR_CRC,
    ERROR_BUSY,
    ERROR_PARAM,
    ERROR_QUEUE_FULL,
    NO_DATA
};

// Queued packet for transmission
struct QueuedTxPacket {
    uint8_t data[256];
    size_t len;
    bool relay = false;
    // Lower is sent first (upstream Dispatcher priorities): 0 = own packets
    // and DIRECT forwards, FLOOD repeats use their hop count.
    uint8_t priority = 0;
    uint32_t queuedAt;  // When packet was queued (for stats/debugging)
};

// Received packet metadata
struct RxMetadata {
    float rssi;         // Received signal strength (dBm)
    float snr;          // Signal-to-noise ratio (dB)
    uint32_t timestamp; // Receive timestamp (millis)
};

class Radio {
public:
    RadioMonitor monitor;
    Radio();
    ~Radio();

    // Prevent copying
    Radio(const Radio&) = delete;
    Radio& operator=(const Radio&) = delete;

    // Initialization
    bool init();
    bool init(const RadioConfig& config);

    // Configuration
    RadioResult setFrequency(float mhz);
    RadioResult setBandwidth(float khz);
    RadioResult setSpreadingFactor(uint8_t sf);
    RadioResult setCodingRate(uint8_t cr);
    RadioResult setSyncWord(uint8_t sw);
    RadioResult setTxPower(int8_t dbm);
    RadioResult setPreambleLength(uint16_t len);

    // Apply full configuration
    RadioResult configure(const RadioConfig& config);

    // Apply a protocol profile (modulation + sync word). Frequency and
    // txPower are preserved. After this returns the radio is back in RX
    // mode listening with the new params.
    RadioResult setProfile(RadioProfile profile);
    RadioProfile getProfile() const { return _config.profile; }

    // Get current configuration
    const RadioConfig& getConfig() const { return _config; }

    // Transmission (non-blocking async, bypasses queue)
    RadioResult send(const uint8_t* data, size_t len);

    // Queued transmission (non-blocking, respects throttle)
    RadioResult queueSend(const uint8_t* data, size_t len, bool relay = false,
                          uint8_t priority = 0);

    // Duty-cycle limiter (airtime_budget.h, upstream Dispatcher). Every
    // queued transmission waits for budget; duty = 1 / (1 + factor).
    // Default kDefaultAirtimeFactor = 9 (10 %, the ETSI limit of the
    // 869.4-869.65 MHz sub-band MeshCore EU/NL uses). Not persisted here.
    static constexpr float kDefaultAirtimeFactor = 9.0f;
    void setAirtimeFactor(float factor) { budgetStart(); _budget.setFactor(factor); }
    float getAirtimeFactor() { budgetStart(); return _budget.factor(); }
    uint32_t getTxBudgetMs() { budgetStart(); return _budget.remaining(); }
    void cancelRelays();

    // Process the transmit queue and TX completion (call from main loop)
    void processQueue();

    // Check if async TX completed (call after send() returns OK)
    bool checkTxComplete();

    // Queue status
    size_t getQueueSize() const { return _txQueue.size(); }
    size_t getQueueCapacity() const { return TX_QUEUE_MAX_SIZE; }
    bool isQueueFull() const { return _txQueue.size() >= TX_QUEUE_MAX_SIZE; }
    void clearQueue() { _txQueue.clear(); }

    // Throttle settings
    void setThrottleInterval(uint32_t ms) { _throttleIntervalMs = ms; }
    uint32_t getThrottleInterval() const { return _throttleIntervalMs; }

    // Reception
    // Start listening for packets (non-blocking)
    RadioResult startReceive();

    // Check if packet is available
    bool available();

    // Read received packet (returns bytes read, -1 on error)
    int receive(uint8_t* buffer, size_t maxLen);

    // Read received packet with metadata
    int receive(uint8_t* buffer, size_t maxLen, RxMetadata& metadata);

    // Get last packet's RSSI and SNR
    float getLastRSSI() const { return _lastRssi; }
    float getLastSNR() const { return _lastSnr; }

    // Radio state
    bool isTransmitting() const { return _transmitting; }
    bool isReceiving() const { return _receiving; }
    bool isBusy() const;

    // True while the chip reports an incoming packet in progress: a
    // preamble was detected (held for at most one preamble airtime) or a
    // valid header was received (held for at most one max-size payload
    // airtime). Port of upstream MeshCore's CustomSX1262::isReceiving();
    // processQueue() defers a queued TX while this is true.
    bool isReceivingPacket();

    // Estimated airtime in ms of a `len`-byte packet at the current
    // modulation (upstream RadioLibWrapper::getEstAirtimeFor). 0 before init.
    uint32_t getEstAirtimeFor(size_t len);

    // Raise the DIO1 flag by hand when the pin is high. Light sleep
    // (loop_pacer) wakes on the DIO1 level, and the edge that would have
    // fired onInterrupt() can be lost while the CPU sleeps.
    void recheckIrqPin();

    // Optional function called from the DIO1 ISR (after the flags are
    // set), e.g. to wake a task blocked until the next radio event. Must
    // be IRAM-safe (IRAM_ATTR, ISR-safe FreeRTOS calls only).
    static void setIrqHook(void (*hook)()) { _irqHook = hook; }

    // Sleep/wake
    RadioResult sleep();
    RadioResult wake();

    // Carrier wave test (for compliance testing)
    RadioResult transmitCW(bool enable);

    // Get raw module for advanced operations
    SX1262* getModule() { return _radio; }

    // Ring of the last radio events with millis() timestamps, read by the
    // test-only ez.bench.radio_trace(). It answers "was the packet sent,
    // when, and did the peer's frame arrive intact" when a mesh exchange
    // needs a retry; the counters in `monitor` only say how often.
    enum TraceKind : uint8_t {
        TRACE_RX = 1,       // frame read; val = ms from DIO1 to the read
        TRACE_RX_CRC,       // frame dropped, CRC mismatch; val as TRACE_RX
        TRACE_RX_ERR,       // frame dropped, other read error; val = RadioLib code
        TRACE_TX_START,     // val = ms the packet waited in the queue
        TRACE_TX_DONE,      // val = ms from start to TX_DONE
        TRACE_TX_TIMEOUT,   // TX_DONE never came; val = ms waited
        TRACE_TX_DROP,      // queued packet discarded; val = RadioResult
        TRACE_TX_DEFER,     // first listen-before-talk deferral of a run
    };
    struct TraceEvent {
        uint32_t ms;
        uint8_t kind;
        uint8_t len;
        int16_t val;
    };
    static constexpr size_t TRACE_SIZE = 64;
    // Copies up to `max` events, oldest first; returns how many.
    size_t readTrace(TraceEvent* out, size_t max) const;
    void clearTrace() { _traceCount = 0; }

private:
    SX1262* _radio = nullptr;
    RadioConfig _config;

    bool _initialized = false;
    bool _transmitting = false;
    bool _receiving = false;
    // Suppresses the per-setter auto-restart of RX while a multi-step
    // operation (setProfile, configure) walks through the modulation
    // setters. The wrapping op restores it and issues exactly one
    // startReceive at the end so we don't bounce through standby per
    // setter. See Radio::reArmAfterSetter.
    bool _suppressAutoRestart = false;

    // Re-arm RX after a single modulation setter. RadioLib drops the
    // chip to standby internally when applying setFrequency / setBandwidth
    // / etc., and the original implementation didn't restart RX; the
    // _receiving flag stayed truthy but the chip was silent. Boot.lua's
    // set_frequency call landed every device in this state until a
    // subsequent TX (or explicit start_receive) kicked it. See radio.cpp
    // for the full reasoning.
    void reArmAfterSetter();

    uint32_t _noiseAt = 0, _txAirtime = 0;

    // Pre-TX busy check state (see isReceivingPacket / processQueue).
    // Timeouts are recomputed in startReceive() from the current
    // modulation; the initial values are upstream's defaults.
    uint32_t _preambleMillis = 66;
    uint32_t _maxPayloadMillis = 3934;
    uint32_t _activityAt = 0;
    bool _headerSeen = false;
    // millis() when the current run of busy deferrals began, 0 if none.
    uint32_t _busySince = 0;
    // Upstream Dispatcher::getCADFailRetryDelay / getCADFailMaxDuration.
    static constexpr uint32_t BUSY_RETRY_MS = 200;
    static constexpr uint32_t BUSY_MAX_MS = 4000;
    uint32_t _busyRetryAt = 0;
    void updateRxActivityTimeouts();
    float _lastRssi = 0;
    float _lastSnr = 0;

    // Transmit queue and throttling
    static constexpr size_t TX_QUEUE_MAX_SIZE = 16;
    // Minimum ms between transmissions. 200 ms keeps us under ~85%
    // airtime when draining a back-to-back queue at SF8/BW62.5 (~1 s
    // per packet) and stays clear of the receiver's FLOOD rebroadcast
    // window. Lower values starve neighbours and cause our follow-up
    // TX to collide with the receiver's rebroadcast of the previous
    // packet -- see lua/services/direct_messages.lua dm.send.
    static constexpr uint32_t TX_THROTTLE_DEFAULT_MS = 200;
    std::deque<QueuedTxPacket> _txQueue;
    relay::AirtimeBudget _budget;
    bool _budgetStarted = false;
    uint32_t _txStartMs = 0;
    void budgetStart() {
        if (!_budgetStarted) { _budget.begin(millis(), kDefaultAirtimeFactor); _budgetStarted = true; }
    }
    uint32_t _lastTxTime = 0;
    uint32_t _throttleIntervalMs = TX_THROTTLE_DEFAULT_MS;

    TraceEvent _trace[TRACE_SIZE] = {};
    uint32_t _traceCount = 0;   // events recorded since the last clear
    void trace(TraceKind kind, size_t len, int32_t val);
    // millis() when the DIO1 ISR last ran, for the read-latency figures.
    static volatile uint32_t _irqAtMs;

    // DIO1 latch set by the ISR. Meaning depends on _transmitting:
    // TX_DONE while a transmit is in flight, RX/CRC event otherwise.
    static volatile bool _irqFlag;

    // ISR callback
    static void onInterrupt();
    static void (*volatile _irqHook)();

    // Convert RadioLib status to RadioResult
    RadioResult translateStatus(int status);
};
