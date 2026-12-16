# AGENTS.md — Podman Workspace (operational rules)

This tree runs CodeWhale on **rootless podman**. It is forked from
`codew-safe-v3` and keeps that security model: an internal network, an egress
proxy that injects the real API key, an unprivileged uid, no capabilities, and
an immutable root filesystem.

Docker is not used here at all. There is no image build, so nothing in this tree
needs `podman build`, `NET_ADMIN`, or `/dev/net/tun`.

---

## 1. Filesystem

- **`/workspace`** is the only writable tree, bind-mounted from the host with
  `:Z`. Edits persist on the host immediately.
- **The root filesystem is read-only.** `/tmp` and `/home/codewhale/.cache` are
  `tmpfs`. Do not try to install system packages or write outside `/workspace`,
  `/home/codewhale/.codewhale`, `~/.cache`, and `/tmp`.
- **`/tmp` is `noexec`.** Compile and run inside `/workspace`, not `/tmp`.
- **`.git` is read-only** at every depth, including worktree `.git` files.
  `status`/`log`/`diff`/`show` work; `commit`/`add`/`checkout`/`reset`/`pull`/
  `push` fail with `Read-only file system`. Leave changes in the working tree
  and tell the user to commit from the host.
- **`.env*` is masked** with `/dev/null`. `.env.example`, `.env.sample` and
  `.env.template` stay readable. Never try to read or write a real `.env`; tell
  the user to edit it on the host.

## 2. Network

- Attached to `codewhale-isolated-net`, which has **no gateway**. Direct egress
  does not exist; the only route out is `http://egress-proxy:8080`.
- Only domains in `~/.config/codewhale-proxy/allowlist.txt` are reachable;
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

- **Never add a build step.** The pull-only design is the reason this tree
  exists. A Dockerfile, `podman build`, or a build-network knob would reintroduce
  the `tun`/rootless-build failure this tree avoids.
- **Never add an engine selector.** Podman is the only engine. If a flag would
  only exist to choose between docker and podman, it belongs in `0.8.x`, not
  here.
- **Proxy DNS is explicit.** The internal network's resolver cannot reach the
  internet, so `codew-proxy` passes a single `--dns` taken from
  `~/.config/codewhale-proxy/resolv.conf` (more than one pushes that resolver
  first and breaks lookups). Config files are seeded from `samples/proxy/`
  and never overwritten.
- **Keep the proxy contract.** `bin/codew-proxy` is a fork of v3's; it must keep
  the same container name, network name, and `~/.config/codewhale-proxy` paths,
  or it will fight an already-running v3 proxy instead of reusing it.
- **No secrets in the launcher's env.** The real key lives only in the proxy's
  `secrets.env` (`0600`). The launcher passes the literal dummy value; do not
  "helpfully" forward a real key.
- **The workspace guard is load-bearing.** It must keep refusing `$HOME` and its
  ancestors — otherwise `~/.ssh` and `~/.config/codewhale-proxy/secrets.env`
  become writable from inside.
- **Keep `.git` discovery unbounded.** A depth limit silently un-protects deeper
  vendored repos.
- **Shell strictness**: scripts are `#!/usr/bin/env bash` with
  `set -euo pipefail`; `bin/profile.sh` is sourced and must stay a no-op when
  `CODEWHALE_VERSION` is already set.
- **Verify without a daemon.** `test/launcher-test.sh` and
  `test/preflight-test.sh` use a stub `podman`. Extend them when you change
  launcher or gate behaviour; a change with no assertion is unverified.
- **Documented gap.** The proxy only injects DeepSeek. Do not claim provider
  switching works until `addon.py` maps the other hosts and the allowlist lists
  them.
