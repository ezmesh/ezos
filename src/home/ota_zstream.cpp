#include "ota_zstream.h"

#include <cstdlib>
#include <cstring>

namespace homeota {

bool ZStream::alloc() {
    release();
    inf_ = (tinfl_decompressor*)malloc(sizeof(tinfl_decompressor));
    dict_ = (uint8_t*)malloc(kDictSize);
    if (!inf_ || !dict_) {
        release();
        return false;
    }
    return true;
}

bool ZStream::allocSnapshot() {
    if (!inf_) return false;
    snapInf_ = (tinfl_decompressor*)malloc(sizeof(tinfl_decompressor));
    snapDict_ = (uint8_t*)malloc(kDictSize);
    if (!snapInf_ || !snapDict_) {
        free(snapInf_);
        free(snapDict_);
        snapInf_ = nullptr;
        snapDict_ = nullptr;
        return false;
    }
    return true;
}

void ZStream::release() {
    free(inf_);
    free(dict_);
    free(snapInf_);
    free(snapDict_);
    inf_ = nullptr;
    dict_ = nullptr;
    snapInf_ = nullptr;
    snapDict_ = nullptr;
    snapValid_ = false;
}

void ZStream::reset(uint32_t expectedOut) {
    tinfl_init(inf_);
    dictOfs_ = 0;
    zOff_ = 0;
    outOff_ = 0;
    expected_ = expectedOut;
    done_ = false;
    snapValid_ = false;
}

ZStream::Result ZStream::feed(const uint8_t* in, size_t n, Sink sink, void* ctx) {
    if (done_) return n ? Result::kTrailing : Result::kDone;
    size_t left = n;
    for (;;) {
        size_t inN = left;
        size_t outN = kDictSize - dictOfs_;
        tinfl_status st = tinfl_decompress(inf_, in, &inN, dict_, dict_ + dictOfs_, &outN,
                                           TINFL_FLAG_PARSE_ZLIB_HEADER | TINFL_FLAG_HAS_MORE_INPUT);
        in += inN;
        left -= inN;
        zOff_ += inN;
        if (outN > 0) {
            if (outN > expected_ - outOff_) return Result::kTooLong;
            if (!sink(ctx, outOff_, dict_ + dictOfs_, outN)) return Result::kSinkFailed;
            outOff_ += outN;
            dictOfs_ = (dictOfs_ + outN) & (kDictSize - 1);
        }
        if (st == TINFL_STATUS_DONE) {
            done_ = true;
            return left ? Result::kTrailing : Result::kDone;
        }
        if (st < 0) return Result::kCorrupt;
        if (st == TINFL_STATUS_NEEDS_MORE_INPUT && left == 0) return Result::kMore;
        // TINFL_STATUS_HAS_MORE_OUTPUT: the window is full, drain it again.
    }
}

void ZStream::snapshot() {
    if (!snapInf_ || done_) return;
    memcpy(snapInf_, inf_, sizeof(tinfl_decompressor));
    memcpy(snapDict_, dict_, kDictSize);
    snapDictOfs_ = dictOfs_;
    snapZOff_ = zOff_;
    snapOutOff_ = outOff_;
    snapValid_ = true;
}

bool ZStream::restore() {
    if (!snapValid_) return false;
    memcpy(inf_, snapInf_, sizeof(tinfl_decompressor));
    memcpy(dict_, snapDict_, kDictSize);
    dictOfs_ = snapDictOfs_;
    zOff_ = snapZOff_;
    outOff_ = snapOutOff_;
    done_ = false;
    return true;
}

}  // namespace homeota
