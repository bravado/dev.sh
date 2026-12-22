DOCKER_IMAGE ?= bravado/dev.sh
GIT_BRANCH ?= $(shell git rev-parse --abbrev-ref HEAD)
DOCKER_TAG ?= $(DOCKER_IMAGE):$(GIT_BRANCH)

.PHONY: build pull push test build-dev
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

# T3 is deliberately excluded from the default image.
.PHONY: build-t3 test-t3
T3_IMAGE ?= bravado/dev.sh:t3
build-t3:
	docker build --build-arg WITH_T3=true -t $(T3_IMAGE) .

test-t3:
	python3 scripts/test-t3.py
