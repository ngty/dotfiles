# CodeWhale on rootless Podman

A hardened, per-project CodeWhale workspace for rootless Podman. Forked from
[`codew-safe-v3`](../codew-safe-v3) — same security architecture — with the
launcher behaviour this workspace family already relies on (pinned version
lines, a strict workspace guard, a readiness gate).

The important structural difference from [`0.8.x`](../0.8.x): **there is no
image build**. The container is pulled, never built. That removes the whole
class of build-time failures — no `podman build` network namespace, no
`/dev/net/tun`, no `NET_ADMIN`, no `CODEWHALE_BUILD_NETWORK` knob. Hardening is
applied at run time instead.

## Why a separate tree

`0.8.x` hardens the image (an entrypoint applies iptables, remaps the agent uid,
drops `NET_ADMIN`) and therefore must build. v3 hardens the *run* (unprivileged
uid, no capabilities, immutable rootfs, egress proxy) and therefore only pulls.
The second model is simpler and already proven on this host, so it gets its own
tree rather than being bolted onto the docker launcher.

## Layout

| Path | Purpose |
| :--- | :--- |
| `bin/codew-safe` | Launcher: guard, proxy, mounts, limits, `podman run` |
| `bin/codewhale` | Version-line wrapper (`8` / `9` / `10` / exact) |
| `bin/codew-proxy` | Egress proxy manager (fork of v3: `start`/`stop`/`restart`/`status`/`logs`) |
| `bin/preflight.sh` | Readiness gate; `--full` boots the pinned image and checks the network |
| `bin/profile.sh` | Sourced: resolves `env-<line>` → `CODEWHALE_VERSION` |
| `samples/podman/env.sample` | Base env: floor, default line, limits. **No API keys** |
| `samples/podman/env-<line>.sample` | Per-line pin; the only place a version is recorded |
| `samples/proxy/allowlist.txt.sample` | Egress allowlist template |
| `samples/proxy/resolv.conf.sample` | Proxy upstream DNS template |
| `samples/proxy/secrets.env.sample` | Proxy credential template (real file lives in `~/.config/codewhale-proxy`) |
| `quadlet/` | Optional systemd units for the proxy and the isolated network |
| `test/` | Stub-podman suites; no daemon required |

## Install

```sh
mkdir -p ~/.local/bin ~/.config/codewhale-podman ~/.config/codewhale-proxy
cp bin/codew-safe bin/codewhale bin/codew-proxy bin/preflight.sh ~/.local/bin/
cp samples/podman/env.sample    ~/.config/codewhale-podman/env
cp samples/podman/env-10.sample ~/.config/codewhale-podman/env-10
cp samples/podman/env-8.sample  ~/.config/codewhale-podman/env-8
cp samples/proxy/allowlist.txt.sample ~/.config/codewhale-proxy/allowlist.txt
cp samples/proxy/resolv.conf.sample ~/.config/codewhale-proxy/resolv.conf
cp samples/proxy/secrets.env.sample ~/.config/codewhale-proxy/secrets.env
chmod 600 ~/.config/codewhale-proxy/secrets.env
chmod +x ~/.local/bin/codew-safe ~/.local/bin/codewhale ~/.local/bin/codew-proxy ~/.local/bin/preflight.sh
```

`codew-proxy start` also seeds any missing `allowlist.txt` / `resolv.conf` in
`~/.config/codewhale-proxy` from the `*.sample` files (it looks in `samples/`
next to `bin/`, or in `$CODEWHALE_SAMPLES_DIR`) and never overwrites existing ones.
`resolv.conf` sets the proxy's upstream DNS (first `nameserver` only); run
`codew-proxy restart` after editing it. The quadlet unit hard-codes the same
resolver (`DNS=` in `quadlet/codewhale-proxy.container`); keep the two in sync.

> If v3 is already running, **skip the network/proxy steps**: this tree reuses
> the same container names, network name and `~/.config/codewhale-proxy`, so an
> existing proxy keeps serving both.

Fill in `~/.config/codewhale-proxy/secrets.env`, then:

```sh
codew-proxy start          # or use the quadlets in quadlet/
preflight.sh               # expect "preflight: ready" (live contract untested)
preflight.sh --full        # actually runs the live contract
```

## Use

```sh
cd ~/projects/service-a && codewhale 10
cd ~/projects/service-b && codewhale 8     # concurrent, separate volumes
codewhale 10 -- bash                       # shell in the same container
codewhale 0.10.4                           # exact version
CODEWHALE_VERSION=0.10.4 codew-safe        # pin without a profile
```

Each project path gets its own state volume (`codewhale-home-<hash>`), so
concurrent sessions cannot share a SQLite database or bleed prompts.

## Kept from v3

Internal network (`codewhale-isolated-net`, no gateway); mitmproxy sidecar that
injects the real key only for `api.deepseek.com` and strips `Authorization`
elsewhere; `--userns=keep-id`; `--cap-drop=ALL`; `--security-opt=no-new-privileges`;
`--read-only` rootfs with tmpfs `/tmp` and `~/.cache`; `:Z` labels; read-only
`.git`; `.env*` masking; per-project volume.

## Added from 0.8.x

| Behaviour | Detail |
| :--- | :--- |
| Version pinning | `env-<line>` profiles; image is `registry:v<version>`, not `:latest`. Registry derived from the version (hmbown for 0.8/0.9, codewhale-hq for 0.10+) |
| Workspace guard | Refuses `/`, `/etc`, `/usr`, `/var`, `/boot`, `/root`, `$HOME`, **and any ancestor of `$HOME`** — v3 only refused an exact match |
| Git discovery | Unbounded depth and worktree `.git` *files*, not `-maxdepth 4 -type d` |
| Limits | Tunable (`CODEWHALE_MEMORY`, `CODEWHALE_PIDS`, `CODEWHALE_TMPFS_SIZE`) |
| Preflight | Readiness gate with an optional live contract check |
| Floor warning | Warns below `CODEWHALE_VULN_FLOOR` |

## Deliberately dropped

- The image build, entrypoint iptables/uid-remap/`NET_ADMIN` drop — replaced by
  run-time isolation, which needs no root and no capabilities.
- `CODEWHALE_ENGINE`, `--docker`/`--podman`, `CODEWHALE_BUILD_NETWORK`,
  `CODEWHALE_PODMAN_NETWORK`, `CODEWHALE_SELINUX`. This tree is podman-only, so
  every engine-abstraction knob from the docker tree disappears rather than
  being maintained in two places.
- `sessions/` tool consolidation and the tmux rename — both existed to feed a
  rebuild, which this tree never does.

## Limits

The proxy injects **DeepSeek only**. `addon.py` (generated by `codew-proxy`) has
one `DEEPSEEK_HOST` branch; supporting DashScope or Gemini means extending that
map and adding the host to `allowlist.txt`. Until then, `/provider` switching is
not available here.

## Tests

```sh
./test/launcher-test.sh    # 21 assertions: pinning, guard, mounts, masking, no build, proxy networks/DNS/seeding
./test/preflight-test.sh   # 8 assertions: network/secret/allowlist policy
```

Both use a stub `podman`; no daemon is needed.

## Not verified

No live podman daemon was available while building this tree. Untested here:
real `podman run` with `--userns=keep-id` plus `:Z` on this host's SELinux
policy, actual proxy interception, and `--full`'s no-default-route check against
a real network. Plain `preflight.sh` reports the live contract as NOT RUN (untested, not a
failure). Run `preflight.sh` then `preflight.sh --full` on the target
host before trusting a session.
