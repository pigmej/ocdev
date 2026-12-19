# Recipes and projects

[Start here](../README.md) · [Command guide](commands.md) · [Troubleshooting](troubleshooting.md)

A recipe names a snapshot and defines tasks for the clone.
The snapshot must already exist. A project selects one recipe and supplies
local files and default values for task inputs.

If the same setup needs different configuration on different hosts, use
a project. If you only need a copy of an environment, use a
[plain clone](commands.md#choose-a-source).

[Walkthrough](#try-a-small-project) · [Examples](#two-example-workflows) · [Schema](#definition-schema) · [Recovery](#recover-from-failed-setup) · [Services](#manage-services)

## Try a small project

This project copies a text file into the guest. A task in the guest
reads the file. You can write both definitions and run the validation
commands without Incus. If you have no trusted snapshot, stop after
validation.

### Write the two definitions

In an empty directory on the host, save this file as `recipe.yaml`.
The recipe uses the `ready` snapshot of the Incus instance `ocdev-base`.
Before you create an environment, replace `base/ready` with the short
name of your source and its snapshot name. See
[how to find or take a snapshot](commands.md#choose-a-source).

The `afterCreate` hook tells ocdev to run the `read-message` task during
setup.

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

In the same directory, save the next file as `project.yaml`. It tells
ocdev to copy `message.txt` into the guest as `welcome.txt`. ocdev copies
the file before it runs the `read-message` hook.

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

Create the text file on the host. Then run both validation commands.
They test the structure of the definitions and find the recipe that the
project names. They do not look for `message.txt` or the snapshot.

```sh
printf 'Hello from the host\n' > message.txt
ocdev recipe validate ./recipe.yaml --json
ocdev project validate ./project.yaml --json
```

The recipe result includes a digest that identifies the definition.
Compare the project result with this example.

```json
{"valid":true,"id":"welcome-local","recipe_id":"welcome","seed_file_count":1}
```

### Preview and create

The preview contacts Incus. The source must use a copy-on-write storage
pool. The guest needs a `dev` account that can write to `/home/dev`.
It also needs `runuser`, GNU-compatible `timeout` and standard file
utilities.

Before you use the snapshot, inspect its mounts, credentials and startup
programs. Choose an unused name for the clone.

The preview examines the destination, snapshot, storage, files to copy and
hook inputs. It creates no instance and reserves no ports. It writes no
environment or operation record and runs no tasks.

```sh
ocdev create --name=welcome-demo --project=./project.yaml --dry-run --json
```

In the preview, make sure that `sourceSnapshot` and `hooks` match what
you expect. Port assignments are provisional.

This example needs `--project` to copy the message. ocdev never discovers
a project automatically. For a self-contained recipe, replace `--project`
with `--recipe=FILE` or `--recipe=ID`. Recipe creation rejects `--fresh`,
`--from`, `--from-snapshot` and `--post-create`.

When you are ready, create the clone. Then inspect it and list its tasks.

```sh
ocdev create --name=welcome-demo --project=./project.yaml --json
ocdev inspect welcome-demo --json
ocdev task list welcome-demo --json
```

Look for `"setupStatus":"complete"` in the creation result and
`"identityMatches":true` in the inspection result.

### Run a task and read its output

Tasks run as `dev` in the guest. The task command returns a status and an
operation ID. To read the output, use that ID to find the log.

This example uses jq to get the ID from the result. Even if other tasks
run on the host, the ID selects this run.

```sh
result=$(ocdev task run welcome-demo read-message --json) &&
  run_id=$(printf '%s\n' "$result" | jq -er '.operationId') &&
  ocdev runs show "$run_id" --json &&
  ocdev runs logs "$run_id" --tail 20 --json
```

Look for `Hello from the host` in the `logs` field. To find earlier
operations, run `ocdev runs list welcome-demo --json`. For raw program
output without a record in the run history, use
`ocdev exec welcome-demo -- cat /home/dev/welcome.txt`.

## Two example workflows

The repository includes two templates. Supply your own snapshot with the
application checkout at `/home/dev/workspace/app`. Both templates require
a working `process-compose` binary. The `dev` account needs access to
Docker with Compose.

| Project and recipe | Snapshot and application requirements | What setup does |
| --- | --- | --- |
| [Node + Redis project](../examples/projects/node-redis/project.yaml) · [recipe](../examples/recipes/node-redis.yaml) | `node-base/ready`, Node with `--env-file`, npm, `package.json`, lockfile, `server.js` and `npm test` | Runs `npm ci`, starts Redis, then starts `web` on port 3000. The app reads `PORT` and `REDIS_URL`. |
| [Python + PostgreSQL project](../examples/projects/python-postgres/project.yaml) · [recipe](../examples/recipes/python-postgres.yaml) | `python-base/ready`, Python with venv and pip, `requirements.txt` including uvicorn and pytest, ASGI `app:app` | Creates a virtual environment, installs requirements, starts PostgreSQL, then starts `web` on port 8000. The app reads `DATABASE_URL`. |

From the repository root, you can run both validation commands offline.

```sh
ocdev project validate examples/projects/node-redis/project.yaml --json
ocdev project validate examples/projects/python-postgres/project.yaml --json
```

Both projects copy `.env.example` to `.env` with mode `0600`. They also
copy the Compose and process-compose files. Use files you trust because
the Python launcher runs `.env` as shell code. Replace the sample database
credentials in your private configuration. Use the Docker daemon in the
guest. Avoid shared Docker sockets on the host.

Redis and PostgreSQL listen only on the loopback interface in the guest.
Setup runs no database migrations and does not wait for the database to
be ready. After the database starts, run the `test` task. To reach the
web process from the host, use [port bindings](commands.md#reach-an-app-from-the-host).

The service commands manage `web`. The database tasks in the recipe
manage Docker Compose. Before deletion, cleanup runs Compose `down`.
Deleting the instance removes the volumes on its local filesystem.

## Definition schema

Save each definition as one YAML (`.yaml` or `.yml`) or JSON (`.json`)
document. The limits are 1 MiB per definition and 32 nested collections.
ocdev rejects duplicate keys, unknown fields, YAML anchors and aliases,
custom tags and unsupported versions.

IDs must have 1–128 characters and start with an ASCII letter or digit.
You can use letters, digits, `_`, `-` and `.`. Environment names have
[separate rules](commands.md).

### Recipe fields

| Field | Meaning |
| --- | --- |
| `schemaVersion`, `id`, `name` | You must supply the integer `1`, an ID and a nonempty display name. |
| `source` | You must set `snapshot` to `container/snapshot`. If you specify `provider`, use `ocdev`. |
| `tasks` | Map task IDs to their definitions. The mapping is required but can be empty. |
| `hooks` | You can list declared task IDs under `afterCreate` and `beforeDelete`. The tasks run in the order you list them. |
| `processCompose` | To configure optional services, see [Manage services](#manage-services). |

Every task needs a `kind` and a working directory (`cwd`). Use an absolute
path in the guest. Guest paths cannot contain `..` as a directory name.

A `command` task requires `command` and accepts an `args` array of strings.
A `taskfile` task requires `taskfile` and `task`. It uses the `task`
executable in the guest.

Optional fields include `description`, `plane` (only `env`), `inputs` and
`timeoutMs`. The allowed range is 1–86400000 milliseconds. The default
is 300000.

### Project fields

| Field | Meaning |
| --- | --- |
| `schemaVersion`, `id`, `name` | Use integer `1` and an ID. The display name is optional. |
| `recipePath` or `recipeId` | Specify exactly one file path or locally registered ID. |
| `seedFiles` | This optional array lists the files to copy from the host into the guest. |
| `inputDefaults` | This optional mapping gives default values by task ID and input name. Use only declared, nonsecret inputs of the correct type. |

Each file in `seedFiles` needs a unique `id` and a host `source`.
Give each file a unique, absolute `destination` in the guest. Write
`mode` as a quoted four-digit octal value and `required` as a boolean.

For relative `recipePath` and `source` paths, ocdev starts in the
directory that contains the project file. It expands `~/` on the host.
If an optional seed file is missing, ocdev skips it. Each seed file can
contain up to 16 MiB.

Definitions, task input files and seed files must resolve to regular files.
You can use symlinks to regular files. ocdev rejects directories, devices
and FIFOs.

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

Task input files must contain a JSON object and can be up to 1 MiB.
For a task named `test` with the inputs above, save `{"suite":"unit"}`
in `inputs.json`. Then run
`ocdev task run demo test --input-file=inputs.json --json`.

For each input, ocdev uses the first value it finds.

1. It looks in the input file.
2. If that file supplies no value, ocdev looks in the project's
   `inputDefaults` for the task.
3. If neither source supplies a value, ocdev looks for a `default` in the recipe.

If there are values, the task receives them as JSON on standard input
(stdin). The program must read stdin. ocdev does not substitute the
values into arguments or export them as environment variables.

Start each input name with a letter. Use only letters, digits and `_`.
The input types are `string`, `stringList`, `number` and `boolean`.
You can declare `required`, `secret`, `default` and `description`. Only
strings and lists of strings support `choices`. Secret inputs cannot
have defaults or choices.

Before it creates a clone, ocdev must find values for every required
input in both hook lists. Hooks cannot prompt for values or read a task
input file. Run tasks that require secret inputs explicitly.

## Register and pin a recipe

Registration saves a fixed copy of the recipe under `~/.ocdev/recipes`.
The recipe ID points to the revision you registered most recently.
To see a summary, give `recipe show` a file or an ID.

```sh
ocdev recipe add ./recipe.yaml --json
ocdev recipe list --json
ocdev recipe show welcome --json
```

Updating the ID leaves the recipe and digest of existing environments
unchanged. The digest identifies the recipe definition. Seed files,
network downloads and installed dependencies can still change.

## Recover from failed setup

If setup fails after cloning, ocdev keeps the environment. Start with
`ocdev inspect welcome-demo --json` and `ocdev runs list welcome-demo --json`.
If the error includes `error.operationId`, use it with `runs show` and
`runs logs` to find the failed step. Failures before an operation starts
can leave you without an ID.

Read `exists`, `containerRunning` and `identityMatches` in the inspection
result. Before it changes a recipe environment, ocdev compares the
instance ID (UUID) with the one it saved. If the UUIDs differ, another
instance now uses that name. Keep the saved record intact. Identify the
replacement before you proceed.

If the guest is running and the UUIDs match, preview a rerun.

```sh
ocdev setup welcome-demo --dry-run --json
```

Before you repeat setup, make sure that each action is safe to repeat.
Editing the original recipe or project does not change the saved definition.

To repeat setup, run `ocdev setup welcome-demo --rerun --json`. ocdev
reads the files at the saved host paths and replaces each guest file
atomically. It repeats every `afterCreate` task in order and can start
services again.

## Manage services

To manage services with process-compose, install the supervisor and its
configuration in the guest. Each environment uses its own Unix socket.

The optional `processCompose` section requires an absolute working
directory (`cwd`) in the guest. Specify a `file` path relative to that
directory or an absolute path. You can also set `binary`, `projectName`,
`autostart` and `services`. Validation covers only the definition.

This example uses a project named `node-demo` with a `web` service.
With `autostart: true`, setup runs `up --detached` after the hooks.
Otherwise, run `ocdev services start node-demo` to start the supervisor.

Use these commands to see the process status and recent output.

```sh
ocdev services list node-demo --json
ocdev services logs node-demo web --tail 50 --json
```

A running process does not guarantee that the application is ready.
ocdev reports `ready` and `servicesReady` as `unknown`.

To restart one process, run `ocdev services restart node-demo web`.
The `start`, `stop` and `restart` commands accept a service name. Logs
require a name. Without a name, stop and restart apply to the processes
in the list. If the recipe declares `services`, those operations apply
only to the declared processes in that list.

## Delete an environment

Preview the deletion with
`ocdev delete --name=welcome-demo --dry-run --json`.
Review `ownedResources`, `hooks` and `metadataOnly`. If the recipe declares
`beforeDelete` hooks, the guest must be running.

To remove the clone, run `ocdev delete --name=welcome-demo --json`. ocdev
runs the hooks first. If a hook fails, deletion stops. The source instance
and snapshot remain separate from the clone.

If Incus reports that the instance no longer exists, ocdev can remove
its local records and release its ports. It records the hooks as skipped.
If ocdev cannot reach Incus or finds a different UUID, it refuses this
cleanup.

## Output, state, and current limits

On success, JSON commands write one document to stdout. Commands that
record changes include `operationId`. On failure, commands write the error
to stderr and return a nonzero exit status. See
[JSON for automation](commands.md#json-for-automation).

Keep the local records private. The directory `~/.ocdev/environments`
holds the saved definitions and references to host files. The directory
`~/.ocdev/runs` holds operation records. Public inspection output omits
command arguments, input defaults and file contents.

For `runs logs` and `services logs`, `--tail` accepts 1 to 1000 lines.
The default is 100. ocdev captures up to 64 KiB per task. It saves up to
16 KiB per task in a rolling 256 KiB log under `~/.ocdev/runs/logs`.
If the output looks incomplete, read the `truncated` field.

Treat logs as sensitive. ocdev tries to filter out supplied secrets and
lines that look like credentials. Because the filter can miss secrets, review
each log before you share it. For private output, set `umask 077` before
you redirect the log to a file.

## Snapshot trust and private configuration

Use only snapshots, hooks and tasks that you trust. They can access
mounted files, credentials and external services. Keep real secrets
and private project definitions out of public repositories. Use mode
`0700` for private directories and `0600` for private files.

ocdev copies seed files into the guest. It does not encrypt them, rotate
credentials or clean up external resources.

## Verification

Run [the offline tests](development.md#run-the-checks) on the bundled
projects and recipes. Validation does not clone a snapshot or run
application tasks.

### Optional live tests

Keep live tests away from existing development environments. Use an
isolated test server with a disposable source. Follow the
[live test instructions](development.md#optional-live-tests).
