# Manage ocdev ports from Raycast

Use [Raycast](https://www.raycast.com/) on your Mac to run
[ocdev binding commands](../docs/commands.md#reach-an-app-from-the-host)
over SSH. A binding opens a port on the **Incus host**. To reach it from
your Mac, use the host's address and a network allowed by its firewall.

## Set up the scripts

1. On the Incus host, install [ocdev](../README.md#installation) at
   `~/.local/bin/ocdev` for the account that manages your environments.
2. On your Mac, set `SSH_HOST` in [`_ocdev-config.sh`](_ocdev-config.sh) to
   the server alias from your `~/.ssh/config`. If the remote binary lives
   elsewhere, adjust `OCDEV_REMOTE_BIN`. Keep `$HOME` in single quotes so
   the remote shell expands it.
3. From the `raycast/` directory on your Mac, check that key-based SSH works
   without a password prompt and that the list shows the expected server's
   environments. Then populate the dropdowns.

   ```sh
   ./ocdev-list-containers.sh
   ./_update-containers.sh
   ```

4. In Raycast settings, open **Extensions**, select **+** and choose
   **Add Script Directory**. Select this `raycast/` directory.

## Choose a command

| Raycast command | Result |
| --- | --- |
| **List Containers** | Shows names, status and SSH ports on the server. |
| **List Bindings** | Shows which environment owns each dynamic host port. |
| **Bind Port** | `3000:8080` forwards host port 8080 to guest port 3000. `5173` uses the same port on both sides. |
| **Unbind Port** | Removes a binding by **host** port, such as `8080`. |
| **Rebind Port** | Moves a host port to the selected environment. Uses the same input format as **Bind Port**. |
| **Rebind 5173** and **Rebind 19432** | Move the specified port, using the same port inside the guest. |

Check **List Bindings** before rebinding. The previous owner loses the
mapping first. If the new binding fails, [check both environments](../docs/troubleshooting.md#binding-failed)
before trying again.

## Refresh the dropdowns

Container names are static in Raycast. Run `./_update-containers.sh` again
after creating or deleting environments or switching servers. It reads
`ocdev list` over SSH and rewrites dropdown metadata in the local scripts.
If the server returns no names, the script exits without updating them.
Keep your SSH alias and generated container names out of public commits.
