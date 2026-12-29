// The firmware builds with -Os; this file is a one-off hot loop at boot.
#pragma GCC optimize("O2")

#include "contour_field.h"

#include <cmath>
#include <cstring>

namespace contour_field {

namespace {

struct Octave {
    float cell;
    float amp;
};
// Large cells keep the lines sparse and sweeping; the two smaller octaves
// add some wobble to them.
constexpr Octave kOctaves[] = {{220.0f, 1.0f}, {110.0f, 0.4f}, {55.0f, 0.12f}};
uint32_t s_seed = kDefaultSeed;
// Two box passes of width 5 approximate a Gaussian with sigma 2 working
// pixels (variance 2 * (25 - 1) / 12 = 4), i.e. 4 screen pixels.
constexpr int kBoxes[] = {5, 5};

// Lattice value in [0, 1): a 32-bit integer hash of (seed, ix, iy). Any
// lattice point can be evaluated, so the padded domain needs no stored grid.
inline float lattice(uint32_t seed, int32_t ix, int32_t iy) {
    uint32_t h = seed * 0x9E3779B9u ^ (uint32_t)ix * 0x85EBCA6Bu ^ (uint32_t)iy * 0xC2B2AE35u;
    h ^= h >> 16; h *= 0x7FEB352Du;
    h ^= h >> 15; h *= 0x846CA68Bu;
    h ^= h >> 16;
    return (h >> 8) * (1.0f / 16777216.0f);
}

// Catmull-Rom weights for the four lattice points around fraction t.
inline void cubicWeights(float t, float w[4]) {
    float t2 = t * t, t3 = t2 * t;
    w[0] = 0.5f * (-t3 + 2 * t2 - t);
    w[1] = 0.5f * (3 * t3 - 5 * t2 + 2);
    w[2] = 0.5f * (-3 * t3 + 4 * t2 + t);
    w[3] = 0.5f * (t3 - t2);
}

// Separable value-noise evaluator over the padded domain. Domain pixel p
// maps to screen coordinate p - kPad. Rows of the lattice are first
// interpolated horizontally for every column (a handful of rows, since the
// cells are large), so each pixel costs four multiply-adds.
class Noise {
public:
    // cell is in screen pixels; internally in working pixels.
    void init(uint32_t seed, float cell, float* rows /* PW * maxRows */) {
        cell = cell / kScale;
        cell_ = cell;
        iy0_ = (int)floorf(-kPad / cell) - 1;
        int iy1 = (int)floorf((PH - 1 - kPad) / cell) + 2;
        rows_ = rows;
        for (int iy = iy0_; iy <= iy1; iy++) {
            float* r = rows_ + (iy - iy0_) * PW;
            for (int p = 0; p < PW; p++) {
                float u = (p - kPad) / cell;
                int ix = (int)floorf(u);
                float w[4];
                cubicWeights(u - ix, w);
                r[p] = w[0] * lattice(seed, ix - 1, iy) + w[1] * lattice(seed, ix, iy)
                     + w[2] * lattice(seed, ix + 1, iy) + w[3] * lattice(seed, ix + 2, iy);
            }
        }
    }
    // Prepare the vertical weights for domain row q.
    void row(int q) {
        float v = (q - kPad) / cell_;
        int iy = (int)floorf(v);
        cubicWeights(v - iy, w_);
        base_ = rows_ + (iy - 1 - iy0_) * PW;
    }
    float at(int p) const {
        return w_[0] * base_[p] + w_[1] * base_[p + PW] + w_[2] * base_[p + 2 * PW]
             + w_[3] * base_[p + 3 * PW];
    }
    static int maxRows(float cell) { return (int)(PH * kScale / cell) + 5; }

private:
    float cell_ = 1;
    int iy0_ = 0;
    float* rows_ = nullptr;
    const float* base_ = nullptr;
    float w_[4] = {};
};

// 1/sqrt(x) by the bit-trick estimate plus two Newton steps (relative error
// ~5e-6). The ESP32-S3 FPU has no divide or square root instruction, so
// this is several times faster than 1.0f / sqrtf(x).
inline float rsqrt(float x) {
    uint32_t i;
    memcpy(&i, &x, 4);
    i = 0x5F3759DFu - (i >> 1);
    float y;
    memcpy(&y, &i, 4);
    const float hx = 0.5f * x;
    y = y * (1.5f - hx * y * y);
    y = y * (1.5f - hx * y * y);
    return y;
}

// In-place running-sum box blur of n samples (stride 1) with edge clamping.
void boxLine(float* line, float* tmp, int n, int width) {
    const int r = width / 2;
    const float inv = 1.0f / width;
    float sum = line[0] * (r + 1);
    for (int i = 1; i <= r; i++) sum += line[i < n ? i : n - 1];
    for (int i = 0; i < n; i++) {
        tmp[i] = sum * inv;
        int add = i + r + 1, sub = i - r;
        sum += line[add < n ? add : n - 1] - line[sub > 0 ? sub : 0];
    }
    memcpy(line, tmp, n * sizeof(float));
}

// Vertical box blur of a PW x PH grid from src into dst with edge
// clamping, keeping one running sum per column in colsum (PW floats).
void boxColumns(const float* src, float* dst, float* colsum, int width) {
    const int r = width / 2;
    const float inv = 1.0f / width;
    for (int p = 0; p < PW; p++) colsum[p] = src[p] * (r + 1);
    for (int i = 1; i <= r; i++) {
        const float* row = src + (size_t)(i < PH ? i : PH - 1) * PW;
        for (int p = 0; p < PW; p++) colsum[p] += row[p];
    }
    for (int q = 0; q < PH; q++) {
        float* out = dst + (size_t)q * PW;
        for (int p = 0; p < PW; p++) out[p] = colsum[p] * inv;
        const int add = q + r + 1, sub = q - r;
        const float* ra = src + (size_t)(add < PH ? add : PH - 1) * PW;
        const float* rs = src + (size_t)(sub > 0 ? sub : 0) * PW;
        for (int p = 0; p < PW; p++) colsum[p] += ra[p] - rs[p];
    }
}

}  // namespace

void setSeed(uint32_t seed) { s_seed = seed; }
uint32_t seed() { return s_seed; }

void generate(uint32_t* out, float* scratch, void (*mark)(int step)) {
    auto done = [mark](int step) { if (mark) mark(step); };
    float* acc = scratch;                        // PW * PH
    float* warped = scratch + (size_t)PW * PH;   // PW * PH
    float* tmp = warped + (size_t)PW * PH;       // max(PW, PH)
    // The noise layers' lattice rows borrow `out` (W * H words) until
    // step 5 writes the result.
    float* rows = reinterpret_cast<float*>(out);
    auto nextRows = [&rows](float cell) {
        float* r = rows;
        rows += (size_t)Noise::maxRows(cell) * PW;
        return r;
    };

    // 1. Octave sum, all octaves in one pass over the grid.
    constexpr int kOct = sizeof(kOctaves) / sizeof(kOctaves[0]);
    Noise oct[kOct];
    for (int i = 0; i < kOct; i++) oct[i].init(s_seed + i, kOctaves[i].cell, nextRows(kOctaves[i].cell));
    for (int q = 0; q < PH; q++) {
        for (Noise& n : oct) n.row(q);
        float* dst = acc + (size_t)q * PW;
        for (int p = 0; p < PW; p++) {
            float v = 0;
            for (int i = 0; i < kOct; i++) v += kOctaves[i].amp * oct[i].at(p);
            dst[p] = v;
        }
    }
    done(1);

    // 2. Domain warp into `warped`.
    Noise nx, ny;
    nx.init(s_seed + 50, kWarpCell, nextRows(kWarpCell));
    ny.init(s_seed + 60, kWarpCell, nextRows(kWarpCell));
    const float amp = kWarp / kScale, half = amp * 0.5f;
    for (int q = 0; q < PH; q++) {
        nx.row(q);
        ny.row(q);
        float* dst = warped + (size_t)q * PW;
        for (int p = 0; p < PW; p++) {
            float sx = p + nx.at(p) * amp - half;
            float sy = q + ny.at(p) * amp - half;
            // Only the outer kWarp/2 screen pixels of padding clamp; the
            // blur reaches ~6 working pixels, so the visible window never
            // sees a clamped sample.
            if (sx < 0) sx = 0; else if (sx > PW - 1.001f) sx = PW - 1.001f;
            if (sy < 0) sy = 0; else if (sy > PH - 1.001f) sy = PH - 1.001f;
            int x0 = (int)sx, y0 = (int)sy;
            float fx = sx - x0, fy = sy - y0;
            const float* a = acc + (size_t)y0 * PW + x0;
            float top = a[0] + (a[1] - a[0]) * fx;
            float bot = a[PW] + (a[PW + 1] - a[PW]) * fx;
            dst[p] = top + (bot - top) * fy;
        }
    }

    done(2);

    // 3. Blur: box passes along each row in place, then vertical passes
    // that walk the grid row by row with a running column sum, alternating
    // between the two buffers (sequential access suits the PSRAM cache).
    for (int q = 0; q < PH; q++)
        for (int w : kBoxes) boxLine(warped + (size_t)q * PW, tmp, PW, w);
    float* src = warped;
    float* dstBuf = acc;
    for (int w : kBoxes) {
        boxColumns(src, dstBuf, tmp, w);
        float* t = src; src = dstBuf; dstBuf = t;
    }
    // `src` now holds the blurred field; `dstBuf` is free.
    float* blurred = src;
    float* hf = dstBuf;
    done(3);

    // 4. Normalise the working samples the visible window reads (one ring
    // beyond it) to 0..kLevels*4096 - 1 into `hf`, then pack height and
    // inverse slope at working resolution over the blurred buffer.
    constexpr int q0 = kPad - 1, q1 = kPad + H / kScale;
    constexpr int p0 = kPad - 1, p1 = kPad + W / kScale;
    float lo = 1e30f, hi = -1e30f;
    for (int q = q0; q <= q1; q++)
        for (int p = p0; p <= p1; p++) {
            float v = blurred[(size_t)q * PW + p];
            if (v < lo) lo = v;
            if (v > hi) hi = v;
        }
    const float scale = hi > lo ? (float)(kLevels * 4096 - 1) / (hi - lo) : 0.0f;
    for (int q = q0 - 1; q <= q1 + 1; q++)
        for (int p = p0 - 1; p <= p1 + 1; p++) {
            size_t k = (size_t)q * PW + p;
            hf[k] = (blurred[k] - lo) * scale;
        }
    uint32_t* hi32 = reinterpret_cast<uint32_t*>(blurred);
    // Pack: low 16 = height, high 16 = inverse slope, at working resolution.
    for (int q = q0; q <= q1; q++)
        for (int p = p0; p <= p1; p++) {
            size_t k = (size_t)q * PW + p;
            // Central differences in height units per screen pixel.
            float gx = (hf[k + 1] - hf[k - 1]) * (0.5f / kScale);
            float gy = (hf[k + PW] - hf[k - PW]) * (0.5f / kScale);
            float g2 = gx * gx + gy * gy;
            uint32_t inv = 65535;
            if (g2 > 1.0f) {
                // Signed conversions: the FPU truncates to int32 in one
                // instruction, unsigned ones go through a library call.
                int32_t iv = (int32_t)(65536.0f * rsqrt(g2) + 0.5f);
                inv = iv > 65535 ? 65535 : (uint32_t)iv;
            }
            int32_t h = (int32_t)(hf[k] + 0.5f);
            uint32_t hv = h <= 0 ? 0 : (h > 65535 ? 65535 : (uint32_t)h);
            hi32[k] = hv | (inv << 16);
        }
    done(4);

    // 5. Bilinear upsample of both channels to W x H in fixed point
    // (8-bit weights; 65535 * 256 * 256 still fits in 32 bits).
    uint16_t x0s[W];
    uint8_t fxs[W];
    for (int x = 0; x < W; x++) {
        int u = ((2 * x + 1) * 256) / (2 * kScale) - 128 + kPad * 256;
        x0s[x] = (uint16_t)(u >> 8);
        fxs[x] = (uint8_t)(u & 255);
    }
    for (int y = 0; y < H; y++) {
        int v = ((2 * y + 1) * 256) / (2 * kScale) - 128 + kPad * 256;
        const uint32_t fy = v & 255;
        const uint32_t* r0 = hi32 + (size_t)(v >> 8) * PW;
        const uint32_t* r1 = r0 + PW;
        uint32_t* dst = out + (size_t)y * W;
        for (int x = 0; x < W; x++) {
            const uint32_t fx = fxs[x], gx = 256 - fx;
            const uint32_t a = r0[x0s[x]], b = r0[x0s[x] + 1];
            const uint32_t c = r1[x0s[x]], d = r1[x0s[x] + 1];
            uint32_t topH = (a & 0xFFFF) * gx + (b & 0xFFFF) * fx;
            uint32_t botH = (c & 0xFFFF) * gx + (d & 0xFFFF) * fx;
            uint32_t topI = (a >> 16) * gx + (b >> 16) * fx;
            uint32_t botI = (c >> 16) * gx + (d >> 16) * fx;
            uint32_t h = (topH * (256 - fy) + botH * fy + 32768) >> 16;
            uint32_t inv = (topI * (256 - fy) + botI * fy + 32768) >> 16;
            dst[x] = h | (inv << 16);
        }
    }
    done(5);
}

}  // namespace contour_field
