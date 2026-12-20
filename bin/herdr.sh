# Herdr Core integration (sourced by dev.sh). The host core connects to the
# container's core over the engine's stdin/stdout, not a host socket mount.

workspace_terminal_backend() {
  local config_json="$1" backend
  backend="$(jq -er '."x-dev".terminal.backend | if . == null then "tmux" else strings end' <<<"$config_json")" ||
    die "x-dev.terminal.backend must be tmux, herdr or none"
  case "$backend" in
    tmux|herdr|none) printf '%s\n' "$backend" ;;
    *) die "unknown terminal backend '$backend' (expected tmux, herdr or none)" ;;
  esac
}

container_terminal_backend() {
  local backend
  backend="$(container_cmd inspect "$1" | jq -er '.[0].Config.Labels["dev.terminal_backend"] // "tmux"')" || return 1
  case "$backend" in
    tmux|herdr|none) printf '%s\n' "$backend" ;;
    *) die "unknown stored terminal backend '$backend'" ;;
  esac
}

herdr_terminals_json() {
  local config_json="$1"
  jq -ce '
    (."x-dev".herdr.terminals | if . == null then [{name:"shell",cmd:"bash"}] else . end) as $ts
    | if ($ts | type) == "array"
         and all($ts[]; type == "object"
           and (.name | type == "string" and test("^[a-z0-9_-]{1,32}$") and (test("^t[0-9]+$") | not))
           and ((.cmd | if . == null then "bash" else . end) | type == "string" and length > 0 and (contains("\u0000") | not)))
         and ($ts | map(.name) | unique | length) == ($ts | length)
      then $ts else error("expected unique named Herdr terminals with nonempty shell commands") end
  ' <<<"$config_json" || die "invalid x-dev.herdr.terminals configuration"
}

validate_workspace_terminal_config() {
  local backend="$1" config_json="$2" tmux_reset="$3"
  if [[ "$backend" != tmux && "$tmux_reset" == true ]]; then
    die "--tmux-reset requires the tmux backend"
  fi
  if [[ "$backend" == herdr ]]; then
    herdr_terminals_json "$config_json" >/dev/null
  fi
}

require_herdr() {
  command -v hc >/dev/null 2>&1 ||
    die "Herdr backend needs Herdr Core (hc) on the host: https://github.com/herdrdev/herdr-core"
}

# POSIX shell quoting: hc --via interprets a command line using sh, not Bash.
herdr_shell_quote() {
  local value="$1"
  printf "'%s'" "${value//\'/\'\\\'\'}"
}

herdr_container_id() {
  local container="$1" id
  id="$(container_cmd inspect -f '{{.Id}}' "$container")" || return 1
  [[ "$id" =~ ^[a-f0-9]{64}$ ]] || die "invalid container ID for '$container'"
  printf '%s\n' "$id"
}

herdr_transport() {
  local id="$1" engine
  # Make the transport independent of the host core's working directory/PATH.
  engine="$(type -P "$CONTAINER_ENGINE")" || die "cannot resolve container engine"
  if [[ "$engine" != /* ]]; then
    engine="$(cd "$(dirname "$engine")" && pwd -P)/$(basename "$engine")"
  fi
  # Pin the immutable container ID. A removed container must not silently
  # reconnect to a different container that later uses the same name.
  printf '%s exec -i %s sh -c\n' "$(herdr_shell_quote "$engine")" "$(herdr_shell_quote "$id")"
}

herdr_machine_name() {
  local container="$1" id="$2" slug
  slug="$(printf '%s' "$container" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -c 'a-z0-9_-' '-')"
  printf '%s-%s\n' "${slug:0:23}" "${id:0:8}"
}

# Match the actual transport rather than a display name, including after
# a user renames a machine. Never adopt another user's same-name connection.
herdr_registered_names() {
  local transport="$1" machines
  machines="$(hc machine ls --json)" || return 1
  jq -er --arg target "$transport" '
    if (.machines | type) != "array" then error("invalid machine list") else
      [.machines[] | select(.via == true and .target == $target
         and ((.session // "default") == "default")) | .name]
      | if all(.[]; type == "string" and test("^[a-z0-9_-]{1,32}$"))
        then join("\n") else error("invalid machine name") end
    end
  ' <<<"$machines"
}

ensure_herdr_machine() {
  local container="$1" id transport name registered added
  id="$(herdr_container_id "$container")"
  transport="$(herdr_transport "$id")"
  registered="$(herdr_registered_names "$transport")" || die "could not list host Herdr machines"
  if [[ -n "$registered" ]]; then
    [[ "$registered" != *$'\n'* ]] || die "multiple Herdr registrations for '$container'; remove duplicates with hc machine rm"
    printf '%s\n' "$registered"
    return
  fi

  name="$(herdr_machine_name "$container" "$id")"
  # Upstream copies the host's compatible hc into the remote user's home if
  # necessary. No SSH server, TTY, port, privileged exec, or host socket.
  added="$(hc machine add --json --name "$name" --session default --install --via "$transport" </dev/null)" ||
    die "could not register '$container' with Herdr Core"
  jq -er --arg target "$transport" '
    select(.via == true and .target == $target and ((.session // "default") == "default"))
    | .name | strings | select(test("^[a-z0-9_-]{1,32}$"))
  ' <<<"$added" || die "Herdr returned an unexpected machine registration"
}

open_herdr_workspace() {
  local container="$1" config_json="$2" workspace_path="$3"
  local machine terminals live terminal name cmd first=""
  machine="$(ensure_herdr_machine "$container")"
  terminals="$(herdr_terminals_json "$config_json")"
  live="$(hc ls --json --on "$machine")" ||
    die "Herdr machine '$machine' is unavailable (check hc machine ls)"
  jq -e '.terminals | type == "array"' <<<"$live" >/dev/null ||
    die "unexpected Herdr terminal list for '$machine'"

  while IFS= read -r terminal; do
    name="$(jq -r '.name' <<<"$terminal")"
    cmd="$(jq -r '.cmd // "bash"' <<<"$terminal")"
    [[ -n "$first" ]] || first="$name"
    # hc ls excludes finished terminals by default. Preserve live named
    # terminals on re-entry; recreate missing ones, not the entire layout.
    if ! jq -e --arg name "$name" 'any(.terminals[]; .name == $name)' <<<"$live" >/dev/null; then
      hc run --bg --no-parent --on "$machine" --cwd "$workspace_path" --name "$name" -- /bin/bash -lc "$cmd" >/dev/null ||
        die "could not start Herdr terminal '$machine/$name'"
    fi
  done < <(jq -c '.[]' <<<"$terminals")

  log "Herdr workspace: $machine"
  log "List terminals: hc ls --on $machine"
  if [[ -n "$first" ]]; then
    log "Attach: hc attach $machine/$first"
    if [[ -t 0 && -t 1 ]]; then
      hc attach "$machine/$first"
    fi
  fi
}

# Forget only our transport(s); do not delete terminals or other registered
# machines. Stop/remove/rebuild must remain usable if hc is unavailable.
forget_herdr_workspace() {
  local container="$1" backend id transport registered machine
  backend="$(container_terminal_backend "$container")" || { warn "could not inspect terminal backend for $container"; return 0; }
  [[ "$backend" == herdr ]] || return 0
  if ! command -v hc >/dev/null 2>&1; then
    warn "hc unavailable; remove the stale Herdr registration for '$container' manually"
    return 0
  fi
  id="$(herdr_container_id "$container")" || { warn "could not identify $container for Herdr cleanup"; return 0; }
  transport="$(herdr_transport "$id")" || { warn "could not resolve Herdr transport for $container"; return 0; }
  registered="$(herdr_registered_names "$transport")" || {
    warn "could not list Herdr machines; remove the stale registration for '$container' manually"
    return 0
  }
  while IFS= read -r machine; do
    [[ -n "$machine" ]] || continue
    hc machine rm "$machine" >/dev/null ||
      warn "could not forget Herdr machine '$machine'; run hc machine rm $machine"
  done <<<"$registered"
}

print_herdr_plan() {
  local container="$1"
  printf '# Herdr: register %s by immutable ID, initialize missing terminals and attach if interactive\n' "$container"
}
