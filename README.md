# ocdev

ocdev runs development environments in Incus system containers.
The host is the Linux machine that runs Incus and ocdev. The guest is
the container where your project runs.

Each fresh environment gets its own Docker daemon, a `dev` account, SSH
access and ten forwarded service ports. For example, two projects in
separate guests can both listen on port 3000. You can reach each project
through a different port on the host.

Unless a step says otherwise, run the examples on the host.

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

This guide follows `main`, which can include changes since the latest
release. To see which release you use, run `ocdev --version`.
Run `ocdev --help` to see which commands it supports.

### Linux x86-64 binary

Start in an empty directory. Use the [GitHub CLI](https://cli.github.com/)
to download the latest archive and its checksum. If you already downloaded
both files from [GitHub Releases](https://github.com/pigmej/ocdev/releases/latest)
in a browser, start at `sha256sum`.

```sh
gh release download --repo pigmej/ocdev --pattern 'ocdev-*-linux-amd64.tar.gz*' &&
  sha256sum -c ocdev-*-linux-amd64.tar.gz.sha256 &&
  tar -xzf ocdev-*-linux-amd64.tar.gz ocdev &&
  ./ocdev --version
```

If the checksum fails or the binary prints no version number, stop here.
On success, the output shows `OK` and the version number.
If you already use ocdev, run `command -v ocdev` to find your current copy
before you replace it.

These commands install the binary and add its directory to `PATH` for
this shell.

```sh
mkdir -p "$HOME/.local/bin" &&
  install -m 0755 ./ocdev "$HOME/.local/bin/ocdev" &&
  export PATH="$HOME/.local/bin:$PATH"
```

### From source

Use [Nim](https://nim-lang.org/install.html) 2.4.0 or newer,
[Atlas](https://github.com/nim-lang/atlas), Git, GNU Make and a C toolchain.
If you already have a checkout, start at `make dev-setup` in the repository
root. This command restores the exact dependency versions that the project
specifies.

```sh
git clone https://github.com/pigmej/ocdev.git && cd ocdev
make dev-setup &&
  make &&
  export PATH="$PWD/bin:$PATH" &&
  ocdev --version
```

You can try the CLI without an Incus server. From the repository root,
run this command on a sample project. Look for `"valid": true` and
`"seed_file_count": 3` in the output.

```sh
ocdev project validate examples/projects/node-redis/project.yaml --json
```

## Check the host

Run ocdev as your regular user on a Linux host with
[Incus installed and initialized](https://linuxcontainers.org/incus/docs/main/installing/).
ocdev requires membership in the `incus-admin` group. Before you create or
change an environment, make sure that Incus points to the right remote
and project.

```sh
incus remote get-default
incus project get-current
ocdev list
ocdev doctor --json
```

An empty list is normal on a new host. Look for `"ok": true` in the doctor
report. If a command fails or the report shows `"ok": false`, see
[host setup and diagnostics](docs/troubleshooting.md).

## Create your first environment

If you already have an environment, skip to the
[connection commands](docs/commands.md#connect-to-an-environment).
Use its short name in place of `demo`.

For a new environment, choose an unused name. This example uses `demo`,
which Incus displays as `ocdev-demo`.

The `--fresh` flag uses the image in your configuration and ignores the
default clone source. The built-in image is Ubuntu 26.04 LTS. To check it, run
`incus image info images:ubuntu/26.04`. If the alias is unavailable,
[choose another Ubuntu image](docs/commands.md#user-defaults) before you
create the environment.

> [!IMPORTANT]
> Before you create an environment, review the [host files](docs/commands.md#host-files)
> that ocdev shares with the guest. The guest can write to most shared
> directories. If `~/.ssh` exists, the guest has read-only access to it.
> Review the host firewall too. Forwarded ports listen on all IPv4 interfaces.

```sh
ocdev create --name=demo --fresh
```

After ocdev creates the environment, run these commands on the host.
`ocdev ssh` prints connection details. Look for `dev` in the output of
`id -un`. The last command, `ocdev shell`, opens an interactive session
through Incus. Type `exit` to return to the host.

```sh
ocdev list
ocdev ssh --name=demo
ocdev exec demo -- id -un
ocdev shell --name=demo
```

To work on a project, [clone its repository inside the guest](docs/commands.md#work-on-a-repository).

## Next steps

- The [command guide](docs/commands.md) covers daily use, JSON output, archives and deletion.
- The [recipe walkthrough](docs/recipes.md) shows how to deliver a file and run a task from a snapshot.
- [Raycast commands](raycast/README.md) manage bindings on a remote ocdev host from macOS.
- The [development guide](docs/development.md) explains the code layout, `make check` and optional live tests.
