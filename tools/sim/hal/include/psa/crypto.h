// Simulator stand-in for <psa/crypto.h>: util/ez_crypto.h only needs the
// two handle types. The simulator's ez_crypto implementation
// (hal/src/ez_crypto_host.cpp) keeps a SHA-256 state in the hash
// operation's storage and indexes keys by id.
#pragma once
#include <cstdint>
struct psa_hash_operation_t { alignas(8) unsigned char state[160]; bool active; };
typedef uint32_t psa_key_id_t;
