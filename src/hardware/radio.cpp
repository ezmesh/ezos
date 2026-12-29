#include "radio.h"
#include <Arduino.h>
#include <SPI.h>
#include <math.h>
#include <cstring>

// Static member initialization
volatile bool Radio::_irqFlag = false;
volatile uint32_t Radio::_irqAtMs = 0;
void (*volatile Radio::_irqHook)() = nullptr;

// Interrupt service routine for radio events (RX complete or TX complete)
// RadioLib 8 takes frequencies and bandwidths as integer Hz. Rounding in
// double keeps e.g. 869.618 MHz at 869618000 Hz and 62.5 kHz at exactly
// 62500 Hz; SX126x::setBandwidth() only accepts the exact datasheet values.
static uint32_t mhzToHz(float mhz) { return (uint32_t)lround((double)mhz * 1e6); }
static uint32_t khzToHz(float khz) { return (uint32_t)lround((double)khz * 1e3); }

#ifdef LORA_TCXO_VOLTAGE
// Maps the board's TCXO voltage (float volts in config.h) to RadioLib's enum.
static RadioLibTCXOVoltage_t tcxoVoltageFromFloat(float v) {
    if (v <= 0.0f) return VoltageNone;
    if (v < 1.65f) return Voltage1V6;
    if (v < 1.75f) return Voltage1V7;
    if (v < 2.0f)  return Voltage1V8;
    if (v < 2.3f)  return Voltage2V2;
    if (v < 2.55f) return Voltage2V4;
    if (v < 2.85f) return Voltage2V7;
    if (v < 3.15f) return Voltage3V0;
    return Voltage3V3;
}
#endif

void IRAM_ATTR Radio::onInterrupt() {
    // DIO1 carries TX_DONE while a transmit is in flight and RX_DONE /
    // CRC_ERR otherwise. The ISR cannot read the IRQ status (that is an
    // SPI transaction on the bus shared with the display and SD card), so
    // it only latches one flag; the loop task tells the two apart with
    // _transmitting: checkTxComplete() consumes the flag while TX is in
    // flight and available()/receive() ignore it until TX is finished.
    _irqFlag = true;
    _irqAtMs = millis();
    if (_irqHook) _irqHook();
}

void Radio::trace(TraceKind kind, size_t len, int32_t val) {
    TraceEvent& e = _trace[_traceCount % TRACE_SIZE];
    e.ms = millis();
    e.kind = kind;
    e.len = uint8_t(len > 255 ? 255 : len);
    e.val = int16_t(val > INT16_MAX ? INT16_MAX : (val < INT16_MIN ? INT16_MIN : val));
    _traceCount++;
}

size_t Radio::readTrace(TraceEvent* out, size_t max) const {
    size_t have = _traceCount < TRACE_SIZE ? _traceCount : TRACE_SIZE;
    size_t n = have < max ? have : max;
    // Oldest of the n newest events.
    uint32_t first = _traceCount - n;
    for (size_t i = 0; i < n; ++i) out[i] = _trace[(first + i) % TRACE_SIZE];
    return n;
}

Radio::Radio() {
}

void Radio::recheckIrqPin() {
    if (_initialized && digitalRead(LORA_IRQ) == HIGH && !_irqFlag) onInterrupt();
}

Radio::~Radio() {
    if (_radio) {
        delete _radio;
        _radio = nullptr;
    }
}

bool Radio::init() {
    return init(RadioConfig{});  // Use defaults
}

bool Radio::init(const RadioConfig& config) {
    if (_initialized) {
        return true;
    }

    _config = config;

    // Create SX1262 module instance
    // RadioLib uses its own module abstraction
    Module* mod = new Module(LORA_CS, LORA_IRQ, LORA_RST, LORA_BUSY);
    _radio = new SX1262(mod);

    Serial.println("Initializing SX1262 radio...");

    // RadioLib 7+ moved the TCXO voltage and regulator choice out of
    // begin() into member fields that modSetup() reads. The T-Deck relies
    // on RadioLib's 1.6 V default; the Heltec V3 defines LORA_TCXO_VOLTAGE
    // (1.8 V). DC-DC is selected here and again explicitly below.
#ifdef LORA_TCXO_VOLTAGE
    _radio->tcxoVoltage = tcxoVoltageFromFloat(LORA_TCXO_VOLTAGE);
#else
    _radio->tcxoVoltage = Voltage1V6;
#endif
    _radio->useRegulatorLDO = false;

    // RadioLib 8 takes integer Hz in a ConfigLoRa_t instead of float
    // MHz/kHz positional arguments.
    ConfigLoRa_t loraCfg;
    loraCfg.frequency = mhzToHz(_config.frequency);
    loraCfg.bandwidth = khzToHz(_config.bandwidth);
    loraCfg.spreadingFactor = _config.spreadingFactor;
    loraCfg.codingRate = _config.codingRate;
    loraCfg.syncWord = _config.syncWord;
    loraCfg.power = _config.txPower;
    loraCfg.preambleLength = _config.preambleLength;
    int state = _radio->begin(loraCfg);

    // begin() applies TX power through the "optimized" PA table added in
    // RadioLib 7, which uses different paDutyCycle/hpMax values than 6.x.
    // Re-apply with the fixed 6.x PA settings so output power is unchanged.
    if (state == RADIOLIB_ERR_NONE) {
        state = _radio->setOutputPower(_config.txPower, false);
    }

    if (state != RADIOLIB_ERR_NONE) {
        Serial.printf("Radio init failed with code: %d\n", state);
        return false;
    }

    // RadioLib 8 falls back to the crystal when TCXO setup fails and
    // clears tcxoVoltage, so begin() succeeds. Both boards have a TCXO;
    // running without it drifts off frequency, so treat it as an init
    // failure (shows !RF) instead of a silently deaf radio.
    if (_radio->tcxoVoltage == VoltageNone) {
        Serial.println("Radio init failed: TCXO did not start");
        return false;
    }

    // Configure additional settings
    // Enable CRC for packet integrity
    state = _radio->setCRC(true);
    if (state != RADIOLIB_ERR_NONE) {
        Serial.printf("Failed to enable CRC: %d\n", state);
    }

    // Set DIO2 as RF switch control (common on many modules)
    state = _radio->setDio2AsRfSwitch(true);
    if (state != RADIOLIB_ERR_NONE) {
        Serial.printf("Failed to set DIO2 as RF switch: %d\n", state);
    }

    // Match upstream MeshCore's lilygo_tdeck and heltec_v3 variants
    // (SX126X_CURRENT_LIMIT=140, SX126X_RX_BOOSTED_GAIN=1 applied in
    // CustomSX1262::std_init): 140 mA OCP so the PA isn't clipped at
    // 22 dBm, and boosted LNA gain for ~3 dB better RX sensitivity at
    // ~2 mA extra RX current.
    state = _radio->setCurrentLimit(140);
    if (state != RADIOLIB_ERR_NONE) {
        Serial.printf("Failed to set current limit: %d\n", state);
    }
    state = _radio->setRxBoostedGainMode(true);
    if (state != RADIOLIB_ERR_NONE) {
        Serial.printf("Failed to set RX boosted gain: %d\n", state);
    }

    // Set regulator mode to DC-DC for better efficiency
    state = _radio->setRegulatorDCDC();
    if (state != RADIOLIB_ERR_NONE) {
        Serial.printf("Failed to set DC-DC regulator: %d\n", state);
        // Not fatal, LDO mode will work
    }

    // Set up interrupt
    _radio->setDio1Action(onInterrupt);

    Serial.println("Radio initialized successfully");
    Serial.printf("  Frequency: %.2f MHz\n", _config.frequency);
    Serial.printf("  Bandwidth: %.1f kHz\n", _config.bandwidth);
    Serial.printf("  SF: %d, CR: 4/%d\n", _config.spreadingFactor, _config.codingRate);
    Serial.printf("  TX Power: %d dBm\n", _config.txPower);

    _initialized = true;

    // Start listening for incoming packets (must be after _initialized = true)
    startReceive();

    return true;
}

RadioResult Radio::translateStatus(int status) {
    switch (status) {
        case RADIOLIB_ERR_NONE:
            return RadioResult::OK;
        case RADIOLIB_ERR_PACKET_TOO_LONG:
        case RADIOLIB_ERR_INVALID_BANDWIDTH:
        case RADIOLIB_ERR_INVALID_SPREADING_FACTOR:
        case RADIOLIB_ERR_INVALID_CODING_RATE:
        case RADIOLIB_ERR_INVALID_FREQUENCY:
            return RadioResult::ERROR_PARAM;
        case RADIOLIB_ERR_TX_TIMEOUT:
        case RADIOLIB_ERR_RX_TIMEOUT:
            return RadioResult::ERROR_TIMEOUT;
        case RADIOLIB_ERR_CRC_MISMATCH:
            return RadioResult::ERROR_CRC;
        default:
            return RadioResult::ERROR_TX;
    }
}

// RadioLib's modulation setters (setFrequency, setBandwidth, ...) drop the
// SX1262 to standby while applying the new value, so a chip that was in RX
// before the call comes back in standby silently. The flag side stays
// truthy because we only flip _receiving on explicit sleep/send -- so
// is_receiving() lies and packets vanish until something (a TX completion,
// a manual start_receive) re-arms the chip. Any setter the user can hit
// outside of setProfile must restart RX itself; setProfile already does
// it after the full sequence and uses _suppressAutoRestart to skip the
// per-setter restarts in between.
//
// We keep auto-restart unconditional rather than gated on _receiving:
// the only times we're not in RX are during a TX (where the in-flight
// startTransmit already owns the chip) or while sleep() has parked us,
// and applying a modulation setter to a sleeping chip is itself a
// configuration bug we'd rather make obvious than paper over.
void Radio::reArmAfterSetter() {
    if (_suppressAutoRestart) return;
    if (_transmitting) return;     // an in-flight TX owns the chip
    if (!_receiving) return;       // sleep() / explicit standby
    startReceive();
}

RadioResult Radio::setFrequency(float mhz) {
    if (!_initialized) return RadioResult::ERROR_INIT;

    // Range-check in float: mhzToHz() rounds into a 32-bit long, so an
    // out-of-range or NaN value would wrap before RadioLib could reject it.
    if (!(mhz >= 150.0f && mhz <= 960.0f)) return RadioResult::ERROR_PARAM;
    int state = _radio->setFrequency(mhzToHz(mhz));
    if (state == RADIOLIB_ERR_NONE) {
        _config.frequency = mhz;
    }
    reArmAfterSetter();
    return translateStatus(state);
}

RadioResult Radio::setBandwidth(float khz) {
    if (!_initialized) return RadioResult::ERROR_INIT;

    if (!(khz > 0.0f && khz <= 500.0f)) return RadioResult::ERROR_PARAM;
    int state = _radio->setBandwidth(khzToHz(khz));
    if (state == RADIOLIB_ERR_NONE) {
        _config.bandwidth = khz;
    }
    reArmAfterSetter();
    return translateStatus(state);
}

RadioResult Radio::setSpreadingFactor(uint8_t sf) {
    if (!_initialized) return RadioResult::ERROR_INIT;

    int state = _radio->setSpreadingFactor(sf);
    if (state == RADIOLIB_ERR_NONE) {
        _config.spreadingFactor = sf;
        // Upstream re-derives the preamble whenever SF changes
        // (CustomSX1262Wrapper::setParams -> updatePreamble). Meshtastic
        // keeps its fixed 16.
        if (_config.profile == RadioProfile::MESHCORE) {
            uint16_t pre = meshcorePreambleForSF(sf);
            if (_radio->setPreambleLength(pre) == RADIOLIB_ERR_NONE) {
                _config.preambleLength = pre;
            }
        }
    }
    reArmAfterSetter();
    return translateStatus(state);
}

RadioResult Radio::setCodingRate(uint8_t cr) {
    if (!_initialized) return RadioResult::ERROR_INIT;

    // RadioLib 8 also accepts 4 (no FEC), which no MeshCore or Meshtastic
    // peer uses; keep the 6.x contract of 5..8.
    if (cr < 5 || cr > 8) return RadioResult::ERROR_PARAM;
    int state = _radio->setCodingRate(cr);
    if (state == RADIOLIB_ERR_NONE) {
        _config.codingRate = cr;
    }
    reArmAfterSetter();
    return translateStatus(state);
}

RadioResult Radio::setSyncWord(uint8_t sw) {
    if (!_initialized) return RadioResult::ERROR_INIT;

    int state = _radio->setSyncWord(sw);
    if (state == RADIOLIB_ERR_NONE) {
        _config.syncWord = sw;
    }
    reArmAfterSetter();
    return translateStatus(state);
}

RadioResult Radio::setTxPower(int8_t dbm) {
    if (!_initialized) return RadioResult::ERROR_INIT;

    int state = _radio->setOutputPower(dbm, false);
    if (state == RADIOLIB_ERR_NONE) {
        _config.txPower = dbm;
    }
    reArmAfterSetter();
    return translateStatus(state);
}

RadioResult Radio::setPreambleLength(uint16_t len) {
    if (!_initialized) return RadioResult::ERROR_INIT;

    int state = _radio->setPreambleLength(len);
    if (state == RADIOLIB_ERR_NONE) {
        _config.preambleLength = len;
    }
    reArmAfterSetter();
    return translateStatus(state);
}

RadioResult Radio::setProfile(RadioProfile profile) {
    if (!_initialized) return RadioResult::ERROR_INIT;
    if (_config.profile == profile) return RadioResult::OK;

    RadioConfig cfg = _config;
    applyRadioProfile(cfg, profile);

    // Apply modulation params one at a time. Each setter writes its
    // value into _config and the hardware on success, so a mid-sequence
    // failure leaves both in a mixed state. Roll back by re-issuing the
    // hardware writes with the snapshot values; restoring _config alone
    // would leave the chip with new fields stuck in registers that
    // _config no longer reflects. Rollback writes are best-effort --
    // we still return the original failure code to the caller.
    //
    // _suppressAutoRestart muzzles the per-setter RX re-arm helper for
    // the duration of this sequence; we want exactly one startReceive
    // call at the bottom (or in fail()), not one between every setter.
    _suppressAutoRestart = true;
    RadioConfig rollback = _config;
    auto fail = [&](RadioResult r) {
        setBandwidth(rollback.bandwidth);
        setSpreadingFactor(rollback.spreadingFactor);
        setCodingRate(rollback.codingRate);
        setSyncWord(rollback.syncWord);
        setPreambleLength(rollback.preambleLength);
        _config = rollback;
        _suppressAutoRestart = false;
        startReceive();
        return r;
    };

    RadioResult r;
    r = setBandwidth(cfg.bandwidth);             if (r != RadioResult::OK) return fail(r);
    r = setSpreadingFactor(cfg.spreadingFactor); if (r != RadioResult::OK) return fail(r);
    r = setCodingRate(cfg.codingRate);           if (r != RadioResult::OK) return fail(r);
    r = setSyncWord(cfg.syncWord);               if (r != RadioResult::OK) return fail(r);
    r = setPreambleLength(cfg.preambleLength);   if (r != RadioResult::OK) return fail(r);

    _config.profile = profile;
    _suppressAutoRestart = false;

    // Frames still queued were built for the previous protocol; sent now
    // they would go out with the wrong modulation and sync word.
    _txQueue.clear();

    // Re-arm RX with the new params; callers expect the radio to keep
    // listening across a profile switch.
    startReceive();

    Serial.printf("[Radio] Profile -> %s (SF%d BW%.1f CR4/%d sync 0x%02X)\n",
                  radioProfileName(profile), cfg.spreadingFactor,
                  cfg.bandwidth, cfg.codingRate, cfg.syncWord);
    return RadioResult::OK;
}

RadioResult Radio::configure(const RadioConfig& config) {
    RadioResult result;

    // Same dance as setProfile: muzzle the per-setter RX re-arm so we
    // don't bounce in and out of receive mode seven times before the
    // last setter, then do one explicit startReceive at the bottom.
    _suppressAutoRestart = true;
    auto finish = [&](RadioResult r) {
        _suppressAutoRestart = false;
        if (_receiving && !_transmitting) startReceive();
        return r;
    };

    result = setFrequency(config.frequency);
    if (result != RadioResult::OK) return finish(result);

    result = setBandwidth(config.bandwidth);
    if (result != RadioResult::OK) return finish(result);

    result = setSpreadingFactor(config.spreadingFactor);
    if (result != RadioResult::OK) return finish(result);

    result = setCodingRate(config.codingRate);
    if (result != RadioResult::OK) return finish(result);

    result = setSyncWord(config.syncWord);
    if (result != RadioResult::OK) return finish(result);

    result = setTxPower(config.txPower);
    if (result != RadioResult::OK) return finish(result);

    result = setPreambleLength(config.preambleLength);
    if (result != RadioResult::OK) return finish(result);

    _config = config;
    return finish(RadioResult::OK);
}

RadioResult Radio::send(const uint8_t* data, size_t len) {
    if (!_initialized) return RadioResult::ERROR_INIT;
    if (len == 0 || len > 255) return RadioResult::ERROR_PARAM;
    if (_transmitting) return RadioResult::ERROR_BUSY;
    // A latched DIO1 here is an unread RX_DONE. Starting TX would reuse
    // the flag for TX_DONE and drop that frame, so let receive() run first.
    if (_irqFlag) return RadioResult::ERROR_BUSY;

    _transmitting = true;
    _receiving = false;
    // Non-blocking startTransmit; the ISR latches _irqFlag on TX_DONE
    int state = _radio->startTransmit(const_cast<uint8_t*>(data), len);

    if (state != RADIOLIB_ERR_NONE) {
        _transmitting = false;
        Serial.printf("TX start failed with code: %d\n", state);
        return translateStatus(state);
    }

    _txAirtime = _radio->getTimeOnAir(len);
    _txStartMs = millis();
    return RadioResult::OK;
}

bool Radio::checkTxComplete() {
    if (!_transmitting) return true;  // Not transmitting

    if (_irqFlag) {
        // TX completed via interrupt
        _irqFlag = false;
        _radio->finishTransmit();
        _transmitting = false;
        _lastTxTime = millis();
        monitor.packet(_lastTxTime, _txAirtime, true);
        trace(TRACE_TX_DONE, 0, int32_t(_lastTxTime - _txStartMs));
        // Charge the measured airtime, as upstream Dispatcher::loop().
        budgetStart();
        _budget.charge(_lastTxTime, _lastTxTime - _txStartMs);
        return true;
    }

    // TX watchdog. _transmitting only clears on the TX_DONE interrupt;
    // if that edge is lost the radio would stay "transmitting" forever,
    // with the queue stalled and RX off. Give up after twice the
    // expected airtime plus a margin (upstream Dispatcher does the
    // same), put the chip back in standby and let the caller restart RX.
    uint32_t limitMs = (_txAirtime / 1000) * 2 + 1000;
    if (millis() - _txStartMs > limitMs) {
        Serial.printf("[Radio] TX timeout after %u ms, resetting\n",
                      (unsigned)(millis() - _txStartMs));
        _radio->finishTransmit();
        _transmitting = false;
        _lastTxTime = millis();
        monitor.tx_timeouts++;
        trace(TRACE_TX_TIMEOUT, 0, int32_t(_lastTxTime - _txStartMs));
        budgetStart();
        _budget.charge(_lastTxTime, _txAirtime / 1000);
        return true;
    }

    return false;  // Still transmitting
}

void Radio::cancelRelays() {
    for (auto it = _txQueue.begin(); it != _txQueue.end();) {
        if (it->relay) it = _txQueue.erase(it); else ++it;
    }
}

RadioResult Radio::queueSend(const uint8_t* data, size_t len, bool relay, uint8_t priority) {
    if (!_initialized) return RadioResult::ERROR_INIT;
    if (len == 0 || len > 255) return RadioResult::ERROR_PARAM;

    if (_txQueue.size() >= TX_QUEUE_MAX_SIZE) {
        Serial.println("[Radio] TX queue full, dropping packet");
        return RadioResult::ERROR_QUEUE_FULL;
    }

    QueuedTxPacket pkt;
    memcpy(pkt.data, data, len);
    pkt.len = len;
    pkt.queuedAt = millis();
    pkt.relay = relay;
    pkt.priority = priority;

    _txQueue.push_back(pkt);
    return RadioResult::OK;
}

void Radio::processQueue() {
    monitor.advance(millis());
    if (_initialized && _receiving && !_transmitting && !_irqFlag && millis() - _noiseAt >= 1000) {
        _noiseAt = millis();
        float dbm = _radio->getRSSI(false);
        if (isfinite(dbm) && dbm < 0 && dbm >= -200) monitor.noise(_noiseAt, dbm);
    }
    // Check if previous TX completed
    if (_transmitting) {
        if (checkTxComplete()) {
            // TX done, restart receive mode
            startReceive();
        }
        return;  // Still transmitting or just finished, don't send yet
    }

    if (_txQueue.empty()) return;
    // An RX frame is waiting to be read; send() would refuse anyway.
    if (_irqFlag) return;

    uint32_t now = millis();

    // Respect throttle interval
    if (now - _lastTxTime < _throttleIntervalMs) {
        return;
    }

    // Duty cycle: wait until the airtime budget covers half a max-size packet.
    budgetStart();
    if (!_budget.canSend(now, getEstAirtimeFor(255))) return;

    // Listen before talk, as upstream Dispatcher::checkSend() does: while
    // a packet is coming in, retry every 200 ms; after 4 s of continuous
    // activity assume the chip is stuck and send anyway.
    if ((int32_t)(now - _busyRetryAt) < 0) return;
    if (isReceivingPacket()) {
        if (_busySince == 0) _busySince = now ? now : 1;
        if (now - _busySince <= BUSY_MAX_MS) {
            if (_busySince == (now ? now : 1)) trace(TRACE_TX_DEFER, 0, 0);
            _busyRetryAt = now + BUSY_RETRY_MS;
            return;
        }
        Serial.println("[Radio] Channel busy for 4 s, sending anyway");
    }
    _busySince = 0;

    // Send the lowest-priority-value packet, oldest first among equals.
    auto best = _txQueue.begin();
    for (auto it = _txQueue.begin(); it != _txQueue.end(); ++it) {
        if (it->priority < best->priority) best = it;
    }

    RadioResult result = send(best->data, best->len);
    if (result != RadioResult::OK) {
        // On error, still remove to prevent infinite retry
        Serial.printf("[Radio] Queue send failed, dropping packet\n");
        monitor.tx_dropped++;
        trace(TRACE_TX_DROP, best->len, int32_t(result));
    } else {
        trace(TRACE_TX_START, best->len, int32_t(_txStartMs - best->queuedAt));
    }
    _txQueue.erase(best);
}

RadioResult Radio::startReceive() {
    if (!_initialized) return RadioResult::ERROR_INIT;

    _irqFlag = false;
    _receiving = true;
    _transmitting = false;

    // Enable the PREAMBLE_DETECTED status bit (not routed to DIO1, so it
    // never raises an interrupt) so isReceivingPacket() can see a packet
    // that has started but not finished. Same call as upstream
    // CustomSX1262::startReceive().
    updateRxActivityTimeouts();
    _activityAt = 0;
    _headerSeen = false;
    int state = _radio->startReceive(RADIOLIB_SX126X_RX_TIMEOUT_INF,
        RADIOLIB_IRQ_RX_DEFAULT_FLAGS | (1UL << RADIOLIB_IRQ_PREAMBLE_DETECTED),
        RADIOLIB_IRQ_RX_DEFAULT_MASK, 0);

    if (state != RADIOLIB_ERR_NONE) {
        _receiving = false;
        Serial.printf("Start receive failed with code: %d\n", state);
        return translateStatus(state);
    }

    return RadioResult::OK;
}

bool Radio::available() {
    // While transmitting, the latched DIO1 flag is our own TX_DONE and
    // belongs to checkTxComplete(), not to the receive path.
    return _irqFlag && !_transmitting;
}

int Radio::receive(uint8_t* buffer, size_t maxLen) {
    RxMetadata meta;
    return receive(buffer, maxLen, meta);
}

int Radio::receive(uint8_t* buffer, size_t maxLen, RxMetadata& metadata) {
    if (!_initialized) return -1;
    if (!_irqFlag || _transmitting) return 0;

    _irqFlag = false;
    const uint32_t irqLagMs = millis() - _irqAtMs;
    if (irqLagMs > monitor.irq_lag_max_ms) monitor.irq_lag_max_ms = irqLagMs;

    // Read received data
    size_t len = _radio->getPacketLength();
    if (len == 0) {
        startReceive();  // Restart reception
        return 0;
    }

    if (len > maxLen) {
        len = maxLen;  // Truncate to buffer size
    }

    int state = _radio->readData(buffer, len);

    if (state != RADIOLIB_ERR_NONE) {
        if (state == RADIOLIB_ERR_CRC_MISMATCH) {
            monitor.crc_errors++;
            trace(TRACE_RX_CRC, len, int32_t(irqLagMs));
        } else {
            monitor.rx_errors++;
            trace(TRACE_RX_ERR, len, state);
        }
        Serial.printf("Read data failed with code: %d\n", state);
        startReceive();  // Restart reception
        return -1;
    }

    monitor.packet(millis(), _radio->getTimeOnAir(len), false);
    trace(TRACE_RX, len, int32_t(irqLagMs));
    if (_config.profile == RadioProfile::MESHCORE) monitor.classify(buffer, len);

    // Get packet metadata
    _lastRssi = _radio->getRSSI();
    _lastSnr = _radio->getSNR();

    metadata.rssi = _lastRssi;
    metadata.snr = _lastSnr;
    metadata.timestamp = millis();

    // Restart reception for next packet
    startReceive();

    return static_cast<int>(len);
}

// Port of upstream RadioLibWrapper::calcMaxPacketMillis(): airtime of the
// preamble + sync word + header, and of the largest payload at the
// highest coding rate. Bounds how long a detected preamble or header
// may keep isReceivingPacket() true before we treat it as a false hit.
void Radio::updateRxActivityTimeouts() {
    uint8_t sf = _config.spreadingFactor;
    float bw = _config.bandwidth;
    if (sf < 5 || sf > 12 || !(bw > 0.0f)) return;
    uint32_t tsym_us = ((uint32_t)10000 << sf) / (uint32_t)(bw * 10);
    uint32_t sfCoeff1_x4 = (sf == 5 || sf == 6) ? 25 : 17;
    uint32_t preamble_us =
        (((uint32_t)(_config.preambleLength + 8) * 4 + sfCoeff1_x4) * tsym_us) / 4;
    uint32_t total_us = _radio->getTimeOnAir(255);
    uint32_t payload_us = total_us > preamble_us ? total_us - preamble_us
                                                 : 4000 - preamble_us;
    uint8_t cr = _config.codingRate;
    if (cr >= 5 && cr < 8) payload_us = (payload_us * 8) / cr;
    _preambleMillis = (preamble_us + 999) / 1000;
    _maxPayloadMillis = (payload_us + 999) / 1000;
}

uint32_t Radio::getEstAirtimeFor(size_t len) {
    if (!_initialized || !_radio) return 0;
    return (uint32_t)(_radio->getTimeOnAir(len) / 1000);
}

bool Radio::isReceivingPacket() {
    if (!_initialized || !_receiving || _transmitting) return false;
    const uint32_t clearMask = RADIOLIB_SX126X_IRQ_PREAMBLE_DETECTED |
        RADIOLIB_SX126X_IRQ_HEADER_VALID | RADIOLIB_SX126X_IRQ_HEADER_ERR |
        RADIOLIB_SX126X_IRQ_SYNC_WORD_VALID;
    uint32_t irq = _radio->getIrqFlags();
    bool preamble = irq & RADIOLIB_SX126X_IRQ_PREAMBLE_DETECTED;
    bool header   = irq & RADIOLIB_SX126X_IRQ_HEADER_VALID;
    bool hdrErr   = irq & RADIOLIB_SX126X_IRQ_HEADER_ERR;
    uint32_t now = millis();
    if (hdrErr) {
        _radio->clearIrqFlags(clearMask);
        _activityAt = 0; _headerSeen = false;
        return false;
    }
    if (!header && _headerSeen) {
        _activityAt = 0; _headerSeen = false;
        return false;
    }
    if (header) {
        if (!_headerSeen) { _headerSeen = true; _activityAt = now; }
        if (now - _activityAt > _maxPayloadMillis) {
            _radio->clearIrqFlags(clearMask);
            _activityAt = 0; _headerSeen = false;
            return false;
        }
        return true;
    }
    if (preamble) {
        if (_activityAt == 0) _activityAt = now ? now : 1;
        if (now - _activityAt > _preambleMillis) {
            _radio->clearIrqFlags(RADIOLIB_SX126X_IRQ_PREAMBLE_DETECTED);
            _activityAt = 0;
            return false;
        }
        return true;
    }
    _activityAt = 0; _headerSeen = false;
    return false;
}

bool Radio::isBusy() const {
    if (!_initialized) return false;

    // Check the BUSY pin
    return digitalRead(LORA_BUSY) == HIGH;
}

RadioResult Radio::sleep() {
    if (!_initialized) return RadioResult::ERROR_INIT;

    _receiving = false;
    _transmitting = false;

    int state = _radio->sleep();
    return translateStatus(state);
}

RadioResult Radio::wake() {
    if (!_initialized) return RadioResult::ERROR_INIT;

    int state = _radio->standby();
    return translateStatus(state);
}

RadioResult Radio::transmitCW(bool enable) {
    if (!_initialized) return RadioResult::ERROR_INIT;

    int state;
    if (enable) {
        state = _radio->transmitDirect();
    } else {
        state = _radio->standby();
    }

    return translateStatus(state);
}
