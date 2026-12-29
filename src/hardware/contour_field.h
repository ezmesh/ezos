#pragma once

#include <cstddef>
#include <cstdint>

// Boot-time generator for the contour wallpaper's height field ("noise
// topo XL1"). Pure C++ with no hardware headers so tools/tests can build
// it on the host.
//
// Steps 1-3 run at half resolution (the field is smooth: the smallest
// noise cell is 55 px and the blur sigma 4 px), on a domain padded by kPad
// half-res pixels on every side so the warp and the blur never read past
// an edge inside the visible area. Step 4 upsamples bilinearly.
//   1. three octaves of value noise (hashed lattice, Catmull-Rom cubic
//      interpolation) summed into acc
//   2. domain warp: sample acc bilinearly at (x + wx - kWarp/2,
//      y + wy - kWarp/2), wx/wy being two more value-noise layers
//   3. separable blur approximating a Gaussian (two box passes)
//   4. normalise to 0..kLevels*4096 - 1 and take the inverse slope
//      65536 / |grad h| (clamped to 65535), both at working resolution
//   5. bilinear upsample of both to 320x240 in fixed point
// Output word per pixel: low 16 bits = h, high 16 bits = inverse slope,
// the layout contours::render() reads.
namespace contour_field {

constexpr int W = 320;
constexpr int H = 240;
constexpr int kScale = 2;   // full-res pixels per working pixel
constexpr int kPad = 16;    // working pixels of padding per side
constexpr int PW = W / kScale + 2 * kPad;
constexpr int PH = H / kScale + 2 * kPad;

// Default seed (the field the design boards were drawn from). The seed in
// use is set with setSeed() before the first generate(); contours.cpp
// picks it at boot from pref wall_seed or the hardware RNG.
constexpr uint32_t kDefaultSeed = 21;
constexpr int kLevels = 16;
constexpr float kWarp = 30.0f;
constexpr float kWarpCell = 90.0f;

// Number of floats the caller must provide as scratch to generate().
constexpr size_t kScratchFloats = (size_t)PW * PH * 2 + (PW > PH ? PW : PH);

// Fill out[W*H] (low 16 = height, high 16 = inverse slope). scratch must
// hold kScratchFloats floats. Deterministic: the same output on every
// device and on the host.
// `mark`, when given, is called with the step number (1..5) as each step
// finishes, so the caller can time them.
void generate(uint32_t* out, float* scratch, void (*mark)(int step) = nullptr);

// Seed for the next generate(): octaves use seed+0..2, the warp layers
// seed+50 / seed+60.
void setSeed(uint32_t seed);
uint32_t seed();

}  // namespace contour_field
