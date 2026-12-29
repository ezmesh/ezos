// ez.audio module bindings
// Provides audio/tone generation functions using I2S

#include "../lua_bindings.h"
#include "../../config.h"
#include "../../audio/synth.h"
#include "../../audio/mic.h"
#include "../../audio/voice.h"
#include "../../audio/adpcm.h"
#include "bus_bindings.h"
#include "../../hardware/sd_manager.h"
#include <Arduino.h>
#include <driver/i2s_std.h>
#include <cmath>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <LittleFS.h>
#include <SD.h>
#include "MP3DecoderHelix.h"

// @module ez.audio
// @brief Audio synthesis and playback via I2S DAC
// @description
// Plays audio through the T-Deck speaker via I2S. Supports multiple formats:
// WAV files (PCM, 8/16-bit, mono/stereo), MP3 files (decoded with Helix), and
// raw PCM samples. Also provides tone synthesis for beeps and alerts. Use
// play() for automatic format detection, or play_wav()/play_mp3() directly.
// Audio output is mono at 44100Hz with volume control.
// @end

// I2S configuration
static i2s_chan_handle_t i2sTx = nullptr;  // Speaker TX channel on I2S_NUM_0
static constexpr int SAMPLE_RATE = 44100;
static constexpr int SAMPLE_RATE_PCM = 22050;  // PCM files are at 22050Hz
static constexpr int AMPLITUDE = 16000;

// Audio state
static volatile bool audioRunning = false;
static volatile uint32_t audioFrequency = 440;
static volatile bool i2sInitialized = false;
static volatile uint32_t toneEndTime = 0;
static volatile bool toneHasDuration = false;
static volatile uint8_t audioVolume = 100;  // 0-100 volume level

// What the audio task should be doing each iteration.
// `Off` parks the task; blocking play_wav/play_mp3/play_sample set this so
// the task doesn't race the calling thread on the I2S bus.
enum class AudioMode : uint8_t { Off = 0, Tone = 1, Sample = 2, Synth = 3, Voice = 4 };
static volatile AudioMode audioMode = AudioMode::Off;

// `ensureAudioTask` exposed forward so synth bindings can hand off to
// the same shared task without duplicating the I2S init dance.
extern "C" void ezAudioEnsureTask();

// Mode setters: keep `audioMode` file-static so other TUs can't poke
// it directly, but expose narrow C-linkage shims so the synth bindings
// (and any future audio source) can flip the active source without a
// shared header.
static void audioKick();
extern "C" void ezAudioSetSynthMode() { audioMode = AudioMode::Synth; audioKick(); }
extern "C" void ezAudioSetOffMode()   { audioMode = AudioMode::Off;   }

// Async sample playback state, populated by play_preloaded_async and drained
// by audioTask.
static const int16_t* asyncSampleData = nullptr;
static volatile size_t asyncSampleLen = 0;
static volatile size_t asyncSamplePos = 0;
static volatile uint32_t asyncSampleRate = 22050;
// Guards asyncSampleData/Len/Pos/Rate. The audio task holds it while it
// copies one chunk out of the sample (never across the I2S write), and
// unload() takes it before detaching and freeing a sample, so the task
// can never read a buffer that has been freed.
static SemaphoreHandle_t s_sampleMutex = nullptr;

// The TX channel is only enabled while audio is being written (issue #309,
// step 3): an enabled I2S channel holds an APB_FREQ_MAX power lock, which
// keeps the chip out of light sleep. i2sWrite() enables it on demand; the
// audio task disables it after kI2sIdleMs without writes. s_i2sMutex keeps
// a disable from racing a write from a blocking play_* call.
static SemaphoreHandle_t s_i2sMutex = nullptr;
static volatile bool s_i2sEnabled = false;
static volatile uint32_t s_i2sLastUse = 0;
static constexpr uint32_t kI2sIdleMs = 1000;

static esp_err_t i2sWrite(const void* buf, size_t len, size_t* written, TickType_t timeout) {
    xSemaphoreTake(s_i2sMutex, portMAX_DELAY);
    if (!s_i2sEnabled && i2s_channel_enable(i2sTx) == ESP_OK) s_i2sEnabled = true;
    esp_err_t err = i2s_channel_write(i2sTx, buf, len, written, timeout);
    s_i2sLastUse = millis();
    xSemaphoreGive(s_i2sMutex);
    return err;
}

// For the loop pacer: an enabled channel blocks light sleep, so the long
// sleep waits are pointless while this is true.
bool audioOutputActive() { return s_i2sEnabled; }

// Disable the channel once it has been idle for kI2sIdleMs. Returns true
// when the channel is (now) disabled.
static bool i2sIdleOff() {
    if (!s_i2sEnabled) return true;
    if (millis() - s_i2sLastUse < kI2sIdleMs) return false;
    xSemaphoreTake(s_i2sMutex, portMAX_DELAY);
    if (s_i2sEnabled && millis() - s_i2sLastUse >= kI2sIdleMs) {
        if (i2s_channel_disable(i2sTx) == ESP_OK) s_i2sEnabled = false;
    }
    xSemaphoreGive(s_i2sMutex);
    return !s_i2sEnabled;
}

static TaskHandle_t audioTaskHandle = nullptr;
// Wake the audio task after switching audioMode away from Off: while the
// channel is disabled and the mode is Off it blocks without a timeout.
static void audioKick() {
    if (audioTaskHandle) xTaskNotifyGive(audioTaskHandle);
}

static bool initI2S() {
    if (i2sInitialized) return true;
    if (!s_i2sMutex) s_i2sMutex = xSemaphoreCreateMutex();
    if (!s_sampleMutex) s_sampleMutex = xSemaphoreCreateMutex();

    // auto_clear: feed silence when the DMA ring underruns so a stalled
    // writer produces quiet rather than a looping buzz.
    i2s_chan_config_t chan_cfg = I2S_CHANNEL_DEFAULT_CONFIG(I2S_NUM_0, I2S_ROLE_MASTER);
    chan_cfg.dma_desc_num = 8;
    chan_cfg.dma_frame_num = 256;
    chan_cfg.auto_clear = true;

    esp_err_t err = i2s_new_channel(&chan_cfg, &i2sTx, nullptr);
    if (err != ESP_OK) {
        Serial.printf("[Audio] I2S channel alloc failed: %d\n", err);
        return false;
    }

    // Mono 16-bit Philips I2S. Mono mode duplicates each sample into
    // both slots, which the single-channel class-D amp accepts.
    i2s_std_config_t std_cfg = {
        .clk_cfg = I2S_STD_CLK_DEFAULT_CONFIG(SAMPLE_RATE),
        .slot_cfg = I2S_STD_PHILIPS_SLOT_DEFAULT_CONFIG(I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_MONO),
        .gpio_cfg = {
            .mclk = I2S_GPIO_UNUSED,
            .bclk = (gpio_num_t)I2S_BCK_PIN,
            .ws = (gpio_num_t)I2S_WS_PIN,
            .dout = (gpio_num_t)I2S_DATA_OUT,
            .din = I2S_GPIO_UNUSED,
            .invert_flags = { .mclk_inv = false, .bclk_inv = false, .ws_inv = false },
        },
    };

    err = i2s_channel_init_std_mode(i2sTx, &std_cfg);
    if (err == ESP_OK) err = i2s_channel_enable(i2sTx);
    if (err == ESP_OK) {
        s_i2sEnabled = true;
        s_i2sLastUse = millis();
    }
    if (err != ESP_OK) {
        Serial.printf("[Audio] I2S init failed: %d\n", err);
        i2s_del_channel(i2sTx);
        i2sTx = nullptr;
        return false;
    }

    i2sInitialized = true;
    return true;
}

// Background audio generation task. Dispatches on audioMode so the same
// worker can synthesise a tone (Tone mode) or stream a preloaded sample
// (Sample mode). Blocking play_* functions set mode to Off so they can
// write directly to I2S without racing this task.
static void audioTask(void* param) {
    float phase = 0;
    int16_t samples[256];

    while (true) {
        AudioMode mode = audioMode;

        // End timed tones.
        if (mode == AudioMode::Tone && toneHasDuration && audioRunning
            && millis() >= toneEndTime) {
            audioRunning = false;
            toneHasDuration = false;
        }

        if (mode == AudioMode::Tone && audioRunning) {
            uint32_t freq = audioFrequency;
            float phaseIncrement = 2.0f * M_PI * freq / SAMPLE_RATE;
            float volumeScale = audioVolume / 100.0f;

            for (int i = 0; i < 256; i++) {
                samples[i] = (int16_t)(AMPLITUDE * volumeScale * sinf(phase));
                phase += phaseIncrement;
                if (phase >= 2.0f * M_PI) {
                    phase -= 2.0f * M_PI;
                }
            }

            size_t bytes_written;
            i2sWrite(samples, sizeof(samples), &bytes_written, portMAX_DELAY);
        } else if (mode == AudioMode::Sample) {
            float volumeScale = audioVolume / 100.0f;
            int16_t up[256];
            size_t outBytes = 0;
            bool done = false;

            xSemaphoreTake(s_sampleMutex, portMAX_DELAY);
            if (!asyncSampleData || asyncSamplePos >= asyncSampleLen) {
                done = true;
            } else {
                size_t remain = asyncSampleLen - asyncSamplePos;
                if (asyncSampleRate == SAMPLE_RATE) {
                    size_t chunk = remain < 256 ? remain : 256;
                    for (size_t i = 0; i < chunk; i++) {
                        up[i] = (int16_t)(asyncSampleData[asyncSamplePos + i] * volumeScale);
                    }
                    asyncSamplePos += chunk;
                    outBytes = chunk * 2;
                } else {
                    // 22050Hz source -- duplicate each sample for 2x upsample to 44100Hz.
                    size_t chunk = remain < 128 ? remain : 128;
                    for (size_t i = 0; i < chunk; i++) {
                        int16_t v = (int16_t)(asyncSampleData[asyncSamplePos + i] * volumeScale);
                        up[i * 2] = v;
                        up[i * 2 + 1] = v;
                    }
                    asyncSamplePos += chunk;
                    outBytes = chunk * 4;
                }
            }
            xSemaphoreGive(s_sampleMutex);

            size_t written;
            if (done) {
                if (audioMode == AudioMode::Sample) audioMode = AudioMode::Off;
                memset(up, 0, sizeof(up));
                i2sWrite(up, sizeof(up), &written, 10);
                continue;
            }
            i2sWrite(up, outBytes, &written, portMAX_DELAY);
        } else if (mode == AudioMode::Synth) {
            // Render directly into the I2S DMA chunk and push it.
            // synth::g manages voice state internally; this branch
            // doesn't touch any audio_bindings state.
            synth::g.render(samples, 256);
            size_t written;
            i2sWrite(samples, sizeof(samples), &written, portMAX_DELAY);

            // Auto-park: if every voice has gone Idle since the last
            // buffer (e.g. a one-shot SFX finished its release), drop
            // back to Off so the task isn't burning DMA frames on
            // pure silence. A new ez.synth.note_on will flip mode
            // back to Synth via the bindings.
            if (!synth::g.any_active()) {
                audioMode = AudioMode::Off;
            }
        } else if (mode == AudioMode::Voice) {
            // Push-to-talk playback (audio/voice.cpp). render() returns
            // false once the talk spurt has played out.
            bool more = ezos::voice::render(samples, 256, SAMPLE_RATE, audioVolume);
            size_t written;
            i2sWrite(samples, sizeof(samples), &written, portMAX_DELAY);
            if (!more && audioMode == AudioMode::Voice) audioMode = AudioMode::Off;
        } else {
            // Idle (or a beep between pulses). Poll every 10 ms while the
            // channel is still enabled or a mode is set; once Off with the
            // channel disabled, sleep until audioKick().
            bool off = i2sIdleOff();
            TickType_t wait = (off && audioMode == AudioMode::Off)
                ? portMAX_DELAY : pdMS_TO_TICKS(10);
            ulTaskNotifyTake(pdTRUE, wait);
        }
    }
}

// C-linkage shim used by ez.synth bindings to share the audio task.
// Just forwards to the static helper below; we keep the static one
// because it's how the rest of this file already calls into it.
extern "C" void ezAudioEnsureTask();
static void ensureAudioTask();
extern "C" void ezAudioEnsureTask() { ensureAudioTask(); }

static void ensureAudioTask() {
    if (!initI2S()) return;

    if (audioTaskHandle == nullptr) {
        xTaskCreatePinnedToCore(
            audioTask,
            "lua_audio",
            4096,
            nullptr,
            5,
            &audioTaskHandle,
            1
        );
    }
}

static void stopAudio() {
    audioRunning = false;
    toneHasDuration = false;
    audioMode = AudioMode::Off;
    asyncSamplePos = asyncSampleLen;

    if (i2sInitialized && s_i2sEnabled) {
        int16_t silence[256] = {0};
        size_t bytes_written;
        i2sWrite(silence, sizeof(silence), &bytes_written, 10);
    }
}

// @lua ez.audio.play_tone(frequency, duration_ms) -> boolean
// @brief Play a tone for specified duration
// @description Plays a sine wave tone at the given frequency. The tone plays in
// the background and stops automatically after the duration. Non-blocking, so
// your code continues while the tone plays. Use is_playing() to check status.
// @param frequency Frequency in Hz (20-20000)
// @param duration_ms Duration in milliseconds
// @return true if started successfully
// @example
// -- Play a 440Hz (A4) beep for half a second
// ez.audio.play_tone(440, 500)
// -- Play a higher alert tone
// ez.audio.play_tone(880, 200)
// @end
LUA_FUNCTION(l_audio_play_tone) {
    LUA_CHECK_ARGC(L, 2);
    int frequency = luaL_checkinteger(L, 1);
    int duration = luaL_checkinteger(L, 2);

    if (frequency < 20 || frequency > 20000) {
        lua_pushboolean(L, false);
        return 1;
    }

    ensureAudioTask();

    audioFrequency = frequency;
    toneEndTime = millis() + duration;
    toneHasDuration = true;
    audioRunning = true;
    audioMode = AudioMode::Tone;
    audioKick();

    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.audio.stop()
// @brief Stop audio playback
// @description Immediately stops any playing tone or sample. Also clears any
// pending timed duration, so the audio won't resume.
// @example
// ez.audio.start()  -- Start continuous tone
// ez.system.delay(1000)
// ez.audio.stop()   -- Stop after 1 second
// @end
LUA_FUNCTION(l_audio_stop) {
    stopAudio();
    return 0;
}

// @lua ez.audio.is_playing() -> boolean
// @brief Check if audio is playing
// @description Returns true if a tone or sample is currently playing. Useful for
// waiting until audio completes before starting another sound.
// @return true if playing
// @example
// ez.audio.play_tone(440, 500)
// while ez.audio.is_playing() do
//     ez.system.delay(10)
// end
// print("Tone finished!")
// @end
LUA_FUNCTION(l_audio_is_playing) {
    bool playing = audioRunning || audioMode == AudioMode::Sample;
    lua_pushboolean(L, playing);
    return 1;
}

// @lua ez.audio.beep(count, frequency, on_ms, off_ms)
// @brief Play a series of beeps (blocking)
// @description Plays one or more beeps with configurable timing. This function
// blocks until all beeps complete. Good for alerts and notifications. Parameters
// are constrained to safe ranges (count: 1-10, frequency: 100-5000Hz, timing: 10-500ms).
// @param count Number of beeps (default 1)
// @param frequency Tone frequency in Hz (default 1000)
// @param on_ms Beep duration in ms (default 100)
// @param off_ms Pause between beeps in ms (default 50)
// @example
// ez.audio.beep()           -- Single default beep
// ez.audio.beep(2)          -- Two beeps
// ez.audio.beep(3, 2000)    -- Three high-pitched beeps
// ez.audio.beep(1, 500, 200, 0)  -- One low 200ms beep
// @end
LUA_FUNCTION(l_audio_beep) {
    int count = luaL_optintegerdefault(L, 1, 1);
    int frequency = luaL_optintegerdefault(L, 2, 1000);
    int onMs = luaL_optintegerdefault(L, 3, 100);
    int offMs = luaL_optintegerdefault(L, 4, 50);

    count = constrain(count, 1, 10);
    frequency = constrain(frequency, 100, 5000);
    onMs = constrain(onMs, 10, 500);
    offMs = constrain(offMs, 10, 500);

    ensureAudioTask();
    audioMode = AudioMode::Tone;
    audioKick();

    for (int i = 0; i < count; i++) {
        audioFrequency = frequency;
        audioRunning = true;
        delay(onMs);
        audioRunning = false;
        if (i < count - 1) {
            delay(offMs);
        }
    }

    // Ensure silence at end
    stopAudio();

    return 0;
}

// @lua ez.audio.set_frequency(frequency) -> boolean
// @brief Set playback frequency for continuous tones
// @description Changes the frequency of the tone generator. If a tone is already
// playing, the frequency changes immediately (smooth transition). Combine with
// start() and stop() for custom tone patterns.
// @param frequency Frequency in Hz (20-20000)
// @return true if valid frequency
// @example
// ez.audio.start()
// for freq = 200, 800, 50 do
//     ez.audio.set_frequency(freq)
//     ez.system.delay(50)
// end
// ez.audio.stop()
// @end
LUA_FUNCTION(l_audio_set_frequency) {
    LUA_CHECK_ARGC(L, 1);
    int frequency = luaL_checkinteger(L, 1);

    if (frequency < 20 || frequency > 20000) {
        lua_pushboolean(L, false);
        return 1;
    }

    audioFrequency = frequency;
    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.audio.start()
// @brief Start continuous tone at current frequency
// @description Starts playing a continuous tone at the current frequency (set via
// set_frequency, default 440Hz). The tone plays until stop() is called. Use this
// with set_frequency() for custom sound effects like sirens or sweeps.
// @example
// ez.audio.set_frequency(1000)
// ez.audio.start()
// -- Tone plays continuously until stopped
// ez.system.delay(2000)
// ez.audio.stop()
// @end
LUA_FUNCTION(l_audio_start) {
    ensureAudioTask();
    toneHasDuration = false;
    audioRunning = true;
    audioMode = AudioMode::Tone;
    audioKick();
    return 0;
}

// @lua ez.audio.set_volume(level)
// @brief Set audio volume level
// @description Sets the master volume for all audio output. Affects both tones
// and samples. The setting persists until changed. Volume 0 is silent, 100 is max.
// @param level Volume level 0-100
// @example
// ez.audio.set_volume(50)  -- Half volume
// ez.audio.beep()
// ez.audio.set_volume(100) -- Full volume
// @end
LUA_FUNCTION(l_audio_set_volume) {
    LUA_CHECK_ARGC(L, 1);
    int level = luaL_checkinteger(L, 1);
    audioVolume = constrain(level, 0, 100);
    return 0;
}

// @lua ez.audio.get_volume() -> integer
// @brief Get current volume level
// @description Returns the current master volume setting. Use this to save/restore
// volume levels or display the current volume in a settings screen.
// @return Volume level 0-100
// @example
// local vol = ez.audio.get_volume()
// print("Current volume:", vol .. "%")
// @end
LUA_FUNCTION(l_audio_get_volume) {
    lua_pushinteger(L, audioVolume);
    return 1;
}

// @lua ez.audio.play_sample(filename) -> boolean
// @brief Play a PCM sample file from LittleFS
// @description Plays a raw PCM audio file from the /sounds/ directory. Files must be
// 16-bit signed, 22050Hz mono format (.pcm extension). The function blocks until
// playback completes. Use for sound effects, alerts, or short audio clips. Convert
// audio files using: ffmpeg -i input.wav -f s16le -ar 22050 -ac 1 output.pcm
// @param filename Path to .pcm file (relative to /sounds/, extension optional)
// @return true if played successfully, false if file not found
// @example
// -- Play a notification sound
// ez.audio.play_sample("notify")
// -- Play with full path
// ez.audio.play_sample("alerts/warning.pcm")
// @end
LUA_FUNCTION(l_audio_play_sample) {
    LUA_CHECK_ARGC(L, 1);
    const char* filename = luaL_checkstring(L, 1);

    if (!initI2S()) {
        lua_pushboolean(L, false);
        return 1;
    }

    // Stop any running audio first
    audioRunning = false;
    audioMode = AudioMode::Off;

    // Build full path
    String path = "/sounds/";
    path += filename;
    if (!path.endsWith(".pcm")) {
        path += ".pcm";
    }

    // Open file
    File file = LittleFS.open(path, "r");
    if (!file) {
        Serial.printf("[Audio] Failed to open: %s\n", path.c_str());
        lua_pushboolean(L, false);
        return 1;
    }

    size_t fileSize = file.size();
    size_t numSamples = fileSize / 2;  // 16-bit samples

    // Read and play in chunks, upsampling 2x (22050 -> 44100)
    int16_t readBuf[128];
    int16_t playBuf[256];  // 2x for upsampling
    float volumeScale = audioVolume / 100.0f;

    while (file.available()) {
        size_t bytesRead = file.read((uint8_t*)readBuf, sizeof(readBuf));
        size_t samplesRead = bytesRead / 2;

        // Upsample 2x and apply volume
        for (size_t i = 0; i < samplesRead; i++) {
            int16_t sample = (int16_t)(readBuf[i] * volumeScale);
            playBuf[i * 2] = sample;
            playBuf[i * 2 + 1] = sample;  // Duplicate for 2x upsampling
        }

        // Write to I2S
        size_t bytesWritten;
        i2sWrite(playBuf, samplesRead * 4, &bytesWritten, portMAX_DELAY);
    }

    file.close();

    // Write silence to flush
    int16_t silence[256] = {0};
    size_t bytesWritten;
    i2sWrite(silence, sizeof(silence), &bytesWritten, 10);

    lua_pushboolean(L, true);
    return 1;
}

// WAV header structure
struct WavHeader {
    char riff[4];           // "RIFF"
    uint32_t fileSize;      // File size - 8
    char wave[4];           // "WAVE"
    char fmt[4];            // "fmt "
    uint32_t fmtSize;       // Format chunk size (16 for PCM)
    uint16_t audioFormat;   // 1 = PCM
    uint16_t numChannels;   // 1 = mono, 2 = stereo
    uint32_t sampleRate;    // Sample rate in Hz
    uint32_t byteRate;      // Bytes per second
    uint16_t blockAlign;    // Bytes per sample frame
    uint16_t bitsPerSample; // Bits per sample
};

// Parse WAV file header and find data chunk
// Holds the shared SD mutex for the rest of a scope when `on` is set.
// Playback and preload from /sd read the card on the Lua task while the
// AsyncIO worker may use it from the other core; every SD access has to
// be serialised through SDManager's lock.
struct SdScopeLock {
    bool on;
    explicit SdScopeLock(bool enable) : on(enable) { if (on) SDManager::lock(); }
    ~SdScopeLock() { if (on) SDManager::unlock(); }
    SdScopeLock(const SdScopeLock&) = delete;
    SdScopeLock& operator=(const SdScopeLock&) = delete;
};

static bool parseWavHeader(File& file, WavHeader& header, uint32_t& dataSize) {
    // Read RIFF header
    if (file.read((uint8_t*)&header, sizeof(WavHeader)) != sizeof(WavHeader)) {
        return false;
    }

    // Verify RIFF/WAVE signature
    if (memcmp(header.riff, "RIFF", 4) != 0 || memcmp(header.wave, "WAVE", 4) != 0) {
        Serial.println("[Audio] Invalid WAV: missing RIFF/WAVE");
        return false;
    }

    // Verify fmt chunk
    if (memcmp(header.fmt, "fmt ", 4) != 0) {
        Serial.println("[Audio] Invalid WAV: missing fmt chunk");
        return false;
    }

    // Only support PCM format
    if (header.audioFormat != 1) {
        Serial.printf("[Audio] Unsupported WAV format: %d (only PCM supported)\n", header.audioFormat);
        return false;
    }

    // Only support 8 or 16 bit samples
    if (header.bitsPerSample != 8 && header.bitsPerSample != 16) {
        Serial.printf("[Audio] Unsupported bits per sample: %d\n", header.bitsPerSample);
        return false;
    }

    // Players divide by the channel count and resample by the rate, so
    // both must be in the range the playback loops are written for.
    if (header.numChannels != 1 && header.numChannels != 2) {
        Serial.printf("[Audio] Unsupported channel count: %u\n", header.numChannels);
        return false;
    }
    if (header.sampleRate < 8000 || header.sampleRate > 96000) {
        Serial.printf("[Audio] Unsupported sample rate: %u\n", (unsigned)header.sampleRate);
        return false;
    }

    // Chunk offsets are checked against the file size so a bogus size can
    // neither seek backwards (wrapping) nor past the end.
    const uint64_t fileSize = file.size();
    if (header.fmtSize < 16 || 20ull + header.fmtSize > fileSize) {
        Serial.println("[Audio] Invalid WAV: bad fmt chunk size");
        return false;
    }
    if (header.fmtSize > 16 && !file.seek(20 + header.fmtSize)) return false;

    // Find data chunk
    char chunkId[4];
    uint32_t chunkSize;
    for (int chunks = 0; chunks < 64 && file.available(); chunks++) {
        if (file.read((uint8_t*)chunkId, 4) != 4) return false;
        if (file.read((uint8_t*)&chunkSize, 4) != 4) return false;

        if (memcmp(chunkId, "data", 4) == 0) {
            uint64_t avail = fileSize - file.position();
            dataSize = chunkSize > avail ? (uint32_t)avail : chunkSize;
            return true;
        }
        // Skip unknown chunks (RIFF pads odd sizes to even).
        uint64_t next = (uint64_t)file.position() + chunkSize + (chunkSize & 1);
        if (next > fileSize || !file.seek((uint32_t)next)) break;
    }

    Serial.println("[Audio] Invalid WAV: no data chunk found");
    return false;
}

// @lua ez.audio.play_wav(filename) -> boolean
// @brief Play a WAV audio file
// @description Plays a WAV file from the /sounds/ directory or SD card. Supports
// PCM format with 8 or 16 bit samples, mono or stereo, at any sample rate (resampled
// to 44100Hz). This function blocks until playback completes. WAV is ideal for
// short sound effects and UI feedback.
// @param filename Path to .wav file (relative to /sounds/ for LittleFS, or full path starting with /sd/ for SD card)
// @return true if played successfully, false on error
// @example
// -- Play from internal storage
// ez.audio.play_wav("click.wav")
// -- Play from SD card
// ez.audio.play_wav("/sd/music/song.wav")
// @end
LUA_FUNCTION(l_audio_play_wav) {
    LUA_CHECK_ARGC(L, 1);
    const char* filename = luaL_checkstring(L, 1);

    if (!initI2S()) {
        lua_pushboolean(L, false);
        return 1;
    }

    // Stop any running audio
    audioRunning = false;
    audioMode = AudioMode::Off;

    // Determine file source (SD card or LittleFS)
    File file;
    bool useSD = (strncmp(filename, "/sd/", 4) == 0);
    SdScopeLock sdLock(useSD);

    if (useSD) {
        file = SD.open(filename + 3);  // Skip "/sd" prefix
    } else {
        String path = "/sounds/";
        path += filename;
        file = LittleFS.open(path, "r");
    }

    if (!file) {
        Serial.printf("[Audio] Failed to open WAV: %s\n", filename);
        lua_pushboolean(L, false);
        return 1;
    }

    // Parse WAV header
    WavHeader header;
    uint32_t dataSize;
    if (!parseWavHeader(file, header, dataSize)) {
        file.close();
        lua_pushboolean(L, false);
        return 1;
    }

    Serial.printf("[Audio] WAV: %dHz, %d-bit, %s, %u bytes\n",
                  header.sampleRate, header.bitsPerSample,
                  header.numChannels == 1 ? "mono" : "stereo", dataSize);

    // Calculate resampling ratio
    float resampleRatio = (float)SAMPLE_RATE / header.sampleRate;
    float volumeScale = audioVolume / 100.0f;
    bool is16bit = (header.bitsPerSample == 16);
    bool isStereo = (header.numChannels == 2);
    int bytesPerSample = (header.bitsPerSample / 8) * header.numChannels;

    // Buffers for reading and playback
    uint8_t readBuf[512];
    int16_t playBuf[512];

    float srcPos = 0;  // Position in source samples
    int16_t prevSample = 0;
    size_t bytesRemaining = dataSize;

    while (bytesRemaining > 0) {
        size_t toRead = min((size_t)sizeof(readBuf), bytesRemaining);
        size_t bytesRead = file.read(readBuf, toRead);
        if (bytesRead == 0) break;
        bytesRemaining -= bytesRead;

        int srcSamples = bytesRead / bytesPerSample;
        int playPos = 0;

        // Resample and convert to 16-bit mono
        while (srcPos < srcSamples && playPos < 512) {
            int srcIdx = (int)srcPos;
            int16_t sample;

            if (is16bit) {
                int16_t* src16 = (int16_t*)readBuf;
                if (isStereo) {
                    // Mix stereo to mono
                    sample = (src16[srcIdx * 2] + src16[srcIdx * 2 + 1]) / 2;
                } else {
                    sample = src16[srcIdx];
                }
            } else {
                // Convert 8-bit unsigned to 16-bit signed
                uint8_t* src8 = readBuf;
                if (isStereo) {
                    int mono = ((int)src8[srcIdx * 2] + src8[srcIdx * 2 + 1]) / 2;
                    sample = (mono - 128) << 8;
                } else {
                    sample = (src8[srcIdx] - 128) << 8;
                }
            }

            playBuf[playPos++] = (int16_t)(sample * volumeScale);
            srcPos += 1.0f / resampleRatio;
        }

        // Carry over to the next chunk. If playBuf saturated before we
        // walked through all source samples (true whenever the input
        // rate is well below SAMPLE_RATE -- e.g. 16 kHz voice notes
        // upsampled 2.76x to 44.1 kHz produce ~706 output samples per
        // 256 input samples but playBuf only fits 512), rewind the
        // file by the unread bytes so the next read starts where this
        // chunk stopped consuming. Keep just the fractional part of
        // srcPos for accurate sub-sample tracking. The previous code
        // unconditionally did srcPos -= srcSamples, which on 16 kHz
        // input drove srcPos negative and turned `src16[srcIdx]` into
        // an out-of-bounds read of nearby heap -- the "electrical
        // glitch" sound users heard when playing recorded voice notes.
        int srcConsumed = (int)srcPos;
        if (srcConsumed > srcSamples) srcConsumed = srcSamples;
        int unusedSamples = srcSamples - srcConsumed;
        if (unusedSamples > 0) {
            size_t unusedBytes = (size_t)unusedSamples * bytesPerSample;
            file.seek(file.position() - unusedBytes);
            bytesRemaining += unusedBytes;
        }
        srcPos -= srcConsumed;

        // Write to I2S
        if (playPos > 0) {
            size_t bytesWritten;
            i2sWrite(playBuf, playPos * sizeof(int16_t), &bytesWritten, portMAX_DELAY);
        }
    }

    file.close();

    // Flush with silence
    int16_t silence[256] = {0};
    size_t bytesWritten;
    i2sWrite(silence, sizeof(silence), &bytesWritten, 10);

    lua_pushboolean(L, true);
    return 1;
}

// MP3 decoder state
static libhelix::MP3DecoderHelix* mp3Decoder = nullptr;
static volatile bool mp3Playing = false;
static File mp3File;

// Preloaded audio sample storage
struct PreloadedSample {
    int16_t* samples;
    size_t sampleCount;
    uint32_t sampleRate;
    bool valid;
};

// Maximum preloaded samples. Bumped from 8 so the ui_sounds service can
// keep every SND01 variant (5 tap + 5 swipe + 5 type + one-shots) in PSRAM
// without evicting anything. Each slot is just a pointer + metadata; the
// backing samples live in PSRAM and total well under 1 MB.
static constexpr size_t MAX_PRELOADED = 32;
static PreloadedSample preloadedSamples[MAX_PRELOADED] = {0};

// Find a free preload slot or return -1
static int findFreePreloadSlot() {
    for (int i = 0; i < MAX_PRELOADED; i++) {
        if (!preloadedSamples[i].valid) return i;
    }
    return -1;
}

// Free a preloaded sample
static void freePreloadedSample(int index) {
    if (index >= 0 && index < MAX_PRELOADED && preloadedSamples[index].valid) {
        // Detach the sample from the async player before freeing it. With
        // the mutex held the audio task is not inside a chunk copy, and
        // once asyncSampleData is cleared it will not start another one.
        // The mutex only exists once initI2S() ran; before that the audio
        // task has never started and cannot be reading the buffer.
        if (s_sampleMutex) xSemaphoreTake(s_sampleMutex, portMAX_DELAY);
        if (asyncSampleData == preloadedSamples[index].samples) {
            asyncSampleData = nullptr;
            asyncSampleLen = 0;
            asyncSamplePos = 0;
        }
        if (s_sampleMutex) xSemaphoreGive(s_sampleMutex);
        if (preloadedSamples[index].samples) {
            free(preloadedSamples[index].samples);
            preloadedSamples[index].samples = nullptr;
        }
        preloadedSamples[index].valid = false;
    }
}

// Callback for decoded MP3 samples (MP3FrameInfo is in global namespace from mp3dec.h)
static void mp3DataCallback(MP3FrameInfo& info, short* pcm_buffer, size_t len, void* ref) {
    if (!mp3Playing || len == 0) return;

    float volumeScale = audioVolume / 100.0f;

    // Resample if needed (MP3 can be 44100, 22050, etc.)
    if (info.samprate == SAMPLE_RATE && info.nChans == 1) {
        // Direct playback - just apply volume
        int16_t* scaledBuf = (int16_t*)ps_malloc(len * sizeof(int16_t));
        if (scaledBuf) {
            for (size_t i = 0; i < len; i++) {
                scaledBuf[i] = (int16_t)(pcm_buffer[i] * volumeScale);
            }
            size_t bytesWritten;
            i2sWrite(scaledBuf, len * sizeof(int16_t), &bytesWritten, portMAX_DELAY);
            free(scaledBuf);
        }
    } else {
        // Resample and/or mix to mono
        float resampleRatio = (float)SAMPLE_RATE / info.samprate;
        int16_t playBuf[1024];
        int playPos = 0;

        size_t srcSamples = len / info.nChans;

        for (float srcPos = 0; srcPos < srcSamples && playPos < 1024; srcPos += 1.0f / resampleRatio) {
            int srcIdx = (int)srcPos;
            int16_t sample;

            if (info.nChans == 2) {
                // Mix stereo to mono
                sample = (pcm_buffer[srcIdx * 2] + pcm_buffer[srcIdx * 2 + 1]) / 2;
            } else {
                sample = pcm_buffer[srcIdx];
            }

            playBuf[playPos++] = (int16_t)(sample * volumeScale);
        }

        if (playPos > 0) {
            size_t bytesWritten;
            i2sWrite(playBuf, playPos * sizeof(int16_t), &bytesWritten, portMAX_DELAY);
        }
    }
}

// @lua ez.audio.play_mp3(filename) -> boolean
// @brief Play an MP3 audio file
// @description Plays an MP3 file from the /sounds/ directory or SD card. Supports
// any valid MP3 file (MPEG Layer 3). Audio is decoded in real-time using the Helix
// decoder. This function blocks until playback completes. MP3 is ideal for longer
// audio clips and music due to its compression.
// @param filename Path to .mp3 file (relative to /sounds/ for LittleFS, or full path starting with /sd/ for SD card)
// @return true if played successfully, false on error
// @example
// -- Play from internal storage
// ez.audio.play_mp3("startup.mp3")
// -- Play from SD card
// ez.audio.play_mp3("/sd/music/song.mp3")
// @end
LUA_FUNCTION(l_audio_play_mp3) {
    LUA_CHECK_ARGC(L, 1);
    const char* filename = luaL_checkstring(L, 1);

    if (!initI2S()) {
        lua_pushboolean(L, false);
        return 1;
    }

    // Stop any running audio
    audioRunning = false;
    audioMode = AudioMode::Off;
    mp3Playing = false;

    // Determine file source
    bool useSD = (strncmp(filename, "/sd/", 4) == 0);
    SdScopeLock sdLock(useSD);

    if (useSD) {
        mp3File = SD.open(filename + 3);
    } else {
        String path = "/sounds/";
        path += filename;
        mp3File = LittleFS.open(path, "r");
    }

    if (!mp3File) {
        Serial.printf("[Audio] Failed to open MP3: %s\n", filename);
        lua_pushboolean(L, false);
        return 1;
    }

    Serial.printf("[Audio] Playing MP3: %s (%u bytes)\n", filename, mp3File.size());

    // Create decoder if needed
    if (!mp3Decoder) {
        mp3Decoder = new libhelix::MP3DecoderHelix();
        mp3Decoder->setDataCallback(mp3DataCallback);
    }

    mp3Decoder->begin();
    mp3Playing = true;

    // Read and decode file in chunks
    uint8_t readBuf[1024];
    while (mp3File.available() && mp3Playing) {
        size_t bytesRead = mp3File.read(readBuf, sizeof(readBuf));
        if (bytesRead > 0) {
            mp3Decoder->write(readBuf, bytesRead);
        }
        // Allow other tasks to run
        vTaskDelay(1);
    }

    mp3Decoder->end();
    mp3File.close();
    mp3Playing = false;

    // Flush with silence
    int16_t silence[256] = {0};
    size_t bytesWritten;
    i2sWrite(silence, sizeof(silence), &bytesWritten, 10);

    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.audio.play(filename) -> boolean
// @brief Play an audio file (auto-detects format)
// @description Plays an audio file, automatically detecting the format from the
// file extension. Supports .wav, .mp3, and .pcm formats. Files are loaded from
// the /sounds/ directory (LittleFS) by default, or from SD card if the path starts
// with /sd/. This is the recommended function for playing audio files.
// @param filename Path to audio file (.wav, .mp3, or .pcm)
// @return true if played successfully, false on error
// @example
// -- Play different formats
// ez.audio.play("click.wav")
// ez.audio.play("notify.mp3")
// ez.audio.play("beep.pcm")
// -- Play from SD card
// ez.audio.play("/sd/sounds/music.mp3")
// @end
LUA_FUNCTION(l_audio_play) {
    LUA_CHECK_ARGC(L, 1);
    const char* filename = luaL_checkstring(L, 1);

    // Detect format from extension
    size_t len = strlen(filename);
    if (len < 4) {
        Serial.printf("[Audio] Invalid filename: %s\n", filename);
        lua_pushboolean(L, false);
        return 1;
    }

    const char* ext = filename + len - 4;

    if (strcasecmp(ext, ".wav") == 0) {
        return l_audio_play_wav(L);
    } else if (strcasecmp(ext, ".mp3") == 0) {
        return l_audio_play_mp3(L);
    } else if (strcasecmp(ext, ".pcm") == 0) {
        return l_audio_play_sample(L);
    } else {
        Serial.printf("[Audio] Unknown format: %s\n", ext);
        lua_pushboolean(L, false);
        return 1;
    }
}

// @lua ez.audio.preload(filename) -> integer | nil
// @brief Preload an audio file into memory for instant playback
// @description Loads a WAV or PCM file entirely into PSRAM for zero-latency playback.
// Returns a handle (integer) that can be passed to play_preloaded(). Useful for
// UI feedback sounds and game audio where latency matters. Maximum 8 preloaded
// sounds at once. Call unload() when the sound is no longer needed.
// @param filename Path to .wav or .pcm file
// @return Handle (1-8) on success, nil on error (file not found, memory full, or too many preloaded)
// @example
// -- Preload UI sounds at startup
// local click = ez.audio.preload("click.wav")
// local beep = ez.audio.preload("beep.wav")
// -- Later, play with zero latency
// ez.audio.play_preloaded(click)
// @end
LUA_FUNCTION(l_audio_preload) {
    LUA_CHECK_ARGC(L, 1);
    const char* filename = luaL_checkstring(L, 1);

    int slot = findFreePreloadSlot();
    if (slot < 0) {
        Serial.println("[Audio] Preload failed: all slots full");
        lua_pushnil(L);
        return 1;
    }

    // Determine file source and format
    bool useSD = (strncmp(filename, "/sd/", 4) == 0);
    SdScopeLock sdLock(useSD);
    File file;

    if (useSD) {
        file = SD.open(filename + 3);
    } else {
        String path = "/sounds/";
        path += filename;
        file = LittleFS.open(path, "r");
    }

    if (!file) {
        Serial.printf("[Audio] Preload failed: cannot open %s\n", filename);
        lua_pushnil(L);
        return 1;
    }

    size_t len = strlen(filename);
    bool isWav = (len >= 4 && strcasecmp(filename + len - 4, ".wav") == 0);

    PreloadedSample& sample = preloadedSamples[slot];
    sample.sampleRate = isWav ? SAMPLE_RATE : SAMPLE_RATE_PCM;

    if (isWav) {
        // Parse WAV header
        WavHeader header;
        uint32_t dataSize;
        if (!parseWavHeader(file, header, dataSize)) {
            file.close();
            lua_pushnil(L);
            return 1;
        }

        sample.sampleRate = header.sampleRate;
        size_t numSamples = dataSize / (header.bitsPerSample / 8) / header.numChannels;

        // Allocate in PSRAM
        sample.samples = (int16_t*)ps_malloc(numSamples * sizeof(int16_t));
        if (!sample.samples) {
            Serial.println("[Audio] Preload failed: out of memory");
            file.close();
            lua_pushnil(L);
            return 1;
        }

        // Read and convert to 16-bit mono
        bool is16bit = (header.bitsPerSample == 16);
        bool isStereo = (header.numChannels == 2);
        int bytesPerFrame = (header.bitsPerSample / 8) * header.numChannels;
        uint8_t readBuf[512];
        size_t pos = 0;

        while (file.available() && pos < numSamples) {
            size_t toRead = min((size_t)sizeof(readBuf), (size_t)dataSize);
            size_t bytesRead = file.read(readBuf, toRead);
            size_t frames = bytesRead / bytesPerFrame;

            for (size_t i = 0; i < frames && pos < numSamples; i++) {
                int16_t s;
                if (is16bit) {
                    int16_t* src16 = (int16_t*)&readBuf[i * bytesPerFrame];
                    s = isStereo ? (src16[0] + src16[1]) / 2 : src16[0];
                } else {
                    uint8_t* src8 = &readBuf[i * bytesPerFrame];
                    int mono = isStereo ? ((int)src8[0] + src8[1]) / 2 : src8[0];
                    s = (mono - 128) << 8;
                }
                sample.samples[pos++] = s;
            }
        }

        sample.sampleCount = pos;
    } else {
        // Raw PCM: 16-bit mono at 22050Hz
        size_t fileSize = file.size();
        sample.sampleCount = fileSize / 2;
        sample.samples = (int16_t*)ps_malloc(sample.sampleCount * sizeof(int16_t));

        if (!sample.samples) {
            Serial.println("[Audio] Preload failed: out of memory");
            file.close();
            lua_pushnil(L);
            return 1;
        }

        file.read((uint8_t*)sample.samples, fileSize);
    }

    file.close();
    sample.valid = true;

    Serial.printf("[Audio] Preloaded %s: %zu samples at %u Hz (slot %d)\n",
                  filename, sample.sampleCount, sample.sampleRate, slot + 1);

    lua_pushinteger(L, slot + 1);  // 1-indexed for Lua
    return 1;
}

// @lua ez.audio.play_preloaded(handle) -> boolean
// @brief Play a preloaded audio sample
// @description Plays an audio sample that was previously loaded with preload().
// This has minimal latency since the audio data is already in memory. The function
// blocks until playback completes. For non-blocking playback, see start_preloaded().
// @param handle Handle returned by preload()
// @return true if played, false if invalid handle
// @example
// local click = ez.audio.preload("click.wav")
// -- Play instantly when button is pressed
// ez.audio.play_preloaded(click)
// @end
LUA_FUNCTION(l_audio_play_preloaded) {
    LUA_CHECK_ARGC(L, 1);
    int handle = luaL_checkinteger(L, 1);
    int slot = handle - 1;  // Convert from 1-indexed

    if (slot < 0 || slot >= MAX_PRELOADED || !preloadedSamples[slot].valid) {
        lua_pushboolean(L, false);
        return 1;
    }

    if (!initI2S()) {
        lua_pushboolean(L, false);
        return 1;
    }

    // Stop any running audio
    audioRunning = false;
    audioMode = AudioMode::Off;

    PreloadedSample& sample = preloadedSamples[slot];
    float volumeScale = audioVolume / 100.0f;
    float resampleRatio = (float)SAMPLE_RATE / sample.sampleRate;

    int16_t playBuf[512];
    size_t srcPos = 0;
    float srcFrac = 0;

    while (srcPos < sample.sampleCount) {
        int playPos = 0;

        while (srcPos < sample.sampleCount && playPos < 512) {
            playBuf[playPos++] = (int16_t)(sample.samples[srcPos] * volumeScale);

            srcFrac += 1.0f / resampleRatio;
            if (srcFrac >= 1.0f) {
                srcPos++;
                srcFrac -= 1.0f;
            } else if (resampleRatio >= 1.0f) {
                // Upsampling: repeat sample
            } else {
                srcPos++;
            }
        }

        if (playPos > 0) {
            size_t bytesWritten;
            i2sWrite(playBuf, playPos * sizeof(int16_t), &bytesWritten, portMAX_DELAY);
        }
    }

    // Flush with silence
    int16_t silence[256] = {0};
    size_t bytesWritten;
    i2sWrite(silence, sizeof(silence), &bytesWritten, 10);

    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.audio.play_preloaded_async(handle) -> boolean
// @brief Play a preloaded sample without blocking.
// @description Starts playback on the background audio task and returns
// immediately. Subsequent calls replace the currently-playing sample, which
// is appropriate for UI click/tap feedback where only the most recent sound
// needs to complete. Use is_playing() to check whether a sample is still
// streaming.
// @param handle Handle returned by preload()
// @return true if playback started, false if handle is invalid
// @example
// local click = ez.audio.preload("tap_01.pcm")
// -- Fire and forget — UI stays responsive
// ez.audio.play_preloaded_async(click)
// @end
LUA_FUNCTION(l_audio_play_preloaded_async) {
    LUA_CHECK_ARGC(L, 1);
    int handle = luaL_checkinteger(L, 1);
    int slot = handle - 1;

    if (slot < 0 || slot >= MAX_PRELOADED || !preloadedSamples[slot].valid) {
        lua_pushboolean(L, false);
        return 1;
    }

    if (!initI2S()) {
        lua_pushboolean(L, false);
        return 1;
    }

    ensureAudioTask();

    PreloadedSample& s = preloadedSamples[slot];
    xSemaphoreTake(s_sampleMutex, portMAX_DELAY);
    asyncSampleData = s.samples;
    asyncSampleLen = s.sampleCount;
    asyncSamplePos = 0;
    asyncSampleRate = s.sampleRate;
    xSemaphoreGive(s_sampleMutex);
    audioRunning = false;
    audioMode = AudioMode::Sample;
    audioKick();

    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.audio.unload(handle)
// @brief Free a preloaded audio sample
// @description Releases the memory used by a preloaded sample. Call this when
// the sound is no longer needed to free PSRAM for other uses. After unloading,
// the handle is invalid and cannot be played. If the sample is currently
// playing through play_preloaded_async(), playback stops first; unloading
// a playing sample is safe.
// @param handle Handle returned by preload()
// @example
// local click = ez.audio.preload("click.wav")
// -- ... use it ...
// ez.audio.unload(click)  -- Free memory
// @end
LUA_FUNCTION(l_audio_unload) {
    LUA_CHECK_ARGC(L, 1);
    int handle = luaL_checkinteger(L, 1);
    int slot = handle - 1;

    if (slot >= 0 && slot < MAX_PRELOADED) {
        freePreloadedSample(slot);
    }
    return 0;
}

// ---- Microphone recording ----
//
// The recording session is process-global (see audio/mic.cpp). Only
// one of record() / record_buffer() can be active at a time -- both
// return false / nil if a session is already open. Stop with
// stop_record() before starting a new one.

static ezos::mic::MicSession* g_record_session = nullptr;

// @lua ez.audio.mic_available() -> boolean
// @brief Check whether the onboard ES7210 microphone is reachable
// @description Pings the codec over I2C and returns true if it
// acknowledges. Useful for hiding recording UI on boards that don't
// have the microphone populated (or for diagnosing wiring faults).
// Does not change any state; safe to call before or during a recording
// session.
// @return true if the codec responded
// @example
// if not ez.audio.mic_available() then
//     print("No mic on this device")
// end
// @end
LUA_FUNCTION(l_audio_mic_available) {
    lua_pushboolean(L, ezos::mic::probe());
    return 1;
}

// @lua ez.audio.record(path, opts) -> boolean
// @brief Start streaming WAV recording to a file
// @description Opens `path` (typically under /sd/recordings/) and
// streams 16-bit mono PCM from the onboard MEMS microphone into a
// WAV file. Recording continues until you call ez.audio.stop_record()
// or the 5-minute safety cap fires. Only one recording can be active
// at a time. Returns false if the mic isn't present, the file can't
// be opened, or a session is already running.
// @param path Full filesystem path to the .wav file to create (e.g. "/sd/recordings/clip.wav")
// @param opts Table { sample_rate = 16000, gain_db = 24 } -- both optional
// @return true if recording started
// @example
// ez.audio.record("/sd/recordings/note.wav", { sample_rate = 16000, gain_db = 24 })
// ez.system.delay(2000)
// ez.audio.stop_record()
// @end
LUA_FUNCTION(l_audio_record) {
    const char* path = luaL_checkstring(L, 1);

    ezos::mic::RecordOpts opts{16000, 16, 24};
    if (lua_istable(L, 2)) {
        lua_getfield(L, 2, "sample_rate");
        if (lua_isnumber(L, -1)) opts.sample_rate = (uint32_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
        lua_getfield(L, 2, "gain_db");
        if (lua_isnumber(L, -1)) opts.gain_db = (uint8_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
    }

    if (g_record_session) {
        Serial.println("[Audio] record(): session already active");
        lua_pushboolean(L, false);
        return 1;
    }

    g_record_session = ezos::mic::start_recording(path, opts);
    lua_pushboolean(L, g_record_session != nullptr);
    return 1;
}

// @lua ez.audio.stop_record() -> integer | nil
// @brief Finalise the active recording
// @description Stops the streaming task started by ez.audio.record(),
// patches the WAV header with the final size, and closes the file.
// Returns the number of PCM bytes captured, or nil if no recording
// was active.
// @return Number of PCM bytes written, or nil if not recording
// @example
// local bytes = ez.audio.stop_record()
// if bytes then print(string.format("captured %d bytes", bytes)) end
// @end
LUA_FUNCTION(l_audio_stop_record) {
    if (!g_record_session) {
        lua_pushnil(L);
        return 1;
    }
    uint32_t bytes = 0;
    bool ok = ezos::mic::stop_recording(g_record_session, &bytes);
    g_record_session = nullptr;
    if (!ok) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushinteger(L, (lua_Integer)bytes);
    return 1;
}

// @lua ez.audio.is_recording() -> boolean
// @brief Check whether a recording is currently active
// @description Returns true between ez.audio.record() and
// ez.audio.stop_record(). Useful for screens that want to show a
// recording indicator or block other audio operations while the mic
// is busy.
// @return true if recording
// @example
// while ez.audio.is_recording() do
//     ez.system.delay(50)
// end
// @end
LUA_FUNCTION(l_audio_is_recording) {
    lua_pushboolean(L, g_record_session != nullptr);
    return 1;
}

// @lua ez.audio.record_buffer(duration_ms, opts) -> string | nil
// @brief Capture a short PCM clip into a Lua string
// @description Blocks for `duration_ms` while capturing 16-bit mono
// PCM from the microphone, then returns the raw little-endian PCM as
// a Lua string. Use this for short clips (a few seconds at most) that
// fit comfortably in RAM; for longer recordings, use ez.audio.record()
// which streams to a file. Returns nil if the mic isn't present or a
// streaming recording is already active.
// @param duration_ms Capture length in milliseconds
// @param opts Optional table { sample_rate = 16000, gain_db = 24 }
// @return Raw 16-bit LE PCM as a Lua string, or nil on error
// @example
// local pcm = ez.audio.record_buffer(500, { sample_rate = 16000 })
// if pcm then print(#pcm, "bytes captured") end
// @end
LUA_FUNCTION(l_audio_record_buffer) {
    int duration_ms = luaL_checkinteger(L, 1);
    if (duration_ms <= 0 || duration_ms > 30000) {
        lua_pushnil(L);
        return 1;
    }

    ezos::mic::RecordOpts opts{16000, 16, 24};
    if (lua_istable(L, 2)) {
        lua_getfield(L, 2, "sample_rate");
        if (lua_isnumber(L, -1)) opts.sample_rate = (uint32_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
        lua_getfield(L, 2, "gain_db");
        if (lua_isnumber(L, -1)) opts.gain_db = (uint8_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
    }

    if (g_record_session) {
        lua_pushnil(L);
        return 1;
    }

    size_t bytes = 0;
    int16_t* buf = ezos::mic::capture_buffer((uint32_t)duration_ms, opts, &bytes);
    if (!buf || bytes == 0) {
        if (buf) free(buf);
        lua_pushnil(L);
        return 1;
    }
    lua_pushlstring(L, reinterpret_cast<const char*>(buf), bytes);
    free(buf);
    return 1;
}

// ---- Voice (push-to-talk, #260) ----

// @module ez.voice
// @brief Live voice stream for push-to-talk
// @description
// Low-level halves of the push-to-talk path. Capture: tx_start() powers the
// ES7210 mic codec up and buffers 16 kHz mono; tx_read() returns one IMA
// ADPCM frame at a time. Playback: rx_push() decodes received frames into
// a jitter buffer that the speaker task plays at 44.1 kHz. Transport and
// encryption are up to the caller (services/ptt.lua uses the ESP-NOW
// local link). Frame format: [predictor:2 LE][step index:1][4-bit codes,
// low nibble first]; 640 samples (40 ms) = 323 bytes.
// @end

static uint32_t s_voice_tx_frames = 0;
static ezos::adpcm::State s_voice_enc;

// @lua ez.voice.tx_start(opts) -> boolean
// @brief Power the mic up and start buffering 16 kHz audio
// @description Fails while a recording runs or the mic is missing.
// Call tx_stop() when the talk key is released: the codec is powered
// down again there.
// @param opts Optional table: gain_db (0..36, default 24), test_tone_hz
// (replace mic samples with a sine, for automated tests)
// @return true when capture started
// @example
// if ez.voice.tx_start({ gain_db = 24 }) then talking = true end
// @end
LUA_FUNCTION(l_voice_tx_start) {
    ezos::mic::RecordOpts opts{16000, 16, 24};
    uint16_t tone = 0;
    if (lua_istable(L, 1)) {
        lua_getfield(L, 1, "gain_db");
        if (lua_isnumber(L, -1)) opts.gain_db = (uint8_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
        lua_getfield(L, 1, "test_tone_hz");
        if (lua_isnumber(L, -1)) tone = (uint16_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
    }
    if (tone > 7900) tone = 7900;
    s_voice_enc = ezos::adpcm::State{};
    s_voice_tx_frames = 0;
    lua_pushboolean(L, ezos::mic::stream_start(opts, tone));
    return 1;
}

// @lua ez.voice.tx_read(samples) -> string|nil
// @brief Encode the next frame of captured audio
// @param samples Samples per frame, even, 2..1024 (default 640 = 40 ms)
// @return ADPCM frame, or nil until enough audio is buffered
// @example
// local f = ez.voice.tx_read()
// while f do send(f); f = ez.voice.tx_read() end
// @end
LUA_FUNCTION(l_voice_tx_read) {
    lua_Integer n = luaL_optinteger(L, 1, 640);
    if (n < 2 || n > 1024 || (n & 1)) return luaL_error(L, "samples: even, 2..1024");
    static int16_t pcm[1024];
    static uint8_t out[3 + 512];
    if (!ezos::mic::stream_read(pcm, (size_t)n)) {
        lua_pushnil(L);
        return 1;
    }
    size_t len = ezos::adpcm::encode(s_voice_enc, pcm, (size_t)n, out);
    s_voice_tx_frames++;
    lua_pushlstring(L, (const char*)out, len);
    return 1;
}

// @lua ez.voice.tx_stop()
// @brief Stop capture and power the mic codec down
// @example
// ez.voice.tx_stop()
// @end
LUA_FUNCTION(l_voice_tx_stop) {
    ezos::mic::stream_stop();
    return 0;
}

// @lua ez.voice.rx_push(seq, frame) -> boolean
// @brief Queue a received frame for playback
// @description Decodes into the jitter buffer and starts the speaker task.
// Playback begins once 160 ms is buffered. Frames older than the last one
// are dropped; gaps of up to 4 frames are filled with silence.
// @param seq Sender's 16-bit frame counter
// @param frame ADPCM frame from tx_read()
// @return false when the frame was dropped (late or malformed)
// @example
// ez.voice.rx_push(seq, payload:sub(4))
// @end
LUA_FUNCTION(l_voice_rx_push) {
    lua_Integer seq = luaL_checkinteger(L, 1);
    size_t len = 0;
    const char* f = luaL_checklstring(L, 2, &len);
    bool ok = ezos::voice::push_frame((uint16_t)seq, (const uint8_t*)f, len);
    if (ok && audioMode != AudioMode::Voice) {
        ensureAudioTask();
        audioMode = AudioMode::Voice;
        audioKick();
    }
    lua_pushboolean(L, ok);
    return 1;
}

// @lua ez.voice.rx_end()
// @brief The talker released: play out the buffer, then stop
// @example
// ez.voice.rx_end()
// @end
LUA_FUNCTION(l_voice_rx_end) {
    ezos::voice::end_spurt();
    return 0;
}

// @lua ez.voice.rx_reset()
// @brief Drop buffered audio and stop playback now
// @example
// ez.voice.rx_reset()
// @end
LUA_FUNCTION(l_voice_rx_reset) {
    ezos::voice::reset();
    return 0;
}

// @lua ez.voice.stats(reset) -> table
// @brief Stream counters
// @param reset Optional; true clears the receive counters after reading
// @return {rx_frames, lost, late, underruns, dropped_ms, buffered_ms,
// playing, tx_active, tx_frames, tx_overruns}
// @example
// local s = ez.voice.stats()
// print(s.lost, s.underruns)
// @end
LUA_FUNCTION(l_voice_stats) {
    auto s = ezos::voice::stats();
    if (lua_toboolean(L, 1)) ezos::voice::reset_stats();
    lua_createtable(L, 0, 10);
    lua_pushinteger(L, s.frames);      lua_setfield(L, -2, "rx_frames");
    lua_pushinteger(L, s.lost);        lua_setfield(L, -2, "lost");
    lua_pushinteger(L, s.late);        lua_setfield(L, -2, "late");
    lua_pushinteger(L, s.underruns);   lua_setfield(L, -2, "underruns");
    lua_pushinteger(L, s.dropped_ms);  lua_setfield(L, -2, "dropped_ms");
    lua_pushinteger(L, s.buffered_ms); lua_setfield(L, -2, "buffered_ms");
    lua_pushboolean(L, s.playing);     lua_setfield(L, -2, "playing");
    lua_pushboolean(L, ezos::mic::stream_active()); lua_setfield(L, -2, "tx_active");
    lua_pushinteger(L, s_voice_tx_frames); lua_setfield(L, -2, "tx_frames");
    lua_pushinteger(L, ezos::mic::stream_overruns()); lua_setfield(L, -2, "tx_overruns");
    return 1;
}

// @lua ez.voice.decode(frame) -> string|nil
// @brief Decode one ADPCM frame to 16-bit little-endian PCM
// @description For tests and analysis; playback goes through rx_push().
// @param frame ADPCM frame
// @return PCM bytes, or nil when malformed
// @example
// local pcm = ez.voice.decode(frame)
// @end
LUA_FUNCTION(l_voice_decode) {
    size_t len = 0;
    const char* f = luaL_checklstring(L, 1, &len);
    static int16_t pcm[2048];
    size_t n = ezos::adpcm::decode((const uint8_t*)f, len, pcm, 2048);
    if (!n) { lua_pushnil(L); return 1; }
    lua_pushlstring(L, (const char*)pcm, n * 2);
    return 1;
}

static const luaL_Reg voice_funcs[] = {
    {"tx_start", l_voice_tx_start},
    {"tx_read",  l_voice_tx_read},
    {"tx_stop",  l_voice_tx_stop},
    {"rx_push",  l_voice_rx_push},
    {"rx_end",   l_voice_rx_end},
    {"rx_reset", l_voice_rx_reset},
    {"stats",    l_voice_stats},
    {"decode",   l_voice_decode},
    {nullptr, nullptr}
};

// Function table for ez.audio
static const luaL_Reg audio_funcs[] = {
    {"play",          l_audio_play},
    {"preload",       l_audio_preload},
    {"play_preloaded", l_audio_play_preloaded},
    {"play_preloaded_async", l_audio_play_preloaded_async},
    {"unload",        l_audio_unload},
    {"play_wav",      l_audio_play_wav},
    {"play_mp3",      l_audio_play_mp3},
    {"play_tone",     l_audio_play_tone},
    {"play_sample",   l_audio_play_sample},
    {"stop",          l_audio_stop},
    {"is_playing",    l_audio_is_playing},
    {"beep",          l_audio_beep},
    {"set_frequency", l_audio_set_frequency},
    {"start",         l_audio_start},
    {"set_volume",    l_audio_set_volume},
    {"get_volume",    l_audio_get_volume},
    {"mic_available", l_audio_mic_available},
    {"record",        l_audio_record},
    {"stop_record",   l_audio_stop_record},
    {"is_recording",  l_audio_is_recording},
    {"record_buffer", l_audio_record_buffer},
    {nullptr, nullptr}
};

// @bus audio/recording_stopped
// @brief Posted when a recording ended on its own, not via stop_record()
// @payload string: "overflow" (5-minute cap) or "write_error" (SD write failed)

// Register the audio module
void registerAudioModule(lua_State* L) {
    lua_register_module(L, "audio", audio_funcs);
    lua_register_module(L, "voice", voice_funcs);

    // The ES7210 mic codec idles in its power-on state until something
    // records; power it down now (every recording ends the same way).
    ezos::mic::power_down();

    // The capture task self-terminates when it hits the 5-minute
    // safety cap or an SD write fails; it can't finalise the WAV / I2S itself without
    // racing the Lua main loop. It posts "audio/recording_overflow"
    // instead, and we handle the teardown here on the main loop --
    // same code path the user-facing stop_record() takes, so both
    // g_session (mic.cpp) and g_record_session (this file) end up
    // cleared together. Without this, an auto-stopped session would
    // leave is_recording() pinned at true and the WAV header
    // un-patched until reboot.
    MessageBus::instance().subscribeCpp("audio/recording_overflow",
        [](lua_State*, const std::string& reason) {
            if (!g_record_session) return;
            uint32_t bytes = 0;
            ezos::mic::stop_recording(g_record_session, &bytes);
            g_record_session = nullptr;
            // Post a second event so any Lua screen showing a
            // "Recording... N s" indicator can refresh its UI.
            MessageBus::instance().post("audio/recording_stopped",
                reason == "write_error" ? "write_error" : "overflow");
        });

    Serial.println("[LuaRuntime] Registered ez.audio");
}

// Power-off quiesce (power_off.cpp): stop async playback, synth and
// push-to-talk output, close the mic stream and finalise an open
// recording so its WAV header is written before SD is unmounted. Runs
// on the loop task, the same task that owns g_record_session.
extern "C" void ezAudioQuiesce() {
    stopAudio();
    if (g_record_session) {
        ezos::mic::stop_recording(g_record_session, nullptr);
        g_record_session = nullptr;
    }
    ezos::mic::stream_stop();
}
