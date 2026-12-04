# Builds the QuickJS-ng engine core.
#
# Runs as the shard's postinstall, so it uses the consumer's toolchain (musl
# inside Alpine, glibc elsewhere). Needs only cc and ar.
#
#   make            libquickjs.a: release build (-O2, -DNDEBUG)
#   make debug      libquickjs-debug.a: assertions on. JS_FreeRuntime then
#                   asserts that no GC objects are left, which the specs use
#                   as a leak detector. Linked when compiling with -Dtsjs_debug.
#
# Flags follow QuickJS-ng's CMakeLists.txt: C11 with GNU extensions,
# _GNU_SOURCE, QUICKJS_NG_BUILD, -funsigned-char. -fwrapv because the engine
# relies on wrapping signed arithmetic in a few places.

CC      ?= cc
AR      ?= ar
VENDOR  := ../vendor/quickjs
SOURCES := quickjs.c libregexp.c libunicode.c dtoa.c
HEADERS := $(wildcard $(VENDOR)/*.h)

CFLAGS_BASE := -std=gnu11 -fPIC -fwrapv -funsigned-char \
               -D_GNU_SOURCE -DQUICKJS_NG_BUILD \
               -Wall -Wno-implicit-fallthrough -Wno-sign-compare \
               -Wno-missing-field-initializers -Wno-unused-parameter \
               -Wno-unused-but-set-variable -Wno-unused-result \
               -Wno-stringop-truncation -Wno-array-bounds -Wno-maybe-uninitialized
OPT_release := -O2 -DNDEBUG
OPT_debug   := -O1 -g -fno-omit-frame-pointer

RELEASE_OBJECTS := $(addprefix build/release/,$(SOURCES:.c=.o))
DEBUG_OBJECTS   := $(addprefix build/debug/,$(SOURCES:.c=.o))

.PHONY: all debug clean

all: libquickjs.a

debug: libquickjs-debug.a

libquickjs.a: $(RELEASE_OBJECTS)
	rm -f $@
	$(AR) rcs $@ $^

libquickjs-debug.a: $(DEBUG_OBJECTS)
	rm -f $@
	$(AR) rcs $@ $^

build/release/%.o: $(VENDOR)/%.c $(HEADERS) Makefile
	@mkdir -p build/release
	$(CC) $(CFLAGS_BASE) $(OPT_release) $(CFLAGS) -c $< -o $@

build/debug/%.o: $(VENDOR)/%.c $(HEADERS) Makefile
	@mkdir -p build/debug
	$(CC) $(CFLAGS_BASE) $(OPT_debug) $(CFLAGS) -c $< -o $@

clean:
	rm -rf build libquickjs.a libquickjs-debug.a libquickjs.mode
