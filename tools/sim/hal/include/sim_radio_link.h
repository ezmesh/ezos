// The simulated air between ezOS instances. The SX1262 stand-in
// (RadioLib.h) hands every transmitted frame to the active link and asks
// it for received frames while it listens.
//
// The default link is NullRadioLink: transmissions vanish and nothing is
// ever received, like a radio with no other node in range. A simulated
// mesh between several simulator instances (a UDP or in-browser channel
// that applies modulation matching, collisions and RSSI) is a RadioLink
// implementation installed with setRadioLink(); nothing else changes.
#pragma once
#include <cstddef>
#include <cstdint>
#include <vector>

namespace sim {

// Modulation of a transmission; receivers only hear frames sent with the
// same frequency, bandwidth, spreading factor and sync word.
struct RadioParams {
    uint32_t frequencyHz;
    uint32_t bandwidthHz;
    uint8_t spreadingFactor;
    uint8_t codingRate;
    uint8_t syncWord;
    int8_t txPowerDbm;
};

struct RadioFrame {
    std::vector<uint8_t> data;
    float rssi = -60.0f;
    float snr = 9.0f;
};

class RadioLink {
public:
    virtual ~RadioLink() = default;
    // A frame went on air with these params at time sim::nowUs().
    virtual void transmit(const uint8_t* data, size_t len, const RadioParams& params) = 0;
    // Pops a frame received with these params, if any.
    virtual bool receive(const RadioParams& params, RadioFrame& out) = 0;
    // Short name for logs ("none", "udp", ...).
    virtual const char* name() const = 0;
};

class NullRadioLink : public RadioLink {
public:
    void transmit(const uint8_t*, size_t, const RadioParams&) override { sent++; }
    bool receive(const RadioParams&, RadioFrame&) override { return false; }
    const char* name() const override { return "none"; }
    uint32_t sent = 0;
};

RadioLink& radioLink();
void setRadioLink(RadioLink* link);  // nullptr restores the null link
// Completes transmissions and delivers received frames. Once per loop pass.
void radioPump();

}  // namespace sim
