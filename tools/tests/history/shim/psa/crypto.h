// Host stand-in for <psa/crypto.h>: only the types ez_crypto.h names.
#pragma once
#include <cstdint>
typedef struct { int unused; } psa_hash_operation_t;
typedef uint32_t psa_key_id_t;
