// Streaming zlib inflater with resume snapshots for the home-node OTA
// (home_ota.cpp). Pure C++ on top of miniz's tinfl (the ESP32-S3 ROM copy
// on the device, miniz.c on the host test in tools/tests/home_link/).
//
// Memory: the decoder state (~11 KB) plus the 32 KB back-reference window
// are heap blocks of their own. The Heltec V3 has no PSRAM, so they come
// out of the same internal RAM as TLS; home_ota.cpp checks what is left
// before choosing this path. A snapshot doubles both.
//
// Resume: inflation cannot restart at an arbitrary compressed offset, so
// snapshot() copies the decoder, the window and both offsets. After a
// dropped connection restore() rewinds to it; the caller re-requests the
// compressed stream from zOffset() and rewrites the inflated bytes from
// outOffset() on (identical contents, which NOR flash accepts).
#pragma once

#include <cstddef>
#include <cstdint>

#include "miniz.h"

namespace homeota {

class ZStream {
public:
    // Receives inflated bytes that belong at image offset `off`.
    using Sink = bool (*)(void* ctx, uint32_t off, const uint8_t* p, size_t n);

    enum class Result {
        kMore,        // all input consumed, stream not finished
        kDone,        // zlib stream (and Adler-32) complete
        kSinkFailed,  // the sink returned false
        kCorrupt,     // tinfl reported an error
        kTrailing,    // bytes after the end of the zlib stream
        kTooLong,     // inflates to more than the expected size
    };

    static constexpr size_t kDictSize = TINFL_LZ_DICT_SIZE;
    static size_t workBytes() { return sizeof(tinfl_decompressor) + kDictSize; }

    ZStream() = default;
    ~ZStream() { release(); }
    ZStream(const ZStream&) = delete;
    ZStream& operator=(const ZStream&) = delete;

    // Allocates the working buffers. Returns false (holding nothing) on
    // out of memory. allocSnapshot() adds the snapshot copies; on failure
    // the stream still works without resume.
    bool alloc();
    bool allocSnapshot();
    void release();
    bool canSnapshot() const { return snapInf_ != nullptr; }

    // Starts over at compressed and image offset 0.
    void reset(uint32_t expectedOut);

    // Inflates n compressed bytes, handing output to sink.
    Result feed(const uint8_t* in, size_t n, Sink sink, void* ctx);

    // Copies the state between two feed() calls. No-op without buffers.
    void snapshot();
    // Rewinds to the last snapshot; false if there is none.
    bool restore();
    void dropSnapshot() { snapValid_ = false; }

    bool hasSnapshot() const { return snapValid_; }
    uint32_t zOffset() const { return zOff_; }
    uint32_t outOffset() const { return outOff_; }
    uint32_t snapshotZOffset() const { return snapValid_ ? snapZOff_ : 0; }
    bool done() const { return done_; }

private:
    tinfl_decompressor* inf_ = nullptr;
    uint8_t* dict_ = nullptr;
    size_t dictOfs_ = 0;
    uint32_t zOff_ = 0;
    uint32_t outOff_ = 0;
    uint32_t expected_ = 0;
    bool done_ = false;

    tinfl_decompressor* snapInf_ = nullptr;
    uint8_t* snapDict_ = nullptr;
    size_t snapDictOfs_ = 0;
    uint32_t snapZOff_ = 0;
    uint32_t snapOutOff_ = 0;
    bool snapValid_ = false;
};

}  // namespace homeota
