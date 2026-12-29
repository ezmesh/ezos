// Host test for src/audio/adpcm.h: round-trip SNR of a tone and frame
// independence (each frame decodes on its own). Build + run: run.sh.
#include "../../../src/audio/adpcm.h"
#include <cmath>
#include <cstdio>
#include <vector>

using namespace ezos;

int main() {
    const int N = 640, FRAMES = 25;
    std::vector<int16_t> in(N * FRAMES), out(N * FRAMES);
    for (int i = 0; i < N * FRAMES; ++i)
        in[i] = (int16_t)(8000 * std::sin(2 * M_PI * 1000.0 * i / 16000.0));
    adpcm::State st;
    std::vector<uint8_t> f(adpcm::frame_bytes(N));
    double sig = 0, err = 0;
    for (int k = 0; k < FRAMES; ++k) {
        size_t len = adpcm::encode(st, &in[k * N], N, f.data());
        if (len != 323) { printf("FAIL len %zu\n", len); return 1; }
        if (adpcm::decode(f.data(), len, &out[k * N], N) != (size_t)N) { printf("FAIL n\n"); return 1; }
    }
    for (int i = N; i < N * FRAMES; ++i) {
        sig += (double)in[i] * in[i];
        err += (double)(in[i] - out[i]) * (in[i] - out[i]);
    }
    double snr = 10 * std::log10(sig / err);
    printf("snr %.1f dB\n", snr);
    if (snr < 20) { printf("FAIL snr\n"); return 1; }
    uint8_t bad[5] = {0, 0, 200, 0xFF, 0x77};   // index out of range is clamped
    int16_t o[4];
    if (adpcm::decode(bad, 5, o, 4) != 4 || adpcm::decode(bad, 2, o, 4) != 0) { printf("FAIL bad\n"); return 1; }
    printf("PASS\n");
    return 0;
}
