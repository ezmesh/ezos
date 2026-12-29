#pragma once

#include <cstdint>
#include <cstddef>

struct IdWrapKeyHooks;  // identity_wrap.h

// Maximum node name length
constexpr size_t MAX_NODE_NAME = 16;

// Ed25519 key sizes
// Note: rweather/Crypto uses 64-byte private keys (32-byte seed + 32-byte derived)
constexpr size_t ED25519_PRIVATE_KEY_SIZE = 64;
constexpr size_t ED25519_PUBLIC_KEY_SIZE = 32;
constexpr size_t ED25519_SIGNATURE_SIZE = 64;

// Node identity management
// Handles Ed25519 keypair generation, storage, and signing/verification
class Identity {
public:
    Identity();
    ~Identity() = default;

    // Initialize identity (loads from NVS or generates new keypair)
    bool init();

    // Get path hash (first byte of public key, used for routing)
    uint8_t getPathHash() const { return _publicKey[0]; }

    // Get our node name
    const char* getNodeName() const { return _nodeName; }

    // Set node name (persisted to NVS)
    bool setNodeName(const char* name);

    // Get short ID string (first 3 bytes of pubkey as hex, 7 chars including null)
    void getShortId(char* buffer) const;

    // Get full ID string (first 6 bytes of pubkey as hex, 13 chars including null)
    void getFullId(char* buffer) const;

    // Get public key (32 bytes)
    const uint8_t* getPublicKey() const { return _publicKey; }

    // Get public key as hex string (requires 65 byte buffer: 64 hex chars + null)
    void getPublicKeyHex(char* buffer) const;

    // Get public key fingerprint (first 8 hex chars of public key)
    void getPublicKeyFingerprint(char* buffer) const;

    // Sign a message using Ed25519
    // Returns true on success, signature is 64 bytes
    bool sign(const uint8_t* message, size_t messageLen, uint8_t* signature) const;

    // Verify a signature using a public key
    // Returns true if signature is valid
    static bool verify(const uint8_t* message, size_t messageLen,
                       const uint8_t* signature, const uint8_t* publicKey);

    // Reset identity (generates new keypair, clears name)
    bool reset();

    // True when an encrypted-at-rest wrapped key blob is present in NVS
    // (`id_wrap`) but the plaintext keypair has not been loaded yet.
    // In this state `_hasKeypair` is false and mesh init must be
    // deferred until `unlockWithPassphrase()` succeeds.
    bool isLocked() const { return _locked; }

    // Passphrase wrap ceremony (issue #118). The private keys never
    // leave C++: Lua passes only the passphrase. Implemented in
    // identity_wrap.cpp, which also documents the `id_wrap` blob format.
    // `mt` gives access to the Meshtastic X25519 key that v2 blobs also
    // carry; nullptr means no Meshtastic key. Every call returns false
    // and sets *err (a static string) on failure.
    //
    // wrapWithPassphrase: seal the running keypair (and the Meshtastic
    //   key) under a new passphrase, then delete the plaintext copies.
    // unlockWithPassphrase: decrypt id_wrap on a locked device and load
    //   the keys into RAM; `nodeName` (optional) overrides the stored name.
    // unwrapWithPassphrase: "remove passphrase" -- write the plaintext
    //   keys back to NVS, then delete id_wrap. Only while unlocked.
    // changePassphrase: re-seal id_wrap under a new passphrase.
    bool wrapWithPassphrase(const uint8_t* pw, size_t pwLen, const IdWrapKeyHooks* mt,
                            const char** err, uint32_t iterations = 0);
    bool unlockWithPassphrase(const uint8_t* pw, size_t pwLen, const char* nodeName,
                              const IdWrapKeyHooks* mt, const char** err);
    bool unwrapWithPassphrase(const uint8_t* pw, size_t pwLen, const IdWrapKeyHooks* mt,
                              const char** err);
    bool changePassphrase(const uint8_t* oldPw, size_t oldLen, const uint8_t* newPw,
                          size_t newLen, const IdWrapKeyHooks* mt, const char** err,
                          uint32_t iterations = 0);

    // Feed an unwrapped keypair into a locked identity. Used by
    // unlockWithPassphrase. Returns false unless the device is locked and
    // the pair is the one it was locked with. Sets `_hasKeypair` and
    // clears the locked flag on success.
    bool unlock(const uint8_t* privateKey, const uint8_t* publicKey,
                const char* nodeName);

    // Persist the current name field only -- used when the user renames
    // a locked identity after unlock without invalidating the wrapped
    // blob. Must NOT touch `privkey`, or the next boot would see both
    // `privkey` and `id_wrap` present and roll back to unencrypted state.
    bool saveNodeNameOnly();

    // True when privateKey (rweather 32-byte seed in a 64-byte slot)
    // derives publicKey.
    static bool keypairMatches(const uint8_t* privateKey, const uint8_t* publicKey);
    // Derive a 32-byte purpose-bound key from the private key with
    // HKDF-SHA256 (empty salt, `info` as the context label). The private
    // key itself never leaves this class; callers get only the derived
    // key. Returns false while locked or without a keypair.
    bool deriveKey(const char* info, uint8_t out[32]) const;

    static bool hasWrappedBlob();
    static bool readWrappedBlob(uint8_t* out, size_t* outLen, size_t maxLen);
    static bool writeWrappedBlob(const uint8_t* blob, size_t len);
    static bool deleteWrappedBlob();
    static bool deletePlainPrivateKey();
    // Restore the plaintext private key during unwrapWithPassphrase. Only
    // while unlocked, with a wrapped blob present, and only this
    // identity's own private key.
    bool writePlainPrivateKey(const uint8_t* privateKey);

    // Calculate shared secret with another node using ECDH (X25519)
    // Converts Ed25519 keys to X25519 internally
    // sharedSecret must be 32 bytes
    bool calcSharedSecret(const uint8_t* otherEd25519PubKey, uint8_t* sharedSecret) const;

    // Static helper: Convert Ed25519 public key to X25519 public key
    // Both arrays must be 32 bytes
    static bool ed25519PubKeyToX25519(const uint8_t* ed25519PubKey, uint8_t* x25519PubKey);

private:
    char _nodeName[MAX_NODE_NAME + 1];
    uint8_t _privateKey[ED25519_PRIVATE_KEY_SIZE];
    uint8_t _publicKey[ED25519_PUBLIC_KEY_SIZE];
    bool _hasKeypair = false;
    bool _locked = false;

    bool loadFromNVS();
    bool saveToNVS();
    bool generateKeypair();
};
