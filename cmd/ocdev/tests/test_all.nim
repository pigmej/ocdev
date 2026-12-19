## Unit tests for ocdev
import std/[net, os, strutils, tempfiles]
import unittest
import ../src/container
import ../src/ports
import ../src/config
import ../src/commands

suite "Container name validation":
  test "accepts valid names":
    check validateName("myproject").valid == true
    check validateName("my-project").valid == true
    check validateName("Project123").valid == true
    check validateName("a").valid == true
    check validateName("A").valid == true
    check validateName("test-container-1").valid == true

  test "rejects empty name":
    check validateName("").valid == false
    check validateName("").msg == "Name cannot be empty"

  test "rejects names starting with non-letter":
    check validateName("-invalid").valid == false
    check validateName("123start").valid == false
    check validateName("0test").valid == false

  test "rejects names with invalid characters":
    check validateName("has space").valid == false
    check validateName("has_underscore").valid == false
    check validateName("has.dot").valid == false
    check validateName("has@at").valid == false

  test "rejects names that are too long":
    let longName = "a".repeat(51)
    check validateName(longName).valid == false
    check "too long" in validateName(longName).msg

  test "accepts max length name":
    let maxName = "a".repeat(50)
    check validateName(maxName).valid == true

suite "Port calculation":
  test "service port base calculation":
    check getServicePortBase(2200) == 2300
    check getServicePortBase(2210) == 2310
    check getServicePortBase(2220) == 2320
    check getServicePortBase(2250) == 2350

  test "service port base uses correct offset":
    # SSH port 2200 + offset 0 -> service base 2300 + offset 0
    # SSH port 2210 + offset 10 -> service base 2300 + offset 10
    for i in 0..10:
      let sshPort = SshPortStart + (i * PortsPerVm)
      let expectedServiceBase = ServicePortStart + (i * PortsPerVm)
      check getServicePortBase(sshPort) == expectedServiceBase

  test "port blocks reserve ssh and service ranges":
    check isPortBlockAvailable(2200, @[2200]) == false
    check isPortBlockAvailable(2300, @[2200]) == false
    check isPortBlockAvailable(2309, @[2200]) == false
    check isPortBlockAvailable(2200, @[2300]) == false

  test "port blocks skip existing service bands":
    var allocated: seq[int] = @[]
    for i in 0..9:
      allocated.add(SshPortStart + (i * PortsPerVm))
    check isPortBlockAvailable(2300, allocated) == false
    check isPortBlockAvailable(2390, allocated) == false
    check isPortBlockAvailable(2400, allocated) == true

  test "reservePort skips a listener anywhere in the first usable block":
    let home = createTempDir("ocdev-reservation-", "")
    let previous = getEnv("HOME")
    let hadHome = existsEnv("HOME")
    putEnv("HOME", home)
    defer:
      if hadHome: putEnv("HOME", previous)
      else: delEnv("HOME")
      removeDir(home)
    require OcdevDir == home / ".ocdev"
    # Ask the production allocator for a usable block even on a busy host.
    let candidate = reservePort("probe")
    removePort("probe")
    for port in [candidate, getServicePortBase(candidate) + ServicePortsCount - 1]:
      let listener = newSocket()
      defer: listener.close()
      listener.bindAddr(Port(port), "127.0.0.1")
      listener.listen()
      let reserved = reservePort("test")
      check reserved != candidate
      check isPortBlockAvailable(reserved, @[])
      check reserved != port
      check port notin getServicePortBase(reserved) ..< getServicePortBase(reserved) + ServicePortsCount
      let record = "test:" & $reserved & "\n"
      check readFile(PortsFile) == record
      expect ValueError: discard reservePort("test")
      check readFile(PortsFile) == record
      removePort("test")
      check readFile(PortsFile) == ""

suite "Constants":
  test "exit codes have correct values":
    check ord(ecSuccess) == 0
    check ord(ecError) == 1
    check ord(ecPrereq) == 2
    check ord(ecNotFound) == 3
    check ord(ecNotRunning) == 4

  test "port configuration is correct":
    check SshPortStart == 2200
    check ServicePortStart == 2300
    check PortsPerVm == 10
    check ServicePortsCount == 10

suite "Global create configuration":
  test "loads optional user defaults and rejects malformed config":
    let root = createTempDir("ocdev-config-", "")
    defer: removeDir(root)
    let path = root / "config.json"
    check loadCreateConfig(path) == (BaseImage, "")
    check not fileExists(path)
    writeFile(path, "{}")
    check loadCreateConfig(path) == (BaseImage, "")
    writeFile(path, """{"base_image":"images:ubuntu/26.04", "default_base_source":"custom-base/stable"}""")
    check loadCreateConfig(path) == ("images:ubuntu/26.04", "custom-base/stable")
    writeFile(path, """{"default_base_source":""}""")
    check loadCreateConfig(path) == (BaseImage, "")
    for invalid in ["not json", "[]", "null", "{\"base_image\":42}",
        "{\"default_base_source\":null}", "{\"base_image\":\"\"}", "{\"base_image\":\"--help\"}"]:
      writeFile(path, invalid)
      expect CatchableError:
        discard loadCreateConfig(path)
    removeFile(path)
    createDir(path)
    expect IOError:
      discard loadCreateConfig(path)

suite "Port argument parsing":
  test "single port sets both container and host port":
    let result = parsePortArg("8080")
    check result.valid == true
    check result.containerPort == 8080
    check result.hostPort == 8080

  test "colon-separated sets container and host ports":
    let result = parsePortArg("3000:8080")
    check result.valid == true
    check result.containerPort == 3000
    check result.hostPort == 8080

  test "rejects non-numeric port":
    check parsePortArg("abc").valid == false
    check parsePortArg("abc:def").valid == false

  test "rejects zero port":
    check parsePortArg("0").valid == false

  test "rejects port out of range":
    check parsePortArg("65536").valid == false
    check parsePortArg("99999").valid == false

  test "rejects container port out of range":
    check parsePortArg("65536:80").valid == false
    check parsePortArg("0:80").valid == false

  test "rejects host port out of range":
    check parsePortArg("80:65536").valid == false
    check parsePortArg("80:0").valid == false

  test "rejects malformed colon format":
    check parsePortArg("80:90:100").valid == false

  test "accepts boundary ports":
    let low = parsePortArg("1")
    check low.valid == true
    check low.containerPort == 1
    let high = parsePortArg("65535")
    check high.valid == true
    check high.containerPort == 65535

  test "accepts boundary ports with colon format":
    let result = parsePortArg("1:65535")
    check result.valid == true
    check result.containerPort == 1
    check result.hostPort == 65535


suite "Create source resolution":
  test "plain create selects the default image":
    case resolveCreateSource("", "", false)
    of FreshImage(image): check image == BaseImage
    else: fail()

  test "fresh uses the selected image even with an invalid default source":
    case resolveCreateSource("", "", true, "broken/source/path", "images:custom")
    of FreshImage(image): check image == "images:custom"
    else: fail()

  test "configured and explicit live clones have a container":
    for source in [resolveCreateSource("", "", false, "base"),
                   resolveCreateSource("", "base", false, "other/snap")]:
      case source
      of LiveClone(container): check container == "base"
      else: fail()

  test "snapshot defaults and both explicit forms resolve to the same pair":
    for source in [resolveCreateSource("", "", false, "base/ready"),
                   resolveCreateSource("base/ready", "", false, "other"),
                   resolveCreateSource("", "base/ready", false, "other/point")]:
      case source
      of SnapshotClone(container, snapshot):
        check container == "base"
        check snapshot == "ready"
      else: fail()

  test "rejects malformed, conflicting and snapshot-only inputs with their diagnostics":
    for (snap, source, fresh, message) in [
      ("base/snap", "other/snap", false, "Use either --from-snapshot/--fromSnapshot or --from, not both"),
      ("base/snap", "", true, "Use --fresh without --from-snapshot/--fromSnapshot or --from"),
      ("", "123bad", false, "Invalid source container name: Name must start with a letter"),
      ("base", "", false, "Invalid snapshot format. Use container/snapshot (e.g., mycontainer/initial)")]:
      try:
        discard resolveCreateSource(snap, source, fresh)
        fail()
      except ValueError as e:
        check e.msg == message
    for value in ["/snapshot", "container/", "container/snapshot/extra"]:
      try:
        discard resolveCreateSource("", value, false)
        fail()
      except ValueError as e:
        check e.msg == "Invalid clone source. Use: container or container/snapshot"
