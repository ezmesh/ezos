// Simulated SX1262 (RadioLib.h) on top of a sim::RadioLink.
#include <RadioLib.h>
#include <cmath>
#include "sim_config.h"
#include "sim_radio_link.h"
#include "sim_demo.h"

namespace sim {

static NullRadioLink g_nullLink;
static RadioLink* g_link = &g_nullLink;
static SX1262* g_chip = nullptr;  // the one radio the firmware creates

RadioLink& radioLink() { return *g_link; }
void setRadioLink(RadioLink* link) { g_link = link ? link : &g_nullLink; }
void radioPump() {
    if (g_chip) g_chip->pump();
}

}  // namespace sim

int SX1262::begin(const ConfigLoRa_t& cfg) {
    sim::g_chip = this;
    _freq = cfg.frequency;
    _bw = cfg.bandwidth;
    _sf = cfg.spreadingFactor;
    _cr = cfg.codingRate;
    _sync = cfg.syncWord;
    _power = cfg.power;
    _preamble = cfg.preambleLength;
    return RADIOLIB_ERR_NONE;
}

int SX1262::setFrequency(uint32_t hz) {
    if (hz < 150000000u || hz > 960000000u) return RADIOLIB_ERR_INVALID_FREQUENCY;
    _freq = hz;
    return RADIOLIB_ERR_NONE;
}

int SX1262::setBandwidth(uint32_t hz) {
    // The SX126x's LoRa bandwidths; anything else is rejected as on the chip.
    static const uint32_t ok[] = {7810, 10420, 15630, 20830, 31250, 41670, 62500, 125000, 250000, 500000};
    for (uint32_t b : ok)
        if (b == hz) { _bw = hz; return RADIOLIB_ERR_NONE; }
    return RADIOLIB_ERR_INVALID_BANDWIDTH;
}

int SX1262::setSpreadingFactor(uint8_t sf) {
    if (sf < 5 || sf > 12) return RADIOLIB_ERR_INVALID_SPREADING_FACTOR;
    _sf = sf;
    return RADIOLIB_ERR_NONE;
}

int SX1262::setCodingRate(uint8_t cr) {
    if (cr < 5 || cr > 8) return RADIOLIB_ERR_INVALID_CODING_RATE;
    _cr = cr;
    return RADIOLIB_ERR_NONE;
}

uint32_t SX1262::getTimeOnAir(size_t len) {
    // Explicit header, CRC on, low-data-rate optimisation when a symbol
    // lasts 16 ms or more.
    double tsym = std::ldexp(1.0, _sf) / (double)_bw;  // seconds
    int de = tsym >= 0.016 ? 1 : 0;
    double preambleSyms = _preamble + (_sf <= 6 ? 6.25 : 4.25);
    // 8 bits per byte, 16 CRC bits, 20 explicit-header bits; SF7..12 add 8.
    double num = 8.0 * len + 16 - 4.0 * _sf + 20 + (_sf > 6 ? 8 : 0);
    double den = 4.0 * (_sf - 2 * de);
    double payloadSyms = 8 + std::fmax(std::ceil(num / den) * _cr, 0.0);
    return (uint32_t)((preambleSyms + payloadSyms) * tsym * 1e6);
}

int SX1262::startTransmit(uint8_t* data, size_t len) {
    if (len > 255) return RADIOLIB_ERR_PACKET_TOO_LONG;
    sim::RadioParams p{_freq, _bw, _sf, _cr, _sync, _power};
    sim::radioLink().transmit(data, len, p);
    _state = State::Tx;
    _irq = 0;
    _txDoneAtUs = (uint32_t)sim::nowUs() + getTimeOnAir(len);
    return RADIOLIB_ERR_NONE;
}

int SX1262::startReceive(uint32_t, uint32_t, uint32_t, size_t) {
    _state = State::Rx;
    _irq = 0;
    return RADIOLIB_ERR_NONE;
}

int SX1262::readData(uint8_t* buf, size_t len) {
    if (_rx.empty()) return RADIOLIB_ERR_RX_TIMEOUT;
    if (len > _rx.size()) len = _rx.size();
    memcpy(buf, _rx.data(), len);
    _rx.clear();
    _irq = 0;
    return RADIOLIB_ERR_NONE;
}

void SX1262::pump() {
    if (_state == State::Tx && int32_t((uint32_t)sim::nowUs() - _txDoneAtUs) >= 0) {
        _irq = RADIOLIB_SX126X_IRQ_TX_DONE;
        _state = State::Standby;
        if (_dio1) _dio1();
        return;
    }
    if (_state != State::Rx || !_rx.empty()) return;
    sim::RadioFrame f;
    sim::RadioParams p{_freq, _bw, _sf, _cr, _sync, _power};
    if (!sim::radioLink().receive(p, f)) return;
    _rx = std::move(f.data);
    _rxRssi = f.rssi;
    _rxSnr = f.snr;
    _irq = RADIOLIB_SX126X_IRQ_RX_DONE;
    if (_dio1) _dio1();
}

float SX1262::getRSSI(bool packet) {
    if (packet) return _rxRssi;
    return sim::demo::enabled() ? sim::demo::noiseDbm() : -120.0f;
}
