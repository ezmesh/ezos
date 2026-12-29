// Known-answer and cross-check tests for src/util/pbkdf2_sha256.cpp.
//
// Vectors: the PBKDF2-HMAC-SHA256 analogues of the RFC 6070 cases (as
// published in RFC 7914 section 11 and widely reproduced), outputs that
// the previous PSA_ALG_PBKDF2_HMAC firmware path returned on a T-Deck,
// and a randomized comparison against OpenSSL's PKCS5_PBKDF2_HMAC.
#include "util/pbkdf2_sha256.h"

#include <openssl/evp.h>
#include <openssl/hmac.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

static int failures = 0;

static std::string hex(const uint8_t* p, size_t n) {
    std::string s;
    char b[3];
    for (size_t i = 0; i < n; i++) { snprintf(b, 3, "%02x", p[i]); s += b; }
    return s;
}

static void kat(const char* name, const std::string& pw, const std::string& salt,
                uint32_t iters, const char* want) {
    size_t n = strlen(want) / 2;
    std::vector<uint8_t> out(n);
    bool ok = ezcrypto::pbkdf2Sha256Soft((const uint8_t*)pw.data(), pw.size(),
                                         (const uint8_t*)salt.data(), salt.size(),
                                         iters, out.data(), n);
    std::string got = hex(out.data(), n);
    if (!ok || got != want) {
        printf("FAIL %s\n  got  %s\n  want %s\n", name, got.c_str(), want);
        failures++;
    } else {
        printf("ok   %s\n", name);
    }
}

static bool countCb(uint32_t done, uint32_t, void* ctx) {
    *static_cast<uint32_t*>(ctx) = done;
    return done < 50;  // abort at the first report >= 50
}

// The lockscreen PIN derivation that shipped in Lua before issue #449
// (lua/services/lockscreen.lua hash_input before the move to
// ez.crypto.pbkdf2_sha256), transcribed step for step:
//   u = hmac(pin, salt .. "\0\0\0\1"); t = u
//   repeat iters-1 times: u = hmac(pin, u); t = t xor u
// Stored lock_secret hashes were made by this loop, so the C++ path must
// return the same 32 bytes for them to keep verifying.
static std::string legacyLockscreenKdf(const std::string& pin, const std::string& salt,
                                       uint32_t iters) {
    auto hmac = [&](const std::string& msg) {
        unsigned char md[32];
        unsigned int len = 32;
        HMAC(EVP_sha256(), pin.data(), (int)pin.size(), (const unsigned char*)msg.data(),
             msg.size(), md, &len);
        return std::string((const char*)md, 32);
    };
    std::string u = hmac(salt + std::string("\0\0\0\1", 4));
    std::string t = u;
    for (uint32_t i = 2; i <= iters; i++) {
        u = hmac(u);
        for (size_t k = 0; k < 32; k++) t[k] ^= u[k];
    }
    return t;
}

static void lockscreenCompat(const char* name, const std::string& pin, const std::string& salt,
                             const char* want) {
    std::string legacy = legacyLockscreenKdf(pin, salt, 50000);
    uint8_t out[32];
    bool ok = ezcrypto::pbkdf2Sha256Soft((const uint8_t*)pin.data(), pin.size(),
                                         (const uint8_t*)salt.data(), salt.size(), 50000, out, 32);
    std::string a = hex((const uint8_t*)legacy.data(), 32), b = hex(out, 32);
    if (!ok || a != b || b != want) {
        printf("FAIL %s\n  legacy %s\n  pbkdf2 %s\n  want   %s\n", name, a.c_str(),
               b.c_str(), want);
        failures++;
    } else {
        printf("ok   %s\n", name);
    }
}

int main() {
    kat("rfc6070-style c=1", "password", "salt", 1,
        "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b");
    kat("rfc6070-style c=2", "password", "salt", 2,
        "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43");
    kat("rfc6070-style c=4096", "password", "salt", 4096,
        "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a");
    kat("rfc6070-style long", "passwordPASSWORDpassword",
        "saltSALTsaltSALTsaltSALTsaltSALTsalt", 4096,
        "348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1c635518c7dac47e9");
    kat("rfc6070-style NUL", std::string("pass\0word", 9), std::string("sa\0lt", 5), 4096,
        "89b69d0516f829893c696226650a8687");
    kat("rfc7914 sec11 c=1 64B", "passwd", "salt", 1,
        "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc"
        "49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783");
    kat("rfc7914 sec11 c=80000 64B", "Password", "NaCl", 80000,
        "4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56"
        "a1d425a1225833549adb841b51c9b3176a272bdebba1d078478f62b397f33c8d");
    // Produced by the PSA_ALG_PBKDF2_HMAC firmware path (pre-change) on hardware.
    kat("old firmware path 1000x32", "correct horse battery staple", "ezos-old-path-salt", 1000,
        "696559a03410c602e154386f973e5393510d59d9775a6bd034430a3e45efb00c");
    kat("old firmware path empty pw 70B", "", "x", 7,
        "95a344176a702a915a9126951aefb63a98ea054a23975821f02669b7dcb3092298f41db1"
        "6ed0364b61bdab1f9038a146fa93dc4ba9ba465ba74b7ff25ee456245dcf8a656cab");

    // Lockscreen secrets stored by the old Lua KDF (issue #449).
    lockscreenCompat("lockscreen legacy pin", "482915", std::string(16, 's'), 
                     "69fddcf53add4224fa31f4d7e4d7246c1892dcc774c83d57557c94817c567798");
    lockscreenCompat("lockscreen legacy passphrase", "hunter2 hunter2",
                     std::string("\x01\x00\xff\x10" "salt-16-byte", 16),
                     "60eff81b7ba92f7aed0394ffd3c6df3a0e6c8c2ab6ed60b64c8f6b3a6b8ddbf8");

    // Random cross-check, covering passwords > 64 bytes (pre-hashed key)
    // and salts that straddle block boundaries.
    srand(1234);
    for (int t = 0; t < 300; t++) {
        std::string pw(rand() % 150, 0), salt(1 + rand() % 130, 0);
        for (auto& c : pw) c = (char)rand();
        for (auto& c : salt) c = (char)rand();
        uint32_t it = 1 + rand() % 40;
        size_t n = 1 + rand() % 100;
        std::vector<uint8_t> a(n), b(n);
        ezcrypto::pbkdf2Sha256Soft((const uint8_t*)pw.data(), pw.size(),
                                   (const uint8_t*)salt.data(), salt.size(), it, a.data(), n);
        PKCS5_PBKDF2_HMAC(pw.data(), (int)pw.size(), (const unsigned char*)salt.data(),
                          (int)salt.size(), (int)it, EVP_sha256(), (int)n, b.data());
        if (a != b) { printf("FAIL random case %d\n", t); failures++; break; }
    }
    printf("ok   300 random cases vs OpenSSL\n");

    // Abort via the progress callback wipes the output and reports failure.
    uint32_t seen = 0;
    uint8_t out[32];
    memset(out, 0xAA, sizeof out);
    bool r = ezcrypto::pbkdf2Sha256Soft((const uint8_t*)"p", 1, (const uint8_t*)"s", 1,
                                        1000, out, 32, countCb, &seen, 10);
    bool zero = true;
    for (uint8_t c : out) zero &= c == 0;
    if (r || seen != 51 || !zero) { printf("FAIL progress abort\n"); failures++; }
    else printf("ok   progress abort\n");

    if (failures) { printf("%d failure(s)\n", failures); return 1; }
    printf("all passed\n");
    return 0;
}
