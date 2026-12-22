# Sourced by dev.sh. T3 is a workspace backend, not a catalog service.
T3_HOME="/home/app/.t3-devsh"
T3_PORT=3773
T3_LABEL_BACKEND="dev.terminal_backend"
T3_LABEL_VOLUME="dev.t3.volume"
T3_LABEL_CONNECTION="dev.t3.connection"
T3_LABEL_PORT="dev.t3.host_port"

workspace_backend() {
  jq -er '(."x-dev".terminal_backend | if . == null then "tmux" else . end) | select(. == "tmux" or . == "t3")' <<<"$1" ||
    die "x-dev.terminal_backend must be tmux or t3"
}

container_backend() {
  container_cmd inspect "$1" | jq -r '.[0].Config.Labels["dev.terminal_backend"] // "tmux"'
}

t3_connection() {
  jq -er '(."x-dev".t3.connection | if . == null then "direct" else . end) | select(. == "direct" or . == "connect")' <<<"$1" ||
    die "x-dev.t3.connection must be direct or connect"
}

t3_host_port_config() {
  jq -er '(."x-dev".t3.host_port | if . == null then 0 else . end) | select(type == "number" and . == floor and . >= 0 and . <= 65535)' <<<"$1" ||
    die "x-dev.t3.host_port must be an integer from 0 to 65535"
}

t3_volume_name() {
  local digest
  require_cmd sha256sum
  digest="$(printf '%s\0%s\0%s' "$1" "$2" "$(id -u)" | sha256sum)"
  printf 'devsh_t3_%s\n' "${digest%% *}"
}

t3_validate_config() {
  local config="$1" workspace="$2" connection port spec src dst normalized
  connection="$(t3_connection "$config")"
  port="$(t3_host_port_config "$config")"
  [[ "$connection" != "connect" || "$port" == 0 ]] || die "host_port is only supported for direct T3 access"
  [[ "$(id -u)" != 0 ]] || die "run T3 workspaces as a non-root host user"
  [[ "$(jq -r '.privileged // false' <<<"$config")" == false ]] || die "T3 workspaces cannot be privileged"
  jq -e '
    (.environment // {}) | if type == "object" then keys
      elif type == "array" then map(split("=")[0]) else [] end
    | all(.[]; (startswith("T3CODE_") or . == "VITE_DEV_SERVER_URL"
      or . == "DEVSH_TERMINAL_BACKEND") | not)
  ' <<<"$config" >/dev/null || die "T3 runtime environment variables are managed by dev.sh"

  # Reserve our service port and state mount; reject common host engine socket mounts.
  # Other explicit mounts/capabilities still follow the user's existing dev.sh configuration.
  while IFS= read -r spec; do
    dst="${spec##*:}"
    dst="${dst%%/*}"
    [[ "$dst" != "$T3_PORT" && "$dst" != *-* ]] ||
      die "T3 reserves container port $T3_PORT; port ranges are not supported in T3 workspaces"
  done < <(jq -r '.ports // [] | .[]' <<<"$config")
  while IFS= read -r spec; do
    IFS=: read -r src dst _ <<<"$spec"
    [[ -n "$dst" ]] || die "T3 requires explicit volume destinations: $spec"
    normalized="$(realpath -ms -- "$dst")"
    [[ "$normalized" != / && "$normalized" != "$T3_HOME" && "$normalized" != "$T3_HOME/"* && "$T3_HOME" != "$normalized/"* ]] ||
      die "T3 reserves $T3_HOME and its parent mounts"
    [[ "$src" != */docker.sock && "$src" != */podman.sock && "$normalized" != */docker.sock && "$normalized" != */podman.sock ]] ||
      die "T3 workspaces cannot mount a host container-engine socket"
  done < <(jq -r '.volumes // [] | .[]' <<<"$config")
  [[ "$workspace" != / && "$workspace" != "$T3_HOME" && "$workspace" != "$T3_HOME/"* && "$T3_HOME" != "$workspace/"* ]] ||
    die "project directory overlaps the reserved T3 state mount"
}

t3_assert_workspace() {
  local container="$1" workspace="$2" backend="$3" rebuild="$4" actual
  actual="$(container_backend "$container")"
  if [[ "$backend" == t3 || "$actual" == t3 ]]; then
    [[ "$(workspace_source_for_container "$container")" == "$workspace" ]] ||
      die "container '$container' belongs to a different workspace; use --name"
    [[ "$rebuild" == true || "$backend" == "$actual" ]] ||
      die "terminal backend changed; reopen the folder with --rebuild"
  fi
}

t3_descriptor_id() {
  local container="$1" identity persisted
  identity="$(container_cmd exec "$container" curl --noproxy '*' -fsS --max-time 2 \
    "http://127.0.0.1:$T3_PORT/.well-known/t3/environment" 2>/dev/null |
    jq -er '.environmentId | select(type == "string" and length > 0)')" || return 1
  persisted="$(container_cmd exec "$container" cat "$T3_HOME/userdata/environment-id" 2>/dev/null)" || return 1
  [[ "$identity" == "$persisted" ]] || return 1
  printf '%s\n' "$identity"
}

t3_direct_url() {
  local port
  port="$(container_cmd inspect "$1" | jq -er '
    .[0].NetworkSettings.Ports["3773/tcp"]
    | select(type == "array" and length == 1 and .[0].HostIp == "127.0.0.1")
    | .[0].HostPort | select(test("^[0-9]+$"))
  ')" || return 1
  printf 'http://127.0.0.1:%s\n' "$port"
}

t3_container_connection() {
  container_cmd inspect "$1" | jq -er '.[0].Config.Labels["dev.t3.connection"] | select(. == "direct" or . == "connect")'
}

t3_print_status() {
  local container="$1" identity="$2" url
  printf 'T3 environment: %s\n' "$container"
  printf 'Environment ID: %s\n' "$identity"
  if [[ "$(t3_container_connection "$container")" == direct ]]; then
    url="$(t3_direct_url "$container")" || die "T3 publication is not exclusively localhost"
    printf 'Local URL: %s\nPair: dev.sh t3 pair %s\n' "$url" "$container"
  else
    printf 'No host port published. Link with: dev.sh t3 connect %s\n' "$container"
  fi
}

t3_start_workspace() {
  local container="$1" workspace="$2" connection host identity attempt
  connection="$(t3_container_connection "$container")"
  host=127.0.0.1
  if [[ "$connection" == direct ]]; then
    t3_direct_url "$container" >/dev/null || die "T3 publication is not exclusively localhost"
    host=0.0.0.0
  fi

  container_cmd exec "$container" /usr/local/bin/t3 --version >/dev/null 2>&1 ||
    die "T3 CLI missing or unusable; build the T3-enabled image and use --rebuild"
  # Only the dedicated named volume can receive an ownership adjustment.
  container_cmd inspect "$container" | jq -e --arg dir "$T3_HOME" '
    .[0] as $c | $c.Config.Labels["dev.t3.volume"] as $name
    | ($name | type == "string" and startswith("devsh_t3_"))
      and any($c.Mounts[]?; .Type == "volume" and .Name == $name and .Destination == $dir)
  ' >/dev/null || die "T3 state volume is missing or invalid"
  if identity="$(t3_descriptor_id "$container")"; then
    t3_print_status "$container" "$identity"
    return
  fi
  if ! container_cmd exec "$container" test -w "$T3_HOME"; then
    container_cmd exec --user root "$container" chown "$(id -u):$(id -g)" "$T3_HOME" ||
      die "cannot initialize the dedicated T3 volume"
  fi
  container_cmd exec "$container" chmod 700 "$T3_HOME"
  # The lock covers concurrent host opens and is released when the server exits.
  # Do not expose startup pairing secrets in container logs or stdout.
  container_cmd exec -d -w "$workspace" "$container" /bin/bash -c '
    umask 077
    exec flock -n -o "$1/.devsh-start.lock" /usr/local/bin/t3 start --mode web --no-browser \
      --auto-bootstrap-project-from-cwd --host "$2" --port "$3" --base-dir "$1" >/dev/null 2>&1
  ' bash "$T3_HOME" "$host" "$T3_PORT"
  for ((attempt=0; attempt<60; attempt++)); do
    if identity="$(t3_descriptor_id "$container")"; then
      t3_print_status "$container" "$identity"
      return
    fi
    sleep 1
  done
  die "T3 did not become ready; check T3 logs under $T3_HOME/userdata/logs inside $container"
}

cmd_t3() {
  local action="${1:-}" container identity url actual
  [[ $# -ge 1 ]] || die "usage: dev.sh t3 <ls|status|pair|connect|connect-status|unlink> ..."
  shift
  if [[ "$action" == ls ]]; then
    [[ $# -eq 0 ]] || die "usage: dev.sh t3 ls"
    while IFS= read -r container; do
      [[ -n "$container" && "$(container_backend "$container")" == t3 ]] || continue
      printf '%s\t%s\t%s\n' "$container" "$(t3_container_connection "$container")" \
        "$(container_cmd inspect -f '{{.State.Status}}' "$container")"
    done < <(container_cmd ps -a --filter "label=$DEV_LABEL_MANAGED_KEY=$DEV_LABEL_MANAGED_VAL" --format '{{.Names}}')
    return
  fi
  [[ $# -eq 1 || ( "$action" == pair && $# -eq 2 ) ]] ||
    die "usage: dev.sh t3 $action <name|alias> [https-url (pair only)]"
  container="$(resolve_container_identifier "$1")"
  [[ "$(container_backend "$container")" == t3 ]] || die "'$container' is not a T3 workspace"
  container_is_running "$container" || die "workspace is stopped; open it with dev.sh $container"
  case "$action" in
    status)
      identity="$(t3_descriptor_id "$container")" || die "T3 server is not ready"
      t3_print_status "$container" "$identity"
      ;;
    pair)
      identity="$(t3_descriptor_id "$container")" || die "T3 server is not ready"
      [[ "$(t3_container_connection "$container")" == direct ]] || die "use T3 Connect to pair connect-only workspaces"
      if [[ $# -eq 2 ]]; then
        url="${2%/}"
        [[ "$url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] ||
          die "remote pairing requires an HTTPS origin (no path, query or credentials)"
        require_cmd curl
        actual="$(curl -fsS --max-time 10 "${url}/.well-known/t3/environment" |
          jq -er '.environmentId | select(type == "string" and length > 0)')" ||
          die "cannot verify the remote T3 endpoint"
        [[ "$actual" == "$identity" ]] || die "remote endpoint belongs to a different T3 environment"
      else
        url="$(t3_direct_url "$container")" || die "cannot determine localhost port"
      fi
      container_cmd exec "$container" /usr/local/bin/t3 auth pairing create \
        --base-dir "$T3_HOME" --base-url "$url" --ttl 5m
      ;;
    connect|connect-status|unlink)
      local -a args=()
      case "$action" in
        connect) args=(-it "$container" /usr/local/bin/t3 connect link --headless) ;;
        connect-status) args=("$container" /usr/local/bin/t3 connect status) ;;
        unlink) args=("$container" /usr/local/bin/t3 connect unlink) ;;
      esac
      container_cmd exec "${args[@]}" --base-dir "$T3_HOME"
      if [[ "$action" != connect-status ]]; then
        log "If prompted to restart: dev.sh stop $container; dev.sh $container"
      fi
      ;;
    *) die "unknown T3 action: $action" ;;
  esac
}
