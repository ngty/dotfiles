# CodeWhale Hardened Workspace

Hardened Docker workspace for [CodeWhale](https://github.com/codewhale-hq/CodeWhale) — a containerized AI coding agent with network isolation, user remapping, and terminal TUI execution. The CodeWhale version is pinned per version line in `~/.config/codewhale/docker/env-<line>`.

## Prerequisites

- Docker (with BuildKit support)
- Config under `local/docker/` in the checkout, with `~/.config/codewhale/docker`
  as a symlink to it: a base `env` for credentials, plus one declarative profile
  per version line you want to run.

  ```sh
  REPO_ROOT="$(cd .. && pwd -P)"   # run from the docker/ tree
  mkdir -p "$REPO_ROOT/local/docker" ~/.config/codewhale
  cp samples/docker/env.sample    "$REPO_ROOT/local/docker/env"
  cp samples/docker/env-10.sample "$REPO_ROOT/local/docker/env-10"
  cp samples/docker/env-9.sample  "$REPO_ROOT/local/docker/env-9"
  cp samples/docker/env-8.sample  "$REPO_ROOT/local/docker/env-8"
  ln -s "$REPO_ROOT/local/docker" ~/.config/codewhale/docker
  ```

  Then fill credentials into `~/.config/codewhale/docker/env`. It sources the active
  profile at the bottom, so credentials live in exactly one file:

  ```sh
  # --- DeepSeek ---
  export DEEPSEEK_API_KEY="sk-..."

  # --- DashScope (Qwen) ---
  export DASHSCOPE_API_KEY="sk-..."
  export DASHSCOPE_OPENAI_URL="https://dashscope-intl.aliyuncs.com/compatible-mode/v1"

  # --- Google Gemini ---
  export GEMINI_API_KEY="AIza..."   # https://aistudio.google.com/apikey
  export GOOGLE_MODEL="gemini-3.1-pro-preview"   # google-route model pin

  # --- Vulnerability floor (policy, warns below this) ---
  export CODEWHALE_VULN_FLOOR="0.9.0"

  # --- Active version line (declared here, loaded by the scripts) ---
  : "${CODEWHALE_ENV_PROFILE:=env-10}"
  export CODEWHALE_ENV_PROFILE
  ```

  Each profile declares only that line's pin — the version, and optionally a
  registry override:

  ```sh
  # ~/.config/codewhale/docker/env-8
  export CODEWHALE_VERSION="0.8.66"
  ```

## Quick Start

```sh
# Build the hardened image
./bin/build.sh

# Launch on the version line, then pick the provider in-session
./scripts/codewhale
./bin/run.sh                            # same launcher without line selection
```

Every key present in `~/.config/codewhale/docker/env` is forwarded into the
container, so one launch serves every configured provider: switch with
`/provider google`, `/provider deepseek`, or `/provider openai` (no relaunch)
as long as that provider's key is set there.

> Gemini note: a Gemini app / Google AI Pro **subscription** does not
> authenticate the API. The `google` provider needs an API key from Google AI
> Studio, and CodeWhale does not read Google OAuth files. Verified on the 0.10
> line (0.10.4); the 0.8/0.9 lines are untested with `google`.

## Build

`bin/build.sh` removes any prior image and volume, then builds the hardened Docker image:

```sh
./bin/build.sh
```

The image is tagged `local/codewhale:v${CODEWHALE_VERSION}-hardened` and extends the upstream image `v${CODEWHALE_VERSION}` (version read from `~/.config/codewhale/docker/env`). `build.sh` derives the upstream registry from that version: `ghcr.io/hmbown/codewhale` serves 0.8.x / 0.9.x, while `ghcr.io/codewhale-hq/codewhale` serves 0.10.x and later — neither org backfills the other's line.

## Run

`bin/run.sh` handles the full lifecycle:

1. Loads API credentials and the pinned version from `~/.config/codewhale/docker/env`
2. Parses the workspace path and container command (split on `--`)
3. Creates a persistent volume for CodeWhale state (`codewhale-home`)
4. Launches the container with network admin capabilities and workspace mount

`--` separates the workspace path (before) from the container command (after).

```sh
./bin/run.sh                          # Launch TUI in current directory
./bin/run.sh -- bash                  # Drop into a shell in current directory
./bin/run.sh /path/to/project         # Launch TUI in specified directory
./bin/run.sh /path/to/project -- bash # Shell in specified directory
./bin/run.sh -- codewhale --help      # Pass arguments to codewhale CLI

# Version-line wrapper — picks the image, builds it on demand
./scripts/codewhale                       # 10 line (default)
./scripts/codewhale 8                     # 0.8 line
./scripts/codewhale 9                     # 0.9 line
./scripts/codewhale 0.10.5                # an exact version
./scripts/codewhale 10 /path/to/proj -- bash   # selector + normal run.sh args

# Provider choice happens in-session, not at launch:
#   /provider deepseek | openai | anthropic | google
```

`scripts/codewhale` selects a version line by sourcing its profile
(`~/.config/codewhale/docker/env-<line>`) rather than a floating tag, so a rebuild is
reproducible. It builds the hardened image if it is missing, and warns —
without blocking — when you select a version below `CODEWHALE_VULN_FLOOR` from
the base env. The script holds no version numbers and no fallback pins: asking
for a line whose profile is not deployed is an error, not a guess. A bare
invocation runs the 10 line; plain `bin/run.sh` honors the profile that `env`
sources by default (`env-10`).

## Architecture

```
bin/
├── build.sh              → Builds the Docker image
├── run.sh                → Orchestrates container launch
└── consolidate-tools.sh  → Copies session tools into docker/tools.d/
scripts/
└── codewhale             → Wrapper: run a version line (8/9/10, default 10)
docker/                       (symlink → ../common/docker)
common/docker/                (shared build context for docker and podman)
├── Dockerfile            → Image definition (extends upstream, adds hardening)
├── entrypoint.sh         → Dispatcher: CODEWHALE_CONTAINER_ENGINE (default docker)
├── entrypoint-docker.sh  → Runtime hardening (iptables, UID remap, permissions)
└── entrypoint-podman.sh  → Podman routing-only entrypoint (no iptables/UID remap)
```

### Security Hardening

| Measure | Detail |
|---------|--------|
| Network isolation | Blocks outbound access to private IPv4 ranges (10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16) and cloud metadata endpoints (169.254.169.254), plus the IPv6 equivalents (fc00::/7, fe80::/10, and the IPv4-mapped forms). The entrypoint verifies every rule landed and **refuses to start** if any is missing, so a missing `NET_ADMIN` is a hard failure rather than a silent downgrade |
| User remapping | Dynamically matches the container's `codewhale` user UID/GID to the host directory owner, preserving file ownership. Refuses to start if `/workspace` is owned by root **and** container root is host root, so the agent can never be silently root; under rootless Docker / `--userns-remap`, where uid 0 maps to an unprivileged host uid, it continues |
| Volume permissions | Force-chowns the CodeWhale state volume on every startup so remapped UIDs always own their data |
| Capability scoping | Only `NET_ADMIN` is added, on top of Docker's default set. It is then dropped from the **bounding set** before the agent execs, so root inside the container (sudo is passwordless) cannot flush the firewall rules. `NET_RAW` is dropped outright — nothing here needs packet-crafting sockets |
| Resource limits | `--pids-limit 2048`, `--memory`/`--memory-swap` (default `8g`, override with `CODEWHALE_MEMORY`), a capped `--tmpfs /tmp` (default `1g`, `CODEWHALE_TMPFS_SIZE`) so scratch writes stay off the writable layer, and `--init` so `docker-init` reaps zombies instead of the agent being PID 1 |
| Workspace guard | Refuses to run when the workspace resolves to `/`, `$HOME`, or an ancestor of it — launching from `~` would otherwise hand the agent `~/.ssh` and `~/.config/codewhale/docker/env` read-write. Projects *under* `$HOME` still work |
| Secret delivery | API keys are written to a `0600` temp file and passed with `--env-file`, so they never appear in the `docker run` argv (`ps` visibility). The file is removed by an EXIT trap |
| Git history protection | **Every** `.git` under the workspace — top-level repo, nested/vendored repos, and worktree `.git` files alike — is bind-mounted **read-only** over itself, so `commit`, `reset`, `gc`, `prune` and `reflog expire` fail while `status`/`log`/`diff`/`show` keep working (git only needs writes for mutations). The overlay cannot be undone from inside — remounting needs `CAP_SYS_ADMIN`, absent from the bounding set. Does **not** cover working-tree rewrites (`git checkout`, `restore`, `clean`), which stay possible by design |
| DNS pinning | Container DNS is pinned to Cloudflare (1.1.1.1) and Google (8.8.8.8) to avoid local resolver leaks |
| Sandbox mode | `DEEPSEEK_SANDBOX_MODE=workspace-write` is passed by `run.sh`, but **the OS command sandbox is not enforced in this image**: on Linux without bubblewrap — which it does not ship — the runtime applies none, and `/status`/`doctor` say so. Treat workspace scoping as coming from the single bind mount, not from this variable. `CODEWHALE_EXECPOLICY=strict` is likewise not read by the runtime |
| Approval prompts | Per line, via `CODEWHALE_APPROVAL_POLICY` — `run.sh` forwards it only when the active profile sets it. `accept-edits` is the 0.10 default for new installs (in-worktree edits skip the card, every command still asks); `auto` reviews calls itself instead of asking; `bypass` never asks; unset leaves the runtime default `on-request` (ask everything). This is the **only** in-session guard that is actually enforced — see the sandbox row above |

## Customization

- **Different image version**: set `CODEWHALE_VERSION` in `~/.config/codewhale/docker/env`, then rebuild with `./bin/build.sh`
- **Additional apt packages**: add them to the `RUN apt-get install` line in `docker/Dockerfile`
- **Network rules**: modify the iptables blocks in `docker/entrypoint-docker.sh`
- **Entrypoint behavior**: with no command the entrypoint execs the first runtime it finds — `codewhale-tui` (0.8.x/0.9.x) or `codewhale`/`codew` (0.10.x+). Pass `bash` or `sh` as the first argument to override
- **Provider switching**: use `/provider deepseek`, `/provider openai` (Qwen OpenAI-compatible), `/provider anthropic` (Qwen Anthropic-compatible), or `/provider google` (Gemini) inside a session. Provider credentials are passed through `run.sh` from `~/.config/codewhale/docker/env` — every key present is forwarded, so one launch serves every configured provider. `run.sh` only requires that at least one of `DEEPSEEK_API_KEY`, `DASHSCOPE_API_KEY`, `GEMINI_API_KEY`/`GOOGLE_API_KEY` is set; `CODEWHALE_PROVIDER` from the environment is ignored with a warning so a stale shell export cannot pin the session.
- **Default models**: DeepSeek uses the provider default (`deepseek-flash`, the same base model as `deepseek-v4-flash`); leave it unset. Gemini is pinned with `GOOGLE_MODEL="gemini-3.1-pro-preview"` in `env`, which `run.sh` forwards. `GOOGLE_MODEL` applies only on the `google` route — verified under `provider=deepseek` it is ignored — and wins over `[providers.google].model` in the state volume, so an in-session model change does not outlive the session. Do **not** pin `DEEPSEEK_MODEL` the same way: it is applied as a generic model override and breaks a Google session with `model … is not available from provider 'google'`.

## Upgrading

To move to a newer CodeWhale version, follow [UPDATE.md](UPDATE.md) — the full
playbook covering the vulnerability and 7-day age gates, the env-version change,
rebuild, smoke-test, and rollback steps.

Before or after a bump — or before moving to rootless Docker — run the readiness
check. It probes the live daemon rather than reading config:

```sh
./bin/preflight.sh          # daemon mode, iptables/IPv6, --dns, UID mapping
./bin/preflight.sh --full   # also boots the hardened image and verifies that
                            # the blocks land and `sudo iptables -F` is refused
```

It exits 0 when all checks pass, 1 when any fail, and 2 when it cannot reach the
daemon at all.

Moving to a rootless Docker daemon? `bin/rootless/` has per-distro setup
snippets, both check-first (they print what they would run and exit non-zero;
add `--apply` to execute):

```sh
./bin/rootless/arch.sh          # Arch Linux — AUR extras + systemd user units
./bin/rootless/ubuntu-wsl.sh    # Ubuntu / WSL2 — needs systemd enabled in wsl.conf
```

See [bin/rootless/README.md](bin/rootless/README.md) for the distro differences
and the `DOCKER_HOST` note.

## License

No license specified. Review upstream [CodeWhale](https://github.com/codewhale-hq/CodeWhale) licensing before redistribution.