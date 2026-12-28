# ezOS simulator: the firmware's C++ sources and embedded Lua, built for
# the host against the HAL in hal/. See README.md.
#
#   make                 native build -> build/native/ezos-sim
#   make web             WebAssembly build -> web/dist/ (needs emcc on PATH)
#   make run             native build, then run it
#   make serve           web build, then serve web/dist on http://localhost:8080
#   make clean
#
# Variables: LIBDEPS (PlatformIO library folder with Esp32Lua, ArduinoJson,
# LovyanGFX, Crypto, JPEGENC, PNGenc; default ../../.pio/libdeps/t-deck-plus),
# SDL2_CFLAGS / SDL2_LIBS (default from pkg-config sdl2), CXX, CC, OPT.
ROOT := $(abspath ../..)
LIBDEPS ?= $(ROOT)/.pio/libdeps/t-deck-plus
PYTHON ?= python3
OPT ?= -O2 -g
.DEFAULT_GOAL := native

LUA_DIR := $(LIBDEPS)/Esp32Lua/src/lua
JSON_DIR := $(LIBDEPS)/ArduinoJson/src
LGFX_DIR := $(LIBDEPS)/LovyanGFX/src
CRYPTO_DIR := $(LIBDEPS)/Crypto
TINYGPS_DIR := $(LIBDEPS)/TinyGPSPlus/src
JPEGENC_DIR := $(LIBDEPS)/JPEGENC/src
PNGENC_DIR := $(LIBDEPS)/PNGenc/src

# The standalone interpreter and compiler are left out; everything else is
# what the firmware links (linit.c opens io/os/package/debug on the device
# too).
LUA_SRCS := $(filter-out %/lua.c %/luac.c,$(wildcard $(LUA_DIR)/*.c))

# Firmware sources compiled unmodified, relative to src/.
FW_SRCS := \
    lua/lua_runtime.cpp lua/script_loader.cpp lua/async.cpp lua/lua_protect.cpp \
    lua/embedded_lua_scripts.cpp lua/embedded_docs.cpp \
    lua/bindings/bus_bindings.cpp lua/bindings/timer_bindings.cpp \
    lua/bindings/prefs_bindings.cpp lua/bindings/storage_bindings.cpp \
    lua/bindings/crypto_bindings.cpp lua/bindings/compression_bindings.cpp \
    lua/bindings/json_codec.cpp lua/bindings/display_bindings.cpp \
    lua/bindings/docs_bindings.cpp lua/bindings/identity_bindings.cpp \
    lua/bindings/keyboard_bindings.cpp lua/bindings/touch_bindings.cpp \
    lua/bindings/mesh_bindings.cpp lua/bindings/mesh_codec_bindings.cpp \
    lua/bindings/spam_bindings.cpp lua/bindings/companion_bindings.cpp \
    lua/bindings/system_bindings.cpp lua/bindings/synth_bindings.cpp \
    lua/bindings/gps_bindings.cpp lua/bindings/radio_bindings.cpp \
    lua/bindings/image_bindings.cpp lua/bindings/debug_bindings.cpp \
    lua/bindings/bench_bindings.cpp lua/bindings/ntp_bindings.cpp \
    lua/bindings/remote_bindings.cpp lua/bindings/meshtastic_bindings.cpp \
    hardware/display.cpp hardware/contours.cpp hardware/contour_field.cpp \
    hardware/gps.cpp hardware/sd_manager.cpp hardware/radio.cpp \
    audio/synth.cpp \
    mesh/advert_data.cpp mesh/companion_proto.cpp mesh/datagram.cpp \
    mesh/identity.cpp mesh/identity_wrap.cpp mesh/meshcore.cpp \
    mesh/meshtastic_wire.cpp mesh/node_store_codec.cpp mesh/node_store.cpp \
    mesh/packet.cpp mesh/spam_filter.cpp \
    util/ez_inflate.cpp util/history_seal.cpp util/log.cpp \
    util/pbkdf2_sha256.cpp util/rle.cpp util/emoji_text.cpp fonts/emoji_glyphs.cpp \
    remote/remote_control.cpp remote/lua_result_json.cpp remote/wifi_proto.cpp \
    boot_profile.cpp boot_splash.cpp settings.cpp ota_pubkey.cpp store_pubkey.cpp \
    generated/contour_tables.cpp generated/embedded_assets.cpp
FW_C_SRCS := util/qrcode/qrcodegen.c

# Third-party libraries the firmware links, compiled from LIBDEPS.
CRYPTO_SRCS := $(addprefix $(CRYPTO_DIR)/,Crypto.cpp Ed25519.cpp Curve25519.cpp SHA512.cpp \
    SHA256.cpp Hash.cpp BigNumberUtil.cpp RNG.cpp NoiseSource.cpp AES128.cpp AES256.cpp \
    AESCommon.cpp BlockCipher.cpp GCM.cpp GHASH.cpp GF128.cpp Cipher.cpp \
    AuthenticatedCipher.cpp CTR.cpp AES192.cpp ChaCha.cpp)
LIB_SRCS := $(CRYPTO_SRCS) $(TINYGPS_DIR)/TinyGPS++.cpp $(JPEGENC_DIR)/JPEGENC.cpp $(PNGENC_DIR)/PNGenc.cpp \
    $(wildcard $(LGFX_DIR)/lgfx/v1/*.cpp) $(wildcard $(LGFX_DIR)/lgfx/utility/*.c) \
    $(wildcard $(LGFX_DIR)/lgfx/Fonts/IPA/*.c) $(wildcard $(LGFX_DIR)/lgfx/Fonts/efont/*.c)
LIB_C_SRCS := $(filter %.c,$(LIB_SRCS))
LIB_CXX_SRCS := $(filter %.cpp,$(LIB_SRCS))

# The simulator's HAL: replacements for the hardware drivers and the
# bindings that need a radio, WiFi, audio or OTA flash.
HAL_SRCS := $(wildcard hal/src/*.cpp) $(wildcard host/*.cpp)

VERSION := $(shell cd $(ROOT) && $(PYTHON) -c "import sys; sys.path.insert(0,'scripts'); from ezos_version import base_version; print(base_version('.'))" 2>/dev/null)+sim
BUILD_SHA := $(shell git -C $(ROOT) rev-parse --short=7 HEAD 2>/dev/null)

GEN := $(ROOT)/src/lua/embedded_lua_scripts.cpp $(ROOT)/src/lua/embedded_docs.cpp \
    $(ROOT)/src/generated/contour_tables.cpp $(ROOT)/src/generated/embedded_assets.cpp

COMMON_DEFS := -DEZ_SIM=1 -DEZ_DISPLAY_PANEL_HEADER='"sim_display_panel.h"' \
    -DEZOS_VERSION='"$(VERSION)"' -DEZOS_BUILD_SHA='"$(BUILD_SHA)"' \
    -DBOARD_HAS_PSRAM -DLGFX_SDL=1 -DRNG_WORD_TRNG=1 '-DRNG_WORD_TRNG_GET()=esp_random()' -DLGFX_USE_V1 -DARDUINOJSON_ENABLE_ARDUINO_STRING=1
INCLUDES := -Ihal/include -I$(ROOT)/src -I$(ROOT)/src/lua -I$(LUA_DIR) -I$(JSON_DIR) -I$(LGFX_DIR) \
    -I$(CRYPTO_DIR) -I$(TINYGPS_DIR) -I$(JPEGENC_DIR) -I$(PNGENC_DIR)
WARN := -w

# ---- native ----------------------------------------------------------------
NATIVE := build/native
SDL2_CFLAGS ?= $(shell pkg-config --cflags sdl2 2>/dev/null)
SDL2_LIBS ?= $(shell pkg-config --libs sdl2 2>/dev/null || echo -lSDL2)
N_CC ?= $(CC)
N_CXX ?= $(CXX)
N_FLAGS := $(OPT) $(COMMON_DEFS) $(SDL2_CFLAGS)
N_LIBS := $(SDL2_LIBS) -lz -lm -lpthread

# ---- web -------------------------------------------------------------------
WEB := build/web
EMCC ?= emcc
EMXX ?= em++
W_PORTS := -sUSE_SDL=2 -sUSE_ZLIB=1
# -O2 at link time also runs wasm-opt; without -g the output carries no
# debug info or names. Use W_OPT=-Os for a smaller, slower build. The prefix
# map keeps the build machine's paths out of assert() messages.
W_OPT ?= -O2
W_FLAGS := $(W_OPT) -ffile-prefix-map=$(ROOT)/= $(COMMON_DEFS) $(W_PORTS) -fwasm-exceptions -sSUPPORT_LONGJMP=wasm
W_LINK := $(W_PORTS) -fwasm-exceptions -sSUPPORT_LONGJMP=wasm -sALLOW_MEMORY_GROWTH=1 \
    -sINITIAL_MEMORY=64MB -sSTACK_SIZE=1MB -lidbfs.js \
    -sEXPORTED_RUNTIME_METHODS=FS,IDBFS,callMain,ccall -sEXPORTED_FUNCTIONS=_main,_sim_web_key,_sim_web_lua,_sim_web_demo \
    --preload-file data/sd@/sim/sd --preload-file data/fs@/sim/fs-seed

# objects for a build dir $(1), compilers $(2) $(3), flags $(4)
define OBJS
$(1)_FW := $$(patsubst %.cpp,$(1)/fw/%.o,$$(FW_SRCS)) $$(patsubst %.c,$(1)/fw/%.o,$$(FW_C_SRCS))
$(1)_LUA := $$(patsubst $$(LUA_DIR)/%.c,$(1)/lua/%.o,$$(LUA_SRCS))
$(1)_LIB := $$(patsubst $$(LIBDEPS)/%.cpp,$(1)/lib/%.o,$$(LIB_CXX_SRCS)) $$(patsubst $$(LIBDEPS)/%.c,$(1)/lib/%.o,$$(LIB_C_SRCS))
$(1)_HAL := $$(patsubst %.cpp,$(1)/hal/%.o,$$(HAL_SRCS))
$(1)_ALL := $$($(1)_FW) $$($(1)_LUA) $$($(1)_LIB) $$($(1)_HAL)
$(1)/fw/%.o: $$(ROOT)/src/%.cpp | gen
	@mkdir -p $$(dir $$@)
	$(3) -std=gnu++17 $$(INCLUDES) $(4) $$(WARN) -MMD -MP -c $$< -o $$@
$(1)/fw/%.o: $$(ROOT)/src/%.c
	@mkdir -p $$(dir $$@)
	$(2) $$(INCLUDES) $(4) $$(WARN) -c $$< -o $$@
$(1)/lua/%.o: $$(LUA_DIR)/%.c
	@test -d $$(LUA_DIR) || { echo "Lua sources not found in $$(LUA_DIR); see README.md (LIBDEPS)"; exit 1; }
	@mkdir -p $$(dir $$@)
	$(2) $(4) -I$$(LUA_DIR) -w -c $$< -o $$@
$(1)/lib/%.o: $$(LIBDEPS)/%.cpp
	@mkdir -p $$(dir $$@)
	$(3) -std=gnu++17 $$(INCLUDES) $(4) $$(LIB_EXTRA) -w -c $$< -o $$@
# TinyGPS++ defines its own millis() unless built as an Arduino library.
$(1)/lib/TinyGPSPlus/src/TinyGPS++.o: LIB_EXTRA := -DARDUINO=10800
$(1)/lib/%.o: $$(LIBDEPS)/%.c
	@mkdir -p $$(dir $$@)
	$(2) $$(INCLUDES) $(4) -w -c $$< -o $$@
$(1)/hal/%.o: %.cpp | gen
	@mkdir -p $$(dir $$@)
	$(3) -std=gnu++17 $$(INCLUDES) $(4) -Wall -Wno-unused-parameter -MMD -MP -c $$< -o $$@
-include $$($(1)_FW:.o=.d) $$($(1)_HAL:.o=.d)
endef
$(eval $(call OBJS,$(NATIVE),$(N_CC),$(N_CXX),$(N_FLAGS)))
$(eval $(call OBJS,$(WEB),$(EMCC),$(EMXX),$(W_FLAGS)))

.PHONY: all native web run serve gen clean
all: native
native: $(NATIVE)/ezos-sim
web: web/dist/index.html

$(NATIVE)/ezos-sim: $($(NATIVE)_ALL)
	$(N_CXX) $(OPT) $^ $(N_LIBS) -o $@

web/dist/index.html: $($(WEB)_ALL) web/shell.html
	@mkdir -p web/dist
	$(EMXX) $(W_FLAGS) $($(WEB)_ALL) $(W_LINK) --shell-file web/shell.html -o web/dist/index.html

# Firmware code generators, the same ones platformio.ini runs before a build.
# luac32 compiles the embedded Lua to the device's 32-bit bytecode.
# The generated sources exist only after gen has run (they are git-ignored),
# so make needs a rule that produces them; gen itself always reruns.
$(GEN): | gen ;

gen: $(ROOT)/tools/bin/luac32
	cd $(ROOT) && $(PYTHON) scripts/embed_lua_scripts.py >/dev/null
	cd $(ROOT) && $(PYTHON) scripts/embed_assets.py >/dev/null
	cd $(ROOT) && $(PYTHON) tools/contours/gen_contours.py >/dev/null

$(ROOT)/tools/bin/luac32:
	@mkdir -p $(dir $@)
	$(N_CC) -O2 -w -o $@ $(filter-out %/lua.c,$(wildcard $(LUA_DIR)/*.c)) -lm

# State lives in sim-data/ (fs, sd, nvs.txt); the SD card starts as a copy
# of data/sd. ARGS passes options through, e.g. make run ARGS="--size 480x222".
run: native
	@test -d sim-data/sd || { mkdir -p sim-data && cp -r data/sd sim-data/sd; }
	./$(NATIVE)/ezos-sim --data sim-data $(ARGS)

serve: web
	$(PYTHON) web/serve.py web/dist 8080

clean:
	rm -rf build web/dist
