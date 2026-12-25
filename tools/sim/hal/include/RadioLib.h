// Simulator stand-in for RadioLib's SX1262: the subset of the RadioLib 8
// API that hardware/radio.cpp uses, so the firmware's Radio driver (TX
// queue, throttle, airtime budget, listen-before-talk) runs unmodified.
//
// The "air" is a sim::RadioLink (sim_radio_link.h). A transmission is
// handed to the link at startTransmit() and completes (DIO1 fires) after
// the LoRa time on air for the configured modulation; a frame the link
// delivers while the chip is in receive mode raises DIO1 like RX_DONE.
// sim::radioPump(), called once per loop pass, drives both.
#pragma once
#include "Arduino.h"
#include <cstdint>
#include <cstddef>
#include <vector>

#define RADIOLIB_ERR_NONE 0
#define RADIOLIB_ERR_UNKNOWN -1
#define RADIOLIB_ERR_PACKET_TOO_LONG -4
#define RADIOLIB_ERR_TX_TIMEOUT -5
#define RADIOLIB_ERR_RX_TIMEOUT -6
#define RADIOLIB_ERR_CRC_MISMATCH -7
#define RADIOLIB_ERR_INVALID_BANDWIDTH -8
#define RADIOLIB_ERR_INVALID_SPREADING_FACTOR -9
#define RADIOLIB_ERR_INVALID_CODING_RATE -10
#define RADIOLIB_ERR_INVALID_FREQUENCY -12

#define RADIOLIB_SX126X_RX_TIMEOUT_INF 0xFFFFFF
#define RADIOLIB_SX126X_IRQ_TX_DONE (1UL << 0)
#define RADIOLIB_SX126X_IRQ_RX_DONE (1UL << 1)
#define RADIOLIB_SX126X_IRQ_PREAMBLE_DETECTED (1UL << 2)
#define RADIOLIB_SX126X_IRQ_SYNC_WORD_VALID (1UL << 3)
#define RADIOLIB_SX126X_IRQ_HEADER_VALID (1UL << 4)
#define RADIOLIB_SX126X_IRQ_HEADER_ERR (1UL << 5)
#define RADIOLIB_SX126X_IRQ_CRC_ERR (1UL << 6)
#define RADIOLIB_IRQ_PREAMBLE_DETECTED 2
#define RADIOLIB_IRQ_RX_DEFAULT_FLAGS 0x0262UL
#define RADIOLIB_IRQ_RX_DEFAULT_MASK 0x0002UL

enum RadioLibTCXOVoltage_t {
    VoltageNone, Voltage1V6, Voltage1V7, Voltage1V8, Voltage2V2, Voltage2V4, Voltage2V7, Voltage3V0, Voltage3V3
};

struct ConfigLoRa_t {
    uint32_t frequency = 869525000;
    uint32_t bandwidth = 250000;
    uint8_t spreadingFactor = 11;
    uint8_t codingRate = 5;
    uint8_t syncWord = 0x12;
    int8_t power = 22;
    uint16_t preambleLength = 16;
};

class Module {
public:
    Module(int, int, int, int) {}
};

class SX1262 {
public:
    explicit SX1262(Module*) {}

    RadioLibTCXOVoltage_t tcxoVoltage = Voltage1V6;
    bool useRegulatorLDO = false;

    int begin(const ConfigLoRa_t& cfg);
    int setOutputPower(int8_t dbm, bool) { _power = dbm; return RADIOLIB_ERR_NONE; }
    int setCRC(bool) { return RADIOLIB_ERR_NONE; }
    int setDio2AsRfSwitch(bool) { return RADIOLIB_ERR_NONE; }
    int setCurrentLimit(float) { return RADIOLIB_ERR_NONE; }
    int setRxBoostedGainMode(bool) { return RADIOLIB_ERR_NONE; }
    int setRegulatorDCDC() { return RADIOLIB_ERR_NONE; }
    void setDio1Action(void (*fn)()) { _dio1 = fn; }

    int setFrequency(uint32_t hz);
    int setBandwidth(uint32_t hz);
    int setSpreadingFactor(uint8_t sf);
    int setCodingRate(uint8_t cr);
    int setSyncWord(uint8_t sw) { _sync = sw; return RADIOLIB_ERR_NONE; }
    int setPreambleLength(uint16_t n) { _preamble = n; return RADIOLIB_ERR_NONE; }

    int startTransmit(uint8_t* data, size_t len);
    int finishTransmit() { _state = State::Standby; return RADIOLIB_ERR_NONE; }
    int startReceive(uint32_t, uint32_t, uint32_t, size_t);
    size_t getPacketLength() { return _rx.size(); }
    int readData(uint8_t* buf, size_t len);
    float getRSSI(bool packet = true) { return packet ? _rxRssi : -120.0f; }
    float getSNR() { return _rxSnr; }
    uint32_t getIrqFlags() { return _irq; }
    int clearIrqFlags(uint32_t mask) { _irq &= ~mask; return RADIOLIB_ERR_NONE; }
    // Time on air in microseconds (Semtech SX126x datasheet formula).
    uint32_t getTimeOnAir(size_t len);
    int sleep() { _state = State::Sleep; return RADIOLIB_ERR_NONE; }
    int standby() { _state = State::Standby; return RADIOLIB_ERR_NONE; }
    int transmitDirect() { return RADIOLIB_ERR_NONE; }

    // Called by sim::radioPump().
    void pump();

private:
    enum class State { Standby, Sleep, Rx, Tx };
    State _state = State::Standby;
    void (*_dio1)() = nullptr;
    uint32_t _freq = 869525000, _bw = 250000;
    uint8_t _sf = 11, _cr = 5, _sync = 0x12;
    uint16_t _preamble = 16;
    int8_t _power = 22;
    uint32_t _txDoneAtUs = 0;
    uint32_t _irq = 0;
    std::vector<uint8_t> _rx;
    float _rxRssi = 0, _rxSnr = 0;
};
