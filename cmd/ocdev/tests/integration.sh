#!/usr/bin/env bash
set -euo pipefail
# Exercise the legacy lifecycle and binding commands on a verified test clone.
source "${BASH_SOURCE[0]%/*}/live_guard.sh"
start_live
"$binary" list --json | jq -e --arg n "$name" 'any(.[]; .name == $n)'
owned stop "$name" --json
owned start "$name" --json
owned ssh "$name" --json | jq -e '.ssh_port > 0'
"$binary" ports --json | jq -e --arg n "$name" 'any(.[]; .name == $n)'
owned shell -n="$name" <<<"exit 0"

# Bind first. Never use rebind to acquire a free or somebody else's port.
port=$((30000 + RANDOM % 20000))
owned bind "$name" "3000:$port" --json
"$binary" bindings --json | jq -e --arg n "$name" --argjson port "$port" '
  map(select(.host_port == $port) | .name) == [$n]'
owned rebind "$name" "3000:$port" --json
if owned bind "$name" "$port" --json; then exit 1; fi
owned unbind "$name" "$port" --json
if owned unbind "$name" "$port" --json; then exit 1; fi
"$binary" bindings --json | jq -e --arg n "$name" 'all(.[]; .name != $n)'
owned delete "$name" --dry-run --json
