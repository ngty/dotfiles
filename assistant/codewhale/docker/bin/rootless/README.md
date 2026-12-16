# Rootless Docker setup snippets (per distro)

Helpers for moving this workspace onto a rootless Docker daemon. They are
**check-first**: with no arguments each script prints what is missing and the
exact commands it would run, and exits non-zero. Add `--apply` to execute them.

| Script | Target |
|---|---|
| `arch.sh` | Arch Linux (native) |
| `ubuntu-wsl.sh` | Ubuntu, including Ubuntu under WSL2 |
| `_common.sh` | shared helpers — sourced, never run directly |

Rootful Docker is left untouched throughout: the rootless daemon runs as your
user on its own socket, and both can coexist.

## The differences worth knowing

**Arch.** `docker-rootless-extras` is **AUR-only** and ships systemd *user*
units — there is no `dockerd-rootless-setuptool.sh`. The script installs the AUR
package (via `paru` or `yay`), enables `docker.socket` for your user, and creates
the `rootless` context itself. `newuidmap`/`newgidmap` come from `core/shadow`;
`rootlesskit` and `slirp4netns` are in `extra`.

**Ubuntu / WSL.** Docker's upstream path applies: `docker-ce-rootless-extras`
(from Docker's apt repository, not the distro's `docker.io`) provides
`dockerd-rootless-setuptool.sh`, which installs the user units and the context.
Under WSL2 that needs **systemd enabled first**:

```ini
# /etc/wsl.conf
[boot]
systemd=true
```

then from Windows: `wsl --shutdown`. Without a user systemd session the
setuptool cannot install its units.

Both need: `newuidmap`/`newgidmap`, a 65536-long subordinate range in
`/etc/subuid` + `/etc/subgid`, and unprivileged user namespaces enabled
(the default on Arch's `linux`, `linux-lts` and `linux-zen`).

## After setup

```sh
./bin/preflight.sh --full        # verifies the daemon end to end
```

Two environment knobs matter for this workspace:

- `DOCKER_HOST` — what `bin/run.sh` and `bin/build.sh` actually need:
  `export DOCKER_HOST="unix://${XDG_RUNTIME_DIR}/docker.sock"`. Contexts are a
  convenience layered on top; if `docker context use rootless` misbehaves (a
  stale `~/.docker/contexts/meta/*/meta.json` produces
  `context not found`), use `DOCKER_HOST` and move on.
- `OS_RELEASE` / `FORCE_WSL` — only for exercising these scripts against fixture
  files, e.g. `OS_RELEASE=/tmp/os-arch ./bin/rootless/arch.sh`.

## Known limitation to expect

The image's entrypoint applies its egress rules with `iptables` and then drops
`CAP_NET_ADMIN`. Rootless containers get capabilities only over resources their
own user namespace governs, so **in-container `iptables` may fail**. If
`preflight.sh` reports that, the rules have to be applied outside the container
(on the host or the rootless bridge) — the entrypoint will refuse to start
rather than run unhardened, which is the intended behaviour.
