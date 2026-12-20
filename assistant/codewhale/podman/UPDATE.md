# Upgrade Guide — CodeWhale Version Bumps (podman)

How to safely move this hardened podman workspace to a new CodeWhale version.
The version is **not** hardcoded anywhere — per-line pins live in
`~/.config/codewhale/podman/env-<line>`. There is no prebuilt hardened tag:
`bin/build.sh` builds `local/codewhale:v<VERSION>-hardened` with `podman build`
from the shared `common/docker` context, and hardening is applied at run time.
Preparation/build is a separate step from launch: the launchers only run.

## TL;DR

```sh
# 1. Verify the target version is safe (see "Decision gates" below)
# 2. Back up the project's state volume before the first run on the new version
# 3. Change the version in the per-line profile:
edit ~/.config/codewhale/podman/env-10     # CODEWHALE_VERSION="x.y.z"
# 4. Build the new version (local image + proxy/network), then smoke-test:
./bin/build.sh
./scripts/codewhale 10 -- --version
./scripts/codewhale 10 -- doctor
# 5. Roll back if anything regresses: restore the old pin, then re-run build.sh
#    (the old image is still in GHCR; it is rebuilt locally).
```

## Where the version lives

- **Per-line profiles**: each line's pin lives in
  `~/.config/codewhale/podman/env-<line>` (`env-10`, `env-9`, `env-8`), copied
  from the matching `samples/podman/env-<line>.sample`. The base
  `~/.config/codewhale/podman/env` holds non-secret config — the floor, default
  line name, limits, and optional provider URLs/model pins — not credentials or a
  version pin.
- **Loading**: `bin/profile.sh` sources the selected profile. `bin/build.sh`,
  `bin/codew-safe` and `scripts/codewhale` call it.
- **Selection**: `scripts/codewhale <line>` exports `CODEWHALE_ENV_PROFILE`; a plain
  `bin/codew-safe` uses the line named by the base env (default `env-10`).
- **Image**: `bin/build.sh` derives the upstream registry from the version and
  builds `local/codewhale:v${VERSION}-hardened` with `podman build` from the
  shared `common/docker` context. `bin/codew-safe` sets
  `CODEWHALE_CONTAINER_ENGINE=podman` at run time so the image dispatcher
  (`entrypoint.sh`) runs `entrypoint-podman.sh`. `bin/codew-safe` and
  `bin/preflight.sh` use the local image tag.
- **Shell override**: `CODEWHALE_VERSION=0.10.4 ./bin/build.sh` (then
  `CODEWHALE_VERSION=0.10.4 ./bin/codew-safe`) wins over the profile without
  editing any file.

### Upstream registry moves with the version

The v0.9 rebrand also moved the published image, and the two orgs do not
backfill each other's lines (verified 2026-12-11 against the GHCR manifest API):

| Version line | Registry | `:v0.10.4` | `:v0.9.0` | `:0.8.66` |
|---|---|---|---|---|
| 0.8.x / 0.9.x | `ghcr.io/hmbown/codewhale` | 404 | 200 | 200 |
| 0.10.x | `ghcr.io/codewhale-hq/codewhale` | 200 | 404 | — |

`bin/build.sh` derives the right one from the major/minor pair, so rolling back
and forward across the 0.9/0.10 boundary needs no file edit. An explicit
`CODEWHALE_REGISTRY` in a profile or the base env wins over derivation; leave it
unset for the public images.

## Trying a version without editing env

```sh
CODEWHALE_VERSION=0.9.13 ./bin/build.sh
CODEWHALE_VERSION=0.9.13 ./bin/codew-safe -- --version
```

The override is shell-only and never writes to the env file; the normal launcher
returns to the pinned version.

## Decision gates

Apply all three before committing to a target version.

### 1. Vulnerability gate (hard floor)

Only published GitHub Security Advisories are covered here. Re-run this before
every bump — **the floor moves**. The old `hmbown/codewhale` path now
301-redirects, so `-L` is required:

```sh
curl -sSL "https://api.github.com/repos/codewhale-hq/CodeWhale/security-advisories?per_page=30" \
  | jq -r '.[] | select(.withdrawn_at == null)
           | [.ghsa_id, .severity,
              ([.vulnerabilities[]? | select(.package.name == "codewhale" or .package.name == "codewhale-tui")
                | .vulnerable_version_range] | unique | join(", ")),
              ([.vulnerabilities[]? | .first_patched_version.identifier] | unique | join(","))]
           | @tsv'
```

Rules:

- The **floor** is the highest `first_patched_version` across non-withdrawn
  advisories, recorded in one place: `CODEWHALE_VULN_FLOOR` in
  `~/.config/codewhale/podman/env` (`bin/codew-safe` warns below it). **As of
  2026-12-11 the floor is `0.9.0`**: two high-severity advisories published
  2026-11-19 cover `<= 0.8.67` and are patched in 0.9.0
  (`GHSA-8hp3-xxrg-v9c8`, `GHSA-3mgh-93r5-r7jf`). The shipped `env-8` pin
  (`0.8.66`) is inside that range.
- Never run below the floor. If a new advisory raises the
  `first_patched_version`, raise `CODEWHALE_VULN_FLOOR` in every deployed base
  env.
- "Safe" here means "no **published** advisory". A fresh release carries
  unpublished risk too (see gate 3).

### 2. Age gate (released > 7 days ago)

A release must have been published **more than 7 days** before you adopt it.

```sh
curl -sSL "https://api.github.com/repos/codewhale-hq/CodeWhale/releases?per_page=40" \
  | jq -r '.[] | [.tag_name, .published_at, (if .prerelease then "prerelease" else "stable" end)] | @tsv'
```

Consider only **stable** releases, filter to `published_at` older than 7 days,
and pick the newest remaining.

### 3. Minor-version caution (0.8 → 0.10 crosses two minors)

A **minor** bump can carry breaking changes. Before adopting a new minor line:

- Read the release notes / `CHANGELOG.md` for the target:
  ```sh
  curl -sSL "https://api.github.com/repos/codewhale-hq/CodeWhale/releases/tags/vX.Y.Z" | jq -r .body
  curl -sSL "https://raw.githubusercontent.com/codewhale-hq/CodeWhale/vX.Y.Z/CHANGELOG.md" -o /tmp/ch.md
  ```
- Prefer the newest **patch** on a line you have already smoke-tested.

## 0.8.x → 0.10.x migration notes

Verified 2026-12-11 against `v0.10.4` (carried from the docker tree). Classified
by what actually needs work.

### Already compatible — no change required

- **Binaries.** The 0.10.4 image ships `/usr/local/bin/codewhale` and
  `/usr/local/bin/codew` only — there is no `codewhale-tui` in 0.10.x. The
  launcher does not probe binaries; it runs the image's default entrypoint
  (`codewhale`) and only overrides it for a leading `bash`/`sh`.
- **User / HOME / state paths.** The image creates user `codewhale` (UID/GID
  1000), `HOME=/home/codewhale`, and state dirs `/home/codewhale/.codewhale`
  plus `/home/codewhale/.deepseek`. The state volume mounts at the first path.
- **Provider selection is in-session.** `CODEWHALE_PROVIDER` is ignored with a
  warning and never forwarded; choose the provider with `/provider` or saved
  config. Real keys stay in `~/.config/codewhale/proxy/secrets.env`; the
  container receives placeholders for configured providers.
- **Legacy state.** `~/.deepseek/` remains a **read** fallback; the runtime
  writes to `~/.codewhale/`. No state migration is required.

### Worth updating (harmless either way)

- **`DEEPSEEK_SANDBOX_MODE`** is still honored, but 0.10.x prefers
  **`CODEWHALE_SANDBOX_MODE`** (checks the new name first). Renaming is optional
  cleanup, not a fix.
- **Bundled skills changed.** `feishu` and `v4-best-practices` are no longer
  bundled upstream. Local skills under `~/.codewhale/skills/` keep working.

### Do not rely on

- **`CODEWHALE_EXECPOLICY` is inert.** It has zero occurrences in the 0.8.66
  binaries and is absent from 0.10.4's `crates/config/src/env_overrides.rs`.
  `bin/codew-safe` still passes it (as a visible statement of intent), but it
  does **not** enforce an execution policy. The real controls are the container
  boundary, the unprivileged `--userns=keep-id`, the capability drop, the
  read-only rootfs, and the approval prompts.
- **`DEEPSEEK_YOLO`** is removed in 0.10. This workspace never sets it.

### State and rollback

- `state.db`, sessions, tasks and skills are opened and possibly rewritten by
  the new runtime on first run. Downgrade safety for that state is **not**
  documented upstream, so treat rollback as "restore the backup", not "install
  the old version and hope".
- `codewhale uninstall --purge-data` deletes `~/.codewhale` and
  `~/.deepseek/snapshots`. Never run it as part of an upgrade.

## Step-by-step upgrade

1. **Snapshot current state** — note the current pin so you can roll back, and
   back up the project's per-project state volume. Volumes are named
   `codewhale-home-<hash>` (one per workspace path):
   ```sh
   podman volume ls --filter name=codewhale-home-
   vol=codewhale-home-<hash>
   podman run --rm -v "$vol:/from:ro" -v "$PWD:/backup:Z" docker.io/library/alpine \
     tar czf "/backup/${vol}-$(date +%Y%m%d-%H%M%S).tgz" -C /from .
   ```
   This holds conversations, config, skills, tasks and `state.db`. Do this
   **before** the first run on the new version.
2. **Run the checks above** (advisories + releases) and apply the gates.
3. **Review release notes** for the chosen tag (breaking changes, hardening
   changes, config/sandbox defaults).
4. **Edit the per-line pin** in `~/.config/codewhale/podman/env-<line>`:
   ```sh
   export CODEWHALE_VERSION="x.y.z"
   ```
5. **Build the new version** (separate from launch):
   ```sh
   ./bin/build.sh
   ./bin/build.sh --pull     # pass --pull to podman build for a fresh base
   ```
   Builds `local/codewhale:v<VERSION>-hardened` from the shared `common/docker`
   context (bundling both entrypoints; the launcher selects
   `entrypoint-podman.sh` at run time), starts/restarts the proxy (regenerating
   `addon.py`, ensuring the isolated network) and creates shared volumes. A
   running proxy is restarted so it loads the new addon.
6. **Smoke-test** (the image is built locally by `build.sh`):
   ```sh
   ./bin/preflight.sh --full                 # live contract
   ./scripts/codewhale 10 -- --version           # confirm the new version boots
   ./scripts/codewhale 10 -- doctor              # route, credentials, state repairs
   ./scripts/codewhale 10 -- bash                # inspect the hardened container
   ```
7. **Validate migrated config** — `codewhale doctor` reports where the active
   route comes from (`config.toml`, a profile, `settings.toml`, env, or the
   built-in default). `codewhale config schema` emits the settings schema if you
   want to diff keys by hand.
8. **Verify hardening still applies** (inside `codewhale 10 -- bash`):
   - `cat /proc/net/route` shows no default route — egress must go through the
     proxy (`HTTP_PROXY`/`HTTPS_PROXY` point at `egress-proxy:8080`)
   - `id` is not root (the agent runs as your uid via `--userns=keep-id`)
   - `cat /proc/self/status | grep CapEff` shows zero effective capabilities
     (`--cap-drop=ALL`)
   - the root filesystem is read-only outside `/workspace`, the state volume,
     `/tmp`, `~/.cache`, and `~/.local`
   - `preflight.sh --full` reports no default route and a healthy internal
     network
9. **Switch providers in-session** with `/provider`; confirm the matching host is
   in `~/.config/codewhale/proxy/allowlist.txt` and its key is populated in
   `secrets.env`.
10. **Commit** any repo changes if `samples/podman`, docs, or scripts changed;
    config edits live under `local/podman` and `local/proxy`, which should stay
    untracked.

## Rollback

```sh
# Put the previous version back in the per-line profile, then re-prepare:
edit ~/.config/codewhale/podman/env-10      # CODEWHALE_VERSION="<previous>"
./bin/build.sh
```

No other change is needed — `bin/build.sh` derives the registry for the older
line and rebuilds the local image; the base is still in GHCR.

If the new runtime already rewrote `state.db` or session files, restoring the
tarball from step 1 is the reliable path back:

```sh
podman run --rm -v "codewhale-home-<hash>:/to" -v "$PWD:/backup:Z" docker.io/library/alpine \
  sh -c 'cd /to && tar xzf /backup/codewhale-home-<hash>-YYYYmmdd-HHMMSS.tgz'
```

## Gotchas

- **Shared build context.** `common/docker` is the single build context for
  docker and podman; `docker/docker` and `podman/docker` are symlinks to it.
  The image bundles both entrypoints and a dispatcher (`entrypoint.sh`) keyed on
  `CODEWHALE_CONTAINER_ENGINE` (default `docker`). `bin/codew-safe` sets
  `CODEWHALE_CONTAINER_ENGINE=podman` so `entrypoint-podman.sh` (routing only,
  no iptables/UID remap) runs; do not build podman with the Docker entrypoint.
- **Run requires build.** `bin/codew-safe` does not build images or start the
  proxy; if the runtime is not prepared it refuses and tells you to run
  `bin/build.sh`. `scripts/codewhale` runs `codew-proxy ensure` first, so the
  proxy is started/refreshed automatically on launch (the image and shared
  volumes are still build-time only). Run `build.sh` from the checkout (it needs
  `common/docker`), or set `CODEWHALE_BUILD_CONTEXT=/path/to/common/docker`.
- **Per-project volumes.** Each workspace path gets its own
  `codewhale-home-<hash>`; back up the right one (or all of them).
- **Shared proxy config.** `~/.config/codewhale/proxy` is shared with
  other podman setups; `codew-proxy start` overwrites `addon.py`, and `bin/build.sh`
  restarts a running proxy to load the new routes. The container/network names
  must stay the same or the trees will fight.
- **Real keys live only in the proxy's `secrets.env` (`0600`).** The agent gets
  placeholders; never forward real keys into the launcher's argv.
- **The floor can move.** `0.9.0` is the floor *as of 2026-12-11*; re-check
  advisories before every upgrade.
- **Published-only coverage.** No advisory list proves a version has no flaws;
  treat brand-new releases as higher-risk regardless.
- **Two registries.** `hmbown` serves ≤ 0.9.x, `codewhale-hq` serves ≥ 0.10.x.
- **Redirects.** The repo moved to `codewhale-hq/CodeWhale`; every `curl`
  against the old path needs `-L` or it returns a 301 stub.

## Status snapshot (carried from 2026-12-11; 0.10.5 pin applied 2026-12-20)

- **Pins** live in the `env-<line>` profiles. As shipped: 10 → `0.10.5`,
  9 → `0.9.13`, 8 → `0.8.66`. The live values are whatever your deployed
  profiles hold — nothing else in the repo records them.
- **Vulnerability floor**: `v0.9.0` (two high advisories cover `<= 0.8.67`).
  Re-checked 2026-12-20: 15 non-withdrawn advisories, highest ranges
  `<= 0.8.67` / `>= 0.8.41, < 0.8.64`; 0.10.5 is unaffected, so the floor
  stays `0.9.0`.
- **Latest stable release**: `v0.10.5` (published 2026-12-09) — ~11 days old
  on 2026-12-20, clears the 7-day age gate
- **Latest release clearing both gates**: `v0.10.5`

These are point-in-time facts — re-run the checks before acting on them.
