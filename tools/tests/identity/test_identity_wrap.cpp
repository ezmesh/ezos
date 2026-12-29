// Host test for the passphrase wrap ceremony (src/mesh/identity_wrap.cpp):
// blobs sealed by the earlier Lua implementation still unlock, and
// wrap / unlock / change / unwrap round-trip with the NVS fake, including
// wrong passphrases and interrupted operations. The Meshtastic hooks
// below follow the rules of the device hooks in meshtastic_bindings.cpp.
// Run: sh tools/tests/identity/run.sh
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include "mesh/identity.h"
#include "mesh/identity_wrap.h"
#include <Preferences.h>
#include <Ed25519.h>
#include "fixtures_lua.h"

static int failures = 0;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d: CHECK(%s)\n", __FILE__, __LINE__, #c); failures++; } } while (0)

using Bytes = std::vector<uint8_t>;
static std::string nk(const char* k) { return std::string("meshcore/") + k; }
static bool has(const char* k) { return fake_nvs::store().count(nk(k)) > 0; }
static Bytes get(const char* k) { return fake_nvs::store()[nk(k)].bytes; }
static void put(const char* k, const uint8_t* p, size_t n) { fake_nvs::store()[nk(k)] = {false, Bytes(p, p + n)}; }
static void del(const char* k) { fake_nvs::store().erase(nk(k)); }
static const uint8_t* P(const char* s) { return reinterpret_cast<const uint8_t*>(s); }

// ---- Fake Meshtastic key state (mirrors meshtastic_bindings.cpp) ----
static Identity* g_id = nullptr;  // identity the hooks consult for "locked"
static Bytes g_mtRam;             // key in RAM, empty = none
static bool g_mtFromWrap = false;
static bool g_mtDeleteFails = false;
static int g_mtGenerated = 0;

static bool locked() { return g_id ? g_id->isLocked() : Identity::hasWrappedBlob(); }
static bool hKeyForWrap(uint8_t out[32]) {
    if (locked()) return false;
    if (g_mtRam.empty()) {
        if (has("mt_x25519")) g_mtRam = get("mt_x25519");
        else {
            g_mtRam.assign(32, (uint8_t)(0xA0 + ++g_mtGenerated));
            if (!Identity::hasWrappedBlob()) put("mt_x25519", g_mtRam.data(), 32);
        }
        g_mtFromWrap = false;
    }
    if (g_mtFromWrap) return false;
    memcpy(out, g_mtRam.data(), 32);
    return true;
}
static bool hLoad(const uint8_t k[32]) {
    if (locked()) return false;
    g_mtRam.assign(k, k + 32); g_mtFromWrap = true; return true;
}
static bool hDeletePlain() {
    if (g_mtDeleteFails || !Identity::hasWrappedBlob() || locked() || g_mtRam.empty()) return false;
    del("mt_x25519"); g_mtFromWrap = true; return true;
}
static bool hWritePlain(const uint8_t k[32]) {
    if (!Identity::hasWrappedBlob() || locked()) return false;
    put("mt_x25519", k, 32); g_mtRam.assign(k, k + 32); g_mtFromWrap = false; return true;
}
static bool hHasPlain() { return has("mt_x25519"); }
static const IdWrapKeyHooks kHooks = {hKeyForWrap, hLoad, hDeletePlain, hWritePlain, hHasPlain};

// Simulated reboot: fresh Identity, Meshtastic RAM state gone.
static Identity* boot() {
    static Identity* cur = nullptr;
    delete cur;
    cur = new Identity();
    g_id = cur;
    g_mtRam.clear(); g_mtFromWrap = false;
    CHECK(cur->init());
    return cur;
}

static bool canSignAs(const Identity& id, const uint8_t* pub) {
    uint8_t m = 7, sig[64];
    return id.sign(&m, 1, sig) && Identity::verify(&m, 1, sig, pub);
}

static bool unlockOk(Identity* id, const char* pw) {
    const char* err = "unset";
    bool ok = id->unlockWithPassphrase(P(pw), strlen(pw), nullptr, &kHooks, &err);
    if (!ok) fprintf(stderr, "unlock(%s): %s\n", pw, err);
    return ok && err == nullptr;
}

static const char* unlockErr(Identity* id, const char* pw) {
    const char* err = nullptr;
    return id->unlockWithPassphrase(P(pw), strlen(pw), nullptr, &kHooks, &err) ? "ok" : err;
}

// A device wrapped by the Lua implementation: pubkey + name + blob.
static void installFixture(const uint8_t* blob, size_t n) {
    fake_nvs::store().clear();
    put("pubkey", kFxPub, 32);
    fake_nvs::store()[nk("nodename")] = {true, Bytes{'F', 'x'}};
    put("id_wrap", blob, n);
}

static void fixtureTests() {
    // v2 with the Meshtastic key: unlocks, same identity and key.
    installFixture(kFxV2Mt, sizeof(kFxV2Mt));
    Identity* id = boot();
    CHECK(id->isLocked());
    CHECK(strcmp(unlockErr(id, "wrong-pass"), "auth failed") == 0);
    CHECK(id->isLocked());
    CHECK(unlockOk(id, kFxPass1));
    CHECK(!id->isLocked() && canSignAs(*id, kFxPub));
    CHECK(g_mtRam == Bytes(kFxMt, kFxMt + 32) && g_mtFromWrap);
    CHECK(get("id_wrap") == Bytes(kFxV2Mt, kFxV2Mt + sizeof(kFxV2Mt)));  // untouched
    CHECK(!has("privkey") && !has("mt_x25519"));
    uint8_t out[32];
    CHECK(!hKeyForWrap(out));  // key from the blob is not handed out again

    // The same blob after the Lua change().
    installFixture(kFxV2MtChanged, sizeof(kFxV2MtChanged));
    id = boot();
    CHECK(strcmp(unlockErr(id, kFxPass1), "auth failed") == 0);
    CHECK(unlockOk(id, kFxPass2));
    CHECK(canSignAs(*id, kFxPub) && g_mtRam == Bytes(kFxMt, kFxMt + 32));

    // v2 without a Meshtastic key, plaintext key in NVS: unlock re-seals
    // with that key and deletes the plaintext.
    installFixture(kFxV2NoMt, sizeof(kFxV2NoMt));
    put("mt_x25519", kFxMt, 32);
    id = boot();
    CHECK(unlockOk(id, kFxPass3));
    CHECK(canSignAs(*id, kFxPub));
    CHECK(!has("mt_x25519") && get("id_wrap")[4] == 2 && get("id_wrap").size() == 154);
    id = boot();
    CHECK(unlockOk(id, kFxPass3));
    CHECK(g_mtRam == Bytes(kFxMt, kFxMt + 32));

    // v1 without any Meshtastic key: unlock adds a fresh one to the blob.
    installFixture(kFxV1, sizeof(kFxV1));
    id = boot();
    CHECK(unlockOk(id, kFxPass4));
    CHECK(canSignAs(*id, kFxPub));
    Bytes fresh = g_mtRam;
    CHECK(fresh.size() == 32 && !has("mt_x25519") && get("id_wrap")[4] == 2);
    id = boot();
    CHECK(unlockOk(id, kFxPass4));
    CHECK(g_mtRam == fresh);

    // Remove passphrase on a Lua-wrapped device restores both keys.
    const char* err = nullptr;
    CHECK(id->unwrapWithPassphrase(P(kFxPass4), strlen(kFxPass4), &kHooks, &err));
    CHECK(!has("id_wrap") && get("privkey") == Bytes(kFxPriv, kFxPriv + 64));
    CHECK(get("mt_x25519") == fresh);
    id = boot();
    CHECK(!id->isLocked() && canSignAs(*id, kFxPub));
}

static void roundTrip() {
    fake_nvs::store().clear();
    Identity* id = boot();
    Bytes priv = get("privkey"), pub = get("pubkey");
    uint8_t mt[32];
    CHECK(hKeyForWrap(mt));  // first use creates and stores the key
    Bytes mtKey(mt, mt + 32);
    CHECK(get("mt_x25519") == mtKey);

    const char* err = nullptr;
    CHECK(!id->wrapWithPassphrase(P("abc"), 3, &kHooks, &err) && strcmp(err, "passphrase too short") == 0);
    CHECK(!id->wrapWithPassphrase(P(""), 0, &kHooks, &err));
    CHECK(id->unwrapWithPassphrase(P("pw-one"), 6, &kHooks, &err) == false && strcmp(err, "not wrapped") == 0);
    CHECK(id->wrapWithPassphrase(P("pw-one"), 6, &kHooks, &err) && err == nullptr);
    CHECK(!has("privkey") && !has("mt_x25519") && has("id_wrap"));
    Bytes blob = get("id_wrap");
    CHECK(blob.size() == 154 && memcmp(blob.data(), "EZL1\x02\x01", 6) == 0);
    CHECK(blob[6] == 0xA0 && blob[7] == 0x86 && blob[8] == 0x01 && blob[9] == 0);  // 100000
    CHECK(!id->wrapWithPassphrase(P("pw-one"), 6, &kHooks, &err) && strcmp(err, "already wrapped") == 0);
    CHECK(canSignAs(*id, pub.data()));  // still usable in RAM

    id = boot();
    CHECK(id->isLocked() && !canSignAs(*id, pub.data()));
    CHECK(!hKeyForWrap(mt));
    CHECK(!id->unwrapWithPassphrase(P("pw-one"), 6, &kHooks, &err) && strcmp(err, "unlock first") == 0);
    CHECK(!id->wrapWithPassphrase(P("pw-one"), 6, &kHooks, &err));
    CHECK(strcmp(unlockErr(id, "pw-two"), "auth failed") == 0);
    CHECK(strcmp(unlockErr(id, ""), "passphrase required") == 0);
    CHECK(unlockOk(id, "pw-one"));
    CHECK(canSignAs(*id, pub.data()) && g_mtRam == mtKey);
    CHECK(strcmp(unlockErr(id, "pw-one"), "not locked") == 0);

    // Change: wrong old passphrase leaves the blob as it is.
    CHECK(!id->changePassphrase(P("nope-nope"), 9, P("pw-two"), 6, &kHooks, &err) && strcmp(err, "auth failed") == 0);
    CHECK(get("id_wrap") == blob);
    CHECK(!id->changePassphrase(P("pw-one"), 6, P("pw"), 2, &kHooks, &err) && strcmp(err, "passphrase too short") == 0);
    CHECK(id->changePassphrase(P("pw-one"), 6, P("pw-two"), 6, &kHooks, &err));
    CHECK(get("id_wrap") != blob && get("id_wrap").size() == 154);

    id = boot();
    CHECK(strcmp(unlockErr(id, "pw-one"), "auth failed") == 0);
    CHECK(unlockOk(id, "pw-two"));
    CHECK(g_mtRam == mtKey);

    // Unwrap: wrong passphrase refused, then plaintext keys back.
    CHECK(!id->unwrapWithPassphrase(P("pw-one"), 6, &kHooks, &err) && strcmp(err, "auth failed") == 0);
    CHECK(has("id_wrap") && !has("privkey"));
    CHECK(id->unwrapWithPassphrase(P("pw-two"), 6, &kHooks, &err));
    CHECK(!has("id_wrap") && get("privkey") == priv && get("mt_x25519") == mtKey);
    id = boot();
    CHECK(!id->isLocked() && canSignAs(*id, pub.data()) && get("pubkey") == pub);

    // Change also works while locked (it only needs the old passphrase).
    CHECK(id->wrapWithPassphrase(P("pw-one"), 6, &kHooks, &err, 1000));
    id = boot();
    CHECK(id->changePassphrase(P("pw-one"), 6, P("pw-three"), 8, &kHooks, &err, 1000));
    CHECK(id->isLocked());
    CHECK(unlockOk(id, "pw-three") && g_mtRam == mtKey);
}

static void interrupted() {
    // Power cut after id_wrap was written but before the plaintext key
    // was deleted: boot discards the wrap.
    fake_nvs::store().clear();
    Identity* id = boot();
    Bytes priv = get("privkey");
    const char* err = nullptr;
    CHECK(id->wrapWithPassphrase(P("pw-cut-1"), 8, &kHooks, &err, 1000));
    put("privkey", priv.data(), priv.size());
    id = boot();
    CHECK(!id->isLocked() && !has("id_wrap") && get("privkey") == priv);

    // Cut between the Ed25519 and Meshtastic deletes (simulated by a
    // failing delete): the wrap holds, unlock removes the leftover.
    uint8_t mt[32];
    CHECK(hKeyForWrap(mt));
    g_mtDeleteFails = true;
    CHECK(!id->wrapWithPassphrase(P("pw-cut-2"), 8, &kHooks, &err, 1000));
    CHECK(err && strstr(err, "Meshtastic"));
    g_mtDeleteFails = false;
    CHECK(has("mt_x25519") && !has("privkey") && has("id_wrap"));
    id = boot();
    CHECK(unlockOk(id, "pw-cut-2"));
    CHECK(!has("mt_x25519") && g_mtRam == Bytes(mt, mt + 32));

    // Corrupt blob: unlock reports it and leaves the device locked.
    Bytes b = get("id_wrap");
    b[0] = 'X';
    put("id_wrap", b.data(), b.size());
    id = boot();
    CHECK(strcmp(unlockErr(id, "pw-cut-2"), "bad magic") == 0 && id->isLocked());
    b = get("id_wrap");
    b[0] = 'E';
    b.back() ^= 1;  // flip a tag bit
    put("id_wrap", b.data(), b.size());
    id = boot();
    CHECK(strcmp(unlockErr(id, "pw-cut-2"), "auth failed") == 0 && id->isLocked());
    b.resize(30);
    put("id_wrap", b.data(), b.size());
    id = boot();
    CHECK(strcmp(unlockErr(id, "pw-cut-2"), "truncated nonce") == 0);
}

static void parser() {
    idwrap::Parsed p;
    CHECK(idwrap::parse(kFxV2Mt, sizeof(kFxV2Mt), &p) == nullptr);
    CHECK(p.version == 2 && p.iters == 100000 && p.saltLen == 16 && p.nonceLen == 12 && p.ctLen == 112);
    CHECK(idwrap::parse(kFxV1, sizeof(kFxV1), &p) == nullptr && p.version == 1 && p.ctLen == 80);
    Bytes b(kFxV1, kFxV1 + sizeof(kFxV1));
    b[4] = 3;
    CHECK(strcmp(idwrap::parse(b.data(), b.size(), &p), "version mismatch") == 0);
    b[4] = 1; b[5] = 2;
    CHECK(strcmp(idwrap::parse(b.data(), b.size(), &p), "unsupported kdf") == 0);
    CHECK(strcmp(idwrap::parse(b.data(), 5, &p), "too short") == 0);
    // Every truncation is rejected without reading past the end.
    for (size_t n = 0; n < sizeof(kFxV2Mt); n++) CHECK(idwrap::parse(kFxV2Mt, n, &p) != nullptr);
}

int main() {
    parser();
    fixtureTests();
    roundTrip();
    interrupted();
    if (failures) { fprintf(stderr, "identity_wrap: %d failure(s)\n", failures); return 1; }
    printf("identity_wrap: ok\n");
    return 0;
}
