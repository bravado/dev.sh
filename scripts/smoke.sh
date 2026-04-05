#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEV_SH="${ROOT_DIR}/bin/dev.sh"
CONTAINER_ENGINE="${CONTAINER_ENGINE:-}"
DEVSH_PREFIX="${DEVSH_PREFIX:-devsh_}"

IMAGE="${1:-bravado-dev-node-test}"
NAME_RAW="${2:-smoke.dev}"
ALIAS="${3:-smoke}"
VOLUME_NAME="${4:-devsh_smoke_npm}"

normalize_name() {
  local raw="$1"
  raw="${raw//\//_}"
  raw="${raw//:/_}"
  raw="${raw//./_}"
  printf '%s' "$raw"
}

apply_container_prefix() {
  local raw="$1"
  if [[ "$raw" == "$DEVSH_PREFIX"* ]]; then
    printf '%s' "$raw"
    return
  fi
  printf '%s%s' "$DEVSH_PREFIX" "$raw"
}

NAME="$(apply_container_prefix "$(normalize_name "$NAME_RAW")")"
TAG_EXPLICIT="smoke-explicit-tag"
TAG_DEFAULT="bravado/dev.sh:${NAME}"
TAG_CUSTOM="bravado/dev.sh:${TAG_EXPLICIT}"
TMP_DIR="$(mktemp -d)"
GOOD_CFG_DIR="${TMP_DIR}/cfg.good"
BAD_CFG_DIR="${TMP_DIR}/cfg.bad"

if [[ -z "${CONTAINER_ENGINE}" ]]; then
  if command -v docker >/dev/null 2>&1; then
    CONTAINER_ENGINE="docker"
  elif command -v podman >/dev/null 2>&1; then
    CONTAINER_ENGINE="podman"
  else
    echo "[smoke] ERROR: missing dependency: docker or podman" >&2
    exit 1
  fi
fi

cleanup() {
  "${CONTAINER_ENGINE}" rm -f "${NAME}" >/dev/null 2>&1 || true
  "${CONTAINER_ENGINE}" volume rm -f "${VOLUME_NAME}" >/dev/null 2>&1 || true
  "${CONTAINER_ENGINE}" image rm -f "${TAG_DEFAULT}" >/dev/null 2>&1 || true
  "${CONTAINER_ENGINE}" image rm -f "${TAG_CUSTOM}" >/dev/null 2>&1 || true
  rm -rf "${TMP_DIR}" >/dev/null 2>&1 || true
}

cleanup
trap cleanup EXIT

mkdir -p "${GOOD_CFG_DIR}" "${BAD_CFG_DIR}"

cat > "${GOOD_CFG_DIR}/.dev.sh.yml" <<EOF
volumes:
  - ${VOLUME_NAME}:/home/app/.npm:chown
EOF

cat > "${BAD_CFG_DIR}/.dev.sh.yml" <<EOF
volumes:
  - \${HOME}/.ssh:/home/app/.ssh:chown
EOF

echo "[smoke] create with normalized --name and named-volume :chown"
(
  cd "${GOOD_CFG_DIR}"
  "${DEV_SH}" "${IMAGE}" --name "${NAME_RAW}"
)

echo "[smoke] verify normalized container name"
test "$("${CONTAINER_ENGINE}" ps -a --format '{{.Names}}' | grep -Fx "${NAME}")" = "${NAME}"

echo "[smoke] verify :chown applied on creation for named volume"
owner="$("${CONTAINER_ENGINE}" exec "${NAME}" sh -c 'stat -c "%U:%G" /home/app/.npm 2>/dev/null || stat -f "%Su:%Sg" /home/app/.npm')"
if [[ "${owner}" != "app:app" ]]; then
  echo "[smoke] ERROR: expected /home/app/.npm owner app:app, got ${owner}" >&2
  exit 1
fi

echo "[smoke] verify bind-path :chown is rejected"
set +e
(
  cd "${BAD_CFG_DIR}"
  "${DEV_SH}" "${IMAGE}" --name "smoke-bad-chown"
) >/tmp/smoke_bad_chown.log 2>&1
rc=$?
set -e
if [[ "${rc}" -eq 0 ]]; then
  echo "[smoke] ERROR: expected bind-path :chown to fail" >&2
  cat /tmp/smoke_bad_chown.log >&2 || true
  exit 1
fi

echo "[smoke] alias add"
"${DEV_SH}" alias add "${NAME}" "${ALIAS}"

echo "[smoke] info by alias"
"${DEV_SH}" info "${ALIAS}"

echo "[smoke] alias rm"
"${DEV_SH}" alias rm "${ALIAS}"

echo "[smoke] rebuild recreates container"
id_before="$("${CONTAINER_ENGINE}" inspect -f '{{.Id}}' "${NAME}")"
(
  cd "${GOOD_CFG_DIR}"
  "${DEV_SH}" "${IMAGE}" --name "${NAME_RAW}" --rebuild
)
id_after="$("${CONTAINER_ENGINE}" inspect -f '{{.Id}}' "${NAME}")"
if [[ "${id_before}" == "${id_after}" ]]; then
  echo "[smoke] ERROR: --rebuild did not recreate container" >&2
  exit 1
fi

echo "[smoke] commit with default tag"
commit_default_out="$("${DEV_SH}" commit "${NAME}")"
if [[ "${commit_default_out}" != "${TAG_DEFAULT}" ]]; then
  echo "[smoke] ERROR: expected default commit tag ${TAG_DEFAULT}, got ${commit_default_out}" >&2
  exit 1
fi
"${CONTAINER_ENGINE}" image inspect "${TAG_DEFAULT}" >/dev/null

echo "[smoke] commit with explicit tag"
commit_explicit_out="$("${DEV_SH}" commit "${NAME}" "${TAG_EXPLICIT}")"
if [[ "${commit_explicit_out}" != "${TAG_CUSTOM}" ]]; then
  echo "[smoke] ERROR: expected explicit commit tag ${TAG_CUSTOM}, got ${commit_explicit_out}" >&2
  exit 1
fi
"${CONTAINER_ENGINE}" image inspect "${TAG_CUSTOM}" >/dev/null

echo "[smoke] rm -f removes running container"
"${DEV_SH}" rm -f "${NAME}"
if "${CONTAINER_ENGINE}" ps -a --format '{{.Names}}' | grep -Fxq "${NAME}"; then
  echo "[smoke] ERROR: container still exists after rm -f" >&2
  exit 1
fi

echo "[smoke] create fresh for stop/rm flow"
(
  cd "${GOOD_CFG_DIR}"
  "${DEV_SH}" "${IMAGE}" --name "${NAME_RAW}"
)

echo "[smoke] stop"
"${DEV_SH}" stop "${NAME}"

echo "[smoke] rm"
"${DEV_SH}" rm "${NAME}"

echo "[smoke] final ps"
"${DEV_SH}" ps

echo "[smoke] ok"
