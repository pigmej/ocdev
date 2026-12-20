## An Incus proxy move is a remove and an add, with no atomic handoff.
import std/[json, strutils, tables]
import automation, config, devices, output, ports, recipe_engine, recipe_exec

type Binding = object
  targetId, owner, ownerId: string
  stopped: bool
  proxy: JsonNode

proc refuse(code, message: string) {.noreturn.} =
  let e = newException(PublicOperationError, message)
  e.code = "ports." & code
  e.exitCode = 1
  raise e

proc identity(items: Table[string, JsonNode], name: string): string =
  result = items.getOrDefault(ContainerPrefix & name){"config", "volatile.uuid"}.getStr
  if result.strip == "": refuse("identity_unknown", "Cannot verify the environment identity.")

proc invalidBinding() {.noreturn.} =
  refuse("invalid_binding", "Cannot verify a local dynamic proxy. Check the Incus devices and profiles.")

proc inspect(items: Table[string, JsonNode], target: string, host: int): Binding =
  ## Look for every reservation, including inherited, custom and stopped
  ## proxies. Only an unambiguous local dyn-HOST device may be moved.
  result.targetId = identity(items, target)
  let key = "dyn-" & $host
  for full, item in items:
    let expanded = item{"expanded_devices"}
    let local = item{"devices"}
    if expanded.isNil or expanded.kind != JObject: invalidBinding()
    if full == ContainerPrefix & target and (local.isNil or local.kind != JObject): invalidBinding()
    if local{key} != expanded{key}: invalidBinding()
    for deviceName, device in expanded:
      if device.kind != JObject: invalidBinding()
      if device{"type"}.getStr != "proxy":
        if deviceName == key: invalidBinding()
        continue
      let listen = device{"listen"}.getStr
      if listen == "": invalidBinding()
      var matches = false
      try:
        for (first, last) in tcpPortRanges(listen):
          if host in first .. last: matches = true
      except ValueError: invalidBinding()
      if not matches and deviceName != key: continue
      if result.owner != "" or deviceName != key or not full.startsWith(ContainerPrefix):
        refuse("ambiguous_owner", "Another proxy claims this host port. No binding was moved.")
      if not matches or listen.count(':') < 2 or listen.split(':')[^1] != $host or
          device{"bind"}.getStr("host") != "host": invalidBinding()
      for field, value in device:
        if field.len == 0 or field[0] == '-' or '=' in field or '\0' in field or
            value.kind != JString or '\0' in value.getStr: invalidBinding()
      let connect = device{"connect"}.getStr
      try:
        let guest = parseInt(connect.split(':')[^1])
        if guest notin 1..65535 or connect != "tcp:127.0.0.1:" & $guest: invalidBinding()
      except ValueError: invalidBinding()
      result.owner = full[ContainerPrefix.len .. ^1]
      requireName(result.owner)
      result.ownerId = identity(items, result.owner)
      if result.owner != target and result.ownerId == result.targetId: invalidBinding()
      result.stopped = item["status"].getStr.toLowerAscii == "stopped"
      result.proxy = device

proc addProxy(name: string, host: int, proxy: JsonNode): bool =
  var args = @["incus", "config", "device", "add", ContainerPrefix & name, "dyn-" & $host, "proxy"]
  for key, value in proxy:
    if key != "type": args.add(key & "=" & value.getStr)
  execute(args).code == 0

proc matches(binding: Binding, uuid: string, proxy: JsonNode): bool =
  binding.targetId == uuid and binding.ownerId == uuid and binding.proxy == proxy

type Recovery = enum unchanged, restored, unresolved

proc recover(before: Binding, host: int): Recovery =
  ## Never remove a competing device to make room for a rollback.
  try:
    let now = inspect(queryInventory(), before.owner, host)
    if now.targetId != before.ownerId: return unresolved
    if now.owner == before.owner and now.matches(before.ownerId, before.proxy): return unchanged
    if now.owner != "" or portListening(host): return unresolved
    if not addProxy(before.owner, host, before.proxy): return unresolved
    let after = inspect(queryInventory(), before.owner, host)
    if after.owner == before.owner and after.matches(before.ownerId, before.proxy): return restored
  except CatchableError: discard
  unresolved

proc moveLocked(before: Binding, name: string, host, guest: int, quiet: bool) =
  # The first read chose the two locks. Revalidate identities and all device
  # properties inside those locks before touching either endpoint.
  if inspect(queryInventory(), name, host) != before:
    refuse("owner_changed", "Port ownership or configuration changed. No binding was moved.")
  let connect = "tcp:127.0.0.1:" & $guest
  if before.owner == name and before.proxy["connect"].getStr == connect:
    if not quiet: info("Port " & $host & " already has the requested binding.")
    return
  if before.stopped and portListening(host):
    refuse("rebind_unchanged", "Host port in use. The original binding is unchanged.")
  let desired = if before.owner != "": before.proxy.copy()
                else: %*{"type": "proxy", "listen": "tcp:0.0.0.0:" & $host, "bind": "host"}
  desired["connect"] = %connect
  if not quiet: info("Binding host port " & $host & " to '" & name & "'.")
  try:
    var free = before.owner == ""
    if not free and execute(@["incus", "config", "device", "remove",
        ContainerPrefix & before.owner, "dyn-" & $host]).code == 0:
      let items = queryInventory()
      let current = inspect(items, name, host)
      free = current.owner == "" and current.targetId == before.targetId and
             identity(items, before.owner) == before.ownerId
    if free and not portListening(host) and addProxy(name, host, desired):
      let after = inspect(queryInventory(), name, host)
      if after.owner == name and after.matches(before.targetId, desired):
        if not quiet: success("Bound host:" & $host & " -> container:" & $guest & " on '" & name & "'")
        return
  except CatchableError: discard # A failed request may still have reached Incus.
  if before.owner != "":
    case recover(before, host)
    of unchanged:
      refuse("rebind_unchanged", "Port move failed. The original binding is unchanged.")
    of restored:
      refuse("rebind_restored", "Port move failed. The original binding was restored and verified.")
    of unresolved: discard
  refuse("rebind_unresolved", "Port move failed. Binding unresolved. Check both environments and the host port before retrying.")

proc movePort*(name: string, host, guest: int, quiet: bool): JsonNode =
  requireName(name)
  let before = inspect(queryInventory(), name, host)
  let related = if before.owner == "": @[] else: @[before.owner]
  trackOperation(name, "rebind", proc(): JsonNode =
    moveLocked(before, name, host, guest, quiet)
    %*{"name": name, "action": "rebind", "status": "completed",
       "host_port": host, "container_port": guest}, related)
