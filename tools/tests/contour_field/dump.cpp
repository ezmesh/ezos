// Host build of the boot-time contour field generator. Writes the 320x240
// field (uint32 LE per pixel, low 16 = height, high 16 = inverse slope) to
// argv[1] and prints the generation time. compare.py renders it.
#include "../../../src/hardware/contour_field.h"

#include <chrono>
#include <cstdio>
#include <vector>

int main(int argc, char** argv) {
    using namespace contour_field;
    std::vector<uint32_t> out(W * H);
    std::vector<float> scratch(kScratchFloats);
    auto t0 = std::chrono::steady_clock::now();
    generate(out.data(), scratch.data());
    auto us = std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now() - t0).count();
    // Determinism: a second run must give identical words.
    std::vector<uint32_t> again(W * H);
    generate(again.data(), scratch.data());
    if (again != out) { fprintf(stderr, "non-deterministic output\n"); return 1; }
    if (argc > 1) {
        FILE* f = fopen(argv[1], "wb");
        if (!f) return 1;
        fwrite(out.data(), 4, out.size(), f);
        fclose(f);
    }
    printf("contour field generated in %lld us\n", (long long)us);
    return 0;
}
