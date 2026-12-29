// ez.companion module bindings (issue #258): MeshCore companion protocol
// codes and frame encoders from src/mesh/companion_proto, the same code
// the home node's TCP companion uses.

#include "../lua_bindings.h"
#include "../../mesh/companion_proto.h"

#include <cstring>

using namespace companion_proto;

// @module ez.companion
// @brief MeshCore companion protocol frame encoders
// @description
// Builds the response and push frames of the upstream MeshCore companion
// protocol (examples/companion_radio). The encoders and codes are shared
// with the home node's TCP companion (src/mesh/companion_proto.h); the
// T-Deck command handling is in services/ble_companion. Every encoder
// returns a binary string of at most 172 bytes. `ez.companion.code` maps
// names (APP_START, RESP_OK, PUSH_MSG_WAITING, ERR_NOT_FOUND, ...) to
// their byte values.
// @end

namespace {

lua_Integer optField(lua_State* L, int t, const char* k, lua_Integer def = 0) {
    lua_getfield(L, t, k);
    lua_Integer v = lua_isnumber(L, -1) ? lua_tointeger(L, -1) : def;
    lua_pop(L, 1);
    return v;
}

// Copies a string field (binary allowed) into out, at most cap bytes.
// Returns the length copied; the rest of out is zeroed.
size_t bytesField(lua_State* L, int t, const char* k, uint8_t* out, size_t cap) {
    memset(out, 0, cap);
    lua_getfield(L, t, k);
    size_t n = 0;
    const char* s = lua_isstring(L, -1) ? lua_tolstring(L, -1, &n) : nullptr;
    if (s) {
        if (n > cap) n = cap;
        memcpy(out, s, n);
    } else {
        n = 0;
    }
    lua_pop(L, 1);
    return n;
}

int pushFrame(lua_State* L, const uint8_t* f, size_t n) {
    lua_pushlstring(L, (const char*)f, n);
    return 1;
}

}  // namespace

// @lua ez.companion.contact(t) -> string
// @brief CONTACT frame (or another code via t.code)
// @param t { code?, pub (32 bytes), type, flags?, out_path_len (255 = flood),
// out_path?, name, last_advert, lat_e6?, lon_e6?, last_mod? }
// @example
// ez.ble.send(ez.companion.contact{ pub = pk, type = 1, out_path_len = 255, name = "Bob", last_advert = 0 })
// @end
LUA_FUNCTION(l_comp_contact) {
    luaL_checktype(L, 1, LUA_TTABLE);
    Contact c = {};
    bytesField(L, 1, "pub", c.pub, 32);
    c.type = (uint8_t)optField(L, 1, "type", 1);
    c.flags = (uint8_t)optField(L, 1, "flags", 0);
    c.outPathLen = (uint8_t)optField(L, 1, "out_path_len", kOutPathUnknown);
    bytesField(L, 1, "out_path", c.outPath, kPathSize);
    bytesField(L, 1, "name", (uint8_t*)c.name, 31);
    c.lastAdvert = (uint32_t)optField(L, 1, "last_advert", 0);
    c.latE6 = (int32_t)optField(L, 1, "lat_e6", 0);
    c.lonE6 = (int32_t)optField(L, 1, "lon_e6", 0);
    c.lastMod = (uint32_t)optField(L, 1, "last_mod", c.lastAdvert);
    uint8_t f[kMaxFrame];
    return pushFrame(L, f, encodeContact((uint8_t)optField(L, 1, "code", RESP_CONTACT), c, f));
}

// @lua ez.companion.self_info(t) -> string
// @brief SELF_INFO frame, the answer to APP_START
// @param t { adv_type, tx_power, max_tx_power, pub, lat_e6?, lon_e6?, freq_khz, bw_hz, sf, cr, name }
// @example
// local f = ez.companion.self_info{ adv_type = 1, pub = pk, name = "me", freq_khz = 869618, bw_hz = 62500, sf = 7, cr = 5 }
// @end
LUA_FUNCTION(l_comp_self_info) {
    luaL_checktype(L, 1, LUA_TTABLE);
    SelfInfo s = {};
    s.advType = (uint8_t)optField(L, 1, "adv_type", 1);
    s.txPower = (uint8_t)optField(L, 1, "tx_power", 22);
    s.maxTxPower = (uint8_t)optField(L, 1, "max_tx_power", 22);
    bytesField(L, 1, "pub", s.pub, 32);
    s.latE6 = (int32_t)optField(L, 1, "lat_e6", 0);
    s.lonE6 = (int32_t)optField(L, 1, "lon_e6", 0);
    s.freqKhz = (uint32_t)optField(L, 1, "freq_khz", 0);
    s.bwHz = (uint32_t)optField(L, 1, "bw_hz", 0);
    s.sf = (uint8_t)optField(L, 1, "sf", 0);
    s.cr = (uint8_t)optField(L, 1, "cr", 0);
    char name[33];
    bytesField(L, 1, "name", (uint8_t*)name, 32);
    name[32] = '\0';
    s.name = name;
    uint8_t f[kMaxFrame];
    return pushFrame(L, f, encodeSelfInfo(s, f));
}

// @lua ez.companion.device_info(t) -> string
// @brief DEVICE_INFO frame, the answer to DEVICE_QUERY
// @param t { max_contacts, max_channels, ble_pin?, build_date, model, version, ["repeat"]?, path_hash_mode? }
// @example
// local f = ez.companion.device_info{ max_contacts = 64, max_channels = 8, model = "T-Deck", version = "ezOS" }
// @end
LUA_FUNCTION(l_comp_device_info) {
    luaL_checktype(L, 1, LUA_TTABLE);
    DeviceInfo d = {};
    d.maxContactsHalf = (uint8_t)(optField(L, 1, "max_contacts", 64) / 2);
    d.maxChannels = (uint8_t)optField(L, 1, "max_channels", 8);
    d.blePin = (uint32_t)optField(L, 1, "ble_pin", 0);
    char date[12], model[40], ver[20];
    bytesField(L, 1, "build_date", (uint8_t*)date, 11); date[11] = '\0';
    bytesField(L, 1, "model", (uint8_t*)model, 39); model[39] = '\0';
    bytesField(L, 1, "version", (uint8_t*)ver, 19); ver[19] = '\0';
    d.buildDate = date;
    d.model = model;
    d.version = ver;
    d.repeat = (uint8_t)optField(L, 1, "repeat", 0);
    d.pathHashMode = (uint8_t)optField(L, 1, "path_hash_mode", 0);
    uint8_t f[kMaxFrame];
    return pushFrame(L, f, encodeDeviceInfo(d, f));
}

// @lua ez.companion.contact_msg(t) -> string
// @brief CONTACT_MSG_RECV_V3 frame for a received DM
// @param t { snr?, pub (>= 6 bytes, prefix used), path_len (255 = direct), txt_type?, ts, text }
// @example
// local f = ez.companion.contact_msg{ pub = pk, path_len = 255, ts = 1700000000, text = "hi" }
// @end
LUA_FUNCTION(l_comp_contact_msg) {
    luaL_checktype(L, 1, LUA_TTABLE);
    uint8_t prefix[6];
    bytesField(L, 1, "pub", prefix, 6);
    lua_getfield(L, 1, "text");
    size_t tl = 0;
    const char* text = luaL_optlstring(L, -1, "", &tl);
    uint8_t f[kMaxFrame];
    size_t n = encodeContactMsg((int8_t)optField(L, 1, "snr", 0), prefix,
                                (uint8_t)optField(L, 1, "path_len", 0xFF),
                                (uint8_t)optField(L, 1, "txt_type", TXT_TYPE_PLAIN),
                                (uint32_t)optField(L, 1, "ts", 0), (const uint8_t*)text, tl, f);
    lua_pop(L, 1);
    return pushFrame(L, f, n);
}

// @lua ez.companion.channel_msg(t) -> string
// @brief CHANNEL_MSG_RECV_V3 frame for a received channel message
// @param t { snr?, channel (index), path_len, txt_type?, ts, text ("sender: message") }
// @example
// local f = ez.companion.channel_msg{ channel = 0, path_len = 255, ts = 1700000000, text = "bob: hi" }
// @end
LUA_FUNCTION(l_comp_channel_msg) {
    luaL_checktype(L, 1, LUA_TTABLE);
    lua_getfield(L, 1, "text");
    size_t tl = 0;
    const char* text = luaL_optlstring(L, -1, "", &tl);
    uint8_t f[kMaxFrame];
    size_t n = encodeChannelMsg((int8_t)optField(L, 1, "snr", 0),
                                (uint8_t)optField(L, 1, "channel", 0),
                                (uint8_t)optField(L, 1, "path_len", 0xFF),
                                (uint8_t)optField(L, 1, "txt_type", TXT_TYPE_PLAIN),
                                (uint32_t)optField(L, 1, "ts", 0), (const uint8_t*)text, tl, f);
    lua_pop(L, 1);
    return pushFrame(L, f, n);
}

// @lua ez.companion.sent(flood, ack, timeout_ms) -> string
// @brief SENT frame, the answer to SEND_TXT_MSG
// @example
// ez.ble.send(ez.companion.sent(true, 0x12345678, 12000))
// @end
LUA_FUNCTION(l_comp_sent) {
    uint8_t f[16];
    return pushFrame(L, f, encodeSent(lua_toboolean(L, 1), (uint32_t)luaL_checkinteger(L, 2),
                                      (uint32_t)luaL_checkinteger(L, 3), f));
}

// @lua ez.companion.send_confirmed(ack, rtt_ms) -> string
// @brief PUSH_SEND_CONFIRMED frame: the recipient acknowledged
// @example
// ez.ble.send(ez.companion.send_confirmed(ack, 1500))
// @end
LUA_FUNCTION(l_comp_send_confirmed) {
    uint8_t f[16];
    return pushFrame(L, f, encodeSendConfirmed((uint32_t)luaL_checkinteger(L, 1),
                                               (uint32_t)luaL_checkinteger(L, 2), f));
}

// @lua ez.companion.channel_info(idx, name, secret) -> string
// @brief CHANNEL_INFO frame, the answer to GET_CHANNEL
// @param secret 16-byte key, or nil for an unused slot
// @example
// ez.ble.send(ez.companion.channel_info(0, "Public", key))
// @end
LUA_FUNCTION(l_comp_channel_info) {
    uint8_t idx = (uint8_t)luaL_checkinteger(L, 1);
    const char* name = luaL_optstring(L, 2, "");
    size_t sl = 0;
    const char* secret = luaL_optlstring(L, 3, nullptr, &sl);
    uint8_t key[16] = {};
    if (secret) memcpy(key, secret, sl < 16 ? sl : 16);
    uint8_t f[kMaxFrame];
    return pushFrame(L, f, encodeChannelInfo(idx, name, key, f));
}

// @lua ez.companion.batt(mv, used_kb, total_kb) -> string
// @brief BATT_AND_STORAGE frame
// @example
// ez.ble.send(ez.companion.batt(3900, 0, 0))
// @end
LUA_FUNCTION(l_comp_batt) {
    uint8_t f[16];
    return pushFrame(L, f, encodeBattAndStorage((uint16_t)luaL_checkinteger(L, 1),
                                                (uint32_t)luaL_optinteger(L, 2, 0),
                                                (uint32_t)luaL_optinteger(L, 3, 0), f));
}

// @lua ez.companion.u32(code, value) -> string
// @brief A [code][u32] frame: CONTACTS_START, END_OF_CONTACTS, CURR_TIME
// @example
// ez.ble.send(ez.companion.u32(ez.companion.code.RESP_CURR_TIME, os.time()))
// @end
LUA_FUNCTION(l_comp_u32) {
    uint8_t f[8];
    return pushFrame(L, f, encodeCodeU32((uint8_t)luaL_checkinteger(L, 1),
                                         (uint32_t)luaL_checkinteger(L, 2), f));
}

// @lua ez.companion.pub(code, pub) -> string
// @brief A [code][pub:32] frame: PUSH_ADVERT, PUSH_PATH_UPDATED
// @example
// ez.ble.send(ez.companion.pub(ez.companion.code.PUSH_ADVERT, pk))
// @end
LUA_FUNCTION(l_comp_pub) {
    uint8_t code = (uint8_t)luaL_checkinteger(L, 1);
    size_t n = 0;
    const char* p = luaL_checklstring(L, 2, &n);
    uint8_t pub[32] = {};
    memcpy(pub, p, n < 32 ? n : 32);
    uint8_t f[40];
    return pushFrame(L, f, encodeCodePub(code, pub, f));
}

// @lua ez.companion.ok() -> string
// @brief OK frame
// @example
// ez.ble.send(ez.companion.ok())
// @end
LUA_FUNCTION(l_comp_ok) {
    uint8_t f[2];
    return pushFrame(L, f, encodeOk(f));
}

// @lua ez.companion.err(code) -> string
// @brief ERR frame with an error code (ez.companion.code.ERR_*)
// @example
// ez.ble.send(ez.companion.err(ez.companion.code.ERR_NOT_FOUND))
// @end
LUA_FUNCTION(l_comp_err) {
    uint8_t f[2];
    return pushFrame(L, f, encodeErr((uint8_t)luaL_checkinteger(L, 1), f));
}

static const luaL_Reg companion_funcs[] = {
    {"contact",        l_comp_contact},
    {"self_info",      l_comp_self_info},
    {"device_info",    l_comp_device_info},
    {"contact_msg",    l_comp_contact_msg},
    {"channel_msg",    l_comp_channel_msg},
    {"sent",           l_comp_sent},
    {"send_confirmed", l_comp_send_confirmed},
    {"channel_info",   l_comp_channel_info},
    {"batt",           l_comp_batt},
    {"u32",            l_comp_u32},
    {"pub",            l_comp_pub},
    {"ok",             l_comp_ok},
    {"err",            l_comp_err},
    {nullptr, nullptr}
};

void registerCompanionModule(lua_State* L) {
    lua_register_module(L, "companion", companion_funcs);
    // ez.companion.code: protocol constants by name.
    lua_getglobal(L, "ez");
    lua_getfield(L, -1, "companion");
    lua_newtable(L);
    struct { const char* n; int v; } codes[] = {
        {"APP_START", CMD_APP_START}, {"SEND_TXT_MSG", CMD_SEND_TXT_MSG},
        {"SEND_CHANNEL_TXT_MSG", CMD_SEND_CHANNEL_TXT_MSG}, {"GET_CONTACTS", CMD_GET_CONTACTS},
        {"GET_DEVICE_TIME", CMD_GET_DEVICE_TIME}, {"SET_DEVICE_TIME", CMD_SET_DEVICE_TIME},
        {"SEND_SELF_ADVERT", CMD_SEND_SELF_ADVERT}, {"SET_ADVERT_NAME", CMD_SET_ADVERT_NAME},
        {"ADD_UPDATE_CONTACT", CMD_ADD_UPDATE_CONTACT}, {"SYNC_NEXT_MESSAGE", CMD_SYNC_NEXT_MESSAGE},
        {"RESET_PATH", CMD_RESET_PATH}, {"REMOVE_CONTACT", CMD_REMOVE_CONTACT},
        {"GET_BATT_AND_STORAGE", CMD_GET_BATT_AND_STORAGE}, {"DEVICE_QUERY", CMD_DEVICE_QUERY},
        {"GET_CONTACT_BY_KEY", CMD_GET_CONTACT_BY_KEY}, {"GET_CHANNEL", CMD_GET_CHANNEL},
        {"SET_CHANNEL", CMD_SET_CHANNEL},
        {"RESP_OK", RESP_OK}, {"RESP_ERR", RESP_ERR}, {"RESP_CONTACTS_START", RESP_CONTACTS_START},
        {"RESP_CONTACT", RESP_CONTACT}, {"RESP_END_OF_CONTACTS", RESP_END_OF_CONTACTS},
        {"RESP_CURR_TIME", RESP_CURR_TIME}, {"RESP_NO_MORE_MESSAGES", RESP_NO_MORE_MESSAGES},
        {"PUSH_ADVERT", PUSH_ADVERT}, {"PUSH_PATH_UPDATED", PUSH_PATH_UPDATED},
        {"PUSH_SEND_CONFIRMED", PUSH_SEND_CONFIRMED}, {"PUSH_MSG_WAITING", PUSH_MSG_WAITING},
        {"ERR_UNSUPPORTED_CMD", ERR_UNSUPPORTED_CMD}, {"ERR_NOT_FOUND", ERR_NOT_FOUND},
        {"ERR_TABLE_FULL", ERR_TABLE_FULL}, {"ERR_BAD_STATE", ERR_BAD_STATE},
        {"ERR_ILLEGAL_ARG", ERR_ILLEGAL_ARG},
        {"MAX_FRAME", (int)kMaxFrame}, {"MAX_TEXT", (int)kMaxText},
    };
    for (auto& c : codes) {
        lua_pushinteger(L, c.v);
        lua_setfield(L, -2, c.n);
    }
    lua_setfield(L, -2, "code");
    lua_pop(L, 2);
}
