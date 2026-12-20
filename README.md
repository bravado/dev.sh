# dev.sh

`dev.sh` creates and reuses development containers without requiring a Compose
file in every project. Point it at a project directory to open an isolated
workspace, or point it at a catalog service or image to run a supporting
container.

The important idea is that containers are persistent:

1. The first invocation creates and starts a managed container.
2. Later invocations reuse that container and preserve its filesystem and
   running terminal sessions.
3. Changes to mounts, ports, environment variables, or other creation settings
   require `--rebuild`.

Managed containers use the `devsh_` name prefix by default and join the
`dev_default` network, so they can reach one another by name or alias.

## Requirements

On the host:

- Bash
- Docker or Podman
- `jq`
- either mikefarah/yq v4+ or python-yq

Workspace images must contain `bash`. The default tmux backend also requires
`tmux`. The default
`bravado/dev.sh:master` image includes both, along with common development tools
and [mise](https://mise.jdx.dev/).

## Quick start

Clone this repository, add its script to your `PATH`, and use `dev.sh` to open
the repository's own development environment:

```bash
git clone https://github.com/bravado/dev.sh.git
cd dev.sh

mkdir -p "$HOME/.local/bin"
ln -s "$PWD/bin/dev.sh" "$HOME/.local/bin/dev.sh"
export PATH="$HOME/.local/bin:$PATH"

dev.sh .
```

The final command uses `dev.sh` to create and enter a workspace for this same
repository. Its committed `.dev.sh.yml` supplies the development mounts and
tmux layout, making the repository itself a working example of the tool.

The script resolves the symlink before locating its `catalog/` directory, so
catalogs continue to work when `dev.sh` is invoked from another directory. Add
`$HOME/.local/bin` to your shell configuration if it is not already on your
`PATH`.

## Open another project workspace

Once installed, change to any project directory and run:

```bash
dev.sh .
```

On the first run, `dev.sh`:

- creates a container named from the directory, such as `devsh_my-project`;
- bind-mounts the project at the **same absolute path** inside the container;
- uses that path as the container working directory;
- starts the container and creates the configured tmux layout; and
- attaches the terminal to the tmux session.

Detach from tmux with `Ctrl-b d`. Run `dev.sh .` again to return to the same
container and session.

Run a one-off command instead of attaching to tmux:

```bash
dev.sh . -- npm test
dev.sh . --user root -- apt-get update
```

The `--` separator is recommended because it makes the start of the command
unambiguous. `--user` applies to the command executed in the running container;
the container itself is created with the current host UID and GID.

Use a different image for this workspace:

```bash
dev.sh . --image registry.example.com/team/php-dev:8.4
```

Use `--name` when two projects have the same directory name:

```bash
dev.sh . --name billing-api
```

## Configure a workspace

Add `.dev.sh.yml` to the project. A typical configuration looks like this:

```yaml
image: registry.example.com/team/php-dev:8.4

ports:
  - "8080:8080"

environment:
  APP_ENV: development

volumes:
  - ${HOME}/.ssh:/home/app/.ssh:ro
  - app-cache:/home/app/.cache:chown

x-dev:
  requires:
    - docker
  tmux:
    session: app
    windows:
      - name: editor
        panes:
          - cmd: nvim
          - split: h
            size_percent: 35
            cmd: bash
      - name: server
        panes:
          - cmd: make serve
```

Preview container creation without changing anything:

```bash
dev.sh . --dry-run
```

After editing creation settings, recreate the container:

```bash
dev.sh . --rebuild
```

`--rebuild` removes the managed container and creates it again. Bind-mounted
files and named volumes remain, but changes made only in the old container's
writable layer are lost.

### How configuration is resolved

Workspace configuration starts with `catalog/default.yml`. The script then
looks for `.dev.sh.yml` files from the filesystem root down to the workspace:

```text
/.dev.sh.yml
/home/.dev.sh.yml
/home/me/.dev.sh.yml
/home/me/project/.dev.sh.yml
```

Parent configuration is merged first and the closest file wins. Objects are
merged recursively; arrays are replaced, not appended. Environment variables
in string values are expanded, so `${HOME}` in a volume declaration refers to
the host environment.

Project overrides are only merged when the `default` catalog is selected. A
named service catalog such as `catalog/docker.yml` is self-contained and
ignores `.dev.sh.yml`.

The default catalog also receives a persistent mise mount at
`/home/app/.local/share/mise` unless configuration already mounts that
destination.

## Optional Herdr Core terminal backend

[Herdr Core](https://github.com/herdrdev/herdr-core) (`hc`) can manage multiple
persistent terminals and coding agents in each project container instead of
tmux. The host core discovers the remote terminals; each container core owns
its own programs, terminal history and files.

Install a current Herdr Core on the **host**, as the user who runs dev.sh,
following the [upstream installation instructions](https://github.com/herdrdev/herdr-core#install).
Use an image built from this revision (or a custom image that does not start
tmux when Herdr is selected):

```bash
make build DOCKER_TAG=bravado/dev.sh:herdr-test
```

Then configure a project:

```yaml
image: bravado/dev.sh:herdr-test

x-dev:
  terminal:
    backend: herdr
  herdr:
    terminals:
      - name: backend
        cmd: codex
      - name: frontend
        cmd: codex
      - name: review
        cmd: claude
      - name: shell
        cmd: bash
```

The agent programs must already be installed in the workspace, for example by
the image or project mise configuration. Herdr does not install them.
Set a unique lowercase name (1–32 letters, digits, hyphens or underscores,
not a terminal ID such as `t7`) for each terminal. Commands are shell strings
run with `/bin/bash -lc` in the project directory, not on the host.
Omit `terminals` for a single shell or set `terminals: []` to only register
the workspace without starting any programs.

```bash
dev.sh . --dry-run
dev.sh .                # first creation
dev.sh . --rebuild      # use instead when migrating an existing workspace
hc machine ls
hc ls
```

The normal workspace invocation starts the container, installs mise tools if
configured, registers it via Herdr's [custom transport](https://github.com/herdrdev/herdr-core/blob/master/docs/machines.md#use-another-way-in),
starts missing named terminals, and attaches the first configured terminal
when run from an interactive TTY. Without a TTY it returns after registration.
Detach from hc with Ctrl+\; the programs remain in the container.
By default, opening again recreates any *missing or finished* configured
terminal, leaving live named terminals and additional app-created terminals
alone. The CLI prints the actual machine name: use it in
`hc attach <machine>/<terminal>` or `hc run --bg --on <machine> --cwd <project-path> codex`.

dev.sh uses `hc machine add --install` to let Herdr install a compatible
remote binary in the container user's home when necessary. The image may
also supply `herdr-core` on PATH. Registration uses the full container ID
and a non-PTY `docker exec -i ... sh -c` or Podman equivalent. No container
SSH daemon, exposed management port, host Herdr socket, or host Docker
socket is needed. Make sure the host core and dev.sh use the same local
engine/context and account; the core executes the transport command with
its own environment. A writable container home, sh and Bash are required.

`dev.sh <name-or-alias>` reopens the registered workspace. `dev.sh stop`,
`rm` and `--rebuild` forget the matching host registration as appropriate.
Stopping a container ends its processes; recreating a container loses its
writable-layer changes and gives it a new Herdr registration. Detaching or
restarting just Herdr Core is different from stopping the container.
If hc is unavailable during cleanup, remove the stale entry manually with
`hc machine rm <machine>`. Containers stopped/removed outside dev.sh may
also leave an offline registration.

`dev.sh . -- <command>` still runs a normal container exec; it does not
register or launch Herdr terminals. `--tmux-reset` is only valid with tmux.
The backend is recorded at container creation; switch it using `--rebuild`.
The default `tmux` backend preserves existing behavior. `none` skips both
terminal backends and prints the workspace name (use `-- bash` for a shell).

The original `herdr` TUI has its own sessions; this integration uses the
newer **Herdr Core** and its clients. The host core aggregates remote
machines; Android visibility through a host core over SSH has not yet been
validated. Test that separately before relying on mobile management.

### Project isolation

The Herdr backend uses the existing dev.sh container boundary, not a new
security sandbox. It does not add the usual implicit shared host mise mount:
runtime installs stay in the container unless you explicitly configure a
dedicated project volume. Explicit project configuration is still honored.
Review inherited `.dev.sh.yml` overrides carefully: do not mount host
Docker/Podman or Herdr sockets, a shared home, other workspaces, broad host
paths, shared writable runtime stores or unrestricted credentials when
running agents that must be isolated. Avoid privileged mode and unnecessary
capabilities/devices. Use separate networks (e.g. `--network project-a`)
when projects should not share network services. The existing default
`dev_default` network is shared, and the repository's own example config
mounts the host Docker socket: it is **not** an isolated agent profile.
Keep each container's Herdr state private, and never expose a core's raw
socket to untrusted clients.

### Test the integration

```bash
make test-herdr                       # mock engine and hc, real dev.sh CLI
scripts/smoke-herdr.sh bravado/dev.sh:herdr-test  # real host acceptance
```

The smoke test uses a scratch host core and two temporary project containers
and networks. It checks multiple terminals, filesystem separation, remote
execution, idempotent re-entry, stop/restart, rebuild and registration cleanup.
It requires the actual Herdr Core and a running Docker or Podman engine.

## Use mise for project runtimes

The default image includes mise but does not install a global Node.js, Python,
or other language version. Commit a `mise.toml` in the project instead:

```toml
[tools]
node = "24"
```

When a workspace containing `mise.toml` starts, `dev.sh` runs `mise install` in
the container. Runtime installations and caches persist through the host mount,
while each project selects its own versions.

For example:

```bash
dev.sh . -- node --version
dev.sh . -- npm install
```

## Run a catalog service or image

If the first argument is not a directory or an existing managed container,
`dev.sh` treats it as an image/service target:

```bash
dev.sh docker
```

For a simple target name, the script first looks for
`catalog/<target>.yml`. In this repository, `docker` selects
`catalog/docker.yml`, which starts a privileged Docker-in-Docker service and
prints its managed container name. A target tag overrides the catalog image's
tag:

```bash
dev.sh docker:27
```

If no matching service catalog exists, the target is treated as an image and
`catalog/default.yml` supplies the remaining defaults:

```bash
dev.sh bravado/dev.sh:master -- bash
```

The image must stay running long enough for `dev.sh` to execute an interactive
command in it. Also note that default-catalog behavior, including its
`x-dev.default_command`, still applies to image targets without their own
catalog. For reusable services, a dedicated catalog file is usually clearer.

### Service dependencies

A configuration can start other catalog services before its own container:

```yaml
x-dev:
  requires:
    - docker
```

Required services are started in order. A service can expose environment values
to its dependents:

```yaml
x-dev:
  environment:
    DOCKER_HOST: tcp://{{name}}:2375
    DOCKER_TLS_CERTDIR: ""
```

Placeholders use the service context; `{{name}}` is the managed container name.
Values in the dependent container's regular `environment:` section take
precedence over injected values.

## Work with existing containers

You can use either a managed container's name or one of its aliases:

```bash
dev.sh ps
dev.sh billing-api
dev.sh billing-api -- php -v
```

If the container is stopped, `dev.sh` starts it. A workspace target reopens its
tmux session; a service target runs its configured default command or prints its
container name.

Generated names replace `/`, `:`, and `.` with `_`. The default `devsh_` prefix
can be changed for all newly created containers:

```bash
DEVSH_PREFIX=myteam_ dev.sh .
```

Every managed container receives both its full container name and its short
unprefixed name as network aliases.

## Command reference

### Start, enter, or rebuild

```text
dev.sh <folder> [options] [-- command...]
dev.sh <image-or-service> [options] [-- command...]
dev.sh <existing-name-or-alias> [--user USER] [-- command...]
```

Creation options:

| Option | Purpose |
| --- | --- |
| `--name NAME` | Set the managed container name. |
| `--network NETWORK` | Join a network other than `dev_default`. |
| `--alias ALIAS` | Add a network alias when creating the container. |
| `--image IMAGE` | Override the image for a workspace target only. |
| `--rebuild` | Recreate the container with current configuration. |
| `--dry-run` | Print the engine command without changing state. |
| `--tmux-reset` | Recreate the configured workspace tmux session. |
| `--key VALUE` | Supply a value to exposed-environment templates. |

Execution option:

| Option | Purpose |
| --- | --- |
| `--user USER` | Run the explicit command as this container user. |

Unknown `--key value` or `--key=value` pairs are stored as template parameters
and are available while rendering `x-dev.environment`. They are not passed
directly to Docker or Podman. Parameters are preserved by `--rebuild`, with
newly supplied values taking precedence.

### Inspect and manage

```bash
dev.sh ps                         # list managed containers; * means running
dev.sh ls                         # alias for ps
dev.sh info <name-or-alias>       # status, published ports, connection string
dev.sh logs <name-or-alias> -f    # host-side container logs
dev.sh stop <name-or-alias>
dev.sh rm <name-or-alias-or-dir>
dev.sh rm -f <name-or-alias-or-dir>
dev.sh cd <name-or-alias>         # print a running workspace's host path
```

`rm` refuses to remove a running container unless `-f` or `--force` is used.
Passing a directory to `rm` resolves the managed container associated with that
workspace.

`inspect` is intentionally different from `info`:

```bash
dev.sh inspect <name-or-alias> [docker-inspect-arguments...]
```

It runs `docker inspect` **inside** the selected running container. This is
useful for a workspace with access to a Docker daemon; use `info` for details
about the selected managed container itself.

Save a container's current filesystem as an image:

```bash
dev.sh commit <name-or-alias> [tag]
```

The resulting image is `bravado/dev.sh:<tag>`. If the tag is omitted, the full
managed container name is used.

### Manage network aliases

```bash
dev.sh alias add <container-or-alias> <new-alias>
dev.sh alias rm <alias>
```

Aliases are added to every network currently joined by the container and can be
used both as CLI identifiers and as DNS names between managed containers.

## Configuration reference

Top-level keys mostly map to container creation options:

| Key | Meaning |
| --- | --- |
| `image` | Image used by a workspace or catalog service. |
| `command` | Container startup command; accepts a string or array. |
| `ports` | Port mappings such as `8080:80`. |
| `environment` | Environment map or list. |
| `volumes` | Bind mounts and named volumes. |
| `working_dir` | Container working directory. Workspace mode overrides this with the workspace path. |
| `privileged` | Enable privileged mode with `true`. |
| `security_opt` | One or more security options. |
| `cap_add` | One or more Linux capabilities. |
| `devices` | One or more device mappings. |
| `sysctl` | Map, list, or single sysctl value. |

`x-dev` contains behavior implemented by this wrapper:

| Key | Meaning |
| --- | --- |
| `requires` | Catalog targets to start first. |
| `environment` | Environment values exposed to dependent containers. |
| `default_command` | Command executed after start when no command was supplied; string or array. |
| `connection.url` | Template shown by `dev.sh info`. |
| `user.additional_groups` | Supplemental group names or GIDs. |
| `user.auto_group_from_docker_sock` | Automatically add the mounted Docker socket's GID; defaults to `true`. |
| `terminal.backend` | Workspace terminal backend: `tmux` (default), `herdr`, or `none`. |
| `herdr.terminals` | Named Herdr Core terminals and shell commands (Herdr backend only). |
| `tmux.session` | Session name; defaults to `main`. |
| `tmux.windows` | Workspace window and pane layout. |

### Named-volume ownership

Append `:chown` to a **named volume** to make `app:app` own the mounted content
when the container is first created:

```yaml
volumes:
  - app-cache:/home/app/.cache:chown
```

`:chown` is rejected for host bind mounts because recursively changing host file
ownership would be unsafe. It runs only on creation, including `--rebuild`.

### Supplemental groups and the Docker socket

To access a host socket whose group differs between machines:

```yaml
volumes:
  - /var/run/docker.sock:/var/run/docker.sock

x-dev:
  user:
    additional_groups:
      - docker-sock
      - sock:/path/to/another.sock
      - 1234
      - docker
```

`docker-sock` (or `docker.sock`) resolves the host GID of
`/var/run/docker.sock`; `sock:/path` resolves the GID of another host path.
Numeric GIDs and group names are passed through unchanged. Mounting the Docker
socket enables its GID automatically unless disabled:

```yaml
x-dev:
  user:
    auto_group_from_docker_sock: false
```

### Tmux layouts

```yaml
x-dev:
  tmux:
    session: workspace
    windows:
      - name: code
        layout: even-horizontal
        panes:
          - cmd: nvim
          - cmd: bash
      - name: services
        panes:
          - cmd: make serve
          - split: v
            size_percent: 30
            target: 0
            cmd: make logs
```

Pane fields:

- `cmd`: command sent to the pane; defaults to `bash`.
- `split`: `h`, `horizontal`, `v`, or `vertical`.
- `size_percent`: split size from `1` to `99`.
- `target`: zero-based index of the pane to split; defaults to the previous
  pane.

If any pane uses `split`, `size_percent`, or `target`, the window's `layout` is
not applied. Layout creation is idempotent for an existing session; use
`--tmux-reset` to discard and rebuild it.

## Troubleshooting

- **Configuration changes appear to do nothing:** run `dev.sh . --rebuild`.
- **A workspace opens the wrong same-named project:** give one of them a unique
  `--name`; `dev.sh` reports ambiguous workspace matches when it can detect
  them.
- **A container name conflicts:** `dev.sh` will not replace an unmanaged
  Docker/Podman container. Rename or remove the conflicting container, or use
  `--name`.
- **Docker or Podman selection is wrong:** set `CONTAINER_ENGINE=docker` or
  `CONTAINER_ENGINE=podman`. Docker is preferred when both are installed.
- **A command disappeared after `--rebuild`:** rebuild preserves catalog
  parameters, aliases, image, and network when possible, but it does not
  preserve changes made only in the container's writable layer.

## Smoke test

The integration test creates and removes temporary containers, volumes, and
images:

```bash
scripts/smoke.sh [image] [name] [alias] [volume-name]
```

Its default image is `bravado-dev-mise-test`; build or provide a compatible image
before running it.
