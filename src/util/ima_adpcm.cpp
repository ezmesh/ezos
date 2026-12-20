#include "ima_adpcm.h"
#include <cstring>

namespace ezos {
namespace adpcm {

namespace {

const int8_t kIndexTable[16] = {-1, -1, -1, -1, 2, 4, 6, 8,
                                -1, -1, -1, -1, 2, 4, 6, 8};

const int16_t kStepTable[89] = {
    7,     8,     9,     10,    11,    12,    13,    14,    16,    17,
    19,    21,    23,    25,    28,    31,    34,    37,    41,    45,
    50,    55,    60,    66,    73,    80,    88,    97,    107,   118,
    130,   143,   157,   173,   190,   209,   230,   253,   279,   307,
    337,   371,   408,   449,   494,   544,   598,   658,   724,   796,
    876,   963,   1060,  1166,  1282,  1411,  1552,  1707,  1878,  2066,
    2272,  2499,  2749,  3024,  3327,  3660,  4026,  4428,  4871,  5358,
    5894,  6484,  7132,  7845,  8630,  9493,  10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767};

// Apply a 4-bit code to the state and return the new predictor value.
int16_t applyCode(State& s, uint8_t code) {
    int step = kStepTable[s.index];
    int diff = step >> 3;
    if (code & 4) diff += step;
    if (code & 2) diff += step >> 1;
    if (code & 1) diff += step >> 2;
    int pred = s.predictor + ((code & 8) ? -diff : diff);
    if (pred > 32767) pred = 32767;
    if (pred < -32768) pred = -32768;
    s.predictor = (int16_t)pred;
    int idx = s.index + kIndexTable[code & 15];
    if (idx < 0) idx = 0;
    if (idx > 88) idx = 88;
    s.index = (int8_t)idx;
    return s.predictor;
}

}  // namespace

uint8_t encodeSample(State& s, int16_t sample) {
    int step = kStepTable[s.index];
    int diff = (int)sample - (int)s.predictor;
    uint8_t code = 0;
    if (diff < 0) {
        code = 8;
        diff = -diff;
    }
    if (diff >= step) { code |= 4; diff -= step; }
    step >>= 1;
    if (diff >= step) { code |= 2; diff -= step; }
    step >>= 1;
    if (diff >= step) { code |= 1; }
    applyCode(s, code);
    return code;
}

int16_t decodeSample(State& s, uint8_t code) {
    return applyCode(s, code & 15);
}

void writeHeader(uint8_t* out, uint16_t sampleRate, uint32_t numSamples) {
    memcpy(out, "EZV1", 4);
    out[4] = sampleRate & 0xFF;
    out[5] = sampleRate >> 8;
    out[6] = numSamples & 0xFF;
    out[7] = (numSamples >> 8) & 0xFF;
    out[8] = (numSamples >> 16) & 0xFF;
    out[9] = (numSamples >> 24) & 0xFF;
}

bool parseHeader(const uint8_t* in, size_t len, uint16_t& sampleRate,
                 uint32_t& numSamples) {
    if (len < kHeaderSize || memcmp(in, "EZV1", 4) != 0) return false;
    sampleRate = (uint16_t)(in[4] | (in[5] << 8));
    numSamples = (uint32_t)in[6] | ((uint32_t)in[7] << 8) |
                 ((uint32_t)in[8] << 16) | ((uint32_t)in[9] << 24);
    return sampleRate >= 4000 && sampleRate <= 48000;
}

}  // namespace adpcm
}  // namespace ezos
