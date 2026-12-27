// Host test for src/home/status_proto.cpp (GET /status extras) and the
// mailbox LAN event encoding.
#include <cstdio>
#include <cstdlib>
#include <string>

#include "home/lan_api_proto.h"
#include "home/status_proto.h"

using namespace homestatus;

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)
#define EQ(a, b) do { std::string _a = (a), _b = (b); if (_a != _b) { \
    printf("FAIL %s:%d\n  got  %s\n  want %s\n", __FILE__, __LINE__, _a.c_str(), _b.c_str()); g_fail++; } } while (0)

int main() {
    EQ(resetName(1, false), "poweron");
    EQ(resetName(1, true), "poweron");
    EQ(resetName(3, false), "sw");
    EQ(resetName(3, true), "ota");
    EQ(resetName(4, true), "panic");
    EQ(resetName(5, false), "wdt");
    EQ(resetName(6, false), "wdt");
    EQ(resetName(7, false), "wdt");
    EQ(resetName(9, false), "brownout");
    EQ(resetName(0, false), "other");
    EQ(resetName(2, false), "other");
    EQ(resetName(99, false), "other");

    EQ(otaResultName(OtaResult::kIdle), "idle");
    EQ(otaResultName(OtaResult::kDownloading), "downloading");
    EQ(otaResultName(OtaResult::kOk), "ok");
    EQ(otaResultName(OtaResult::kFailed), "failed");
    EQ(otaResultName(OtaResult::kRolledBack), "rolled_back");

    CHECK(bootOtaResult("", "app0") == OtaResult::kIdle);
    CHECK(bootOtaResult(nullptr, "app0") == OtaResult::kIdle);
    CHECK(bootOtaResult("app1", "app1") == OtaResult::kOk);
    CHECK(bootOtaResult("app1", "app0") == OtaResult::kRolledBack);

    std::string s;
    Extras x;
    x.fw = "v1.2.3-test.4";
    x.reset = "poweron";
    appendExtras(s, x);
    EQ(s, ",\"fw\":\"v1.2.3-test.4\",\"ota\":\"idle\",\"ota_at\":null,\"reset\":\"poweron\","
          "\"mbox\":{\"n\":0,\"away\":false}");

    s.clear();
    x.fw = "a\"b\\c\x01" "0123456789012345678901234567890123456789";
    x.ota = OtaResult::kRolledBack;
    x.otaAt = 0;
    x.reset = "ota";
    x.mboxCount = 7;
    x.away = true;
    appendExtras(s, x);
    EQ(s, ",\"fw\":\"a\\\"b\\\\c?0123456789012345678901234567890123\",\"ota\":\"rolled_back\","
          "\"ota_at\":0,\"reset\":\"ota\",\"mbox\":{\"n\":7,\"away\":true}");

    lanapi::Event e;
    e.type = lanapi::EventType::kMbox;
    e.mbox.n = 3;
    e.ts = 1700000000;
    std::string ev;
    lanapi::encodeEvent(e, "home", ev);
    CHECK(ev.rfind("{\"type\":\"mbox\",\"n\":3,\"ts\":1700000000,", 0) == 0);
    CHECK(ev.find("\"text\"") == std::string::npos);
    CHECK(ev.find("\"from\"") == std::string::npos);

    if (g_fail) { printf("%d failure(s)\n", g_fail); return 1; }
    printf("home status: ok\n");
    return 0;
}
