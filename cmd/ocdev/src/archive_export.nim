## Prepare a portable archive without writing to the source instance.
import std/[json, os, osproc, posix, strutils, sysrand, tables, tempfiles]
import automation, devices, output

const Marker = "user.ocdev.export"
type ExportError = object of CatchableError

proc fail(message: string) {.noreturn.} =
  raise newException(ExportError, message)

proc incus(args: varargs[string]): bool =
  execCmd(quoteShellCommand(@["incus"] & @args) & " >/dev/null 2>&1") == 0

proc stoppedCopy(name, uuid: string): JsonNode =
  # Read just the temporary instance before each write. Names can be reused.
  let (raw, code) = execCmdEx("incus query " & quoteShell("/1.0/instances/" & name) & " 2>/dev/null")
  if code == 0:
    try: result = parseJson(raw)
    except ValueError: discard
  if result{"name"}.getStr != name or result{"status"}.getStr != "Stopped" or
      result{"config", "volatile.uuid"}.getStr.strip == "" or
      (uuid != "" and result{"config", "volatile.uuid"}.getStr != uuid):
    fail("Cannot verify the stopped export copy " & name & ". Inspect it before cleanup.")

proc checkDevices(item: JsonNode, removed: openArray[string], before: JsonNode = nil) =
  for field in ["devices", "expanded_devices"]:
    if item{field}.isNil or item[field].kind != JObject:
      fail("Cannot verify the export copy's devices.")
    for key in removed:
      if item[field].hasKey(key):
        fail("A host device remains on the export copy. Check inherited profile devices.")
    if not before.isNil:
      for key, device in before[field]:
        if key notin removed and item{field, key} != device:
          fail("An unrelated device changed while preparing the export copy.")

proc writeArchive(source, path: string) =
  var id = ""
  for b in urandom(16): id.add(toHex(b, 2).toLowerAscii)
  let name = "tmp-ocdev-" & id
  let inventory = queryInventory()
  let original = inventory.getOrDefault(source)
  let sourceId = original{"config", "volatile.uuid"}.getStr
  if sourceId.strip == "" or inventory.hasKey(name) or not original{"config", Marker}.isNil:
    fail("Cannot verify the export source or reserve a temporary name.")
  if original["status"].getStr == "Running":
    warn("A live filesystem copy can contain inconsistent application data.")

  # Never clean up by name after a failed copy, even if an instance appeared.
  if not incus("copy", source, name, "--instance-only", "--config", "boot.autostart=false",
               "--config", Marker & "=" & id):
    fail("Incus could not create the export copy. Check storage and inspect " & name & ".")
  let copy = stoppedCopy(name, "")
  let uuid = copy["config"]["volatile.uuid"].getStr
  if uuid == sourceId or copy{"config", Marker}.getStr != id:
    fail("Cannot establish ownership of " & name & ". No cleanup attempted.")

  try:
    checkDevices(copy, [])
    let excluded = diskDeviceNames() & standardProxyNames()
    for key in excluded:
      if copy["devices"].hasKey(key):
        discard stoppedCopy(name, uuid)
        if not incus("config", "device", "remove", name, key):
          fail("Could not remove a host device from the export copy.")
    discard stoppedCopy(name, uuid)
    if not incus("config", "unset", name, Marker):
      fail("Could not clear the export marker.")
    let prepared = stoppedCopy(name, uuid)
    checkDevices(prepared, excluded, copy)
    if not prepared{"config", Marker}.isNil or not incus("export", name, path, "--instance-only"):
      fail("Incus could not export the prepared copy.")
    checkDevices(stoppedCopy(name, uuid), excluded, copy)
  finally:
    discard stoppedCopy(name, uuid)
    if not incus("delete", name):
      fail("Could not delete the stopped export copy " & name & ". Inspect it before cleanup.")
  # A zero exit from delete is insufficient if the copy still appears.
  let final = queryInventory()
  if final.hasKey(name) or final.getOrDefault(source){"config", "volatile.uuid"}.getStr != sourceId:
    fail("Could not confirm the source identity and cleanup of " & name & ".")

proc exportArchive*(source, outputPath: string): bool =
  # Stage next to the destination. A hard link publishes a complete file
  # atomically and fails if another writer has claimed the path meanwhile.
  try:
    let dest = absolutePath(outputPath)
    if fileExists(dest) or dirExists(dest) or symlinkExists(dest):
      fail("Export destination already exists. Choose an unused path.")
    let dir = createTempDir(".ocdev-export-", "", dest.parentDir)
    let archive = dir / "instance.tar.gz"
    defer:
      discard tryRemoveFile(archive)
      if rmdir(dir.cstring) != 0: warn("Could not remove the temporary export directory.")
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
    writeArchive(source, archive)
    var st: Stat
    if lstat(archive.cstring, st) != 0 or not S_ISREG(st.st_mode) or st.st_size <= 0:
      fail("Incus did not produce an archive.")
    setFilePermissions(archive, {fpUserRead, fpUserWrite})
    createHardlink(archive, dest)
    return true
  except ExportError as e: error(e.msg)
  except CatchableError:
    error("Export failed. Check Incus, available storage and the unused destination path.")
