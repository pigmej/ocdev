# Working with environments

[Start here](../README.md) · [Recipes](recipes.md) · [Troubleshooting](troubleshooting.md)

Run these commands on the host. For an Incus instance named `ocdev-demo`,
use the short name `demo`. A name can contain up to 50 characters.
Start with a letter and use only letters, digits and hyphens.

Put options after the command. With `create`, `shell` and `ssh`, use
`--name=demo` or `-n=demo`. With `exec`, put the name directly after the
command. To see the syntax for your version, run `ocdev --help`,
`ocdev create --help` or `ocdev recipe --help`.

[Find](#find-an-environment) · [Connect](#connect-to-an-environment) · [Create](#choose-a-source) · [Mounts](#host-files) · [Ports](#reach-an-app-from-the-host) · [Stop or delete](#stop-start-or-delete) · [Archives](#export-and-import) · [JSON](#json-for-automation)

## Find an environment

| Command | What it shows |
| --- | --- |
| `ocdev list` | The environments in the selected Incus project, their state and their local SSH ports. |
| `ocdev inspect demo --json` | You see the instance ID (UUID). For a recipe environment, you also see the setup status and whether the UUID matches the saved one. |
| `ocdev ports` | The SSH and service ports that ocdev reserved locally, even for instances that no longer exist. |
| `ocdev bindings` | The extra ports that you assigned with `bind` or `rebind`. |
| `ocdev doctor --json` | Check Incus access, reservations, standard proxies and known mounts without changing them. |

The `ports` table shows `DELETED` when a valid Incus listing omits an
environment that still has a local reservation. If the lookup fails, the
table keeps the reserved ports, shows `UNKNOWN` and exits with status 1.
Before you change anything, run the
[read-only commands](troubleshooting.md#check-the-target-first).

## Connect to an environment

Use `shell` to log in as `dev` through Incus. This interactive session
works independently of SSH. Use `ssh` to print the SSH command, the
range of service ports and an example SSH configuration.

```sh
ocdev ssh --name=demo
ocdev shell --name=demo
```

Fresh environments disable SSH password authentication. You need a key
that the `dev` account accepts. If ocdev mounted your [`~/.ssh` directory](#host-files),
the guest has read-only access to the host's `authorized_keys` file.

To connect from the Incus host, run the printed SSH command with the assigned port.
From another machine, replace `localhost` with the address of the Incus host.

### Run a command without a terminal

The guest must already be running. Use the full command name `exec` because
`ex` also matches `export`. ocdev runs the program as `dev` in `/home/dev`
by default. To choose another directory, give `--cwd` the absolute path
of an existing directory in the guest.

Put `--` before the guest program. ocdev passes each argument that follows
it literally. This applies to empty strings, `--help` and `--json` too.
ocdev does not load shell startup files. For variable expansion or a
pipeline in the guest, call a shell as in the last example.

```sh
ocdev exec demo -- uname -a
ocdev exec demo --cwd /home/dev -- pwd
printf 'hello\n' | ocdev exec demo -- cat
ocdev exec demo -- sh -c 'printf "%s\n" "$HOME"'
```

Standard input, standard output, errors and exit status pass through
directly. The command has no pseudo-terminal, automatic start, timeout
or ocdev log.

On `main`, multiple `exec` sessions can run at the same time. Before each
command, ocdev makes sure that the guest is running. For a recipe
environment, it also compares the instance UUID with the saved UUID.

Because `exec` holds no lock, the instance can change before the program
starts. Coordinate setup and teardown with anyone who runs long jobs.
Stopping or deleting the environment can interrupt those jobs.

Ctrl+C and SIGTERM interrupt the local client with exit status 130 and
143 respectively. The client has two seconds to exit before ocdev forces
it to stop. The guest process can still be running. Before you repeat a
command that writes data, make sure that the guest process stopped.

### Work on a repository

The default [host mounts](#host-files) leave your project checkout on the
host. To get a separate working copy in `demo`, choose an unused guest path.
This example clones ocdev itself and shows the state of the new working tree.

```sh
ocdev exec demo -- git clone https://github.com/pigmej/ocdev.git /home/dev/ocdev
ocdev exec demo --cwd /home/dev/ocdev -- git status
```

For your own project, substitute its URL and directory. Edits in the new
working copy do not change your checkout on the host. Before you delete
the environment, commit and back up the work you want to keep.

## Choose a source

Each example creates a new environment. Choose one command and an unused
destination name. For the clone examples, you need an existing environment
named `base`.

| Starting point | Command |
| --- | --- |
| User defaults | `ocdev create --name=demo` |
| Fresh image regardless of the default clone source | `ocdev create --name=demo --fresh` |
| Current contents of a running or stopped environment | `ocdev create --name=demo --from=base` |
| Existing snapshot named `ready` | `ocdev create --name=demo --from=base/ready` |
| Recipe or project | [Preview and create a recipe environment](recipes.md#preview-and-create) |

A fresh launch uses the `default` and `ocdev` Incus profiles. If the `ocdev`
profile is missing, ocdev creates it with nesting enabled for Docker.
The setup script installs SSH, Docker, Compose, Git, curl and sudo. It
creates the `dev` account with your host user ID (UID) and passwordless
sudo. A second script tries to install uv, nvm, Node.js LTS and OpenCode.
If this script reports a warning, the environment can still work with
some tools missing.

A clone keeps the source filesystem and its disk mounts. ocdev replaces
the local proxy devices with a new standard set. Cloning requires a
copy-on-write storage pool. To avoid a full copy, ocdev rejects the `dir`
storage driver.

During a live copy, the source keeps running. If an application writes
data during the copy, the clone can contain inconsistent data. For a copy
from a specific point in time, use an existing snapshot.

To see snapshot names, run `incus snapshot list ocdev-base`.
Before you take a snapshot, make sure that you have enough space and
the application data is consistent. If you own the source and want a
new snapshot, run `incus snapshot create ocdev-base ready`.

### User defaults

The file `~/.ocdev/config.json` accepts two optional strings. To change the
image for fresh environments, first run `incus image info images:ubuntu/24.04`.
If that alias is available, set `base_image` as shown below. Keep any other
values in your configuration.

```json
{
  "base_image": "images:ubuntu/24.04"
}
```

To clone an existing snapshot by default, add a second field such as
`"default_base_source": "base/ready"`. ocdev chooses a source in this order.

1. `--from` selects an explicit container or snapshot. The alternative
   `--from-snapshot` (also `--fromSnapshot`) requires a snapshot. Use one flag.
2. `--fresh` selects `base_image`. Combining it with a source flag is an error.
   `--fresh=false` leaves the normal selection rules in effect.
3. Otherwise a nonempty `default_base_source` selects a clone. An empty or
   omitted value selects the image. The built-in image is `images:ubuntu/26.04`
   (Ubuntu 26.04 LTS). This default leaves existing environments unchanged.

Make sure that the image exists on your remote and supports Ubuntu-style
setup. If ocdev cannot read the configuration or finds an invalid value,
creation stops. Recipes select their own snapshot.

### Post-create script

You can run a script as `dev` after ocdev sets up the guest and mounts the
host files. Use a readable script on the host. Start it with a line that
names the interpreter, such as `#!/bin/sh`.

For example, `ocdev create --name=demo --fresh --post-create=./setup.sh`
copies the script into the guest and runs it. You can also use
`--post-create` with a clone.

If the script fails, ocdev returns a nonzero exit status. It keeps the
environment and its ports so you can investigate. Before you run the
script again, inspect the guest with `ocdev shell --name=demo`.

## Host files

When you create a fresh environment or import one, ocdev mounts host
paths under `/home/dev`. It skips missing paths and paths of the wrong
type. Only `.gitconfig` is a file. The other paths are directories.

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

When a guest writes to a shared directory, the change can appear on the
host immediately. Even a read-only mount can expose private files. Before
you clone an environment, import an archive or run third-party tasks,
review the source and its devices. The default mounts do not include a
project checkout.

## Reach an app from the host

Run `ocdev ports` to see which ports ocdev reserved. One host port forwards
SSH traffic to guest port 22. The ten service ports start 100 above the SSH
port. Each forwards traffic to the same port number in the guest. For
example, SSH port 2210 gives you service ports 2310–2319.

ocdev looks for a free SSH port from 2200 in steps of ten. It skips
overlapping ranges, ports in use on the host and ports that Incus proxies
reserve. This includes proxies on stopped instances.

The proxies forward TCP to `127.0.0.1` in the guest. If your app listens on
a service port, use that port directly. Otherwise, you can bind a host port
to the port that the app uses in the guest.

> [!WARNING]
> Restrict inbound traffic to trusted interfaces and networks. All standard
> and dynamic proxies listen on `0.0.0.0`. Review the firewall rules for
> the ports in use on the host and for any custom bindings.

For a binding, give the guest port first and the host port second.
A single number uses the same port on both sides. In this example, the
web app listens on guest port 3000. First make sure that host port 8080
is [available](troubleshooting.md#binding-failed).

```sh
ocdev bindings
ocdev bind --name=demo --port=3000:8080
ocdev bind --name=demo --list
```

On the Incus host, open `http://localhost:8080` to reach the app.
To remove the mapping, give `unbind` only the host port, as in
`ocdev unbind --name=demo --port=8080`.

To move the binding, run `ocdev rebind --name=other --port=3000:8080`.
You can also change the guest port on the same environment. An exact match
leaves the proxy alone. A move can briefly interrupt connections while
ocdev removes the old proxy and adds the new one.

ocdev checks both instance IDs and the complete original proxy. If the
move fails, it tries to restore the original settings while the old owner
still matches and the host port is free. A failed move returns a nonzero
exit status even if recovery succeeds. Read the
[recovery result](troubleshooting.md#binding-failed) before you retry.

## Stop, start or delete

Before you stop an environment, look for active users and jobs.
`ocdev stop --name=demo` interrupts active work but keeps the files and
reserved ports. To resume work, run `ocdev start --name=demo`.

Before you delete an environment that you own, inspect it and preview
the deletion.

```sh
ocdev inspect demo --json
ocdev delete --name=demo --dry-run --json
```

Make sure that the name and instance ID match the environment you intend
to remove. Review any [recipe hooks](recipes.md#delete-an-environment).
Only then run `ocdev delete --name=demo`. This deletes the instance and
its local filesystem and releases the ports. Changes to files on host
mounts and to external services can survive deletion.

## Export and import

Choose an unused path and run
`ocdev export --name=demo --output=./demo.tar.gz`. The default path is
`./demo.tar.gz`. Allow space for both a temporary Incus copy and the
archive. On a pool without copy-on-write, the copy can be as large as
the source.

ocdev copies the instance without its snapshots and leaves the source's
devices attached. It removes the standard host mounts and proxies from the
stopped copy, verifies the result, then exports the copy. The archive has
the copy's identity and automatic startup disabled. Keep it private.
Custom devices and dynamic proxies can still contain host details.

A running guest can change files as Incus copies them. For databases and
other applications that need a consistent backup, use their backup tools
first. See [export recovery](troubleshooting.md#after-an-export) if the
copy, verification or cleanup fails.

To import a trusted archive, choose a new environment name. For example,
run `ocdev import --name=restored --file=./demo.tar.gz`. ocdev assigns
new ports and replaces the proxies from the archive. It removes known
mounts from the old host and attaches the available paths on this host.
Then it starts the guest.

The host keeps recipe records and run history outside the archive. After
import, run `ocdev inspect restored --json` and `ocdev ssh --name=restored`
to see the instance and its connection details.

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

If the command returns a nonzero exit status, read stderr. Stdout stays
empty. `list --json` writes plain error messages. Other JSON commands
return an `error` object with `code`, `message` and sometimes `operationId`.
A completed `doctor --json` report can still have `"ok": false`. See
[diagnostic commands](troubleshooting.md#check-the-target-first).
