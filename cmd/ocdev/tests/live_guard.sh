# Shared by the opt-in tests. Use an exclusive, disposable Incus server.
set -euo pipefail
[[ ${OCDEV_LIVE_TESTS:-} == 1 ]] || { echo 'Live tests are disabled' >&2; exit 1; }
: "${OCDEV_TEST_TARGET:?Set the dedicated test remote:project}"
: "${OCDEV_TEST_INCUS_CONF:?Set the absolute path to the dedicated Incus client configuration}"
[[ $OCDEV_TEST_INCUS_CONF == /* && -f $OCDEV_TEST_INCUS_CONF/config.yml ]] || exit 1
[[ $OCDEV_TEST_TARGET =~ ^[a-zA-Z0-9._-]+:ocdev-test-[a-zA-Z0-9-]+$ ]] || exit 1
export INCUS_CONF="$OCDEV_TEST_INCUS_CONF"
unset INCUS_PROJECT INCUS_REMOTE
binary=${OCDEV_TEST_BINARY:-./bin/ocdev}
name="smoke-$$-$RANDOM-$RANDOM"
project=${OCDEV_TEST_TARGET#*:}
uuid=
baseline=
fresh=false

check_target() {
  local remote current
  remote=$(incus remote get-default) && current=$(incus project get-current) &&
    [[ "$remote:$current" == "$OCDEV_TEST_TARGET" ]] &&
    incus query "/1.0/projects/$project" | jq -e --arg p "$project" '
      .name == $p and .config["user.ocdev-test"] == "true" and
      .config["features.profiles"] == "true"' >/dev/null
}

inventory() {
  local args=()
  if $fresh; then args+=(--all-projects); fi
  incus list "${args[@]}" --format=json | jq -ceS '
    if type != "array" then error("missing inventory") else
      map({name,project,status,uuid:.config["volatile.uuid"],devices:.expanded_devices}) | sort_by(.name)
    end'
}

# Require both the original source inventory and a matching pinned destination.
check_owned() {
  check_target && [[ -n $uuid ]] || return 1
  if $fresh; then
    [[ $(fresh_uuid) == "$uuid" ]] || return 1
    "$binary" inspect "$name" --json | jq -e --arg id "$uuid" --arg n "$name" --argjson port "$port" '
      .name == $n and .instance == ("ocdev-" + $n) and .uuid == $id and .ssh_port == $port' >/dev/null || return 1
    # A bare return in the EXIT trap can inherit the script's original status.
    return 0
  fi
  inventory | jq -e --argjson before "$baseline" --arg n "ocdev-$name" --arg id "$uuid" '
      (map(select(.name != $n)) == $before) and
      (map(select(.name == $n) | .uuid) == [$id])' >/dev/null &&
    "$binary" inspect "$name" --json | jq -e --arg id "$uuid" '
      .identityMatches == true and .uuid == $id' >/dev/null
}

owned() {
  check_owned || { echo "Test identity or inventory changed for $name" >&2; return 1; }
  "$binary" "$@"
}

finish_live() {
  local rc=$? after failed=false
  trap - EXIT
  if [[ -n $uuid ]]; then
    if ! owned delete "$name" --json; then
      echo "Cleanup refused or failed for $name on $OCDEV_TEST_TARGET" >&2
      failed=true
    fi
  fi
  if [[ -n $baseline ]] && ! { check_target && after=$(inventory) && [[ $after == "$baseline" ]]; }; then
    echo "Unexpected final inventory on $OCDEV_TEST_TARGET" >&2
    failed=true
  fi
  if $failed; then
    echo "Inspect $name and $test_home before any manual cleanup" >&2
    if (( rc == 0 )); then rc=1; fi
  else
    rm -rf -- "$test_home"
  fi
  exit "$rc"
}

begin_live() {
  test_home=$(mktemp -d)
  export HOME="$test_home"
  trap finish_live EXIT
  check_target || { echo "Refusing an unverified Incus test project" >&2; exit 1; }
  baseline=$(inventory)
}

start_live() {
  : "${OCDEV_TEST_RECIPE:?Set a trusted disposable test recipe}"
  begin_live
  local source snapshot created
  "$binary" recipe validate "$OCDEV_TEST_RECIPE" --json
  snapshot=$("$binary" create "$name" --recipe "$OCDEV_TEST_RECIPE" --dry-run --json |
    jq -er '.sourceSnapshot')
  source=${snapshot%/*}
  # A snapshot can retain host disks that were removed from its source later.
  incus query "/1.0/instances/ocdev-$source/snapshots/${snapshot#*/}" | jq -e '
    (.expanded_devices | type == "object") and
    all(.expanded_devices[]; .type != "disk" or (.path == "/" and (.source // "") == ""))' >/dev/null
  # Only the disposable recipe source may already exist.
  jq -e --arg base "ocdev-$source" --arg dest "ocdev-$name" '
    length == 1 and .[0].name == $base and $base != $dest and
    (.[0].uuid | strings | length > 0) and (.[0].devices | type == "object") and
    all(.[0].devices[]; .type != "disk" or (.path == "/" and (.source // "") == ""))' \
    <<<"$baseline" >/dev/null
  check_target
  [[ $(inventory) == "$baseline" ]]
  created=$("$binary" create "$name" --recipe "$OCDEV_TEST_RECIPE" --json)
  uuid=$(jq -er --arg name "$name" 'select(.name == $name) | .uuid | strings | select(length > 0)' <<<"$created")
  check_owned
}
