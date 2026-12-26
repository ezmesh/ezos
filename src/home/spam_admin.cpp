// Home-node surface of the relay spam filter, see spam_admin.h.
#include "spam_admin.h"

#include <Preferences.h>
#include <time.h>

#include "../mesh/spam_filter.h"
#include "admin.h"
#include "companion.h"
#include "mailbox.h"

namespace homespam {

namespace {

constexpr const char* kNs = "ezhome";
constexpr const char* kKey = "spam";
constexpr uint32_t kTrustRefreshMs = 10000;
uint32_t g_lastTrust = 0;
bool g_trustDone = false;

uint32_t unixNow() {
    time_t t = time(nullptr);
    return t >= 1704067200 && t < 0x7FFFFFFF ? (uint32_t)t : 0;
}

bool save() {
    uint8_t buf[spam::Filter::kMaxBlob];
    size_t n = spam::instance().serialize(buf, sizeof(buf));
    Preferences prefs;
    if (!n || !prefs.begin(kNs, false)) return false;
    bool ok = prefs.putBytes(kKey, buf, n) == n;
    prefs.end();
    return ok;
}

void refreshTrusted() {
    uint8_t bm[32] = {};
    for (size_t i = 0; const uint8_t* p = homeadmin::adminPubAt(i); i++) bm[p[0] >> 3] |= 1u << (p[0] & 7);
    for (int h = 0; h < 256; h++) {
        if (mailbox::isContactHash((uint8_t)h)) bm[h >> 3] |= 1u << (h & 7);
    }
    spam::instance().setTrusted(bm);
}

bool parseHex(const String& s, uint8_t* out, size_t& len) {
    size_t n = s.length();
    if (n % 2 || !(n == 64 || (n >= 2 && n <= 6))) return false;
    for (size_t i = 0; i < n / 2; i++) {
        char hx[3] = {s[i * 2], s[i * 2 + 1], 0};
        char* end = nullptr;
        long v = strtol(hx, &end, 16);
        if (*end) return false;
        out[i] = (uint8_t)v;
    }
    len = n / 2;
    return true;
}

const char* modeName(spam::Mode m) {
    return m == spam::Mode::Block ? "block" : m == spam::Mode::Allow ? "allow" : "off";
}
const char* chanName(spam::ChanPolicy c) {
    return c == spam::ChanPolicy::None ? "none" : c == spam::ChanPolicy::FirstHop ? "firsthop" : "all";
}

String listText() {
    spam::Filter& f = spam::instance();
    f.expire(unixNow());
    String s;
    uint32_t now = unixNow();
    for (size_t i = 0; i < f.count(); i++) {
        const spam::Entry& e = f.at(i);
        if (s.length()) s += ' ';
        s += e.allow ? "allow:" : "block:";
        // Pubkeys are shown as their 8-byte prefix to fit a mesh reply.
        size_t shown = e.keyLen > 8 ? 8 : e.keyLen;
        for (size_t k = 0; k < shown; k++) {
            char hx[3];
            snprintf(hx, sizeof(hx), "%02x", e.key[k]);
            s += hx;
        }
        if (e.keyLen == 32) s += "..";
        if (e.expires) {
            s += '/';
            s += now && e.expires > now ? String((e.expires - now + 3599) / 3600) + "h" : String("?");
        }
    }
    return s.length() ? s : String("empty");
}

}  // namespace

void begin() {
    Preferences prefs;
    if (prefs.begin(kNs, true)) {
        size_t n = prefs.getBytesLength(kKey);
        if (n && n <= spam::Filter::kMaxBlob) {
            uint8_t buf[spam::Filter::kMaxBlob];
            prefs.getBytes(kKey, buf, n);
            if (!spam::instance().deserialize(buf, n)) Serial.println("spam: saved settings unreadable, using defaults");
        }
        prefs.end();
    }
    refreshTrusted();
}

void loop() {
    if (!g_trustDone || millis() - g_lastTrust >= kTrustRefreshMs) {
        g_lastTrust = millis();
        g_trustDone = true;
        refreshTrusted();
    }
}

String statusText() {
    spam::Filter& f = spam::instance();
    const spam::Config& c = f.config();
    const spam::Counters& k = f.counters();
    // The warning goes first: a mesh reply is cut at 170 bytes.
    String s;
    if (c.mode == spam::Mode::Allow && f.count(true) == 0) s = "WARN allow list empty (owner/admins/contacts only) ";
    s += String("spam mode=") + modeName(c.mode);
    if (c.mode == spam::Mode::Allow) s += String(" chan=") + chanName(c.chan);
    s += " adv=" + String(c.advertBurst) + "/" + String(c.advertRefillS) + "s";
    s += " src=" + String(c.srcBurst) + "/" + String(c.srcPerMin) + "m";
    s += " block=" + String((unsigned)f.count(false)) + " allow=" + String((unsigned)f.count(true));
    s += " trusted=" + String((unsigned)f.trustedCount());
    s += " names=" + String((unsigned)f.names().count()) + " texts=" + String((unsigned)f.texts().count()) + " hidden=" + String(companion::nameHiddenCount());
    s += " checked=" + String(k.checked);
    for (size_t i = 1; i < (size_t)spam::Verdict::Count; i++) {
        s += ' ';
        s += spam::verdictName((spam::Verdict)i);
        s += '=';
        s += String(k.dropped[i]);
    }
    return s;
}

bool handleCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok) {
    if (cmd != "spam" && cmd != "block" && cmd != "unblock" && cmd != "allow" && cmd != "disallow") return false;
    ok = true;
    String a = args ? args : "";
    a.trim();
    int sp = a.indexOf(' ');
    String sub = sp < 0 ? a : a.substring(0, sp);
    String rest = sp < 0 ? String() : a.substring(sp + 1);
    rest.trim();
    spam::Filter& f = spam::instance();

    if (cmd == "spam" && (sub.length() == 0 || sub == "status")) { reply = statusText(); return true; }
    if (cmd == "spam" && sub == "list") { reply = listText(); return true; }
    if (cmd == "spam" && (sub == "name" || sub == "text")) {
        const bool isName = sub == "name";
        int sp4 = rest.indexOf(' ');
        String op = sp4 < 0 ? rest : rest.substring(0, sp4);
        String rule = sp4 < 0 ? String() : rest.substring(sp4 + 1);
        rule.trim();
        spam::RuleList& nr = isName ? f.names() : f.texts();
        if (op == "list" || op.length() == 0) {
            String r;
            for (size_t i = 0; i < nr.count(); i++) {
                if (r.length()) r += ", ";
                r += nr.at(i);
            }
            reply = r.length() ? r : String(isName ? "no name rules" : "no text rules");
            return true;
        }
        if (!owner) { reply = "owner only"; ok = false; return true; }
        if (op == "add") {
            if (!nr.valid(rule.c_str(), rule.length())) {
                reply = isName ? "usage: spam name add <name | prefix#> (1-24 ASCII, # = digits)"
                               : "usage: spam text add <phrase> (2-32 ASCII, * = any, \"word\" = whole word)";
                ok = false;
                return true;
            }
            if (!nr.add(rule.c_str(), rule.length())) { reply = sub + " list full (32)"; ok = false; return true; }
            ok = save();
            reply = ok ? sub + " rule added: " + rule : String("not saved (NVS)");
            return true;
        }
        if (op == "del") {
            if (!nr.remove(rule.c_str(), rule.length())) { reply = "no such " + sub + " rule"; ok = false; return true; }
            ok = save();
            reply = ok ? sub + " rule removed: " + rule : String("not saved (NVS)");
            return true;
        }
        reply = "usage: spam " + sub + " list|add|del <rule>";
        ok = false;
        return true;
    }
    if (!owner) { reply = "owner only"; ok = false; return true; }

    auto done = [&](const String& r) {
        ok = save();
        reply = ok ? r : String("not saved (NVS)");
    };

    if (cmd == "block" || cmd == "allow") {
        uint8_t key[32];
        size_t len = 0;
        int sp2 = a.indexOf(' ');
        String hex = sp2 < 0 ? a : a.substring(0, sp2);
        long hours = sp2 < 0 ? 0 : a.substring(sp2 + 1).toInt();
        if (!parseHex(hex, key, len) || hours < 0 || hours > 8760) {
            reply = "usage: " + cmd + " <64 hex pubkey | 2-6 hex path hash> [hours]";
            ok = false;
            return true;
        }
        uint32_t now = unixNow();
        if (hours && !now) { reply = "clock not set: timed entries need NTP"; ok = false; return true; }
        if (!f.add(key, len, cmd == "allow", (uint32_t)hours, now)) { reply = "list full (32)"; ok = false; return true; }
        String r = cmd + "ed " + hex + (hours ? " for " + String(hours) + "h" : String(" permanently"));
        if (f.config().mode != (cmd == "allow" ? spam::Mode::Allow : spam::Mode::Block)) {
            r += " (inactive: spam mode is " + String(modeName(f.config().mode)) + ")";
        }
        done(r);
        return true;
    }
    if (cmd == "unblock" || cmd == "disallow") {
        uint8_t key[32];
        size_t len = 0;
        if (!parseHex(a, key, len)) { reply = "usage: " + cmd + " <hex>"; ok = false; return true; }
        if (!f.remove(key, len)) { reply = "not listed"; ok = false; return true; }
        done("removed " + a);
        return true;
    }

    spam::Config& c = f.config();
    if (sub == "mode") {
        if (rest == "off") c.mode = spam::Mode::Off;
        else if (rest == "block") c.mode = spam::Mode::Block;
        else if (rest == "allow") c.mode = spam::Mode::Allow;
        else { reply = "usage: spam mode off|block|allow"; ok = false; return true; }
        String r = "spam mode=" + rest;
        if (c.mode == spam::Mode::Allow && f.count(true) == 0) {
            r += " WARN allow list empty: only owner, admins and mailbox contacts are relayed";
        }
        done(r);
        return true;
    }
    if (sub == "chan") {
        if (rest == "all") c.chan = spam::ChanPolicy::All;
        else if (rest == "none") c.chan = spam::ChanPolicy::None;
        else if (rest == "firsthop") c.chan = spam::ChanPolicy::FirstHop;
        else { reply = "usage: spam chan all|none|firsthop"; ok = false; return true; }
        done("spam chan=" + rest);
        return true;
    }
    if (sub == "advert" || sub == "src") {
        int sp3 = rest.indexOf(' ');
        long x = rest.toInt();
        long y = sp3 < 0 ? -1 : rest.substring(sp3 + 1).toInt();
        bool adv = sub == "advert";
        if (sp3 < 0 || x < 0 || x > 255 || y < 1 || y > (adv ? 65535 : 255)) {
            reply = adv ? "usage: spam advert <burst 0-255> <refill secs>" : "usage: spam src <burst 0-255> <per min 1-255>";
            ok = false;
            return true;
        }
        if (adv) { c.advertBurst = (uint8_t)x; c.advertRefillS = (uint16_t)y; }
        else { c.srcBurst = (uint8_t)x; c.srcPerMin = (uint8_t)y; }
        done("spam " + sub + "=" + String(x) + "/" + String(y));
        return true;
    }
    if (sub == "malformed" && (rest == "on" || rest == "off")) {
        c.dropMalformed = rest == "on";
        done("spam malformed=" + rest);
        return true;
    }
    if (sub == "reset") { f.resetCounters(); reply = "counters reset"; return true; }
    reply = "usage: spam [status|list|name|text|mode|chan|advert|src|malformed|reset]";
    ok = false;
    return true;
}

}  // namespace homespam
