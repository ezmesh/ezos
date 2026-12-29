// Command-line crypto for gen_fixtures.lua: lets the pre-C++ Lua
// implementation of services/identity_lock run on the host with real
// PBKDF2 / AES-GCM (OpenSSL through tools/tests/history/ez_crypto_openssl.cpp).
// All arguments and outputs are hex.
//   fixture_crypto keygen <seed hex>                -> priv(64) pub(32)
//   fixture_crypto pbkdf2 <pw> <salt> <iters> <len>  -> key
//   fixture_crypto gcm_enc <key> <nonce> <pt> <aad>  -> ct||tag
//   fixture_crypto gcm_dec <key> <nonce> <ct> <aad>  -> pt, or exit 1
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <Ed25519.h>
#include "util/ez_crypto.h"

static std::vector<uint8_t> unhex(const char* s) {
    std::vector<uint8_t> v;
    for (size_t i = 0; s[i] && s[i + 1]; i += 2) {
        char b[3] = {s[i], s[i + 1], 0};
        v.push_back((uint8_t)strtoul(b, nullptr, 16));
    }
    return v;
}

static void puthex(const uint8_t* p, size_t n) {
    for (size_t i = 0; i < n; i++) printf("%02x", p[i]);
}

int main(int argc, char** argv) {
    if (argc < 3) return 2;
    std::string cmd = argv[1];
    if (cmd == "keygen") {
        auto seed = unhex(argv[2]);
        uint8_t priv[64] = {}, pub[32];
        memcpy(priv, seed.data(), 32);
        Ed25519::derivePublicKey(pub, priv);
        memcpy(priv + 32, pub, 32);
        puthex(priv, 64); printf(" "); puthex(pub, 32); printf("\n");
        return 0;
    }
    if (argc < 6) return 2;
    if (cmd == "pbkdf2") {
        auto pw = unhex(argv[2]), salt = unhex(argv[3]);
        size_t len = strtoul(argv[5], nullptr, 10);
        std::vector<uint8_t> out(len);
        if (!ezcrypto::pbkdf2Sha256(pw.data(), pw.size(), salt.data(), salt.size(),
                                    strtoul(argv[4], nullptr, 10), out.data(), len)) return 1;
        puthex(out.data(), len); printf("\n");
        return 0;
    }
    auto key = unhex(argv[2]), nonce = unhex(argv[3]), in = unhex(argv[4]), aad = unhex(argv[5]);
    if (cmd == "gcm_enc") {
        std::vector<uint8_t> out(in.size() + 16);
        if (!ezcrypto::aesGcmEncrypt(key.data(), key.size(), nonce.data(), nonce.size(),
                                     aad.data(), aad.size(), in.data(), in.size(), out.data()))
            return 1;
        puthex(out.data(), out.size()); printf("\n");
        return 0;
    }
    if (cmd == "gcm_dec") {
        if (in.size() < 16) return 1;
        std::vector<uint8_t> out(in.size() - 16 + 1);
        if (!ezcrypto::aesGcmDecrypt(key.data(), key.size(), nonce.data(), nonce.size(),
                                     aad.data(), aad.size(), in.data(), in.size(), out.data()))
            return 1;
        puthex(out.data(), in.size() - 16); printf("\n");
        return 0;
    }
    return 2;
}
