# CodeWhale on rootless Podman

A hardened, per-project CodeWhale workspace for rootless Podman. Forked from
the earlier prototype — same security architecture — with the
launcher behaviour this workspace family already relies on (pinned version
lines, a strict workspace guard, a readiness gate).

The important structural difference from [`0.8.x`](../0.8.x): the image is
**built locally with `podman build` from the shared `common/docker` context**,
not from a Docker-only entrypoint. `common/docker` holds the same Dockerfile,
tools and entrypoints for both trees; `docker/docker` and `podman/docker` are
symlinks to it. The image bundles `entrypoint-docker.sh` (hardening) and
`entrypoint-podman.sh` (routing only), plus a dispatcher `entrypoint.sh` that
selects one from `CODEWHALE_CONTAINER_ENGINE` (default `docker`). The podman
launcher sets `CODEWHALE_CONTAINER_ENGINE=podman`, so hardening is still applied
at run time instead. There is no Docker usage and no `CODEWHALE_BUILD_NETWORK`
knob here.

Preparation and launch are separate: `bin/build.sh` builds the local image
(`local/codewhale:v<VERSION>-hardened`) and prepares the runtime (starts/restarts
the proxy, creates the isolated network and shared volumes); `bin/codew-safe`
only launches and refuses with a `bin/build.sh` hint if the image or shared
volume is missing. `scripts/codewhale` first runs `codew-proxy ensure`, which is
idempotent: it starts a stopped proxy and restarts a running one only when the
generated addon changed, so the proxy is always up to date when you launch.

## Why a separate tree

`0.8.x` hardens the image (an entrypoint applies iptables, remaps the agent uid,
drops `NET_ADMIN`). v3 hardens the *run* (unprivileged uid, no capabilities,
immutable rootfs, egress proxy). The podman tree builds the same shared image
context with the podman-safe entrypoint but keeps the run-time hardening model
proven on this host, so it lives in its own tree rather than bolted onto the
docker launcher.

## Layout

| Path | Purpose |
| :--- | :--- |
| `bin/build.sh` | Build step: builds the local image from `podman/docker` (→ `common/docker`), starts/restarts proxy + network, creates shared volumes |
| `bin/codew-safe` | Launcher: guard, mounts, limits, `podman run` (requires `bin/build.sh` first) |
| `scripts/codewhale` | Version-line wrapper (`8` / `9` / `10` / exact) |
| `bin/codew-proxy` | Egress proxy manager (fork of v3: `start`/`stop`/`restart`/`ensure`/`status`/`logs`) |
| `bin/preflight.sh` | Readiness gate; `--full` boots the pinned local image and checks the network |
| `bin/profile.sh` | Sourced: resolves `env-<line>` → `CODEWHALE_VERSION` |
| `samples/podman/env.sample` | Base env: floor, default line, limits, provider URLs/model. **No API keys** |
| `samples/podman/env-<line>.sample` | Per-line pin; the only place a version is recorded |
| `samples/proxy/allowlist.txt.sample` | Egress allowlist template (provider hosts included) |
| `samples/proxy/resolv.conf.sample` | Proxy upstream DNS template |
| `samples/proxy/secrets.env.sample` | Proxy credential template (real file lives under `local/proxy`, linked as `~/.config/codewhale/proxy`) |
| `samples/quadlet/` | Optional systemd units for the proxy and the isolated network (copy verbatim; not loaded from `samples/`) |
| `UPDATE.md` | Upgrade playbook — version gates, build/smoke-test, rollback |
| `test/` | Stub-podman suites and addon behavior test; no daemon required |

## Install

```sh
mkdir -p ~/.local/bin ~/.config/codewhale
REPO_ROOT="$(cd .. && pwd -P)"   # run from the podman/ tree
mkdir -p "$REPO_ROOT/local/podman" "$REPO_ROOT/local/proxy"
cp bin/codew-safe bin/profile.sh bin/codew-proxy bin/preflight.sh bin/build.sh scripts/codewhale ~/.local/bin/
cp samples/podman/env.sample    "$REPO_ROOT/local/podman/env"
cp samples/podman/env-10.sample "$REPO_ROOT/local/podman/env-10"
cp samples/podman/env-8.sample  "$REPO_ROOT/local/podman/env-8"
cp samples/proxy/allowlist.txt.sample "$REPO_ROOT/local/proxy/allowlist.txt"
cp samples/proxy/resolv.conf.sample "$REPO_ROOT/local/proxy/resolv.conf"
cp samples/proxy/secrets.env.sample "$REPO_ROOT/local/proxy/secrets.env"
chmod 600 "$REPO_ROOT/local/proxy/secrets.env"
ln -s "$REPO_ROOT/local/podman" ~/.config/codewhale/podman
ln -s "$REPO_ROOT/local/proxy" ~/.config/codewhale/proxy
chmod +x ~/.local/bin/codew-safe ~/.local/bin/codewhale ~/.local/bin/codew-proxy ~/.local/bin/preflight.sh ~/.local/bin/build.sh
```

`~/.config/codewhale/podman` and `~/.config/codewhale/proxy` are symlinks into
this checkout's `local/` directory; edit the files under `local/` (or through
the symlinks) and they stay in sync.

`codew-proxy start` also seeds any missing `allowlist.txt` / `resolv.conf` in
`~/.config/codewhale/proxy` from the `*.sample` files (it looks in `samples/`
next to `bin/`, or in `$CODEWHALE_SAMPLES_DIR`) and never overwrites existing ones.
`resolv.conf` sets the proxy's upstream DNS (first `nameserver` only); run
`codew-proxy restart` after editing it. The optional quadlet unit hard-codes the
same resolver (`DNS=` in `samples/quadlet/codewhale-proxy.container`); keep the
two in sync.

### Private allowlist overlays (`allowlist.d`)

The proxy merges `allowlist.txt` with every `*.txt` file in
`~/.config/codewhale/proxy/allowlist.d/` (sorted by name; dotfiles are skipped).
Both are re-read on every request, so no restart is needed after editing either.
Put host-specific or private entries (domains you do not want in the public
`samples/proxy/allowlist.txt.sample`) in `allowlist.d/`, then keep that
directory in a private repo or secret-sync store. `preflight.sh` checks the
same merged list, so a provider host that lives only in an overlay still
passes the readiness gate. Non-LLM overlay hosts follow the same read-only
policy as the main allowlist (GET/HEAD/OPTIONS, `Authorization` stripped; other
methods return 405).

The quadlet units in `samples/quadlet/` are only needed if you want systemd to
own the proxy instead of `codew-proxy`. To use them, copy the files verbatim
(keep their unit suffixes — systemd ignores anything else) into
`~/.config/containers/systemd/` and run `systemctl --user daemon-reload`. They are
an alternative to `bin/codew-proxy` / `bin/build.sh`, not an addition: don't run
both, because `codew-proxy restart`/`stop` would fight the unit's `Restart=always`.

> If v3 is already running, **skip the network/proxy steps**: this tree reuses
> the same container names, network name and `~/.config/codewhale/proxy`, so an
> existing proxy keeps serving both.

Fill in `~/.config/codewhale/proxy/secrets.env` with at least one provider key
(`DEEPSEEK_API_KEY`, `DASHSCOPE_API_KEY`, or `GEMINI_API_KEY`/`GOOGLE_API_KEY`),
then:

```sh
./bin/build.sh             # build local image + prepare proxy/network/volumes (or install samples/quadlet/)
preflight.sh               # expect "preflight: ready" (live contract untested)
preflight.sh --full        # actually runs the live contract
```

`bin/build.sh` runs `podman build` against the shared `common/docker` context
(via the `podman/docker` symlink), tagging `local/codewhale:v<VERSION>-hardened`.
It also starts/restarts `codew-proxy` (which ensures the network and regenerates
`addon.py`) and creates the shared `codewhale-tools` volume. Pass a workspace
path to pre-create that project's state volume too:
`./bin/build.sh /path/to/project`. Re-run it after a version change or
proxy/script update; `./bin/build.sh --pull` passes `--pull` to `podman build`.
Run it from the checkout (it needs `common/docker`), or set
`CODEWHALE_BUILD_CONTEXT=/path/to/common/docker`.

## Use

```sh
./bin/build.sh                             # from the podman checkout (needs common/docker)
cd ~/projects/service-a && codewhale 10
cd ~/projects/service-b && codewhale 8     # concurrent, separate volumes
codewhale 10 -- bash                       # shell in the same container
codewhale 10 /path/to/project -- bash      # shell in another project
codewhale 0.10.4                           # exact version
CODEWHALE_VERSION=0.10.4 codew-safe        # pin without a profile
```

Each project path gets its own state volume (`codewhale-home-<hash>`), so
concurrent sessions cannot share a SQLite database or bleed prompts.

## Kept from v3

Internal network (`codewhale-isolated-net`, no gateway); mitmproxy sidecar that
injects the real credential only for configured provider API routes and strips
`Authorization` elsewhere; `--userns=keep-id`; `--cap-drop=ALL`; `--security-opt=no-new-privileges`;
`--read-only` rootfs with tmpfs `/tmp` and `~/.cache`; `:Z` labels; read-only
`.git`; `.env*` masking; per-project volume.

## Added from 0.8.x

| Behaviour | Detail |
| :--- | :--- |
| Version pinning | `env-<line>` profiles; image is `local/codewhale:v<version>-hardened`, not `:latest`. Upstream base registry derived from the version (hmbown for 0.8/0.9, codewhale-hq for 0.10+) |
| Workspace guard | Refuses `/`, `/etc`, `/usr`, `/var`, `/boot`, `/root`, `$HOME`, **and any ancestor of `$HOME`**, paths with `:`, and any workspace that is or sits inside a `local/` tree — v3 only refused an exact match |
| Git discovery | Unbounded depth and worktree `.git` *files*, not `-maxdepth 4 -type d` |
| Host config hidden | Every workspace directory named `local` (case-insensitive; proxy secrets, allowlist, launcher env profiles) is masked behind an empty read-only tmpfs (`notmpcopyup`, so the host tree is never copied in); no `.git` or `.env*` mount is emitted beneath any of them. A symlink named `local` fails closed |
| `.env*` hidden | Active `.env*` files are masked with `/dev/null` (templates stay readable), discovered at unbounded depth and case-insensitively, like `local/` |
| Limits | Tunable (`CODEWHALE_MEMORY`, `CODEWHALE_PIDS`, `CODEWHALE_TMPFS_SIZE`) |
| Workspace path | Optional path before `--` (or a leading existing directory): `codewhale 10 /path -- bash` |
| Providers | `/provider` switching (deepseek, openai, anthropic, google) via proxy-injected keys; placeholders only in the agent |
| Preflight | Readiness gate with an optional live contract check |
| Build/run split | `bin/build.sh` builds the local image from `common/docker` and prepares proxy/network/volumes; launchers only run (the wrapper may `codew-proxy ensure` the shared proxy) |
| Floor warning | Warns below `CODEWHALE_VULN_FLOOR` |

## Deliberately dropped

- The Docker entrypoint's iptables/uid-remap/`NET_ADMIN` steps — replaced by
  run-time isolation, which needs no root and no capabilities. Podman builds the
  shared `common/docker` context with `entrypoint-podman.sh` selected at run
  time via `CODEWHALE_CONTAINER_ENGINE=podman` (routing only).
- `CODEWHALE_ENGINE`, `--docker`/`--podman`, `CODEWHALE_BUILD_NETWORK`,
  `CODEWHALE_PODMAN_NETWORK`, `CODEWHALE_SELINUX`. This tree is podman-only, so
  every engine-abstraction knob from the docker tree disappears rather than
  being maintained in two places.
- `sessions/` tool consolidation and the tmux rename — both existed to feed a
  rebuild on session exit, which this tree does not do.

## Limits

The proxy injects **DeepSeek, DashScope (Qwen) and Google Gemini** credentials,
and the launcher forwards placeholders for whichever providers are configured in
`~/.config/codewhale/proxy/secrets.env`:

- `DEEPSEEK_API_KEY` — `api.deepseek.com`, Bearer auth.
- `DASHSCOPE_API_KEY` — `dashscope-intl.aliyuncs.com` (or `dashscope.aliyuncs.com`),
  OpenAI-compatible `/compatible-mode/` Bearer and Anthropic-compatible
  `/apps/anthropic` `x-api-key`. Set `DASHSCOPE_OPENAI_URL` /
  `DASHSCOPE_ANTHROPIC_URL` in the podman base env to forward both base URLs.
- `GEMINI_API_KEY` (or `GOOGLE_API_KEY`) — `generativelanguage.googleapis.com`,
  `x-goog-api-key` / `?key=` (and Bearer on the OpenAI-compatible route).
  `GOOGLE_MODEL` is forwarded when set.

The provider host must also be in `~/.config/codewhale/proxy/allowlist.txt`
(or an `allowlist.d/*.txt` overlay);
otherwise the proxy returns 403. The `addon.py` that implements injection is
regenerated by `codew-proxy start`; `bin/build.sh` restarts a running proxy so
it picks up the new routes. A real LLM call through each route is still
untested on this host — run `preflight.sh --full` and a `/provider` switch after
deployment.

### Azure DevOps PAT

Set `AZURE_DEVOPS_PAT` in `~/.config/codewhale/proxy/secrets.env` to let the
proxy inject it as HTTP Basic auth (empty username) on `dev.azure.com`,
`*.dev.azure.com` and `*.visualstudio.com`. With the PAT configured, all HTTP
methods are allowed on those hosts so work items, PRs, pipelines and git push
work; the PAT's own scopes remain the limit on what it can do. Without the PAT,
those hosts stay in the read-only policy (GET/HEAD/OPTIONS, Authorization
stripped, writes 405). The launcher forwards placeholder values for
`AZURE_DEVOPS_PAT` and `AZURE_DEVOPS_EXT_PAT` so `az devops` / `git` in the
container see a dummy credential. The three hosts must also be in
`allowlist.txt` (`samples/proxy/allowlist.txt.sample` already includes them).

### Telemetry

CodeWhale's first-party usage reporting POSTs to
`https://telemetry.codewhale.net/v1/telemetry` when `telemetry = true` (the
default). Add `telemetry.codewhale.net` to
`~/.config/codewhale/proxy/allowlist.txt` (`samples/proxy/allowlist.txt.sample`
already includes it) **and** keep the generated addon current: the addon pins
POST to `/v1/telemetry` on that host with no credential injected and
`Authorization` stripped; every other path there stays read-only. Without the
addon change the request is 405; without the allowlist entry it is 403. To stop
the traffic entirely instead, run `codewhale config set telemetry false`.

## Tests

```sh
./test/launcher-test.sh    # build/run split, launcher, guards, mounts, provider env, addon
./test/preflight-test.sh   # network/secret/allowlist/provider policy
```

Both use a stub `podman`; no daemon is needed. `test/launcher-test.sh` also runs
`test/addon-test.py` with a stub mitmproxy module to exercise the generated
addon (injection, allowlist, read-only policy) when `python3` is available.

## Not verified

The live contract ran on this host: `preflight.sh --full` passes (container
starts on the isolated network, no default route). Still untested: proxy
interception of a real LLM call (including the DashScope and Gemini routes),
and `git` (absent from the image). Run `bin/build.sh` then `preflight.sh --full`
after any change to the build step or launcher.
