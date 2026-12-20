#!/usr/bin/env bash
# Only for an empty, exclusive test server on this host.
set -euo pipefail
source "${BASH_SOURCE[0]%/*}/live_guard.sh"
fresh=true

check_profiles() {
  local profile
  for profile in default ocdev; do
    incus query "/1.0/profiles/$profile" | jq -e --arg p "$profile" '
      .name == $p and (.config | type == "object") and
      (.config["raw.lxc"] // "") == "" and (.devices | type == "object") and
      all(.devices[]; .type == "nic" or
        (.type == "disk" and .path == "/" and (.source // "") == ""))' >/dev/null || return 1
  done
}

fresh_uuid() {
  inventory | jq -er --arg n "ocdev-$name" --arg p "$project" '
    select(length == 1) | .[0] | select(.name == $n and .project == $p) |
    select((.devices | type == "object") and all(.devices[];
      .type == "nic" or .type == "proxy" or
      (.type == "disk" and .path == "/" and (.source // "") == ""))) |
    .uuid | strings | select(length > 0)'
}

probe() {
  if [[ $1 == ssh ]]; then
    local greeting
    greeting=$(timeout 5 nc -d -w 3 127.0.0.1 "$port") && [[ $greeting == SSH-2.0-* ]]
  else
    timeout -k 2 10 "$binary" exec "$name" -- "$@" </dev/null >/dev/null
  fi
}

wait_for() {
  local label=$1 deadline=$((SECONDS + 60))
  shift
  while (( SECONDS < deadline )); do
    check_owned || { echo "Test identity or inventory changed for $name" >&2; return 1; }
    if probe "$@"; then echo "$label passed"; return; fi
    sleep 2
  done
  echo "Timed out waiting for $label" >&2
  return 1
}

command -v timeout >/dev/null
command -v nc >/dev/null
begin_live
if [[ $baseline != '[]' ]] || ! check_profiles || ! check_target || [[ $(inventory) != '[]' ]]; then
  echo "Fresh test requires an empty server and isolated default and ocdev profiles" >&2
  exit 1
fi
created=$("$binary" create --name="$name" --fresh --json)
port=$(jq -er --arg n "$name" '
  select(.name == $n and .instance == ("ocdev-" + $n)) |
  .ssh_port | numbers | select(. == floor and . > 0 and . <= 65535)' <<<"$created")
check_target
uuid=$(fresh_uuid)
if ! check_owned; then
  uuid=
  echo "Could not verify the new guest $name" >&2
  exit 1
fi
probe sh -ec '. /etc/os-release && test "$ID" = ubuntu && test "$VERSION_ID" = 26.04 && test "$(id -un)" = dev' ||
  { echo "Expected Ubuntu 26.04 and user dev" >&2; exit 1; }
wait_for "SSH on port $port" ssh
wait_for "Docker as dev" docker info
wait_for "Compose as dev" docker compose version
