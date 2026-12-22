#!/usr/bin/env bash
# Live Docker/Podman acceptance. Builds nothing and uses no real credentials.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dev="$root/bin/dev.sh"
image="${1:-bravado/dev.sh:t3}"
engine="${CONTAINER_ENGINE:-}"
if [[ -z "$engine" ]]; then
  if command -v docker >/dev/null; then engine=docker; else engine=podman; fi
fi
export CONTAINER_ENGINE="$engine"
export DEVSH_PREFIX="devsh_t3smoke_$$_"
tmp="$(mktemp -d)"
a="${DEVSH_PREFIX}a"
b="${DEVSH_PREFIX}b"
c="${DEVSH_PREFIX}c"
volumes=()
networks=()
remember_resources() {
  local name="$1" volume network
  volume="$("$engine" inspect "$name" 2>/dev/null | jq -r '.[0].Config.Labels["dev.t3.volume"] // empty' || true)"
  network="$("$engine" inspect "$name" 2>/dev/null | jq -r '.[0].NetworkSettings.Networks | keys[]' || true)"
  [[ "$volume" != devsh_t3_* ]] || volumes+=("$volume")
  [[ "$network" != devsh_t3_*_net ]] || networks+=("$network")
}
cleanup() {
  local name volume network
  for name in "$a" "$b" "$c"; do
    remember_resources "$name"
    "$engine" rm -f "$name" >/dev/null 2>&1 || true
  done
  for volume in "${volumes[@]}"; do "$engine" volume rm "$volume" >/dev/null 2>&1 || true; done
  for network in "${networks[@]}"; do "$engine" network rm "$network" >/dev/null 2>&1 || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT

mkdir "$tmp/a" "$tmp/b" "$tmp/c"
for n in a b c; do git -C "$tmp/$n" init -q; done
for n in a b; do
  cat >"$tmp/$n/.dev.sh.yml" <<EOF_CONFIG
image: "$image"
x-dev:
  terminal_backend: t3
EOF_CONFIG
done
cat >"$tmp/c/.dev.sh.yml" <<EOF_CONFIG
image: "$image"
x-dev:
  terminal_backend: t3
  t3:
    connection: connect
EOF_CONFIG

env_id() {
  "$engine" exec "$1" curl --noproxy '*' -fsS --max-time 5 \
    http://127.0.0.1:3773/.well-known/t3/environment | jq -er '.environmentId | select(type == "string" and length > 0)'
}
local_port() {
  "$engine" inspect "$1" | jq -er '
    .[0].NetworkSettings.Ports["3773/tcp"]
    | select(length == 1 and .[0].HostIp == "127.0.0.1") | .[0].HostPort'
}
host_id() {
  curl --noproxy '*' -fsS --max-time 5 "http://127.0.0.1:$(local_port "$1")/.well-known/t3/environment" | jq -er '.environmentId'
}
fail() { printf "[smoke-t3] FAIL: %s\n" "$*" >&2; exit 1; }
phase() { printf '\n[smoke-t3] %s\n' "$*"; }

phase "start two direct workspaces and one unpublished Connect workspace"
"$dev" "$tmp/a"
"$dev" "$tmp/b"
"$dev" "$tmp/c"
for n in "$a" "$b" "$c"; do remember_resources "$n"; done
id_a="$(env_id "$a")"; id_b="$(env_id "$b")"; id_c="$(env_id "$c")"
[[ "$id_a" != "$id_b" && "$id_a" != "$id_c" && "$id_b" != "$id_c" ]]
[[ "$(local_port "$a")" != "$(local_port "$b")" ]]
[[ "$(host_id "$a")" == "$id_a" && "$(host_id "$b")" == "$id_b" ]]
"$engine" inspect "$c" | jq -e '.[0].NetworkSettings.Ports["3773/tcp"] == null' >/dev/null

phase "check workspace and backend isolation"
for n in "$a" "$b" "$c"; do
  "$engine" exec "$n" /usr/local/bin/t3 --version
  [[ "$("$engine" exec "$n" id -u)" != 0 ]]
  if "$engine" exec "$n" tmux list-sessions >/dev/null 2>&1; then fail "tmux started in $n"; fi
  "$engine" inspect "$n" | jq -e '
    .[0].Mounts | length == 2 and any(.[]; .Type == "volume" and .Destination == "/home/app/.t3-devsh")' >/dev/null
done
[[ "$("$engine" exec "$a" pwd)" == "$tmp/a" ]]
if "$engine" exec "$a" test -e "$tmp/b"; then fail "project B visible in A"; fi
if "$engine" exec "$a" test -e /var/run/docker.sock; then fail "host engine socket visible"; fi

phase "explicit pairing without printing the secret"
pair="$("$dev" t3 pair "$a")"
[[ "$pair" == *"Token:"* && "$pair" == *"Pair URL: http://127.0.0.1:"* ]]
unset pair

phase "reuse, stop/start, and rebuild preserve identity"
"$dev" "$a"
[[ "$(env_id "$a")" == "$id_a" ]]
"$dev" stop "$a"
"$dev" "$a"
[[ "$(env_id "$a")" == "$id_a" && "$(host_id "$a")" == "$id_a" ]]
"$dev" "$tmp/a" --rebuild
[[ "$(env_id "$a")" == "$id_a" && "$(host_id "$a")" == "$id_a" ]]
[[ "$(env_id "$b")" == "$id_b" && "$(env_id "$c")" == "$id_c" ]]
"$dev" t3 ls
phase "PASS (provider login, Connect account and Android pairing require manual acceptance)"
