// IMA ADPCM (4 bits per sample) for push-to-talk voice frames (#260).
//
// Pure code, no hardware headers, so host tests and fuzzers can build it.
// A frame is self-contained: it starts with the encoder state, so a lost
// frame never corrupts the next one.
//
// Frame layout: [predictor:2 LE int16][step_index:1][nibbles]
// Nibble order: low nibble = earlier sample. N samples -> 3 + N/2 bytes.

#pragma once

#include <stdint.h>
#include <stddef.h>

namespace ezos {
namespace adpcm {

struct State {
    int16_t predictor = 0;
    uint8_t index = 0;
};

static constexpr size_t kHeader = 3;

inline size_t frame_bytes(size_t samples) { return kHeader + samples / 2; }

namespace detail {
static const int16_t kSteps[89] = {
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37,
    41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173,
    190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
    724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
    2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894,
    6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289,
    16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
};
static const int8_t kIndexAdj[16] = {
    -1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8,
};

inline int16_t step_decode(State& s, uint8_t code) {
    int step = kSteps[s.index];
    int diff = step >> 3;
    if (code & 4) diff += step;
    if (code & 2) diff += step >> 1;
    if (code & 1) diff += step >> 2;
    int p = s.predictor + ((code & 8) ? -diff : diff);
    if (p > 32767) p = 32767;
    if (p < -32768) p = -32768;
    s.predictor = (int16_t)p;
    int i = s.index + kIndexAdj[code & 15];
    s.index = (uint8_t)(i < 0 ? 0 : (i > 88 ? 88 : i));
    return s.predictor;
}

inline uint8_t step_encode(State& s, int16_t sample) {
    int step = kSteps[s.index];
    int diff = (int)sample - s.predictor;
    uint8_t code = 0;
    if (diff < 0) { code = 8; diff = -diff; }
    if (diff >= step) { code |= 4; diff -= step; }
    step >>= 1;
    if (diff >= step) { code |= 2; diff -= step; }
    step >>= 1;
    if (diff >= step) { code |= 1; }
    step_decode(s, code);   // track the decoder exactly
    return code;
}
}  // namespace detail

// Encode `n` samples (n even) into `out` (frame_bytes(n) bytes), carrying
// `s` across frames. Returns bytes written.
inline size_t encode(State& s, const int16_t* pcm, size_t n, uint8_t* out) {
    if (s.index > 88) s.index = 88;
    out[0] = (uint8_t)(s.predictor & 0xFF);
    out[1] = (uint8_t)((uint16_t)s.predictor >> 8);
    out[2] = s.index;
    uint8_t* p = out + kHeader;
    for (size_t i = 0; i + 1 < n; i += 2) {
        uint8_t lo = detail::step_encode(s, pcm[i]);
        uint8_t hi = detail::step_encode(s, pcm[i + 1]);
        *p++ = (uint8_t)(lo | (hi << 4));
    }
    return (size_t)(p - out);
}

// Decode a frame. Returns the number of samples written to `pcm` (at most
// `max`), or 0 when the frame is malformed. Out-of-range step indexes are
// clamped so untrusted input cannot index past the table.
inline size_t decode(const uint8_t* in, size_t len, int16_t* pcm, size_t max) {
    if (len < kHeader) return 0;
    State s;
    s.predictor = (int16_t)(in[0] | (in[1] << 8));
    s.index = in[2] > 88 ? 88 : in[2];
    size_t n = 0;
    for (size_t i = kHeader; i < len && n < max; ++i) {
        pcm[n++] = detail::step_decode(s, in[i] & 15);
        if (n < max) pcm[n++] = detail::step_decode(s, in[i] >> 4);
    }
    return n;
}

}  // namespace adpcm
}  // namespace ezos
