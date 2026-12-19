# Troubleshooting ocdev

[Start here](../README.md) · [Command guide](commands.md) · [Recipe recovery](recipes.md#recover-from-failed-setup)

## Check the target first

Start with these read-only commands. They leave instances, mounts and
bindings alone. Use the same host account, Incus remote and project that
you used to create the environment.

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

Even if `doctor` exits successfully, read the `ok` field. In a script,
you can use jq to test both the exit status and the result.

```sh
report=$(ocdev doctor --json) && printf '%s\n' "$report" | jq -e '.ok == true'
```

| Result | What it means |
| --- | --- |
| `incus.executable` fails | Make sure that the `incus` client is on this user's `PATH`. |
| `incus.connection` succeeds | `instance_count` includes other instances visible in the selected project. |
| `ports.allocations` fails | Compare `missing_instances` with `incus list` for the selected remote and project. A local port reservation can outlast an instance. |
| `ports.conflicts` fails | Look in `issues` for a repeated name (`duplicate_name`) or two reservations that share a port (`overlap`). Compare both names and the reported port with `ocdev ports --json`. |
| `devices.standard` reports `missing_proxy` or `invalid_proxy` | Compare the named proxy's `listen`, `connect` and `bind` settings with the reserved ports. SSH should forward to guest port 22. Service ports should forward to the same number in the guest. |
| `devices.standard` reports `invalid_mount` | Compare the device type and guest path with the [host file guide](commands.md#host-files). The SSH and Git configuration mounts must be read-only. Optional mounts may be absent. |
| `devices.standard` reports `metadata_unavailable` | Incus did not return usable device details. Inspect the instance and its profiles before assuming a device is missing. |
| `incus.metadata_and_ports` fails | Run `incus list` and `ocdev ports --json` separately. This helps distinguish an Incus error from an invalid local record. |
| `ports` shows `UNKNOWN` | The lookup failed or returned invalid data. Check `incus list` and retry. The displayed ports come from local reservations. |
| `ports` shows `DELETED` | The selected Incus project did not list this instance. Verify the remote, project and account before you change the reservation. |

For example, `incus config show ocdev-demo --expanded` shows the devices
for `demo`, including those from profiles. Keep that output private.
The doctor checks devices for environments with local reservations.
It does not check whether a service inside a guest is accepting connections.

Do not delete an instance or release a port based on this table alone.
If you use a different remote, project or host account, an existing
environment can appear to be missing.

## Host setup

### Incus is unavailable

Use the [Incus installation guide](https://linuxcontainers.org/incus/docs/main/installing/)
for your distribution. On a new host, an administrator must set up
storage, the network and the default profile. Use `sudo incus admin init`
only for the initial setup. Do not initialize an existing server again
to fix a connection error.

If ocdev reports `User not in incus-admin group`, run `groups` in the
shell where you run ocdev. The group grants administrative access.
An administrator can add a trusted account with
`sudo usermod -aG incus-admin "$USER"`. Log out and back in for the new
membership to take effect.

### A command rejects the environment name

Use the short environment name without the `ocdev-` prefix.
For example, use `ocdev shell --name=demo` or `ocdev ssh -n=demo`.
The `exec` command takes the name directly, as in `ocdev exec demo -- pwd`.

## Creation failed

| Symptom | What to do |
| --- | --- |
| Unexpected clone or invalid configuration | Review `~/.ocdev/config.json` and [how ocdev chooses a source](commands.md#choose-a-source). `--fresh` ignores a valid clone default. If the configuration is invalid, you still need to correct it. |
| Image alias unavailable | Run `incus image info images:ubuntu/26.04` or use the alias in your configuration. Set `base_image` to an available Ubuntu image. |
| Network or package installation failed | ocdev retries the package repositories while the network starts. Check guest DNS and repository access. On Ubuntu 26.04, enable `universe` for `docker.io` and `docker-compose-v2`. |
| Fast clone unavailable | Run `incus storage list`. Find the pool for the source's root disk. If it uses `dir`, choose a source on a copy-on-write pool. |
| A port reservation already exists | Compare the reservation with the instance and any creation in progress. A concurrent or failed operation can still hold the reservation. |
| A custom post-create script failed | ocdev keeps the environment and its ports. Use `ocdev shell --name=demo` to inspect the guest. If the script fails during execution, it stays at `/tmp/ocdev-post-create.sh` in the guest. |
| A recipe task failed | Run `ocdev runs list demo --json`. Follow the [setup recovery steps](recipes.md#recover-from-failed-setup). |

## SSH or Docker is unavailable

1. Run `ocdev inspect demo --json`. For a recipe environment, read
   `exists`, `identityMatches` and `containerRunning`. If the instance ID
   (UUID) differs from the saved ID, identify the replacement before
   you change anything.
2. If the instance is running, use `ocdev ssh --name=demo` to find the
   host port. For direct access, use `ocdev shell --name=demo`.
3. On a fresh guest, run `ocdev exec demo -- systemctl is-active ssh docker`
   to see which services are active. Make sure that the `dev` account
   accepts your SSH key.
4. For Docker, look for `security.nesting` in the output of
   `incus profile show ocdev`. To see the user's groups, run
   `ocdev exec demo -- id`. Before you change a shared profile, find out
   which guests use it. A change can affect all of them.

## A program works in the shell but fails under exec

`ocdev exec` skips shell startup files. If a tool depends on nvm or
a user-specific `PATH`, ocdev can fail to find it. In
`ocdev shell --name=demo`, use `command -v` to find the executable.
Then give [`exec`](commands.md#run-a-command-without-a-terminal) the
absolute path to that executable in the guest.

## Binding failed

For `3000:8080`, make sure that the app listens on guest port 3000.
Host port 8080 must be free. If the host has `ss`, run `ss -ltn` to
list the ports in use.

Run `ocdev bindings --json` to see dynamic bindings, even on stopped
instances. To see the separate SSH and service ports, run
`ocdev ports --json`.

After a failed `rebind`, read the message or the JSON `error.code`.
The command returns a failure even if it recovers the original proxy.

| Result | What to do |
| --- | --- |
| `ports.rebind_unchanged` | The original mapping is still in place. Check why Incus refused the move. |
| `ports.rebind_restored` | ocdev restored and verified the original settings. Check the target before you retry. |
| `ports.rebind_unresolved` | ocdev could not verify the final mapping. Inspect both instances and the host listener before making changes. |

Compare `ocdev inspect NAME --json` and `ocdev bind --name=NAME --list`
for the old and new names. Check custom and inherited proxies in Incus too.
If an instance ID changed or another device claims the port, leave that
device alone. Restore the original settings manually only after you confirm
the owner and the port is free. A plain `bind` recreates the port numbers
and can omit custom proxy settings.

If the host uses UFW, run `sudo ufw status numbered` to see the active
rules. Compare them with the listening ports and intended interfaces.
Include private interfaces such as `tailscale0`. While you plan rule changes,
keep an administrative connection open.

## After an export

ocdev keeps the original environment's devices attached. It uses a stopped
temporary copy and publishes the archive only after it cleans up that copy.
If export fails, check the following before you retry.

- Check free space in the Incus pool and in the output directory. Choose
  a new filename on a filesystem that supports hard links. ocdev leaves
  existing files and symlinks alone.
- If a standard device remains on the copy, check whether a profile
  supplies it. Avoid editing shared profiles to make an export work.
- If cleanup fails or ocdev loses track of the copy, inspect the reported
  instance, its UUID and the Incus operation history. A `tmp-ocdev-` name
  alone does not establish ownership. Never remove an instance you cannot
  positively identify.

The archive has the temporary copy's identity. Import it under a new name
and check `ocdev inspect restored --json` and `ocdev ssh --name=restored`
before using it.

## Where local state lives

| Path | Contents |
| --- | --- |
| `~/.ocdev/config.json` | Optional per-user creation defaults |
| `~/.ocdev/ports` and `~/.ocdev/.lock` | `name:port` assignments and their file lock |
| `~/.ocdev/recipes/` | Registered recipe revisions and ID pointers |
| `~/.ocdev/environments/` | Pinned recipe and project state, identity and operation locks |
| `~/.ocdev/runs/` and `~/.ocdev/runs/logs/` | Operation records and bounded task output |

Keep these files private. Avoid edits while an operation is running.

When you report a problem, include the ocdev version, command and exit
status. Remove private values from the command. Name the diagnostic that
failed or include the operation ID. Describe what you expected and
what happened. Before you share any logs, review them.
