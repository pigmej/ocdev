# ocdev

Run a development environment in an Incus system container. Each fresh
environment gets its own Docker daemon, a `dev` account, SSH access and ten
forwarded service ports. You can run two projects that both listen on port
3000 and give each one a different port on the host.

The **host** is the Linux machine running Incus and ocdev. The **guest** is
the container where your project runs. Run the examples on the host unless
a step says otherwise.

| I want to… | Start here |
| --- | --- |
| Install ocdev | [Download a Linux binary or build from source](#installation) |
| Use an existing environment | [Connect or run a command](docs/commands.md#connect-to-an-environment) |
| Create a new one | [First environment](#create-your-first-environment) |
| Choose an image or clone a snapshot | [Creation options and defaults](docs/commands.md#choose-a-source) |
| Reach an app from the host | [Ports and bindings](docs/commands.md#reach-an-app-from-the-host) |
| Repeat a setup across projects | [Recipes and projects](docs/recipes.md) |
| Investigate a failure | [Troubleshooting](docs/troubleshooting.md) |
| Build, test or contribute | [Development guide](docs/development.md) |

## Installation

This guide follows `main`. Check `ocdev --version` and `ocdev --help` if
you use a release. The latest release may predate a change described here.

### Linux x86-64 binary

In an empty directory, use the [GitHub CLI](https://cli.github.com/) to
download the latest archive and its checksum. If you downloaded both files
from [GitHub Releases](https://github.com/pigmej/ocdev/releases/latest)
in a browser, start at `sha256sum`.

```sh
gh release download --repo pigmej/ocdev --pattern 'ocdev-*-linux-amd64.tar.gz*' &&
  sha256sum -c ocdev-*-linux-amd64.tar.gz.sha256 &&
  tar -xzf ocdev-*-linux-amd64.tar.gz ocdev &&
  ./ocdev --version
```

Continue once the checksum reports `OK` and the binary prints its version.
For a first installation, put it on `PATH` for this shell. If you already
have ocdev, check `command -v ocdev` before replacing your installation.

```sh
mkdir -p "$HOME/.local/bin" &&
  install -m 0755 ./ocdev "$HOME/.local/bin/ocdev" &&
  export PATH="$HOME/.local/bin:$PATH"
```

### From source

Use [Nim](https://nim-lang.org/install.html) 2.4.0 or newer,
[Atlas](https://github.com/nim-lang/atlas), Git, GNU Make and a C toolchain.
If you already have a checkout, start at `make dev-setup` in the repository
root. This restores the pinned dependencies.

```sh
git clone https://github.com/pigmej/ocdev.git && cd ocdev
make dev-setup &&
  make &&
  export PATH="$PWD/bin:$PATH" &&
  ocdev --version
```

To try the CLI **without an Incus server**, validate a bundled project from
the repository root. Expect `"valid": true` and `"seed_file_count": 3`.

```sh
ocdev project validate examples/projects/node-redis/project.yaml --json
```

## Check the host

Run ocdev as your regular user on a Linux host with
[Incus installed and initialized](https://linuxcontainers.org/incus/docs/main/installing/).
The CLI checks membership in `incus-admin`. Confirm the selected remote and
project before creating or changing an environment.

```sh
incus remote get-default
incus project get-current
ocdev list
ocdev doctor --json
```

An empty list is normal on a new host. Look for `"ok": true` in the doctor
report. If a check fails, see [host setup and diagnostics](docs/troubleshooting.md).

## Create your first environment

Choose an unused name. The examples use `demo`, which appears in Incus as
`ocdev-demo`. If you already have an environment, skip creation and substitute
its short name in the [connection commands](docs/commands.md#connect-to-an-environment).

`--fresh` uses the configured image even if you normally clone a base. Check
the built-in image with `incus image info images:ubuntu/25.10`. If that
alias is unavailable, [configure an available Ubuntu image](docs/commands.md#user-defaults)
before creating the environment.

> [!IMPORTANT]
> Fresh environments share selected [host files](docs/commands.md#host-files)
> with the guest, including read-only access to `~/.ssh` when present. Most
> shared directories are writable. Forwarded ports listen on all IPv4
> interfaces. Review the mounts and host firewall before creating an environment.

```sh
ocdev create --name=demo --fresh
```

Once creation succeeds, run these commands on the host. `id -un` should print
`dev`. The last command opens an interactive shell. Type `exit` to return.

```sh
ocdev list
ocdev ssh --name=demo
ocdev exec demo -- id -un
ocdev shell --name=demo
```

`ocdev ssh` prints connection details. `ocdev shell` opens a session directly
through Incus. To start working on a project,
[clone its repository inside the guest](docs/commands.md#work-on-a-repository).

## Next steps

- [Command guide](docs/commands.md) covers daily use, JSON output, archives and deletion.
- [Recipe walkthrough](docs/recipes.md) shows how to deliver a file and run a task from a snapshot.
- [Raycast commands](raycast/README.md) manage bindings on a remote ocdev host from macOS.
- [Development guide](docs/development.md) explains the code layout, `make check` and optional live tests.
