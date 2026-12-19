# Working with environments

[Start here](../README.md) · [Recipes](recipes.md) · [Troubleshooting](troubleshooting.md)

[Find](#find-an-environment) · [Connect](#connect-to-an-environment) · [Create](#choose-a-source) · [Mounts](#host-files) · [Ports](#reach-an-app-from-the-host) · [Lifecycle](#stop-start-or-delete) · [Archives](#export-and-import) · [JSON](#json-for-automation)

Run these commands on the host. Use the short environment name `demo` for
Incus instance `ocdev-demo`. Choose a name of up to 50 characters that starts
with a letter and contains only letters, digits and hyphens.

Use `--name=demo` (or `-n=demo`) with commands such as `create`, `shell` and
`ssh`. The `exec` command takes a positional name. Place options after the
command. Use `ocdev --help`, `ocdev create --help` or `ocdev recipe --help` to
check the syntax supported by your installed version.

## Find an environment

| Command | What it tells you |
| --- | --- |
| `ocdev list` | Environments in the selected Incus project, their state and local SSH port |
| `ocdev inspect demo --json` | Instance identity and, for recipe environments, setup state and UUID match |
| `ocdev ports` | Locally allocated SSH and service ranges, including stale entries |
| `ocdev bindings` | Extra ports explicitly bound with `bind` or `rebind` |
| `ocdev doctor --json` | Whether Incus is reachable and which allocations refer to missing instances |

The local allocation file and the Incus inventory can disagree. A failed
lookup can display `DELETED` in the human `ports` table. Confirm with
[read-only checks](troubleshooting.md#check-the-target-first) before acting.

## Connect to an environment

Use `shell` for an interactive login as `dev`. Use `ssh` to **print** the SSH
command, service range and an SSH configuration snippet. Run the printed SSH
command separately, using the port assigned on your host.

```sh
ocdev ssh --name=demo
ocdev shell --name=demo
```

Fresh environments disable SSH password authentication. You need a key
authorized for `dev`. If ocdev mounted your [`~/.ssh` directory](#host-files),
the guest sees your host's `authorized_keys` file read-only. The direct
Incus shell works independently of SSH. Run the printed SSH command on the
Incus host. From another machine, replace `localhost` with its address.

### Run a command without a terminal

```sh
ocdev exec demo -- uname -a
ocdev exec demo --cwd /home/dev -- pwd
printf 'hello\n' | ocdev exec demo -- cat
ocdev exec demo -- sh -c 'printf "%s\n" "$HOME"'
```

The guest must be running. Execution defaults to `/home/dev` and runs as
`dev`. Use an existing absolute guest directory with `--cwd`. The required
`--` separates ocdev options from the guest program. Every argument after it
is passed literally, including empty strings, `--help` and `--json`. ocdev
doesn't load shell startup files. Invoke a shell explicitly for expansion
or pipelines inside the guest.

- Standard input, output, errors and exit status pass through directly. There
  is no pseudo-terminal, automatic start, execution timeout or ocdev log.
- On current `main`, concurrent `exec` sessions are allowed. Running state and
  the pinned recipe UUID are checked before execution. The check and execution
  are separate, and `exec` holds no lifecycle lock. Stop or delete can interrupt
  a command. Coordinate setup, teardown and long-running work yourself.
- Ctrl+C and SIGTERM interrupt the local client with exit status 130 and 143
  respectively. The client gets two seconds to exit before forced cleanup.
  **The guest process may still be running.** Check before repeating a command
  that writes data. Use the full word `exec` because `ex` also matches `export`.

### Work on a repository

The default [host mounts](#host-files) leave your project checkout on the
host. To get a separate working copy in `demo`, choose an unused guest path.
For example, clone ocdev itself and check the new working tree.

```sh
ocdev exec demo -- git clone https://github.com/pigmej/ocdev.git /home/dev/ocdev
ocdev exec demo --cwd /home/dev/ocdev -- git status
```

For your own project, substitute its URL and directory. Commit and back up
work you want to keep before deleting the environment. Uncommitted changes
in the guest are independent of any checkout on the host.

## Choose a source

Each row below creates a **new** environment. Choose one row and an unused
destination. The examples assume `base` already exists where a source is needed.

| Starting point | Command |
| --- | --- |
| User defaults | `ocdev create --name=demo` |
| Fresh image, ignoring the configured clone source | `ocdev create --name=demo --fresh` |
| Current contents of a running or stopped environment | `ocdev create --name=demo --from=base` |
| Existing snapshot named `ready` | `ocdev create --name=demo --from=base/ready` |
| Recipe or project | [Preview and create a recipe environment](recipes.md#preview-and-create) |

A fresh launch uses the `default` and `ocdev` Incus profiles. If the `ocdev`
profile is missing, ocdev creates it with nesting enabled for Docker.
Provisioning installs SSH, Docker, Compose, Git, curl and sudo, and
creates `dev` with the host user's UID and passwordless sudo. A second script
tries to install uv, nvm, Node.js LTS and OpenCode. A warning from this step
can leave a usable environment with some tools missing.

A clone keeps the source filesystem and inherited disk mounts. ocdev replaces
local proxy devices with a new standard set. The source stays up during a live
copy, so in-flight writes can produce an inconsistent copy. For a known point
in time, select an existing snapshot. Cloning requires a copy-on-write pool.
ocdev rejects the `dir` storage driver to avoid a full copy.

Use `incus snapshot list ocdev-base` to check snapshot names. If you own the
base and want to create a snapshot, `incus snapshot create ocdev-base ready`
writes a new snapshot on that instance. Check available space and application
consistency before taking one.

### User defaults

Both fields in `~/.ocdev/config.json` are optional strings. To change only
the image for fresh launches, check the alias first with
`incus image info images:ubuntu/26.04`. If available, set `base_image`
in your configuration. Preserve any other settings you use.

```json
{
  "base_image": "images:ubuntu/26.04"
}
```

To clone an existing snapshot by default, add a second field such as
`"default_base_source": "base/ready"`. ocdev chooses a source in this order.

1. `--from` selects an explicit container or snapshot. The alternative
   `--from-snapshot` (also `--fromSnapshot`) requires a snapshot. Use one flag.
2. `--fresh` selects `base_image`. Combining it with a source flag is an error.
   `--fresh=false` leaves the normal selection rules in effect.
3. Otherwise a nonempty `default_base_source` selects a clone. An empty or
   omitted value selects the image. The built-in image is `images:ubuntu/25.10`.

Check that the chosen image exists on your remote and supports Ubuntu-style
provisioning. Invalid or unreadable configuration stops creation. Recipes
select their own snapshot.

### Post-create script

`ocdev create --name=demo --fresh --post-create=./setup.sh` copies a readable
host script to the guest and runs it as `dev` after provisioning and mounting
host files. A clone can also use `--post-create`. Use an executable script
format with a shebang, for example `#!/bin/sh`.

A failed custom script returns a nonzero status and keeps the environment and
ports for debugging. Inspect the guest with `ocdev shell --name=demo` before
deciding whether to rerun anything.

## Host files

Fresh creation and import attach the following sources when they exist on the
host and have the expected type. Paths map into the guest's `/home/dev`.
Only `.gitconfig` is a file. The other sources are directories.

| Host | Guest | Access |
| --- | --- | --- |
| `~/.config` | `/home/dev/.config` | Read and write |
| `~/.opencode` | `/home/dev/.opencode` | Read and write |
| `~/.claude` | `/home/dev/.claude` | Read and write |
| `~/.codex` | `/home/dev/.codex` | Read and write |
| `~/.omp` | `/home/dev/.omp` | Read and write |
| `~/.ssh` | `/home/dev/.ssh` | Read only |
| `~/.gitconfig` | `/home/dev/.gitconfig` | Read only |
| `~/.local/share/opencode` | `/home/dev/.local/share/opencode` | Read and write |
| `~/.local/state/opencode` | `/home/dev/.local/state/opencode` | Read and write |

Files on writable mounts can change on the host immediately. Read-only files
can still contain private material. Review the source and its devices before
cloning, importing or running third-party tasks. The default mounts do not
include a project checkout.

## Reach an app from the host

Run `ocdev ports` to find the actual allocations. SSH uses one host port
forwarded to guest port 22. The ten service ports start at the SSH port plus
100 and forward to the same guest ports. For example, SSH port 2210 gives
service ports 2310–2319. The allocator starts at 2200 and steps by ten,
skipping overlaps, host listeners and Incus proxies, including stopped owners.

The proxies forward TCP to `127.0.0.1` in the guest. If the application
listens on a service port, use that port directly. For a guest web app
listening on port 3000, use a dynamic binding to reach it at
`http://localhost:8080` on the Incus host. Check that host port 8080 is
[available](troubleshooting.md#binding-failed) first.

> [!WARNING]
> All standard and dynamic proxies listen on `0.0.0.0`. Restrict inbound
> access on the host to trusted interfaces and networks. Check actual ports,
> including custom bindings, when reviewing firewall rules.

```sh
ocdev bindings
ocdev bind --name=demo --port=3000:8080
ocdev bind --name=demo --list
```

The order is **guest port, then host port**. A single number uses the same
port on both sides. To remove the mapping above, give `unbind` the host port
only, using `ocdev unbind --name=demo --port=8080`.

To intentionally move that binding to another environment, use
`ocdev rebind --name=other --port=3000:8080`. This removes the old binding
before adding the new one. An add failure can leave the port unbound.
[Check both endpoints](troubleshooting.md#binding-failed) before retrying.

## Stop, start or delete

`ocdev stop --name=demo` interrupts active work and keeps the environment's
files and allocated ports. Resume it with `ocdev start --name=demo`. Check
for active users and jobs first.

Preview deletion before removing an environment you own.

```sh
ocdev inspect demo --json
ocdev delete --name=demo --dry-run --json
```

Check the target name, identity and any [recipe hooks](recipes.md#delete-an-environment).
Only then use `ocdev delete --name=demo`. This removes the instance and its
local filesystem and releases the allocation. Files written through host
mounts and changes to external services can outlive the environment.

## Export and import

> [!WARNING]
> **Export can interrupt an existing environment.** It temporarily detaches
> the known host mounts and standard proxies from the source. Restoration can
> fail even if the archive succeeds. Avoid exporting an environment that needs
> uninterrupted access. See [export recovery](troubleshooting.md#after-an-export).

For an environment you can take out of service, record its devices and
bindings first. With a verified, unused output path, the export command is
`ocdev export --name=demo --output=./demo.tar.gz`. The default path is
`./demo.tar.gz`. The archive uses Incus `--instance-only` and omits snapshots.
Keep it private. Custom devices and dynamic proxies may remain in the archive.

Import a trusted archive under a **new** name with
`ocdev import --name=restored --file=./demo.tar.gz`. Import allocates new ports,
replaces inherited proxies, removes known old host mounts, attaches available
paths from this host and starts the guest. Host-side recipe records and run
history live outside the archive. Check `ocdev inspect restored --json` and
`ocdev ssh --name=restored` after import.

## JSON for automation

Use `--json` on noninteractive management commands. `shell` is interactive.
`exec` preserves the guest program's raw streams. A successful `list --json`
returns an array, with `[]` for an empty project. For example, one row looks
like this.

```json
[
  {
    "name": "demo",
    "instance": "ocdev-demo",
    "status": "Running",
    "uuid": "00000000-0000-4000-8000-000000000001",
    "ssh_port": 2210
  }
]
```

`uuid` and `ssh_port` can be `null`. The status comes from Incus. The port
comes from the local allocation file. Listing omits raw Incus configuration
and does not initialize local state.

On failure, check the nonzero exit status and read stderr. Stdout stays
empty. `list --json` writes plain error messages. Other JSON commands
return an `error` object with `code`, `message` and sometimes `operationId`.
A completed `doctor --json` report can still have `"ok": false`. See
[diagnostic checks](troubleshooting.md#check-the-target-first).
