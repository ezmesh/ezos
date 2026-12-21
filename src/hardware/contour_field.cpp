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
constexpr uint32_t kWarpSeedX = kSeed + 50;
constexpr uint32_t kWarpSeedY = kSeed + 60;
// Box widths whose three-pass convolution approximates a Gaussian with
// sigma 4 (the "boxes for Gauss" construction gives 7, 7, 9: sigma 3.8).
constexpr int kBoxes[] = {7, 7, 9};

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
    void init(uint32_t seed, float cell, float* rows /* PW * kMaxRows */) {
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
    static int maxRows(float cell) { return (int)(PH / cell) + 5; }

private:
    float cell_ = 1;
    int iy0_ = 0;
    float* rows_ = nullptr;
    const float* base_ = nullptr;
    float w_[4] = {};
};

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

}  // namespace

void generate(uint32_t* out, float* scratch) {
    float* acc = scratch;                       // PW * PH
    float* warped = scratch + (size_t)PW * PH;  // PW * PH
    float* line = warped + (size_t)PW * PH;     // max(PW, PH)
    float* tmp = line + (PW > PH ? PW : PH);    // max(PW, PH)
    // The octaves' lattice rows use `warped` as scratch until step 2.
    float* rowsA = warped;

    // 1. Octave sum.
    memset(acc, 0, sizeof(float) * PW * PH);
    uint32_t i = 0;
    for (const Octave& o : kOctaves) {
        Noise n;
        n.init(kSeed + i++, o.cell, rowsA);
        for (int q = 0; q < PH; q++) {
            n.row(q);
            float* dst = acc + (size_t)q * PW;
            for (int p = 0; p < PW; p++) dst[p] += o.amp * n.at(p);
        }
    }

    // 2. Domain warp into `warped`. The warp layers' lattice rows go in
    // `out`, which is unused until step 4.
    Noise nx, ny;
    float* rowsW = reinterpret_cast<float*>(out);
    const int wr = Noise::maxRows(kWarpCell);
    nx.init(kWarpSeedX, kWarpCell, rowsW);
    ny.init(kWarpSeedY, kWarpCell, rowsW + (size_t)wr * PW);
    const float half = kWarp * 0.5f;
    for (int q = 0; q < PH; q++) {
        nx.row(q);
        ny.row(q);
        float* dst = warped + (size_t)q * PW;
        for (int p = 0; p < PW; p++) {
            float sx = p + nx.at(p) * kWarp - half;
            float sy = q + ny.at(p) * kWarp - half;
            // Only the outer kWarp/2 pixels of padding clamp; the blur
            // below reaches 12 px, so the visible window never sees it.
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

    // 3. Blur: three box passes along rows, then along columns.
    for (int q = 0; q < PH; q++)
        for (int w : kBoxes) boxLine(warped + (size_t)q * PW, tmp, PW, w);
    for (int p = 0; p < PW; p++) {
        for (int q = 0; q < PH; q++) line[q] = warped[(size_t)q * PW + p];
        for (int w : kBoxes) boxLine(line, tmp, PH, w);
        for (int q = 0; q < PH; q++) warped[(size_t)q * PW + p] = line[q];
    }

    // 4. Normalise the visible window to 0..kLevels*4096 (clamped to 16 bits).
    float lo = 1e30f, hi = -1e30f;
    for (int y = 0; y < H; y++) {
        const float* s = warped + (size_t)(y + kPad) * PW + kPad;
        for (int x = 0; x < W; x++) {
            if (s[x] < lo) lo = s[x];
            if (s[x] > hi) hi = s[x];
        }
    }
    const float scale = hi > lo ? (float)(kLevels * 4096) / (hi - lo) : 0.0f;
    for (int y = 0; y < H; y++) {
        const float* s = warped + (size_t)(y + kPad) * PW + kPad;
        for (int x = 0; x < W; x++) {
            int32_t h = (int32_t)floorf((s[x] - lo) * scale + 0.5f);
            out[y * W + x] = (uint32_t)(h > 65535 ? 65535 : h);
        }
    }

    // 5. Inverse slope from central differences (edge pixels repeat).
    for (int y = 0; y < H; y++) {
        const uint32_t* row = out + y * W;
        const uint32_t* up = out + (y > 0 ? y - 1 : 0) * W;
        const uint32_t* dn = out + (y < H - 1 ? y + 1 : H - 1) * W;
        for (int x = 0; x < W; x++) {
            float gx = ((int32_t)(row[x < W - 1 ? x + 1 : x] & 0xFFFF)
                      - (int32_t)(row[x > 0 ? x - 1 : 0] & 0xFFFF)) * 0.5f;
            float gy = ((int32_t)(dn[x] & 0xFFFF) - (int32_t)(up[x] & 0xFFFF)) * 0.5f;
            float g = sqrtf(gx * gx + gy * gy);
            if (g < 1.0f) g = 1.0f;
            uint32_t inv = (uint32_t)floorf(65536.0f / g + 0.5f);
            if (inv > 65535) inv = 65535;
            out[y * W + x] = (out[y * W + x] & 0xFFFF) | (inv << 16);
        }
    }
}

}  // namespace contour_field
