#include "store_pubkey.h"

// Ed25519 public half of the package store signing keypair. The
// private key lives only in the STORE_SIGNING_PRIVKEY GitHub Actions
// secret; CI signs every store package's manifest and each channel's
// index.json with it. Rotating it means shipping a firmware with the
// new key first (see CLAUDE.md, "Packages").
const uint8_t kStoreSigningPubkey[STORE_SIGNING_PUBKEY_SIZE] = {
    0x36, 0xb0, 0x5e, 0x45, 0x2c, 0xe8, 0x0c, 0xe8,
    0xbe, 0xa5, 0xf6, 0x1c, 0x4e, 0x3e, 0xd0, 0xe4,
    0x95, 0xfe, 0x04, 0xea, 0x2e, 0x91, 0xd6, 0xcf,
    0x4f, 0x68, 0x5a, 0x2b, 0x6a, 0x0e, 0xf6, 0x1b,
};

bool store_signing_configured() {
    for (size_t i = 0; i < STORE_SIGNING_PUBKEY_SIZE; ++i) {
        if (kStoreSigningPubkey[i] != 0) return true;
    }
    return false;
}

bool store_dev_build() {
#if defined(EZ_STORE_DEV) && EZ_STORE_DEV
    return true;
#else
    return false;
#endif
}
