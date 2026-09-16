# dev.sh

`dev.sh` is a small wrapper around Docker/Podman that gives each project an isolated, repeatable development container without forcing you to maintain a full `docker-compose` setup per repo.

## Why this exists

Most teams hit the same problems when developing across multiple projects:
- local machine dependencies conflict (different PHP/Node/Python versions)
- onboarding is slow and inconsistent
- shell setup, tools, and ports differ per developer
- switching projects breaks your environment

`dev.sh` solves this by running your project inside a managed container with predictable config, optional tmux workspace layout, and per-project overrides.

## What you get

- Isolated per-project containers
- Workspace mode (`dev.sh <folder>`) with auto-mount to `/workspace`
- Image mode (`dev.sh <image[:tag]>`) for service/dev images
- Catalog-driven defaults (`catalog/*.yml`)
- Hierarchical `.dev.sh.yml` overrides (parent folders + current folder)
- Persistent tmux sessions/layouts inside containers
- Existing-container attach by name/alias
- Alias management (`alias add/rm`)
- Container lifecycle helpers (`ps`, `info`, `stop`, `rm`, `commit`)

---

## Quick start

### 1. Run a folder as a workspace

```bash
bin/dev.sh .
```

This will:
- create/reuse a managed container named as normalized `<folder>`
- mount the folder into `/workspace`
- start container if needed
- attach to tmux

### 2. Override image at runtime

```bash
bin/dev.sh . --image bravado.cloud/php
```

### 3. Run an image directly

```bash
bin/dev.sh postgres:18
```

Run a command inside it:

```bash
bin/dev.sh postgres:18 -- psql
```

---

## Requirements

Host dependencies:
- `docker` or `podman`
- `jq`
- `yq`

`tmux` is required inside the container image (not on the host).

## Node.js and mise

The image includes mise, but does not bundle Node.js or define a global mise configuration. Projects select their Node version with a committed `mise.toml`:

```toml
[tools]
node = "24"
```

The default project configuration bind-mounts the host user’s mise data directory so managed runtimes, shims, and cache persist across container recreation:

```yaml
volumes:
  - ${HOME}/.local/share/mise:/home/app/.local/share/mise
```

From the project directory, mise makes the configured Node and npm available automatically:

```bash
npm -g install @openai/codex
```

Different projects can select different Node versions while sharing the same host mise data directory. That directory stores installations and cache; project configuration determines which version is active. Existing packages from the former `dev.sh_npm` volume must be reinstalled under mise-managed Node.

---

## How config works

## Catalog location

Catalog is resolved relative to the real script path (symlink-safe):
- `<real-path-to-dev.sh>/../catalog`

So even if you run a symlink from `~/bin`, catalog resolution still works.

## Catalog files

- `catalog/default.yml`:
  - workspace mode defaults
  - image mode fallback when `catalog/<service>.yml` does not exist
- `catalog/<service>.yml`:
  - service-specific config for target names like `dev.sh postgres`

In image-mode fallback, `catalog/default.yml`'s `image:` does not override the CLI image target.

## `.dev.sh.yml` override lookup

In workspace mode, overrides are loaded from the workspace directory up to `/`:
- `<workspace>/.dev.sh.yml`
- parent folders' `.dev.sh.yml`
- ...

Merge order is parent -> child, so the closest `.dev.sh.yml` wins.

`.dev.sh.yml` overrides are only applied when the selected catalog is `default`:
- workspace mode (`catalog/default.yml`)
- image mode fallback to `catalog/default.yml`

For service catalogs (for example `catalog/docker.yml`), `.dev.sh.yml` does not override catalog fields.

---

## Common `.dev.sh.yml` examples

### Override image and add mounts

```yaml
image: bravado.cloud/php

volumes:
  - /var/run/docker.sock:/var/run/docker.sock
  - ${HOME}/.ssh:/workspace/.ssh:ro
  - ${HOME}/.local/share/mise:/home/app/.local/share/mise
```

### Add supplemental groups for the container user

`dev.sh` supports Docker/Podman `--group-add` through `.dev.sh.yml`:

```yaml
x-dev:
  user:
    additional_groups:
      - docker-sock
      - 1234
      - docker
```

Supported values in `additional_groups`:
- numeric gid (for example `1234`)
- group name (for example `docker`)
- `docker-sock` or `docker.sock`: resolves gid from `/var/run/docker.sock` on the host
- `sock:/path/to/socket`: resolves gid from a host socket/file path

When `/var/run/docker.sock:/var/run/docker.sock` is mounted, `dev.sh` also auto-adds that socket gid by default. Disable this behavior with:

```yaml
x-dev:
  user:
    auto_group_from_docker_sock: false
```

Environment variables in `.dev.sh.yml` string values are expanded (for example `$HOME` or `${HOME}`).

### Enable privileged mode

`dev.sh` supports Docker/Podman `--privileged` through catalog/template or `.dev.sh.yml`:

```yaml
privileged: true
```

Default is `false` when omitted.

Volume entries support an extra `:chown` suffix:
- `source:/target:chown`
- `source:/target:ro:chown`

`source` must be a named local volume (not a host path).  
When present, `dev.sh` mounts the volume normally and runs `chown -R app:app /target` only when the container is created (including `--rebuild`).

### Set default command when no explicit `-- command...` is provided

```yaml
x-dev:
  default_command:
    - tmux
    - attach
```

Supported formats:
- string: runs as `bash -lc "..."`
- array: runs as argv

### Expose environment from referenced containers

Catalog templates can expose environment variables for other containers via `x-dev.environment`:

```yaml
x-dev:
  environment:
    DOCKER_HOST: tcp://{{name}}:2375
    DOCKER_TLS_CERTDIR: ""
```

When another template lists that container under `x-dev.requires`, those env vars are injected on create:

```yaml
x-dev:
  requires:
    - docker
```

Behavior:
- required containers are started in order by running `dev.sh <required>` for each entry
- if any required container startup fails, the current `dev.sh` command fails
- if a required managed container exposes `x-dev.environment`, exported variables are added to the new container
- local `environment:` values still override these injected defaults when keys overlap

### Tmux layout with custom pane sizes

```yaml
x-dev:
  tmux:
    windows:
      - name: workspace
        panes:
          - cmd: codex
          - split: h
            size_percent: 65
            cmd: nvim
          - split: v
            size_percent: 30
            target: 1
            cmd: bash
```

Pane fields:
- `cmd`: command to run in pane
- `split`: `h|horizontal|v|vertical` (for panes after first)
- `size_percent`: `1..99`
- `target`: pane index to split from (default is previous pane)

If pane split options are used, `layout` is not auto-applied for that window.

You can also choose the tmux session name used for layout creation and attach:

```yaml
x-dev:
  tmux:
    session: workspace
```

When omitted, `dev.sh` uses the `main` tmux session.

---

## Usage

```bash
dev.sh <folder> [--name NAME] [--network NETWORK] [--alias ALIAS] [--image IMAGE] [--tmux-reset] [--rebuild] [--dry-run] [--param value ...]
dev.sh <image[:tag]> [--name NAME] [--network NETWORK] [--alias ALIAS] [--rebuild] [--dry-run] [--param value ...] [-- command...]
```

`--dry-run` prints the Docker/Podman command(s) that would run and exits without changing containers/networks.

### Workspace mode

```bash
dev.sh <folder>
```

Behavior:
- container name defaults to resolved folder basename (`dev.sh .` works)
- generated container names normalize `/`, `:`, and `.` to `_`
- each container is reachable on its networks via a short alias equal to its unprefixed normalized name
- mounts folder at `/workspace`
- image comes from catalog/override unless `--image` is provided
- attaches to tmux

When you run an explicit command (for example `dev.sh . --user root bash`), `dev.sh` ensures the container is running first:
- if the container exists but is stopped, it is started before `exec`
- if the container does not exist, it is created, started, then `exec` runs

Reset tmux layout:

```bash
dev.sh <folder> --tmux-reset
```

Recreate the managed container from scratch:

```bash
dev.sh <folder> --rebuild
```

Run an explicit command in workspace container (instead of tmux attach):

```bash
dev.sh <folder> --user root bash
```

Container creation always uses your current host user (`id -u:id -g`) for Docker `--user`, and also sets `PUID`/`PGID` with those same values.

### Image mode

```bash
dev.sh <image[:tag]>
```

Behavior:
- deterministic container name from image (`/`, `:`, and `.` -> `_`)
- starts detached
- if no command is given:
  - runs `x-dev.default_command` when configured
  - otherwise only starts and prints container name

To force recreation with current config/image:

```bash
dev.sh <image[:tag]> --rebuild
```

### Existing container mode

If first arg matches an existing managed container name or alias:

```bash
dev.sh <name-or-alias>
```

Behavior:
- starts container if needed
- runs explicit `-- command...` when provided
- otherwise uses stored default command label when present
- if no stored default command label, prints container name

---

## Commands

### `ps`

```bash
dev.sh ps
dev.sh ls
```

Lists managed containers in compact form: `name (workspace) image params`, with a leading `*` marker for running containers.

### `info`

```bash
dev.sh info <name|alias>
```

Shows container details, published ports, and rendered connection template when configured.

### `inspect`

```bash
dev.sh inspect <name|alias> [docker-inspect-args...]
```

Runs `docker inspect ...` inside the target managed container.
The target container must already be running.
When inspect args are omitted, it defaults to `docker inspect <name|alias>`.

### `logs`

```bash
dev.sh logs <name|alias> [docker-logs-options...]
```

Runs host `docker logs ...` for the target managed container.
The target container must already be running.
Any extra options (for example `-f`, `--tail 200`) are passed to host `docker logs`.

### `stop`

```bash
dev.sh stop <name|alias>
```

### `rm`

```bash
dev.sh rm <name|alias>
dev.sh rm -f <name|alias>
```

- normal `rm` fails on running containers
- `-f/--force` removes running containers

### `commit`

```bash
dev.sh commit <name|alias> [tag]
```

Creates image:
- `bravado/dev.sh:<tag>` when tag is provided
- `bravado/dev.sh:<container-name>` when omitted

### `alias`

```bash
dev.sh alias add <container|alias> <alias>
dev.sh alias rm <alias>
```

---

## Important notes

- Managed container labels:
  - `dev.managed=true`
  - `dev.name`, `dev.image`, `dev.catalog`, `dev.tag`, `dev.aliases`, `dev.params`
  - `dev.exposed_environment` (json object from `x-dev.environment`)
  - `dev.default_command` (json)
- Container hostname is set to the container short alias (`DEVSH_PREFIX` is stripped when present).
- For the `default` catalog template, container creation passes host `PUID`/`PGID` (`id -u`/`id -g`) as env vars and sets `--user <uid>:<gid>`.
- Container creation also supports supplemental groups via `x-dev.user.additional_groups` (mapped to `--group-add`).
- To allow bubblewrap in-container sandboxing, `catalog/default.yml` defines:
  - `security_opt`: `seccomp=unconfined`, `apparmor=unconfined`
  - `cap_add`: `SYS_ADMIN`
- Existing containers are reused; config changes require recreate for create-time settings.
- CLI custom params (`--foo bar`) are persisted in `dev.params` and reused on `--rebuild`; newly passed params override persisted ones.
- If you change mounts/ports/env for an existing container:
  1. `dev.sh rm -f <name>`
  2. run `dev.sh ...` again
- Engine autodetection prefers `docker`, fallback `podman`.
- You can force engine with `CONTAINER_ENGINE=docker` or `CONTAINER_ENGINE=podman`.
- The main `registry.gitlab.com/bravado-hub/dev.sh:*` image is tmux-first by design.

---

## Smoke test

```bash
scripts/smoke.sh [image] [name] [alias]
```

Defaults:
- `image`: `bravado-dev-node-test`
- `name`: `smoke_dev`
- `alias`: `smoke`
