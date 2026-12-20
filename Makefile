DOCKER_IMAGE ?= bravado/dev.sh
GIT_BRANCH ?= $(shell git rev-parse --abbrev-ref HEAD)
DOCKER_TAG ?= $(DOCKER_IMAGE):$(GIT_BRANCH)

.PHONY: build pull push test build-dev test-herdr
default: build

build:
	docker build -t ${DOCKER_TAG} .

pull:
	docker pull registry.gitlab.com/bravado-hub/debian:trixie

push:
	docker push ${DOCKER_TAG}

CMD=bash
DOCKER_ARGS="-it"
run:
	docker run ${DOCKER_ARGS} ${DOCKER_IMAGE}:${GIT_BRANCH} bash

test-herdr:
	python3 scripts/test-herdr.py
