// IMA ADPCM (4 bits/sample) codec for voice memos, plus the .ezvm
// container header. Pure C++ with no hardware headers so host fuzz
// harnesses can build it.
//
// .ezvm layout (all integers little-endian):
//   [magic:4 "EZV1"][sample_rate:2][num_samples:4][nibbles...]
// Samples are 16-bit mono PCM before encoding. Nibbles are packed low
// nibble first; the predictor and step index both start at 0, so the
// stream needs no per-block state.
#pragma once
#include <cstddef>
#include <cstdint>

namespace ezos {
namespace adpcm {

constexpr size_t kHeaderSize = 10;

struct State {
    int16_t predictor = 0;
    int8_t  index = 0;
};

// Encode one 16-bit sample to a 4-bit code, advancing `s`.
uint8_t encodeSample(State& s, int16_t sample);

// Decode one 4-bit code to a 16-bit sample, advancing `s`.
int16_t decodeSample(State& s, uint8_t code);

// Write the 10-byte .ezvm header into `out`.
void writeHeader(uint8_t* out, uint16_t sampleRate, uint32_t numSamples);

// Parse a .ezvm header. Returns false on bad magic or a zero/absurd rate.
bool parseHeader(const uint8_t* in, size_t len, uint16_t& sampleRate,
                 uint32_t& numSamples);

}  // namespace adpcm
}  // namespace ezos
