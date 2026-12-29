#pragma once

struct lua_State;

// ez.mesh REQ / RESPONSE / capability-record codecs (req_pack, req_unpack,
// resp_pack, resp_unpack, caps_pack, caps_unpack) and the EZ_REQ / EZ_FEAT
// constant tables. Pure byte handling on top of mesh/datagram.h, kept
// apart from mesh_bindings.cpp so tools/tests/bindings can run it on the
// host without the radio stack.

// Adds the codec functions and constants to the existing ez.mesh table.
void registerMeshCodecFunctions(lua_State* L);
