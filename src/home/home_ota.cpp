#include "home_ota.h"

#include <HTTPClient.h>
#include <NetworkClientSecure.h>
#include <Preferences.h>
#include <Ed25519.h>
#include <esp_ota_ops.h>
#include <esp_heap_caps.h>
#include <esp_partition.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/semphr.h"

#include "../ota_pubkey.h"
#include "../util/ez_crypto.h"
#include "admin_proto.h"
#include "home_config.h"
#include "ota_manifest.h"
#include "ota_zstream.h"

// Arduino's initArduino() confirms a PENDING_VERIFY image straight away
// unless this returns true; loop() confirms it after a health check.
extern "C" bool verifyRollbackLater() { return true; }

namespace homeota {

namespace {

constexpr const char* kReleaseBase = "https://github.com/ezmesh/ezos/releases/download/rolling-";
constexpr size_t kManifestMax = 4096;
constexpr uint32_t kIdleTimeoutMs = 20000;
constexpr int kMaxAttempts = 6;
constexpr uint32_t kRebootDelayMs = 2000;
// Rollback health check (see home_ota.h).
constexpr uint32_t kConfirmAfterMs = 60 * 1000;
constexpr uint32_t kRollbackAfterMs = 10 * 60 * 1000;
constexpr uint32_t kAutoFirstMs = 10 * 60 * 1000;
constexpr uint32_t kAutoEveryMs = 24UL * 60 * 60 * 1000;

volatile State g_state = State::kIdle;
volatile int g_progress = 0;
volatile bool g_busy = false;
// g_available and g_error are written by the worker task and read by the
// loop task (status text), so both go through g_lock.
SemaphoreHandle_t g_lock = nullptr;
String g_available;
String g_error;
String g_channel = "test";
bool g_auto = false;
bool g_meshOk = false;
bool g_pendingVerify = false;
bool g_rolledBack = false;
uint32_t g_rebootAt = 0;
uint32_t g_lastAuto = 0;
bool g_autoDone = false;
// Result of the last download ("z,9.8s,52k": path, time, free internal
// heap low-water), kept in NVS so it is still readable after the reboot.
String g_lastDl;

// Compressed download (home_z_*). The inflater needs ZStream::workBytes()
// (~43 KB) of internal RAM on top of TLS; it is only used when at least
// kTlsReserve stays free after allocating it, and the snapshot copies
// (another ~43 KB) only when that still holds after them too. Otherwise
// the node downloads home_bin_url as before.
constexpr size_t kTlsReserve = 60 * 1024;
// A snapshot every 64 KB of compressed data: a dropped connection costs
// at most that much again.
constexpr uint32_t kSnapEvery = 64 * 1024;

struct Job {
    String channel;
    bool install;
    bool force;
};

void setState(State s, const String& err = String()) {
    if (s == State::kError) {
        xSemaphoreTake(g_lock, portMAX_DELAY);
        g_error = err;
        xSemaphoreGive(g_lock);
    }
    g_state = s;
    if (s == State::kError) {
        Serial.printf("ota: error %s\n", err.c_str());
    } else {
        Serial.printf("ota: %s\n", stateName(s));
    }
}

bool validChannel(const String& c) { return c == "main" || c == "test"; }

// GETs a small file (manifest, signature) into buf. Follows the GitHub
// release redirect to the asset host.
bool fetchSmall(const String& url, uint8_t* buf, size_t cap, size_t& len, String& err) {
    NetworkClientSecure client;
    // Trust comes from the Ed25519 manifest signature and the SHA-256 in
    // it, not from TLS, so the server certificate is not checked.
    client.setInsecure();
    HTTPClient http;
    http.setFollowRedirects(HTTPC_STRICT_FOLLOW_REDIRECTS);
    http.setTimeout(15000);
    if (!http.begin(client, url)) { err = "http begin"; return false; }
    int code = http.GET();
    if (code != 200) {
        err = "http " + String(code);
        http.end();
        return false;
    }
    len = 0;
    NetworkClient* s = http.getStreamPtr();
    uint32_t last = millis();
    int total = http.getSize();
    while ((total < 0 || (int)len < total) && millis() - last < kIdleTimeoutMs) {
        int n = s->available();
        if (n <= 0) {
            if (!s->connected()) break;
            vTaskDelay(pdMS_TO_TICKS(10));
            continue;
        }
        if (len + n > cap) { err = "too large"; http.end(); return false; }
        len += s->read(buf + len, n);
        last = millis();
    }
    http.end();
    if (total >= 0 && (int)len != total) { err = "short read"; return false; }
    return true;
}

bool fetchManifest(const String& channel, Manifest& m, String& err) {
    String base = String(kReleaseBase) + channel + "/manifest.json";
    uint8_t* json = (uint8_t*)malloc(kManifestMax);
    if (!json) { err = "no memory"; return false; }
    size_t len = 0;
    uint8_t sig[64];
    size_t sigLen = 0;
    bool ok = fetchSmall(base, json, kManifestMax, len, err)
              && fetchSmall(base + ".sig", sig, sizeof(sig), sigLen, err);
    if (ok && sigLen != 64) { err = "bad sig size"; ok = false; }
    if (ok && !ota_signing_configured()) { err = "no signing key"; ok = false; }
    if (ok && !Ed25519::verify(sig, kOtaSigningPubkey, json, len)) {
        err = "bad signature";
        ok = false;
    }
    const char* field = nullptr;
    if (ok && !parseManifest((const char*)json, len, m, field)) {
        err = String("manifest ") + field;
        ok = false;
    }
    free(json);
    return ok;
}

String curSha() {
#ifdef EZOS_BUILD_SHA
    return EZOS_BUILD_SHA;
#else
    return "";
#endif
}

String curBuiltAt() {
#ifdef EZOS_BUILD_AT
    return EZOS_BUILD_AT;
#else
    return "";
#endif
}

String curVersion() {
#ifdef EZOS_VERSION
    return EZOS_VERSION;
#else
    return "0.0.0";
#endif
}

void hexOf(const uint8_t* d, size_t n, char* out) {
    static const char* h = "0123456789abcdef";
    for (size_t i = 0; i < n; i++) {
        out[i * 2] = h[d[i] >> 4];
        out[i * 2 + 1] = h[d[i] & 15];
    }
    out[n * 2] = 0;
}

bool saveString(const char* key, const String& v);

size_t freeInternal() { return heap_caps_get_free_size(MALLOC_CAP_INTERNAL); }

// Streams the uncompressed image into the next ota slot. Resumes dropped
// transfers with an HTTP Range request (or by skipping bytes if the
// server ignores it) and checks the SHA-256 of the full stream.
bool downloadPlain(const Manifest& m, String& err, size_t& heapMin) {
    const esp_partition_t* part = esp_ota_get_next_update_partition(nullptr);
    if (!part) { err = "no ota slot"; return false; }
    if (m.homeSize > part->size) { err = "image too big"; return false; }
    esp_ota_handle_t h = 0;
    if (esp_ota_begin(part, m.homeSize, &h) != ESP_OK) { err = "ota begin"; return false; }

    ezcrypto::Sha256 sha;
    sha.begin();
    const size_t kBuf = 2048;
    uint8_t* buf = (uint8_t*)malloc(kBuf);
    if (!buf) { esp_ota_abort(h); err = "no memory"; return false; }
    uint32_t done = 0;
    bool ok = false;
    for (int attempt = 0; attempt < kMaxAttempts && !ok; attempt++) {
        if (attempt > 0) {
            Serial.printf("ota: resume at %lu (attempt %d)\n", (unsigned long)done, attempt + 1);
            vTaskDelay(pdMS_TO_TICKS(2000 * attempt));
        }
        if (!homecfg::wifiConnected()) { err = "wifi down"; continue; }
        NetworkClientSecure client;
        client.setInsecure();
        HTTPClient http;
        http.setFollowRedirects(HTTPC_STRICT_FOLLOW_REDIRECTS);
        http.setTimeout(15000);
        if (!http.begin(client, m.homeUrl.c_str())) { err = "http begin"; continue; }
        if (done > 0) http.addHeader("Range", "bytes=" + String(done) + "-");
        int code = http.GET();
        uint32_t skip = 0;
        if (code == 200 && done > 0) {
            skip = done;  // server ignored Range: read past what we have
        } else if (!(code == 200 && done == 0) && !(code == 206 && done > 0)) {
            err = "http " + String(code);
            http.end();
            continue;
        }
        NetworkClient* s = http.getStreamPtr();
        uint32_t last = millis();
        while (done < m.homeSize && millis() - last < kIdleTimeoutMs) {
            int n = s->available();
            if (n <= 0) {
                if (!s->connected()) break;
                vTaskDelay(pdMS_TO_TICKS(5));
                continue;
            }
            uint32_t want = m.homeSize - done + skip;
            if ((uint32_t)n > want) n = want;
            if ((size_t)n > kBuf) n = kBuf;
            int r = s->read(buf, n);
            if (r <= 0) continue;
            last = millis();
            uint8_t* p = buf;
            if (skip) {
                uint32_t k = (uint32_t)r < skip ? r : skip;
                skip -= k;
                p += k;
                r -= k;
                if (r == 0) continue;
            }
            if (esp_ota_write(h, p, r) != ESP_OK) {
                err = "flash write";
                http.end();
                goto out;
            }
            sha.update(p, r);
            done += r;
            g_progress = (int)((uint64_t)done * 100 / m.homeSize);
            size_t f = freeInternal();
            if (f < heapMin) heapMin = f;
        }
        http.end();
        if (done >= m.homeSize) ok = true;
        else err = "stalled";
    }
out:
    free(buf);
    if (!ok) {
        sha.abort();
        esp_ota_abort(h);
        return false;
    }
    uint8_t digest[32];
    char hex[65];
    sha.finish(digest);
    hexOf(digest, 32, hex);
    if (m.homeSha256 != hex) {
        esp_ota_abort(h);
        err = "sha256 mismatch";
        return false;
    }
    if (esp_ota_end(h) != ESP_OK) { err = "image invalid"; return false; }
    if (esp_ota_set_boot_partition(part) != ESP_OK) { err = "set boot"; return false; }
    Serial.printf("ota: wrote %lu bytes to %s\n", (unsigned long)done, part->label);
    return true;
}

struct ZSink {
    esp_ota_handle_t h;
    ezcrypto::Sha256* sha;
    bool failed;
};

// Writes inflated bytes at their image offset. After a resume the bytes
// from the snapshot on are written again with the same contents.
bool zSinkWrite(void* ctx, uint32_t off, const uint8_t* p, size_t n) {
    ZSink* z = (ZSink*)ctx;
    if (esp_ota_write_with_offset(z->h, p, n, off) != ESP_OK) {
        z->failed = true;
        return false;
    }
    z->sha->update(p, n);
    return true;
}

// First byte of a "bytes <first>-<last>/<total>" Content-Range, or -1.
long rangeStart(const String& v) {
    unsigned long a = 0, b = 0, t = 0;
    if (sscanf(v.c_str(), "bytes %lu-%lu/%lu", &a, &b, &t) != 3) return -1;
    return (long)a;
}

// Streams home-firmware.bin.zz, inflating into the next ota slot with the
// ROM tinfl. Returns false with `fatal` set when the slot itself failed
// (no point falling back); any other failure lets the caller fall back to
// the uncompressed image. See ota_zstream.h for how resume works.
bool downloadZ(const Manifest& m, String& err, bool& fatal, size_t& heapMin, bool& snaps) {
    fatal = false;
    snaps = false;
    const esp_partition_t* part = esp_ota_get_next_update_partition(nullptr);
    if (!part) { err = "no ota slot"; fatal = true; return false; }
    if (m.homeSize > part->size) { err = "image too big"; fatal = true; return false; }

    ZStream zs;
    if (!zs.alloc()) { err = "z: no memory"; return false; }
    if (freeInternal() < kTlsReserve) {
        err = "z: low memory (" + String(freeInternal() / 1024) + "k free)";
        return false;
    }
    if (zs.allocSnapshot()) {
        if (freeInternal() < kTlsReserve) {
            zs.release();
            if (!zs.alloc()) { err = "z: no memory"; return false; }
        } else {
            snaps = true;
        }
    }
    const size_t kBuf = 2048;
    uint8_t* buf = (uint8_t*)malloc(kBuf);
    if (!buf) { err = "z: no memory"; return false; }
    Serial.printf("ota: compressed %lu -> %lu bytes, free=%u snapshots=%d\n",
                  (unsigned long)m.zSize, (unsigned long)m.homeSize, (unsigned)freeInternal(),
                  snaps ? 1 : 0);

    esp_ota_handle_t h = 0;
    if (esp_ota_begin(part, m.homeSize, &h) != ESP_OK) {
        free(buf);
        err = "ota begin";
        fatal = true;
        return false;
    }
    ezcrypto::Sha256 shaZ, shaImg, snapZ, snapImg;
    ZSink sink{h, &shaImg, false};
    bool ok = false;
    bool started = false;
    for (int attempt = 0; attempt < kMaxAttempts && !ok && !fatal; attempt++) {
        if (attempt > 0) vTaskDelay(pdMS_TO_TICKS(2000 * attempt));
        // Rewind to the snapshot, or start over when there is none.
        if (started && zs.hasSnapshot() && shaZ.copyFrom(snapZ) && shaImg.copyFrom(snapImg)
            && zs.restore()) {
            Serial.printf("ota: resume at %lu (attempt %d)\n", (unsigned long)zs.zOffset(), attempt + 1);
        } else {
            if (started) Serial.printf("ota: restart from 0 (attempt %d)\n", attempt + 1);
            zs.reset(m.homeSize);
            shaZ.abort();
            shaImg.abort();
            shaZ.begin();
            shaImg.begin();
            started = true;
        }
        if (!homecfg::wifiConnected()) { err = "wifi down"; continue; }
        NetworkClientSecure client;
        client.setInsecure();
        HTTPClient http;
        http.setFollowRedirects(HTTPC_STRICT_FOLLOW_REDIRECTS);
        http.setTimeout(15000);
        const char* hdrs[] = {"Content-Range"};
        http.collectHeaders(hdrs, 1);
        if (!http.begin(client, m.zUrl.c_str())) { err = "http begin"; continue; }
        uint32_t from = zs.zOffset();
        if (from > 0) http.addHeader("Range", "bytes=" + String(from) + "-");
        int code = http.GET();
        size_t f = freeInternal();
        if (f < heapMin) heapMin = f;
        if (from > 0 && code == 206 && rangeStart(http.header("Content-Range")) != (long)from) {
            // A resume we cannot line up: retry from 0.
            zs.dropSnapshot();
            err = "bad range";
            http.end();
            continue;
        }
        if (from > 0 && code == 200) {
            // Server ignored Range: take the whole stream from byte 0.
            zs.reset(m.homeSize);
            shaZ.abort();
            shaImg.abort();
            shaZ.begin();
            shaImg.begin();
        } else if (!(code == 200 && from == 0) && !(code == 206 && from > 0)) {
            err = "http " + String(code);
            http.end();
            continue;
        }
        NetworkClient* s = http.getStreamPtr();
        uint32_t last = millis();
        err = "stalled";
        while (zs.zOffset() < m.zSize && millis() - last < kIdleTimeoutMs) {
            int n = s->available();
            if (n <= 0) {
                if (!s->connected()) break;
                vTaskDelay(pdMS_TO_TICKS(5));
                continue;
            }
            uint32_t want = m.zSize - zs.zOffset();
            if ((uint32_t)n > want) n = want;
            if ((size_t)n > kBuf) n = kBuf;
            int r = s->read(buf, n);
            if (r <= 0) continue;
            last = millis();
            shaZ.update(buf, r);
            ZStream::Result res = zs.feed(buf, r, zSinkWrite, &sink);
            if (res == ZStream::Result::kSinkFailed) { err = "flash write"; fatal = true; break; }
            if (res == ZStream::Result::kCorrupt) { err = "inflate"; break; }
            if (res == ZStream::Result::kTrailing || res == ZStream::Result::kTooLong) {
                err = "z: size";
                break;
            }
            g_progress = (int)((uint64_t)zs.outOffset() * 100 / m.homeSize);
            f = freeInternal();
            if (f < heapMin) heapMin = f;
            if (res == ZStream::Result::kDone) { ok = true; break; }
            if (snaps && zs.zOffset() - zs.snapshotZOffset() >= kSnapEvery) {
                if (snapZ.copyFrom(shaZ) && snapImg.copyFrom(shaImg)) zs.snapshot();
                else zs.dropSnapshot();
            }
        }
        http.end();
        if (err == "z: size") break;  // a resend will not change the file
    }
    free(buf);
    snapZ.abort();
    snapImg.abort();
    uint8_t digest[32];
    char hex[65];
    if (ok && (zs.zOffset() != m.zSize || zs.outOffset() != m.homeSize)) { err = "z: size"; ok = false; }
    if (ok) {
        shaZ.finish(digest);
        hexOf(digest, 32, hex);
        if (m.zSha256 != hex) { err = "z: sha256 mismatch"; ok = false; }
    } else {
        shaZ.abort();
    }
    if (ok) {
        shaImg.finish(digest);
        hexOf(digest, 32, hex);
        if (m.homeSha256 != hex) { err = "sha256 mismatch"; ok = false; }
    } else {
        shaImg.abort();
    }
    if (!ok) {
        esp_ota_abort(h);
        return false;
    }
    if (esp_ota_end(h) != ESP_OK) { err = "image invalid"; return false; }
    if (esp_ota_set_boot_partition(part) != ESP_OK) { err = "set boot"; fatal = true; return false; }
    Serial.printf("ota: wrote %lu bytes to %s\n", (unsigned long)m.homeSize, part->label);
    return true;
}

// Compressed image first when the manifest has one; on any failure other
// than a broken ota slot, the uncompressed image. Records the outcome in
// g_lastDl / NVS "ota_last".
bool download(const Manifest& m, String& err) {
    uint32_t t0 = millis();
    size_t heapMin = freeInternal();
    bool ok = false;
    const char* path = "bin";
    if (m.zUrl.size()) {
        bool fatal = false, snaps = false;
        ok = downloadZ(m, err, fatal, heapMin, snaps);
        if (ok) {
            path = snaps ? "z" : "z0";  // z0: compressed without resume snapshots
        } else if (fatal) {
            return false;
        } else {
            Serial.printf("ota: compressed download failed (%s), using home_bin_url\n", err.c_str());
        }
    }
    if (!ok) ok = downloadPlain(m, err, heapMin);
    if (!ok) return false;
    // The since-boot minimum also covers TLS handshakes inside GET.
    size_t bootMin = heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL);
    uint32_t ms = millis() - t0;
    char line[40];
    snprintf(line, sizeof(line), "%s,%lu.%lus,%uk", path, (unsigned long)(ms / 1000),
             (unsigned long)(ms % 1000 / 100), (unsigned)(heapMin / 1024));
    Serial.printf("ota: download %s, heap low %u (since boot %u)\n", line, (unsigned)heapMin,
                  (unsigned)bootMin);
    g_lastDl = line;
    saveString("ota_last", g_lastDl);
    return true;
}

void worker(void* arg) {
    Job* job = (Job*)arg;
    Manifest m;
    String err;
    setState(State::kChecking);
    if (!fetchManifest(job->channel, m, err)) {
        setState(State::kError, err);
    } else {
        Decision d = decide(curVersion().c_str(), curSha().c_str(), curBuiltAt().c_str(), m);
        xSemaphoreTake(g_lock, portMAX_DELAY);
        g_available = m.version.c_str();
        xSemaphoreGive(g_lock);
        Serial.printf("ota: %s has %s (%s), running %s\n", job->channel.c_str(),
                      m.version.c_str(), decisionName(d), homecfg::firmwareVersion());
        bool install = job->install && (d == Decision::kNewer || job->force);
        if (!job->install || !install) {
            if (job->install && d == Decision::kUpToDate) setState(State::kUpToDate);
            else if (job->install) setState(State::kError, String("not newer (") + decisionName(d) + ", use force)");
            else setState(d == Decision::kNewer ? State::kAvailable
                          : d == Decision::kUpToDate ? State::kUpToDate : State::kNotNewer);
        } else {
            g_progress = 0;
            setState(State::kDownloading);
            // Faster TLS and flash copy while downloading; back to the
            // power-saving clock afterwards (main_home.cpp sets 80 MHz).
            uint32_t mhz = getCpuFrequencyMhz();
            setCpuFrequencyMhz(160);
            bool ok = download(m, err);
            setCpuFrequencyMhz(mhz);
            if (ok) {
                g_rebootAt = millis() + kRebootDelayMs;
                if (g_rebootAt == 0) g_rebootAt = 1;
                setState(State::kRebooting);
            } else {
                setState(State::kError, err);
            }
        }
    }
    delete job;
    g_busy = false;
    vTaskDelete(nullptr);
}

bool start(const String& ch, bool install, bool force, String& why) {
    String c = ch.length() ? ch : g_channel;
    if (!validChannel(c)) { why = "channel must be main or test"; return false; }
    if (g_busy || g_state == State::kRebooting) { why = "busy"; return false; }
    if (!homecfg::wifiConnected()) { why = "wifi not connected"; return false; }
    g_busy = true;
    Job* job = new Job{c, install, force};
    // TLS handshakes need a deep stack; core 0 keeps the loop task (core 1)
    // free to repeat packets during the download.
    if (xTaskCreatePinnedToCore(worker, "ota", 12288, job, 1, nullptr, 0) != pdPASS) {
        delete job;
        g_busy = false;
        why = "no memory";
        return false;
    }
    return true;
}

bool saveString(const char* key, const String& v) {
    Preferences p;
    if (!p.begin("ezhome", false)) return false;
    bool ok = p.putString(key, v) == v.length();
    p.end();
    return ok;
}

String helpText() {
    return "update [check|now [force]|channel main|test|auto on|off] [main|test]";
}

// Shared parser for UART and admin: returns the reply text.
String runCommand(const char* args, bool allowWrite, bool& ok) {
    ok = true;
    String a = args;
    a.trim();
    String sub, rest;
    int sp = a.indexOf(' ');
    sub = sp < 0 ? a : a.substring(0, sp);
    rest = sp < 0 ? String() : a.substring(sp + 1);
    rest.trim();
    if (sub.length() == 0 || sub == "status") return statusText();
    if (!allowWrite) { ok = false; return "owner only"; }
    if (sub == "check" || sub == "now") {
        String ch;
        bool force = false;
        while (rest.length()) {
            int s2 = rest.indexOf(' ');
            String tok = s2 < 0 ? rest : rest.substring(0, s2);
            rest = s2 < 0 ? String() : rest.substring(s2 + 1);
            rest.trim();
            if (tok == "force") force = true;
            else ch = tok;
        }
        String why;
        if (!start(ch, sub == "now", force, why)) { ok = false; return "update: " + why; }
        return sub == "now" ? "update started" : "check started";
    }
    if (sub == "channel") {
        if (!validChannel(rest)) { ok = false; return "usage: update channel main|test"; }
        g_channel = rest;
        ok = saveString("ota_ch", rest);
        return "channel=" + rest;
    }
    if (sub == "auto") {
        if (rest != "on" && rest != "off") { ok = false; return "usage: update auto on|off"; }
        g_auto = rest == "on";
        ok = saveString("ota_auto", g_auto ? "1" : "0");
        return String("auto=") + rest;
    }
    ok = false;
    return "usage: " + helpText();
}

}  // namespace

void begin(bool meshOk) {
    g_meshOk = meshOk;
    g_lock = xSemaphoreCreateMutex();
    Preferences p;
    if (p.begin("ezhome", true)) {
        String c = p.getString("ota_ch", "test");
        if (validChannel(c)) g_channel = c;
        g_auto = p.getString("ota_auto", "0") == "1";
        g_lastDl = p.getString("ota_last", "");
        p.end();
    }
    const esp_partition_t* run = esp_ota_get_running_partition();
    esp_ota_img_states_t st;
    if (run && esp_ota_get_state_partition(run, &st) == ESP_OK && st == ESP_OTA_IMG_PENDING_VERIFY) {
        g_pendingVerify = true;
        Serial.printf("ota: new image in %s pending verification\n", run->label);
    }
    // A slot marked invalid means the bootloader or loop() rolled back.
    const esp_partition_t* bad = esp_ota_get_last_invalid_partition();
    if (bad) {
        g_rolledBack = true;
        Serial.printf("ota: update in %s was rolled back\n", bad->label);
    }
}

void loop() {
    uint32_t now = millis();
    if (g_rebootAt && (int32_t)(now - g_rebootAt) >= 0) {
        Serial.println("ota: rebooting into new firmware");
        Serial.flush();
        ESP.restart();
    }
    if (g_pendingVerify) {
        bool wifiOk = !homecfg::wifiConfigured() || homecfg::wifiConnected();
        if (g_meshOk && wifiOk && now >= kConfirmAfterMs) {
            g_pendingVerify = false;
            esp_ota_mark_app_valid_cancel_rollback();
            Serial.println("ota: new image confirmed");
        } else if (now >= kRollbackAfterMs || (!g_meshOk && now >= kConfirmAfterMs)) {
            Serial.println("ota: health check failed, rolling back");
            Serial.flush();
            esp_ota_mark_app_invalid_rollback_and_reboot();
        }
    }
    if (g_auto && homecfg::wifiConnected() && !g_busy) {
        bool due = !g_autoDone ? now >= kAutoFirstMs : now - g_lastAuto >= kAutoEveryMs;
        if (due) {
            g_autoDone = true;
            g_lastAuto = now;
            String why;
            startCheck(String(), why);
        }
    }
}

bool startCheck(const String& ch, String& why) { return start(ch, false, false, why); }
bool startUpdate(const String& ch, bool force, String& why) { return start(ch, true, force, why); }

State state() { return g_state; }
int progress() { return g_progress; }
String channel() { return g_channel; }
String availableVersion() {
    xSemaphoreTake(g_lock, portMAX_DELAY);
    String v = g_available;
    xSemaphoreGive(g_lock);
    return v;
}

const char* stateName(State s) {
    switch (s) {
        case State::kIdle: return "idle";
        case State::kChecking: return "checking";
        case State::kUpToDate: return "uptodate";
        case State::kAvailable: return "available";
        case State::kNotNewer: return "notnewer";
        case State::kDownloading: return "downloading";
        case State::kRebooting: return "rebooting";
        default: return "error";
    }
}

String statusText() {
    // Kept under ~110 bytes so it fits a mesh admin RESP.
    String s = "fw=" + String(homecfg::firmwareVersion()) + " ch=" + g_channel + " st=" + stateName(g_state);
    if (g_state == State::kDownloading) s += " pct=" + String(g_progress);
    xSemaphoreTake(g_lock, portMAX_DELAY);
    if (g_available.length()) s += " new=" + g_available;
    // The error may contain spaces; it is always the last field.
    String err = g_state == State::kError ? g_error : String();
    xSemaphoreGive(g_lock);
    if (g_rolledBack) s += " rb=1";
    if (g_auto) s += " auto=1";
    if (g_lastDl.length() && err.length() == 0) s += " last=" + g_lastDl;
    if (err.length()) s += " err=" + err;
    return s;
}

void uartCommand(const char* args) {
    bool ok;
    String r = runCommand(args, true, ok);
    Serial.println(r);
}

bool handleCommand(const String& cmd, const char* args, bool fromOwner, size_t cap,
                   uint8_t& status, uint8_t* body, size_t& bodyLen) {
    if (cmd != "update") return false;
    bool ok;
    String r = runCommand(args, fromOwner, ok);
    bodyLen = r.length() < cap ? r.length() : cap;
    memcpy(body, r.c_str(), bodyLen);
    status = ok ? ezadmin::kStOk : (r == "owner only" ? ezadmin::kStDenied : ezadmin::kStErr);
    return true;
}

}  // namespace homeota
