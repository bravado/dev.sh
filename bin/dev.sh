#!/usr/bin/env bash
set -euo pipefail

DEV_LABEL_MANAGED_KEY="dev.managed"
DEV_LABEL_MANAGED_VAL="true"
DEV_LABEL_NAME_KEY="dev.name"
DEV_LABEL_IMAGE_KEY="dev.image"
DEV_LABEL_CATALOG_KEY="dev.catalog"
DEV_LABEL_TAG_KEY="dev.tag"
DEV_LABEL_ALIASES_KEY="dev.aliases"
DEV_LABEL_DEFAULT_COMMAND_KEY="dev.default_command"
DEV_LABEL_PARAMS_KEY="dev.params"
DEV_LABEL_EXPOSED_ENV_KEY="dev.exposed_environment"

DEFAULT_NETWORK="dev_default"
PROJECT_OVERRIDE_FILE=".dev.sh.yml"
WORKSPACE_DEFAULT_CATALOG="default"
MISE_VOLUME_SPEC="${HOME%/}/.local/share/mise:/home/app/.local/share/mise"
# Legacy destination kept for backward compatibility with older containers.
WORKSPACE_MOUNT_PATH="/workspace"
CONTAINER_ENGINE="${CONTAINER_ENGINE:-}"
DEVSH_PREFIX="${DEVSH_PREFIX:-devsh_}"
YQ_FLAVOR=""

resolve_script_path() {
  local source="${BASH_SOURCE[0]}"

  while [[ -h "$source" ]]; do
    local dir
    dir="$(cd -P "$(dirname "$source")" >/dev/null 2>&1 && pwd)"
    source="$(readlink "$source")"
    [[ "$source" == /* ]] || source="${dir}/${source}"
  done

  local dir
  dir="$(cd -P "$(dirname "$source")" >/dev/null 2>&1 && pwd)"
  printf '%s/%s\n' "$dir" "$(basename "$source")"
}

SCRIPT_PATH="$(resolve_script_path)"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
CATALOG_DIR="${SCRIPT_DIR}/../catalog"
# shellcheck source=bin/herdr.sh
source "${SCRIPT_DIR}/herdr.sh"

log() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

print_shell_command() {
  local part
  local rendered=""
  for part in "$@"; do
    if [[ -n "$rendered" ]]; then
      rendered+=" "
    fi
    rendered+="$(printf '%q' "$part")"
  done
  printf '%s\n' "$rendered"
}

require_cmd() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || die "missing dependency: $cmd"
}

detect_container_engine() {
  if [[ -n "$CONTAINER_ENGINE" ]]; then
    require_cmd "$CONTAINER_ENGINE"
    return
  fi

  if command -v docker >/dev/null 2>&1; then
    CONTAINER_ENGINE="docker"
    return
  fi

  if command -v podman >/dev/null 2>&1; then
    CONTAINER_ENGINE="podman"
    return
  fi

  die "missing dependency: docker or podman"
}

container_cmd() {
  "$CONTAINER_ENGINE" "$@"
}

check_dependencies() {
  detect_container_engine
  require_cmd jq
  require_cmd yq
  detect_yq_flavor
}

detect_yq_flavor() {
  if printf '{}\n' | yq eval -o=json '.' - >/dev/null 2>&1; then
    YQ_FLAVOR="mikefarah"
    return
  fi

  if printf '{}\n' | yq -r '.' >/dev/null 2>&1; then
    YQ_FLAVOR="python"
    return
  fi

  die "unsupported yq variant; install mikefarah/yq v4+ or python-yq"
}

yaml_file_to_json() {
  local path="$1"

  case "$YQ_FLAVOR" in
    mikefarah)
      yq eval -o=json '.' "$path"
      ;;
    python)
      yq -r '.' "$path"
      ;;
    *)
      die "yq flavor not initialized"
      ;;
  esac
}

normalize_name() {
  local raw="$1"
  raw="${raw//\//_}"
  raw="${raw//:/_}"
  raw="${raw//./_}"
  printf '%s' "$raw"
}

strip_container_prefix() {
  local raw="$1"
  if [[ -n "$DEVSH_PREFIX" && "$raw" == "$DEVSH_PREFIX"* ]]; then
    printf '%s' "${raw#$DEVSH_PREFIX}"
    return
  fi
  printf '%s' "$raw"
}

resolve_tmux_session_name() {
  local container="$1"
  local config_json="${2:-}"

  local configured_session=""
  if [[ -n "$config_json" ]]; then
    configured_session="$(jq -r '."x-dev".tmux.session // empty' <<<"$config_json")"
  fi

  if [[ -n "$configured_session" ]]; then
    printf '%s' "$configured_session"
    return
  fi

  printf '%s' "main"
}

apply_container_prefix() {
  local raw="$1"
  if [[ -n "$DEVSH_PREFIX" && "$raw" == "$DEVSH_PREFIX"* ]]; then
    printf '%s' "$raw"
    return
  fi
  printf '%s%s' "$DEVSH_PREFIX" "$raw"
}

default_container_alias() {
  local raw="$1"
  strip_container_prefix "$raw"
}

container_exists() {
  local name="$1"
  container_cmd ps -a --format '{{.Names}}' | grep -Fxq "$name"
}

container_is_managed() {
  local name="$1"
  [[ "$(container_cmd inspect -f "{{ index .Config.Labels \"$DEV_LABEL_MANAGED_KEY\" }}" "$name" 2>/dev/null || true)" == "$DEV_LABEL_MANAGED_VAL" ]]
}

container_is_running() {
  local name="$1"
  [[ "$(container_cmd inspect -f '{{.State.Running}}' "$name")" == "true" ]]
}

ensure_default_network() {
  local network="$1"
  container_cmd network inspect "$network" >/dev/null 2>&1 || container_cmd network create "$network" >/dev/null
}

container_label_add_if_supported() {
  local container="$1"
  local key="$2"
  local value="$3"
  if container_cmd container update --help 2>/dev/null | grep -q -- '--label-add'; then
    container_cmd container update --label-add "${key}=${value}" "$container" >/dev/null
  fi
}

container_params_label_json() {
  local container="$1"
  local raw
  raw="$(container_cmd inspect "$container" 2>/dev/null | jq -r --arg k "$DEV_LABEL_PARAMS_KEY" '.[0].Config.Labels[$k] // empty' || true)"
  if [[ -z "$raw" ]]; then
    printf '{}\n'
    return 0
  fi

  jq -cn --arg raw "$raw" '
    ($raw | (try fromjson catch {}))
    | if type == "object" then . else {} end
  '
}

parse_volume_spec() {
  local spec="$1"
  local -n mount_ref="$2"
  local -n chown_path_ref="$3"

  mount_ref="$spec"
  chown_path_ref=""

  if [[ "$mount_ref" == *:chown ]]; then
    mount_ref="${mount_ref%:chown}"
    local src dst rest
    IFS=':' read -r src dst rest <<<"$mount_ref"
    [[ -n "$dst" ]] || die "':chown' requires a named volume source (expected <volume>:/target[:opts]:chown): $spec"

    # Support :chown only for named local volumes, not bind/path sources.
    if [[ "$src" == /* || "$src" == ./* || "$src" == ../* || "$src" == "~"* || "$src" == *"/"* || "$src" =~ ^[A-Za-z]:[\\/].* ]]; then
      die "':chown' is only supported for named volumes, not host paths: $spec"
    fi

    chown_path_ref="$dst"
  fi
}

split_image() {
  local image="$1"
  local name="${image}"
  local tag=""

  if [[ "${image##*/}" == *:* ]]; then
    name="${image%:*}"
    tag="${image##*:}"
  fi

  printf '%s\t%s\n' "$name" "$tag"
}

exec_in_container_from_command_json() {
  local container="$1"
  local command_json="$2"

  local cmd_type
  cmd_type="$(jq -r 'type' <<<"$command_json")"

  if [[ "$cmd_type" == "string" ]]; then
    local cmd
    cmd="$(jq -r '.' <<<"$command_json")"
    container_cmd exec -it "$container" bash -lc "$cmd"
    return 0
  fi

  if [[ "$cmd_type" == "array" ]]; then
    local -a cmd_parts=()
    local part
    while IFS= read -r part; do
      cmd_parts+=("$part")
    done < <(jq -r '.[]' <<<"$command_json")

    [[ ${#cmd_parts[@]} -gt 0 ]] || return 1
    container_cmd exec -it "$container" "${cmd_parts[@]}"
    return 0
  fi

  return 1
}

print_exec_in_container_from_command_json() {
  local container="$1"
  local command_json="$2"

  local cmd_type
  cmd_type="$(jq -r 'type' <<<"$command_json")"

  if [[ "$cmd_type" == "string" ]]; then
    local cmd
    cmd="$(jq -r '.' <<<"$command_json")"
    print_shell_command "$CONTAINER_ENGINE" exec -it "$container" bash -lc "$cmd"
    return 0
  fi

  if [[ "$cmd_type" == "array" ]]; then
    local -a cmd_parts=()
    local part
    while IFS= read -r part; do
      cmd_parts+=("$part")
    done < <(jq -r '.[]' <<<"$command_json")
    [[ ${#cmd_parts[@]} -gt 0 ]] || return 1
    print_shell_command "$CONTAINER_ENGINE" exec -it "$container" "${cmd_parts[@]}"
    return 0
  fi

  return 1
}

catalog_path_for_service() {
  local service="$1"
  printf '%s/%s.yml' "$CATALOG_DIR" "$service"
}

load_catalog_json() {
  local path="$1"
  if [[ -f "$path" ]]; then
    yaml_file_to_json "$path"
  else
    printf '{}\n'
  fi
}

expand_env_placeholders() {
  local input="$1"
  local output=""
  local rest="$input"

  while [[ "$rest" =~ (\$\{[A-Za-z_][A-Za-z0-9_]*\}|\$[A-Za-z_][A-Za-z0-9_]*) ]]; do
    local token="${BASH_REMATCH[1]}"
    local prefix="${rest%%"$token"*}"
    output+="$prefix"

    local var_name="$token"
    var_name="${var_name#\$\{}"
    var_name="${var_name#\$}"
    var_name="${var_name%\}}"

    output+="${!var_name-}"
    rest="${rest#*"$token"}"
  done

  output+="$rest"
  printf '%s\n' "$output"
}

expand_env_in_json_strings() {
  local input_json="$1"
  local output_json="$input_json"

  local path_b64 value_b64
  while IFS=$'\t' read -r path_b64 value_b64; do
    [[ -n "$path_b64" ]] || continue

    local path_json value_raw expanded_value
    path_json="$(printf '%s' "$path_b64" | base64 --decode)"
    value_raw="$(printf '%s' "$value_b64" | base64 --decode)"
    expanded_value="$(expand_env_placeholders "$value_raw")"

    output_json="$(
      jq -cn \
        --argjson doc "$output_json" \
        --argjson p "$path_json" \
        --arg v "$expanded_value" \
        '$doc | setpath($p; $v)'
    )"
  done < <(
    jq -r '
      paths(type == "string") as $p
      | [($p | @json | @base64), (getpath($p) | @base64)]
      | @tsv
    ' <<<"$input_json"
  )

  printf '%s\n' "$output_json"
}

load_project_override_json_for_dir() {
  local start_dir="${1:-$PWD}"
  start_dir="$(cd "$start_dir" && pwd)"

  local -a override_files=()
  local dir="$start_dir"
  while true; do
    local candidate="${dir}/${PROJECT_OVERRIDE_FILE}"
    if [[ -f "$candidate" ]]; then
      override_files+=("$candidate")
    fi

    [[ "$dir" == "/" ]] && break
    dir="$(dirname "$dir")"
  done

  local merged='{}'
  local i
  for ((i=${#override_files[@]}-1; i>=0; i--)); do
    local json_part expanded_json_part
    json_part="$(yaml_file_to_json "${override_files[$i]}")"
    expanded_json_part="$(expand_env_in_json_strings "$json_part")"
    merged="$(merge_json_objects "$merged" "$expanded_json_part")"
  done

  printf '%s\n' "$merged"
}

load_project_override_json() {
  load_project_override_json_for_dir "$PWD"
}

merge_json_objects() {
  local base="$1"
  local override="$2"
  jq -cn --argjson a "$base" --argjson b "$override" '$a * $b' | jq -c '.'
}

merge_catalog_with_project_overrides() {
  local catalog_json="$1"
  local project_json="$2"
  local catalog_name="$3"

  if [[ "$catalog_name" == "$WORKSPACE_DEFAULT_CATALOG" ]]; then
    merge_json_objects "$catalog_json" "$project_json"
    return
  fi

  printf '%s\n' "$catalog_json"
}

resolve_catalog_for_target() {
  local mode="$1"
  local target="$2"

  if [[ "$mode" == "workspace" ]]; then
    local default_catalog
    default_catalog="$(catalog_path_for_service "$WORKSPACE_DEFAULT_CATALOG")"
    [[ -f "$default_catalog" ]] || die "missing workspace catalog: $default_catalog"
    printf '%s\n' "$default_catalog"
    return
  fi

  local base_target="$target"
  local tag_ignored
  IFS=$'\t' read -r base_target tag_ignored < <(split_image "$target")

  if [[ "$base_target" =~ ^[A-Za-z0-9._-]+$ ]]; then
    local service_catalog
    service_catalog="$(catalog_path_for_service "$base_target")"
    if [[ -f "$service_catalog" ]]; then
      printf '%s\n' "$service_catalog"
      return
    fi
  fi

  local default_catalog
  default_catalog="$(catalog_path_for_service "$WORKSPACE_DEFAULT_CATALOG")"
  if [[ -f "$default_catalog" ]]; then
    printf '%s\n' "$default_catalog"
    return
  fi

  printf '%s\n' ""
}

resolve_final_image() {
  local target_image="$1"
  local catalog_image="$2"

  local input_name input_tag
  local catalog_name catalog_tag

  IFS=$'\t' read -r input_name input_tag < <(split_image "$target_image")

  if [[ -n "$catalog_image" && "$catalog_image" != "null" ]]; then
    IFS=$'\t' read -r catalog_name catalog_tag < <(split_image "$catalog_image")
  else
    catalog_name=""
    catalog_tag=""
  fi

  local final_name="${catalog_name:-$input_name}"
  local final_tag=""

  if [[ -n "$input_tag" ]]; then
    final_tag="$input_tag"
  elif [[ -n "$catalog_tag" ]]; then
    final_tag="$catalog_tag"
  else
    final_tag="latest"
  fi

  printf '%s:%s\n' "$final_name" "$final_tag"
}

get_container_aliases_csv() {
  local container="$1"
  container_cmd inspect "$container" 2>/dev/null | jq -r '
    .[0] as $c
    | ($c.Name | if type == "string" then ltrimstr("/") else "" end) as $name
    | [ $c.NetworkSettings.Networks[]?.Aliases[]? | strings | select(. != $name) ]
    | unique
    | join(",")
  ' || true
}

aliases_csv_to_array() {
  local csv="$1"
  local -n out_ref="$2"
  out_ref=()

  [[ -n "$csv" ]] || return 0
  IFS=',' read -r -a out_ref <<<"$csv"
  return 0
}

array_to_aliases_csv() {
  local -a values=("$@")
  local joined=""
  local item

  for item in "${values[@]}"; do
    [[ -n "$item" ]] || continue
    if [[ -z "$joined" ]]; then
      joined="$item"
    else
      joined+=",$item"
    fi
  done

  printf '%s\n' "$joined"
}

find_container_by_alias() {
  local alias="$1"
  local name aliases_csv

  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    aliases_csv="$(get_container_aliases_csv "$name")"
    [[ -n "$aliases_csv" ]] || continue

    local aliases
    IFS=',' read -r -a aliases <<<"$aliases_csv"

    local a
    for a in "${aliases[@]}"; do
      if [[ "$a" == "$alias" ]]; then
        printf '%s\n' "$name"
        return 0
      fi
    done
  done < <(container_cmd ps -a --filter "label=${DEV_LABEL_MANAGED_KEY}=${DEV_LABEL_MANAGED_VAL}" --format '{{.Names}}')

  return 1
}

resolve_container_identifier() {
  local identifier="$1"

  if container_exists "$identifier" && container_is_managed "$identifier"; then
    printf '%s\n' "$identifier"
    return
  fi

  local by_alias
  if by_alias="$(find_container_by_alias "$identifier")"; then
    printf '%s\n' "$by_alias"
    return
  fi

  die "managed container not found for identifier: $identifier"
}

maybe_resolve_container_identifier() {
  local identifier="$1"

  if container_exists "$identifier" && container_is_managed "$identifier"; then
    printf '%s\n' "$identifier"
    return 0
  fi

  local by_alias
  if by_alias="$(find_container_by_alias "$identifier")"; then
    printf '%s\n' "$by_alias"
    return 0
  fi

  return 1
}

find_container_by_workspace_path() {
  local workspace_path="$1"
  local name
  local matched=""

  while IFS= read -r name; do
    [[ -n "$name" ]] || continue

    local source
    source="$(workspace_source_for_container "$name")"

    if [[ "$source" == "$workspace_path" ]]; then
      if [[ -n "$matched" ]]; then
        die "multiple managed containers map to workspace '$workspace_path': '$matched', '$name' (use --name to disambiguate)"
      fi
      matched="$name"
    fi
  done < <(container_cmd ps -a --filter "label=${DEV_LABEL_MANAGED_KEY}=${DEV_LABEL_MANAGED_VAL}" --format '{{.Names}}')

  [[ -n "$matched" ]] || return 1
  printf '%s\n' "$matched"
}

workspace_source_for_container() {
  local container="$1"

  container_cmd inspect "$container" 2>/dev/null \
    | jq -r --arg legacy_dst "$WORKSPACE_MOUNT_PATH" '
      (
        .[0].Config.WorkingDir as $working_dir
        | if ($working_dir // "") != "" then
            [ .[0].Mounts[]?
              | select(.Type == "bind" and (.Source // "") != "" and (.Destination // "") == $working_dir)
              | .Source
            ][0]
          else
            null
          end
      ) // (
        [ .[0].Mounts[]?
          | select((.Destination // "") == $legacy_dst and (.Source // "") != "")
          | .Source
        ][0]
      ) // (
        [ .[0].Mounts[]?
          | select(.Type == "bind" and (.Source // "") != "" and (.Destination // "") != "")
          | select(.Source == .Destination)
          | .Source
        ][0]
      ) // ""
    ' \
    | head -n1
}

workspace_container_path_for_container() {
  local container="$1"

  container_cmd inspect "$container" 2>/dev/null \
    | jq -r --arg legacy_dst "$WORKSPACE_MOUNT_PATH" '
      (
        .[0].Config.WorkingDir as $working_dir
        | if ($working_dir // "") != "" then
            [ .[0].Mounts[]?
              | select(.Type == "bind" and (.Source // "") != "" and (.Destination // "") == $working_dir)
              | .Destination
            ][0]
          else
            null
          end
      ) // (
        [ .[0].Mounts[]?
          | select((.Destination // "") == $legacy_dst and (.Source // "") != "")
          | .Destination
        ][0]
      ) // (
        [ .[0].Mounts[]?
          | select(.Type == "bind" and (.Source // "") != "" and (.Destination // "") != "")
          | select(.Source == .Destination)
          | .Destination
        ][0]
      ) // ""
    ' \
    | head -n1
}

assert_alias_unique() {
  local alias="$1"
  local existing

  if existing="$(find_container_by_alias "$alias")"; then
    die "alias '$alias' already exists on container '$existing'"
  fi
}

get_container_networks() {
  local container="$1"
  container_cmd inspect "$container" | jq -r '.[0].NetworkSettings.Networks | keys[]'
}

reconnect_container_network_with_aliases() {
  local container="$1"
  local network="$2"
  local aliases_csv="$3"
  local container_alias
  container_alias="$(default_container_alias "$container")"

  local -a aliases=()
  aliases_csv_to_array "$aliases_csv" aliases

  container_cmd network disconnect "$network" "$container" >/dev/null

  local -a args=("$CONTAINER_ENGINE" network connect)
  args+=(--alias "$container")
  if [[ "$container_alias" != "$container" ]]; then
    args+=(--alias "$container_alias")
  fi

  local a
  for a in "${aliases[@]}"; do
    [[ -n "$a" ]] || continue
    [[ "$a" != "$container" ]] || continue
    [[ "$a" != "$container_alias" ]] || continue
    args+=(--alias "$a")
  done

  args+=("$network" "$container")
  "${args[@]}" >/dev/null
}

reconnect_all_networks_for_aliases() {
  local container="$1"
  local aliases_csv="$2"
  local network

  while IFS= read -r network; do
    [[ -n "$network" ]] || continue
    reconnect_container_network_with_aliases "$container" "$network" "$aliases_csv"
  done < <(get_container_networks "$container")
}

label_update_aliases() {
  local container="$1"
  local aliases_csv="$2"
  container_label_add_if_supported "$container" "$DEV_LABEL_ALIASES_KEY" "$aliases_csv"
}

add_alias_to_container() {
  local container="$1"
  local alias="$2"

  [[ "$alias" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid alias: $alias"
  assert_alias_unique "$alias"

  local current_csv
  current_csv="$(get_container_aliases_csv "$container")"
  local aliases=()
  aliases_csv_to_array "$current_csv" aliases

  local existing
  for existing in "${aliases[@]}"; do
    [[ "$existing" != "$alias" ]] || die "alias '$alias' already attached to '$container'"
  done

  aliases+=("$alias")
  local updated_csv
  updated_csv="$(array_to_aliases_csv "${aliases[@]}")"

  label_update_aliases "$container" "$updated_csv"
  reconnect_all_networks_for_aliases "$container" "$updated_csv"
}

remove_alias_from_container() {
  local container="$1"
  local alias="$2"
  local current_csv
  current_csv="$(get_container_aliases_csv "$container")"

  local aliases=()
  aliases_csv_to_array "$current_csv" aliases

  local updated=()
  local found="false"
  local a
  for a in "${aliases[@]}"; do
    if [[ "$a" == "$alias" ]]; then
      found="true"
      continue
    fi
    updated+=("$a")
  done

  [[ "$found" == "true" ]] || die "alias '$alias' not found on '$container'"

  local updated_csv
  updated_csv="$(array_to_aliases_csv "${updated[@]}")"
  label_update_aliases "$container" "$updated_csv"
  reconnect_all_networks_for_aliases "$container" "$updated_csv"
}

print_ps() {
  printf '%-2s %-36s %-30s %s\n' "R" "NAME (WORKSPACE)" "IMAGE" "PARAMS"
  local home_dir
  home_dir="${HOME%/}"

  local name
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue

    local image status workspace params run_flag display_name name_with_workspace
    image="$(container_cmd inspect -f '{{.Config.Image}}' "$name")"
    status="$(container_cmd inspect -f '{{.State.Status}}' "$name")"
    display_name="$(strip_container_prefix "$name")"
    workspace="$(workspace_source_for_container "$name")"
    params="$(
      container_cmd inspect "$name" 2>/dev/null \
        | jq -r --arg k "$DEV_LABEL_PARAMS_KEY" '
            .[0].Config.Labels[$k] // ""
            | if . == "" then "" else ((try fromjson catch {}) | if type=="object" and (length>0) then tojson else "" end) end
          '
    )"
    if [[ "$status" == "running" ]]; then
      run_flag="*"
    else
      run_flag=" "
    fi

    if [[ -n "$workspace" ]]; then
      if [[ -n "$home_dir" && "$workspace" == "$home_dir" ]]; then
        workspace="~"
      elif [[ -n "$home_dir" && "$workspace" == "$home_dir/"* ]]; then
        workspace="~${workspace#$home_dir}"
      fi
      name_with_workspace="${display_name} (${workspace})"
    else
      name_with_workspace="$display_name"
    fi

    printf '%-2s %-36s %-30s %s\n' "$run_flag" "$name_with_workspace" "$image" "${params:-}"
  done < <(container_cmd ps -a --filter "label=${DEV_LABEL_MANAGED_KEY}=${DEV_LABEL_MANAGED_VAL}" --format '{{.Names}}' | sort)
}

render_template_with_context() {
  local template="$1"
  local context_json="$2"
  local output="$template"

  local key value
  while IFS=$'\t' read -r key value; do
    [[ -n "$key" ]] || continue
    output="${output//\{\{$key\}\}/$value}"
  done < <(
    jq -r '
      paths(scalars) as $p
      | [($p[-1] | tostring), (getpath($p) | tostring)]
      | @tsv
    ' <<<"$context_json"
  )

  printf '%s\n' "$output"
}

print_info() {
  local identifier="$1"
  local container
  container="$(resolve_container_identifier "$identifier")"

  local inspect
  inspect="$(container_cmd inspect "$container")"

  local image status
  image="$(jq -r '.[0].Config.Image' <<<"$inspect")"
  status="$(jq -r '.[0].State.Status' <<<"$inspect")"

  printf 'Container: %s\n' "$container"
  printf 'Image: %s\n' "$image"
  printf 'Status: %s\n' "$status"
  local backend_label
  backend_label="$(jq -r '.[0].Config.Labels["dev.terminal_backend"] // empty' <<<"$inspect")"
  if [[ -n "$backend_label" ]]; then
    printf 'Terminal backend: %s\n' "$backend_label"
  fi
  printf '\n'

  printf 'Ports:\n'
  local ports
  ports="$(jq -r '
    .[0].NetworkSettings.Ports
    | to_entries[]?
    | if .value == null then
        "  \(.key) -> unpublished"
      else
        .value[] | "  \(.key | split("/")[0]) -> \(.HostIp):\(.HostPort)"
      end
  ' <<<"$inspect")"

  if [[ -z "$ports" ]]; then
    printf '  (none)\n'
  else
    printf '%s\n' "$ports"
  fi

  local connection_tpl
  connection_tpl="$(jq -r '.[0].Config.Labels["dev.connection_template"] // empty' <<<"$inspect")"

  if [[ -n "$connection_tpl" ]]; then
    local host_port
    host_port="$(jq -r '
      .[0].NetworkSettings.Ports
      | to_entries[]?
      | select(.value != null)
      | .value[0].HostPort
      | select(. != null)
      | .
      ' <<<"$inspect" | head -n1)"

    local catalog_name catalog_path catalog_json project_json merged_config context_json rendered
    catalog_name="$(jq -r --arg k "$DEV_LABEL_CATALOG_KEY" '.[0].Config.Labels[$k] // empty' <<<"$inspect")"
    catalog_path="$(catalog_path_for_service "$catalog_name")"
    catalog_json="$(load_catalog_json "$catalog_path")"
    project_json="$(load_project_override_json)"
    merged_config="$(merge_catalog_with_project_overrides "$catalog_json" "$project_json" "$catalog_name")"
    context_json="$(jq -cn \
      --argjson cfg "$merged_config" \
      --arg name "$container" \
      --arg image "$image" \
      --arg host "localhost" \
      --arg port "${host_port:-}" \
      '$cfg + {name:$name, image:$image, host:$host, port:$port}')"
    rendered="$(render_template_with_context "$connection_tpl" "$context_json")"

    printf '\nConnection:\n  %s\n' "$rendered"
  fi
}

start_container_if_needed() {
  local name="$1"
  if ! container_is_running "$name"; then
    container_cmd start "$name" >/dev/null
  fi
}

install_workspace_tools() {
  local container="$1"
  local workspace_path="$2"

  [[ -n "$workspace_path" && -f "$workspace_path/mise.toml" ]] || return 0
  container_cmd exec -w "$workspace_path" "$container" /usr/local/bin/mise install
}

ensure_tmux_session_exists() {
  local container="$1"
  local session="$2"
  local start_dir="${3:-}"

  container_cmd exec "$container" tmux set-option -g default-shell /bin/bash
  container_cmd exec "$container" tmux set-option -g default-command 'exec /bin/bash'

  if [[ -n "$start_dir" ]]; then
    container_cmd exec "$container" tmux set-option -g default-path "$start_dir" >/dev/null 2>&1 || true
    container_cmd exec "$container" tmux set-option -t "$session" default-path "$start_dir" >/dev/null 2>&1 || true
  fi

  if ! container_cmd exec "$container" tmux has-session -t "$session" >/dev/null 2>&1; then
    if [[ -n "$start_dir" ]]; then
      container_cmd exec "$container" tmux new-session -d -s "$session" -c "$start_dir" 'exec /bin/bash'
    else
      container_cmd exec "$container" tmux new-session -d -s "$session" 'exec /bin/bash'
    fi
  fi

  # Sync PATH after the target session exists; never fail session startup on env sync.
  sync_tmux_environment "$container" "$session" >/dev/null 2>&1 || true
}

sync_tmux_environment() {
  local container="$1"
  local session="${2:-}"
  container_cmd exec "$container" sh -lc '
    session="$1"
    path_value=""
    pane_pid=""

    if [ -n "$session" ]; then
      pane_pid="$(tmux list-panes -t "$session" -F "#{pane_active} #{pane_pid}" 2>/dev/null | sed -n "s/^1 //p" | head -n1)"
    fi

    if [ -n "$pane_pid" ] && [ -r "/proc/$pane_pid/environ" ]; then
      path_value="$(tr "\0" "\n" <"/proc/$pane_pid/environ" | sed -n "s/^PATH=//p" | head -n1)"
    fi

    if [ -z "$path_value" ]; then
      path_value="$(printenv PATH)"
    fi

    tmux set-environment -g PATH "$path_value"
    if [ -n "$session" ] && tmux has-session -t "$session" 2>/dev/null; then
      tmux set-environment -t "$session" PATH "$path_value"
    fi
  ' sh "$session"
}

attach_tmux_session() {
  local container="$1"
  local session="${2:-}"
  local start_dir="${3:-}"
  local tries=30
  local i

  for ((i=1; i<=tries; i++)); do
    # Reuse the target session by detaching any existing client first.
    if [[ -n "$session" ]]; then
      if container_cmd exec -it "$container" tmux attach-session -d -t "$session"; then
        return 0
      fi
    elif container_cmd exec -it "$container" tmux attach-session -d; then
      return 0
    fi

    # Ensure a usable session exists even during first-boot races.
    if [[ -n "$session" ]]; then
      ensure_tmux_session_exists "$container" "$session" "$start_dir" >/dev/null 2>&1 || true
    elif ! container_cmd exec "$container" tmux ls >/dev/null 2>&1; then
      container_cmd exec "$container" tmux new-session -d 'exec /bin/bash' >/dev/null 2>&1 || true
    fi
    sleep 0.2
  done

  die "failed to attach tmux session in container '$container'"
}

apply_tmux_layout() {
  local container="$1"
  local config_json="$2"
  local reset="$3"
  local start_dir="${4:-}"

  local session
  session="$(resolve_tmux_session_name "$container" "$config_json")"

  if [[ "$reset" == "true" ]]; then
    container_cmd exec "$container" bash -lc "tmux kill-session -t $(printf '%q' "$session") 2>/dev/null || true"
  fi

  ensure_tmux_session_exists "$container" "$session" "$start_dir"

  local windows_count
  windows_count="$(jq -r '."x-dev".tmux.windows // [] | length' <<<"$config_json")"
  [[ "$windows_count" -gt 0 ]] || return

  local idx
  for ((idx=0; idx<windows_count; idx++)); do
    local window_json
    window_json="$(jq -c --argjson i "$idx" '."x-dev".tmux.windows[$i]' <<<"$config_json")"

    local window_name layout window_target
    window_name="$(jq -r '.name // empty' <<<"$window_json")"
    [[ -n "$window_name" ]] || window_name="window-$idx"
    layout="$(jq -r '.layout // empty' <<<"$window_json")"

    if [[ "$idx" -eq 0 ]]; then
      window_target="$(container_cmd exec "$container" tmux list-windows -t "$session" -F '#{window_id}' | head -n1)"
      [[ -n "$window_target" ]] || die "failed to resolve initial tmux window for session '$session'"
      container_cmd exec "$container" tmux rename-window -t "$window_target" "$window_name"
    else
      window_target="$(container_cmd exec "$container" tmux new-window -t "$session" -n "$window_name" -P -F '#{window_id}')"
      [[ -n "$window_target" ]] || die "failed to create tmux window '$window_name' for session '$session'"
    fi

    local panes_count
    panes_count="$(jq -r '.panes // [] | length' <<<"$window_json")"

    if [[ "$panes_count" -eq 0 ]]; then
      panes_count=1
    fi

    local first_pane
    first_pane="$(container_cmd exec "$container" tmux list-panes -t "$window_target" -F '#{pane_id}' | head -n1)"
    [[ -n "$first_pane" ]] || die "failed to resolve first pane for ${session}:${idx}"

    local -a pane_ids=("$first_pane")
    local has_custom_splits="false"

    local pane_idx
    for ((pane_idx=1; pane_idx<panes_count; pane_idx++)); do
      local pane_json split_mode size_percent target_ref target_pane
      pane_json="$(jq -c --argjson p "$pane_idx" '.panes[$p] // {}' <<<"$window_json")"

      split_mode="$(jq -r '.split // empty' <<<"$pane_json")"
      size_percent="$(jq -r '.size_percent // empty' <<<"$pane_json")"
      target_ref="$(jq -r '.target // empty' <<<"$pane_json")"

      target_pane="${pane_ids[$((pane_idx-1))]}"
      if [[ -n "$target_ref" ]]; then
        [[ "$target_ref" =~ ^[0-9]+$ ]] || die "invalid tmux pane target index: $target_ref"
        [[ "$target_ref" -lt "${#pane_ids[@]}" ]] || die "tmux pane target out of range: $target_ref"
        target_pane="${pane_ids[$target_ref]}"
        has_custom_splits="true"
      fi

      local -a split_args=()
      case "$split_mode" in
        "" )
          ;;
        h|horizontal)
          split_args+=("-h")
          has_custom_splits="true"
          ;;
        v|vertical)
          split_args+=("-v")
          has_custom_splits="true"
          ;;
        *)
          die "invalid tmux split value '$split_mode' (expected h|horizontal|v|vertical)"
          ;;
      esac

      if [[ -n "$size_percent" ]]; then
        [[ "$size_percent" =~ ^[0-9]+$ ]] || die "invalid tmux size_percent: $size_percent"
        [[ "$size_percent" -ge 1 && "$size_percent" -le 99 ]] || die "tmux size_percent must be 1..99"
        split_args+=("-p" "$size_percent")
        has_custom_splits="true"
      fi

      local new_pane
      new_pane="$(container_cmd exec "$container" tmux split-window -t "$target_pane" -d "${split_args[@]}" -P -F '#{pane_id}')"
      [[ -n "$new_pane" ]] || die "failed to create tmux pane in $window_target"
      pane_ids+=("$new_pane")
    done

    if [[ -n "$layout" && "$has_custom_splits" == "false" ]]; then
      container_cmd exec "$container" tmux select-layout -t "$window_target" "$layout"
    fi

    for ((pane_idx=0; pane_idx<panes_count; pane_idx++)); do
      local pane_cmd pane_target
      pane_cmd="$(jq -r --argjson p "$pane_idx" '.panes[$p].cmd // "bash"' <<<"$window_json")"
      pane_target="${pane_ids[$pane_idx]}"
      case "$pane_cmd" in
        bash|/bin/bash|sh|/bin/sh)
          # Pane already starts with a shell by default; avoid shell-in-shell.
          ;;
        *)
          container_cmd exec "$container" tmux send-keys -t "$pane_target" "$pane_cmd" C-m
          ;;
      esac
    done
  done
}

collect_docker_run_args_from_config() {
  local config_json="$1"
  local -n out_ref="$2"

  out_ref=()

  local p
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    out_ref+=("-p" "$p")
  done < <(jq -r '.ports // [] | .[]' <<<"$config_json")

  local env_type
  env_type="$(jq -r '.environment | type? // "null"' <<<"$config_json")"
  if [[ "$env_type" == "object" ]]; then
    while IFS=$'\t' read -r k v; do
      out_ref+=("-e" "${k}=${v}")
    done < <(jq -r '.environment | to_entries[] | [.key, (.value|tostring)] | @tsv' <<<"$config_json")
  elif [[ "$env_type" == "array" ]]; then
    while IFS= read -r e; do
      out_ref+=("-e" "$e")
    done < <(jq -r '.environment[]' <<<"$config_json")
  fi

  while IFS= read -r v; do
    [[ -n "$v" ]] || continue
    local mount_spec chown_path_ignored
    parse_volume_spec "$v" mount_spec chown_path_ignored
    out_ref+=("-v" "$mount_spec")
  done < <(jq -r '.volumes // [] | .[]' <<<"$config_json")

  local wd
  wd="$(jq -r '.working_dir // empty' <<<"$config_json")"
  if [[ -n "$wd" ]]; then
    out_ref+=("-w" "$wd")
  fi

  local -A seen_security_opt=()
  local security_opt
  while IFS= read -r security_opt; do
    [[ -n "$security_opt" ]] || continue
    if [[ -z "${seen_security_opt[$security_opt]+x}" ]]; then
      seen_security_opt["$security_opt"]=1
      out_ref+=(--security-opt "$security_opt")
    fi
  done < <(
    jq -r '
      .security_opt // []
      | if type == "array" then . else [.] end
      | .[]
      | tostring
    ' <<<"$config_json"
  )

  local -A seen_cap_add=()
  local cap_add
  while IFS= read -r cap_add; do
    [[ -n "$cap_add" ]] || continue
    if [[ -z "${seen_cap_add[$cap_add]+x}" ]]; then
      seen_cap_add["$cap_add"]=1
      out_ref+=(--cap-add "$cap_add")
    fi
  done < <(
    jq -r '
      .cap_add // []
      | if type == "array" then . else [.] end
      | .[]
      | tostring
    ' <<<"$config_json"
  )

  local -A seen_device=()
  local device
  while IFS= read -r device; do
    [[ -n "$device" ]] || continue
    if [[ -z "${seen_device[$device]+x}" ]]; then
      seen_device["$device"]=1
      out_ref+=(--device "$device")
    fi
  done < <(
    jq -r '
      .devices // []
      | if type == "array" then . else [.] end
      | .[]
      | tostring
    ' <<<"$config_json"
  )

  local -A seen_sysctl=()
  local sysctl
  while IFS= read -r sysctl; do
    [[ -n "$sysctl" ]] || continue
    # Normalize accidental quoted RHS forms like key="a b" or key='a b'.
    if [[ "$sysctl" =~ ^([^=]+)=\"(.*)\"$ ]]; then
      sysctl="${BASH_REMATCH[1]}=${BASH_REMATCH[2]}"
    elif [[ "$sysctl" =~ ^([^=]+)=\'(.*)\'$ ]]; then
      sysctl="${BASH_REMATCH[1]}=${BASH_REMATCH[2]}"
    fi
    if [[ -z "${seen_sysctl[$sysctl]+x}" ]]; then
      seen_sysctl["$sysctl"]=1
      out_ref+=(--sysctl "$sysctl")
    fi
  done < <(
    jq -r '
      .sysctl // []
      | if type == "object" then
          [to_entries[] | "\(.key)=\(.value|tostring)"]
        elif type == "array" then
          [.[] | tostring]
        else
          [tostring]
        end
      | .[]
    ' <<<"$config_json"
  )
}

build_exposed_environment_json() {
  local config_json="$1"
  local cli_params_json="$2"
  local container_name="$3"
  local final_image="$4"

  local env_json env_type
  env_json="$(jq -c '."x-dev".environment // {}' <<<"$config_json")"
  env_type="$(jq -r 'type? // "null"' <<<"$env_json")"

  if [[ "$env_type" != "object" && "$env_type" != "array" ]]; then
    printf '{}\n'
    return
  fi

  local context_json
  context_json="$(jq -cn \
    --argjson cfg "$config_json" \
    --argjson cli "$cli_params_json" \
    --arg name "$container_name" \
    --arg image "$final_image" \
    '$cfg * $cli + {name:$name, image:$image, host:$name}'
  )"

  local result='{}'
  if [[ "$env_type" == "object" ]]; then
    local k v rendered
    while IFS=$'\t' read -r k v; do
      [[ -n "$k" ]] || continue
      rendered="$(render_template_with_context "$v" "$context_json")"
      result="$(jq -cn --argjson base "$result" --arg key "$k" --arg value "$rendered" '$base + {($key):$value}')"
    done < <(jq -r 'to_entries[] | [.key, (.value|tostring)] | @tsv' <<<"$env_json")
  else
    local e k v rendered
    while IFS= read -r e; do
      [[ "$e" == *=* ]] || continue
      k="${e%%=*}"
      v="${e#*=}"
      rendered="$(render_template_with_context "$v" "$context_json")"
      result="$(jq -cn --argjson base "$result" --arg key "$k" --arg value "$rendered" '$base + {($key):$value}')"
    done < <(jq -r '.[] | tostring' <<<"$env_json")
  fi

  printf '%s\n' "$result"
}

collect_reference_environment_args() {
  local config_json="$1"
  local -n out_ref="$2"
  out_ref=()

  local -A seen_containers=()
  local req_container_name
  while IFS= read -r req_container_name; do
    [[ -n "$req_container_name" ]] || continue

    local ref_container
    ref_container="$(maybe_resolve_container_identifier "$req_container_name" 2>/dev/null || true)"
    [[ -n "$ref_container" ]] || continue
    if [[ -n "${seen_containers[$ref_container]+x}" ]]; then
      continue
    fi
    seen_containers["$ref_container"]=1

    local exposed_env_json
    exposed_env_json="$(container_cmd inspect "$ref_container" 2>/dev/null | jq -c --arg k "$DEV_LABEL_EXPOSED_ENV_KEY" '
      .[0].Config.Labels[$k] // {}
      | if type == "string" then (try fromjson catch {}) else . end
      | if type == "object" then with_entries(.value |= tostring) else {} end
    ')"

    local k v
    while IFS=$'\t' read -r k v; do
      [[ -n "$k" ]] || continue
      out_ref+=("-e" "${k}=${v}")
    done < <(jq -r 'to_entries[] | [.key, .value] | @tsv' <<<"$exposed_env_json")
  done < <(
    jq -r '
      ."x-dev".requires // []
      | .[]
      | strings
    ' <<<"$config_json"
  )
}

resolve_gid_for_host_path() {
  local path="$1"
  if [[ ! -e "$path" ]]; then
    return 1
  fi
  stat -c '%g' "$path" 2>/dev/null
}

collect_group_add_args_from_config() {
  local config_json="$1"
  local -n out_ref="$2"
  out_ref=()

  local -A seen=()

  add_group_spec_once() {
    local spec="$1"
    [[ -n "$spec" ]] || return 0
    if [[ -z "${seen[$spec]+x}" ]]; then
      seen["$spec"]=1
      out_ref+=("$spec")
    fi
  }

  local g
  while IFS= read -r g; do
    [[ -n "$g" ]] || continue

    case "$g" in
      docker-sock|docker.sock)
        local docker_sock_gid
        if docker_sock_gid="$(resolve_gid_for_host_path "/var/run/docker.sock")"; then
          add_group_spec_once "$docker_sock_gid"
        else
          warn "x-dev.user.additional_groups includes '$g' but /var/run/docker.sock is not available on host"
        fi
        ;;
      sock:*)
        local sock_path sock_gid
        sock_path="${g#sock:}"
        if [[ -z "$sock_path" ]]; then
          warn "ignoring invalid additional group value: $g"
          continue
        fi
        if sock_gid="$(resolve_gid_for_host_path "$sock_path")"; then
          add_group_spec_once "$sock_gid"
        else
          warn "x-dev.user.additional_groups path not found: $sock_path"
        fi
        ;;
      *)
        add_group_spec_once "$g"
        ;;
    esac
  done < <(
    jq -r '
      ."x-dev".user.additional_groups // []
      | if type == "array" then . else [.] end
      | .[]
      | tostring
    ' <<<"$config_json"
  )

  local auto_from_docker_sock
  auto_from_docker_sock="$(jq -r '."x-dev".user.auto_group_from_docker_sock // true' <<<"$config_json")"

  if [[ "$auto_from_docker_sock" == "true" ]]; then
    local mount_spec
    while IFS= read -r mount_spec; do
      [[ -n "$mount_spec" ]] || continue

      local src dst rest
      IFS=':' read -r src dst rest <<<"$mount_spec"
      [[ "$dst" == "/var/run/docker.sock" ]] || continue

      local docker_sock_gid
      if docker_sock_gid="$(resolve_gid_for_host_path "$src")"; then
        add_group_spec_once "$docker_sock_gid"
      elif docker_sock_gid="$(resolve_gid_for_host_path "/var/run/docker.sock")"; then
        add_group_spec_once "$docker_sock_gid"
      else
        warn "docker.sock is mounted but its group id could not be resolved for --group-add"
      fi
    done < <(
      jq -r '.volumes // [] | .[]' <<<"$config_json" | while IFS= read -r v; do
        local mount_spec chown_path_ignored
        parse_volume_spec "$v" mount_spec chown_path_ignored
        printf '%s\n' "$mount_spec"
      done
    )
  fi
}

collect_chown_paths_from_config() {
  local config_json="$1"
  local -n out_ref="$2"
  out_ref=()

  local v
  while IFS= read -r v; do
    [[ -n "$v" ]] || continue
    local mount_spec chown_path
    parse_volume_spec "$v" mount_spec chown_path
    [[ -n "$chown_path" ]] || continue

    local exists="false"
    local current
    for current in "${out_ref[@]}"; do
      if [[ "$current" == "$chown_path" ]]; then
        exists="true"
        break
      fi
    done
    [[ "$exists" == "true" ]] || out_ref+=("$chown_path")
  done < <(jq -r '.volumes // [] | .[]' <<<"$config_json")
}

chown_paths_array_to_json() {
  local -a paths=("$@")
  if [[ ${#paths[@]} -eq 0 ]]; then
    printf '[]\n'
    return
  fi
  printf '%s\n' "${paths[@]}" | jq -Rsc 'split("\n")[:-1]'
}

apply_chown_paths_json() {
  local container="$1"
  local chown_paths_json="$2"

  local json_type
  json_type="$(jq -r 'type' <<<"$chown_paths_json" 2>/dev/null || true)"
  [[ "$json_type" == "array" ]] || return 0

  local path
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    container_cmd exec --user root "$container" bash -lc \
      "if [[ -e $(printf '%q' "$path") ]]; then chown -R app:app $(printf '%q' "$path"); fi" >/dev/null 2>&1 || true
  done < <(jq -r '.[] | select(type=="string" and length > 0)' <<<"$chown_paths_json")
}

ensure_required_containers_started() {
  local config_json="$1"

  local req_container_name
  while IFS= read -r req_container_name; do
    [[ -n "$req_container_name" ]] || continue
    "$SCRIPT_PATH" "$req_container_name"
  done < <(
    jq -r '
      ."x-dev".requires // []
      | .[]
      | strings
    ' <<<"$config_json"
  )
}

compose_connection_context() {
  local config_json="$1"
  local cli_params_json="$2"

  jq -cn \
    --argjson cfg "$config_json" \
    --argjson cli "$cli_params_json" \
    '$cfg * $cli'
}

load_workspace_config_json_for_dir() {
  local workspace_path="$1"
  local catalog_path catalog_json project_json

  catalog_path="$(catalog_path_for_service "$WORKSPACE_DEFAULT_CATALOG")"
  [[ -f "$catalog_path" ]] || die "missing workspace catalog: $catalog_path"

  catalog_json="$(load_catalog_json "$catalog_path")"
  project_json="$(load_project_override_json_for_dir "$workspace_path")"
  merge_catalog_with_project_overrides "$catalog_json" "$project_json" "$WORKSPACE_DEFAULT_CATALOG"
}

add_builtin_defaults_to_config() {
  local config_json="$1"
  local catalog_name="$2"
  local mode="${3:-image}"

  # Do not implicitly share writable runtime executables between Herdr
  # projects. Explicit user-configured mounts are still respected.
  if [[ "$mode" == workspace && "$(workspace_terminal_backend "$config_json")" == herdr ]]; then
    printf '%s\n' "$config_json"
    return
  fi

  if [[ "$catalog_name" != "$WORKSPACE_DEFAULT_CATALOG" ]]; then
    printf '%s\n' "$config_json"
    return
  fi

  jq --arg mise_volume "$MISE_VOLUME_SPEC" '
    if any((.volumes // [])[]?; ((split(":"))[1] // "") == "/home/app/.local/share/mise") then
      .
    else
      .volumes = ((.volumes // []) + [$mise_volume])
    end
  ' <<<"$config_json"
}

parse_run_flags() {
  local -n alias_ref="$1"
  local -n network_ref="$2"
  local -n name_ref="$3"
  local -n tmux_reset_ref="$4"
  local -n rebuild_ref="$5"
  local -n dry_run_ref="$6"
  local -n cli_params_json_ref="$7"
  local -n image_ref="$8"
  local -n exec_opts_ref="$9"
  local -n cmd_ref="${10}"
  shift 10

  alias_ref=""
  network_ref="$DEFAULT_NETWORK"
  name_ref=""
  tmux_reset_ref="false"
  rebuild_ref="false"
  dry_run_ref="false"
  cli_params_json_ref='{}'
  image_ref=""
  exec_opts_ref=()
  cmd_ref=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --alias)
        [[ $# -ge 2 ]] || die "--alias requires a value"
        alias_ref="$2"
        shift 2
        ;;
      --network)
        [[ $# -ge 2 ]] || die "--network requires a value"
        network_ref="$2"
        shift 2
        ;;
      --name)
        [[ $# -ge 2 ]] || die "--name requires a value"
        name_ref="$2"
        shift 2
        ;;
      --tmux-reset)
        tmux_reset_ref="true"
        shift
        ;;
      --rebuild)
        rebuild_ref="true"
        shift
        ;;
      --dry-run)
        dry_run_ref="true"
        shift
        ;;
      --image)
        [[ $# -ge 2 ]] || die "--image requires a value"
        image_ref="$2"
        shift 2
        ;;
      --image=*)
        image_ref="${1#*=}"
        [[ -n "$image_ref" ]] || die "--image requires a value"
        shift
        ;;
      --user)
        [[ $# -ge 2 ]] || die "--user requires a value"
        exec_opts_ref+=(--user "$2")
        shift 2
        ;;
      --)
        shift
        cmd_ref=("$@")
        break
        ;;
      --*=*)
        local key="${1%%=*}"
        key="${key#--}"
        local val="${1#*=}"
        cli_params_json_ref="$(jq -cn --argjson base "$cli_params_json_ref" --arg k "$key" --arg v "$val" '$base + {($k):$v}')"
        shift
        ;;
      --*)
        if [[ $# -ge 2 && "$2" != --* ]]; then
          local key2="${1#--}"
          local val2="$2"
          cli_params_json_ref="$(jq -cn --argjson base "$cli_params_json_ref" --arg k "$key2" --arg v "$val2" '$base + {($k):$v}')"
          shift 2
        else
          die "flag requires value: $1"
        fi
        ;;
      *)
        cmd_ref=("$@")
        break
        ;;
    esac
  done
}

build_create_command() {
  local mode="$1"
  local container_name="$2"
  local final_image="$3"
  local catalog_name="$4"
  local final_tag="$5"
  local aliases_csv="$6"
  local network="$7"
  local config_json="$8"
  local cli_params_json="${9:-"{}"}"
  local workspace_dir="${10:-}"
  local dry_run="${11:-false}"
  local current_uid current_gid
  current_uid="$(id -u)"
  current_gid="$(id -g)"
  local container_hostname
  container_hostname="$(default_container_alias "$container_name")"
  local container_alias
  container_alias="$(default_container_alias "$container_name")"

  local -a args=("$CONTAINER_ENGINE" create --name "$container_name")
  local privileged_mode
  privileged_mode="$(jq -r '.privileged // false' <<<"$config_json")"
  case "$privileged_mode" in
    true)
      args+=(--privileged)
      ;;
    false)
      ;;
    *)
      die "invalid 'privileged' value in config (expected boolean true/false)"
      ;;
  esac

  args+=(--hostname "$container_hostname")

  args+=(--label "${DEV_LABEL_MANAGED_KEY}=${DEV_LABEL_MANAGED_VAL}")
  args+=(--label "${DEV_LABEL_NAME_KEY}=${container_name}")
  args+=(--label "${DEV_LABEL_IMAGE_KEY}=${final_image}")
  args+=(--label "${DEV_LABEL_CATALOG_KEY}=${catalog_name}")
  args+=(--label "${DEV_LABEL_TAG_KEY}=${final_tag}")
  args+=(--label "${DEV_LABEL_ALIASES_KEY}=${aliases_csv}")
  args+=(--label "${DEV_LABEL_PARAMS_KEY}=$(jq -c '.' <<<"$cli_params_json")")

  local default_command_label
  default_command_label="$(jq -c '."x-dev".default_command // empty' <<<"$config_json")"
  if [[ -n "$default_command_label" ]]; then
    args+=(--label "${DEV_LABEL_DEFAULT_COMMAND_KEY}=${default_command_label}")
  fi

  local exposed_env_label
  exposed_env_label="$(build_exposed_environment_json "$config_json" "$cli_params_json" "$container_name" "$final_image")"
  if [[ "$exposed_env_label" != "{}" ]]; then
    args+=(--label "${DEV_LABEL_EXPOSED_ENV_KEY}=${exposed_env_label}")
  fi

  local connection_tpl
  connection_tpl="$(jq -r '."x-dev".connection.url // empty' <<<"$config_json")"
  if [[ -n "$connection_tpl" ]]; then
    args+=(--label "dev.connection_template=${connection_tpl}")
  fi

  args+=(--network "$network")
  args+=(--network-alias "$container_name")
  if [[ "$container_alias" != "$container_name" ]]; then
    args+=(--network-alias "$container_alias")
  fi

  local -a aliases=()
  aliases_csv_to_array "$aliases_csv" aliases
  local a
  for a in "${aliases[@]}"; do
    [[ "$a" != "$container_name" ]] || continue
    [[ "$a" != "$container_alias" ]] || continue
    args+=(--network-alias "$a")
  done

  local -a extra_args=()
  local -a reference_env_args=()
  collect_reference_environment_args "$config_json" reference_env_args
  args+=("${reference_env_args[@]}")

  collect_docker_run_args_from_config "$config_json" extra_args
  args+=("${extra_args[@]}")

  local -a group_add_specs=()
  collect_group_add_args_from_config "$config_json" group_add_specs
  local group_spec
  for group_spec in "${group_add_specs[@]}"; do
    args+=(--group-add "$group_spec")
  done

  if [[ "$catalog_name" == "$WORKSPACE_DEFAULT_CATALOG" ]]; then
    args+=(--user "${current_uid}:${current_gid}")
    args+=("-e" "PUID=${current_uid}")
    args+=("-e" "PGID=${current_gid}")
  fi

  if [[ "$mode" == "workspace" ]]; then
    local backend
    backend="$(workspace_terminal_backend "$config_json")"
    args+=(--label "dev.terminal_backend=$backend")
    args+=("-e" "DEVSH_TERMINAL_BACKEND=$backend")
    args+=("-v" "${workspace_dir}:${workspace_dir}")
    args+=("-w" "$workspace_dir")
  fi

  args+=("$final_image")

  local command_type
  command_type="$(jq -r '.command | type? // "null"' <<<"$config_json")"
  if [[ "$command_type" == "string" ]]; then
    local cmd
    cmd="$(jq -r '.command' <<<"$config_json")"
    args+=(bash -lc "$cmd")
  elif [[ "$command_type" == "array" ]]; then
    local c
    while IFS= read -r c; do
      args+=("$c")
    done < <(jq -r '.command[]' <<<"$config_json")
  fi

  if [[ "$dry_run" == "true" ]]; then
    print_shell_command "${args[@]}"
    return
  fi

  "${args[@]}" >/dev/null
}

handle_run_target() {
  local target="$1"
  shift

  local alias_name network custom_name tmux_reset rebuild dry_run cli_params_json explicit_image
  local -a exec_opts
  local -a runtime_cmd
  parse_run_flags alias_name network custom_name tmux_reset rebuild dry_run cli_params_json explicit_image exec_opts runtime_cmd "$@"

  local existing_container
  existing_container="$(maybe_resolve_container_identifier "$target" 2>/dev/null || true)"

  if [[ "$rebuild" != "true" && -n "$existing_container" ]]; then
    [[ -z "$alias_name" ]] || die "--alias is not supported when targeting an existing container"
    [[ "$network" == "$DEFAULT_NETWORK" ]] || die "--network is not supported when targeting an existing container"
    [[ -z "$custom_name" ]] || die "--name is not supported when targeting an existing container"
    [[ "$tmux_reset" == "false" ]] || die "--tmux-reset is not supported when targeting an existing container"
    [[ -z "$explicit_image" ]] || die "--image is not supported when targeting an existing container"
    [[ "$cli_params_json" == "{}" ]] || die "--param flags are not supported when targeting an existing container"

    local existing_backend
    existing_backend="$(container_terminal_backend "$existing_container")"

    if [[ "$dry_run" == "true" ]]; then
      if ! container_is_running "$existing_container"; then
        print_shell_command "$CONTAINER_ENGINE" start "$existing_container"
      fi
      if [[ ${#runtime_cmd[@]} -gt 0 ]]; then
        print_shell_command "$CONTAINER_ENGINE" exec "${exec_opts[@]}" -it "$existing_container" "${runtime_cmd[@]}"
        return
      fi

      case "$existing_backend" in
        herdr) print_herdr_plan "$existing_container"; return ;;
        none) return ;;
      esac

      local default_cmd_label
      default_cmd_label="$(container_cmd inspect -f "{{ index .Config.Labels \"$DEV_LABEL_DEFAULT_COMMAND_KEY\" }}" "$existing_container" 2>/dev/null || true)"
      if [[ -n "$default_cmd_label" ]] && print_exec_in_container_from_command_json "$existing_container" "$default_cmd_label"; then
        return
      fi
      return
    fi

    local existing_workspace_path workspace_config_json
    existing_workspace_path="$(workspace_source_for_container "$existing_container")"
    if [[ -n "$existing_workspace_path" && -d "$existing_workspace_path" && ${#runtime_cmd[@]} -eq 0 ]]; then
      workspace_config_json="$(load_workspace_config_json_for_dir "$existing_workspace_path")"
      local configured_backend
      configured_backend="$(workspace_terminal_backend "$workspace_config_json")"
      [[ "$existing_backend" == "$configured_backend" ]] ||
        die "terminal backend changed for '$existing_container'; use --rebuild"
      validate_workspace_terminal_config "$existing_backend" "$workspace_config_json" false
    elif [[ -n "$existing_workspace_path" && ${#runtime_cmd[@]} -eq 0 ]]; then
      workspace_config_json="$(load_catalog_json "$(catalog_path_for_service "$WORKSPACE_DEFAULT_CATALOG")")"
      # A missing project directory cannot supply terminal seed commands.
      if [[ "$existing_backend" == herdr ]]; then
        workspace_config_json='{"x-dev":{"herdr":{"terminals":[]}}}'
      fi
    fi
    if [[ "$existing_backend" == herdr && ${#runtime_cmd[@]} -eq 0 ]]; then
      [[ -n "$existing_workspace_path" ]] ||
        die "cannot locate the workspace mount for '$existing_container'"
      require_herdr
    fi

    local was_running="false"
    if container_is_running "$existing_container"; then
      was_running="true"
    fi

    start_container_if_needed "$existing_container"

    if [[ -n "$existing_workspace_path" ]]; then
      install_workspace_tools "$existing_container" "$existing_workspace_path"
    fi

    if [[ ${#runtime_cmd[@]} -gt 0 ]]; then
      container_cmd exec "${exec_opts[@]}" -it "$existing_container" "${runtime_cmd[@]}"
      return
    fi

    if [[ -n "$existing_workspace_path" ]]; then
      local workspace_container_path session
      workspace_container_path="$(workspace_container_path_for_container "$existing_container")"
      [[ -n "$workspace_container_path" ]] || workspace_container_path="$existing_workspace_path"

      case "$existing_backend" in
        herdr) open_herdr_workspace "$existing_container" "$workspace_config_json" "$workspace_container_path"; return ;;
        none) log "$existing_container"; return ;;
      esac

      session="$(resolve_tmux_session_name "$existing_container" "$workspace_config_json")"
      if [[ "$was_running" == "false" ]] || ! container_cmd exec "$existing_container" tmux has-session -t "$session" >/dev/null 2>&1; then
        apply_tmux_layout "$existing_container" "$workspace_config_json" "false" "$workspace_container_path"
      else
        ensure_tmux_session_exists "$existing_container" "$session" "$workspace_container_path"
      fi

      attach_tmux_session "$existing_container" "$session" "$workspace_container_path"
      return
    fi

    if [[ "$existing_backend" == none ]]; then
      log "$existing_container"
      return
    fi
    local default_cmd_label
    default_cmd_label="$(container_cmd inspect -f "{{ index .Config.Labels \"$DEV_LABEL_DEFAULT_COMMAND_KEY\" }}" "$existing_container" 2>/dev/null || true)"
    if [[ -n "$default_cmd_label" ]] && exec_in_container_from_command_json "$existing_container" "$default_cmd_label"; then
      return
    fi
    log "$existing_container"
    return
  fi

  local mode="image"
  local existing_workspace_path=""
  if [[ -n "$existing_container" && "$rebuild" == "true" ]]; then
    existing_workspace_path="$(workspace_source_for_container "$existing_container")"
    if [[ -n "$existing_workspace_path" && -d "$existing_workspace_path" ]]; then
      mode="workspace"
    elif [[ "$(container_terminal_backend "$existing_container")" == herdr ]]; then
      die "cannot rebuild Herdr workspace '$existing_container' without its project directory"
    fi
  elif [[ -d "$target" ]]; then
    mode="workspace"
  fi

  local workspace_path=""
  if [[ "$mode" == "workspace" ]]; then
    if [[ -n "$existing_workspace_path" ]]; then
      workspace_path="$(cd "$existing_workspace_path" && pwd)"
    else
      workspace_path="$(cd "$target" && pwd)"
    fi

    if [[ -z "$existing_container" && "$rebuild" == "true" && -z "$custom_name" ]]; then
      existing_container="$(find_container_by_workspace_path "$workspace_path" 2>/dev/null || true)"
    fi
  fi

  local catalog_path
  catalog_path="$(resolve_catalog_for_target "$mode" "$target")"

  local catalog_json='{}'
  local catalog_name=''
  if [[ -n "$catalog_path" ]]; then
    catalog_json="$(load_catalog_json "$catalog_path")"
    catalog_name="$(basename "$catalog_path" .yml)"
    if [[ "$mode" == "image" && "$catalog_name" == "$WORKSPACE_DEFAULT_CATALOG" ]]; then
      catalog_json="$(jq -c 'del(.image)' <<<"$catalog_json")"
    fi
  fi

  local project_json
  if [[ "$mode" == "workspace" ]]; then
    project_json="$(load_project_override_json_for_dir "$workspace_path")"
  else
    project_json="$(load_project_override_json)"
  fi

  local merged_json
  merged_json="$(merge_catalog_with_project_overrides "$catalog_json" "$project_json" "$catalog_name")"
  local backend="tmux"
  if [[ "$mode" == workspace ]]; then
    backend="$(workspace_terminal_backend "$merged_json")"
    validate_workspace_terminal_config "$backend" "$merged_json" "$tmux_reset"
  fi
  merged_json="$(add_builtin_defaults_to_config "$merged_json" "$catalog_name" "$mode")"

  local -a chown_paths=()
  collect_chown_paths_from_config "$merged_json" chown_paths
  local chown_paths_json
  chown_paths_json="$(chown_paths_array_to_json "${chown_paths[@]}")"

  local final_image
  local existing_image=""
  if [[ -n "$existing_container" ]]; then
    existing_image="$(container_cmd inspect -f '{{.Config.Image}}' "$existing_container" 2>/dev/null || true)"
  fi

  if [[ "$mode" == "workspace" ]]; then
    local workspace_image
    workspace_image="${explicit_image}"
    if [[ -z "$workspace_image" ]]; then
      workspace_image="$(jq -r '.image // empty' <<<"$merged_json")"
    fi
    if [[ -z "$workspace_image" && -n "$existing_image" && "$rebuild" == "true" ]]; then
      workspace_image="$existing_image"
    fi
    [[ -n "$workspace_image" ]] || die "catalog/default.yml must define image"
    final_image="$(resolve_final_image "$workspace_image" "$workspace_image")"
  else
    [[ -z "$explicit_image" ]] || die "--image is only supported for workspace targets (folders)"
    if [[ -n "$existing_image" && "$rebuild" == "true" ]]; then
      final_image="$existing_image"
    else
      final_image="$(resolve_final_image "$target" "$(jq -r '.image // empty' <<<"$merged_json")")"
    fi
  fi

  local final_name
  if [[ -n "$custom_name" ]]; then
    final_name="$(apply_container_prefix "$(normalize_name "$custom_name")")"
  elif [[ -n "$existing_container" && "$rebuild" == "true" ]]; then
    final_name="$(apply_container_prefix "$existing_container")"
  elif [[ "$mode" == "workspace" ]]; then
    final_name="$(apply_container_prefix "$(normalize_name "$(basename "$workspace_path")")")"
  else
    final_name="$(apply_container_prefix "$(normalize_name "$final_image")")"
  fi

  [[ "$final_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "invalid container name: $final_name"

  local legacy_existing_container=""
  if [[ "$rebuild" == "true" && -n "$existing_container" && "$existing_container" != "$final_name" ]]; then
    legacy_existing_container="$existing_container"
  fi

  local final_tag
  final_tag="$(split_image "$final_image" | cut -f2)"

  if [[ "$rebuild" == "true" ]]; then
    local params_source_container=""
    if [[ -n "$existing_container" ]]; then
      params_source_container="$existing_container"
    elif container_exists "$final_name" && container_is_managed "$final_name"; then
      params_source_container="$final_name"
    fi

    if [[ -n "$params_source_container" ]]; then
      local persisted_cli_params_json
      persisted_cli_params_json="$(container_params_label_json "$params_source_container")"
      cli_params_json="$(merge_json_objects "$persisted_cli_params_json" "$cli_params_json")"
    fi
  fi

  if [[ "$rebuild" == "true" && -n "$existing_container" ]]; then
    if [[ "$network" == "$DEFAULT_NETWORK" ]]; then
      local existing_network
      existing_network="$(get_container_networks "$existing_container" | head -n1 || true)"
      if [[ -n "$existing_network" ]]; then
        network="$existing_network"
      fi
    fi
  fi

  local created_now="false"

  local aliases_csv=""
  if [[ -n "$alias_name" ]]; then
    local alias_existing
    alias_existing="$(find_container_by_alias "$alias_name" 2>/dev/null || true)"
    if [[ -n "$alias_existing" ]]; then
      if [[ "$rebuild" == "true" && ( "$alias_existing" == "$final_name" || "$alias_existing" == "$existing_container" ) ]]; then
        :
      else
        die "alias '$alias_name' already exists on container '$alias_existing'"
      fi
    fi
    aliases_csv="$alias_name"
  elif [[ "$rebuild" == "true" && -n "$existing_container" ]]; then
    aliases_csv="$(get_container_aliases_csv "$existing_container")"
  fi

  local auto_target_alias=""
  if [[ "$mode" == "image" ]]; then
    auto_target_alias="$(normalize_name "$target")"
  fi

  if [[ -n "$auto_target_alias" ]]; then
    local container_short_alias
    container_short_alias="$(default_container_alias "$final_name")"

    if [[ "$auto_target_alias" != "$final_name" && "$auto_target_alias" != "$container_short_alias" ]]; then
      local alias_existing
      alias_existing="$(find_container_by_alias "$auto_target_alias" 2>/dev/null || true)"
      if [[ -n "$alias_existing" ]]; then
        if [[ "$rebuild" == "true" && ( "$alias_existing" == "$final_name" || "$alias_existing" == "$existing_container" ) ]]; then
          :
        else
          die "alias '$auto_target_alias' already exists on container '$alias_existing'"
        fi
      fi

      local -a current_aliases=()
      aliases_csv_to_array "$aliases_csv" current_aliases

      local has_auto_alias="false"
      local existing_alias
      for existing_alias in "${current_aliases[@]}"; do
        if [[ "$existing_alias" == "$auto_target_alias" ]]; then
          has_auto_alias="true"
          break
        fi
      done

      if [[ "$has_auto_alias" == "false" ]]; then
        current_aliases+=("$auto_target_alias")
        aliases_csv="$(array_to_aliases_csv "${current_aliases[@]}")"
      fi
    fi
  fi

  if [[ "$dry_run" == "true" ]]; then
    build_create_command "$mode" "$final_name" "$final_image" "$catalog_name" "$final_tag" "$aliases_csv" "$network" "$merged_json" "$cli_params_json" "$workspace_path" "true"
    if [[ "$backend" == herdr && ${#runtime_cmd[@]} -eq 0 ]]; then
      print_herdr_plan "$final_name"
    fi
    return
  fi

  if [[ "$mode" == workspace && "$backend" == herdr && ${#runtime_cmd[@]} -eq 0 ]]; then
    require_herdr
  fi
  if [[ "$mode" == workspace ]] && container_exists "$final_name"; then
    container_is_managed "$final_name" || die "container name conflict: '$final_name' exists and is not managed"
    local stored_backend
    stored_backend="$(container_terminal_backend "$final_name")"
    if [[ "$stored_backend" == herdr || "$backend" == herdr ]]; then
      [[ "$(workspace_source_for_container "$final_name")" == "$workspace_path" ]] ||
        die "container '$final_name' belongs to another workspace; use --name"
    fi
    if [[ "$rebuild" != true && "$stored_backend" != "$backend" ]]; then
      die "terminal backend changed for '$final_name'; use --rebuild"
    fi
  fi

  ensure_required_containers_started "$merged_json"
  ensure_default_network "$network"

  if container_exists "$final_name"; then
    container_is_managed "$final_name" || die "container name conflict: '$final_name' exists and is not managed"
    if [[ "$rebuild" == "true" ]]; then
      forget_herdr_workspace "$final_name"
      container_cmd rm -f "$final_name" >/dev/null
      created_now="true"
    fi
  fi

  if [[ "$rebuild" == "true" && -n "$legacy_existing_container" ]] && container_exists "$legacy_existing_container"; then
    forget_herdr_workspace "$legacy_existing_container"
    container_cmd rm -f "$legacy_existing_container" >/dev/null
    created_now="true"
  fi

  if ! container_exists "$final_name"; then
    created_now="true"
    build_create_command "$mode" "$final_name" "$final_image" "$catalog_name" "$final_tag" "$aliases_csv" "$network" "$merged_json" "$cli_params_json" "$workspace_path"
  fi

  if [[ "$mode" == "image" && -n "$auto_target_alias" ]]; then
    local alias_existing_now
    alias_existing_now="$(find_container_by_alias "$auto_target_alias" 2>/dev/null || true)"
    if [[ -z "$alias_existing_now" ]]; then
      add_alias_to_container "$final_name" "$auto_target_alias"
    elif [[ "$alias_existing_now" != "$final_name" ]]; then
      die "alias '$auto_target_alias' already exists on container '$alias_existing_now'"
    fi
  fi

  start_container_if_needed "$final_name"
  if [[ "$created_now" == "true" ]]; then
    apply_chown_paths_json "$final_name" "$chown_paths_json"
  fi

  if [[ "$mode" == "workspace" ]]; then
    install_workspace_tools "$final_name" "$workspace_path"
  fi

  local connection_tpl
  connection_tpl="$(jq -r '."x-dev".connection.url // empty' <<<"$merged_json")"
  if [[ -n "$connection_tpl" ]]; then
    container_label_add_if_supported "$final_name" "dev.connection_template" "$connection_tpl"
  fi

  if [[ "$mode" == "workspace" ]]; then
    local workspace_container_path
    workspace_container_path="$workspace_path"

    if [[ ${#runtime_cmd[@]} -gt 0 ]]; then
      container_cmd exec "${exec_opts[@]}" -it "$final_name" "${runtime_cmd[@]}"
      return
    fi

    if [[ "$created_now" != "true" ]]; then
      local detected_workspace_container_path
      detected_workspace_container_path="$(workspace_container_path_for_container "$final_name")"
      if [[ -n "$detected_workspace_container_path" ]]; then
        workspace_container_path="$detected_workspace_container_path"
      fi
    fi

    case "$backend" in
      herdr) open_herdr_workspace "$final_name" "$merged_json" "$workspace_container_path"; return ;;
      none) log "$final_name"; return ;;
    esac

    local session
    session="$(resolve_tmux_session_name "$final_name" "$merged_json")"
    if [[ "$created_now" == "true" || "$tmux_reset" == "true" ]]; then
      apply_tmux_layout "$final_name" "$merged_json" "$tmux_reset" "$workspace_container_path"
    else
      ensure_tmux_session_exists "$final_name" "$session" "$workspace_container_path"
    fi

    attach_tmux_session "$final_name" "$session" "$workspace_container_path"
    return
  fi

  if [[ ${#runtime_cmd[@]} -gt 0 ]]; then
    container_cmd exec "${exec_opts[@]}" -it "$final_name" "${runtime_cmd[@]}"
    return
  fi

  local default_command_json
  default_command_json="$(jq -c '."x-dev".default_command // empty' <<<"$merged_json")"
  if [[ -n "$default_command_json" ]] && exec_in_container_from_command_json "$final_name" "$default_command_json"; then
    return
  fi

  log "$final_name"
}

cmd_info() {
  [[ $# -eq 1 ]] || die "usage: dev.sh info <name|alias>"
  print_info "$1"
}

cmd_inspect() {
  [[ $# -ge 1 ]] || die "usage: dev.sh inspect <name|alias> [docker-inspect-args...]"
  local c="$1"
  shift
  c="$(resolve_container_identifier "$c")"
  container_is_running "$c" || die "container '$c' is not running"
  if [[ $# -eq 0 ]]; then
    container_cmd exec "$c" docker inspect "$c"
    return
  fi
  container_cmd exec "$c" docker inspect "$@"
}

cmd_logs() {
  [[ $# -ge 1 ]] || die "usage: dev.sh logs <name|alias> [docker-logs-options...]"
  local c="$1"
  shift
  c="$(resolve_container_identifier "$c")"
  container_is_running "$c" || die "container '$c' is not running"
  container_cmd logs "$@" "$c"
}

cmd_stop() {
  [[ $# -eq 1 ]] || die "usage: dev.sh stop <name|alias>"
  local c
  c="$(resolve_container_identifier "$1")"
  if container_is_running "$c"; then
    container_cmd stop "$c" >/dev/null
  fi
  forget_herdr_workspace "$c"
}

cmd_rm() {
  local force="false"
  if [[ "${1:-}" == "-f" || "${1:-}" == "--force" ]]; then
    force="true"
    shift
  fi

  [[ $# -eq 1 ]] || die "usage: dev.sh rm [-f|--force] <name|alias|folder>"
  local c
  if [[ -d "$1" ]]; then
    local workspace_path
    workspace_path="$(cd "$1" && pwd)"
    c="$(find_container_by_workspace_path "$workspace_path")" || die "managed workspace container not found for folder: $1"
  else
    c="$(resolve_container_identifier "$1")"
  fi
  if container_is_running "$c"; then
    if [[ "$force" == "true" ]]; then
      forget_herdr_workspace "$c"
      container_cmd rm -f "$c" >/dev/null
      return
    fi
    die "container '$c' is running; use 'dev.sh rm -f $1' to force removal"
  fi
  forget_herdr_workspace "$c"
  container_cmd rm "$c" >/dev/null
}

cmd_cd() {
  [[ $# -eq 1 ]] || die "usage: dev.sh cd <name>"

  local requested_name="$1"
  local c
  c="$(maybe_resolve_container_identifier "$requested_name" 2>/dev/null || true)"
  [[ -n "$c" ]] || die "$requested_name workspace is not up"

  if ! container_is_running "$c"; then
    die "$requested_name workspace is not up"
  fi

  local workspace_path
  workspace_path="$(workspace_source_for_container "$c")"

  if [[ -z "$workspace_path" || ! -d "$workspace_path" ]]; then
    die "$requested_name workspace is not up"
  fi

  printf '%s\n' "$workspace_path"
}

cmd_commit() {
  [[ $# -ge 1 && $# -le 2 ]] || die "usage: dev.sh commit <name|alias> [tag]"
  local c
  c="$(resolve_container_identifier "$1")"

  local target_tag="${2:-$c}"
  [[ -n "$target_tag" ]] || die "invalid empty tag"

  local target_image="bravado/dev.sh:${target_tag}"
  container_cmd commit "$c" "$target_image" >/dev/null
  log "$target_image"
}

cmd_alias() {
  [[ $# -ge 2 ]] || die "usage: dev.sh alias <add|rm> ..."
  local action="$1"
  shift

  case "$action" in
    add)
      [[ $# -eq 2 ]] || die "usage: dev.sh alias add <container> <alias>"
      local c
      c="$(resolve_container_identifier "$1")"
      add_alias_to_container "$c" "$2"
      ;;
    rm)
      [[ $# -eq 1 ]] || die "usage: dev.sh alias rm <alias>"
      local alias="$1"
      local c
      c="$(find_container_by_alias "$alias")" || die "alias '$alias' not found"
      remove_alias_from_container "$c" "$alias"
      ;;
    *)
      die "unknown alias action: $action"
      ;;
  esac
}

usage() {
  cat <<'EOF'
Usage:
  dev.sh <folder> [--name NAME] [--network NETWORK] [--alias ALIAS] [--image IMAGE] [--tmux-reset] [--rebuild] [--dry-run] [--param value ...]
  dev.sh <image[:tag]> [--name NAME] [--network NETWORK] [--alias ALIAS] [--rebuild] [--dry-run] [--param value ...] [-- command...]

  dev.sh ps
  dev.sh ls
  dev.sh info <name|alias>
  dev.sh inspect <name|alias> [docker-inspect-args...]
  dev.sh logs <name|alias> [docker-logs-options...]
  dev.sh cd <name>
  dev.sh stop <name|alias>
  dev.sh rm [-f|--force] <name|alias|folder>
  dev.sh commit <name|alias> [tag]

  dev.sh alias add <container> <alias>
  dev.sh alias rm <alias>
EOF
}

is_management_subcommand() {
  local token="${1:-}"
  case "$token" in
    ps|ls|info|inspect|logs|cd|stop|rm|commit|alias|-h|--help|help)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

looks_like_run_flag() {
  local token="${1:-}"
  [[ "$token" == --* ]]
}

main() {
  check_dependencies

  [[ $# -gt 0 ]] || { usage; exit 1; }

  local cmd="$1"
  shift

  if [[ -d "$cmd" ]]; then
    if ! is_management_subcommand "$cmd" || ( [[ $# -gt 0 ]] && looks_like_run_flag "$1" ); then
      handle_run_target "$cmd" "$@"
      return
    fi
  fi

  case "$cmd" in
    ps|ls)
      [[ $# -eq 0 ]] || die "usage: dev.sh ps|ls"
      print_ps
      ;;
    info)
      cmd_info "$@"
      ;;
    inspect)
      cmd_inspect "$@"
      ;;
    logs)
      cmd_logs "$@"
      ;;
    cd)
      cmd_cd "$@"
      ;;
    stop)
      cmd_stop "$@"
      ;;
    rm)
      cmd_rm "$@"
      ;;
    commit)
      cmd_commit "$@"
      ;;
    alias)
      cmd_alias "$@"
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      handle_run_target "$cmd" "$@"
      ;;
  esac
}

main "$@"
