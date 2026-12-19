# Developing ocdev

[Start here](../README.md) · [Command guide](commands.md) · [Recipes](recipes.md)

## Build from a checkout

Linux CI and release builds use Nim 2.4.x. The minimum compiler version is
2.4.0. Install Atlas, Git, GNU Make and a C toolchain. The test suite also
uses Bash, jq and binary utilities such as `strip`. Run these commands from
the repository root.

```sh
nim --version
atlas --version
make dev-setup
make
bin/ocdev --version
```

`make` builds the optimized CLI in `bin/ocdev`. `make bin/ocdev-debug` builds
a debug version. Running these binaries directly keeps an installed copy
unchanged. Neither binary needs Nim or Atlas at runtime.

## Run the checks

```sh
make check
```

This is the same command CI runs after setup. It runs the offline suites,
builds the release and debug CLIs, checks their embedded versions and validates
all bundled recipe and project examples. Tests use private homes and compiled
fake Incus executables. They do not need a daemon, an existing snapshot or
network access after dependency setup.

| Target | Coverage |
| --- | --- |
| `make test` | All offline suites without the extra CLI version and public example checks |
| `make test-version` | Minimal checkouts, Git and archive versions, overrides and post-strip behavior |
| `make test-list-json` | The public list schema, error behavior and table compatibility |
| `make test-create-config` | Image and clone selection, invalid settings and flag precedence |
| `make test-exec` | Raw I/O, argument handling, concurrent sessions and cancellation |
| `make test-recipes` | Definitions, registry, CLI, engine, ownership and live-script behavior on fakes |
| `make bin/test_all && bin/test_all` | Unit tests for names, ports, creation and configuration |

`make clean` removes the CLI, registered test binaries, object files and
`cmd/ocdev/deps/pkgs/`. Rerun `make dev-setup` to restore missing packages.
Generated binaries and local Atlas dependencies stay out of version control.

## Change dependencies deliberately

[`ocdev.nimble`](../cmd/ocdev/ocdev.nimble) declares requirements.
[`atlas.lock`](../cmd/ocdev/atlas.lock) records exact Git revisions.
`make dev-setup` calls `atlas rep` in `cmd/ocdev` and generates search paths in
`nim.cfg` for packages in `deps/`. Global Nimble package lookup is disabled.
Rerun setup after switching compiler versions or pulling a changed lock.

For an intentional update, edit the requirements if needed, then run the
following steps with jq installed.

```sh
make deps-update
git diff -- cmd/ocdev/ocdev.nimble cmd/ocdev/atlas.lock
```

Review every package URL, relative path and commit. The update target keeps
only the dependency entries from `atlas pin` because the full pin can overwrite
the project manifest on replay. Verify the reviewed lock with `make dev-setup`
and `make check` in a clean checkout before publishing it. Keep `deps/` and
`nim.cfg` local. Replay has been tested with Atlas 0.14.7 on Nim 2.4.0 and
Atlas 0.16.3 on Nim 2.4.4.

## Find the code

| If you are changing… | Start with |
| --- | --- |
| Command routing or output modes | [ocdev.nim](../cmd/ocdev/src/ocdev.nim) calls [recipe_cli.nim](../cmd/ocdev/src/recipe_cli.nim) before dispatching ordinary commands through Cligen. Test both human and JSON forms. |
| Creation, lifecycle or archives | [commands.nim](../cmd/ocdev/src/commands.nim) selects the source and sequences Incus operations. [config.nim](../cmd/ocdev/src/config.nim) loads per-user defaults. |
| Ports or mounts | [ports.nim](../cmd/ocdev/src/ports.nim) owns allocation and locking. [devices.nim](../cmd/ocdev/src/devices.nim) defines the mounts and proxy devices. |
| Status and diagnostic data | [automation.nim](../cmd/ocdev/src/automation.nim) validates instance metadata and builds public projections. |
| Recipe files and execution | [recipes.nim](../cmd/ocdev/src/recipes.nim) validates definitions and manages registration. [recipe_engine.nim](../cmd/ocdev/src/recipe_engine.nim) handles identity, operations, setup, tasks and services. |
| Subprocess behavior | [recipe_exec.nim](../cmd/ocdev/src/recipe_exec.nim) bounds captured output. [exec_cli.nim](../cmd/ocdev/src/exec_cli.nim) and [exec_transport.nim](../cmd/ocdev/src/exec_transport.nim) handle direct execution and signals. |

### Add a test suite

Create `cmd/ocdev/tests/test_widget.nim`. Add one declaration beside the
existing suites in the [Makefile](../Makefile).

```makefile
$(eval $(call suite,widget))
```

For a test that needs both the CLI and a compiled fake, use this declaration
instead and place `fake_widget.nim` in `cmd/ocdev/tests/fixtures/`.

```makefile
$(eval $(call suite,widget,ocdev fake_widget,test-widget))
```

The test receives absolute executable paths in the specified order. The
optional last argument registers `make test-widget`. The same declaration
drives `make test`, `make check` and cleanup. Leave support modules such as
[`test_support.nim`](../cmd/ocdev/tests/test_support.nim) unregistered.

For lifecycle changes, check the fake's call log as well as final state.
A temporary stop, detached proxy or write to an unrelated instance still
counts as an interruption even if the final state looks identical.

## Build versions and releases

Both CLI targets embed `git describe --tags --always --dirty`. An exact tag
produces the tag name. Later commits include distance and a short hash.
Tracked edits add `-dirty`. Untracked files do not affect the version. An
untagged checkout uses a hash. Source archives, missing Git and direct Nim
builds default to `dev`.

Use `make OCDEV_VERSION=v0.0.0-local` for an explicit override. A command-line
value takes precedence over an exported environment value. Make invokes Nim
on every build so its cache can account for changed versions and compiler
flags. The manifest's package version is independent.

The [release workflow](../.github/workflows/release.yml) checks the tag against
the binary, strips it and runs `make --old-file=bin/ocdev size-check` to avoid
rebuilding the stripped artifact. The 2 MiB size target produces a warning.
The Linux amd64 release contains a tar archive and a SHA-256 checksum file.

## Optional live tests

> [!WARNING]
> Live tests create, modify and delete a disposable environment. Use the
> offline suite for normal development. Skip live testing if isolation or
> ownership cannot be established.

Use a disposable Incus server with its own storage, network and host ports.
A separate project alone cannot isolate host files or ports.

1. Prepare a dedicated client configuration. Select an exclusive project
   named `ocdev-test-…` with `features.profiles=true` and `user.ocdev-test=true`.
   Keep other clients out of it for the duration of the test.
2. Its only existing instance must be a disposable recipe source. Review the
   source, snapshot, mounts, profiles, hooks and task. Exclude personal data,
   shared volumes, production endpoints and host disks.
3. Set the exact remote and project, absolute private paths and a harmless
   declared task. The values below are placeholders for that isolated setup.

```sh
OCDEV_LIVE_TESTS=1 \
OCDEV_TEST_TARGET=lab:ocdev-test-smoke \
OCDEV_TEST_INCUS_CONF=/private/test-client \
OCDEV_TEST_RECIPE=/private/test-recipe.yaml \
OCDEV_TEST_TASK=test \
make test-live
```

Add `OCDEV_TEST_SERVICES=1` to check services. To exercise legacy lifecycle
and binding commands, use the same environment variables with
`bash cmd/ocdev/tests/integration.sh` in place of `make test-live`.

Both scripts use [the shared guard](../cmd/ocdev/tests/live_guard.sh), a
temporary home, inventory comparisons and a pinned clone UUID. The binding
test binds a random port before rebinding it to the same owner. Cleanup runs
normal recipe deletion and hooks. If ownership, inventory or cleanup is
uncertain, inspect the reported project and temporary home. Never delete a
resource based on a name or prefix alone.
