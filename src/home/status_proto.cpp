#include "status_proto.h"

#include <cstdio>
#include <cstring>

namespace homestatus {

const char* otaResultName(OtaResult r) {
    switch (r) {
        case OtaResult::kDownloading: return "downloading";
        case OtaResult::kOk: return "ok";
        case OtaResult::kFailed: return "failed";
        case OtaResult::kRolledBack: return "rolled_back";
        default: return "idle";
    }
}

const char* resetName(int r, bool otaRestart) {
    switch (r) {
        case 1: return "poweron";
        case 3: return otaRestart ? "ota" : "sw";
        case 4: return "panic";
        case 5:  // interrupt watchdog
        case 6:  // task watchdog
        case 7:  // other watchdogs
            return "wdt";
        case 9: return "brownout";
        default: return "other";
    }
}

OtaResult bootOtaResult(const char* target, const char* running) {
    if (!target || !*target) return OtaResult::kIdle;
    if (running && strcmp(target, running) == 0) return OtaResult::kOk;
    return OtaResult::kRolledBack;
}

void appendExtras(std::string& out, const Extras& x) {
    out += ",\"fw\":\"";
    const char* fw = x.fw ? x.fw : "";
    for (size_t i = 0; fw[i] && i < 40; i++) {
        char c = fw[i];
        if (c == '"' || c == '\\') { out += '\\'; out += c; }
        else if ((unsigned char)c < 0x20 || (unsigned char)c > 0x7E) out += '?';
        else out += c;
    }
    char buf[128];
    if (x.otaAt < 0) {
        snprintf(buf, sizeof(buf), "\",\"ota\":\"%s\",\"ota_at\":null", otaResultName(x.ota));
    } else {
        snprintf(buf, sizeof(buf), "\",\"ota\":\"%s\",\"ota_at\":%lld", otaResultName(x.ota),
                 (long long)x.otaAt);
    }
    out += buf;
    snprintf(buf, sizeof(buf), ",\"reset\":\"%s\",\"mbox\":{\"n\":%lu,\"away\":%s}",
             x.reset ? x.reset : "other", (unsigned long)x.mboxCount, x.away ? "true" : "false");
    out += buf;
}

}  // namespace homestatus
