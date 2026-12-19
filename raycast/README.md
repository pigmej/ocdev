# Manage ocdev ports from Raycast

Use [Raycast](https://www.raycast.com/) on your Mac to run
[ocdev binding commands](../docs/commands.md#reach-an-app-from-the-host)
over SSH. A binding opens a port on the Incus host. From your Mac, use
the host's address and a network that its firewall allows.

## Set up the scripts

1. On the Incus host, install [ocdev](../README.md#installation) at
   `~/.local/bin/ocdev` for the account that manages your environments.
2. On your Mac, set `SSH_HOST` in [`_ocdev-config.sh`](_ocdev-config.sh)
   to the server alias from `~/.ssh/config`.
3. If you installed the remote binary elsewhere, adjust `OCDEV_REMOTE_BIN`.
   Keep `$HOME` in single quotes so the remote shell expands it.
4. In the `raycast/` directory on your Mac, run the first script below.
   Make sure that SSH accepts your key without a password prompt.
   If the list shows the environments on the intended server, run the
   second script to fill the dropdowns.

   ```sh
   ./ocdev-list-containers.sh
   ./_update-containers.sh
   ```

5. In Raycast settings, open Extensions. Select + and choose Add Script
   Directory. Select this `raycast/` directory.

## Choose a command

Before you move a port, use List Bindings to find its owner.
The previous owner loses the binding first. If the new binding fails,
[inspect both environments](../docs/troubleshooting.md#binding-failed)
before you try again.

| Raycast command | Result |
| --- | --- |
| List Containers | Raycast shows names, status and SSH ports on the server. |
| List Bindings | Raycast shows which environment owns each dynamic host port. |
| Bind Port | `3000:8080` forwards host port 8080 to guest port 3000. `5173` uses the same port on both sides. |
| Unbind Port | Enter the host port, such as `8080`, to remove its binding. |
| Rebind Port | Raycast moves a host port to the selected environment. Use the same format as Bind Port. |
| Rebind 5173 and Rebind 19432 | Raycast moves that port to the selected environment. The guest uses the same port number. |

## Refresh the dropdowns

Raycast stores a fixed list of container names. After you create or
delete an environment or switch servers, run `./_update-containers.sh`
again. It reads `ocdev list` over SSH and updates the dropdowns in the
local scripts. If the server returns no names, the script leaves the
dropdowns unchanged.

Keep your SSH alias and generated container names out of public commits.
