DOCKER_IMAGE ?= registry.gitlab.com/bravado-hub/dev
GIT_BRANCH ?= $(shell git rev-parse --abbrev-ref HEAD)
DOCKER_TAG ?= $(DOCKER_IMAGE):$(GIT_BRANCH)

.PHONY: build push test build-dev
default: build

build:
	docker build -t ${DOCKER_TAG} --build-arg PHP_VERSION=${PHP_VERSION} .

start:
	DEV_VERSION=${GIT_BRANCH} docker-compose up -d

logs:
	docker-compose logs -f

shell:
	docker-compose exec dev bash

pull:
	docker pull registry.gitlab.com/bravado-hub/debian:bullseye

CMD=bash
DOCKER_ARGS="-it"
run:
	docker run ${DOCKER_ARGS} ${DOCKER_IMAGE}:${GIT_BRANCH} bash
