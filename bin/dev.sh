#!/usr/bin/env bash
set -euo pipefail

DOCKER_IMAGE="${DOCKER_IMAGE:-registry.gitlab.com/bravado-hub/dev}"
GIT_BRANCH="${GIT_BRANCH:-$(git rev-parse --abbrev-ref HEAD)}"
CONTAINER_NAME="${DEV_NAME:-$(basename "$PWD")}"

docker run \
  --rm \
  -it \
  --name "${CONTAINER_NAME}" \
  -v "${PWD}:/home/app" \
  -w /home/app \
  "${DOCKER_IMAGE}:${GIT_BRANCH}" \
  tmux
