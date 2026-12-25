// Host test for the home-node OTA manifest parser and version ordering
// (src/home/ota_manifest.cpp). Run via tools/tests/home_link/run.sh.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#include "home/ota_manifest.h"

using namespace homeota;

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { std::printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

static const char* kSha = "0123456789abcdef0123456789abcdef01234567";
static const char* kHash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

static std::string manifest(const std::string& version, const std::string& builtAt,
                            const std::string& extra = "") {
    // Same shape CI writes: sorted keys, compact separators.
    return std::string("{\"bin_url\":\"https://x/firmware.bin\",\"built_at\":\"") + builtAt +
           "\"," + extra + "\"home_bin_url\":\"https://github.com/r/releases/download/rolling-test/home-firmware.bin\","
           "\"home_sha256\":\"" + kHash + "\",\"home_size\":1317118,\"sha\":\"" + kSha +
           "\",\"short_sha\":\"0123456\",\"size\":2000000,\"tag\":\"rolling-test\",\"version\":\"" +
           version + "\"}";
}

int main() {
    // Parsing.
    {
        std::string j = manifest("0.2.0+test.0123456", "2026-12-22T10:00:00Z");
        Manifest m;
        const char* err = nullptr;
        CHECK(parseManifest(j.data(), j.size(), m, err));
        CHECK(m.version == "0.2.0+test.0123456");
        CHECK(m.homeSize == 1317118);
        CHECK(m.homeSha256 == kHash);
        CHECK(m.builtAt == "2026-12-22T10:00:00Z");
    }
    // Nested values and whitespace before the home fields are skipped.
    {
        std::string j = manifest("0.3.0", "", "\"gz\":{\"a\":[1,{\"b\":\"}\"}],\"c\":\"x\"}, ");
        Manifest m;
        const char* err = nullptr;
        CHECK(parseManifest(j.data(), j.size(), m, err));
        CHECK(m.version == "0.3.0");
    }
    // A key that only appears inside a value is not a top-level key.
    {
        const char* j = "{\"note\":\"home_size\",\"x\":{\"home_size\":5}}";
        uint32_t v = 0;
        CHECK(!jsonUint(j, std::strlen(j), "home_size", v));
    }
    // Rejections.
    {
        Manifest m;
        const char* err = nullptr;
        std::string j = manifest("0.2.0", "");
        std::string bad = j;
        bad.replace(bad.find("https://github"), 8, "http://");
        CHECK(!parseManifest(bad.data(), bad.size(), m, err));
        CHECK(std::string(err) == "home_bin_url");
        bad = j;
        bad.replace(bad.find("1317118"), 7, "9999999");
        CHECK(!parseManifest(bad.data(), bad.size(), m, err));
        CHECK(std::string(err) == "home_size");
        bad = j;
        bad.replace(bad.find("\"home_sha256\":\"a") + 15, 1, "A");
        CHECK(!parseManifest(bad.data(), bad.size(), m, err));
        CHECK(std::string(err) == "home_sha256");
        bad = j;
        bad.replace(bad.find("\"version\":\"0.2.0\""), 17, "\"version\":\"v2\"");
        CHECK(!parseManifest(bad.data(), bad.size(), m, err));
        CHECK(!parseManifest(j.data(), j.size() - 1, m, err));  // truncated
        const char* esc = "{\"version\":\"0.1.\\u0030\"}";
        std::string s;
        CHECK(!jsonString(esc, std::strlen(esc), "version", s));
    }
    // Version ordering.
    CHECK(compareVersions("0.2.0", "0.1.9") == 1);
    CHECK(compareVersions("0.10.0", "0.9.0") == 1);
    CHECK(compareVersions("1.0.0+test.abc", "1.0.0") == 0);
    CHECK(compareVersions("1.0.0-rc1", "1.0.1") == -1);
    CHECK(compareVersions("1.0", "1.0.0") == -2);
    CHECK(compareVersions("1.0.0x", "1.0.0") == -2);
    // Update decisions.
    {
        Manifest m;
        m.version = "0.2.0+test.0123456";
        m.sha = kSha;
        m.builtAt = "2026-12-22T10:00:00Z";
        CHECK(decide("0.2.0", "0123456", "", m) == Decision::kUpToDate);
        CHECK(decide("0.2.0", kSha, "2026-12-22T10:00:00Z", m) == Decision::kUpToDate);
        CHECK(decide("0.2.0", "0123456-dirty", "", m) == Decision::kUnknown);
        CHECK(decide("0.1.0", "fedcba9", "", m) == Decision::kNewer);
        CHECK(decide("0.3.0", "fedcba9", "", m) == Decision::kOlder);
        CHECK(decide("0.2.0", "fedcba9", "2026-12-21T10:00:00Z", m) == Decision::kNewer);
        CHECK(decide("0.2.0", "fedcba9", "2026-12-23T10:00:00Z", m) == Decision::kOlder);
        CHECK(decide("0.2.0", "fedcba9", "", m) == Decision::kUnknown);
        CHECK(decide("garbage", "fedcba9", "", m) == Decision::kUnknown);
    }
    // Downgrade floor.
    {
        CHECK(effectiveFloor("", "") == "");
        CHECK(effectiveFloor("2026-12-20T00:00:00Z", "") == "2026-12-20T00:00:00Z");
        CHECK(effectiveFloor("2026-12-20T00:00:00Z", "2026-12-21T00:00:00Z") == "2026-12-21T00:00:00Z");
        CHECK(effectiveFloor("2026-12-22T00:00:00Z", "2026-12-21T00:00:00Z") == "2026-12-22T00:00:00Z");
        const std::string floor = "2026-12-22T10:00:00Z";
        Manifest m;
        m.version = "0.2.0";
        m.builtAt = "2026-12-23T10:00:00Z";
        CHECK(gate(Decision::kNewer, false, false, floor, m) == Gate::kInstall);
        CHECK(gate(Decision::kUpToDate, false, false, floor, m) == Gate::kUpToDate);
        CHECK(gate(Decision::kUnknown, false, false, floor, m) == Gate::kNotNewer);
        CHECK(gate(Decision::kUnknown, true, false, floor, m) == Gate::kInstall);
        m.builtAt = floor;  // equal to the floor is not below it
        CHECK(gate(Decision::kOlder, true, false, floor, m) == Gate::kInstall);
        m.builtAt = "2026-12-21T10:00:00Z";
        // Below the floor: force alone is not enough, even if the version
        // core claims newer.
        CHECK(gate(Decision::kOlder, false, false, floor, m) == Gate::kBelowFloor);
        CHECK(gate(Decision::kOlder, true, false, floor, m) == Gate::kBelowFloor);
        CHECK(gate(Decision::kNewer, false, false, floor, m) == Gate::kBelowFloor);
        CHECK(gate(Decision::kOlder, false, true, floor, m) == Gate::kInstall);
        m.builtAt = "";  // undated manifest counts as below a set floor
        CHECK(gate(Decision::kUnknown, true, false, floor, m) == Gate::kBelowFloor);
        CHECK(gate(Decision::kUnknown, true, false, "", m) == Gate::kInstall);
    }
    if (g_fail) {
        std::printf("home_ota: %d failure(s)\n", g_fail);
        return 1;
    }
    std::printf("home_ota: all tests passed\n");
    return 0;
}
