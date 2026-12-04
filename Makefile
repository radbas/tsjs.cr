CRYSTAL ?= crystal
SHARDS  ?= shards
NPM     ?= npm
SOAK_SCALE ?= 1

SOURCES := $(shell find src -name '*.cr') src/radbas-tsjs/sucrase/bundle.js

.PHONY: all check deps ext ext-debug spec lint format format-check leakcheck valgrind sucrase bench clean

all: ext

# What CI runs.
check: format-check lint spec

deps: lib/.shards.info bin/ameba

lib/.shards.info: shard.yml
	$(SHARDS) install

bin/ameba: lib/.shards.info
	$(SHARDS) build ameba --release

# Release build of the engine (what consumers get from postinstall).
ext:
	$(MAKE) -C ext

# Specs link the debug build (-Dtsjs_debug): JS_FreeRuntime then asserts that
# no GC objects are left, which catches reference leaks.
ext-debug:
	$(MAKE) -C ext debug

spec: ext-debug
	$(CRYSTAL) spec -Dtsjs_debug

lint: bin/ameba
	bin/ameba

format:
	$(CRYSTAL) tool format src spec bench

format-check:
	$(CRYSTAL) tool format --check src spec bench

bin/soak: ext $(SOURCES) spec/leak/soak.cr
	@mkdir -p bin
	$(CRYSTAL) build --release -o bin/soak spec/leak/soak.cr

# Repeats every owning code path and fails if RSS keeps growing.
leakcheck: bin/soak
	SOAK_SCALE=$(SOAK_SCALE) bin/soak

# Boehm GC produces "possibly lost" noise; only definite leaks matter. The
# suppressions cover GC scanning and Crystal's crash handler.
valgrind: bin/soak
	SOAK_SCALE=0.01 SOAK_CHECK_RSS=0 valgrind --leak-check=full --show-leak-kinds=definite --errors-for-leak-kinds=definite \
		--suppressions=spec/leak/valgrind.supp --error-exitcode=1 bin/soak

# Regenerates src/radbas-tsjs/sucrase/bundle.js (the only target that needs Node).
sucrase:
	cd tools/sucrase && $(NPM) ci --no-audit --no-fund && $(NPM) run --silent bundle

bin/bench: ext $(SOURCES) bench/bench.cr
	@mkdir -p bin
	$(CRYSTAL) build --release -o bin/bench bench/bench.cr

bench: bin/bench
	bin/bench

clean:
	$(MAKE) -C ext clean
	rm -rf bin/soak bin/bench
