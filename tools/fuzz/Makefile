# Override with FUZZ_CXX / FUZZ_CC (e.g. clang++-18) when clang is not on PATH as clang++.
CXX := $(or $(FUZZ_CXX),clang++)
ROOT := ../..
CPPFLAGS := -Ishims -I$(ROOT)/src
CXXFLAGS := -std=c++17 -g -O1 -fno-omit-frame-pointer -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all -Wall -Wextra
TARGETS := packet advert node_store remote remote_wifi rle datagram meshtastic emoji_text lua_bindings
BINS := $(addprefix build/fuzz_,$(TARGETS))

# Lua bindings target: real Lua VM + ArduinoJson from the PlatformIO library
# folder (populated by any `pio run`, or by `pio pkg install`; see README).
# The VM build rules are shared with tools/tests/bindings.
CC := $(or $(FUZZ_CC),clang)
CFLAGS := -g -O1 -fno-omit-frame-pointer -fsanitize=fuzzer-no-link,address,undefined -fno-sanitize-recover=all -w
include $(ROOT)/tools/host/lua_vm.mk
$(eval $(call LUA_VM_RULES,build/lua,$(CC),$(CFLAGS)))
LUA_OBJS := $(LUA_OBJS_build/lua)
.PHONY: all seeds run clean
all: $(BINS)
build:
	mkdir -p $@
build/fuzz_packet: fuzz_packet.cpp $(ROOT)/src/mesh/packet.cpp $(ROOT)/src/mesh/routing.cpp | build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(filter %.cpp,$^) -o $@
build/fuzz_advert: fuzz_advert.cpp $(ROOT)/src/mesh/advert_data.cpp | build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(filter %.cpp,$^) -o $@
build/fuzz_node_store: fuzz_node_store.cpp $(ROOT)/src/mesh/node_store_codec.cpp | build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(filter %.cpp,$^) -o $@
build/fuzz_remote: fuzz_remote.cpp | build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(filter %.cpp,$^) -o $@
build/fuzz_remote_wifi: fuzz_remote_wifi.cpp $(ROOT)/src/remote/wifi_proto.cpp | build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(filter %.cpp,$^) -o $@
build/fuzz_datagram: fuzz_datagram.cpp $(ROOT)/src/mesh/datagram.cpp | build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(filter %.cpp,$^) -o $@
build/fuzz_meshtastic: fuzz_meshtastic.cpp $(ROOT)/src/mesh/meshtastic_wire.cpp | build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(filter %.cpp,$^) -o $@
build/fuzz_emoji_text: fuzz_emoji_text.cpp $(ROOT)/src/util/emoji_text.cpp $(ROOT)/src/fonts/emoji_glyphs.cpp | build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(filter %.cpp,$^) -o $@
build/fuzz_rle: fuzz_rle.cpp $(ROOT)/src/util/rle.cpp | build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(filter %.cpp,$^) -o $@
# Header changes must rebuild harnesses too.
$(BINS): $(wildcard $(ROOT)/src/mesh/*.h $(ROOT)/src/remote/request_parser.h $(ROOT)/src/remote/wifi_proto.h $(ROOT)/src/util/rle.h $(ROOT)/src/util/emoji_text.h $(ROOT)/src/fonts/emoji_glyphs.h shims/*.h)
seeds:
	python3 generate_seeds.py
run: all
	./run.sh $(SECONDS_PER_TARGET)

LUA_BINDINGS := $(ROOT)/src/lua/bindings/crypto_bindings.cpp $(ROOT)/src/lua/bindings/compression_bindings.cpp \
    $(ROOT)/src/lua/bindings/json_codec.cpp $(ROOT)/src/remote/lua_result_json.cpp lua_host/ez_crypto_host.cpp \
    $(ROOT)/src/store_pubkey.cpp
build/fuzz_lua_bindings: fuzz_lua_bindings.cpp $(LUA_BINDINGS) $(LUA_OBJS) | build
	$(CXX) $(CPPFLAGS) -I$(ROOT)/src/lua -I$(LUA_DIR) -I$(JSON_DIR) $(CXXFLAGS) -Wno-unused-parameter -Wno-sign-compare \
	    fuzz_lua_bindings.cpp $(LUA_BINDINGS) $(LUA_OBJS) -lz -o $@

clean:
	rm -rf build work artifacts
