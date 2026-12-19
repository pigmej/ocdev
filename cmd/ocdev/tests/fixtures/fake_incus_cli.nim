## Compiled, isolated Incus fixture for the CLI recipe suite.
import std/[os, json, strutils, posix]

proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}

proc main() =
  if getAppFilename().extractFilename == "groups":
    echo "incus-admin"
    return
  let root = getEnv("FAKE_ROOT")
  doAssert root.len > 0
  let a = commandLineParams()
  if getAppFilename().extractFilename == "nc":
    writeFile(root / "ssh-probe", $(%a))
    echo "SSH-2.0-test"
    return
  proc barrier(marker, release: string) =
    writeFile(root / marker, "ready")
    for attempt in 0 ..< 2000:
      if fileExists(root / release): return
      sleep(5)
    quit("Fixture barrier deadline exceeded", 98)
  # Pause before taking the backend lock so other CLI processes can query state.
  if a[0] == "copy" and getEnv("WAIT_COPY") == "1":
    barrier("copy-waiting", "copy-release")
  if a == @["list", "--format=json"] and fileExists(root / "pause-list"):
    barrier("list-waiting", "list-release")
  if a[0] == "list" and getEnv("WAIT_ABSENCE") == "1" and fileExists(root / "cleanup-deleted"):
    barrier("cleanup-waiting", "cleanup-release")
  let fd = posix.open((root / "backend.lock").cstring, O_WRONLY or O_CREAT, Mode(0o600))
  doAssert fd >= 0
  defer: discard posix.close(fd)
  doAssert flock(fd, 2) == 0
  var state = parseJson(readFile(root / "backend.json"))
  let log = open(root / "calls", fmAppend)
  log.writeLine($(%a))
  log.close()
  template save() = writeFile(root / "backend.json", $state)
  let live = getEnv("FAKE_LIVE")
  let exportCase = if fileExists(root / "export-case"): readFile(root / "export-case") else: ""
  let moveCase = if fileExists(root / "move-case"): readFile(root / "move-case") else: ""
  case a[0]
  of "remote":
    doAssert a[1] == "get-default"
    echo (if live == "target-changed" and state.len > 0: "other" else: "fixture")
  of "project":
    doAssert a[1] == "get-current"
    echo "ocdev-test-cli"
  of "list":
    if moveCase == "lost-inventory" and fileExists(root / "add-attempted"):
      quit("private-sentinel", 1)
    if moveCase == "target-replaced" and a == @["list", "--format=json"]:
      if fileExists(root / "first-discovery"):
        state["ocdev-base"]["config"]["volatile.uuid"] = %"replacement"
        save()
      writeFile(root / "first-discovery", "")
    if getEnv("BAD_METADATA") == "empty-name":
      echo %*[{"name": "", "status": "Running"}]
      return
    if getEnv("BAD_METADATA") == "invalid":
      echo %*[{"name": "private-sentinel", "status": 7}]
      return
    if getEnv("BAD_METADATA").len > 0:
      echo "private-sentinel"
      quit(1)
    if getEnv("SWITCH_REBIND_OWNER") == "1" and a == @["list", "--format=json"]:
      let counter = root / "owner-queries"
      let count = (if fileExists(counter): parseInt(readFile(counter)) else: 0) + 1
      writeFile(counter, $count)
      if count == 2:
        state["ocdev-base"]["expanded_devices"]["dyn-8080"] = state["ocdev-demo"]["expanded_devices"]["dyn-8080"]
        state["ocdev-demo"]["expanded_devices"].delete("dyn-8080")
        save()
    if "csv" in a:
      for name, _ in state: echo name
    else:
      var rows = newJArray()
      for _, item in state:
        let row = item.copy()
        if not row.hasKey("devices") and row.hasKey("expanded_devices"):
          row["devices"] = row["expanded_devices"].copy()
        rows.add(row)
      if live == "inspect-mismatch" and "--all-projects" in a and rows.len == 1:
        rows[0]["config"]["volatile.uuid"] = %"wrong-inventory-uuid"
      echo rows
  of "info":
    if not state.hasKey(a[1]): quit(1)
    if getEnv("FAIL_FINAL_INFO").len > 0 and a[1] != "ocdev-base" and
        state[a[1]]["status"].getStr == "Running": quit(1)
    echo "Status: " & state[a[1]]["status"].getStr.toUpperAscii
  of "snapshot":
    doAssert a[1] == "list"
    echo "ready,fixture"
  of "query":
    if a[1] == "/1.0/projects/ocdev-test-cli":
      echo %*{"name": "ocdev-test-cli", "config": {"features.profiles": "true",
        "user.ocdev-test": (if live == "unmarked": "false" else: "true")}}
    elif a[1].startsWith("/1.0/profiles/"):
      if live == "missing-profile": quit(1)
      let profile = a[1].split('/')[^1]
      var devices = newJObject()
      if profile == "default":
        devices["root"] = %*{"type": "disk", "path": "/", "pool": "test"}
      if live == "host-disk" and profile == "ocdev":
        devices["data"] = %*{"type": "disk", "path": "/data", "source": "/host"}
      echo %*{"name": profile, "config": {}, "devices": devices}
    elif "/snapshots/" in a[1]:
      var disks = newJObject()
      if live == "host-disk": disks["host-data"] = %*{"type": "disk", "path": "/data", "source": "/host"}
      echo %*{"name": "ready", "config": {"volatile.uuid": "base-uuid"}, "expanded_devices": disks}
    elif a[1].startsWith("/1.0/instances/tmp-ocdev-"):
      let name = a[1].split('/')[^1]
      if exportCase == "query-failed": quit("private-sentinel", 1)
      if not state.hasKey(name): quit(1)
      echo state[name]
    elif "/storage-pools/" in a[1]: echo %*{"driver": "btrfs"}
    else: echo %*{"expanded_devices": {"root": {"pool": "fixture"}}}
  of "launch":
    doAssert a[3 .. ^1] == @["--profile", "default", "--profile", "ocdev"]
    if live == "launch-failed": quit(1)
    if live == "collision":
      state[a[2]] = %*{"name": a[2], "status": "Running",
        "config": {"volatile.uuid": "another-owner"}, "expanded_devices": {}}
      save()
      quit(1)
    if state.hasKey(a[2]): quit(1)
    state[a[2]] = %*{"name": a[2], "status": "Running", "project": "ocdev-test-cli",
      "config": {"volatile.uuid": a[2] & "-uuid"}, "expanded_devices": {}}
    if live == "missing-uuid": state[a[2]]["config"].delete("volatile.uuid")
    save()
  of "copy":
    if live == "collision" or exportCase == "collision":
      state[a[2]] = %*{"name": a[2], "status": "Running",
        "config": {"volatile.uuid": "another-owner"}, "expanded_devices": {}}
      save()
      quit(1)
    if getEnv("FAIL_COPY").len > 0:
      echo "private-sentinel"
      quit(1)
    if state.hasKey(a[2]): quit(1)
    sleep(30)
    var item = state[a[1].split('/')[0]].copy()
    item["name"] = %a[2]
    item["status"] = %"Stopped"
    item["config"] = %*{"volatile.uuid": a[2] & "-uuid"}
    if a[2].startsWith("tmp-ocdev-"):
      doAssert a[3 .. 6] == @["--instance-only", "--config", "boot.autostart=false", "--config"]
      doAssert a[7].startsWith("user.ocdev.export=")
      item["config"]["user.ocdev.export"] = %a[7].split('=')[1]
      if item.hasKey("snapshots"): item.delete("snapshots")
      item["devices"] = item["expanded_devices"].copy()
      case exportCase
      of "unmarked": item["config"].delete("user.ocdev.export")
      of "missing-uuid": item["config"].delete("volatile.uuid")
      of "running": item["status"] = %"Running"
      of "inherited": item["devices"].delete("ssh-proxy")
      of "incomplete": item.delete("expanded_devices")
      else: discard
    state[a[2]] = item
    save()
    echo "private-sentinel"
    stderr.writeLine("private-sentinel")
  of "start", "stop":
    if a[0] == "start" and getEnv("FAIL_START") == "1": quit(7)
    state[a[1]]["status"] = %(if a[0] == "start": "Running" else: "Stopped")
    save()
  of "delete":
    if live == "delete-failed" or exportCase == "cleanup-failed": quit(1)
    if exportCase == "delete-ignored": return
    state.delete(a[^1]) # Supports both delete NAME and delete --force NAME.
    save()
    if getEnv("WAIT_ABSENCE") == "1": writeFile(root / "cleanup-deleted", "ready")
  of "config":
    if a[1] == "unset":
      if a[2].startsWith("tmp-ocdev-"):
        state[a[2]]["config"].delete(a[3])
        save()
      return
    doAssert a[1] == "device"
    let devices = state[a[3]]["expanded_devices"]
    case a[2]
    of "list":
      for name, _ in devices: echo name
    of "get":
      if a[5] == "type" and fileExists(root / "no-device-types"): quit(1)
      if devices.hasKey(a[4]) and devices[a[4]].hasKey(a[5]): echo devices[a[4]][a[5]].getStr
      else: echo ""
    of "remove":
      if exportCase == "remove-failed" or moveCase == "remove-failed": quit("private-sentinel", 7)
      if exportCase != "ignored":
        devices.delete(a[4])
        if state[a[3]].hasKey("devices"): state[a[3]]["devices"].delete(a[4])
      if exportCase == "replaced":
        state[a[3]]["config"]["volatile.uuid"] = %"another-owner"
      if moveCase == "target-after-remove":
        state["ocdev-base"]["config"]["volatile.uuid"] = %"replacement"
      save()
    of "add":
      if fileExists(root / "fail-first-proxy") and a[4] == "ssh-proxy":
        removeFile(root / "fail-first-proxy")
        quit(1)
      if live == "occupied" and a[4].startsWith("dyn-"): quit(1)
      if moveCase != "" and a[4].startsWith("dyn-"):
        let attempted = root / "add-attempted"
        if not fileExists(attempted):
          writeFile(attempted, "")
          if moveCase == "owner-replaced":
            state["ocdev-demo"]["config"]["volatile.uuid"] = %"replacement"
            save()
          if moveCase == "claimed":
            let host = parseInt(a[4][4 .. ^1])
            state["other"]["expanded_devices"]["custom"] = %*{"type": "proxy",
              "listen": "tcp:0.0.0.0:" & $(host - 1) & "-" & $(host + 1), "connect": "tcp:127.0.0.1:8000-8002"}
            save()
          if moveCase notin ["wrong-target", "target-after-remove"]: quit("private-sentinel", 7)
        elif moveCase == "restore-failed": quit("private-sentinel", 7)
      let device = %*{"type": a[5]}
      for arg in a[6 .. ^1]:
        let pair = arg.split('=', 1)
        device[pair[0]] = %pair[1]
      if moveCase in ["wrong-target", "wrong-restore"]: device["connect"] = %"tcp:127.0.0.1:99"
      if devices.hasKey(a[4]): quit("private-sentinel", 7)
      devices[a[4]] = device
      if state[a[3]].hasKey("devices"): state[a[3]]["devices"][a[4]] = device
      save()
    else: quit(99)
  of "exec":
    discard stdin.readAll()
    if live == "wrong-os" and "sh" in a: quit(1)
    if live == "before-cleanup" and "compose" in a:
      state[a[1]]["config"]["volatile.uuid"] = %"another-owner"
      save()
    if live == "replacement":
      state[a[1]]["config"]["volatile.uuid"] = %"another-owner"
      save()
      quit(1)
    if "FAIL" in a or (getEnv("FAIL_HOOK").len > 0 and "su" in a):
      echo "private-sentinel"
      quit(7)
    if "process-compose" in a and "list" in a:
      echo %*[{"name": "api", "status": "Running", "command": "private-sentinel"}]
    else: echo "task-output"
  of "file": doAssert a[1] == "push"
  of "export":
    doAssert a[3] == "--instance-only"
    doAssert not state[a[1]].hasKey("snapshots")
    doAssert not state[a[1]]["config"].hasKey("user.ocdev.export")
    let devices = state[a[1]]["expanded_devices"]
    writeFile(root / "export-devices.json", $devices)
    if exportCase == "partial":
      writeFile(a[2], "unfinished")
      quit("private-sentinel", 7)
    if exportCase == "replaced-after-export":
      state[a[1]]["config"]["volatile.uuid"] = %"another-owner"
      save()
    if exportCase == "output-race": writeFile(root / "archive", "other writer")
    if exportCase == "empty": return
    writeFile(a[2], $devices)
  of "import":
    let devices = parseFile(a[1])
    state[a[2]] = %*{"name": a[2], "status": "Stopped",
      "config": {"volatile.uuid": a[2] & "-uuid"}, "expanded_devices": devices}
    save()
  of "profile": doAssert a[1] == "show"
  else:
    stderr.writeLine("Unexpected fake Incus call")
    quit(99)

main()
