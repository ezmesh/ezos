// Host test for the NVS rules in src/mesh/identity.cpp: which key entries
// each operation may write or delete, with and without a wrapped
// (passphrase-protected) private key. Run: sh tools/tests/identity/run.sh
#include <cstdio>
#include <cstdlib>
#include "mesh/identity.h"
#include <Preferences.h>
#include <Ed25519.h>

static int failures = 0;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d: CHECK(%s)\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static bool canSign(const Identity& id) { uint8_t m = 0, sig[64]; return id.sign(&m, 1, sig); }
static bool has(const char* k) { return fake_nvs::store().count(std::string("meshcore/") + k) > 0; }
static std::vector<uint8_t> get(const char* k) { return fake_nvs::store()[std::string("meshcore/") + k].bytes; }

int main() {
    // Fresh device: a keypair and name are generated and stored.
    fake_nvs::store().clear();
    Identity a;
    CHECK(a.init());
    CHECK(canSign(a) && !a.isLocked());
    CHECK(has("privkey") && has("pubkey") && has("nodename"));
    std::vector<uint8_t> priv = get("privkey");
    std::vector<uint8_t> pub = get("pubkey");

    // Wrap ceremony: blob first, then the plaintext key.
    uint8_t blob[40] = {1, 2, 3};
    CHECK(!Identity::deletePlainPrivateKey());   // no wrapped copy yet
    CHECK(has("privkey"));
    CHECK(Identity::writeWrappedBlob(blob, sizeof(blob)));
    CHECK(Identity::deletePlainPrivateKey());
    CHECK(!has("privkey") && has("id_wrap"));
    CHECK(!Identity::deleteWrappedBlob());       // only copy: refused
    CHECK(has("id_wrap"));

    // Renaming while unlocked in RAM must not write the plaintext key.
    CHECK(a.setNodeName("Renamed"));
    CHECK(!has("privkey") && has("id_wrap"));
    { auto n = get("nodename"); CHECK(std::string(n.begin(), n.end()) == "Renamed"); }
    CHECK(!a.reset());
    CHECK(!has("privkey") && has("id_wrap"));

    // Next boot: locked, wrap intact.
    Identity b;
    CHECK(b.init());
    CHECK(b.isLocked() && !canSign(b) && has("id_wrap"));
    // Renaming while locked: name only, no all-zero key written.
    CHECK(b.setNodeName("LockedName"));
    CHECK(!has("privkey") && has("id_wrap"));

    // Unlock refuses a key that is not this device's identity.
    uint8_t otherPriv[64] = {}, otherPub[32];
    Ed25519::generatePrivateKey(otherPriv);
    Ed25519::derivePublicKey(otherPub, otherPriv);
    CHECK(!b.unlock(otherPriv, otherPub, nullptr));      // foreign pair
    CHECK(!b.unlock(otherPriv, pub.data(), nullptr));    // wrong private key
    CHECK(b.isLocked());
    CHECK(Identity::keypairMatches(priv.data(), pub.data()));
    CHECK(!Identity::keypairMatches(otherPriv, pub.data()));
    CHECK(b.unlock(priv.data(), pub.data(), nullptr));
    CHECK(!b.isLocked() && canSign(b));
    CHECK(b.setNodeName("AfterUnlock"));
    CHECK(!has("privkey") && has("id_wrap"));

    // Remove passphrase: plaintext back, then the blob can go.
    Preferences p; p.begin("meshcore", false);
    p.putBytes("privkey", priv.data(), priv.size());
    CHECK(Identity::deleteWrappedBlob());
    CHECK(has("privkey") && !has("id_wrap"));

    // Interrupted wrap (both present) still rolls back on boot.
    CHECK(Identity::writeWrappedBlob(blob, sizeof(blob)));
    Identity c;
    CHECK(c.init());
    CHECK(!c.isLocked() && has("privkey") && !has("id_wrap"));
    CHECK(get("privkey") == priv);

    if (failures) { fprintf(stderr, "identity_store: %d failure(s)\n", failures); return 1; }
    printf("identity_store: ok\n");
    return 0;
}
