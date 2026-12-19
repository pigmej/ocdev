# Developing ocdev

[Start here](../README.md) · [Command guide](commands.md) · [Recipes](recipes.md)

## Build from a checkout

You need Nim 2.4.0 or newer. The Linux continuous integration (CI) and
release builds use Nim 2.4.x. Install Atlas, Git, GNU Make and a C
toolchain. The test suite also needs Bash, jq and utilities such as
`strip`. Run these commands from the repository root.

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

CI runs the same command after setup. It runs the offline tests and
builds the release and debug versions of the CLI. It compares each
binary's version with the expected version and tests all the example
recipes and projects.

The tests use private home directories and compiled programs that stand
in for Incus. After you install the dependencies, the tests need no
network access, Incus daemon or snapshot.

| Target | Coverage |
| --- | --- |
| `make test` | All offline suites without the extra CLI version and public example checks |
| `make test-version` | Minimal checkouts, Git and archive versions, overrides and post-strip behavior |
| `make test-list-json` | The public list schema, error behavior and table compatibility |
| `make test-create-config` | Image and clone selection, invalid configuration and flag precedence |
| `make test-exec` | Raw I/O, argument handling, concurrent sessions and cancellation |
| `make test-recipes` | Definitions, registry, CLI, engine, ownership and live test scripts with a fake Incus server |
| `make bin/test_all && bin/test_all` | Unit tests for names, ports, creation and configuration |

`make clean` removes the CLI, registered test binaries, object files and
`cmd/ocdev/deps/pkgs/`. Rerun `make dev-setup` to restore missing packages.
Generated binaries and local Atlas dependencies stay out of version control.

## Change dependencies deliberately

[`ocdev.nimble`](../cmd/ocdev/ocdev.nimble) lists the requirements.
[`atlas.lock`](../cmd/ocdev/atlas.lock) records the exact Git revisions
of the packages. To restore them, `make dev-setup` calls `atlas rep` in
`cmd/ocdev`. Atlas writes the search paths for packages in `deps/` to
`nim.cfg`. This configuration disables the global Nimble package search.

After you switch compilers or pull a change to the lock file, run setup
again. Tests of this process used Atlas 0.14.7 on Nim 2.4.0 and Atlas
0.16.3 on Nim 2.4.4.

To update dependencies, first install jq. If the requirements need to
change, edit them before you run the update.

```sh
make deps-update
git diff -- cmd/ocdev/ocdev.nimble cmd/ocdev/atlas.lock
```

Review every package URL, relative path and commit in the diff.
The update keeps only the dependency entries from `atlas pin`.
Restoring the full output can overwrite the project manifest.

Before you publish the lock file, run `make dev-setup` and `make check`
in a clean checkout. Keep `deps/` and `nim.cfg` local.

## Find the code

| What you want to change | Where to start |
| --- | --- |
| Commands or output formats | [`ocdev.nim`](../cmd/ocdev/src/ocdev.nim) calls [`recipe_cli.nim`](../cmd/ocdev/src/recipe_cli.nim) before it passes ordinary commands to Cligen. Test both human-readable and JSON output. |
| Creation, start, stop, deletion or archives | [`commands.nim`](../cmd/ocdev/src/commands.nim) selects the source and runs the Incus operations in order. [`config.nim`](../cmd/ocdev/src/config.nim) loads the defaults for each user. |
| Ports or mounts | [`ports.nim`](../cmd/ocdev/src/ports.nim) reserves ports and manages locks. [`devices.nim`](../cmd/ocdev/src/devices.nim) defines the mounts and proxy devices. |
| Status and diagnostics | [`automation.nim`](../cmd/ocdev/src/automation.nim) reads instance metadata, tests its format and selects the fields that the CLI displays. |
| Recipes | [`recipes.nim`](../cmd/ocdev/src/recipes.nim) handles validation and registration. [`recipe_engine.nim`](../cmd/ocdev/src/recipe_engine.nim) manages instance identity, operation records, setup, tasks and services. |
| Subprocesses | [`recipe_exec.nim`](../cmd/ocdev/src/recipe_exec.nim) limits how much output ocdev saves. [`exec_cli.nim`](../cmd/ocdev/src/exec_cli.nim) and [`exec_transport.nim`](../cmd/ocdev/src/exec_transport.nim) run commands directly and handle signals. |

### Add a test suite

Create `cmd/ocdev/tests/test_widget.nim`. Add one declaration beside the
existing suites in the [Makefile](../Makefile).

```makefile
$(eval $(call suite,widget))
```

If the test needs both the CLI and a compiled fake, put `fake_widget.nim`
in `cmd/ocdev/tests/fixtures/`. Use this declaration instead.

```makefile
$(eval $(call suite,widget,ocdev fake_widget,test-widget))
```

The test receives absolute executable paths in the specified order. The
optional last argument registers `make test-widget`. The same declaration
drives `make test`, `make check` and cleanup. Leave support modules such as
[`test_support.nim`](../cmd/ocdev/tests/test_support.nim) unregistered.

If you change how ocdev manages instances, inspect the calls to the fake
as well as the final state. A temporary stop, a detached proxy and a write to an
unrelated instance each count as an interruption. The final state
alone can hide these actions.

## Build versions and releases

Both CLI builds embed the result of `git describe --tags --always --dirty`.
At a tag, the version is the tag name. Later commits add the number of
commits since the tag and a short hash. Without a tag, Git supplies a hash.
Changes to tracked files add `-dirty`. Untracked files do not affect the
version.

Builds from source archives, builds without Git and direct Nim builds
default to `dev`. To override the version, use `make OCDEV_VERSION=v0.0.0-local`.
A value on the command line takes precedence over an exported environment
variable. The package version in the manifest is independent.

Make runs Nim on every build so that its cache accounts for changes to
the version or compiler flags. The [release workflow](../.github/workflows/release.yml)
compares the tag with the version in the binary. It strips the binary and
runs `make --old-file=bin/ocdev size-check` to avoid a rebuild. If the
binary exceeds 2 MiB, the size test prints a warning. The Linux amd64
release contains a tar archive and a SHA-256 checksum file.

## Optional live tests

> [!WARNING]
> Use the offline suite for normal development. If you cannot establish
> isolation and ownership, skip live tests. They create, change and delete
> a disposable environment.

Use a disposable Incus server with its own storage, network and host ports.
A separate project alone cannot isolate host files or ports.

### Fresh Ubuntu installation

Run this test as a regular user in `incus-admin` on the disposable server.
It probes SSH through `127.0.0.1`. Install `jq`, GNU `timeout` and OpenBSD
`nc`. Keep other clients out and leave every project on the server empty.
The client needs permission to list instances across all projects.

Use a private Incus client configuration. Set its default remote and current
project to the pair you supply below. Give the project a name starting with
`ocdev-test-` and set `user.ocdev-test=true` and `features.profiles=true`.
Prepare the project's `default` profile with a root disk and a network
interface. The `ocdev` profile needs `security.nesting=true`,
`security.syscalls.intercept.mknod=true` and
`security.syscalls.intercept.setxattr=true` for Docker. Review both profiles
for isolation. Exclude host mounts, shared volumes and raw LXC settings.
Allow the image download and outbound access for guest setup.

```sh
OCDEV_LIVE_TESTS=1 \
OCDEV_TEST_TARGET=lab:ocdev-test-fresh \
OCDEV_TEST_INCUS_CONF=/private/test-client \
make test-live-fresh
```

The test uses a temporary home and the built-in image. It checks Ubuntu
26.04, the SSH greeting on the assigned port, and `docker info` and
`docker compose version` as `dev`. Each service gets a minute to become
ready. The test records the UUID of the only new instance and checks it
against `ocdev inspect` before guest commands and cleanup. After success
or a failed check it deletes the verified guest and compares the final
inventory with the empty starting inventory. If the target or UUID changes,
cleanup stops. Review the reported instance and temporary home manually.
Neither `make check` nor CI runs this live test.

### Recipe and lifecycle tests

1. Prepare a dedicated Incus client configuration.
2. Select a project named `ocdev-test-…` with `features.profiles=true`
   and `user.ocdev-test=true`. Keep other clients out of this project
   throughout the test.
3. Make sure that the only instance in the project is a disposable
   source for the recipe.
4. Review the source, snapshot, mounts, profiles, hooks and task. Exclude
   personal data, shared volumes, production endpoints and host disks.
5. Replace the example values below with the exact remote and project.
   Use absolute paths to the private client configuration and recipe.
   Choose a harmless task from the recipe.

```sh
OCDEV_LIVE_TESTS=1 \
OCDEV_TEST_TARGET=lab:ocdev-test-smoke \
OCDEV_TEST_INCUS_CONF=/private/test-client \
OCDEV_TEST_RECIPE=/private/test-recipe.yaml \
OCDEV_TEST_TASK=test \
make test-live
```

To test services too, add `OCDEV_TEST_SERVICES=1`. For the older
commands that manage instances and bindings, run
`bash cmd/ocdev/tests/integration.sh` in place of `make test-live`.
Use the same environment variables.

Both scripts use [the same safeguards](../cmd/ocdev/tests/live_guard.sh)
and a temporary home directory. They compare the list of instances before
and after the test. They save the clone's UUID to identify it. The binding
test binds a random port and then binds it again to the same owner.
Cleanup uses the normal recipe deletion process and runs its hooks.

If ownership, the list of instances or cleanup is uncertain, inspect the
reported project and temporary home directory. Never delete a resource
based on its name or prefix alone.
