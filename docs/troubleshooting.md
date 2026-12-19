# Troubleshooting ocdev

[Start here](../README.md) · [Command guide](commands.md) · [Recipe recovery](recipes.md#recover-from-failed-setup)

## Check the target first

Use the same host account, Incus remote and project that you used to create
the environment. These checks leave instances, mounts and bindings alone.

```sh
command -v ocdev
ocdev --version
incus remote get-default
incus project get-current
ocdev doctor --json
ocdev list --json
ocdev ports --json
ocdev bindings --json
```

Read the `ok` field even if `doctor` exits successfully. For a script with
jq, test both the command and its result.

```sh
report=$(ocdev doctor --json) && printf '%s\n' "$report" | jq -e '.ok == true'
```

| Check or symptom | What to verify |
| --- | --- |
| `incus.executable` fails | The `incus` client must be available on this user's `PATH`. |
| `incus.connection` succeeds | `instance_count` includes other instances visible in the selected project. |
| `ports.allocations` fails | Compare `missing_instances` with `incus list` and your selected target. A local allocation can outlive an instance. |
| `incus.metadata_and_ports` fails | Check `incus list` and `ocdev ports --json` separately to distinguish a backend problem from malformed local records. |
| Every row says `DELETED` | A failed Incus query can produce this human-readable result. Check the JSON commands before drawing conclusions. |

**Do not delete an instance or remove an allocation based on this table alone.**
A different remote, project or host account can look like missing state.

## Host setup

### Incus is unavailable

Use the [Incus installation guide](https://linuxcontainers.org/incus/docs/main/installing/)
for your distribution. On a new host, an administrator must initialize
storage, networking and the default profile. `sudo incus admin init` is a
first-time setup command. Avoid reinitializing an existing server to resolve
a connection error.

If ocdev reports `User not in incus-admin group`, check `groups` in the shell
running ocdev. The group grants administrative access. An administrator can
authorize a trusted account with `sudo usermod -aG incus-admin "$USER"`. Log
out and back in for the new membership to take effect.

### A command rejects the environment name

For ordinary human-readable commands, use `ocdev shell --name=demo` or
`ocdev ssh -n=demo`. Use the short environment name without the `ocdev-`
prefix. `exec` has its own syntax, as in `ocdev exec demo -- pwd`.

## Creation failed

| Symptom | Next check |
| --- | --- |
| Unexpected clone or invalid config | Review `~/.ocdev/config.json` and [source selection](commands.md#choose-a-source). `--fresh` ignores a valid clone default. Invalid config must still be corrected. |
| Image alias unavailable | Check `incus image info images:ubuntu/25.10` or the configured alias. Select an available Ubuntu image with `base_image`. |
| Network or package installation failed | Fresh provisioning runs `ping` against `archive.ubuntu.com` before installing packages. Check that the image includes `ping` and that the guest can resolve names, send ICMP requests and reach package repositories. |
| Fast clone unavailable | Check `incus storage list` and the source's root disk pool. A `dir` pool cannot be used for this clone path. Choose a prepared copy-on-write source. |
| A port reservation already exists | Compare the allocation with the instance and any in-progress creation. Another creator or a failed operation may still own the reservation. |
| A custom post-create script failed | The environment and its ports are retained. Inspect it using `ocdev shell --name=demo`. An execution failure leaves `/tmp/ocdev-post-create.sh` in the guest. |
| A recipe task failed | Inspect `ocdev runs list demo --json` and follow the [setup recovery steps](recipes.md#recover-from-failed-setup). |

## SSH or Docker is unavailable

1. Check `ocdev inspect demo --json`. For a recipe environment, check
   `exists`, `identityMatches` and `containerRunning`. If the recorded UUID
   differs, stop here and identify the replacement before changing anything.
2. If the instance is running, use `ocdev ssh --name=demo` to find the
   allocated host port. Use `ocdev shell --name=demo` for direct access.
3. On a freshly provisioned guest, inspect service status with
   `ocdev exec demo -- systemctl is-active ssh docker`. Check that the SSH
   key you intend to use is authorized for `dev`.
4. For Docker, inspect `incus profile show ocdev` for `security.nesting`
   and check `ocdev exec demo -- id` for group membership. A shared profile
   can affect multiple guests. Review its users before changing it.

## A program works in the shell but fails under exec

`ocdev exec` skips shell startup files. Tools installed through nvm or a
user-specific `PATH` may only be available in an interactive shell. Find
the executable with `command -v` inside `ocdev shell --name=demo`, then
use its absolute guest path with [`exec`](commands.md#run-a-command-without-a-terminal).

## Binding failed

For a mapping such as `3000:8080`, verify the guest application is listening
on port 3000 and the host port 8080 is available. If `ss` is installed,
`ss -ltn` shows listeners on the host. `ocdev bindings --json` also shows
dynamic proxies on stopped instances. `ocdev ports --json` shows the
separately allocated SSH and service ranges.

A failed `rebind` can remove the original mapping before the new one is
created. Inspect the old and new endpoints with `ocdev bind --name=demo --list`,
substituting each name. If the port is free and the original owner and
mapping are confirmed, restore only that mapping with
[`bind`](commands.md#reach-an-app-from-the-host). Avoid moving a binding
whose owner is unclear.

On hosts using UFW, `sudo ufw status numbered` shows the active rules. Check
the actual listening ports and intended interfaces, including any private
network interface such as `tailscale0`. Keep an existing administrative
connection accessible when planning rule changes.

## After an export

Export temporarily removes known mounts, SSH and service proxies. An archive
can be written successfully even if a device fails to return. For an export
you have scheduled, compare the following **before and after** on the host.

```sh
ocdev inspect demo --json
ocdev ssh --name=demo
ocdev bindings --json
incus config device show ocdev-demo
```

The Incus device list is the direct check. Local port assignments alone
cannot prove that a listener was restored. Compare the instance UUID, device
names, mount sources, permissions, proxy addresses and guest targets. Keep
the output private because it can contain host paths. If anything differs,
preserve the original configuration for recovery and avoid repeating export
or moving ports to try to repair it.

## Where local state lives

| Path | Contents |
| --- | --- |
| `~/.ocdev/config.json` | Optional per-user creation defaults |
| `~/.ocdev/ports` and `~/.ocdev/.lock` | `name:port` assignments and their file lock |
| `~/.ocdev/recipes/` | Registered recipe revisions and ID pointers |
| `~/.ocdev/environments/` | Pinned recipe and project state, identity and operation locks |
| `~/.ocdev/runs/` and `~/.ocdev/runs/logs/` | Operation records and bounded task output |

Keep these files private. Avoid editing them while an operation is running.
When reporting a problem, include the ocdev version, command with private
values removed, exit status, failed check or operation ID, and the difference
between expected and observed behavior. Review any logs before sharing them.
