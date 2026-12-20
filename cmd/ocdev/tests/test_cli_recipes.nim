## Black-box CLI tests; only the compiled fixture is on PATH.
import std/[os, json, strutils, unittest, posix, sequtils]
import std/net as net
import test_support

disableParamFiltering()
doAssert paramCount() == 2, "Usage: test_cli_recipes <ocdev binary> <fake Incus binary>"
let binary = absolutePath(paramStr(1))
let fakeBinary = absolutePath(paramStr(2))

type Fixture = ref object
  sandbox: Sandbox
  state, recipe: string
  definition: JsonNode

proc persist(f: Fixture) = writeJson(f.recipe, f.definition)

proc newFixture(): Fixture =
  let s = newSandbox("ocdev-cli-", fakeBinary)
  result = Fixture(sandbox: s, state: s.home / "backend.json", recipe: s.home / "recipe.json")
  s.env["PATH"] = s.home
  s.env["FAKE_ROOT"] = s.home
  copyFile(fakeBinary, s.home / "groups")
  setFilePermissions(s.home / "groups", {fpUserRead, fpUserWrite, fpUserExec})
  writeJson(result.state, %*{"ocdev-base": {"name": "ocdev-base", "status": "Running",
    "config": {"volatile.uuid": "base-uuid"}, "expanded_devices": {
      "ssh-proxy": {"type": "proxy", "listen": "tcp:0.0.0.0:2200", "connect": "tcp:127.0.0.1:22"}}}})
  result.definition = %*{"schemaVersion": 1, "id": "demo", "name": "Demo",
    "source": {"snapshot": "base/ready"},
    "tasks": {"test": {"kind": "command", "cwd": "/home/dev", "command": "check", "args": []}},
    "hooks": {"afterCreate": ["test"], "beforeDelete": ["test"]}}
  result.persist()

proc cli(f: Fixture; args: seq[string]; ok = true; jsonMode = true): JsonNode =
  let r = f.sandbox.run(binary, args & (if jsonMode: @["--json"] else: @[]))
  checkpoint("CLI " & $args & ": " & r.error)
  check (r.code == 0) == ok
  if not ok:
    check r.output == ""
    check "private-sentinel" notin r.error
    return if jsonMode: parseJson(r.error) else: %r.error
  check r.error == ""
  return if jsonMode: parseJson(r.output) else: %r.output

proc create(f: Fixture; name = "demo"): JsonNode =
  f.cli(@["create", name, "--recipe", f.recipe])

proc waitForPath(path: string): bool =
  for attempt in 0 ..< 1000:
    if pathExists(path): return true
    sleep(5)

proc calls(f: Fixture): seq[JsonNode] =
  if fileExists(f.sandbox.home / "calls"):
    for line in readFile(f.sandbox.home / "calls").splitLines():
      if line.len > 0: result.add(parseJson(line))

# Expected devices are independent of the production table and port helpers.
const MountCases = [
  ("host-config", ".config"), ("host-opencode", ".opencode"), ("host-claude", ".claude"),
  ("host-codex", ".codex"), ("host-omp", ".omp"), ("host-ssh", ".ssh"),
  ("host-gitconfig", ".gitconfig"), ("host-oc-share", ".local/share/opencode"),
  ("host-oc-state", ".local/state/opencode")]

proc populateHome(home: string) =
  for (_, path) in MountCases:
    if path == ".gitconfig": writeFile(home / path, "")
    else: createDir(home / path)

proc expectedDisk(home, path: string): JsonNode =
  result = %*{"type": "disk", "source": home / path, "path": "/home/dev/" & path, "shift": "true"}
  if path in [".ssh", ".gitconfig"]: result["readonly"] = %"true"

proc expectedProxies(ssh: int): JsonNode =
  result = newJObject()
  for i in -1 .. 9:
    let name = if i < 0: "ssh-proxy" else: "svc-proxy-" & $i
    let port = if i < 0: ssh else: ssh + 100 + i
    let target = if i < 0: 22 else: port
    result[name] = %*{"type": "proxy", "listen": "tcp:0.0.0.0:" & $port,
      "connect": "tcp:127.0.0.1:" & $target, "bind": "host"}

# The real availability check must not depend on a developer's port 8080.
let moveHost = block:
  let sock = net.newSocket()
  defer: sock.close()
  sock.bindAddr(net.Port(0), "127.0.0.1")
  $sock.getLocalAddr()[1]
let moveKey = "dyn-" & moveHost

proc bindingFixture(f: Fixture): JsonNode =
  let home = f.sandbox.home
  createDir(home / ".ocdev/environments")
  writeFile(home / ".ocdev/ports", "base:2200\ndemo:2210\n")
  result = readJson(f.state)
  result["ocdev-base"]["expanded_devices"] = expectedProxies(2200)
  result["ocdev-demo"] = %*{"name": "ocdev-demo", "status": "Stopped",
    "config": {"volatile.uuid": "demo-uuid"}, "expanded_devices": expectedProxies(2210)}
  let original = result["ocdev-demo"]["expanded_devices"]
  original[moveKey] = %*{"type": "proxy", "listen": "tcp:0.0.0.0:" & moveHost,
    "connect": "tcp:127.0.0.1:3000", "bind": "host", "security.uid": "1010", "proxy_protocol": "true"}
  original["host-ssh"] = expectedDisk("/private-sentinel", ".ssh")
  original["dyn-8030"] = %*{"type": "proxy", "listen": "tcp:0.0.0.0:8030", "connect": "tcp:127.0.0.1:3001"}
  result["other"] = %*{"name": "other", "status": "Stopped", "expanded_devices": {}}
  writeJson(f.state, result)

proc moveChanges(f: Fixture, offset: int): seq[string] =
  for call in f.calls()[offset .. ^1]:
    let a = call.to(seq[string])
    if a[0] == "list": continue
    require a[0 .. 1] == @["config", "device"]
    check a[2] in ["remove", "add"]
    check a[3] in ["ocdev-demo", "ocdev-base"]
    check a[4] == moveKey
    result.add(a[2] & " " & a[3])
  check readFile(f.sandbox.home / ".ocdev/ports") == "base:2200\ndemo:2210\n"

proc deviceChanges(calls: seq[JsonNode], instance: string): seq[string] =
  for call in calls:
    if call[0].getStr == "config" and call[1].getStr == "device" and call[2].getStr in ["add", "remove"]:
      check call[3].getStr == instance
      result.add(call[2].getStr & " " & call[4].getStr)
    elif call[0].getStr == "export": result.add("export")
    elif call == %*["exec", instance, "--", "bash", "/tmp/provision.sh"]: result.add("provision")

proc checkExportTrace(calls: seq[JsonNode], source: string): string =
  # Final state cannot reveal a temporary interruption of the source.
  for call in calls:
    let a = call.to(seq[string])
    case a[0]
    of "info", "list", "query": discard
    of "copy":
      check result == ""
      check a[1] == source and a[2].startsWith("tmp-ocdev-") and a[2] != source
      check "--instance-only" in a
      result = a[2]
    of "config":
      if a[1] == "unset": check a == @["config", "unset", result, "user.ocdev.export"]
      else: check a[1 .. 3] == @["device", "remove", result]
    of "export": check a[1] == result and a[3] == "--instance-only"
    of "delete": check a == @["delete", result]
    else: fail()

const PortsHeader = "NAME                 SSH      SERVICES        STATUS\n"

proc statusCommand(f: Fixture, args: seq[string], listings = 1, errorCode = "",
                   unavailable = false): string =
  let path = f.sandbox.home / ".ocdev/ports"
  let exists = fileExists(path)
  let contents = if exists: readFile(path) else: ""
  let before = f.calls().len
  let r = f.sandbox.run(binary, args)
  checkpoint("status command " & $args & ": " & r.error)
  check "private-sentinel" notin r.output & r.error
  let calls = f.calls()[before .. ^1]
  check calls.len == listings
  for call in calls: check call == %*["list", "--format=json"]
  check fileExists(path) == exists
  if exists: check readFile(path) == contents
  if unavailable:
    check r.code == 1
    check r.error.strip == "[ERROR] Could not read instance status from Incus. Showing local reservations only."
  elif errorCode.len > 0:
    check r.code != 0
    check r.output == ""
    check parseJson(r.error)["error"]["code"].getStr == errorCode
  else:
    check r.code == 0
    check r.error == ""
  r.output

proc checkFailedDoctor(f: Fixture) =
  for args in [@["doctor"], @["doctor", "--json"]]:
    let report = parseJson(f.statusCommand(args))
    check not report["ok"].getBool
    check report["checks"].elems[^1] == %*{"id": "incus.metadata_and_ports", "ok": false}

proc liveScript(f: Fixture; script: string; scenario = "success"): RunResult =
  # Bash gets only the utilities it needs and the compiled fake. Never inherit
  # a real Incus command or the caller's client configuration.
  let s = f.sandbox
  for tool in ["jq", "mktemp", "rm", "timeout", "sleep"]:
    let dest = s.home / tool
    if not fileExists(dest): createSymlink(findExe(tool), dest)
  let conf = s.home / "incus-test"
  createDir(conf)
  writeFile(conf / "config.yml", "")
  s.env["TMPDIR"] = s.home
  s.env["OCDEV_LIVE_TESTS"] = "1"
  s.env["OCDEV_TEST_TARGET"] = "fixture:ocdev-test-cli"
  s.env["OCDEV_TEST_INCUS_CONF"] = conf
  s.env["OCDEV_TEST_BINARY"] = binary
  s.env["OCDEV_TEST_RECIPE"] = f.recipe
  s.env["OCDEV_TEST_TASK"] = "test"
  s.env["FAKE_LIVE"] = scenario
  if script == "fresh_smoke.sh":
    s.env.del("OCDEV_TEST_RECIPE")
    copyFile(fakeBinary, s.home / "nc")
    setFilePermissions(s.home / "nc", {fpUserRead, fpUserWrite, fpUserExec})
  if scenario == "disabled": s.env.del("OCDEV_LIVE_TESTS")
  if scenario == "no-config": s.env.del("OCDEV_TEST_INCUS_CONF")
  if scenario == "missing": s.env.del("OCDEV_TEST_TARGET")
  f.definition["hooks"] = newJObject()
  if scenario == "task-failed": f.definition["tasks"]["test"]["command"] = %"FAIL"
  f.persist()
  result = s.run(findExe("bash"), @["cmd/ocdev/tests/" & script])
  checkpoint result.error

suite "Compiled CLI recipes":
  setup:
    let f = newFixture()
    let s = f.sandbox
  teardown:
    s.close()

  test "existing running and stopped environments survive reads, creation and cleanup":
    let dir = s.home / ".ocdev"
    createDir(dir / "environments")
    let record = dir / "environments/existing.json"
    let digest = f.cli(@["recipe", "validate", f.recipe])["digest"]
    writeJson(record, %*{"name": "existing", "uuid": "existing-uuid", "recipe": f.definition,
      "digest": digest, "project": nil, "setupStatus": "complete"})
    let original = readFile(record)
    let allocations = "base:2200\nexisting:2210\n"
    writeFile(dir / "ports", allocations)
    let protected = readJson(f.state)
    protected["ocdev-base"]["expanded_devices"] = expectedProxies(2200)
    protected["ocdev-base"]["expanded_devices"]["host-config"] = %*{"type": "disk", "path": "/home/dev/.config"}
    protected["ocdev-base"]["snapshots"] = %*["ready"]
    protected["ocdev-existing"] = %*{"name": "ocdev-existing", "status": "Stopped",
      "config": {"volatile.uuid": "existing-uuid"}, "snapshots": ["saved"],
      "expanded_devices": expectedProxies(2210)}
    let existing = protected["ocdev-existing"]["expanded_devices"]
    existing["dyn-8080"] = %*{"type": "proxy", "listen": "tcp:0.0.0.0:8080", "connect": "tcp:127.0.0.1:3000"}
    existing["host-ssh"] = expectedDisk("/old/home", ".ssh")
    writeJson(f.state, protected)
    check f.cli(@["list"]).len == 2
    check f.cli(@["inspect", "existing"])["identityMatches"].getBool
    check f.cli(@["inspect", "base"])["uuid"].getStr == "base-uuid"
    check f.cli(@["ports"])[1]["status"].getStr == "Stopped"
    check f.cli(@["ssh", "base"])["ssh_port"].getInt == 2200
    check f.cli(@["doctor"])["ok"].getBool
    discard f.create()
    discard f.cli(@["delete", "demo"])
    s.env["FAIL_START"] = "1"
    discard f.cli(@["create", "retry", "--from", "base/ready"], ok = false)
    check readJson(f.state) == protected
    check readFile(record) == original
    check readFile(dir / "ports") == allocations
    for call in f.calls():
      let action = call[0].getStr
      case action
      of "list", "info", "query", "snapshot": discard
      of "copy": check call[2].getStr in ["ocdev-demo", "ocdev-retry"]
      of "config": check call[3].getStr in ["ocdev-demo", "ocdev-retry"]
      of "start", "stop", "exec": check call[1].getStr in ["ocdev-demo", "ocdev-retry"]
      of "delete": check call[call.len - 1].getStr in ["ocdev-demo", "ocdev-retry"]
      else: fail()

  test "both live scripts refuse unverified projects before any write":
    for script in ["recipe_smoke.sh", "integration.sh"]:
      for scenario in ["missing", "unmarked", "host-disk"]:
        check f.liveScript(script, scenario).code != 0
    for call in f.calls(): check call[0].getStr in ["remote", "project", "query", "list"]

  test "both live scripts create and remove only a verified disposable clone":
    let before = readJson(f.state)
    for script in ["recipe_smoke.sh", "integration.sh"]:
      let offset = f.calls().len
      check f.liveScript(script).code == 0
      var created = ""
      var deletes = 0
      for call in f.calls()[offset .. ^1]:
        if call[0].getStr == "copy": created = call[2].getStr
        if call[0].getStr == "delete":
          check call == %*["delete", created]
          inc deletes
      check created.startsWith("ocdev-smoke-")
      check deletes == 1
      check readJson(f.state) == before

  test "live smoke keeps replacements and never deletes after failed creation":
    for scenario in ["collision", "replacement"]:
      let clean = readJson(f.state)
      let offset = f.calls().len
      check f.liveScript("recipe_smoke.sh", scenario).code != 0
      let data = readJson(f.state)
      check data.len == 2
      for key, item in data:
        if key != "ocdev-base": check item["config"]["volatile.uuid"].getStr == "another-owner"
      for call in f.calls()[offset .. ^1]:
        check call[0].getStr notin ["stop", "delete"]
      writeJson(f.state, clean)

  test "live task failure cleans only the confirmed clone and a busy port never moves":
    let before = readJson(f.state)
    check f.liveScript("integration.sh", "occupied").code != 0
    check readJson(f.state) == before
    check f.liveScript("recipe_smoke.sh", "task-failed").code != 0
    check readJson(f.state) == before
    var deletes = 0
    for call in f.calls():
      if call[0].getStr == "delete": inc deletes
      if call[0].getStr == "config": check call[3].getStr != "ocdev-base"
    check deletes == 2

  test "live cleanup reports failure without forcing deletion":
    let result = f.liveScript("recipe_smoke.sh", "delete-failed")
    check result.code != 0
    check "Cleanup refused or failed" in result.error
    check readJson(f.state).len == 2
    for call in f.calls():
      if call[0].getStr == "delete": check call.len == 2

  test "fresh test refuses missing isolation and shared disks before launch":
    let before = readJson(f.state)
    check f.liveScript("fresh_smoke.sh").code != 0
    check readJson(f.state) == before
    writeJson(f.state, newJObject())
    for scenario in ["disabled", "missing", "no-config", "unmarked", "host-disk", "missing-profile"]:
      check f.liveScript("fresh_smoke.sh", scenario).code != 0
    for call in f.calls(): check call[0].getStr in ["remote", "project", "query", "list"]

  test "fresh test checks Ubuntu, assigned SSH and Docker as dev and removes one guest":
    writeJson(f.state, newJObject())
    check f.liveScript("fresh_smoke.sh").code == 0
    check readJson(f.state).len == 0
    var instance, sshPort: string
    var commands: seq[string]
    var deletes = 0
    for call in f.calls():
      let a = call.to(seq[string])
      case a[0]
      of "launch":
        check a[1] == "images:ubuntu/26.04"
        check instance == ""
        instance = a[2]
      of "config":
        check a[3] == instance
        if a[4] == "ssh-proxy": sshPort = a[6].split(':')[^1]
        check a[5] != "disk"
      of "exec":
        check a[1] == instance
        if "runuser" in a:
          check a[6 .. 9] == @["runuser", "-u", "dev", "--"]
          commands.add(a[10 .. ^1].join(" "))
      of "delete":
        inc deletes
        check a == @["delete", instance]
      of "copy", "snapshot", "start": fail()
      else: discard
    check deletes == 1
    check instance.startsWith("ocdev-smoke-")
    check sshPort.len > 0
    check readJson(s.home / "ssh-probe") == %*["-d", "-w", "3", "127.0.0.1", sshPort]
    require commands.len == 3
    check "/etc/os-release" in commands[0] and "26.04" in commands[0]
    check commands[1 .. 2] == @["docker info", "docker compose version"]

  test "fresh test never removes unverified guests, collisions or replacements":
    for scenario in ["collision", "launch-failed", "target-changed", "missing-uuid",
                     "inspect-mismatch", "before-cleanup"]:
      writeJson(f.state, newJObject())
      let offset = f.calls().len
      let r = f.liveScript("fresh_smoke.sh", scenario)
      check r.code != 0
      for call in f.calls()[offset .. ^1]:
        check call[0].getStr notin ["stop", "delete"]
        if scenario != "before-cleanup": check "runuser" notin call.to(seq[string])
      if scenario in ["collision", "before-cleanup"]:
        check "another-owner" in readFile(f.state)
        check "Unexpected final inventory" in r.error

  test "fresh test cleans up on guest failure and reports a failed deletion":
    writeJson(f.state, newJObject())
    let wrong = f.liveScript("fresh_smoke.sh", "wrong-os")
    check wrong.code != 0 and "Expected Ubuntu 26.04" in wrong.error
    check readJson(f.state).len == 0
    let failed = f.liveScript("fresh_smoke.sh", "delete-failed")
    check failed.code != 0 and "Cleanup refused or failed" in failed.error
    check readJson(f.state).len == 1
    for call in f.calls():
      if call[0].getStr == "delete": check call.len == 2

  test "full recipe CLI JSON and legacy routes":
    discard f.cli(@["recipe", "validate", f.recipe])
    discard f.cli(@["recipe", "add", f.recipe])
    check f.cli(@["recipe", "list"]).len == 1
    discard f.cli(@["recipe", "show", "demo"])
    let row = f.create()
    check row["setupStatus"].getStr == "complete"
    check row.hasKey("operationId")
    check f.cli(@["inspect", "demo"])["identityMatches"].getBool
    check f.cli(@["task", "list", "demo"]).len == 1
    let task = f.cli(@["task", "run", "demo", "test"])
    check "task-output" in f.cli(@["runs", "logs", task["operationId"].getStr])["logs"].getStr
    discard f.cli(@["runs", "show", task["operationId"].getStr])
    discard f.cli(@["setup", "demo", "--rerun"])
    discard f.cli(@["bind", "demo", "3000:8080"])
    check f.cli(@["bindings"])[0]["host_port"].getInt == 8080
    discard f.cli(@["bind", "demo", "--list"])
    discard f.cli(@["unbind", "demo", "8080"])
    discard f.cli(@["stop", "demo"])
    discard f.cli(@["start", "demo"])
    check f.cli(@["ssh", "demo"])["ssh_port"].kind == JInt
    discard f.cli(@["ports"])
    discard f.cli(@["doctor"])
    discard f.cli(@["delete", "demo", "--dry-run"])
    discard f.cli(@["delete", "demo"])
    check not readJson(f.state).hasKey("ocdev-demo")
    check readJson(f.state).hasKey("ocdev-base")
    check f.cli(@["runs", "list", "demo"]).len > 2

  test "dry run has no local side effects":
    discard f.cli(@["create", "demo", "--recipe", f.recipe, "--dry-run"])
    check not pathExists(s.home / ".ocdev")
    for line in readFile(s.home / "calls").splitLines():
      if line.len > 0:
        check parseJson(line)[0].getStr in ["list", "query"]

  test "failure has operation ID and named delete runs hooks":
    f.definition["tasks"]["test"]["command"] = %"FAIL"
    f.persist()
    let error = f.cli(@["create", "demo", "--recipe", f.recipe], ok = false)
    let runId = error["error"]["operationId"].getStr
    check f.cli(@["runs", "show", runId])["status"].getStr == "failed"
    for spelling in [@["--name", "demo"], @["-n", "demo"], @["--name=demo"], @["-n=demo"]]:
      discard f.cli(@["delete"] & spelling, ok = false, jsonMode = false)
      check readJson(f.state).hasKey("ocdev-demo")
    for command in ["del", "dEL", "de-lete"]:
      discard f.cli(@[command, "demo"], ok = false, jsonMode = false)
      check readJson(f.state).hasKey("ocdev-demo")

  test "failed clone can be retried and reservation released":
    s.env["FAIL_COPY"] = "1"
    discard f.cli(@["create", "demo", "--recipe", f.recipe], ok = false)
    check not pathExists(s.home / ".ocdev/environments/demo.json")
    check "demo:" notin readFile(s.home / ".ocdev/ports")
    s.env.del("FAIL_COPY")
    discard f.create()

  test "a stopped instance reserves a service port without a host listener":
    # Discover an unused block first, then occupy just one of its service ports.
    let candidate = f.cli(@["create", "probe", "--from", "base"])["ssh_port"].getInt
    discard f.cli(@["delete", "probe"])
    require readFile(s.home / ".ocdev/ports") == ""
    var state = readJson(f.state)
    let blocked = candidate + 109
    let stopped = %*{"name": "other", "status": "Stopped",
      "expanded_devices": {"web": {"type": "proxy", "listen": "tcp:127.0.0.1:" & $blocked}}}
    state["other"] = stopped
    writeJson(f.state, state)
    let port = f.cli(@["create", "demo", "--from", "base"])["ssh_port"].getInt
    check port != candidate
    check blocked != port
    check blocked notin port + 100 .. port + 109
    check readFile(s.home / ".ocdev/ports") == "demo:" & $port & "\n"
    check readJson(f.state)["other"] == stopped

  test "duplicate reservation leaves the record intact and releases the file lock":
    let dir = s.home / ".ocdev"
    createDir(dir)
    let records = "owner:2400\ndemo:2410\n"
    writeFile(dir / "ports", records)
    discard f.cli(@["create", "demo", "--from", "base"], ok = false)
    check readFile(dir / "ports") == records
    let fd = acquireLock(dir / ".lock")
    releaseLock(fd)
    for call in f.calls(): check call[0].getStr != "copy"

  test "concurrent plain clones have unique reserved blocks":
    var children: seq[Child]
    for name in ["one", "two"]:
      children.add(s.start(binary, @["create", name, "--from", "base/ready", "--json"]))
    var rows: seq[JsonNode]
    for child in children:
      let r = child.finish()
      checkpoint(r.error)
      check r.code == 0
      rows.add(parseJson(r.output))
    check rows[0]["ssh_port"] != rows[1]["ssh_port"]
    let allocations = readFile(s.home / ".ocdev/ports")
    var allocationLines = allocations.splitLines()
    # Count allocation records, not the delimiter's trailing empty element.
    if allocations.endsWith("\n"): allocationLines.setLen(allocationLines.len - 1)
    check allocationLines.len == 2
    var occupied: seq[int]
    for row in rows:
      let ssh = row["ssh_port"].getInt
      check ssh != 2200
      check row["name"].getStr & ":" & $ssh in allocationLines
      for port in @[ssh] & toSeq(ssh + 100 .. ssh + 109):
        check port notin occupied
        occupied.add(port)

  test "legacy hook failure is nonzero and keeps container":
    let script = s.home / "script with spaces.sh"
    writeFile(script, "exit 7")
    s.env["FAIL_HOOK"] = "1"
    discard f.cli(@["create", "demo", "--from", "base/ready", "--post-create", script], ok = false)
    check readJson(f.state).hasKey("ocdev-demo")
    check "demo:" in readFile(s.home / ".ocdev/ports")

  test "unknown options invalid inputs and shell rejected":
    for args in [@["recipe", "list", "--surprise", "yes"],
                 @["create", "demo", "--recipe", f.recipe, "--from", "base/ready"],
                 @["shell", "demo"], @["services", "logs", "demo", "api", "--tail", "1001"],
                 @["delete", "../not-a-name"]]:
      discard f.cli(args, ok = false)
    check not pathExists(s.home / ".ocdev")

  test "backend outage after create keeps port reservation":
    s.env["FAIL_FINAL_INFO"] = "1"
    let row = f.cli(@["create", "demo", "--from", "base/ready"])
    check row["ssh_port"].getInt > 0
    check "demo:" in readFile(s.home / ".ocdev/ports")

  test "missing UUID and empty allocations are valid":
    let data = readJson(f.state)
    data["ocdev-base"]["config"] = newJObject()
    writeJson(f.state, data)
    check f.cli(@["inspect", "base"])["uuid"].kind == JNull
    check f.cli(@["ssh", "base"])["ssh_port"].kind == JNull
    discard f.cli(@["delete", "base", "--dry-run"])
    createDir(s.home / ".ocdev")
    writeFile(s.home / ".ocdev/ports", "")
    check f.cli(@["ports"]) == newJArray()
    check f.cli(@["doctor"])["ok"].getBool

  test "human and JSON mutations honor recipe lock":
    discard f.create()
    let fd = acquireLock(s.home / ".ocdev/environments/demo.lock")
    try:
      for jsonMode in [false, true]:
        for command in ["stop", "sto", "sTO", "s-top"]:
          discard f.cli(@[command, "--name", "demo"], ok = false, jsonMode = jsonMode)
        discard f.cli(@["bind", "demo", "8080"], ok = false, jsonMode = jsonMode)
        discard f.cli(@["--", "sto", "--name", "demo"], ok = false, jsonMode = jsonMode)
        discard f.cli(@["--help=false", "stop", "demo"], ok = false, jsonMode = jsonMode)
    finally:
      releaseLock(fd)
    check readJson(f.state)["ocdev-demo"]["status"].getStr == "Running"

  test "legacy mutations reject replacement recipe instance in both output modes":
    discard f.create()
    discard f.cli(@["bind", "demo", "3000:8080"])
    var replacement = readJson(f.state)
    replacement["ocdev-demo"]["config"]["volatile.uuid"] = %"replacement-uuid"
    writeJson(f.state, replacement)
    let archive = s.home / "archive.tar.gz"
    writeFile(archive, "synthetic archive")
    for jsonMode in [false, true]:
      for args in [@["stop", "demo"], @["sto", "demo"], @["start", "demo"],
          @["bind", "demo", "8081"], @["unbind", "demo", "8080"],
          @["export", "demo", "--output", s.home / "export.tar.gz"],
          @["import", "demo", "--file", archive]]:
        let before = f.calls().len
        discard f.cli(args, ok = false, jsonMode = jsonMode)
        check readJson(f.state) == replacement
        for call in f.calls()[before .. ^1]: check call[0].getStr == "list"
    check not pathExists(s.home / "export.tar.gz")

  test "rebind locks its source even when the destination is not recipe managed":
    discard f.create()
    discard f.cli(@["bind", "demo", "3000:" & moveHost])
    let fd = acquireLock(s.home / ".ocdev/environments/demo.lock")
    try:
      for jsonMode in [false, true]:
        discard f.cli(@["rebind", "base", moveHost], ok = false, jsonMode = jsonMode)
        check readJson(f.state)["ocdev-demo"]["expanded_devices"].hasKey(moveKey)
        check not readJson(f.state)["ocdev-base"]["expanded_devices"].hasKey(moveKey)
    finally: releaseLock(fd)
    discard f.cli(@["rebind", "base", moveHost])
    check not readJson(f.state)["ocdev-demo"]["expanded_devices"].hasKey(moveKey)
    check readJson(f.state)["ocdev-base"]["expanded_devices"].hasKey(moveKey)
    let human = s.run(binary, @["rebind", "demo", moveHost])
    check human.code == 0
    check "[INFO]" in human.error # Preserve the legacy human progress channel.
    check readJson(f.state)["ocdev-demo"]["expanded_devices"].hasKey(moveKey)

  test "rebind rejects replacement source UUID and owner changes":
    discard f.create()
    discard f.cli(@["bind", "demo", "3000:8080"])
    var state = readJson(f.state)
    let original = state.copy()
    state["ocdev-demo"]["config"]["volatile.uuid"] = %"replacement-uuid"
    writeJson(f.state, state)
    for jsonMode in [false, true]:
      discard f.cli(@["rebind", "base", "8080"], ok = false, jsonMode = jsonMode)
      check readJson(f.state) == state
    writeJson(f.state, original)
    s.env["SWITCH_REBIND_OWNER"] = "1"
    let before = f.calls().len
    discard f.cli(@["rebind", "base", "8080"], ok = false)
    # The fake external actor changed ownership during discovery. The CLI must
    # not remove that new owner's device without holding/revalidating its lock.
    check readJson(f.state)["ocdev-base"]["expanded_devices"].hasKey("dyn-8080")
    for call in f.calls()[before .. ^1]: check call[0].getStr == "list"

  test "rebind verifies exact requests, changed guest ports and cross-instance moves":
    var expected = f.bindingFixture()
    let target = expected["ocdev-base"]["expanded_devices"]
    let old = expected["ocdev-demo"]["expanded_devices"]
    let proxy = old[moveKey]
    let same = f.cli(@["rebind", "demo", "3000:" & moveHost])
    check same["container_port"].getInt == 3000 and same["host_port"].getInt == parseInt(moveHost)
    check f.moveChanges(0).len == 0
    check readJson(f.state) == expected
    let before = f.calls().len
    let change = f.cli(@["rebind", "--name=demo", "--port=3002:" & moveHost])
    check change["action"].getStr == "rebind" and change["status"].getStr == "completed"
    check change["container_port"].getInt == 3002
    proxy["connect"] = %"tcp:127.0.0.1:3002"
    check readJson(f.state) == expected
    check f.moveChanges(before) == @["remove ocdev-demo", "add ocdev-demo"]
    let offset = f.calls().len
    let moved = f.cli(@["rebind", "base", moveHost])
    check moved["name"].getStr == "base" and moved["operationId"].getStr.len > 0
    target[moveKey] = proxy
    proxy["connect"] = %("tcp:127.0.0.1:" & moveHost)
    old.delete(moveKey)
    check readJson(f.state) == expected
    check f.moveChanges(offset) == @["remove ocdev-demo", "add ocdev-base"]

  test "rebind protects a stopped owner's port when a host process is listening":
    let original = f.bindingFixture()
    let sock = net.newSocket()
    defer: sock.close()
    sock.bindAddr(net.Port(parseInt(moveHost)), "127.0.0.1")
    sock.listen()
    let err = f.cli(@["rebind", "base", moveHost], ok = false)
    check err["error"]["code"].getStr == "ports.rebind_unchanged"
    check readJson(f.state) == original
    check f.moveChanges(0).len == 0

  test "rebind on a free port still creates and verifies one requested proxy":
    let expected = f.bindingFixture()
    expected["ocdev-demo"]["expanded_devices"].delete(moveKey)
    writeJson(f.state, expected)
    discard f.cli(@["rebind", "base", "1234:" & moveHost])
    expected["ocdev-base"]["expanded_devices"][moveKey] = %*{"type": "proxy", "bind": "host",
      "listen": "tcp:0.0.0.0:" & moveHost, "connect": "tcp:127.0.0.1:1234"}
    check readJson(f.state) == expected
    check f.moveChanges(0) == @["add ocdev-base"]

  test "failed moves report unchanged or restore the complete original device in both modes":
    let original = f.bindingFixture()
    for jsonMode in [false, true]:
      for scenario in ["remove-failed", "add-failed", "target-after-remove", "same-owner"]:
        checkpoint(scenario)
        writeJson(f.state, original)
        removeFile(s.home / "add-attempted")
        writeFile(s.home / "move-case", scenario)
        let target = if scenario == "same-owner": "demo" else: "base"
        let offset = f.calls().len
        let err = f.cli(@["rebind", target, "5555:" & moveHost], ok = false, jsonMode = jsonMode)
        let unchanged = scenario == "remove-failed"
        let status = if unchanged: "unchanged" else: "restored"
        if jsonMode:
          check err["error"]["code"].getStr == "ports.rebind_" & status
          check status in err["error"]["message"].getStr
          let id = err["error"]["operationId"].getStr
          let record = readJson(s.home / ".ocdev/runs" / (id & ".json"))
          check record["errorCode"] == err["error"]["code"]
          check record["status"].getStr == "failed"
        else: check status in err.getStr
        let expected = original.copy()
        if scenario == "target-after-remove": expected["ocdev-base"]["config"]["volatile.uuid"] = %"replacement"
        check readJson(f.state) == expected
        var commands = @["remove ocdev-demo"]
        if scenario in ["add-failed", "same-owner"]: commands.add("add ocdev-" & target)
        if not unchanged: commands.add("add ocdev-demo")
        check f.moveChanges(offset) == commands

  test "unsafe or unverifiable recovery is unresolved and never displaces a competing owner":
    let original = f.bindingFixture()
    for jsonMode in [false, true]:
      for scenario in ["owner-replaced", "claimed", "lost-inventory", "restore-failed", "wrong-restore", "wrong-target"]:
        checkpoint(scenario)
        writeJson(f.state, original)
        removeFile(s.home / "add-attempted")
        writeFile(s.home / "move-case", scenario)
        let offset = f.calls().len
        let err = f.cli(@["rebind", "base", "5555:" & moveHost], ok = false, jsonMode = jsonMode)
        if jsonMode:
          check err["error"]["code"].getStr == "ports.rebind_unresolved"
          check "unresolved" in err["error"]["message"].getStr
        else: check "unresolved" in err.getStr
        var commands = @["remove ocdev-demo", "add ocdev-base"]
        if scenario in ["restore-failed", "wrong-restore"]: commands.add("add ocdev-demo")
        check f.moveChanges(offset) == commands
        let after = readJson(f.state)
        if scenario == "claimed": check after["other"]["expanded_devices"].hasKey("custom")
        if scenario == "owner-replaced": check after["ocdev-demo"]["config"]["volatile.uuid"].getStr == "replacement"
        for full in ["ocdev-base", "ocdev-demo"]:
          check after[full]["status"] == original[full]["status"]
          let remaining = after[full]["expanded_devices"]
          if remaining.hasKey(moveKey): remaining.delete(moveKey)
          let expected = original[full]["expanded_devices"].copy()
          if expected.hasKey(moveKey): expected.delete(moveKey)
          check remaining == expected

  test "rebind refuses ambiguous and inherited proxies, changed identities and a held target lock":
    let original = f.bindingFixture()
    for scenario in ["ambiguous", "inherited", "wrong-listen", "target-locked", "target-replaced"]:
      checkpoint(scenario)
      let state = original.copy()
      let owner = state["ocdev-demo"]
      let proxy = owner["expanded_devices"][moveKey]
      var fd = -1.cint
      case scenario
      of "ambiguous": state["ocdev-base"]["expanded_devices"][moveKey] = proxy
      of "inherited": owner["devices"] = newJObject()
      of "wrong-listen": proxy["listen"] = %"tcp:0.0.0.0:8010"
      of "target-locked": fd = acquireLock(s.home / ".ocdev/environments/base.lock")
      else: discard
      writeFile(s.home / "move-case", scenario)
      writeJson(f.state, state)
      let offset = f.calls().len
      try: discard f.cli(@["rebind", "base", moveHost], ok = false)
      finally:
        if fd >= 0: releaseLock(fd)
      if scenario == "target-replaced": state["ocdev-base"]["config"]["volatile.uuid"] = %"replacement"
      check readJson(f.state) == state
      check f.moveChanges(offset).len == 0

  test "failed recipe creation cannot release a concurrent plain creator reservation":
    s.env["WAIT_COPY"] = "1"
    let plain = s.start(binary, @["create", "--name=demo", "--from", "base/ready"])
    if not waitForPath(s.home / "copy-waiting"):
      raise newException(IOError, "Plain creator did not reach the copy barrier")
    let reserved = readFile(s.home / ".ocdev/ports")
    check "demo:" in reserved
    s.env.del("WAIT_COPY")
    discard f.cli(@["create", "demo", "--recipe", f.recipe], ok = false)
    check readFile(s.home / ".ocdev/ports") == reserved
    check not pathExists(s.home / ".ocdev/environments/demo.json")
    writeFile(s.home / "copy-release", "ready")
    let completed = plain.finish()
    checkpoint completed.error
    check completed.code == 0
    check readJson(f.state).hasKey("ocdev-demo")
    check readFile(s.home / ".ocdev/ports") == reserved

  test "failed clone cleanup retains its reservation until its sole final release":
    s.env["FAIL_START"] = "1"
    s.env["WAIT_ABSENCE"] = "1"
    let failing = s.start(binary, @["create", "--name=demo", "--from", "base/ready"])
    if not waitForPath(s.home / "cleanup-waiting"):
      raise newException(IOError, "Failed creator did not reach the cleanup barrier")
    let reserved = readFile(s.home / ".ocdev/ports")
    check "demo:" in reserved
    s.env.del("FAIL_START")
    s.env.del("WAIT_ABSENCE")
    let retry = s.run(binary, @["create", "--name=demo", "--from", "base/ready"])
    check retry.code != 0
    check readFile(s.home / ".ocdev/ports") == reserved
    writeFile(s.home / "cleanup-release", "ready")
    check failing.finish().code != 0
    check "demo:" notin readFile(s.home / ".ocdev/ports")
    discard f.cli(@["create", "demo", "--from", "base/ready"])
    check "demo:" in readFile(s.home / ".ocdev/ports")

  test "task input and seed FIFOs fail promptly without executing tasks or cloning":
    discard f.create()
    let fifo = s.home / "input-fifo"
    require mkfifo(fifo.cstring, Mode(0o600)) == 0
    let before = f.calls().len
    discard f.cli(@["task", "run", "demo", "test", "--input-file", fifo], ok = false)
    check f.calls().len == before
    let regular = s.home / "inputs.json"
    writeFile(regular, "{}")
    createSymlink(regular, s.home / "input-link")
    discard f.cli(@["task", "run", "demo", "test", "--input-file", s.home / "input-link"])
    writeFile(regular, repeat(' ', 1024 * 1024 + 1))
    let error = f.cli(@["task", "run", "demo", "test", "--input-file", regular], ok = false)
    check error["error"]["code"].getStr == "task.inputs_too_large"
    let project = s.home / "project.json"
    writeJson(project, %*{"schemaVersion": 1, "id": "seed-check", "recipePath": f.recipe,
      "seedFiles": [{"id": "input", "source": fifo, "destination": "/home/dev/input", "mode": "0600", "required": true}]})
    discard f.cli(@["create", "other", "--project", project], ok = false)
    check not readJson(f.state).hasKey("ocdev-other")

  test "registry rename failure returns a normal CLI error without leaked temporaries":
    let registry = s.home / ".ocdev/recipes"
    let pointer = registry / (f.definition["id"].getStr & ".id.json")
    createDir(pointer)
    for jsonMode in [false, true]:
      discard f.cli(@["recipe", "add", f.recipe], ok = false, jsonMode = jsonMode)
      for _, path in walkDir(registry):
        check not path.extractFilename.startsWith(".recipe-")
    check dirExists(pointer)

  test "fresh creation mounts only present sources of the correct kind after provisioning":
    let home = s.home / "host with spaces"
    s.env["HOME"] = home
    populateHome(home)
    let ssh = f.cli(@["create", "full", "--fresh"])["ssh_port"].getInt
    var expected = expectedProxies(ssh)
    var changes: seq[string]
    for name in expected.keys: changes.add("add " & name)
    changes.add("provision")
    for (name, path) in MountCases:
      expected[name] = expectedDisk(home, path)
      changes.add("add " & name)
    check readJson(f.state)["ocdev-full"]["expanded_devices"] == expected
    check deviceChanges(f.calls(), "ocdev-full") == changes

    let sparse = s.home / "sparse"
    createDir(sparse / ".config")
    createDir(sparse / ".gitconfig") # must be a regular file
    writeFile(sparse / ".ssh", "") # must be a directory
    s.env["HOME"] = sparse
    let other = f.cli(@["create", "sparse", "--fresh"])["ssh_port"].getInt
    expected = expectedProxies(other)
    expected["host-config"] = expectedDisk(sparse, ".config")
    check readJson(f.state)["ocdev-sparse"]["expanded_devices"] == expected

  test "clones replace inherited proxies on the destination and preserve disks":
    var state = readJson(f.state)
    let inherited = state["ocdev-base"]["expanded_devices"]
    inherited["svc-proxy-2"] = expectedProxies(2200)["svc-proxy-2"]
    inherited["dyn-8080"] = %*{"type": "proxy", "listen": "tcp:0.0.0.0:8080", "connect": "tcp:127.0.0.1:80"}
    inherited["custom"] = %*{"type": "proxy", "listen": "tcp:127.0.0.1:9900"}
    inherited["data"] = %*{"type": "disk", "path": "/srv/data"}
    for name in ["normal", "fallback"]:
      if name == "fallback":
        inherited.delete("custom")
        writeFile(s.home / "no-device-types", "")
      writeJson(f.state, state)
      let before = f.calls().len
      let ssh = f.cli(@["create", name, "--from", "base/ready"])["ssh_port"].getInt
      let current = readJson(f.state)
      check current["ocdev-base"] == state["ocdev-base"]
      var expected = expectedProxies(ssh)
      expected["data"] = inherited["data"]
      check current["ocdev-" & name]["expanded_devices"] == expected
      let changes = deviceChanges(f.calls()[before .. ^1], "ocdev-" & name)
      var changesExpected: seq[string]
      for key in inherited.keys:
        if key != "data": changesExpected.add("remove " & key)
      for key in expected.keys:
        if key != "data": changesExpected.add("add " & key)
      check changes == changesExpected

  test "import replaces old host mounts and retries proxy setup with the reserved block":
    let archive = s.home / "old archive"
    var old = expectedProxies(2200)
    for (name, path) in MountCases: old[name] = expectedDisk("/old/home", path)
    old["data"] = %*{"type": "disk", "path": "/other"}
    writeJson(archive, old)
    createDir(s.home / ".ssh")
    writeFile(s.home / "fail-first-proxy", "")
    let ssh = f.cli(@["import", "moved", "--file", archive])["ssh_port"].getInt
    check ssh != 2200
    var expected = expectedProxies(ssh)
    expected["host-ssh"] = expectedDisk(s.home, ".ssh")
    expected["data"] = old["data"]
    check readJson(f.state)["ocdev-moved"]["expanded_devices"] == expected
    var changes: seq[string]
    for name in expectedProxies(2200).keys: changes.add("remove " & name)
    changes.add("add ssh-proxy") # first attempt fails
    for name in expectedProxies(ssh).keys: changes.add("add " & name)
    for (name, _) in MountCases: changes.add("remove " & name)
    changes.add("add host-ssh")
    check deviceChanges(f.calls(), "ocdev-moved") == changes

  test "running and stopped exports strip only the copy and restore under a new name":
    let dir = s.home / ".ocdev"
    createDir(dir)
    writeFile(dir / "ports", "base:2200\n")
    var original = readJson(f.state)
    let base = original["ocdev-base"]
    base["snapshots"] = %*["ready"]
    base["expanded_devices"] = expectedProxies(2200)
    let unrelated = %*{"data": {"type": "disk", "path": "/data"},
      "dyn-8020": {"type": "proxy", "listen": "tcp:0.0.0.0:8020", "connect": "tcp:127.0.0.1:80"}}
    for key, device in unrelated: base["expanded_devices"][key] = device
    for (name, path) in MountCases: base["expanded_devices"][name] = expectedDisk("/old/home", path)
    let cwd = getCurrentDir()
    setCurrentDir(s.home)
    defer: setCurrentDir(cwd)
    for status in ["Running", "Stopped"]:
      base["status"] = %status
      writeJson(f.state, original)
      let archive = s.home / (if status == "Running": "base.tar.gz" else: "my archive.tar.gz")
      let args = if status == "Running": @["export", "base"]
                 else: @["export", "base", "--output", archive]
      let before = f.calls().len
      let outp = f.cli(args)
      check outp["output_path"].getStr == archive
      check outp["status"].getStr == "completed"
      check readJson(archive) == unrelated
      check readJson(s.home / "export-devices.json") == unrelated
      check readJson(f.state) == original
      check readFile(dir / "ports") == "base:2200\n"
      let calls = f.calls()[before .. ^1]
      let tmp = checkExportTrace(calls, "ocdev-base")
      check tmp.len > 0
      check calls[^2 .. ^1] == @[%*["delete", tmp], %*["list", "--format=json"]]
      check getFilePermissions(archive) == {fpUserRead, fpUserWrite}
    let ssh = f.cli(@["import", "restored", "--file", s.home / "base.tar.gz"])["ssh_port"].getInt
    let restored = readJson(f.state)
    check restored["ocdev-base"] == base
    check restored["ocdev-restored"]["config"]["volatile.uuid"] != base["config"]["volatile.uuid"]
    var devices = expectedProxies(ssh)
    devices["data"] = unrelated["data"]
    check restored["ocdev-restored"]["expanded_devices"] == devices

  test "export failures preserve the source and never delete unverified copies":
    createDir(s.home / ".ocdev")
    writeFile(s.home / ".ocdev/ports", "base:2200\n")
    let archive = s.home / "archive"
    let original = readJson(f.state)
    for status in ["Running", "Stopped"]:
      original["ocdev-base"]["status"] = %status
      for scenario in ["collision", "unmarked", "missing-uuid", "running", "incomplete", "query-failed",
                       "inherited", "remove-failed", "ignored", "replaced", "partial",
                       "replaced-after-export", "cleanup-failed", "delete-ignored", "empty", "output-race"]:
        checkpoint(status & " " & scenario)
        writeJson(f.state, original)
        writeFile(s.home / "export-case", scenario)
        let before = f.calls().len
        let r = s.run(binary, @["export", "--name=base", "--output=" & archive] &
          (if status == "Running": @["--json"] else: @[]))
        check r.code != 0
        check "private-sentinel" notin r.output & r.error
        check s.home notin r.error
        if status == "Running": check parseJson(r.error)["error"]["code"].getStr == "recipe.export.failed"
        let calls = f.calls()[before .. ^1]
        let tmp = checkExportTrace(calls, "ocdev-base")
        require tmp.len > 0
        if scenario in ["incomplete", "inherited", "remove-failed", "ignored", "replaced"]:
          for call in calls: check call[0].getStr != "export"
        let after = readJson(f.state)
        check after["ocdev-base"] == original["ocdev-base"]
        check readFile(s.home / ".ocdev/ports") == "base:2200\n"
        if scenario in ["collision", "unmarked", "missing-uuid", "running", "replaced",
                        "replaced-after-export", "query-failed"]:
          check after.hasKey(tmp)
          for call in calls:
            check call[0].getStr != "delete"
            if scenario in ["collision", "unmarked", "missing-uuid", "running", "query-failed"]:
              check call[0].getStr notin ["config", "export"]
        elif scenario in ["cleanup-failed", "delete-ignored"]: check after.hasKey(tmp)
        else: check after == original
        if scenario == "output-race":
          check readFile(archive) == "other writer"
          removeFile(archive)
        else: check not pathExists(archive)
        for path in walkDirs(s.home / ".ocdev-export-*"): check false

  test "existing archive and dangling symlink are never overwritten":
    let archive = s.home / "archive"
    writeFile(archive, "keep me")
    discard f.cli(@["export", "base", "--output", archive], ok = false)
    check readFile(archive) == "keep me"
    let dest = s.home / "absent"
    createSymlink(dest, s.home / "link")
    discard f.cli(@["export", "base", "--output", s.home / "link"], ok = false)
    check symlinkExists(s.home / "link") and not fileExists(dest)
    for call in f.calls(): check call[0].getStr in ["info", "list"]

  test "only snapshot clones query snapshots and each copy uses the selected source":
    createDir(s.home / ".ocdev")
    writeJson(s.home / ".ocdev/config.json", %*{"default_base_source": "missing/other"})
    let initial = readJson(f.state)["ocdev-base"]
    for (name, source) in [("live", "base"), ("point", "base/ready")]:
      let before = f.calls().len
      discard f.cli(@["create", name, "--fresh=false", "--from", source])
      var copies, queries: seq[JsonNode]
      for call in f.calls()[before .. ^1]:
        case call[0].getStr
        of "copy": copies.add(call)
        of "snapshot": queries.add(call)
        else: discard
      check copies == @[%*["copy", "ocdev-" & source, "ocdev-" & name]]
      if name == "live":
        check queries.len == 0
      else:
        check queries == @[%*["snapshot", "list", "ocdev-base", "--format=csv"]]
      check readJson(f.state)["ocdev-base"] == initial

  test "explicit recipe source ignores global defaults and rejects fresh override":
    createDir(s.home / ".ocdev")
    writeJson(s.home / ".ocdev/config.json", %*{"base_image": "images:synthetic", "default_base_source": "missing/other"})
    discard f.create()
    var found = false
    for call in f.calls():
      if call[0].getStr == "copy":
        check call[1].getStr == "ocdev-base/ready"
        found = true
    check found
    discard f.cli(@["create", "other", "--recipe", f.recipe, "--fresh"], ok = false)
    check not readJson(f.state).hasKey("ocdev-other")

  test "ports and doctor share a single listing per command without changing allocations":
    createDir(s.home / ".ocdev")
    writeFile(s.home / ".ocdev/ports", "work:2500\ngone:2200\nbase:2210\n")
    var state = readJson(f.state)
    state["ocdev-work"] = %*{"name": "ocdev-work", "status": "Stopped"}
    state["other"] = %*{"name": "other", "status": "Running"}
    writeJson(f.state, state)
    check f.statusCommand(@["ports"]) == PortsHeader &
      "work                 2500     2600-2609       STOPPED\n" &
      "gone                 2200     2300-2309       DELETED\n" &
      "base                 2210     2310-2319       RUNNING\n"
    check parseJson(f.statusCommand(@["ports", "--json"])) == %*[
      {"name": "work", "ssh_port": 2500, "service_start": 2600, "service_end": 2609, "status": "Stopped"},
      {"name": "gone", "ssh_port": 2200, "service_start": 2300, "service_end": 2309, "status": "Missing"},
      {"name": "base", "ssh_port": 2210, "service_start": 2310, "service_end": 2319, "status": "Running"}]
    for args in [@["doctor"], @["doctor", "--json"]]:
      let report = parseJson(f.statusCommand(args))
      check not report["ok"].getBool
      check report["checks"][1] == %*{"id": "incus.connection", "ok": true, "instance_count": 3}
      check report["checks"][2] == %*{"id": "ports.allocations", "ok": false, "missing_instances": ["gone"]}

  test "doctor identifies duplicate allocations and collisions across port ranges":
    let dir = s.home / ".ocdev"
    createDir(dir)
    writeFile(dir / "ports", "base:2200\nbase:2500\nssh:2301\nsvc:2205\n")
    for args in [@["doctor"], @["doctor", "--json"]]:
      let report = parseJson(f.statusCommand(args))
      check not report["ok"].getBool
      check report["checks"][2]["missing_instances"] == %*["ssh", "svc"]
      check report["checks"][3] == %*{"id": "ports.conflicts", "ok": false, "issues": [
        {"name": "base", "reason": "duplicate_name"},
        {"name": "ssh", "reason": "overlap", "other": "base", "port": 2301},
        {"name": "svc", "reason": "overlap", "other": "base", "port": 2305}]}
    check not pathExists(dir / ".lock")

  test "doctor checks expanded devices without guessing optional mounts or disclosing sources":
    createDir(s.home / ".ocdev")
    writeFile(s.home / ".ocdev/ports", "base:2200\n")
    let state = readJson(f.state)
    let instance = state["ocdev-base"]
    instance["devices"] = newJObject() # All the working devices come from a profile.
    let devices = expectedProxies(2200)
    devices["custom"] = %*{"type": "disk", "source": "private-sentinel"}
    devices["host-ssh"] = expectedDisk("/private-sentinel", ".ssh")
    devices["ssh-proxy"].delete("bind") # Incus defaults to host.
    instance["expanded_devices"] = devices
    writeJson(f.state, state)
    check parseJson(f.statusCommand(@["doctor"]))["ok"].getBool
    devices["ssh-proxy"]["connect"] = %"tcp:127.0.0.1:2222"
    devices["svc-proxy-0"]["listen"] = %"tcp:0.0.0.0:2301"
    devices.delete("svc-proxy-9")
    devices["host-config"] = %*{"type": "disk", "path": "/wrong"}
    devices["host-ssh"].delete("readonly")
    writeJson(f.state, state)
    for args in [@["doctor"], @["doctor", "--json"]]:
      let report = parseJson(f.statusCommand(args))
      check not report["ok"].getBool
      check report["checks"][4] == %*{"id": "devices.standard", "ok": false, "issues": [
        {"name": "base", "device": "ssh-proxy", "reason": "invalid_proxy"},
        {"name": "base", "device": "svc-proxy-0", "reason": "invalid_proxy"},
        {"name": "base", "device": "svc-proxy-9", "reason": "missing_proxy"},
        {"name": "base", "device": "host-config", "reason": "invalid_mount"},
        {"name": "base", "device": "host-ssh", "reason": "invalid_mount"}]}
      check readJson(f.state) == state
    for missing in [true, false]:
      if missing: instance.delete("expanded_devices")
      else: instance["expanded_devices"] = newJArray()
      writeJson(f.state, state)
      let report = parseJson(f.statusCommand(@["doctor", "--json"]))
      check not report["ok"].getBool
      check report["checks"][4]["issues"] == %*[{"name": "base", "reason": "metadata_unavailable"}]
      check "RUNNING" in f.statusCommand(@["ports"])

  test "empty allocations skip human queries and JSON reads do not create state":
    let dir = s.home / ".ocdev"
    for present in [false, true]:
      if present:
        createDir(dir)
        writeFile(dir / "ports", "")
        if fileExists(dir / ".lock"): removeFile(dir / ".lock")
      check parseJson(f.statusCommand(@["ports", "--json"])) == newJArray()
      let report = parseJson(f.statusCommand(@["doctor", "--json"]))
      check report["ok"].getBool
      check report["checks"][2]["missing_instances"] == newJArray()
      check dirExists(dir) == present
      check not pathExists(dir / ".lock")
      check f.statusCommand(@["ports"], listings = 0) == PortsHeader

  test "malformed ports are skipped by the table and rejected by strict readers":
    let dir = s.home / ".ocdev"
    createDir(dir)
    writeFile(dir / "ports", "bad:not-a-number\n")
    check f.statusCommand(@["ports"], listings = 0) == PortsHeader
    writeFile(dir / "ports", "bad:not-a-number\nbase:2200\n")
    check f.statusCommand(@["ports"]) == PortsHeader & "base                 2200     2300-2309       RUNNING\n"
    discard f.statusCommand(@["ports", "--json"], errorCode = "ports.invalid_state")
    f.checkFailedDoctor()

  test "query failures and invalid metadata are sanitized and never retried per row":
    createDir(s.home / ".ocdev")
    writeFile(s.home / ".ocdev/ports", "base:2200\nother:2210\n")
    for (mode, code) in [("failed", "incus.query_failed"), ("invalid", "incus.invalid_metadata"),
                         ("empty-name", "incus.invalid_metadata")]:
      s.env["BAD_METADATA"] = mode
      check f.statusCommand(@["ports"], unavailable = true) == PortsHeader &
        "base                 2200     2300-2309       UNKNOWN\n" &
        "other                2210     2310-2319       UNKNOWN\n"
      discard f.statusCommand(@["ports", "--json"], errorCode = code)
      f.checkFailedDoctor()

  test "human ports releases its lock before querying and refreshes the next listing":
    let dir = s.home / ".ocdev"
    createDir(dir)
    writeFile(dir / "ports", "base:2200\n")
    writeFile(s.home / "pause-list", "")
    let before = f.calls().len
    let child = s.start(binary, @["ports"])
    try:
      require waitForPath(s.home / "list-waiting")
      let fd = acquireLock(dir / ".lock")
      releaseLock(fd)
    finally:
      writeFile(s.home / "list-release", "")
    let completed = child.finish()
    check completed.code == 0
    check completed.output.endsWith("RUNNING\n")
    check f.calls()[before .. ^1] == @[%*["list", "--format=json"]]
    check readFile(dir / "ports") == "base:2200\n"
    removeFile(s.home / "pause-list")
    var state = readJson(f.state)
    state["ocdev-base"]["status"] = %"Stopped"
    writeJson(f.state, state)
    check f.statusCommand(@["ports"]).endsWith("STOPPED\n")

  test "empty JSON reads do not initialize":
    check f.cli(@["recipe", "list"]) == newJArray()
    check f.cli(@["runs", "list", "demo"]) == newJArray()
    check not pathExists(s.home / ".ocdev")
