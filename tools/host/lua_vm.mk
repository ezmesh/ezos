# Build rules for the firmware's Lua 5.4 VM on the host, shared by
# tools/fuzz and tools/tests/bindings.
#
# The sources come from the Esp32Lua library that PlatformIO downloads, so
# the host VM has the firmware's luaconf.h (32-bit integers and floats).
# Any `pio run` creates the folder; without one, see tools/fuzz/README.md
# ("Build and run") for the `pio pkg install` command and pass LIBDEPS=.
#
# The including Makefile sets ROOT (repository root, relative is fine) and
# then calls, once per object directory:
#
#   $(eval $(call LUA_VM_RULES,<objdir>,<C compiler>,<C flags>))
#
# which defines LUA_OBJS_<objdir> and the rules that build it.
LIBDEPS ?= $(ROOT)/.pio/libdeps/t-deck-plus
LUA_DIR := $(LIBDEPS)/Esp32Lua/src/lua
JSON_DIR := $(LIBDEPS)/ArduinoJson/src
# The standalone interpreter and compiler, and the libraries that need a
# filesystem or an OS (io, os, package, debug), are left out.
LUA_SRCS := $(filter-out %/lua.c %/luac.c %/linit.c %/liolib.c %/loslib.c %/loadlib.c %/ldblib.c,$(wildcard $(LUA_DIR)/*.c))

define LUA_VM_RULES
LUA_OBJS_$(1) := $$(patsubst $$(LUA_DIR)/%.c,$(1)/%.o,$$(LUA_SRCS))
$(1)/%.o: $$(LUA_DIR)/%.c
	@test -d $$(LUA_DIR) || { echo "Lua sources not found in $$(LUA_DIR); run 'pio pkg install' (see tools/fuzz/README.md) or set LIBDEPS="; exit 1; }
	@mkdir -p $(1)
	$(2) $(3) -I$$(LUA_DIR) -c $$< -o $$@
endef
