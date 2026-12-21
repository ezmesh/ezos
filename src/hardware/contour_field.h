#pragma once

#include <cstddef>
#include <cstdint>

// Boot-time generator for the contour wallpaper's height field ("noise
// topo XL1"). Pure C++ with no hardware headers so tools/tests can build
// it on the host.
//
// Pipeline (all on a domain padded by kPad pixels on every side, so the
// warp and the blur never read past an edge inside the visible area):
//   1. three octaves of value noise (hashed lattice, Catmull-Rom cubic
//      interpolation) summed into acc
//   2. domain warp: sample acc bilinearly at (x + wx - kWarp/2,
//      y + wy - kWarp/2), wx/wy being two more value-noise layers
//   3. separable blur approximating a Gaussian (three box passes)
//   4. normalise the visible 320x240 window to 0..kLevels*4096
//   5. inverse slope 65536 / |grad h| (clamped to 65535)
// Output word per pixel: low 16 bits = h, high 16 bits = inverse slope,
// the layout contours::render() reads.
namespace contour_field {

constexpr int W = 320;
constexpr int H = 240;
constexpr int kPad = 32;
constexpr int PW = W + 2 * kPad;
constexpr int PH = H + 2 * kPad;

constexpr uint32_t kSeed = 21;
constexpr int kLevels = 16;
constexpr float kWarp = 30.0f;
constexpr float kWarpCell = 90.0f;

// Number of floats the caller must provide as scratch to generate().
constexpr size_t kScratchFloats = (size_t)PW * PH * 2 + (PW > PH ? PW : PH) * 2;

// Fill out[W*H] (low 16 = height, high 16 = inverse slope). scratch must
// hold kScratchFloats floats. Deterministic: the same output on every
// device and on the host.
void generate(uint32_t* out, float* scratch);

}  // namespace contour_field
