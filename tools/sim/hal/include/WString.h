// Simulator stand-in for Arduino's String, backed by std::string. Covers
// the methods the firmware calls; semantics follow the Arduino core
// (indexOf returns -1 when absent, toInt parses a leading integer).
#pragma once
#include <string>
#include <cstring>
#include <cstdlib>
#include <cstdio>
#include <cstdint>
#include <cctype>

class String {
public:
    String() = default;
    String(const char* s) : _s(s ? s : "") {}
    String(const char* s, size_t n) : _s(s ? std::string(s, n) : std::string()) {}
    String(const uint8_t* s, size_t n) : _s((const char*)s, n) {}
    String(const std::string& s) : _s(s) {}
    String(char c) : _s(1, c) {}
    String(int v, unsigned char base = 10) { fromLong(v, base); }
    String(unsigned v, unsigned char base = 10) { fromULong(v, base); }
    String(long v, unsigned char base = 10) { fromLong(v, base); }
    String(unsigned long v, unsigned char base = 10) { fromULong(v, base); }
    String(long long v) : _s(std::to_string(v)) {}
    String(unsigned long long v) : _s(std::to_string(v)) {}
    String(float v, unsigned char dec = 2) { char b[64]; snprintf(b, sizeof(b), "%.*f", dec, v); _s = b; }
    String(double v, unsigned char dec = 2) { char b[64]; snprintf(b, sizeof(b), "%.*f", dec, v); _s = b; }

    const char* c_str() const { return _s.c_str(); }
    unsigned int length() const { return (unsigned)_s.size(); }
    bool isEmpty() const { return _s.empty(); }
    bool reserve(unsigned int n) { _s.reserve(n); return true; }
    char charAt(unsigned int i) const { return i < _s.size() ? _s[i] : 0; }
    char operator[](unsigned int i) const { return charAt(i); }
    char& operator[](unsigned int i) { return _s[i]; }
    void setCharAt(unsigned int i, char c) { if (i < _s.size()) _s[i] = c; }

    String& operator=(const char* s) { _s = s ? s : ""; return *this; }
    String& operator+=(const String& o) { _s += o._s; return *this; }
    String& operator+=(const char* s) { if (s) _s += s; return *this; }
    String& operator+=(char c) { _s += c; return *this; }
    String& operator+=(int v) { _s += std::to_string(v); return *this; }
    String& operator+=(unsigned v) { _s += std::to_string(v); return *this; }
    String& operator+=(long v) { _s += std::to_string(v); return *this; }
    String& operator+=(unsigned long v) { _s += std::to_string(v); return *this; }
    bool concat(const String& o) { _s += o._s; return true; }
    bool concat(const char* s) { if (s) _s += s; return true; }
    bool concat(const char* s, size_t n) { if (s) _s.append(s, n); return true; }
    bool concat(char c) { _s += c; return true; }
    bool concat(int v) { _s += std::to_string(v); return true; }

    bool operator==(const String& o) const { return _s == o._s; }
    bool operator==(const char* s) const { return _s == (s ? s : ""); }
    bool operator!=(const String& o) const { return _s != o._s; }
    bool operator!=(const char* s) const { return !(*this == s); }
    bool operator<(const String& o) const { return _s < o._s; }
    bool equals(const String& o) const { return _s == o._s; }
    bool equalsIgnoreCase(const String& o) const {
        if (_s.size() != o._s.size()) return false;
        for (size_t i = 0; i < _s.size(); i++)
            if (tolower((unsigned char)_s[i]) != tolower((unsigned char)o._s[i])) return false;
        return true;
    }
    bool startsWith(const String& p) const { return _s.compare(0, p._s.size(), p._s) == 0; }
    bool endsWith(const String& p) const {
        return _s.size() >= p._s.size() && _s.compare(_s.size() - p._s.size(), p._s.size(), p._s) == 0;
    }
    int indexOf(char c, unsigned int from = 0) const { auto p = _s.find(c, from); return p == std::string::npos ? -1 : (int)p; }
    int indexOf(const String& s, unsigned int from = 0) const { auto p = _s.find(s._s, from); return p == std::string::npos ? -1 : (int)p; }
    int lastIndexOf(char c) const { auto p = _s.rfind(c); return p == std::string::npos ? -1 : (int)p; }
    String substring(unsigned int from) const { return from >= _s.size() ? String() : String(_s.substr(from)); }
    String substring(unsigned int from, unsigned int to) const {
        if (from > to) std::swap(from, to);
        if (from >= _s.size()) return String();
        return String(_s.substr(from, to - from));
    }
    void replace(const String& a, const String& b) {
        if (a._s.empty()) return;
        size_t p = 0;
        while ((p = _s.find(a._s, p)) != std::string::npos) { _s.replace(p, a._s.size(), b._s); p += b._s.size(); }
    }
    void trim() {
        size_t b = 0, e = _s.size();
        while (b < e && isspace((unsigned char)_s[b])) b++;
        while (e > b && isspace((unsigned char)_s[e - 1])) e--;
        _s = _s.substr(b, e - b);
    }
    void toLowerCase() { for (auto& c : _s) c = (char)tolower((unsigned char)c); }
    void toUpperCase() { for (auto& c : _s) c = (char)toupper((unsigned char)c); }
    void remove(unsigned int idx, unsigned int count = (unsigned)-1) { if (idx < _s.size()) _s.erase(idx, count); }
    long toInt() const { return strtol(_s.c_str(), nullptr, 10); }
    float toFloat() const { return strtof(_s.c_str(), nullptr); }
    double toDouble() const { return strtod(_s.c_str(), nullptr); }
    void getBytes(unsigned char* buf, unsigned int n) const {
        if (!n) return;
        size_t k = std::min<size_t>(n - 1, _s.size());
        memcpy(buf, _s.data(), k); buf[k] = 0;
    }
    void toCharArray(char* buf, unsigned int n) const { getBytes((unsigned char*)buf, n); }
    const std::string& str() const { return _s; }

    friend String operator+(const String& a, const String& b) { String r(a); r += b; return r; }
    friend String operator+(const String& a, const char* b) { String r(a); r += b; return r; }
    friend String operator+(const char* a, const String& b) { String r(a); r += b; return r; }
    friend String operator+(const String& a, char b) { String r(a); r += b; return r; }
    friend String operator+(const String& a, int b) { String r(a); r += b; return r; }

private:
    std::string _s;
    void fromLong(long v, unsigned char base) {
        if (base == 10) { _s = std::to_string(v); return; }
        fromULong((unsigned long)v, base);
    }
    void fromULong(unsigned long v, unsigned char base) {
        if (base == 10) { _s = std::to_string(v); return; }
        char b[72]; int i = 71; b[i] = 0;
        do { int d = (int)(v % base); b[--i] = (char)(d < 10 ? '0' + d : 'a' + d - 10); v /= base; } while (v && i > 0);
        _s = b + i;
    }
};
