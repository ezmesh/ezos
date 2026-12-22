// Push-to-talk receive path (#260): jitter buffer + 16 kHz -> 44.1 kHz
// resampler feeding the shared speaker task in audio_bindings.cpp.
//
// The Lua service decodes nothing itself: it hands each received ADPCM
// frame with its sequence number to push_frame(). Frames are decoded into
// a PCM ring; the speaker task pulls through render(). Playback starts
// once kPrebufferMs is buffered and pauses again (re-prebuffers) on an
// underrun, so network jitter shows up as a short gap, not as clicks.
//
// All state is guarded by one spinlock; push_frame runs on the Lua task,
// render on the audio task.

#pragma once

#include <stdint.h>
#include <stddef.h>

namespace ezos {
namespace voice {

static constexpr uint32_t kRate = 16000;
static constexpr uint32_t kPrebufferMs = 160;
static constexpr uint32_t kMaxBufferMs = 500;   // older audio is dropped
static constexpr uint16_t kMaxConcealFrames = 4;

struct Stats {
    uint32_t frames, lost, late, underruns, dropped_ms, buffered_ms;
    bool playing;
};

// Decode and queue one frame. Returns false when it was dropped as late
// or malformed. A gap of up to kMaxConcealFrames is filled with silence
// so later audio keeps its timing; larger gaps resynchronise.
bool push_frame(uint16_t seq, const uint8_t* data, size_t len);

// Fill `out` with n samples at `out_rate`, scaled by volume (0..100).
// Returns false once the stream has ended and the buffer is empty (the
// caller may then park).
bool render(int16_t* out, size_t n, uint32_t out_rate, uint8_t volume);

// Mark the talk spurt finished: the rest of the buffer plays out, even
// below the prebuffer threshold.
void end_spurt();
// Drop everything and stop playback.
void reset();
bool active();
Stats stats();
void reset_stats();

}  // namespace voice
}  // namespace ezos
