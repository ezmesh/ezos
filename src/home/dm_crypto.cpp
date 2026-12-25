#include "dm_crypto.h"

#include <cstring>

#include "../mesh/packet.h"
#include "../util/ez_crypto.h"

namespace homedm {

size_t encryptThenMac(const uint8_t secret[32], const uint8_t* plain, size_t len, uint8_t* out) {
    size_t encLen = (len + 15) & ~(size_t)15;
    uint8_t padded[MAX_PACKET_PAYLOAD];
    if (encLen > sizeof(padded)) return 0;
    memset(padded, 0, encLen);
    memcpy(padded, plain, len);
    if (!ezcrypto::aes128EcbEncrypt(secret, padded, out + 2, encLen)) return 0;
    uint8_t mac[32];
    if (!ezcrypto::hmacSha256(secret, 32, out + 2, encLen, mac)) return 0;
    out[0] = mac[0];
    out[1] = mac[1];
    return 2 + encLen;
}

size_t macThenDecrypt(const uint8_t secret[32], const uint8_t* in, size_t len, uint8_t* out) {
    if (len <= 2) return 0;
    size_t encLen = len - 2;
    if (encLen % 16 != 0) return 0;
    uint8_t mac[32];
    if (!ezcrypto::hmacSha256(secret, 32, in + 2, encLen, mac)) return 0;
    if (mac[0] != in[0] || mac[1] != in[1]) return 0;
    if (!ezcrypto::aes128EcbDecrypt(secret, in + 2, out, encLen)) return 0;
    return encLen;
}

}  // namespace homedm
