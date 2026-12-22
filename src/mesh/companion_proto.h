// MeshCore companion protocol: command/response codes and frame encoders
// shared by the two ezOS companion transports (issue #258):
//
//   - the Heltec home node, TCP 5000 (src/home/companion.cpp), which also
//     keeps its own contact/channel state in C++;
//   - the T-Deck, BLE (src/hardware/ble_link.cpp), where the command
//     handling lives in Lua (lua/services/ble_companion.lua) on top of the
//     ezOS contacts / channels / DM services and reaches these encoders
//     through ez.companion.*.
//
// Wire formats follow upstream ripplebiz/MeshCore
// examples/companion_radio/MyMesh.cpp. All multi-byte integers are little
// endian. Every encoder writes into a caller buffer of at least kMaxFrame
// bytes and returns the frame length. Pure code: no Arduino or hardware
// headers, so the host tests and fuzzers can build it.
#pragma once

#include <cstddef>
#include <cstdint>

namespace companion_proto {

// Command codes (client -> node).
constexpr uint8_t CMD_APP_START = 1;
constexpr uint8_t CMD_SEND_TXT_MSG = 2;
constexpr uint8_t CMD_SEND_CHANNEL_TXT_MSG = 3;
constexpr uint8_t CMD_GET_CONTACTS = 4;
constexpr uint8_t CMD_GET_DEVICE_TIME = 5;
constexpr uint8_t CMD_SET_DEVICE_TIME = 6;
constexpr uint8_t CMD_SEND_SELF_ADVERT = 7;
constexpr uint8_t CMD_SET_ADVERT_NAME = 8;
constexpr uint8_t CMD_ADD_UPDATE_CONTACT = 9;
constexpr uint8_t CMD_SYNC_NEXT_MESSAGE = 10;
constexpr uint8_t CMD_RESET_PATH = 13;
constexpr uint8_t CMD_REMOVE_CONTACT = 15;
constexpr uint8_t CMD_GET_BATT_AND_STORAGE = 20;
constexpr uint8_t CMD_DEVICE_QUERY = 22;
constexpr uint8_t CMD_GET_CONTACT_BY_KEY = 30;
constexpr uint8_t CMD_GET_CHANNEL = 31;
constexpr uint8_t CMD_SET_CHANNEL = 32;

// Response / push codes (node -> client).
constexpr uint8_t RESP_OK = 0;
constexpr uint8_t RESP_ERR = 1;
constexpr uint8_t RESP_CONTACTS_START = 2;
constexpr uint8_t RESP_CONTACT = 3;
constexpr uint8_t RESP_END_OF_CONTACTS = 4;
constexpr uint8_t RESP_SELF_INFO = 5;
constexpr uint8_t RESP_SENT = 6;
constexpr uint8_t RESP_CURR_TIME = 9;
constexpr uint8_t RESP_NO_MORE_MESSAGES = 10;
constexpr uint8_t RESP_BATT_AND_STORAGE = 12;
constexpr uint8_t RESP_DEVICE_INFO = 13;
constexpr uint8_t RESP_CONTACT_MSG_RECV_V3 = 16;
constexpr uint8_t RESP_CHANNEL_MSG_RECV_V3 = 17;
constexpr uint8_t RESP_CHANNEL_INFO = 18;
constexpr uint8_t PUSH_ADVERT = 0x80;
constexpr uint8_t PUSH_PATH_UPDATED = 0x81;
constexpr uint8_t PUSH_SEND_CONFIRMED = 0x82;
constexpr uint8_t PUSH_MSG_WAITING = 0x83;

constexpr uint8_t ERR_UNSUPPORTED_CMD = 1;
constexpr uint8_t ERR_NOT_FOUND = 2;
constexpr uint8_t ERR_TABLE_FULL = 3;
constexpr uint8_t ERR_BAD_STATE = 4;
constexpr uint8_t ERR_ILLEGAL_ARG = 6;

// Protocol level reported in DEVICE_INFO. 10 = has the repeat flag (v9)
// and path_hash_mode (v10) bytes.
constexpr uint8_t kFirmwareVerCode = 10;
constexpr size_t kMaxFrame = 172;      // upstream MAX_FRAME_SIZE
constexpr size_t kMaxText = 160;       // upstream MAX_TEXT_LEN
constexpr size_t kPathSize = 64;       // upstream MAX_PATH_SIZE
constexpr uint8_t kOutPathUnknown = 0xFF;
constexpr uint8_t TXT_TYPE_PLAIN = 0;

// Upstream path_len byte: bits 0-5 hop count, bits 6-7 hash size - 1.
uint8_t encodePathLen(uint8_t pathBytes, uint8_t hashSize);

struct Contact {
    uint8_t pub[32];
    uint8_t type;            // 1 chat, 2 repeater, 3 room, 4 sensor
    uint8_t flags;
    uint8_t outPathLen;      // kOutPathUnknown = flood
    uint8_t outPath[kPathSize];
    char name[32];           // NUL padded, not necessarily terminated
    uint32_t lastAdvert;
    int32_t latE6;
    int32_t lonE6;
    uint32_t lastMod;
};
size_t encodeContact(uint8_t code, const Contact& c, uint8_t* out);

struct SelfInfo {
    uint8_t advType;
    uint8_t txPower;
    uint8_t maxTxPower;
    uint8_t pub[32];
    int32_t latE6;
    int32_t lonE6;
    uint32_t freqKhz;        // MHz * 1000
    uint32_t bwHz;           // kHz * 1000
    uint8_t sf;
    uint8_t cr;
    const char* name;
};
size_t encodeSelfInfo(const SelfInfo& s, uint8_t* out);

struct DeviceInfo {
    uint8_t maxContactsHalf;
    uint8_t maxChannels;
    uint32_t blePin;
    const char* buildDate;   // <= 11 chars
    const char* model;       // <= 39 chars
    const char* version;     // <= 19 chars
    uint8_t repeat;
    uint8_t pathHashMode;
};
size_t encodeDeviceInfo(const DeviceInfo& d, uint8_t* out);

// CONTACT_MSG_RECV_V3: [16][snr*4][0][0][pub_prefix:6][path_len][txt_type]
// [sender_ts:4][text]. Text is truncated to fit kMaxFrame.
size_t encodeContactMsg(int8_t snrQ4, const uint8_t pubPrefix[6], uint8_t pathLen,
                        uint8_t txtType, uint32_t senderTs, const uint8_t* text,
                        size_t textLen, uint8_t* out);

// CHANNEL_MSG_RECV_V3: [17][snr*4][0][0][channel_idx][path_len][txt_type]
// [sender_ts:4][text]; the text is "<sender>: <message>" as on air.
size_t encodeChannelMsg(int8_t snrQ4, uint8_t channelIdx, uint8_t pathLen, uint8_t txtType,
                        uint32_t senderTs, const uint8_t* text, size_t textLen,
                        uint8_t* out);

size_t encodeSent(bool flood, uint32_t expectedAck, uint32_t timeoutMs, uint8_t* out);
size_t encodeSendConfirmed(uint32_t ack, uint32_t rttMs, uint8_t* out);
size_t encodeChannelInfo(uint8_t idx, const char* name, const uint8_t secret[16], uint8_t* out);
size_t encodeBattAndStorage(uint16_t battMv, uint32_t usedKb, uint32_t totalKb, uint8_t* out);
// Frames of the form [code][u32]: CONTACTS_START, END_OF_CONTACTS, CURR_TIME.
size_t encodeCodeU32(uint8_t code, uint32_t value, uint8_t* out);
size_t encodeOk(uint8_t* out);
size_t encodeErr(uint8_t err, uint8_t* out);
// PUSH_ADVERT / PUSH_PATH_UPDATED: [code][pub:32].
size_t encodeCodePub(uint8_t code, const uint8_t pub[32], uint8_t* out);

}  // namespace companion_proto
