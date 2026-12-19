// Host stand-in for <psa/crypto.h>. util/ez_crypto.h only needs the two
// handle types to declare its classes; the host build never calls into PSA.
#pragma once
#include <cstdint>
struct psa_hash_operation_t { int unused; };
typedef uint32_t psa_key_id_t;
