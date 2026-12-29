#pragma once

// Server certificate verification for outbound HTTPS.
//
// Every TLS client in the firmware (ez.http, pull OTA, the home node's
// OTA and weather feed) calls tls_trust::verify_server() before
// connect(). It attaches ESP-IDF's x509 certificate bundle
// (CONFIG_MBEDTLS_CERTIFICATE_BUNDLE_DEFAULT_FULL: the Mozilla root
// store, compiled into the mbedtls component), so the peer must present
// a chain to a public root and a certificate whose name matches the
// host passed to connect().
//
// Certificate validity dates are NOT checked. Both the T-Deck sdkconfig
// and the prebuilt Arduino libs leave MBEDTLS_HAVE_TIME_DATE off, and
// the clock is often unset right after boot (no NTP or GPS fix yet);
// with date checks every certificate would look "not yet valid" until
// the first sync. Chain and hostname checks do not depend on the clock.
//
// For OTA, trust still comes from the Ed25519 manifest signature and the
// SHA-256 hashes in it; TLS adds transport authenticity on top.

#include <NetworkClientSecure.h>

namespace tls_trust {

inline void verify_server(NetworkClientSecure& client) {
    client.useBuiltinCACertBundle();
}

}  // namespace tls_trust
