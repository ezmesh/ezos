#include "companion_proto.h"

#include <cstring>

namespace companion_proto {
namespace {

size_t putU32(uint8_t* p, uint32_t v) {
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
    return 4;
}

// Copy a C string into a fixed-width, NUL-padded field.
size_t putField(uint8_t* p, const char* s, size_t width) {
    memset(p, 0, width);
    if (s) {
        size_t n = strnlen(s, width);
        memcpy(p, s, n);
    }
    return width;
}

size_t encodeMsg(uint8_t code, int8_t snrQ4, const uint8_t* id, size_t idLen, uint8_t pathLen,
                 uint8_t txtType, uint32_t ts, const uint8_t* text, size_t textLen,
                 uint8_t* out) {
    size_t i = 0;
    out[i++] = code;
    out[i++] = (uint8_t)snrQ4;
    out[i++] = 0;
    out[i++] = 0;
    memcpy(out + i, id, idLen); i += idLen;
    out[i++] = pathLen;
    out[i++] = txtType;
    i += putU32(out + i, ts);
    size_t copy = textLen;
    if (i + copy > kMaxFrame) copy = kMaxFrame - i;
    if (copy) memcpy(out + i, text, copy);
    return i + copy;
}

}  // namespace

uint8_t encodePathLen(uint8_t pathBytes, uint8_t hashSize) {
    uint8_t hs = hashSize ? hashSize : 1;
    return (uint8_t)(((hs - 1) << 6) | ((pathBytes / hs) & 0x3F));
}

size_t encodeContact(uint8_t code, const Contact& c, uint8_t* out) {
    size_t i = 0;
    out[i++] = code;
    memcpy(out + i, c.pub, 32); i += 32;
    out[i++] = c.type;
    out[i++] = c.flags;
    out[i++] = c.outPathLen;
    memcpy(out + i, c.outPath, kPathSize); i += kPathSize;
    memset(out + i, 0, 32);
    memcpy(out + i, c.name, strnlen(c.name, 31)); i += 32;
    i += putU32(out + i, c.lastAdvert);
    i += putU32(out + i, (uint32_t)c.latE6);
    i += putU32(out + i, (uint32_t)c.lonE6);
    i += putU32(out + i, c.lastMod);
    return i;
}

size_t encodeSelfInfo(const SelfInfo& s, uint8_t* out) {
    size_t i = 0;
    out[i++] = RESP_SELF_INFO;
    out[i++] = s.advType;
    out[i++] = s.txPower;
    out[i++] = s.maxTxPower;
    memcpy(out + i, s.pub, 32); i += 32;
    i += putU32(out + i, (uint32_t)s.latE6);
    i += putU32(out + i, (uint32_t)s.lonE6);
    out[i++] = 0;  // multi_acks
    out[i++] = 0;  // advert location policy
    out[i++] = 0;  // telemetry modes
    out[i++] = 0;  // manual_add_contacts
    i += putU32(out + i, s.freqKhz);
    i += putU32(out + i, s.bwHz);
    out[i++] = s.sf;
    out[i++] = s.cr;
    if (s.name) {
        size_t nl = strnlen(s.name, kMaxFrame - i);
        memcpy(out + i, s.name, nl);
        i += nl;
    }
    return i;
}

size_t encodeDeviceInfo(const DeviceInfo& d, uint8_t* out) {
    size_t i = 0;
    out[i++] = RESP_DEVICE_INFO;
    out[i++] = kFirmwareVerCode;
    out[i++] = d.maxContactsHalf;
    out[i++] = d.maxChannels;
    i += putU32(out + i, d.blePin);
    i += putField(out + i, d.buildDate, 12);
    i += putField(out + i, d.model, 40);
    i += putField(out + i, d.version, 20);
    out[i++] = d.repeat;
    out[i++] = d.pathHashMode;
    return i;
}

size_t encodeContactMsg(int8_t snrQ4, const uint8_t pubPrefix[6], uint8_t pathLen,
                        uint8_t txtType, uint32_t senderTs, const uint8_t* text,
                        size_t textLen, uint8_t* out) {
    return encodeMsg(RESP_CONTACT_MSG_RECV_V3, snrQ4, pubPrefix, 6, pathLen, txtType, senderTs,
                     text, textLen, out);
}

size_t encodeChannelMsg(int8_t snrQ4, uint8_t channelIdx, uint8_t pathLen, uint8_t txtType,
                        uint32_t senderTs, const uint8_t* text, size_t textLen,
                        uint8_t* out) {
    return encodeMsg(RESP_CHANNEL_MSG_RECV_V3, snrQ4, &channelIdx, 1, pathLen, txtType,
                     senderTs, text, textLen, out);
}

size_t encodeSent(bool flood, uint32_t expectedAck, uint32_t timeoutMs, uint8_t* out) {
    out[0] = RESP_SENT;
    out[1] = flood ? 1 : 0;
    putU32(out + 2, expectedAck);
    putU32(out + 6, timeoutMs);
    return 10;
}

size_t encodeSendConfirmed(uint32_t ack, uint32_t rttMs, uint8_t* out) {
    out[0] = PUSH_SEND_CONFIRMED;
    putU32(out + 1, ack);
    putU32(out + 5, rttMs);
    return 9;
}

size_t encodeChannelInfo(uint8_t idx, const char* name, const uint8_t secret[16], uint8_t* out) {
    out[0] = RESP_CHANNEL_INFO;
    out[1] = idx;
    putField(out + 2, name, 32);
    if (secret) memcpy(out + 34, secret, 16); else memset(out + 34, 0, 16);
    return 50;
}

size_t encodeBattAndStorage(uint16_t battMv, uint32_t usedKb, uint32_t totalKb, uint8_t* out) {
    out[0] = RESP_BATT_AND_STORAGE;
    out[1] = (uint8_t)battMv;
    out[2] = (uint8_t)(battMv >> 8);
    putU32(out + 3, usedKb);
    putU32(out + 7, totalKb);
    return 11;
}

size_t encodeCodeU32(uint8_t code, uint32_t value, uint8_t* out) {
    out[0] = code;
    putU32(out + 1, value);
    return 5;
}

size_t encodeOk(uint8_t* out) {
    out[0] = RESP_OK;
    return 1;
}

size_t encodeErr(uint8_t err, uint8_t* out) {
    out[0] = RESP_ERR;
    out[1] = err;
    return 2;
}

size_t encodeCodePub(uint8_t code, const uint8_t pub[32], uint8_t* out) {
    out[0] = code;
    memcpy(out + 1, pub, 32);
    return 33;
}

}  // namespace companion_proto
