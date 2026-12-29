#include "home_ota.h"
#include "power.h"

#include <HTTPClient.h>
#include <NetworkClientSecure.h>
#include "../util/tls_trust.h"
#include <Preferences.h>
#include <Ed25519.h>
#include <esp_ota_ops.h>
#include <esp_partition.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/semphr.h"

#include "../ota_pubkey.h"
#include "../util/ez_crypto.h"
#include "admin_proto.h"
#include "home_config.h"
#include "ota_manifest.h"
#include "status_proto.h"
#include <esp_system.h>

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
// Last install attempt for GET /status (status_proto.h). g_resultAt is the
// uptime in seconds when it started, -1 when there was none.
volatile homestatus::OtaResult g_result = homestatus::OtaResult::kIdle;
volatile int32_t g_resultAt = -1;
const char* g_reset = "other";
// Partition written by the last successful download. Saved to NVS
// (kTargetKey) just before the restart, so the next boot can tell an
// update reboot from other resets and see whether the new image runs.
char g_target[17] = {};
constexpr const char* kTargetKey = "ota_tgt";

void saveTarget(const char* label) {
    Preferences p;
    if (!p.begin("ezhome", false)) return;
    if (label && *label) p.putString(kTargetKey, label);
    else p.remove(kTargetKey);
    p.end();
}
uint32_t g_lastAuto = 0;
bool g_autoDone = false;

struct Job {
    String channel;
    bool install;
    bool force;
    bool allowDowngrade;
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
    // The Ed25519 manifest signature and its SHA-256 hashes decide what
    // gets installed; the certificate check adds transport authenticity.
    tls_trust::verify_server(client);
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
        int got = s->read(buf + len, n);
        if (got < 0) { err = "read error"; http.end(); return false; }
        len += (size_t)got;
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

// Downgrade floor (see ota_manifest.h), NVS "ezhome" / ota_floor.
constexpr const char* kFloorKey = "ota_floor";

std::string storedFloor() {
    Preferences p;
    std::string f;
    if (p.begin("ezhome", true)) {
        f = p.getString(kFloorKey, "").c_str();
        p.end();
    }
    return f;
}

// Called once the running image is known good (confirmed after an OTA, or
// booted without a pending verification).
void raiseFloor() {
    String built = curBuiltAt();
    if (built.length() != 20) return;
    Preferences p;
    if (!p.begin("ezhome", false)) return;
    if (strcmp(built.c_str(), p.getString(kFloorKey, "").c_str()) > 0) {
        p.putString(kFloorKey, built);
    }
    p.end();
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

// Streams the image into the next ota slot. Resumes dropped transfers
// with an HTTP Range request (or by skipping bytes if the server ignores
// it) and checks the SHA-256 of the full stream.
bool download(const Manifest& m, String& err) {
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
        tls_trust::verify_server(client);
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
    strncpy(g_target, part->label, sizeof(g_target) - 1);
    return true;
}

void worker(void* arg) {
    Job* job = (Job*)arg;
    Manifest m;
    String err;
    setState(State::kChecking);
    // The TLS handshake of the manifest fetch is seconds of pure CPU at
    // 80 MHz on this core, where the idle task must run at least every
    // 5 s (task watchdog). 160 MHz halves that; the keep-alive stops its
    // busy loop while busy() is true for the same reason.
    homepower::setBoost(true);
    bool fetched = fetchManifest(job->channel, m, err);
    homepower::setBoost(false);
    if (!fetched) {
        if (job->install) {
            g_resultAt = (int32_t)(millis() / 1000);
            g_result = homestatus::OtaResult::kFailed;
        }
        setState(State::kError, err);
    } else {
        Decision d = decide(curVersion().c_str(), curSha().c_str(), curBuiltAt().c_str(), m);
        xSemaphoreTake(g_lock, portMAX_DELAY);
        g_available = m.version.c_str();
        xSemaphoreGive(g_lock);
        Serial.printf("ota: %s has %s (%s), running %s\n", job->channel.c_str(),
                      m.version.c_str(), decisionName(d), homecfg::firmwareVersion());
        std::string floor = effectiveFloor(storedFloor(), curBuiltAt().c_str());
        Gate g = gate(d, job->force, job->allowDowngrade, floor, m);
        bool install = job->install && g == Gate::kInstall;
        if (!job->install || !install) {
            if (job->install && g == Gate::kUpToDate) setState(State::kUpToDate);
            else if (job->install && g == Gate::kBelowFloor)
                setState(State::kError, "older than installed firmware (allow-downgrade)");
            else if (job->install) setState(State::kError, String("not newer (") + decisionName(d) + ", use force)");
            else setState(d == Decision::kNewer ? State::kAvailable
                          : d == Decision::kUpToDate ? State::kUpToDate : State::kNotNewer);
        } else {
            g_progress = 0;
            g_resultAt = (int32_t)(millis() / 1000);
            g_result = homestatus::OtaResult::kDownloading;
            setState(State::kDownloading);
            // Faster TLS and flash copy while downloading; back to the
            // power-saving clock afterwards (power.h).
            homepower::setBoost(true);
            bool ok = download(m, err);
            homepower::setBoost(false);
            if (ok) {
                g_rebootAt = millis() + kRebootDelayMs;
                if (g_rebootAt == 0) g_rebootAt = 1;
                setState(State::kRebooting);
            } else {
                g_result = homestatus::OtaResult::kFailed;
                setState(State::kError, err);
            }
        }
    }
    delete job;
    g_busy = false;
    vTaskDelete(nullptr);
}

bool start(const String& ch, bool install, bool force, bool allowDowngrade, String& why) {
    String c = ch.length() ? ch : g_channel;
    if (!validChannel(c)) { why = "channel must be main or test"; return false; }
    if (g_busy || g_state == State::kRebooting) { why = "busy"; return false; }
    if (!homecfg::wifiConnected()) { why = "wifi not connected"; return false; }
    g_busy = true;
    Job* job = new Job{c, install, force, allowDowngrade};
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
    return "update [check|now [force|allow-downgrade]|channel main|test|auto on|off] [main|test]";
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
        bool allowDowngrade = false;
        while (rest.length()) {
            int s2 = rest.indexOf(' ');
            String tok = s2 < 0 ? rest : rest.substring(0, s2);
            rest = s2 < 0 ? String() : rest.substring(s2 + 1);
            rest.trim();
            if (tok == "force") force = true;
            else if (tok == "allow-downgrade") allowDowngrade = true;
            else ch = tok;
        }
        String why;
        if (!start(ch, sub == "now", force, allowDowngrade, why)) { ok = false; return "update: " + why; }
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
        p.end();
    }
    String target;
    if (p.begin("ezhome", true)) {
        target = p.getString(kTargetKey, "");
        p.end();
    }
    const esp_partition_t* run = esp_ota_get_running_partition();
    g_reset = homestatus::resetName((int)esp_reset_reason(), target.length() > 0);
    g_result = homestatus::bootOtaResult(target.c_str(), run ? run->label : "");
    if (g_result != homestatus::OtaResult::kIdle) g_resultAt = 0;
    esp_ota_img_states_t st;
    if (run && esp_ota_get_state_partition(run, &st) == ESP_OK && st == ESP_OTA_IMG_PENDING_VERIFY) {
        // Keep kTargetKey until the image is confirmed, so a rollback
        // reboot is still reported as rolled_back.
        g_pendingVerify = true;
        Serial.printf("ota: new image in %s pending verification\n", run->label);
    } else {
        raiseFloor();
        if (target.length()) saveTarget(nullptr);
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
        saveTarget(g_target);
        Serial.flush();
        ESP.restart();
    }
    if (g_pendingVerify) {
        bool wifiOk = !homecfg::wifiConfigured() || homecfg::wifiConnected() || homecfg::wifiHeld();
        if (g_meshOk && wifiOk && now >= kConfirmAfterMs) {
            g_pendingVerify = false;
            esp_ota_mark_app_valid_cancel_rollback();
            raiseFloor();
            saveTarget(nullptr);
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

bool startCheck(const String& ch, String& why) { return start(ch, false, false, false, why); }
bool startUpdate(const String& ch, bool force, String& why) {
    return start(ch, true, force, false, why);
}

State state() { return g_state; }

bool busy() { return g_busy; }
homestatus::OtaResult lastResult() { return g_result; }
int32_t lastResultAt() { return g_resultAt; }
const char* resetReason() { return g_reset; }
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
