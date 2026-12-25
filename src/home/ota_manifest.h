// Home-node OTA manifest handling (pure C++, no Arduino), shared by
// home_ota.cpp and the host test in tools/tests/home_link/.
//
// The rolling-main / rolling-test releases publish one signed
// manifest.json for both the T-Deck and the home node. The home node
// reads these top-level fields (the T-Deck ones are ignored):
//   version       "0.2.0" on main, "0.2.0+test.<sha7>" on test (same base
//                 as local "0.2.0+dev.<sha7>" builds: scripts/ezos_version.py)
//   sha           full commit SHA the release was built from
//   built_at      ISO 8601 UTC build time ("2026-12-22T10:00:00Z")
//   home_bin_url  https URL of home-firmware.bin
//   home_sha256   64 lower-case hex digits
//   home_size     image size in bytes
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace homeota {

// Largest image accepted: the default 8 MB table's ota slots are 0x330000.
constexpr uint32_t kMaxImageSize = 0x330000;

struct Manifest {
    std::string version;
    std::string sha;
    std::string builtAt;
    std::string homeUrl;
    std::string homeSha256;
    uint32_t homeSize = 0;
};

// Finds a top-level key of a JSON object and returns its string value
// (no escape sequences allowed) or its unsigned integer value. Nested
// objects and arrays are skipped. Returns false if the key is absent,
// the type differs or the JSON is malformed.
bool jsonString(const char* json, size_t len, const char* key, std::string& out);
bool jsonUint(const char* json, size_t len, const char* key, uint32_t& out);

// Parses and validates the home-node fields. On failure `err` names the
// first bad field.
bool parseManifest(const char* json, size_t len, Manifest& out, const char*& err);

// Compares the numeric "major.minor.patch" cores of two version strings
// (anything after the first '+' or '-' is ignored). Returns -1, 0 or 1,
// or -2 when either is not of that form.
int compareVersions(const std::string& a, const std::string& b);

enum class Decision {
    kUpToDate,   // the manifest names the build we run
    kNewer,      // the manifest build is newer: update
    kOlder,      // the manifest build is older: refuse unless forced
    kUnknown,    // cannot order the two (pre-#589 local or dirty build): refuse unless forced
};

// curSha may be a 7-char prefix or a full SHA, with an optional "-dirty"
// suffix (a dirty build never matches; against a release of its own commit
// it is kUnknown). Ordering: version core first, then built_at. Local
// builds ("0.1.2+dev.<sha7>") share the base version with CI releases and
// carry their commit time as built_at (scripts/build_version.py), so a
// release built after that commit orders as newer. curBuiltAt is empty
// only for builds made before issue #589; those get kUnknown.
Decision decide(const std::string& curVersion, const std::string& curSha,
                const std::string& curBuiltAt, const Manifest& m);

const char* decisionName(Decision d);

// Downgrade floor: the newest built_at (ISO 8601 UTC, orders as text) of
// any home firmware that booted and was confirmed valid on this node.
// Returns the larger of the stored floor and the running build's built_at
// (either may be empty).
std::string effectiveFloor(const std::string& stored, const std::string& curBuiltAt);

enum class Gate {
    kInstall,
    kUpToDate,    // same build, not forced
    kNotNewer,    // older or unordered, not forced
    kBelowFloor,  // built before the floor (or undated) without allow-downgrade
};

// Whether to install the manifest build. force installs builds that are
// not newer, but only allowDowngrade (owner-only) installs one below the
// floor. An empty floor never blocks.
Gate gate(Decision d, bool force, bool allowDowngrade, const std::string& floor,
          const Manifest& m);

const char* gateName(Gate g);

}  // namespace homeota
