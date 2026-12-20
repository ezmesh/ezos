#include <Preferences.h>
#include "radio.h"
#include <Arduino.h>
#include <SPI.h>
#include <math.h>
#include <cstring>

// Static member initialization
volatile bool Radio::_rxFlag = false;
volatile bool Radio::_txDone = false;

void applyRadioProfile(RadioConfig& cfg, RadioProfile profile) {
    cfg.profile = profile;
    switch (profile) {
        case RadioProfile::MESHTASTIC:
            // Meshtastic "LongFast" default channel preset. Matches the
            // out-of-the-box config for stock Meshtastic firmware.
            cfg.bandwidth        = 250.0f;
            cfg.spreadingFactor  = 11;
            cfg.codingRate       = 5;     // 4/5
            cfg.syncWord         = 0x2B;  // LORA_PRIVATE_SYNCWORD per Meshtastic
            cfg.preambleLength   = 16;
            break;
        case RadioProfile::MESHCORE:
        default:
            cfg.bandwidth        = LORA_BW_DEFAULT;
            cfg.spreadingFactor  = LORA_SF_DEFAULT;
            cfg.codingRate       = LORA_CR_DEFAULT;
            cfg.syncWord         = LORA_SYNC_DEFAULT;
            cfg.preambleLength   = LORA_PREAMBLE_DEFAULT;
            break;
    }
}

const char* radioProfileName(RadioProfile profile) {
    switch (profile) {
        case RadioProfile::MESHTASTIC: return "meshtastic";
        case RadioProfile::MESHCORE:
        default:                       return "meshcore";
    }
}

bool radioProfileFromName(const char* name, RadioProfile& out) {
    if (!name) return false;
    if (strcmp(name, "meshcore")   == 0) { out = RadioProfile::MESHCORE;   return true; }
    if (strcmp(name, "meshtastic") == 0) { out = RadioProfile::MESHTASTIC; return true; }
    return false;
}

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
    // This ISR fires for both RX and TX completion
    // We use _transmitting flag to determine which event occurred
    if (_txDone == false) {
        // Could be TX done or RX - set both flags, main loop will sort it out
        _txDone = true;
    }
    _rxFlag = true;
}

Radio::Radio() {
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

    Preferences bp;
    if (bp.begin("ezbackup",true)) {
        _backupHeld = bp.getBool("retired",false) || bp.getString("restore","").length() > 0;
        bp.end();
    }
    if (bp.begin("meshcore",true)) {
        _backupHeld = _backupHeld || bp.isKey("id_import"); bp.end();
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
    if (_backupHeld) return RadioResult::ERROR_INIT;
    if (!_initialized) return RadioResult::ERROR_INIT;
    if (len == 0 || len > 255) return RadioResult::ERROR_PARAM;
    if (_transmitting) return RadioResult::ERROR_BUSY;

    _transmitting = true;
    _receiving = false;
    _txDone = false;

    // Use non-blocking startTransmit - ISR will set _txDone when complete
    int state = _radio->startTransmit(const_cast<uint8_t*>(data), len);

    if (state != RADIOLIB_ERR_NONE) {
        _transmitting = false;
        Serial.printf("TX start failed with code: %d\n", state);
        return translateStatus(state);
    }

    _txAirtime = _radio->getTimeOnAir(len);
    return RadioResult::OK;
}

bool Radio::checkTxComplete() {
    if (!_transmitting) return true;  // Not transmitting

    if (_txDone) {
        // TX completed via interrupt
        _radio->finishTransmit();
        _transmitting = false;
        _txDone = false;
        _lastTxTime = millis();
        monitor.packet(_lastTxTime, _txAirtime, true);
        return true;
    }

    return false;  // Still transmitting
}

void Radio::cancelRelays() {
    for (auto it = _txQueue.begin(); it != _txQueue.end();) {
        if (it->relay) it = _txQueue.erase(it); else ++it;
    }
}

RadioResult Radio::queueSend(const uint8_t* data, size_t len, bool relay) {
    if (_backupHeld) return RadioResult::ERROR_INIT;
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

    _txQueue.push_back(pkt);
    return RadioResult::OK;
}

void Radio::processQueue() {
    if (_backupHeld) return;
    monitor.advance(millis());
    if (_initialized && _receiving && !_transmitting && !_rxFlag && millis() - _noiseAt >= 1000) {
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

    uint32_t now = millis();

    // Respect throttle interval
    if (now - _lastTxTime < _throttleIntervalMs) {
        return;
    }

    // Send the next packet (non-blocking)
    QueuedTxPacket& pkt = _txQueue.front();

    RadioResult result = send(pkt.data, pkt.len);
    if (result == RadioResult::OK) {
        // Packet transmission started, remove from queue
        _txQueue.pop_front();
    } else {
        // On error, still remove to prevent infinite retry
        Serial.printf("[Radio] Queue send failed, dropping packet\n");
        _txQueue.pop_front();
    }
}

RadioResult Radio::startReceive() {
    if (_backupHeld) return RadioResult::ERROR_INIT;
    if (!_initialized) return RadioResult::ERROR_INIT;

    _rxFlag = false;
    _receiving = true;
    _transmitting = false;

    int state = _radio->startReceive();

    if (state != RADIOLIB_ERR_NONE) {
        _receiving = false;
        Serial.printf("Start receive failed with code: %d\n", state);
        return translateStatus(state);
    }

    return RadioResult::OK;
}

bool Radio::available() {
    return _rxFlag;
}

int Radio::receive(uint8_t* buffer, size_t maxLen) {
    RxMetadata meta;
    return receive(buffer, maxLen, meta);
}

int Radio::receive(uint8_t* buffer, size_t maxLen, RxMetadata& metadata) {
    if (!_initialized) return -1;
    if (!_rxFlag) return 0;

    _rxFlag = false;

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
        Serial.printf("Read data failed with code: %d\n", state);
        startReceive();  // Restart reception
        return -1;
    }

    monitor.packet(millis(), _radio->getTimeOnAir(len), false);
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
    if (_backupHeld) return RadioResult::ERROR_INIT;
    if (!_initialized) return RadioResult::ERROR_INIT;

    int state = _radio->standby();
    return translateStatus(state);
}

RadioResult Radio::transmitCW(bool enable) {
    if (_backupHeld) return RadioResult::ERROR_INIT;
    if (!_initialized) return RadioResult::ERROR_INIT;

    int state;
    if (enable) {
        state = _radio->transmitDirect();
    } else {
        state = _radio->standby();
    }

    return translateStatus(state);
}

void Radio::holdForBackup() {
    _backupHeld = true; _txQueue.clear(); sleep();
}
void Radio::finishBackupBoot() {
    Preferences p;
    if (!p.begin("ezbackup",false)) return;
    bool held = p.getBool("retired",false) || p.getString("restore","").length() > 0;
    p.end();
    if (p.begin("meshcore",true)) { held = held || p.isKey("id_import"); p.end(); }
    else held = true;
    if (_backupHeld && !held) { _backupHeld=false; startReceive(); }
    else if (held) holdForBackup();
}
