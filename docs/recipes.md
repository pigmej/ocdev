# Recipes and projects

[Start here](../README.md) · [Command guide](commands.md) · [Troubleshooting](troubleshooting.md)

A **recipe** names an existing snapshot and defines tasks to run in a clone.
A **project** selects one recipe and supplies local files and input defaults.
Use a project when the same setup needs different configuration on different
hosts. Use a [plain clone](commands.md#choose-a-source) if you only need a
copy of an environment.

[Walkthrough](#try-a-small-project) · [Examples](#two-example-workflows) · [Schema](#definition-schema) · [Recovery](#recover-from-failed-setup) · [Services](#manage-services)

## Try a small project

This walkthrough delivers a text file and reads it in the guest. You can
write and validate the definitions without Incus. **Stop after validation**
if you don't have a trusted source snapshot.

### Write the two definitions

In an empty directory on the host, save this file as `recipe.yaml`. Change
`base/ready` to the short name of your source and snapshot before creating
an environment. In Incus the example source is `ocdev-base`. See
[how to find or take a snapshot](commands.md#choose-a-source).

```yaml
schemaVersion: 1
id: welcome
name: Welcome file
source:
  snapshot: base/ready
tasks:
  read-message:
    kind: command
    cwd: /home/dev
    command: cat
    args: [welcome.txt]
hooks:
  afterCreate: [read-message]
```

Save the next file as `project.yaml` in the same directory. The project
delivers `message.txt` **before** the `read-message` hook runs.

```yaml
schemaVersion: 1
id: welcome-local
recipePath: ./recipe.yaml
seedFiles:
  - id: message
    source: ./message.txt
    destination: /home/dev/welcome.txt
    mode: "0600"
    required: true
```

Create the host file and validate both definitions.

```sh
printf 'Hello from the host\n' > message.txt
ocdev recipe validate ./recipe.yaml --json
ocdev project validate ./project.yaml --json
```

The recipe result includes a digest. The project result should look like this.

```json
{"valid":true,"id":"welcome-local","recipe_id":"welcome","seed_file_count":1}
```

Validation checks the schema and resolves the project's recipe. It does
**not** check whether `message.txt` or the snapshot exists.

### Preview and create

The source needs a copy-on-write storage pool, the `dev` account, `runuser`,
GNU-compatible `timeout`, standard file utilities and a writable `/home/dev`.
Inspect the snapshot's mounts, credentials and startup programs first.
Choose an unused destination name.

```sh
ocdev create --name=welcome-demo --project=./project.yaml --dry-run --json
```

This preview contacts Incus. It checks the destination, snapshot, storage,
seed files and hook inputs. Inspect `sourceSnapshot` and `hooks`. Allocations
are provisional. The preview creates no instance, reserves no ports, writes no
environment or operation record and runs no tasks.

When ready, create the clone and inspect it.

```sh
ocdev create --name=welcome-demo --project=./project.yaml --json
ocdev inspect welcome-demo --json
ocdev task list welcome-demo --json
```

Look for `"setupStatus":"complete"` and `"identityMatches":true`. This example
needs `--project` to deliver the message. ocdev never discovers a project
automatically. For a self-contained recipe, replace `--project` with
`--recipe=FILE` or `--recipe=ID`. Recipe creation rejects `--fresh`, `--from`,
`--from-snapshot` and `--post-create` overrides.

### Run a task and read its output

Tasks run as `dev` in the guest and return a status and operation ID.
Their output is available separately.
The following example uses jq to select the exact run, even if other tasks
are running on the host.

```sh
result=$(ocdev task run welcome-demo read-message --json) &&
  run_id=$(printf '%s\n' "$result" | jq -er '.operationId') &&
  ocdev runs show "$run_id" --json &&
  ocdev runs logs "$run_id" --tail 20 --json
```

The `logs` field should contain `Hello from the host`. Use
`ocdev runs list welcome-demo --json` to find earlier operations. For raw
program output without run history, use
`ocdev exec welcome-demo -- cat /home/dev/welcome.txt`.

## Two example workflows

The repository includes two adaptable templates. Supply your own snapshot
and application checkout at `/home/dev/workspace/app`. Each template needs
Docker with Compose available to `dev` and a working `process-compose` binary.

| Project and recipe | Snapshot and application requirements | What setup does |
| --- | --- | --- |
| [Node + Redis project](../examples/projects/node-redis/project.yaml) · [recipe](../examples/recipes/node-redis.yaml) | `node-base/ready`, Node with `--env-file`, npm, `package.json`, lockfile, `server.js` and `npm test` | Runs `npm ci`, starts Redis, then starts `web` on port 3000. The app reads `PORT` and `REDIS_URL`. |
| [Python + PostgreSQL project](../examples/projects/python-postgres/project.yaml) · [recipe](../examples/recipes/python-postgres.yaml) | `python-base/ready`, Python with venv and pip, `requirements.txt` including uvicorn and pytest, ASGI `app:app` | Creates a virtual environment, installs requirements, starts PostgreSQL, then starts `web` on port 8000. The app reads `DATABASE_URL`. |

From the repository root you can validate both projects offline.

```sh
ocdev project validate examples/projects/node-redis/project.yaml --json
ocdev project validate examples/projects/python-postgres/project.yaml --json
```

Both projects deliver `.env.example` as `.env` with mode `0600`, plus the
Compose and process-compose files. The Python launcher sources `.env` as
shell code. Use trusted files. Replace the example database credentials
privately. Use the guest's Docker daemon and avoid shared host Docker sockets.

Redis and PostgreSQL listen on guest loopback. Setup runs no database
migrations or readiness checks. Allow time for the database to start, then
run the recipe's `test` task. Use [port bindings](commands.md#reach-an-app-from-the-host)
to reach the web process. The service commands manage `web`. The recipe's
database tasks manage Docker Compose. Cleanup runs Compose `down` before
deletion. Volumes on the guest filesystem disappear with the instance.

## Definition schema

Use one YAML (`.yaml` or `.yml`) or JSON (`.json`) document. Each definition
is limited to 1 MiB and 32 nested collections. Duplicate keys, unknown
fields, YAML anchors and aliases, custom tags and unsupported versions are
rejected. IDs are 1–128 characters, start with an ASCII letter or digit and
allow letters, digits, `_`, `-` and `.`. Environment names have
[separate rules](commands.md).

### Recipe fields

| Field | Meaning |
| --- | --- |
| `schemaVersion`, `id`, `name` | Required. Use integer `1`, an ID and a nonempty display name. |
| `source` | Required. Set `snapshot` to `container/snapshot`. Optional `provider` must be `ocdev`. |
| `tasks` | Required mapping from task IDs to definitions. An empty mapping is valid. |
| `hooks` | Optional ordered `afterCreate` and `beforeDelete` lists of declared task IDs. |
| `processCompose` | Optional service configuration. See [Manage services](#manage-services). |

Every task requires `kind` and an absolute guest `cwd`. A `command` task
requires `command` and accepts an `args` array of strings. A `taskfile` task
requires `taskfile` and `task` and uses the guest's `task` executable.
Guest paths cannot traverse `..`. Optional fields include `description`,
`plane` (only `env`), `inputs` and `timeoutMs` (1–86400000, default 300000).

### Project fields

| Field | Meaning |
| --- | --- |
| `schemaVersion`, `id`, `name` | Use integer `1` and an ID. The display name is optional. |
| `recipePath` or `recipeId` | Specify exactly one file path or locally registered ID. |
| `seedFiles` | Optional array. Each entry requires a unique `id`, host `source`, unique absolute guest `destination`, quoted four-digit octal `mode` and boolean `required`. |
| `inputDefaults` | Optional mapping of task IDs to declared, correctly typed, nonsecret input values by name. |

Relative `recipePath` and seed `source` paths resolve from the project file's
directory. `~/` expands on the host. A missing optional seed is skipped. Seed
files are limited to 16 MiB each. Definitions, task input files and seeds must
resolve to regular files. Symlinks to regular files work. Directories, devices
and FIFOs are rejected.

### Task inputs

Declare `inputs` on a task as a mapping. For example, this fragment declares
a required string and a boolean with a default.

```yaml
inputs:
  suite:
    type: string
    required: true
    choices: [unit, integration]
  verbose:
    type: boolean
    default: false
```

For a task named `test` with this declaration, save `{"suite":"unit"}` in
`inputs.json` and run `ocdev task run demo test --input-file=inputs.json --json`.
Task input files must be JSON objects up to 1 MiB. Values take precedence in
this order, highest first.

1. The explicit input file.
2. The project's `inputDefaults` for the task.
3. The recipe's input `default`.

The task receives the resolved values as **JSON on stdin** when there are
values. The program must read stdin. ocdev performs no argument substitution
or automatic environment-variable export.

Input names start with a letter and allow letters, digits and underscores.
Types are `string`, `stringList`, `number` and `boolean`. Inputs can declare
`required`, `secret`, `default` and `description`. Only strings and string
lists support `choices`. Secret inputs cannot have defaults or choices.
Both hook lists must resolve all required inputs during creation preflight.
Hooks cannot prompt or read a task input file. Run tasks requiring secret
inputs explicitly.

## Register and pin a recipe

```sh
ocdev recipe add ./recipe.yaml --json
ocdev recipe list --json
ocdev recipe show welcome --json
```

Registration writes an immutable revision and updates the ID pointer under
`~/.ocdev/recipes`. `recipe show` accepts a file or ID. Existing environments
keep their resolved recipe and digest when the ID is updated. The digest
covers the definition. Seed contents, network downloads and installed
dependencies can still change.

## Recover from failed setup

If setup fails after cloning, the environment is retained. Start with
`ocdev inspect welcome-demo --json` and `ocdev runs list welcome-demo --json`.
Use the failure's `error.operationId` with `runs show` and `runs logs` to find
the failed step. Failures before an operation starts can have no ID.

Check `exists`, `containerRunning` and `identityMatches` in the inspection
result. A different UUID means the instance under that name has changed.
ocdev checks the recorded UUID before modifying a recipe environment.
Keep the record intact and identify the replacement before proceeding.

For a running environment whose UUID matches, preview a rerun.

```sh
ocdev setup welcome-demo --dry-run --json
```

`ocdev setup welcome-demo --rerun --json` rereads the **saved host file paths**,
atomically replaces each delivered file, repeats every `afterCreate` task in
order and may start services again. Check that each action is safe to repeat.
Editing the original recipe or project does not update the pinned definition.

## Manage services

The optional `processCompose` section requires an absolute guest `cwd` and
a `file` path, absolute or relative to that directory. Optional fields are
`binary`, `projectName`, `autostart` and `services`. Validation checks the
definition only. Install the supervisor and provide its configuration in the
guest. Each environment uses a dedicated Unix socket.

For a project named `node-demo` with a configured `web` service, use these
commands to check the process and inspect its recent output.

```sh
ocdev services list node-demo --json
ocdev services logs node-demo web --tail 50 --json
```

With `autostart: true`, setup runs `up --detached` after the hooks. Otherwise,
`ocdev services start node-demo` starts the supervisor. Use
`ocdev services restart node-demo web` to restart one process. `start`, `stop`
and `restart` accept a service name. Whole-stack stop and restart operate on
the listed processes, filtered by `services` when declared. Logs require a
service name. A running process does not guarantee application readiness.
`ready` and `servicesReady` are reported as `unknown`.

## Delete an environment

Run `ocdev delete --name=welcome-demo --dry-run --json` and check
`ownedResources`, `hooks` and `metadataOnly`. When you intend to remove the
clone, `ocdev delete --name=welcome-demo --json` runs the `beforeDelete` hooks
first. Hooks need a running guest. A failed hook stops deletion.

A verified missing instance allows local metadata and allocation cleanup with
hooks recorded as skipped. An unavailable backend or a replacement UUID does
not authorize that cleanup. The source instance and snapshot remain separate.

## Output, state, and current limits

- Successful JSON operations emit a single document on stdout. Recorded
  mutations include `operationId`. Errors go to stderr with a nonzero exit.
  See [JSON for automation](commands.md#json-for-automation).
- `~/.ocdev/environments` stores pinned definitions and host references.
  `~/.ocdev/runs` stores operation metadata. Public inspection output omits
  command arguments, input defaults and file contents. Keep local records private.
- `runs logs` and `services logs` accept `--tail` from 1 to 1000 lines, default
  100. Task capture is capped at 64 KiB per task. The saved log keeps up to
  16 KiB per task in a rolling 256 KiB log under `~/.ocdev/runs/logs`. Check
  `truncated` when diagnosing incomplete output.
- Treat logs as sensitive. Filtering supplied secrets and credential-shaped
  lines is best effort. Review logs before sharing and use `umask 077` for
  private redirection.

## Snapshot trust and private configuration

Treat snapshots, hooks and tasks as trusted code. They can access mounted
files, credentials and external services. Keep real secret values and private
project definitions outside public repositories. Use private directories
(mode `0700`) and files (mode `0600`). Seed delivery transports file contents
without providing encryption, rotation or cleanup of external resources.

## Verification

Run [the offline checks](development.md#run-the-checks) to validate the
bundled projects and recipes. Validation does not clone a snapshot or run
application tasks.

### Optional live tests

The [live test instructions](development.md#optional-live-tests) require an
isolated test server and a disposable source. Keep these tests away from
existing development environments.
