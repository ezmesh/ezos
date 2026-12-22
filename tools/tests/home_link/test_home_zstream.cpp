// Host test for the home-node compressed OTA stream (src/home/ota_zstream.cpp):
// inflating in random-sized chunks, snapshot/restore after a dropped
// connection (with rewritten bytes landing on identical contents), restart
// without a snapshot, and corrupt / oversized / trailing input.
// Run via tools/tests/home_link/run.sh, which links miniz.c for tinfl and
// uses system zlib to produce the compressed reference stream.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <zlib.h>

#include "home/ota_zstream.h"

using namespace homeota;

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { std::printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

struct Flash {
    std::vector<uint8_t> img;
    std::vector<uint8_t> written;  // 1 once an offset has been written
    size_t rewrites = 0;
    bool mismatch = false;
    bool failAt = false;
    uint32_t failOff = 0;
};

static bool sink(void* ctx, uint32_t off, const uint8_t* p, size_t n) {
    Flash* f = (Flash*)ctx;
    if (f->failAt && off <= f->failOff && f->failOff < off + n) return false;
    for (size_t i = 0; i < n; i++) {
        if (f->written[off + i]) {
            f->rewrites++;
            if (f->img[off + i] != p[i]) f->mismatch = true;
        }
        f->img[off + i] = p[i];
        f->written[off + i] = 1;
    }
    return true;
}

// Semi-compressible data roughly like a firmware image.
static std::vector<uint8_t> makeImage(size_t n, unsigned seed) {
    std::vector<uint8_t> v(n);
    srand(seed);
    for (size_t i = 0; i < n; i++) {
        v[i] = (i % 97 < 60) ? (uint8_t)(i * 7 + (i >> 9)) : (uint8_t)(rand() & 0xFF);
    }
    return v;
}

static std::vector<uint8_t> deflate9(const std::vector<uint8_t>& in) {
    uLongf n = compressBound(in.size());
    std::vector<uint8_t> out(n);
    compress2(out.data(), &n, in.data(), in.size(), 9);
    out.resize(n);
    return out;
}

static Flash newFlash(size_t n) {
    Flash f;
    f.img.assign(n, 0xFF);
    f.written.assign(n, 0);
    return f;
}

int main() {
    const size_t kImg = 600 * 1024;
    std::vector<uint8_t> img = makeImage(kImg, 1);
    std::vector<uint8_t> z = deflate9(img);

    ZStream zs;
    CHECK(zs.alloc());
    CHECK(zs.allocSnapshot());
    CHECK(ZStream::workBytes() > ZStream::kDictSize);

    // Whole stream in uneven chunks.
    {
        Flash f = newFlash(kImg);
        zs.reset(kImg);
        size_t pos = 0;
        ZStream::Result r = ZStream::Result::kMore;
        srand(7);
        while (pos < z.size() && r == ZStream::Result::kMore) {
            size_t n = 1 + rand() % 3000;
            if (n > z.size() - pos) n = z.size() - pos;
            r = zs.feed(z.data() + pos, n, sink, &f);
            pos += n;
        }
        CHECK(r == ZStream::Result::kDone);
        CHECK(zs.zOffset() == z.size());
        CHECK(zs.outOffset() == kImg);
        CHECK(f.img == img);
        CHECK(f.rewrites == 0);
    }

    // Drops with snapshots: rewind, refeed from the snapshot offset.
    {
        Flash f = newFlash(kImg);
        zs.reset(kImg);
        size_t pos = 0;
        int drops = 0;
        ZStream::Result r = ZStream::Result::kMore;
        while (r != ZStream::Result::kDone) {
            size_t n = 2048;
            if (n > z.size() - pos) n = z.size() - pos;
            r = zs.feed(z.data() + pos, n, sink, &f);
            CHECK(r == ZStream::Result::kMore || r == ZStream::Result::kDone);
            if (r != ZStream::Result::kMore && r != ZStream::Result::kDone) break;
            pos += n;
            if (zs.zOffset() - zs.snapshotZOffset() >= 64 * 1024) zs.snapshot();
            // Connection drops part way through a later chunk.
            if (r == ZStream::Result::kMore && pos > 100000 && drops < 3 && pos % 3 == 0) {
                drops++;
                CHECK(zs.restore());
                CHECK(zs.zOffset() == zs.snapshotZOffset());
                pos = zs.zOffset();
            }
        }
        CHECK(drops == 3);
        CHECK(f.img == img);
        CHECK(f.rewrites > 0);
        CHECK(!f.mismatch);
    }

    // No snapshot: restore fails, reset starts again from 0.
    {
        Flash f = newFlash(kImg);
        zs.reset(kImg);
        CHECK(!zs.restore());
        CHECK(zs.feed(z.data(), 5000, sink, &f) == ZStream::Result::kMore);
        zs.reset(kImg);
        CHECK(zs.zOffset() == 0 && zs.outOffset() == 0);
        CHECK(zs.feed(z.data(), z.size(), sink, &f) == ZStream::Result::kDone);
        CHECK(f.img == img);
        CHECK(!f.mismatch);
    }

    // Corrupt input.
    {
        Flash f = newFlash(kImg);
        std::vector<uint8_t> bad = z;
        for (size_t i = 200; i < 260; i++) bad[i] ^= 0x5A;
        zs.reset(kImg);
        // Garbage may decode as a bad block, an overrun or early end.
        ZStream::Result r = zs.feed(bad.data(), bad.size(), sink, &f);
        CHECK(r != ZStream::Result::kDone && r != ZStream::Result::kMore);
        // Bad Adler-32 only.
        bad = z;
        bad[bad.size() - 1] ^= 1;
        f = newFlash(kImg);
        zs.reset(kImg);
        CHECK(zs.feed(bad.data(), bad.size(), sink, &f) == ZStream::Result::kCorrupt);
    }

    // Inflates past the expected size.
    {
        Flash f = newFlash(kImg);
        zs.reset(kImg - 1000);
        CHECK(zs.feed(z.data(), z.size(), sink, &f) == ZStream::Result::kTooLong);
    }

    // Bytes after the end of the stream.
    {
        Flash f = newFlash(kImg);
        std::vector<uint8_t> extra = z;
        extra.push_back(0);
        zs.reset(kImg);
        CHECK(zs.feed(extra.data(), extra.size(), sink, &f) == ZStream::Result::kTrailing);
        zs.reset(kImg);
        CHECK(zs.feed(z.data(), z.size(), sink, &f) == ZStream::Result::kDone);
        CHECK(zs.feed(z.data(), 1, sink, &f) == ZStream::Result::kTrailing);
    }

    // Flash write failure is reported.
    {
        Flash f = newFlash(kImg);
        f.failAt = true;
        f.failOff = 300000;
        zs.reset(kImg);
        CHECK(zs.feed(z.data(), z.size(), sink, &f) == ZStream::Result::kSinkFailed);
    }

    zs.release();
    CHECK(!zs.canSnapshot());
    if (g_fail) {
        std::printf("home zstream tests: %d failure(s)\n", g_fail);
        return 1;
    }
    std::printf("home zstream tests: ok\n");
    return 0;
}
