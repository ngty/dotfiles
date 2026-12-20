# AGENTS.md — Docker Hardened AI Agent Workspace

## Project Overview

This is a hardened Docker workspace for running AI coding agents inside a security-constrained container. It builds on the CodeWhale base image and adds network isolation, user remapping, and container-level confinement at runtime. Note that the runtime's *own* OS command sandbox is not enforced on Linux without bubblewrap, which this image does not ship — `sandbox_mode` is advisory here, and the real scoping comes from the bind mounts.

- **Base image**: `ghcr.io/<registry>/codewhale:v${CODEWHALE_VERSION}`. The registry is derived by `bin/build.sh` from the version: `ghcr.io/hmbown/codewhale` serves 0.8.x / 0.9.x, `ghcr.io/codewhale-hq/codewhale` serves 0.10.x and later (each org 404s for the other's line). It is never hardcoded.
- **Version pin**: one declarative file per line — `~/.config/codewhale/docker/env-<line>` (`env-8`, `env-9`, `env-10`), copied from `samples/docker/env-<line>.sample`. `bin/profile.sh` is the only thing that loads them. `~/.config/codewhale/docker` is a symlink to the checkout's `local/docker/` config directory.
- **Local tag**: `local/codewhale:v${CODEWHALE_VERSION}-hardened`
- **Entrypoint**: `docker/entrypoint.sh` (dispatcher) → `entrypoint-docker.sh` — runs before any user command, applies hardening; selected via `CODEWHALE_CONTAINER_ENGINE` (default `docker`)
- **Default command**: execs the first runtime found — `codewhale-tui` on 0.8.x/0.9.x, `codewhale`/`codew` on 0.10.x+. A 0.10.x image ships **no** `codewhale-tui`.
- **Agent user**: `codewhale` (inside the container)
- **Build context**: `docker/docker` is a symlink to the shared `../common/docker` tree. Both the docker and podman trees use `common/docker` and build the same image with both entrypoints bundled; `docker/bin/run.sh` sets `CODEWHALE_CONTAINER_ENGINE=docker`, and the podman launcher sets `CODEWHALE_CONTAINER_ENGINE=podman`.

## Key Files

| File | Purpose |
|------|---------|
| `bin/build.sh` | Build the Docker image — derives the registry, removes old image/volume, builds from `docker/` |
| `bin/run.sh` | Launch the container — loads credentials, mounts workspace, applies network caps |
| `bin/profile.sh` | Sourced library: resolves and loads the active `env-<line>` profile. No-op when `CODEWHALE_VERSION` is supplied explicitly |
| `bin/preflight.sh` | Readiness gate — probes the live daemon (iptables/IPv6, `--dns`, UID mapping); `--full` boots the image and verifies the hardening contract |
| `bin/rootless/` | Per-distro rootless Docker setup snippets (`arch.sh`, `ubuntu-wsl.sh`), check-first with `--apply` |
| `bin/consolidate-tools.sh` | Copies session tool scripts into `docker/tools.d/` after container exits |
| `scripts/codewhale` | Wrapper: picks a version line (`8`/`9`/`10`, default `10`) or an exact version, builds on demand, then execs `bin/run.sh` |
| `docker/Dockerfile` | (Shared at `common/docker/Dockerfile`; `docker/docker` is a symlink.) Image definition — installs `gosu`, `iptables`, `passwd`, `curl`; copies the entrypoints and dispatcher. Takes `CODEWHALE_VERSION` and `CODEWHALE_REGISTRY` as required build args (no defaults, on purpose) |
| `docker/tools.sh` | Tool dependency dispatcher — runs all scripts in `docker/tools.d/` |
| `docker/entrypoint.sh` | Entrypoint dispatcher — reads `CODEWHALE_CONTAINER_ENGINE` (default `docker`) and execs `entrypoint-<engine>.sh` |
| `docker/entrypoint-docker.sh` | Runtime hardening — iptables blocks (IPv4 + IPv6, fail-closed), UID remap, permission fixes, capability drop, command routing |
| `docker/entrypoint-podman.sh` | Podman routing-only entrypoint — no iptables/UID remap/capability drop (podman hardens at run time) |
| `samples/docker/env.sample` | Base environment template — credentials, optional registry mirror, `CODEWHALE_VULN_FLOOR`, and the default line name. Data only; it loads nothing |
| `samples/docker/env-<line>.sample` | Per-line pin (`CODEWHALE_VERSION`), optional per-line registry. This is the **only** place a version is recorded |
| `UPDATE.md` | Upgrade playbook — version gates, rebuild/smoke-test, rollback; follow before bumping a version |
| `.gitignore` | Ignores agent state (`.codewhale/`, `.deepseek/`, `sessions/`) and generated output (`out/`) |

## Build Commands

```sh
# Normal rebuild — deletes the old image (and with -f the state volume) first
./bin/build.sh
./bin/build.sh -f        # also nukes codewhale-home (loses conversations/history)

# Try a version without touching the deployed profile
CODEWHALE_VERSION=0.9.13 ./bin/build.sh && CODEWHALE_VERSION=0.9.13 ./bin/run.sh
```

A manual `docker build` must pass **both** build args, because the Dockerfile has no defaults:

```sh
. ~/.config/codewhale/docker/env            # loads CODEWHALE_VERSION via the profile
docker build --build-arg CODEWHALE_VERSION="$CODEWHALE_VERSION" \
  --build-arg CODEWHALE_REGISTRY="ghcr.io/codewhale-hq/codewhale" \
  -t "local/codewhale:v${CODEWHALE_VERSION}-hardened" docker
```

## Run Commands

```sh
# Launch the agent session (requires API credentials in ~/.config/codewhale/docker/env)
./bin/run.sh

# Drop into a shell inside the container
./bin/run.sh -- bash

# Pass arguments through to the agent CLI
./bin/run.sh -- codewhale --version

# Launch / shell in a specific workspace directory
./bin/run.sh /path/to/project
./bin/run.sh /path/to/project -- bash

# Version-line wrapper — sources env-<line>, builds on demand
./scripts/codewhale                   # 10 line (default)
./scripts/codewhale 8                 # 0.8 line
./scripts/codewhale 0.10.5            # exact version
./scripts/codewhale 10 /path -- bash  # selector + normal run.sh args

# Provider choice is in-session, not at launch: /provider deepseek|openai|anthropic|google

# Readiness gate — run after touching entrypoint-docker.sh / run.sh, and before a bump
./bin/preflight.sh
./bin/preflight.sh --full
```

## Architecture Notes

- The entrypoint runs as **root** (required for `iptables` and `usermod`), then drops to the `codewhale` user via `gosu` before executing the target command.
- Host UID/GID is read from `/workspace` via `stat` and applied to the container's `codewhale` user — this ensures files written inside the container match host file ownership. A root-owned workspace is refused unless container root maps to an unprivileged host uid (rootless Docker / `--userns-remap`), which would otherwise silently make the agent root.
- A Docker volume (`codewhale-home`) persists agent state (conversations, configuration, notes) across container restarts.
- Network hardening blocks the RFC 1918 private ranges (10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16) and the metadata endpoint (169.254.169.254) over **IPv4 and IPv6** (ULA `fc00::/7`, link-local `fe80::/10`, and the IPv4-mapped forms). After applying them the entrypoint **verifies every rule and refuses to start** if any is missing, so a lost `NET_ADMIN` is a hard failure rather than a silent downgrade.
- `CAP_NET_ADMIN` is dropped from the **bounding set** before the agent execs. Passwordless sudo is deliberately broad (session tool scripts need `apt-get`, `install`, `tar`, `ln`), so the capability drop is what stops root inside the container from flushing the firewall. Expect `sudo iptables -F` to fail with "Permission denied" — that is the control working.
- DNS is pinned to public resolvers (1.1.1.1, 8.8.8.8) to prevent local resolver leaks. `bin/preflight.sh` checks that the daemon honours `--dns`.
- **`CODEWHALE_EXECPOLICY=strict` is inert.** It has zero occurrences in the 0.8.66 binaries and is absent from 0.10.4's `crates/config/src/env_overrides.rs`; the runtime never reads it. The real controls are the container boundary, the non-root uid, and the capability drop — do not treat the variable as one.
- Agent approval prompts are a runtime setting, not a workspace one: the approval card's `a` key approves all subsequent calls, `Shift+Tab` cycles the permission dial, and `approval_policy` in `~/.codewhale/config.toml` persists a posture (global, all lines).

## Constraints

When editing files in this project, observe the following rules:

- **Do not remove or weaken** the iptables rules in `docker/entrypoint-docker.sh` without explicit user approval, and **do not remove the verification loop** that follows them. The four original IPv4 `-A` lines are byte-stable; additions (IPv6) are welcome.
- **Do not remove the `CAP_NET_ADMIN` bounding-set drop** in the entrypoint. It is the reason the firewall holds against root inside the container.
- **Keep the read-only `.git` overlay** in `bin/run.sh`. Every `.git` found under the workspace (root, nested/vendored repos, worktree `.git` files) is bind-mounted read-only over itself; it is the only mechanism preventing history mutation (commit/reset/gc/reflog) from inside the container, and a policy or prompt cannot substitute for a read-only mount. `bin/preflight.sh` only pins the root `.git` on purpose — it is a smoke test of the mechanism, not a reimplementation of the discovery loop.
- **Do not modify** the UID remapping logic in `entrypoint-docker.sh` — it exists to prevent permission drift on host files. The root-owned-workspace guard in front of it is part of that logic.
- **Approval relaxation is per-line.** `CODEWHALE_APPROVAL_POLICY` is forwarded by `bin/run.sh` only when the active profile sets it — never hardcode it in the script, and do not set it in `env-8`. Keeping it in `env-10` scopes the relaxed posture to the line that needs it. Note that `permission_posture` in `~/.codewhale/settings.toml` is *shared* state which 0.10.x writes when you use `/config` or `Shift+Tab`, and a saved value there can override the env var; 0.8.66 has no such key (verified with `strings`), so setting it does not leak into the 8 line.
- **Do not change** the `CODEWHALE_EXECPOLICY` environment variable in `bin/run.sh` without explicit approval. It is inert (see above), so changing it cannot tighten anything; it is kept as a visible statement of intent.
- **Version pins live only in `env-<line>` profiles.** Never hardcode a version in scripts, the Dockerfile, or docs that read as configuration. `scripts/codewhale` holds no version numbers for exactly this reason.
- **Do not hardcode the registry.** `bin/build.sh` derives it from the version; a hardcoded org breaks the other line.
- **Shell strictness**: bash scripts use `set -euo pipefail`; the entrypoints (`entrypoint.sh`, `entrypoint-docker.sh`, `entrypoint-podman.sh`) are POSIX `#!/bin/sh` with `set -eu` (no bashisms — no `[[`, `==`, arrays, or `source`). `bin/build.sh` is POSIX sh *without* `set -e` on purpose: a failing `docker rmi` must not abort a rebuild.
- **State and output stay out of git**: `.codewhale/`, `.deepseek/`, `sessions/` (agent state) and `out/` (generated logs) are git-ignored. Do not commit them.

## File-Specific Guidelines

- **`docker/Dockerfile`**: Tool installation is delegated to `tools.sh` (dispatches to `tools.d/*.sh`, copied as one layer, then removed). To add packages, add a standalone script to `docker/tools.d/` — reviewable before rebuild. Both ARGs stay defaultless so a bare `docker build` fails loudly instead of pulling the wrong line; the `InvalidDefaultArgInFrom` lint is skipped at the top of the file for that reason.
- **`docker/tools.sh`**: Dispatcher that runs every `*.sh` in `docker/tools.d/` in sorted order. Not mounted into the container — only consumed by the Dockerfile at build time.
- **`docker/entrypoint.sh`**: POSIX `sh` dispatcher. Defaults to `docker` (the hardened entrypoint) so an unset variable never skips hardening; rejects unknown values. Keep the default as `docker`.
- **`docker/entrypoint-docker.sh`**: POSIX `sh`. Order matters: firewall → verify → UID guard/remap → sudoers → state `chown` → capability drop → exec. The runtime probe (`codewhale-tui` → `codewhale` → `codew`) exists because 0.10.x dropped `codewhale-tui`; keep the fallback order. `docker/bin/run.sh` explicitly sets `CODEWHALE_CONTAINER_ENGINE=docker`.
- **`bin/profile.sh`**: sourced, never executed. Must stay a no-op when `CODEWHALE_VERSION` is already set, or `CODEWHALE_VERSION=x.y.z ./bin/build.sh` breaks.
- **`bin/preflight.sh`**: probes must bypass the image entrypoint (`--user 0 --entrypoint /bin/sh`) — going through it would test the *agent's* dropped capability instead of the daemon's. Only the `--full` contract check runs the real entrypoint. Never report a PASS from output that isn't a number (a uid check once passed on an error message).
- **`bin/rootless/`**: check-first by design — print the commands, exit non-zero, `--apply` to execute. Arch uses AUR `docker-rootless-extras` + systemd user units (no setuptool); Ubuntu/WSL uses `docker-ce-rootless-extras` + `dockerd-rootless-setuptool.sh` and needs systemd enabled in `/etc/wsl.conf`.
- **`bin/run.sh`**: bash with `set -euo pipefail`. It requires at least one provider credential (`DEEPSEEK_API_KEY`, `DASHSCOPE_API_KEY`, or `GEMINI_API_KEY`/`GOOGLE_API_KEY`) and forwards every key present, so `/provider` can switch in-session. `CODEWHALE_PROVIDER` from the environment is ignored with a warning and never forwarded — one launch path (`scripts/codewhale`), provider chosen in-session or by saved config. `GOOGLE_MODEL` is forwarded when the profile or base env sets it (it only applies on the `google` route); `DEEPSEEK_MODEL` must not be forwarded — it behaves as a generic model override and breaks a Google session. `TARGET_DIR` is derived via `pwd -P` (physical path, no symlinks) — do not replace with `$(pwd)`. It refuses a workspace that resolves to `/`, `$HOME`, or an ancestor of `$HOME` (mounting home would expose `~/.ssh` and the credential file); projects *under* `$HOME` are still allowed. Secrets go through a `0600` temp file passed with `--env-file`, never argv, and the EXIT trap removes it — keep the trap when editing. Container limits (`--pids-limit`, `--memory`, `--tmpfs`, `--init`) are tunable via `CODEWHALE_MEMORY` / `CODEWHALE_TMPFS_SIZE`; relax them only for a workload that genuinely needs it. When the workspace has `.git` entries, each is overlaid read-only (`-v "$gitdir:/workspace/<rel>:ro"`, discovered with `find … -name .git -prune`) so history cannot be mutated from inside — keep that discovery, and note the documented gap: `git checkout`/`restore`/`clean` still rewrite the working tree.
- **`bin/build.sh`**: intentionally nukes the old volume and image before rebuilding. If you need to preserve state between builds, modify this behavior with user approval.
- **`scripts/codewhale`**: the only launcher wrapper. It selects a profile, may build the image, and execs `bin/run.sh`. It sets no provider: the provider is chosen in-session with `/provider` (Gemini = `google`, API-key only via `GEMINI_API_KEY`/`GOOGLE_API_KEY`; a Gemini app subscription is not an API credential). Keep it minimal.
- **`sessions/`**: Per-session tracking directories. Each session gets a `session-<DATE>-<ID>` directory. **When the agent installs a tool during a session, it must create the next available `tool-NNN.sh` file inside `$CODEWHALE_TOOLS_DIR`** — 1st tool goes to `tool-001.sh`, 2nd to `tool-002.sh`, and so on. Each file is a standalone shell script (shebang, `set -eu`, install commands) that can run independently. On session exit, `consolidate-tools.sh` copies all `tool-*.sh` into `docker/tools.d/` for the next build and removes the consumed session directory. Avoids write conflicts across concurrent sessions.
- **`UPDATE.md`**: the version-upgrade playbook. When bumping a version, follow it (vulnerability + 7-day age gates, profile edit, rebuild, smoke-test, rollback) instead of making ad-hoc edits.
