## Host-specific Incus devices shared by creation, cloning and archive commands.
import std/[os, osproc, strformat, strutils]
import config, output, ports

func mount(name, path: string, kind = pcDir, readOnly = false): auto =
  (name: name, source: path, guest: "/home/dev/" & path, kind: kind, readOnly: readOnly)

const HostMounts* = [
  mount("host-config", ".config"),
  mount("host-opencode", ".opencode"),
  mount("host-claude", ".claude"),
  mount("host-codex", ".codex"),
  mount("host-omp", ".omp"),
  mount("host-ssh", ".ssh", readOnly = true),
  mount("host-gitconfig", ".gitconfig", pcFile, readOnly = true),
  mount("host-oc-share", ".local/share/opencode"),
  mount("host-oc-state", ".local/state/opencode")
]

func diskDeviceNames*(): seq[string] =
  ## Include missing sources so imports can strip paths from another host.
  for disk in HostMounts: result.add(disk.name)

proc addDiskMounts*(containerName: string): int =
  let home = getHomeDir()
  for disk in HostMounts:
    let source = home / disk.source
    if disk.kind == pcFile:
      if not fileExists(source): continue
    elif not dirExists(source): continue
    let readOnly = if disk.readOnly: " readonly=true" else: ""
    let code = execCmd(fmt"incus config device add {quoteShell(containerName)} {disk.name} disk " &
      fmt"source={quoteShell(source)} path={disk.guest}{readOnly} shift=true")
    if code != 0:
      error("Failed to mount ~/" & disk.source)
      return code

proc deviceExists*(containerName, deviceName: string): bool =
  ## Check if a device exists on a container
  let (output, exitCode) = execCmdEx(fmt"incus config device list {quoteShell(containerName)}")
  if exitCode != 0:
    return false
  for line in output.strip().splitLines():
    if line.strip() == deviceName:
      return true
  return false

proc removeArchiveDevices*(containerName: string, names: openArray[string]) =
  ## Best-effort removal of old host mounts during import.
  for device in names:
    if deviceExists(containerName, device):
      discard execCmd("incus config device remove " & quoteShell(containerName) & " " & quoteShell(device))

const SshProxy = "ssh-proxy"
func serviceProxy(index: int): string = "svc-proxy-" & $index

iterator standardProxies*(sshPort: int): tuple[name: string, host, guest: int] =
  yield (SshProxy, sshPort, 22)
  let base = getServicePortBase(sshPort)
  for i in 0 ..< ServicePortsCount:
    yield (serviceProxy(i), base + i, base + i)

func standardProxyNames*(): seq[string] =
  result = @[SshProxy]
  for i in 0 ..< ServicePortsCount: result.add(serviceProxy(i))

iterator tcpPortRanges*(listen: string): tuple[first, last: int] =
  ## Incus supports a comma-separated mix of ports and inclusive ranges.
  if listen.startsWith("tcp:"):
    for part in listen.split(':')[^1].split(','):
      let limits = part.split('-')
      let first = parseInt(limits[0])
      let last = if limits.len == 2: parseInt(limits[1]) else: first
      if limits.len > 2 or first < 1 or last > 65535 or last < first:
        raise newException(ValueError, "Invalid proxy port metadata")
      yield (first, last)

proc addProxy(containerName, device: string, hostPort, guestPort: int): int =
  execCmd(fmt"incus config device add {quoteShell(containerName)} {device} proxy " &
          fmt"listen=tcp:0.0.0.0:{hostPort} connect=tcp:127.0.0.1:{guestPort} bind=host")

proc addProxyDevices*(containerName: string, sshPort: int): int =
  for proxy in standardProxies(sshPort):
    result = addProxy(containerName, proxy.name, proxy.host, proxy.guest)
    if result != 0:
      if proxy.name == SshProxy: error("Failed to add SSH proxy device")
      else: error(fmt"Failed to add service proxy device {proxy.host - getServicePortBase(sshPort)}")
      return

const
  DynDevicePrefix = "dyn-"
  TcpConnectPrefix = "tcp:127.0.0.1:"

proc getDynamicBindings*(containerName: string): seq[tuple[hostPort, containerPort: int]] =
  ## Get all dynamic port bindings (dyn-* devices) for a container
  var bindings: seq[tuple[hostPort, containerPort: int]] = @[]

  let (deviceList, exitCode) = execCmdEx(fmt"incus config device list {quoteShell(containerName)}")
  if exitCode != 0:
    return bindings

  for line in deviceList.strip().splitLines():
    let deviceName = line.strip()
    if deviceName.startsWith(DynDevicePrefix):
      # Extract host port from device name
      let hostPortStr = deviceName[DynDevicePrefix.len..^1]
      let hostPort = try: parseInt(hostPortStr) except ValueError: -1
      if hostPort < 0:
        warn(fmt"Skipping malformed dynamic binding device: {deviceName}")
        continue
      if hostPort > 0:
        # Get device details to find container port
        let (deviceInfo, _) = execCmdEx(fmt"incus config device get {quoteShell(containerName)} {quoteShell(deviceName)} connect")
        # Format: tcp:127.0.0.1:<port>
        let connectStr = deviceInfo.strip()
        if connectStr.startsWith(TcpConnectPrefix):
          let containerPortStr = connectStr[TcpConnectPrefix.len..^1]
          let containerPort = try: parseInt(containerPortStr) except ValueError: -1
          if containerPort < 0:
            warn(fmt"Skipping malformed container port in {deviceName}: {connectStr}")
            continue
          if containerPort > 0:
            bindings.add((hostPort, containerPort))
        else:
          warn(fmt"Unexpected connect format for {deviceName}: {connectStr}")

  result = bindings

proc getProxyDevices(containerName: string): seq[string] =
  ## Get all local proxy devices on a container.
  ## Cloned containers inherit source proxy devices, including ad-hoc host-* proxies.
  let (deviceList, exitCode) = execCmdEx("incus config device list " & quoteShell(containerName))
  if exitCode != 0:
    return @[]

  for line in deviceList.strip().splitLines():
    let deviceName = line.strip()
    if deviceName.len == 0:
      continue
    let (deviceType, typeExit) = execCmdEx("incus config device get " &
      quoteShell(containerName) & " " & quoteShell(deviceName) & " type 2>/dev/null")
    if typeExit == 0 and deviceType.strip() == "proxy":
      result.add(deviceName)

proc reconfigureProxyDevices*(containerName: string, port: int): int =
  ## Remove inherited proxy devices and add new ones with correct ports.
  ## All local proxy devices must be removed because copied host-* proxies can
  ## conflict with the source container when the clone starts.
  var devicesToRemove = getProxyDevices(containerName)

  # Keep the old name-based fallback for compatibility if Incus cannot report
  # device types for some reason.
  var fallbackDevices = standardProxyNames()
  for binding in getDynamicBindings(containerName):
    fallbackDevices.add("dyn-" & $binding.hostPort)
  for device in fallbackDevices:
    if device notin devicesToRemove:
      devicesToRemove.add(device)

  for device in devicesToRemove:
    if deviceExists(containerName, device):
      let exitCode = execCmd("incus config device remove " & quoteShell(containerName) & " " & quoteShell(device))
      if exitCode != 0:
        error(fmt"Failed to remove device {device}")
        return exitCode

  addProxyDevices(containerName, port)
