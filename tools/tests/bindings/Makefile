# Host tests for the C++ Lua bindings. See README.md.
#
#   make                 build and run every test (ASan + UBSan build)
#   make coverage        same tests in a gcov build, print the table and
#                        check it against coverage-baseline.json
#   make coverage-update raise coverage-baseline.json to the measured values
#   make clean
#
# Variables: LIBDEPS (PlatformIO library folder with Esp32Lua and
# ArduinoJson), CC / CXX / GCOV (default cc / c++ / gcov; the coverage build
# needs gcc), TESTS (default tests/*.lua), FILTER (run only cases whose
# name contains this text).
ROOT := ../../..
CC ?= cc
CXX ?= c++
GCOV ?= gcov
PYTHON ?= python3
include $(ROOT)/tools/host/lua_vm.mk

# Firmware sources under test, relative to $(ROOT)/src. The coverage gate
# covers exactly these files.
FIRMWARE_SRCS := \
    lua/bindings/timer_bindings.cpp \
    lua/bindings/bus_bindings.cpp \
    lua/lua_protect.cpp \
    lua/bindings/prefs_bindings.cpp \
    lua/bindings/mesh_codec_bindings.cpp \
    lua/bindings/companion_bindings.cpp \
    lua/bindings/crypto_bindings.cpp \
    lua/bindings/compression_bindings.cpp \
    lua/bindings/json_codec.cpp \
    lua/bindings/spam_bindings.cpp \
    mesh/datagram.cpp \
    mesh/companion_proto.cpp \
    remote/lua_result_json.cpp
# spam_filter.cpp is firmware code the spam bindings link against; its
# filtering logic has its own host test (tools/tests/spam_filter), so it
# is built here without counting toward the binding coverage gate.
HOST_SRCS := host/main.cpp host/ed25519_openssl.cpp ../history/ez_crypto_openssl.cpp \
    $(ROOT)/src/store_pubkey.cpp \
    $(ROOT)/src/mesh/spam_filter.cpp

# This directory's shims come first so they shadow the fuzzers' where a
# test needs more (a real Ed25519 verify).
CPPFLAGS := -Ishims -I$(ROOT)/tools/fuzz/shims -I$(ROOT)/src -I$(LUA_DIR) -I$(JSON_DIR)
WARN := -Wall -Wextra -Wno-unused-parameter -Wno-sign-compare -Wno-maybe-uninitialized
LDLIBS := -lcrypto -lz -lm

ASAN_FLAGS := -g -O1 -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all
COV_FLAGS := -g -O0 --coverage

TESTS ?= $(sort $(wildcard tests/*.lua))
RUN_ARGS := $(if $(FILTER),--filter "$(FILTER)")

.PHONY: all test coverage coverage-update clean
all: test

$(eval $(call LUA_VM_RULES,build/asan/lua,$(CC),$(ASAN_FLAGS) -w))
$(eval $(call LUA_VM_RULES,build/cov/lua,$(CC),-g -O0 -w))

# $(1) = build flavour (asan / cov), $(2) = its compiler flags
define HARNESS_RULES
FW_OBJS_$(1) := $$(patsubst %.cpp,build/$(1)/src/%.o,$$(FIRMWARE_SRCS))
HOST_OBJS_$(1) := $$(patsubst %.cpp,build/$(1)/host/%.o,$$(notdir $$(HOST_SRCS)))
build/$(1)/src/%.o: $$(ROOT)/src/%.cpp
	@mkdir -p $$(dir $$@)
	$$(CXX) -std=c++17 $$(CPPFLAGS) $(2) $$(WARN) -MMD -MP -c $$< -o $$@
build/$(1)/host/%.o: host/%.cpp
	@mkdir -p $$(dir $$@)
	$$(CXX) -std=c++17 $$(CPPFLAGS) $(2) $$(WARN) -MMD -MP -c $$< -o $$@
build/$(1)/host/%.o: ../history/%.cpp
	@mkdir -p $$(dir $$@)
	$$(CXX) -std=c++17 $$(CPPFLAGS) $(2) $$(WARN) -MMD -MP -c $$< -o $$@
build/$(1)/host/%.o: $$(ROOT)/src/mesh/%.cpp
	@mkdir -p $$(dir $$@)
	$$(CXX) -std=c++17 $$(CPPFLAGS) $(2) $$(WARN) -MMD -MP -c $$< -o $$@
build/$(1)/host/%.o: $$(ROOT)/src/%.cpp
	@mkdir -p $$(dir $$@)
	$$(CXX) -std=c++17 $$(CPPFLAGS) $(2) $$(WARN) -MMD -MP -c $$< -o $$@
build/$(1)/bindtest: $$(FW_OBJS_$(1)) $$(HOST_OBJS_$(1)) $$(LUA_OBJS_build/$(1)/lua)
	$$(CXX) $(2) $$^ $$(LDLIBS) -o $$@
-include $$(FW_OBJS_$(1):.o=.d) $$(HOST_OBJS_$(1):.o=.d)
endef
$(eval $(call HARNESS_RULES,asan,$(ASAN_FLAGS)))
$(eval $(call HARNESS_RULES,cov,$(COV_FLAGS)))

# Runs every script even after a failure, then fails if any did.
define RUN_TESTS
@status=0; for f in $(TESTS); do $(1) $(RUN_ARGS) lib/t.lua $$f || status=1; done; exit $$status
endef

test: build/asan/bindtest
	$(call RUN_TESTS,build/asan/bindtest)

# Counters from an earlier run would be added to this one.
coverage: build/cov/bindtest
	@find build/cov -name '*.gcda' -delete
	$(call RUN_TESTS,build/cov/bindtest)
	$(PYTHON) coverage.py --gcov "$(GCOV)" --objdir build/cov/src --root $(ROOT) --check $(COVERAGE_ARGS)

coverage-update: build/cov/bindtest
	@find build/cov -name '*.gcda' -delete
	$(call RUN_TESTS,build/cov/bindtest)
	$(PYTHON) coverage.py --gcov "$(GCOV)" --objdir build/cov/src --root $(ROOT) --update

clean:
	rm -rf build
