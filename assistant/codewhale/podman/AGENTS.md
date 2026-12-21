# AGENTS.md — Podman Workspace (operational rules)

This tree runs CodeWhale on **rootless podman**. It is forked from
`codew-safe-v3` and keeps that security model: an internal network, an egress
proxy that injects the real API key, an unprivileged uid, no capabilities, and
an immutable root filesystem.

Docker is not used here at all. The image is built with `podman build` from the
shared `common/docker` context (both `docker/docker` and `podman/docker` are
symlinks to it). The image bundles both entrypoints; the podman launcher sets
`CODEWHALE_CONTAINER_ENGINE=podman` so the dispatcher runs
`entrypoint-podman.sh` (routing only, no Docker iptables/UID-remap). Hardening
is still applied at run time, so nothing in this tree needs `NET_ADMIN` or
`/dev/net/tun`.

---

## 1. Filesystem

- **The root filesystem is read-only.** `/tmp`, `/home/codewhale/.cache` and
  `/home/codewhale/.local` are writable. `/home/codewhale/.local` is a shared
  named volume (`codewhale-tools`), so user-space installs persist across
  sessions and projects. `/tmp` is `tmpfs` and `noexec`. Do not try to install
  system packages or write anywhere else except `/workspace` and
  `/home/codewhale/.codewhale`.
- **`/tmp` is `noexec`.** Compile and run inside `/workspace`, not `/tmp`.
- **`.git` is read-only** at every depth, including worktree `.git` files. The
  image has no `git` binary yet, so `git` commands fail with `not found` for now.
  Leave changes in the working tree and tell the user to commit from the host.
  The read-only pin holds regardless.
- **`.env*` is masked** with `/dev/null`, discovered at unbounded depth and
  case-insensitively (like `local/`). `.env.example`, `.env.sample` and
  `.env.template` stay readable. Never try to read or write a real `.env`; tell
  the user to edit it on the host.

## 2. Network

- Attached to `codewhale-isolated-net`, which has **no gateway**. Direct egress
  does not exist; the only route out is `http://egress-proxy:8080`.
- Only domains in `~/.config/codewhale/proxy/allowlist.txt` are reachable;
  others return **403**. On non-LLM hosts only `GET`/`HEAD`/`OPTIONS` are
  allowed, and `Authorization` headers are stripped — writes return **405**.
- Do not retry a 403/405. Report the exact host so the user can allowlist it.
- `DEEPSEEK_API_KEY` inside the container is a **dummy**. The proxy injects the
  real key at the TLS layer. Never try to replace or debug it.

## 3. Capabilities and state

- Rootless, `--cap-drop=ALL`, `--security-opt=no-new-privileges`. `sudo`, `su`
  and package managers are unavailable.
- State is a per-project volume (`codewhale-home-<hash>`) mounted at
  `/home/codewhale/.codewhale`, so concurrent repositories stay isolated.
- Defaults: `--memory 4g`, `--pids-limit 256`. Do not spawn unbounded worker
  pools.

---

## Editing this tree

- **Keep the build context shared.** `common/docker` is the single build context
  for both trees; `docker/docker` and `podman/docker` are symlinks to it. Do not
  duplicate the Dockerfile/tools/entrypoints into a tree. The image bundles both
  entrypoints; `bin/codew-safe` sets `CODEWHALE_CONTAINER_ENGINE=podman` so the
  dispatcher runs `entrypoint-podman.sh` (never the Docker iptables/UID-remap
  entrypoint); do not enable `NET_ADMIN` or `iptables` hardening in the podman
  run. Keep the dispatcher's default engine `docker` (the hardened entrypoint).
- **Keep build and run separate.** `bin/build.sh` owns the image build and
  preparation (podman build, proxy start/restart, network, shared volumes);
  `scripts/codewhale` may only *ensure* the shared egress proxy is running and
  current (`codew-proxy ensure`, idempotent, no secrets prompt) before handing
  off to `bin/codew-safe`, which refuses with a `bin/build.sh` hint when the
  image, proxy, or shared volume is missing — do not let the launcher build or
  pull the image or create volumes implicitly.
- **Never add an engine selector.** Podman is the only engine. If a flag would
  only exist to choose between docker and podman, it belongs in `0.8.x`, not
  here.
- **Proxy DNS is explicit.** The internal network's resolver cannot reach the
  internet, so `codew-proxy` passes a single `--dns` taken from
  `~/.config/codewhale/proxy/resolv.conf` (more than one pushes that resolver
  first and breaks lookups). Config files are seeded from `samples/proxy/`
  and never overwritten.
- **Keep the proxy contract.** `bin/codew-proxy` is a fork of v3's; it must keep
  the same container name, network name, and `~/.config/codewhale/proxy` paths,
  or it will fight an already-running v3 proxy instead of reusing it.
- **No secrets in the launcher's env.** The real keys live only in the proxy's
  `secrets.env` (`0600`). The launcher passes placeholders only for configured
  providers; do not "helpfully" forward a real key.
- **The workspace guard is load-bearing.** It must keep refusing `$HOME` and its
  ancestors — otherwise `~/.ssh` and `~/.config/codewhale/proxy/secrets.env`
  become writable from inside. It also fails closed on a workspace path with a
  `:`, on any workspace that is or sits inside a `local/` tree, and on a symlink
  named `local` (the mask only hides real directories).
- **Every workspace `local/` directory is host config, not project code.** A
  directory named `local` (case-insensitive) at any depth (root or nested)
  always holds sensitive host-side state: proxy secrets, allowlist,
  launcher-sourced env profiles. The launcher masks each one behind an empty
  read-only tmpfs with `notmpcopyup` (without it Podman copies the tree into the
  container) and prunes it from the `.git` and `.env*` scans, so nothing inside
  is mounted separately. Do not weaken this mask or expose `local/` paths to the
  container.
- **Keep `.git` discovery unbounded.** A depth limit silently un-protects deeper
  vendored repos.
- **Shell strictness**: scripts are `#!/usr/bin/env bash` with
  `set -euo pipefail`; `bin/profile.sh` is sourced and must stay a no-op when
  `CODEWHALE_VERSION` is already set. `common/docker/entrypoint-podman.sh` is
  POSIX `#!/bin/sh` with `set -eu` (no bashisms).
- **Verify without a daemon.** `test/launcher-test.sh` and
  `test/preflight-test.sh` use a stub `podman`; `test/addon-test.py` (run by
  launcher-test when `python3` exists) uses a stub mitmproxy module. Extend them
  when you change build, launcher, proxy, or gate behaviour; a change with no
  assertion is unverified.
- **Providers are proxy-injected.** `secrets.env` is the only place real keys
  live. `bin/codew-proxy` generates addon routes for DeepSeek, DashScope (OpenAI
  and Anthropic paths) and Gemini; `bin/codew-safe` forwards placeholders for
  configured providers plus non-secret base URLs/model pins; `bin/preflight.sh`
  checks the matching allowlist host. Extend all three together when adding a
  provider, and run `bin/build.sh` so a running proxy restarts with the new addon.
- **Upgrades follow `UPDATE.md`.** Version gates, `bin/build.sh`, smoke-test,
  rollback — the image is rebuilt locally, not pulled as a pre-hardened tag.
