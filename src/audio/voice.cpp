// See voice.h.
#include "voice.h"
#include "adpcm.h"

#include <Arduino.h>
#include <freertos/FreeRTOS.h>
#include <string.h>

namespace ezos {
namespace voice {

namespace {
constexpr size_t kCap = kRate;   // 1 s ring, PSRAM
constexpr size_t kMaxFrameSamples = 1024;
int16_t* ring = nullptr;
size_t head = 0, tail = 0;       // head = write, tail = read
bool started = false;            // any frame since reset
bool have_seq = false;
uint16_t last_seq = 0;
bool playing = false;            // prebuffer reached
bool draining = false;           // talker released: play out what is left
bool live = false;               // render() should keep the task busy
uint32_t frac = 0x10000;         // resampler phase, 16.16 input samples
int16_t prev = 0, cur = 0;       // interpolation endpoints
uint32_t last_frame_samples = 640;
Stats st{};
portMUX_TYPE mux = portMUX_INITIALIZER_UNLOCKED;

size_t avail() { return (head + kCap - tail) % kCap; }

void put(int16_t v) {
    size_t next = (head + 1) % kCap;
    if (next == tail) tail = (tail + 1) % kCap;   // full: drop oldest
    ring[head] = v;
    head = next;
}
}  // namespace

bool push_frame(uint16_t seq, const uint8_t* data, size_t len) {
    static int16_t pcm[kMaxFrameSamples];
    if (!ring) ring = (int16_t*)ps_malloc(kCap * sizeof(int16_t));
    if (!ring) return false;
    size_t n = adpcm::decode(data, len, pcm, kMaxFrameSamples);
    if (n == 0) return false;

    portENTER_CRITICAL(&mux);
    bool ok = true;
    if (have_seq) {
        int16_t d = (int16_t)(seq - last_seq);
        if (d <= 0) {
            st.late++;
            ok = false;
        } else if (d > 1) {
            uint16_t missing = (uint16_t)(d - 1);
            st.lost += missing;
            if (missing <= kMaxConcealFrames) {
                for (uint32_t i = 0; i < missing * last_frame_samples; ++i) put(0);
            }
        }
    }
    if (ok) {
        have_seq = true;
        last_seq = seq;
        last_frame_samples = (uint32_t)n;
        for (size_t i = 0; i < n; ++i) put(pcm[i]);
        st.frames++;
        // Cap the latency a burst of late frames can build up.
        size_t max = kRate * kMaxBufferMs / 1000;
        size_t a = avail();
        if (a > max) {
            tail = (tail + (a - max)) % kCap;
            st.dropped_ms += (uint32_t)((a - max) * 1000 / kRate);
        }
        started = true;
        draining = false;
        live = true;
    }
    portEXIT_CRITICAL(&mux);
    return ok;
}

bool render(int16_t* out, size_t n, uint32_t out_rate, uint8_t volume) {
    uint32_t step = (uint32_t)(((uint64_t)kRate << 16) / out_rate);
    int32_t vol = volume > 100 ? 100 : volume;
    portENTER_CRITICAL(&mux);
    if (!ring || !live) {
        portEXIT_CRITICAL(&mux);
        memset(out, 0, n * sizeof(int16_t));
        return false;
    }
    if (!playing && (avail() >= kRate * kPrebufferMs / 1000 || (draining && avail() > 0))) {
        playing = true;
    }
    for (size_t i = 0; i < n; ++i) {
        if (!playing) { out[i] = 0; continue; }
        while (frac >= 0x10000) {
            frac -= 0x10000;
            if (avail() == 0) {
                playing = false;
                if (!draining) st.underruns++;
                break;
            }
            prev = cur;
            cur = ring[tail];
            tail = (tail + 1) % kCap;
        }
        if (!playing) { out[i] = 0; frac = 0x10000; continue; }
        int32_t v = prev + (int32_t)(((int64_t)(cur - prev) * (int32_t)frac) >> 16);
        out[i] = (int16_t)(v * vol / 100);
        frac += step;
    }
    if (draining && !playing && avail() == 0) {
        live = false;
        have_seq = false;
    }
    bool keep = live;
    portEXIT_CRITICAL(&mux);
    return keep;
}

void end_spurt() {
    portENTER_CRITICAL(&mux);
    draining = true;
    if (!playing && avail() == 0) { live = false; have_seq = false; }
    portEXIT_CRITICAL(&mux);
}

void reset() {
    portENTER_CRITICAL(&mux);
    head = tail = 0;
    playing = draining = live = have_seq = false;
    frac = 0x10000;
    prev = cur = 0;
    portEXIT_CRITICAL(&mux);
}

bool active() { return live; }

Stats stats() {
    portENTER_CRITICAL(&mux);
    Stats s = st;
    s.buffered_ms = ring ? (uint32_t)(avail() * 1000 / kRate) : 0;
    s.playing = playing;
    portEXIT_CRITICAL(&mux);
    return s;
}

void reset_stats() {
    portENTER_CRITICAL(&mux);
    st = Stats{};
    portEXIT_CRITICAL(&mux);
}

}  // namespace voice
}  // namespace ezos
