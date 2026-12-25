// Simulator stand-in for Arduino's Print / Stream base classes.
#pragma once
#include <cstdint>
#include <cstddef>
#include <cstdio>
#include <cstdarg>
#include <cstring>
#include "WString.h"

#define DEC 10
#define HEX 16
#define OCT 8
#define BIN 2

class Print {
public:
    virtual ~Print() = default;
    virtual size_t write(uint8_t c) = 0;
    virtual size_t write(const uint8_t* buf, size_t n) {
        size_t i = 0;
        for (; i < n; i++) if (!write(buf[i])) break;
        return i;
    }
    size_t write(const char* s) { return s ? write((const uint8_t*)s, strlen(s)) : 0; }
    size_t write(const char* s, size_t n) { return write((const uint8_t*)s, n); }
    virtual void flush() {}

    size_t print(const char* s) { return write(s); }
    size_t print(const String& s) { return write(s.c_str(), s.length()); }
    size_t print(char c) { return write((uint8_t)c); }
    size_t print(int v, int base = DEC) { return printNum((long)v, base); }
    size_t print(unsigned v, int base = DEC) { return printUNum((unsigned long)v, base); }
    size_t print(long v, int base = DEC) { return printNum(v, base); }
    size_t print(unsigned long v, int base = DEC) { return printUNum(v, base); }
    size_t print(long long v, int base = DEC) { return printNum((long)v, base); }
    size_t print(unsigned long long v, int base = DEC) { return printUNum((unsigned long)v, base); }
    size_t print(double v, int digits = 2) {
        char b[64];
        snprintf(b, sizeof(b), "%.*f", digits, v);
        return write(b);
    }
    size_t println() { return write("\r\n"); }
    template <typename T> size_t println(const T& v) { size_t n = print(v); return n + println(); }
    template <typename T> size_t println(const T& v, int f) { size_t n = print(v, f); return n + println(); }
    size_t printf(const char* fmt, ...) __attribute__((format(printf, 2, 3))) {
        char buf[1024];
        va_list ap;
        va_start(ap, fmt);
        int n = vsnprintf(buf, sizeof(buf), fmt, ap);
        va_end(ap);
        if (n < 0) return 0;
        if ((size_t)n >= sizeof(buf)) n = sizeof(buf) - 1;
        return write((const uint8_t*)buf, (size_t)n);
    }

private:
    size_t printNum(long v, int base) {
        if (base == DEC) { char b[32]; snprintf(b, sizeof(b), "%ld", v); return write(b); }
        return printUNum((unsigned long)v, base);
    }
    size_t printUNum(unsigned long v, int base) {
        char b[72];
        const char* fmt = base == HEX ? "%lX" : base == OCT ? "%lo" : "%lu";
        if (base == BIN) {
            int i = 70; b[71] = 0;
            do { b[i--] = '0' + (v & 1); v >>= 1; } while (v && i >= 0);
            return write(b + i + 1);
        }
        snprintf(b, sizeof(b), fmt, v);
        return write(b);
    }
};

class Stream : public Print {
public:
    virtual int available() = 0;
    virtual int read() = 0;
    virtual int peek() = 0;
    void setTimeout(unsigned long ms) { _timeout = ms; }
    size_t readBytes(uint8_t* buf, size_t n) {
        size_t i = 0;
        while (i < n) { int c = read(); if (c < 0) break; buf[i++] = (uint8_t)c; }
        return i;
    }
    size_t readBytes(char* buf, size_t n) { return readBytes((uint8_t*)buf, n); }
    String readStringUntil(char term) {
        String s;
        for (;;) { int c = read(); if (c < 0 || c == term) break; s += (char)c; }
        return s;
    }
    String readString() {
        String s;
        for (;;) { int c = read(); if (c < 0) break; s += (char)c; }
        return s;
    }
protected:
    unsigned long _timeout = 1000;
};
