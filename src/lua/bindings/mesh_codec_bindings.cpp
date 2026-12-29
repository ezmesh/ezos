// ez.mesh datagram codecs
// Lua wrappers around mesh/datagram.h: ezOS REQ / RESPONSE plaintexts and
// the capability record. No radio, identity or hardware headers, so
// tools/tests/bindings builds this file on the host.

#include "mesh_codec_bindings.h"
#include "../lua_bindings.h"
#include "../../mesh/datagram.h"

// @lua ez.mesh.req_pack(tag, req_type, data, multi, mask) -> string|nil
// @brief Encode an ezOS REQ plaintext ([tag:4 LE][type:1][len:1][data])
// @description Plaintext for a MeshCore REQ datagram (payload type 0x00) before
// encrypt-then-MAC. The tag doubles as upstream's request timestamp and is
// reflected in the RESPONSE. req_type must be in the ezOS range 0xE0..0xEF
// (ez.mesh.EZ_REQ), which stock MeshCore firmware ignores.
// @param tag 32-bit request tag (unique per sender, normally the unix time)
// @param req_type Request type 0xE0..0xEF
// @param data Binary string, at most 170 bytes
// @param multi Optional: true appends the multi-part trailer (the sender
// reassembles replies split over several RESPONSEs); dropped when it does
// not fit
// @param mask Optional: with multi, re-request only these parts (bit i = part i)
// @return Plaintext string, or nil when the type or length is invalid
// @end
LUA_FUNCTION(l_mesh_req_pack) {
    lua_Integer tag = luaL_checkinteger(L, 1);
    lua_Integer type = luaL_checkinteger(L, 2);
    size_t len = 0;
    const char* data = luaL_optlstring(L, 3, "", &len);
    bool multi = lua_toboolean(L, 4);
    lua_Integer mask = luaL_optinteger(L, 5, 0);
    if (type < 0 || type > 0xFF || mask < 0 || mask > 0xFFFF) { lua_pushnil(L); return 1; }
    uint8_t out[datagram::kMaxPlain];
    size_t n = 0;
    if (multi) {
        n = datagram::buildEzReqExt((uint32_t)tag, (uint8_t)type, (const uint8_t*)data, len, true,
                                    (uint16_t)mask, out, sizeof(out));
    }
    if (n == 0) {
        n = datagram::buildEzReq((uint32_t)tag, (uint8_t)type, (const uint8_t*)data, len, out,
                                 sizeof(out));
    }
    if (n == 0) { lua_pushnil(L); return 1; }
    lua_pushlstring(L, (const char*)out, n);
    return 1;
}

// @lua ez.mesh.req_unpack(plaintext) -> table|nil
// @brief Decode a decrypted ezOS REQ plaintext
// @description Accepts trailing AES zero padding. Returns nil for anything that
// is not an ezOS request (including upstream request types 0x00..0x09).
// Only call this on plaintext whose MAC already verified.
// @param plaintext Decrypted REQ payload
// @return {tag, type, data, multi, mask}: multi = the sender reassembles
// multi-part replies, mask = parts asked for again (0 = all), or nil
// @end
LUA_FUNCTION(l_mesh_req_unpack) {
    size_t n = 0;
    const char* p = luaL_checklstring(L, 1, &n);
    datagram::EzReq r;
    if (!datagram::parseEzReq((const uint8_t*)p, n, r)) { lua_pushnil(L); return 1; }
    datagram::ReqExt e = datagram::parseReqExt((const uint8_t*)p, n, r);
    lua_createtable(L, 0, 5);
    lua_pushboolean(L, e.multi);
    lua_setfield(L, -2, "multi");
    lua_pushinteger(L, e.mask);
    lua_setfield(L, -2, "mask");
    lua_pushinteger(L, r.tag);
    lua_setfield(L, -2, "tag");
    lua_pushinteger(L, r.type);
    lua_setfield(L, -2, "type");
    lua_pushlstring(L, (const char*)r.data, r.len);
    lua_setfield(L, -2, "data");
    return 1;
}

// @lua ez.mesh.resp_pack(tag, data) -> string|nil
// @brief Encode an ezOS RESPONSE plaintext ([tag:4 LE][len:1][data])
// @param tag Tag of the request being answered
// @param data Binary string, at most 171 bytes
// @return Plaintext string, or nil when too long
// @end
LUA_FUNCTION(l_mesh_resp_pack) {
    lua_Integer tag = luaL_checkinteger(L, 1);
    size_t len = 0;
    const char* data = luaL_optlstring(L, 2, "", &len);
    uint8_t out[datagram::kMaxPlain];
    size_t n = datagram::buildEzResp((uint32_t)tag, (const uint8_t*)data, len, out, sizeof(out));
    if (n == 0) { lua_pushnil(L); return 1; }
    lua_pushlstring(L, (const char*)out, n);
    return 1;
}

// @lua ez.mesh.resp_unpack(plaintext) -> table|nil
// @brief Decode a decrypted ezOS RESPONSE plaintext
// @param plaintext Decrypted RESPONSE payload (or the extra of a PATH return)
// @return {tag, data, part, total} or nil; part (0-based) and total only
// for one part of a multi-part reply
// @end
LUA_FUNCTION(l_mesh_resp_unpack) {
    size_t n = 0;
    const char* p = luaL_checklstring(L, 1, &n);
    datagram::EzResp r;
    if (!datagram::parseEzResp((const uint8_t*)p, n, r)) { lua_pushnil(L); return 1; }
    datagram::RespPart part = datagram::parseRespPart((const uint8_t*)p, n, r);
    lua_createtable(L, 0, 4);
    if (part.present) {
        lua_pushinteger(L, part.idx);
        lua_setfield(L, -2, "part");
        lua_pushinteger(L, part.total);
        lua_setfield(L, -2, "total");
    }
    lua_pushinteger(L, r.tag);
    lua_setfield(L, -2, "tag");
    lua_pushlstring(L, (const char*)r.data, r.len);
    lua_setfield(L, -2, "data");
    return 1;
}

// @lua ez.mesh.resp_part_pack(tag, reply, part) -> string, integer | nil
// @brief Encode one part of a multi-part ezOS RESPONSE
// @description Part `part` (0-based) of `reply` split into 168-byte pieces,
// as [tag:4 LE][len:1][piece][0x01][part:1][total:1]. Only for requesters
// whose REQ carried the multi-part trailer (req_unpack().multi).
// @param tag Tag of the request being answered
// @param reply Whole reply, at most 16 * 168 bytes
// @param part Part index, 0-based
// @return Plaintext string and the part count, or nil when out of range
// @end
LUA_FUNCTION(l_mesh_resp_part_pack) {
    lua_Integer tag = luaL_checkinteger(L, 1);
    size_t len = 0;
    const char* reply = luaL_checklstring(L, 2, &len);
    lua_Integer idx = luaL_checkinteger(L, 3);
    size_t total = datagram::partCount(len);
    if (total == 0 || idx < 0 || (size_t)idx >= total) { lua_pushnil(L); return 1; }
    uint8_t out[datagram::kMaxPlain];
    size_t n = datagram::buildEzRespPart((uint32_t)tag, (const uint8_t*)reply, len, (size_t)idx,
                                         out, sizeof(out));
    if (n == 0) { lua_pushnil(L); return 1; }
    lua_pushlstring(L, (const char*)out, n);
    lua_pushinteger(L, (lua_Integer)total);
    return 2;
}

// @lua ez.mesh.caps_pack(features, version) -> string|nil
// @brief Encode an ezOS capability record ([proto:1][features:4 LE][len:1][version])
// @param features Feature bit mask (ez.mesh.EZ_FEAT)
// @param version Printable ASCII firmware version, truncated to 32 chars
// @return Record string, or nil when version has non-printable bytes
// @end
LUA_FUNCTION(l_mesh_caps_pack) {
    lua_Integer feat = luaL_checkinteger(L, 1);
    const char* ver = luaL_optstring(L, 2, "");
    uint8_t out[64];
    size_t n = datagram::buildCaps((uint32_t)feat, ver, out, sizeof(out));
    if (n == 0) { lua_pushnil(L); return 1; }
    lua_pushlstring(L, (const char*)out, n);
    return 1;
}

// @lua ez.mesh.caps_unpack(record) -> table|nil
// @brief Decode an ezOS capability record
// @param record Bytes from a capability RESPONSE
// @return {proto, features, version} or nil
// @end
LUA_FUNCTION(l_mesh_caps_unpack) {
    size_t n = 0;
    const char* p = luaL_checklstring(L, 1, &n);
    datagram::Caps c;
    if (!datagram::parseCaps((const uint8_t*)p, n, c)) { lua_pushnil(L); return 1; }
    lua_createtable(L, 0, 3);
    lua_pushinteger(L, c.proto);
    lua_setfield(L, -2, "proto");
    lua_pushinteger(L, c.features);
    lua_setfield(L, -2, "features");
    lua_pushstring(L, c.version);
    lua_setfield(L, -2, "version");
    return 1;
}

static const luaL_Reg mesh_codec_funcs[] = {
    {"req_pack",             l_mesh_req_pack},
    {"req_unpack",           l_mesh_req_unpack},
    {"resp_pack",            l_mesh_resp_pack},
    {"resp_unpack",          l_mesh_resp_unpack},
    {"resp_part_pack",       l_mesh_resp_part_pack},
    {"caps_pack",            l_mesh_caps_pack},
    {"caps_unpack",          l_mesh_caps_unpack},
    {nullptr, nullptr}
};

void registerMeshCodecFunctions(lua_State* L) {
    lua_getglobal(L, "ez");
    lua_getfield(L, -1, "mesh");
    luaL_setfuncs(L, mesh_codec_funcs, 0);

    // ezOS request types carried in REQ datagrams (src/mesh/datagram.h)
    lua_newtable(L);
    lua_pushinteger(L, datagram::kReqCustom);
    lua_setfield(L, -2, "CUSTOM");
    lua_pushinteger(L, datagram::kReqCaps);
    lua_setfield(L, -2, "CAPS");
    lua_pushinteger(L, datagram::kReqAdmin);
    lua_setfield(L, -2, "ADMIN");
    lua_pushinteger(L, datagram::kReqMeta);
    lua_setfield(L, -2, "META");
    lua_setfield(L, -2, "EZ_REQ");

    // Capability feature bits
    lua_newtable(L);
    lua_pushinteger(L, datagram::kFeatCustom);
    lua_setfield(L, -2, "CUSTOM");
    lua_pushinteger(L, datagram::kFeatMeta);
    lua_setfield(L, -2, "META");
    lua_pushinteger(L, datagram::kFeatAdmin);
    lua_setfield(L, -2, "ADMIN");
    lua_pushinteger(L, datagram::kFeatHomeNode);
    lua_setfield(L, -2, "HOME_NODE");
    lua_setfield(L, -2, "EZ_FEAT");

    lua_pop(L, 2);
}
