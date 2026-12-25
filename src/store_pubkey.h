// Package store signing public key (issue #206 phase 2).
//
// The on-device App Store (lua/screens/apps/store.lua) downloads a
// signed package index (index.json + index.json.sig) and every store
// package carries manifest.sig, an Ed25519 signature over its
// manifest.json. Both are verified against the 32-byte key below.
//
// This is a separate keypair from the OTA key (ota_pubkey.h): a leaked
// store key lets an attacker publish Lua packages, a leaked OTA key
// lets them replace the whole firmware. Keeping them apart limits the
// damage and lets each be rotated on its own.
//
// The private half is the base64 seed in the STORE_SIGNING_PRIVKEY
// GitHub Actions secret (same format tools/ota/gen_signing_key.py
// prints). Rotation steps are in CLAUDE.md, "Packages".

#pragma once

#include <stdint.h>
#include <stddef.h>

constexpr size_t STORE_SIGNING_PUBKEY_SIZE = 32;

extern const uint8_t kStoreSigningPubkey[STORE_SIGNING_PUBKEY_SIZE];

// True once kStoreSigningPubkey holds a real key (not all zero).
bool store_signing_configured();

// True in builds made with -DEZ_STORE_DEV=1. Such builds let the Lua
// side replace the store key and index URL from prefs (pkg_dev_key,
// pkg_dev_url) so the store can be tested against a locally signed
// index. Release builds never define it.
bool store_dev_build();
