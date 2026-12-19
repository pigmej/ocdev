## Command implementations for ocdev
import std/[os, osproc, strutils, strformat, posix, json, tempfiles]
import config, output, container, ports, profile, provision, postinstall

const
  MinPort = 1
  MaxPort = 65535

proc deviceExists(containerName, deviceName: string): bool =
  ## Check if a device exists on a container
  let (output, exitCode) = execCmdEx(fmt"incus config device list {containerName}")
  if exitCode != 0:
    return false
  for line in output.strip().splitLines():
    if line.strip() == deviceName:
      return true
  return false

proc parsePortArg*(portArg: string): tuple[containerPort, hostPort: int, valid: bool, errMsg: string] =
  ## Parse port argument: "PORT" or "CONTAINER_PORT:HOST_PORT"
  ## Returns (containerPort, hostPort, valid, errorMessage)
  if ':' in portArg:
    let parts = portArg.split(':')
    if parts.len != 2:
      return (0, 0, false, "Invalid port format. Use PORT or CONTAINER_PORT:HOST_PORT")
    let containerPort = try: parseInt(parts[0]) except ValueError: 0
    let hostPort = try: parseInt(parts[1]) except ValueError: 0
    if containerPort == 0 or hostPort == 0:
      return (0, 0, false, "Invalid port numbers")
    if containerPort < MinPort or containerPort > MaxPort:
      return (0, 0, false, fmt"Container port must be between {MinPort} and {MaxPort}")
    if hostPort < MinPort or hostPort > MaxPort:
      return (0, 0, false, fmt"Host port must be between {MinPort} and {MaxPort}")
    return (containerPort, hostPort, true, "")
  else:
    let port = try: parseInt(portArg) except ValueError: 0
    if port == 0:
      return (0, 0, false, "Invalid port number")
    if port < MinPort or port > MaxPort:
      return (0, 0, false, fmt"Port must be between {MinPort} and {MaxPort}")
    return (port, port, true, "")

type CreateSource* = object
  case
  of FreshImage: image*: string
  of LiveClone: container*: string
  of SnapshotClone: parent*, snapshot*: string

func resolveCreateSource*(fromSnapshot, `from`: string, fresh: bool,
                          defaultBaseSource = "", image = BaseImage): CreateSource =
  ## Apply explicit flags before the configured defaults, without provider calls.
  if fromSnapshot.len > 0 and `from`.len > 0:
    raise newException(ValueError, "Use either --from-snapshot/--fromSnapshot or --from, not both")
  if fresh and (fromSnapshot.len > 0 or `from`.len > 0):
    raise newException(ValueError, "Use --fresh without --from-snapshot/--fromSnapshot or --from")

  let source =
    if fromSnapshot.len > 0: fromSnapshot
    elif `from`.len > 0: `from`
    else: defaultBaseSource
  if fresh or source.len == 0:
    return FreshImage(image: image)

  let parts = source.split('/')
  if parts.len > 2 or parts[0].len == 0 or (parts.len == 2 and parts[1].len == 0):
    raise newException(ValueError, "Invalid clone source. Use: container or container/snapshot")
  let (valid, msg) = validateName(parts[0])
  if not valid:
    raise newException(ValueError, "Invalid source container name: " & msg)
  if parts.len == 2:
    return SnapshotClone(parent: parts[0], snapshot: parts[1])
  if fromSnapshot.len > 0:
    raise newException(ValueError, "Invalid snapshot format. Use container/snapshot (e.g., mycontainer/initial)")
  LiveClone(container: parts[0])

const
  DynDevicePrefix = "dyn-"
  TcpConnectPrefix = "tcp:127.0.0.1:"

proc getDynamicBindings(containerName: string): seq[tuple[hostPort, containerPort: int]] =
  ## Get all dynamic port bindings (dyn-* devices) for a container
  var bindings: seq[tuple[hostPort, containerPort: int]] = @[]
  
  let (deviceList, exitCode) = execCmdEx(fmt"incus config device list {containerName}")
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
        let (deviceInfo, _) = execCmdEx(fmt"incus config device get {containerName} {deviceName} connect")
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

proc findPortBinding(hostPort: int): string =
  ## Find which container (if any) has a specific host port dynamically bound.
  ## Returns full container name (with prefix) or empty string if not found.
  let (output, exitCode) = execCmdEx("incus list --format csv -c n")
  if exitCode != 0:
    return ""
  let deviceName = fmt"dyn-{hostPort}"
  for line in output.strip().splitLines():
    let containerName = line.strip()
    if not containerName.startsWith(ContainerPrefix):
      continue
    if deviceExists(containerName, deviceName):
      return containerName
  return ""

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

proc reconfigureProxyDevices(containerName: string, port: int): int =
  ## Remove inherited proxy devices and add new ones with correct ports.
  ## All local proxy devices must be removed because copied host-* proxies can
  ## conflict with the source container when the clone starts.
  var devicesToRemove = getProxyDevices(containerName)

  # Keep the old name-based fallback for compatibility if Incus cannot report
  # device types for some reason.
  var fallbackDevices = @["ssh-proxy"]
  for i in 0 ..< ServicePortsCount:
    fallbackDevices.add("svc-proxy-" & $i)
  let dynamicBindings = getDynamicBindings(containerName)
  for binding in dynamicBindings:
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
  
  var exitCode = execCmd(fmt"incus config device add {quoteShell(containerName)} ssh-proxy proxy " &
                         fmt"listen=tcp:0.0.0.0:{port} connect=tcp:127.0.0.1:22 bind=host")
  if exitCode != 0:
    error("Failed to add SSH proxy device")
    return exitCode
  
  let serviceBase = getServicePortBase(port)
  for i in 0 ..< ServicePortsCount:
    let servicePort = serviceBase + i
    exitCode = execCmd(fmt"incus config device add {quoteShell(containerName)} svc-proxy-{i} proxy " &
                       fmt"listen=tcp:0.0.0.0:{servicePort} connect=tcp:127.0.0.1:{servicePort} bind=host")
    if exitCode != 0:
      error(fmt"Failed to add service proxy device {i}")
      return exitCode
  
  result = 0

# --- Fast clone storage helper ---

proc getInstanceRootPool(containerName: string): tuple[pool: string, err: string] =
  ## Return the Incus storage pool used by the instance root disk.
  let queryPath = "/1.0/instances/" & containerName & "?recursion=1"
  let (output, exitCode) = execCmdEx("incus query " & quoteShell(queryPath) & " 2>/dev/null")
  if exitCode != 0:
    return ("", fmt"Unable to inspect source container storage for '{containerName}'")

  try:
    let data = parseJson(output)
    if data.kind != JObject or not data.hasKey("expanded_devices"):
      return ("", fmt"Unable to inspect root disk for '{containerName}'")
    let devices = data["expanded_devices"]
    if devices.kind != JObject or not devices.hasKey("root"):
      return ("", fmt"Unable to inspect root disk for '{containerName}'")
    let root = devices["root"]
    if root.kind != JObject or not root.hasKey("pool"):
      return ("", fmt"Unable to inspect root storage pool for '{containerName}'")
    let pool = root["pool"].getStr()
    if pool.len == 0:
      return ("", fmt"Unable to inspect root storage pool for '{containerName}'")
    return (pool, "")
  except CatchableError as e:
    return ("", "Unable to parse Incus instance metadata: " & e.msg)

proc getStorageDriver(pool: string): tuple[driver: string, err: string] =
  ## Return the Incus storage driver for a pool.
  let queryPath = "/1.0/storage-pools/" & pool
  let (output, exitCode) = execCmdEx("incus query " & quoteShell(queryPath) & " 2>/dev/null")
  if exitCode != 0:
    return ("", fmt"Unable to inspect Incus storage pool '{pool}'")

  try:
    let data = parseJson(output)
    if data.kind != JObject or not data.hasKey("driver"):
      return ("", fmt"Unable to inspect Incus storage driver for pool '{pool}'")
    let driver = data["driver"].getStr()
    if driver.len == 0:
      return ("", fmt"Unable to inspect Incus storage driver for pool '{pool}'")
    return (driver, "")
  except CatchableError as e:
    return ("", "Unable to parse Incus storage metadata: " & e.msg)

proc checkFastCloneStorage(sourceContainerName, sourceDisplay: string): tuple[ok: bool, err: string] =
  ## Fail fast on storage backends where Incus snapshot/container copies are deep copies.
  let (pool, poolErr) = getInstanceRootPool(sourceContainerName)
  if poolErr.len > 0:
    return (false, poolErr)

  let (driver, driverErr) = getStorageDriver(pool)
  if driverErr.len > 0:
    return (false, driverErr)

  if driver == "dir":
    return (false,
      fmt"Fast clone unavailable for '{sourceDisplay}': Incus pool '{pool}' uses driver 'dir', " &
      "which performs a full filesystem copy. Move the base container to a CoW pool " &
      "(btrfs, zfs, lvm, or ceph) and retry so ocdev create returns quickly.")

  return (true, "")

# --- Container cleanup helper ---

type
  ContainerCleanup* = object
    ## Tracks whether a container needs cleanup on failure
    containerName: string
    needed: bool

proc initCleanup(containerName: string): ContainerCleanup =
  ## Initialize cleanup tracker for a container
  ContainerCleanup(containerName: containerName, needed: true)

proc run(c: var ContainerCleanup) =
  ## Execute cleanup if needed (delete the container)
  if c.needed:
    warn("Cleaning up failed container...")
    discard execCmd("incus delete --force " & quoteShell(c.containerName) & " 2>/dev/null")
    # The creator's deferred cleanup is the sole owner of reservation release.
    # Releasing here as well can erase a new creator's allocation on the second pass.

proc cancel(c: var ContainerCleanup) =
  ## Mark cleanup as no longer needed (success path)
  c.needed = false

# --- Port allocation helper ---

proc confirmedAbsent(name: string): bool =
  ## Backend failures are unknown, not proof that a reservation is unused.
  let (raw, code) = execCmdEx("incus list --format=json 2>/dev/null")
  if code != 0: return false
  try:
    let items = parseJson(raw)
    if items.kind != JArray: return false
    for item in items:
      if item.kind != JObject or not item.hasKey("name") or item["name"].kind != JString: return false
      if item["name"].getStr() == ContainerPrefix & name: return false
    return true
  except CatchableError: return false

proc allocatePortSafe(name: string): tuple[port: int, err: string] =
  ## Include stopped instances' proxy reservations as well as live listeners.
  try:
    let (raw, code) = execCmdEx("incus list --format=json 2>/dev/null")
    if code != 0: return (0, "Unable to inspect existing port bindings")
    let instances = parseJson(raw)
    if instances.kind != JArray: return (0, "Invalid instance metadata")
    var blocked: seq[int] = @[]
    for item in instances:
      if item.kind != JObject: return (0, "Invalid instance metadata")
      let devices = if item.hasKey("expanded_devices"): item["expanded_devices"]
                    elif item.hasKey("devices"): item["devices"] else: newJObject()
      if devices.kind != JObject: return (0, "Invalid instance devices")
      for _, device in devices:
        if device.kind != JObject: return (0, "Invalid instance device")
        if device.getOrDefault("type").getStr() != "proxy": continue
        let listen = device.getOrDefault("listen").getStr()
        if not listen.startsWith("tcp:"): continue
        for part in listen.split(':')[^1].split(','):
          let limits = part.split('-')
          let first = parseInt(limits[0])
          let last = if limits.len == 2: parseInt(limits[1]) else: first
          if limits.len > 2 or first < 1 or last > 65535 or last < first:
            return (0, "Invalid proxy port metadata")
          for port in first .. last: blocked.add(port)
    return (reservePort(name, blocked), "")
  except CatchableError:
    return (0, "Failed to reserve ports; inspect allocations and Incus metadata before retrying")

# --- Post-create script helper ---

proc runPostCreateScript(containerName, name, scriptPath: string): bool =
  ## Push and run post-create script as dev user
  ## Returns true on success, false on failure (logs warnings)
  let pushExit = execCmd("incus file push " & quoteShell(scriptPath) & " " & quoteShell(containerName & "/tmp/ocdev-post-create.sh"))
  if pushExit != 0:
    warn("Failed to push post-create script")
    return false
  
  let chmodExit = execCmd(fmt"incus exec {containerName} -- chmod +x /tmp/ocdev-post-create.sh")
  if chmodExit != 0:
    warn("Failed to set script permissions")
    return false
  
  let exitCode = execCmd(fmt"incus exec {containerName} -- su - dev -c /tmp/ocdev-post-create.sh")
  if exitCode == 0:
    discard execCmd(fmt"incus exec {containerName} -- rm -f /tmp/ocdev-post-create.sh")
    return true
  else:
    warn("Post-create script failed (container kept for debugging)")
    warn("Script left at /tmp/ocdev-post-create.sh inside container")
    warn(fmt"Debug with: ocdev shell {name}")
    return false

# --- Proxy device helper ---

proc addProxyDevices(containerName: string, sshPort: int): int =
  ## Add SSH and service proxy devices to container
  ## Returns 0 on success, non-zero on failure
  var exitCode = execCmd(fmt"incus config device add {containerName} ssh-proxy proxy " &
                         fmt"listen=tcp:0.0.0.0:{sshPort} connect=tcp:127.0.0.1:22 bind=host")
  if exitCode != 0:
    error("Failed to add SSH proxy device")
    return exitCode
  
  let serviceBase = getServicePortBase(sshPort)
  for i in 0 ..< ServicePortsCount:
    let servicePort = serviceBase + i
    exitCode = execCmd(fmt"incus config device add {containerName} svc-proxy-{i} proxy " &
                       fmt"listen=tcp:0.0.0.0:{servicePort} connect=tcp:127.0.0.1:{servicePort} bind=host")
    if exitCode != 0:
      error(fmt"Failed to add service proxy device {i}")
      return exitCode
  
  result = 0

# --- Disk mount helper ---

proc addDiskMounts(containerName: string): int =
  ## Add host directory disk mounts to container
  ## Returns 0 on success, non-zero on failure
  let homeDir = getHomeDir()
  
  if dirExists(homeDir / ".config"):
    let exitCode = execCmd(fmt"incus config device add {containerName} host-config disk " &
                           fmt"source={homeDir}/.config path=/home/dev/.config shift=true")
    if exitCode != 0:
      error("Failed to mount ~/.config")
      return exitCode
  
  if dirExists(homeDir / ".opencode"):
    let exitCode = execCmd(fmt"incus config device add {containerName} host-opencode disk " &
                           fmt"source={homeDir}/.opencode path=/home/dev/.opencode shift=true")
    if exitCode != 0:
      error("Failed to mount ~/.opencode")
      return exitCode

  if dirExists(homeDir / ".claude"):
    let exitCode = execCmd(fmt"incus config device add {containerName} host-claude disk " &
                           fmt"source={homeDir}/.claude path=/home/dev/.claude shift=true")
    if exitCode != 0:
      error("Failed to mount ~/.claude")
      return exitCode

  if dirExists(homeDir / ".codex"):
    let exitCode = execCmd(fmt"incus config device add {containerName} host-codex disk " &
                           fmt"source={homeDir}/.codex path=/home/dev/.codex shift=true")
    if exitCode != 0:
      error("Failed to mount ~/.codex")
      return exitCode

  if dirExists(homeDir / ".omp"):
    let exitCode = execCmd(fmt"incus config device add {containerName} host-omp disk " &
                           fmt"source={homeDir}/.omp path=/home/dev/.omp shift=true")
    if exitCode != 0:
      error("Failed to mount ~/.omp")
      return exitCode
  
  if dirExists(homeDir / ".ssh"):
    let exitCode = execCmd(fmt"incus config device add {containerName} host-ssh disk " &
                           fmt"source={homeDir}/.ssh path=/home/dev/.ssh readonly=true shift=true")
    if exitCode != 0:
      error("Failed to mount ~/.ssh")
      return exitCode
  
  if fileExists(homeDir / ".gitconfig"):
    let exitCode = execCmd(fmt"incus config device add {containerName} host-gitconfig disk " &
                           fmt"source={homeDir}/.gitconfig path=/home/dev/.gitconfig readonly=true shift=true")
    if exitCode != 0:
      error("Failed to mount ~/.gitconfig")
      return exitCode
  
  if dirExists(homeDir / ".local" / "share" / "opencode"):
    let exitCode = execCmd(fmt"incus config device add {containerName} host-oc-share disk " &
                           fmt"source={homeDir}/.local/share/opencode path=/home/dev/.local/share/opencode shift=true")
    if exitCode != 0:
      error("Failed to mount ~/.local/share/opencode")
      return exitCode
  
  if dirExists(homeDir / ".local" / "state" / "opencode"):
    let exitCode = execCmd(fmt"incus config device add {containerName} host-oc-state disk " &
                           fmt"source={homeDir}/.local/state/opencode path=/home/dev/.local/state/opencode shift=true")
    if exitCode != 0:
      error("Failed to mount ~/.local/state/opencode")
      return exitCode
  
  result = 0

proc checkPrerequisites(initialize = true): int =
  ## Check incus command and group membership
  let (_, exitCode) = execCmdEx("command -v incus")
  if exitCode != 0:
    error("incus not found. Please install Incus.")
    return ord(ecPrereq)
  
  let (groups, _) = execCmdEx("groups")
  if "incus-admin" notin groups:
    error("User not in incus-admin group.")
    return ord(ecPrereq)
  
  # Read-only commands do not initialize local state.
  if initialize:
    createDir(OcdevDir)
    # The allocator creates the port file under its lock; eager initialization
    # here could truncate another process's first reservation.
  
  result = ord(ecSuccess)

proc createClone(name, postCreate, sourceContainer, sourceDisplay, cloneFailure: string): int =
  let containerName = ContainerPrefix & name
  # Check destination doesn't exist
  if containerExists(name):
    error("Container '" & name & "' already exists")
    return ord(ecError)

  let sourceFullName = ContainerPrefix & sourceContainer
  let sourceRef = ContainerPrefix & sourceDisplay
  let (fastCloneOk, fastCloneErr) = checkFastCloneStorage(sourceFullName, sourceDisplay)
  if not fastCloneOk:
    error(fastCloneErr)
    return ord(ecError)

  # Allocate port
  let (port, portErr) = allocatePortSafe(name)
  if portErr.len > 0:
    error(portErr)
    return ord(ecError)
  var keepPort = false
  defer:
    if not keepPort and confirmedAbsent(name): removePort(name)

  var cleanup = initCleanup(containerName)

  info(fmt"Cloning container from {sourceDisplay}...")

  var exitCode = execCmd("incus copy " & quoteShell(sourceRef) & " " & quoteShell(containerName))
  if exitCode != 0:
    error(cloneFailure)
    # A failed copy does not prove ownership of an instance with this name.
    return ord(ecError)

  # Reconfigure proxy devices with new ports
  info(fmt"Configuring ports (SSH: {port})...")
  exitCode = reconfigureProxyDevices(containerName, port)
  if exitCode != 0:
    cleanup.run()
    return ord(ecError)

  # Start container
  info("Starting container...")
  exitCode = execCmd("incus start " & quoteShell(containerName))
  if exitCode != 0:
    error("Failed to start container")
    cleanup.run()
    return ord(ecError)

  # A failed user hook keeps the container and its reserved ports for debugging.
  cleanup.cancel()
  keepPort = true
  if postCreate.len > 0:
    info("Running post-create script...")
    if not runPostCreateScript(containerName, name, postCreate):
      return ord(ecError)

  let serviceBase = getServicePortBase(port)
  let serviceEnd = serviceBase + ServicePortsCount - 1
  success(fmt"Container '{name}' created from {sourceDisplay} (SSH: {port}, Services: {serviceBase}-{serviceEnd})")
  return ord(ecSuccess)

proc createFresh(name, postCreate, image: string): int =
  let containerName = ContainerPrefix & name
  # Check container doesn't already exist
  if containerExists(name):
    error("Container '" & name & "' already exists")
    return ord(ecError)
  
  # Ensure profile exists
  ensureProfile()
  
  # Allocate port
  let (port, portErr) = allocatePortSafe(name)
  if portErr.len > 0:
    error(portErr)
    return ord(ecError)
  var keepPort = false
  defer:
    if not keepPort and confirmedAbsent(name): removePort(name)
  
  var cleanup = initCleanup(containerName)
  
  info(fmt"Creating fresh container '{name}' from {image} with SSH port {port}...")
  
  # Launch container
  var exitCode = execCmd("incus launch " & quoteShell(image) & " " & containerName &
                         " --profile default --profile " & ProfileName)
  if exitCode != 0:
    error("Failed to launch container")
    return ord(ecError)
  
  # Add proxy devices (SSH + service ports)
  let serviceBase = getServicePortBase(port)
  info(fmt"Configuring ports (SSH: {port}, Services: {serviceBase}-{serviceBase + ServicePortsCount - 1})...")
  exitCode = addProxyDevices(containerName, port)
  if exitCode != 0:
    cleanup.run()
    return ord(ecError)
  
  # Run provisioning script
  info("Provisioning container (this may take a few minutes)...")
  let hostUid = getuid().int
  let provisionScript = getProvisionScript(hostUid)
  
  # Write script to temp file, push to container, execute
  let (provisionFile, tmpFile) = createTempFile("ocdev-provision-", ".sh")
  provisionFile.write(provisionScript)
  provisionFile.close()
  defer: removeFile(tmpFile)
  
  let pushExit = execCmd("incus file push " & quoteShell(tmpFile) & " " & quoteShell(containerName & "/tmp/provision.sh"))
  if pushExit != 0:
    error("Failed to push provisioning script")
    cleanup.run()
    return ord(ecError)
  
  exitCode = execCmd(fmt"incus exec {containerName} -- bash /tmp/provision.sh")
  discard execCmd(fmt"incus exec {containerName} -- rm -f /tmp/provision.sh")
  
  if exitCode != 0:
    error("Provisioning failed")
    cleanup.run()
    return ord(ecError)
  
  # Run default post-install script as dev user
  info("Installing dev tools (uv, nvm, opencode)...")
  let (postFile, postInstallTmp) = createTempFile("ocdev-postinstall-", ".sh")
  postFile.write(PostInstallScript)
  postFile.close()
  defer: removeFile(postInstallTmp)
  
  let postInstallPush = execCmd("incus file push " & quoteShell(postInstallTmp) & " " & quoteShell(containerName & "/tmp/postinstall.sh"))
  if postInstallPush != 0:
    warn("Failed to push post-install script, skipping dev tools...")
  else:
    discard execCmd(fmt"incus exec {containerName} -- chmod +x /tmp/postinstall.sh")
    let postInstallExit = execCmd(fmt"incus exec {containerName} -- su - dev -c /tmp/postinstall.sh")
    discard execCmd(fmt"incus exec {containerName} -- rm -f /tmp/postinstall.sh")
    
    if postInstallExit != 0:
      warn("Default post-install completed with warnings (continuing...)")
  
  # Add disk devices (after provisioning so /home/dev is owned by dev user)
  info("Configuring disk mounts...")
  exitCode = addDiskMounts(containerName)
  if exitCode != 0:
    cleanup.run()
    return ord(ecError)
  
  # A failed user hook keeps the container and its reserved ports for debugging.
  cleanup.cancel()
  keepPort = true
  if postCreate.len > 0:
    info("Running post-create script...")
    if not runPostCreateScript(containerName, name, postCreate):
      return ord(ecError)
  
  let serviceEnd = serviceBase + ServicePortsCount - 1
  success(fmt"Container '{name}' created (SSH: {port}, Services: {serviceBase}-{serviceEnd})")
  result = ord(ecSuccess)

proc checkSourceContainer(source: string): bool =
  result = containerExists(source)
  if not result:
    error(fmt"Source container '{source}' not found")

proc cmdCreate*(name: string, postCreate = "", fromSnapshot = "", `from` = "", fresh = false): int =
  ## Create a new development container
  ##
  ## Creates an Incus container with:
  ## - SSH access on allocated port (2200, 2210, 2220, ...)
  ## - Service ports (10 ports starting at corresponding 2300+)
  ## - Host directory mounts (~/.config, ~/.opencode, ~/.claude, ~/.codex, ~/.omp, ~/.ssh, ~/.gitconfig)
  ## - Docker-in-container support
  ## - Dev user with matching UID and passwordless sudo

  let createConfig = try:
    loadCreateConfig()
  except CatchableError:
    error("Invalid or unreadable " & (getOcdevDir() / "config.json") &
      "; expected a JSON object with string base_image/default_base_source settings")
    return ord(ecError)

  # Check prerequisites
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq

  # Validate name
  let (valid, msg) = validateName(name)
  if not valid:
    error("Invalid name: " & msg)
    return ord(ecError)

  # Check post-create script if provided
  if postCreate.len > 0:
    if not fileExists(postCreate):
      error("Post-create script not found: " & postCreate)
      return ord(ecError)
    let perms = getFilePermissions(postCreate)
    if fpUserRead notin perms:
      error("Post-create script not readable: " & postCreate)
      return ord(ecError)

  let source = try:
    resolveCreateSource(fromSnapshot, `from`, fresh, createConfig.defaultBaseSource, createConfig.baseImage)
  except ValueError as e:
    error(e.msg)
    return ord(ecError)

  case source
  of FreshImage(image):
    createFresh(name, postCreate, image)
  of LiveClone(container):
    if not checkSourceContainer(container): return ord(ecNotFound)
    if containerRunning(container):
      warn("Source container is running. Clone will proceed while the source stays running, but in-flight filesystem changes may not be fully consistent.")
    createClone(name, postCreate, container, container, "Failed to clone from container")
  of SnapshotClone(container, snapshot):
    if not checkSourceContainer(container): return ord(ecNotFound)
    if not snapshotExists(container, snapshot):
      error(fmt"Snapshot '{snapshot}' not found on container '{container}'")
      return ord(ecNotFound)
    createClone(name, postCreate, container, container & "/" & snapshot, "Failed to clone from snapshot")

proc listJson(): int =
  ## Project Incus metadata onto a small, stable public schema.
  let prereq = checkPrerequisites(initialize = false)
  if prereq != 0:
    return prereq

  # Discard Incus diagnostics so warnings cannot corrupt JSON or expose config.
  # Query failures receive a generic diagnostic below.
  let (output, exitCode) = execCmdEx(
    "incus list --format=json " & ContainerPrefix & " 2>/dev/null")
  if exitCode != 0:
    error("Failed to list containers")
    return ord(ecError)

  try:
    let instances = parseJson(output)
    if instances.kind != JArray:
      raise newException(ValueError, "Expected an array")
    var rows = newJArray()
    for item in instances:
      if item.kind != JObject or not item.hasKey("name") or
          item["name"].kind != JString:
        raise newException(ValueError, "Invalid instance name")
      let instance = item["name"].getStr()
      if not instance.startsWith(ContainerPrefix):
        continue
      let name = instance[ContainerPrefix.len .. ^1]
      if name.len == 0 or not item.hasKey("status") or
          item["status"].kind != JString or item["status"].getStr().len == 0:
        raise newException(ValueError, "Invalid instance metadata")
      var uuid = newJNull()
      if item.hasKey("config") and item["config"].kind != JNull:
        let cfg = item["config"]
        if cfg.kind != JObject:
          raise newException(ValueError, "Invalid instance config")
        if cfg.hasKey("volatile.uuid") and cfg["volatile.uuid"].kind != JNull:
          if cfg["volatile.uuid"].kind != JString:
            raise newException(ValueError, "Invalid instance UUID")
          if cfg["volatile.uuid"].getStr().len > 0:
            uuid = cfg["volatile.uuid"]
      let port = getPort(name)
      var row = %*{"name": name, "instance": instance,
        "status": item["status"].getStr()}
      row["uuid"] = uuid
      row["ssh_port"] = if port > 0: %port else: newJNull()
      rows.add(row)
    echo $rows
    return ord(ecSuccess)
  except CatchableError:
    # Do not include parser diagnostics, which may quote private config values.
    error("Failed to read container metadata or port allocations")
    return ord(ecError)

proc cmdList*(json = false): int =
  ## List all ocdev containers with status and SSH port
  if json:
    return listJson()
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq
  
  let (output, exitCode) = execCmdEx("incus list --format=csv -c n,s " & ContainerPrefix & " 2>&1")
  
  if exitCode != 0 and "No container" notin output:
    error("Failed to list containers: " & output)
    return ord(ecError)
  
  echo "NAME".alignLeft(20) & " " & "STATUS".alignLeft(10) & " SSH PORT"
  
  for line in output.strip().splitLines():
    if line.len == 0:
      continue
    let parts = line.split(',')
    if parts.len >= 2:
      let containerName = parts[0]
      let status = parts[1]
      let name = containerName.replace(ContainerPrefix, "")
      let port = getPort(name)
      let portStr = if port > 0: $port else: "N/A"
      echo name.alignLeft(20) & " " & status.alignLeft(10) & " " & portStr
  
  result = ord(ecSuccess)

proc cmdStart*(name: string): int =
  ## Start a stopped container
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq
  
  if not containerExists(name):
    error(fmt"Container '{name}' not found")
    return ord(ecNotFound)
  
  if containerRunning(name):
    info(fmt"Container '{name}' is already running")
    return ord(ecSuccess)
  
  let containerName = ContainerPrefix & name
  let exitCode = execCmd("incus start " & containerName)
  if exitCode != 0:
    error("Failed to start container")
    return ord(ecError)
  
  success(fmt"Container '{name}' started")
  result = ord(ecSuccess)

proc cmdStop*(name: string): int =
  ## Stop a running container
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq
  
  if not containerExists(name):
    error(fmt"Container '{name}' not found")
    return ord(ecNotFound)
  
  if not containerRunning(name):
    info(fmt"Container '{name}' is already stopped")
    return ord(ecSuccess)
  
  let containerName = ContainerPrefix & name
  let exitCode = execCmd("incus stop " & containerName)
  if exitCode != 0:
    error("Failed to stop container")
    return ord(ecError)
  
  success(fmt"Container '{name}' stopped")
  result = ord(ecSuccess)

proc cmdShell*(name: string): int =
  ## Open interactive shell in container as dev user
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq
  
  if not containerExists(name):
    error(fmt"Container '{name}' not found")
    return ord(ecNotFound)
  
  if not containerRunning(name):
    error(fmt"Container '{name}' is not running. Use 'ocdev start {name}' first.")
    return ord(ecNotRunning)
  
  let containerName = ContainerPrefix & name
  # Use execCmd which inherits TTY for interactive shell
  result = execCmd("incus exec " & containerName & " -- su --login dev")

proc cmdSsh*(name: string): int =
  ## Display SSH connection info for container
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq
  
  if not containerExists(name):
    error(fmt"Container '{name}' not found")
    return ord(ecNotFound)
  
  let port = getPort(name)
  if port == 0:
    error(fmt"No SSH port found for '{name}'")
    return ord(ecError)
  
  let serviceBase = getServicePortBase(port)
  let serviceEnd = serviceBase + ServicePortsCount - 1
  
  echo "SSH:"
  echo fmt"  ssh -p {port} dev@localhost"
  echo ""
  echo "Service ports:"
  echo fmt"  {serviceBase}-{serviceEnd} -> container {serviceBase}-{serviceEnd}"
  echo ""
  echo "SSH config (~/.ssh/config):"
  echo ""
  echo fmt"Host {name}"
  echo "    HostName localhost"
  echo fmt"    Port {port}"
  echo "    User dev"
  
  result = ord(ecSuccess)

proc cmdDelete*(name: string): int =
  ## Delete a container and free its port allocation
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq
  
  if not containerExists(name):
    error(fmt"Container '{name}' not found")
    return ord(ecNotFound)
  
  let containerName = ContainerPrefix & name
  
  # Stop if running
  if containerRunning(name):
    info("Stopping container...")
    discard execCmd("incus stop " & containerName)
  
  # Delete container
  let exitCode = execCmd("incus delete " & containerName)
  if exitCode != 0:
    error("Failed to delete container")
    return ord(ecError)
  
  # Remove port allocation
  removePort(name)
  
  success(fmt"Container '{name}' deleted")
  result = ord(ecSuccess)

proc cmdPorts*(): int =
  ## List all port allocations with container status
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq
  
  echo "NAME".alignLeft(20) & " " & "SSH".alignLeft(8) & " " & "SERVICES".alignLeft(15) & " STATUS"
  
  # Use shared lock for consistent read
  withLock[void](exclusive = false) do ():
    if not fileExists(PortsFile):
      return
    
    for line in lines(PortsFile):
      let parts = line.strip().split(':')
      if parts.len < 2:
        continue
      
      let name = parts[0]
      let port = try: parseInt(parts[1]) except ValueError: 0
      if port == 0:
        continue
      
      var status: string
      
      if not containerExists(name):
        status = "DELETED"
      elif containerRunning(name):
        status = "RUNNING"
      else:
        status = "STOPPED"
      
      let serviceBase = getServicePortBase(port)
      let serviceEnd = serviceBase + ServicePortsCount - 1
      let services = fmt"{serviceBase}-{serviceEnd}"
      
      echo name.alignLeft(20) & " " & ($port).alignLeft(8) & " " & services.alignLeft(15) & " " & status
  
  result = ord(ecSuccess)

proc cmdBind*(name: string, port = "", list = false): int =
  ## Bind a container port to the host, or list current bindings
  ##
  ## Examples:
  ##   ocdev bind myvm 5173           # Bind host:5173 -> container:5173
  ##   ocdev bind myvm 3000:8080      # Bind host:8080 -> container:3000
  ##   ocdev bind myvm --list         # List current dynamic bindings
  
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq
  
  if not containerExists(name):
    error(fmt"Container '{name}' not found")
    return ord(ecNotFound)
  
  let containerName = ContainerPrefix & name
  
  # List mode
  if list:
    let bindings = getDynamicBindings(containerName)
    if bindings.len == 0:
      info("No dynamic port bindings")
      return ord(ecSuccess)
    
    echo "HOST".alignLeft(10) & " CONTAINER"
    for binding in bindings:
      echo ($binding.hostPort).alignLeft(10) & " " & $binding.containerPort
    return ord(ecSuccess)
  
  # Bind mode - port argument required
  if port.len == 0:
    error("Port argument required (or use --list)")
    return ord(ecError)
  
  let (containerPort, hostPort, valid, errMsg) = parsePortArg(port)
  if not valid:
    error(errMsg)
    return ord(ecError)
  
  let deviceName = fmt"dyn-{hostPort}"
  
  # Check if already bound
  if deviceExists(containerName, deviceName):
    error(fmt"Port {hostPort} is already bound to this container")
    return ord(ecError)
  
  # Add proxy device
  let exitCode = execCmd(fmt"incus config device add {containerName} {deviceName} proxy " &
                         fmt"listen=tcp:0.0.0.0:{hostPort} connect=tcp:127.0.0.1:{containerPort} bind=host")
  if exitCode != 0:
    error(fmt"Failed to bind port {hostPort}")
    return ord(ecError)
  
  if containerPort == hostPort:
    success(fmt"Bound port {hostPort}")
  else:
    success(fmt"Bound host:{hostPort} -> container:{containerPort}")
  
  result = ord(ecSuccess)

proc cmdUnbind*(name: string, port: int): int =
  ## Remove a port binding from a container
  ##
  ## Examples:
  ##   ocdev unbind myvm 5173         # Remove binding on host port 5173
  
  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq
  
  if not containerExists(name):
    error(fmt"Container '{name}' not found")
    return ord(ecNotFound)
  
  # Validate port range
  if port < MinPort or port > MaxPort:
    error(fmt"Port must be between {MinPort} and {MaxPort}")
    return ord(ecError)
  
  let containerName = ContainerPrefix & name
  let deviceName = fmt"dyn-{port}"
  
  # Check if binding exists
  if not deviceExists(containerName, deviceName):
    error(fmt"Port {port} is not bound to this container")
    return ord(ecError)
  
  # Remove proxy device
  let exitCode = execCmd(fmt"incus config device remove {containerName} {deviceName}")
  if exitCode != 0:
    error(fmt"Failed to unbind port {port}")
    return ord(ecError)
  
  success(fmt"Unbound port {port}")
  result = ord(ecSuccess)

proc rebindPort(name, port, pinnedOwner: string; discoverOwner: bool): int =
  ## Rebind a port to a different container, unbinding from the current owner first
  ##
  ## If the port is already bound to another container, it will be unbound first.
  ## If the port is not bound anywhere, it will simply be bound to the target.
  ##
  ## Examples:
  ##   ocdev rebind myvm 5173           # Move binding of port 5173 to myvm
  ##   ocdev rebind myvm 3000:8080      # Move host:8080 -> container:3000 to myvm

  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq

  # Validate name before using in shell commands
  let (nameValid, nameMsg) = validateName(name)
  if not nameValid:
    error("Invalid name: " & nameMsg)
    return ord(ecError)

  if not containerExists(name):
    error(fmt"Container '{name}' not found")
    return ord(ecNotFound)

  let (containerPort, hostPort, valid, errMsg) = parsePortArg(port)
  if not valid:
    error(errMsg)
    return ord(ecError)

  let targetContainerName = ContainerPrefix & name
  let deviceName = fmt"dyn-{hostPort}"

  # Check if already bound to the target container
  if deviceExists(targetContainerName, deviceName):
    info(fmt"Port {hostPort} is already bound to '{name}'")
    return ord(ecSuccess)

  # Find which container currently has this port bound
  # Guarded callers supply the owner they locked and revalidated. Do not
  # rediscover another owner here and mutate it without holding its lock.
  let currentOwner = if discoverOwner: findPortBinding(hostPort) else: pinnedOwner

  if currentOwner.len > 0:
    # Unbind from current owner
    let shortName = currentOwner[ContainerPrefix.len..^1]
    info(fmt"Unbinding port {hostPort} from '{shortName}'")
    let unbindCode = execCmd(fmt"incus config device remove {currentOwner} {deviceName}")
    if unbindCode != 0:
      error(fmt"Failed to unbind port {hostPort} from '{shortName}'")
      return ord(ecError)

  # Bind to target container
  # NOTE: Listens on 0.0.0.0 (all interfaces) to match cmdBind behavior.
  # If the host is exposed to untrusted networks, consider restricting to 127.0.0.1.
  let exitCode = execCmd(fmt"incus config device add {targetContainerName} {deviceName} proxy " &
                         fmt"listen=tcp:0.0.0.0:{hostPort} connect=tcp:127.0.0.1:{containerPort} bind=host")
  if exitCode != 0:
    error(fmt"Failed to bind port {hostPort} to '{name}'")
    return ord(ecError)

  if currentOwner.len > 0:
    let shortName = currentOwner[ContainerPrefix.len..^1]
    if containerPort == hostPort:
      success(fmt"Rebound port {hostPort} from '{shortName}' to '{name}'")
    else:
      success(fmt"Rebound host:{hostPort} -> container:{containerPort} from '{shortName}' to '{name}'")
  else:
    if containerPort == hostPort:
      success(fmt"Bound port {hostPort} to '{name}'")
    else:
      success(fmt"Bound host:{hostPort} -> container:{containerPort} to '{name}'")

  result = ord(ecSuccess)

proc cmdRebind*(name: string, port: string): int =
  ## Move a host-port binding to another container.
  rebindPort(name, port, "", discoverOwner = true)

proc cmdRebindFrom*(name, port, owner: string): int =
  ## Internal adapter: caller holds endpoint locks and has revalidated owner.
  if owner.len > 0 and
      (not owner.startsWith(ContainerPrefix) or not validateName(owner[ContainerPrefix.len .. ^1]).valid):
    return ord(ecError)
  rebindPort(name, port, owner, discoverOwner = false)

proc cmdExport*(name: string, output = ""): int =
  ## Export a container as a portable tarball
  ##
  ## Creates a full backup of the container using 'incus export'.
  ## The resulting file can be transferred to another server and
  ## imported with 'ocdev import'.
  ##
  ## Works on both running and stopped containers. For maximum
  ## consistency, stop the container first, but for dev environments
  ## exporting while running is fine.
  ##
  ## Examples:
  ##   ocdev export myvm
  ##   ocdev export myvm --output /tmp/myvm.tar.gz

  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq

  # Validate name
  let (valid, msg) = validateName(name)
  if not valid:
    error("Invalid name: " & msg)
    return ord(ecError)

  if not containerExists(name):
    error(fmt"Container '{name}' not found")
    return ord(ecNotFound)

  if containerRunning(name):
    warn("Container is running. Export will proceed but filesystem may not be fully consistent.")

  let containerName = ContainerPrefix & name

  # Determine output path
  let outputPath = if output.len > 0: output
                   else: getCurrentDir() / fmt"{name}.tar.gz"

  # Temporarily remove host-specific devices (disk mounts, proxy ports)
  # so the backup doesn't contain paths/ports tied to this host.
  # We'll restore them after export.
  let diskDevices = @["host-config", "host-opencode", "host-claude", "host-codex", "host-omp", "host-ssh",
                      "host-gitconfig", "host-oc-share", "host-oc-state"]
  let proxyDevices = @["ssh-proxy", "svc-proxy-0", "svc-proxy-1",
                       "svc-proxy-2", "svc-proxy-3", "svc-proxy-4",
                       "svc-proxy-5", "svc-proxy-6", "svc-proxy-7",
                       "svc-proxy-8", "svc-proxy-9"]

  info("Stripping host-specific devices before export...")
  for device in diskDevices & proxyDevices:
    if deviceExists(containerName, device):
      discard execCmd(fmt"incus config device remove {containerName} {device}")

  # Export container (full backup including rootfs, without host-specific devices)
  info(fmt"Exporting container '{name}'...")
  let exitCode = execCmd(fmt"incus export {containerName} {quoteShell(outputPath)} --instance-only")

  # Restore devices regardless of export result
  info("Restoring host-specific devices...")
  let port = getPort(name)
  if port > 0:
    if addProxyDevices(containerName, port) != 0:
      warn("Failed to restore some proxy devices")
  if addDiskMounts(containerName) != 0:
    warn("Failed to restore some disk mounts")

  if exitCode != 0:
    error("Failed to export container")
    return ord(ecError)

  success(fmt"Exported '{name}' to {outputPath}")
  info("Transfer this file to another server and use 'ocdev import' to restore.")
  result = ord(ecSuccess)

proc cmdImport*(name: string, file: string): int =
  ## Import a container from an exported tarball
  ##
  ## Imports the tarball using 'incus import' which preserves the full
  ## container filesystem. Then reconfigures ports and disk mounts for
  ## the new host.
  ##
  ## Examples:
  ##   ocdev import myvm --file /tmp/myvm.tar.gz

  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq

  # Validate name
  let (valid, msg) = validateName(name)
  if not valid:
    error("Invalid name: " & msg)
    return ord(ecError)

  # Check file exists
  if not fileExists(file):
    error(fmt"File not found: {file}")
    return ord(ecError)

  # Check container doesn't already exist
  if containerExists(name):
    error("Container '" & name & "' already exists")
    return ord(ecError)

  let containerName = ContainerPrefix & name

  # Ensure profile exists
  ensureProfile()

  # Allocate port
  let (port, portErr) = allocatePortSafe(name)
  if portErr.len > 0:
    error(portErr)
    return ord(ecError)
  var keepPort = false
  defer:
    if not keepPort and confirmedAbsent(name): removePort(name)

  # Import container from backup tarball
  info(fmt"Importing container from {file}...")
  var exitCode = execCmd(fmt"incus import {quoteShell(file)} {containerName}")
  if exitCode != 0:
    error("Failed to import container from file")
    return ord(ecError)

  var cleanup = initCleanup(containerName)

  # Reconfigure proxy devices with fresh ports (remove old, add new)
  info(fmt"Configuring ports (SSH: {port})...")
  exitCode = reconfigureProxyDevices(containerName, port)
  if exitCode != 0:
    # If reconfigure fails, try adding directly (container may have no inherited devices)
    exitCode = addProxyDevices(containerName, port)
    if exitCode != 0:
      cleanup.run()
      return ord(ecError)

  # Remove inherited disk mounts (source paths won't match on new host)
  # and add fresh ones pointing to the current host's home directory
  info("Configuring disk mounts...")
  let diskDevices = @["host-config", "host-opencode", "host-claude", "host-codex", "host-omp", "host-ssh",
                      "host-gitconfig", "host-oc-share", "host-oc-state"]
  for device in diskDevices:
    if deviceExists(containerName, device):
      discard execCmd(fmt"incus config device remove {containerName} {device}")

  exitCode = addDiskMounts(containerName)
  if exitCode != 0:
    cleanup.run()
    return ord(ecError)

  # Clear volatile config (MAC address, etc.) to avoid conflicts on new host
  discard execCmd(fmt"incus config unset {containerName} volatile.eth0.hwaddr")
  discard execCmd(fmt"incus config unset {containerName} volatile.eth0.host_name")

  # Start container
  info("Starting container...")
  exitCode = execCmd(fmt"incus start {containerName}")
  if exitCode != 0:
    error("Failed to start container")
    cleanup.run()
    return ord(ecError)

  # Port allocation was reserved atomically before importing.
  cleanup.cancel()
  keepPort = true

  let serviceBase = getServicePortBase(port)
  let serviceEnd = serviceBase + ServicePortsCount - 1
  success(fmt"Container '{name}' imported (SSH: {port}, Services: {serviceBase}-{serviceEnd})")
  result = ord(ecSuccess)

proc cmdBindings*(): int =
  ## List all dynamic port bindings across all containers
  ##
  ## Examples:
  ##   ocdev bindings

  let prereq = checkPrerequisites()
  if prereq != 0:
    return prereq

  # Fetch container names and status in a single call to avoid N+1 subprocess calls
  let (output, exitCode) = execCmdEx("incus list --format csv -c n,s")
  if exitCode != 0:
    error("Failed to list containers")
    return ord(ecError)

  var found = false

  for line in output.strip().splitLines():
    let parts = line.strip().split(',')
    if parts.len < 2:
      continue
    let containerName = parts[0]
    let status = parts[1]
    if not containerName.startsWith(ContainerPrefix):
      continue

    let bindings = getDynamicBindings(containerName)
    if bindings.len == 0:
      continue

    if not found:
      echo "CONTAINER".alignLeft(20) & " " & "HOST".alignLeft(10) & " " & "CONTAINER".alignLeft(14) & " STATUS"
      found = true

    let shortName = containerName[ContainerPrefix.len..^1]

    for binding in bindings:
      echo shortName.alignLeft(20) & " " & ($binding.hostPort).alignLeft(10) & " " &
           ($binding.containerPort).alignLeft(14) & " " & status

  if not found:
    info("No dynamic port bindings")

  result = ord(ecSuccess)
