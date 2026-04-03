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
- create/reuse a managed container named after the folder
- mount the folder into `/workspace`
- start container if needed
- attach to tmux session (default `main`)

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

## NPM globals and cache persistence

This image is configured to use:
- `NPM_CONFIG_PREFIX=/home/app/.npm/global`
- `NPM_CONFIG_CACHE=/home/app/.npm/cache`
- `PATH` includes `/home/app/.npm/global/bin`

With this setup, global npm installs can run as non-root (`app` user), and both global packages and npm cache can be persisted by mounting:

```yaml
volumes:
  - dev.sh_npm:/home/app/.npm
```

Example:

```bash
npm -g install @openai/codex
```

After container recreation, packages installed under `/home/app/.npm/global` remain available via the shared `dev.sh_npm` volume.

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

For non-workspace mode, the current working directory override is used.

---

## Common `.dev.sh.yml` examples

### Override image and add mounts

```yaml
image: bravado.cloud/php

volumes:
  - /var/run/docker.sock:/var/run/docker.sock
  - ${HOME}/.ssh:/workspace/.ssh:ro
  - dev.sh_npm:/home/app/.npm:chown
```

Environment variables in `.dev.sh.yml` string values are expanded (for example `$HOME` or `${HOME}`).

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
    - -t
    - main
```

Supported formats:
- string: runs as `bash -lc "..."`
- array: runs as argv

### Tmux layout with custom pane sizes

```yaml
x-dev:
  tmux:
    default_session: main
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

---

## Usage

```bash
dev.sh <folder> [--name NAME] [--network NETWORK] [--alias ALIAS] [--image IMAGE] [--tmux-reset] [--rebuild] [--param value ...]
dev.sh <image[:tag]> [--name NAME] [--network NETWORK] [--alias ALIAS] [--rebuild] [--param value ...] [-- command...]
```

### Workspace mode

```bash
dev.sh <folder>
```

Behavior:
- container name defaults to resolved folder basename (`dev.sh .` works)
- generated container names normalize `/`, `:`, and `.` to `_`
- mounts folder at `/workspace`
- image comes from catalog/override unless `--image` is provided
- attaches to tmux session (`main` by default)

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

### Image mode

```bash
dev.sh <image[:tag]>
```

Behavior:
- deterministic container name from image (`/` and `:` -> `_`)
- starts detached
- if no command is given:
  - runs `x-dev.default_command` when configured
  - else if image basename is `dev.sh`, attaches `tmux main`
  - else prints container name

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
- fallback:
  - `dev.sh` image -> attach `tmux main`
  - other images -> open `bash`

---

## Commands

### `ps`

```bash
dev.sh ps
```

Lists managed containers: name, image, status, aliases.

### `info`

```bash
dev.sh info <name|alias>
```

Shows container details, published ports, and rendered connection template when configured.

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
  - `dev.name`, `dev.image`, `dev.catalog`, `dev.tag`, `dev.aliases`
  - `dev.default_command` (json)
- Container hostname is set to the managed container name at creation time.
- Existing containers are reused; config changes require recreate for create-time settings.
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
