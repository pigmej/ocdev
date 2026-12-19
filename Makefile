.PHONY: all clean test check check-versions check-examples test-live test-live-fresh dev-setup deps-update size-check FORCE

NIMFLAGS = -d:release --opt:size
NIM_TEST_FLAGS ?= --hints:off
# Guard against source archives picking up an enclosing repository's version.
OCDEV_VERSION ?= $(shell test -e .git && git describe --tags --always --dirty 2>/dev/null || printf '%s' dev)
export OCDEV_VERSION
TEST_SRC = cmd/ocdev/tests
TEST_BINS :=
# The recipe CLI includes a maintained YAML parser; keep its release budget explicit.
MAX_BINARY_BYTES ?= 2097152

all: bin/ocdev

bin/ocdev: cmd/ocdev/src/ocdev.nim cmd/ocdev/src/*.nim FORCE
	cd cmd/ocdev && nim c $(NIMFLAGS) "-d:Version=$$OCDEV_VERSION" -o:../../bin/ocdev src/ocdev.nim

bin/ocdev-debug: cmd/ocdev/src/ocdev.nim cmd/ocdev/src/*.nim FORCE
	cd cmd/ocdev && nim c "-d:Version=$$OCDEV_VERSION" -o:../../bin/ocdev-debug src/ocdev.nim

# Always invoke Nim: its cache tracks dependencies and compiler configuration,
# including version changes from Git state or overrides without source edits.
FORCE:

# Compile suites and their executable fixtures from the same Atlas workspace.
vpath %.nim $(TEST_SRC) $(TEST_SRC)/fixtures
bin/recipe_engine_harness: private EXTRA_TEST_FLAGS = --path:cmd/ocdev/src
bin/%: %.nim FORCE
	mkdir -p bin
	nim c $(NIM_TEST_FLAGS) $(EXTRA_TEST_FLAGS) --out:$@ $<

# Register a suite by test_ suffix, executable arguments in order, and optional
# focused target. Only registered suites run. test_support.nim is an import.
define suite
.PHONY: run-$(1) $(3)
test $(3): run-$(1)
run-$(1): bin/test_$(1) $(addprefix bin/,$(2))
	$$< $(foreach input,$(2),"$(abspath bin/$(input))")
TEST_BINS += bin/test_$(1) $(addprefix bin/,$(2))
endef

$(eval $(call suite,version,,test-version))
$(eval $(call suite,all))
$(eval $(call suite,process_support,process_probe))
$(eval $(call suite,recipes,,test-recipes))
$(eval $(call suite,list_json,ocdev fake_incus_list,test-list-json))
$(eval $(call suite,create_config,ocdev fake_incus_create_config,test-create-config))
$(eval $(call suite,exec,ocdev fake_incus_exec,test-exec))
$(eval $(call suite,cli_recipes,ocdev fake_incus_cli,test-recipes))
$(eval $(call suite,recipe_engine,recipe_engine_harness fake_incus_engine,test-recipes))

check: test check-versions check-examples

check-versions: bin/ocdev bin/ocdev-debug
	@set -e; for binary in $^; do \
		version=$$("$$binary" --version); \
		echo "$$binary version $$version"; \
		test "$$version" = "$$OCDEV_VERSION" || { echo "Expected $$OCDEV_VERSION" >&2; exit 1; }; \
	done

check-examples: bin/ocdev
	@set -e; for file in examples/recipes/*.yaml examples/projects/*/project.yaml; do \
		case "$$file" in examples/recipes/*) kind=recipe ;; *) kind=project ;; esac; \
		echo "Validating $$file"; \
		json=$$(bin/ocdev "$$kind" validate "$$file" --json); \
		printf '%s\n' "$$json" | jq -es 'length == 1 and .[0].valid == true' >/dev/null; \
	done

test-live: bin/ocdev
	@test "$$OCDEV_LIVE_TESTS" = 1 || (echo 'Set OCDEV_LIVE_TESTS=1 to authorize live container operations'; exit 1)
	bash cmd/ocdev/tests/recipe_smoke.sh

test-live-fresh: bin/ocdev
	bash cmd/ocdev/tests/fresh_smoke.sh

clean:
	rm -f bin/ocdev-debug bin/test-all bin/test-recipes $(sort $(TEST_BINS))
	rm -rf cmd/ocdev/deps/pkgs
	find cmd/ocdev -name "*.o" -delete

# Development helpers
dev-setup:
	@test -s cmd/ocdev/atlas.lock || { echo 'Missing cmd/ocdev/atlas.lock. Restore it from Git before running make dev-setup.' >&2; exit 1; }
	cd cmd/ocdev && atlas init && atlas rep

# Replay should generate local compiler paths and never overwrite ocdev.nimble.
deps-update:
	cd cmd/ocdev && atlas init && atlas --update install && atlas pin deps/resolved.lock && \
		jq -e 'select(.items | length > 0) | {items}' deps/resolved.lock > deps/updated.lock && \
		mv deps/updated.lock atlas.lock

size-check: bin/ocdev
	@echo "Binary size: $$(du -h bin/ocdev | cut -f1)"
	@size=$$(stat -c%s bin/ocdev 2>/dev/null || stat -f%z bin/ocdev); \
	if [ $$size -gt $(MAX_BINARY_BYTES) ]; then \
		echo "WARNING: Binary exceeds $(MAX_BINARY_BYTES)-byte target"; \
	fi
