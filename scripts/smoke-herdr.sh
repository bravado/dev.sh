#!/usr/bin/env bash
# Real integration acceptance: run on a Docker/Podman host with hc installed
# and an image built from this branch. Uses a private scratch host core.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEV_SH="$ROOT_DIR/bin/dev.sh"
IMAGE="${1:-bravado/dev.sh:herdr-test}"
CONTAINER_ENGINE="${CONTAINER_ENGINE:-}"
if [[ -z "$CONTAINER_ENGINE" ]]; then
  if command -v docker >/dev/null; then CONTAINER_ENGINE=docker; else CONTAINER_ENGINE=podman; fi
fi
export CONTAINER_ENGINE
for cmd in "$CONTAINER_ENGINE" hc jq yq; do
  command -v "$cmd" >/dev/null || { echo "missing dependency: $cmd" >&2; exit 1; }
done
# Avoid the real user's machine list or terminals even if the smoke fails.
TMP_DIR="$(mktemp -d /tmp/devsh-hc.XXXXXXXX)"
export XDG_STATE_HOME="$TMP_DIR/state"
export XDG_CONFIG_HOME="$TMP_DIR/config"
export XDG_RUNTIME_DIR="$TMP_DIR/runtime"
export HC_SESSION="devsh-smoke-$$"
unset HC_SOCKET HC_TERMINAL_ID
mkdir -m 700 "$XDG_STATE_HOME" "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR"
export DEVSH_PREFIX="devsh_hc_$$_"
A="${DEVSH_PREFIX}a"
B="${DEVSH_PREFIX}b"
cleanup() {
  "$DEV_SH" rm -f "$A" >/dev/null 2>&1 || true
  "$DEV_SH" rm -f "$B" >/dev/null 2>&1 || true
  hc server stop >/dev/null 2>&1 || true
  "$CONTAINER_ENGINE" network rm "${DEVSH_PREFIX}a" "${DEVSH_PREFIX}b" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
mkdir "$TMP_DIR/a" "$TMP_DIR/b"
for project in a b; do
  cat > "$TMP_DIR/$project/.dev.sh.yml" <<'YAML'
volumes: []
privileged: false
x-dev:
  requires: []
  terminal:
    backend: herdr
  herdr:
    terminals:
      - name: backend
        cmd: sleep 300
      - name: review
        cmd: sleep 300
YAML
done
printf 'project-a\n' > "$TMP_DIR/a/marker"
printf 'project-b\n' > "$TMP_DIR/b/marker"

machine_for() {
  local id
  id="$("$CONTAINER_ENGINE" inspect -f '{{.Id}}' "$1")"
  hc machine ls --json | jq -er --arg id "$id" '
    [.machines[] | select(.via == true and (.target | contains($id))) | .name]
    | if length == 1 then .[0] else error("expected exactly one machine for container") end'
}
terminal_addresses() {
  hc ls --json --on "$1" | jq -ec '[.terminals[] | select(.name == "backend" or .name == "review") | .address] | sort | select(length == 2)'
}

echo "[herdr-smoke] create two workspaces (no TTY)"
"$DEV_SH" "$TMP_DIR/a" --image "$IMAGE" --network "$A" </dev/null
"$DEV_SH" "$TMP_DIR/b" --image "$IMAGE" --network "$B" </dev/null
MA="$(machine_for "$A")"
MB="$(machine_for "$B")"
[[ "$MA" != "$MB" ]]
hc machine ls --json | jq -e '.machines | length == 2' >/dev/null
TA="$(terminal_addresses "$MA")"
terminal_addresses "$MB" >/dev/null
[[ "$("$CONTAINER_ENGINE" exec "$A" printenv DEVSH_TERMINAL_BACKEND)" == herdr ]]
[[ "$("$CONTAINER_ENGINE" exec "$B" printenv DEVSH_TERMINAL_BACKEND)" == herdr ]]
if "$CONTAINER_ENGINE" exec "$A" tmux list-sessions >/dev/null 2>&1; then
  echo "unexpected tmux session in Herdr workspace; use an image built from this branch" >&2
  exit 1
fi

echo "[herdr-smoke] verify remote execution and project filesystem isolation"
[[ "$(hc exec --on "$MA" --cwd "$TMP_DIR/a" -- cat marker)" == project-a ]]
[[ "$(hc exec --on "$MB" --cwd "$TMP_DIR/b" -- cat marker)" == project-b ]]
hc exec --on "$MA" -- test ! -e "$TMP_DIR/b/marker"
hc exec --on "$MB" -- test ! -e "$TMP_DIR/a/marker"

echo "[herdr-smoke] re-enter by name without duplicate terminals"
"$DEV_SH" "$A" </dev/null
[[ "$(terminal_addresses "$MA")" == "$TA" ]]
[[ "$(machine_for "$A")" == "$MA" ]]

echo "[herdr-smoke] stop, restart, rebuild and clean registration"
"$DEV_SH" stop "$A"
hc machine ls --json | jq -e --arg m "$MA" 'all(.machines[]; .name != $m)' >/dev/null
"$DEV_SH" "$A" </dev/null
terminal_addresses "$(machine_for "$A")" >/dev/null
OLD_ID="$("$CONTAINER_ENGINE" inspect -f '{{.Id}}' "$A")"
"$DEV_SH" "$TMP_DIR/a" --image "$IMAGE" --network "$A" --rebuild </dev/null
NEW_ID="$("$CONTAINER_ENGINE" inspect -f '{{.Id}}' "$A")"
[[ "$OLD_ID" != "$NEW_ID" ]]
terminal_addresses "$(machine_for "$A")" >/dev/null
hc machine ls --json | jq -e --arg id "$OLD_ID" 'all(.machines[]; (.target | contains($id) | not))' >/dev/null
"$DEV_SH" rm -f "$A"
"$DEV_SH" rm -f "$B"
hc machine ls --json | jq -e '.machines | length == 0' >/dev/null
echo "[herdr-smoke] PASS"
