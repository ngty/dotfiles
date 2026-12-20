# Upgrade Guide — CodeWhale Version Bumps

How to safely move this hardened workspace to a new CodeWhale version. The
version is **not** hardcoded anywhere — it lives in one place and is read by
the build/run scripts.

## TL;DR

```sh
# 1. Verify the target version is safe (see "Decision gates" below)
# 2. Back up agent state before the first run on the new version
# 3. Change the version in one place:
edit ~/.config/codewhale/docker/env        # CODEWHALE_VERSION="x.y.z"
# 4. Rebuild and smoke-test:
./bin/build.sh
./bin/run.sh -- codewhale --version
./bin/run.sh -- codewhale doctor
# 5. Roll back if anything regresses:
#    set CODEWHALE_VERSION back, re-run ./bin/build.sh
```

## Where the version lives

- **Per-line profiles**: each line's pin lives in
  `~/.config/codewhale/docker/env-<line>` (`env-10`, `env-9`, `env-8`), copied from the
  matching `samples/docker/env-<line>.sample`. The base `~/.config/codewhale/docker/env` holds
  credentials, the floor and the default line name — it is data only, and it is
  not where the version lives.
- **Loading**: `bin/profile.sh` sources the selected profile. `bin/run.sh`,
  `bin/build.sh` and `scripts/codewhale` all call it, so the loading logic lives
  in one place instead of inside the env file.
- **Selection**: `scripts/codewhale <line>` exports `CODEWHALE_ENV_PROFILE`, so
  one base `env` serves every line. Plain `bin/run.sh` uses the profile that
  `env` names as default (`env-10`).
- `bin/build.sh` sources the env, derives the **upstream registry** from the
  version (see below), passes `--build-arg CODEWHALE_VERSION` and
  `--build-arg CODEWHALE_REGISTRY` to the Docker build, and tags
  `local/codewhale:v${CODEWHALE_VERSION}-hardened`.
- `bin/run.sh` sources the env and launches `local/codewhale:v${CODEWHALE_VERSION}-hardened`.
- `docker/Dockerfile` takes both `ARG`s (required, no defaults) and builds
  `FROM ${CODEWHALE_REGISTRY}:v${CODEWHALE_VERSION}`.

Do **not** edit the version or the registry in `Dockerfile`, `build.sh`, or
`run.sh` — the profile is the only knob. A `CODEWHALE_VERSION` written directly
in the base `env` is overridden by whichever profile that file sources, so move
an inline pin into `env-<line>` when you migrate.

### Upstream registry moves with the version

The v0.9 rebrand also moved the published image, and the two orgs do not
backfill each other's lines (verified 2026-12-11 against the GHCR manifest API):

| Version line | Registry | `:v0.10.4` | `:v0.9.0` | `:0.8.66` |
|---|---|---|---|---|
| 0.8.x / 0.9.x | `ghcr.io/hmbown/codewhale` | 404 | 200 | 200 |
| 0.10.x | `ghcr.io/codewhale-hq/codewhale` | 200 | 404 | — |

`bin/build.sh` derives the right one from the major/minor pair, so rolling
back and forward across the 0.9/0.10 boundary needs no file edit.

If you pull from an internal mirror, pin the registry explicitly — an explicit
value wins over derivation:

```sh
export CODEWHALE_REGISTRY="ghcr.io/your-mirror/codewhale"
```

Leave it unset for the public images. Precedence is shell override >
`CODEWHALE_REGISTRY` in the env file > derived. The local image tag does not
encode the registry, so two mirrors serving the same version share
`local/codewhale:v<version>-hardened` — rebuild with `-f` when you switch
mirrors so the pull is not served from the old layer cache.

## Trying a version without editing env

Export `CODEWHALE_VERSION` in the shell to override the pinned value without
touching `~/.config/codewhale/docker/env` (the scripts honor the shell override):

```sh
export CODEWHALE_VERSION=0.9.13   # or: CODEWHALE_VERSION=0.9.13 ./bin/build.sh
./bin/build.sh && ./bin/run.sh
```

The override is shell-only and never writes to the env file; run the normal
build/run (no override) to return to the pinned version.

## Decision gates

Apply all three before committing to a target version.

### 1. Vulnerability gate (hard floor)

Only published GitHub Security Advisories are covered here. Re-run this before
every bump — **the floor moves**. The old `hmbown/codewhale` path now
301-redirects, so `-L` is required or you get a redirect stub instead of JSON:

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
  advisories, and it is recorded in exactly one place: `CODEWHALE_VULN_FLOOR`
  in `~/.config/codewhale/docker/env` (`scripts/codewhale` reads it to warn). **As of
  2026-12-11 the floor is `0.9.0`**: two high-severity
  advisories published 2026-11-19 cover `<= 0.8.67` and are patched in 0.9.0
  (`GHSA-8hp3-xxrg-v9c8` — automation `auto_approve` defaults to true, bypassing
  the task-path hardening; `GHSA-3mgh-93r5-r7jf` — the `exec_shell`
  parallel-readonly classifier auto-approves `fd`/`rg`/`git grep` exec flags,
  enabling silent RCE). **The pinned 0.8.66 is inside that range, so staying
  put is not a neutral choice.**
- Never run below the floor. If a *new* advisory appears with a higher
  `first_patched_version`, the floor moves up — re-run the check each time.
- "Safe" here means "no **published** advisory". An unpublished/advisory-less
  flaw can still exist; a fresh release also carries that risk (see gate 3).

### 2. Age gate (released > 7 days ago)

A release must have been published **more than 7 days** before you adopt it.

```sh
curl -sSL "https://api.github.com/repos/codewhale-hq/CodeWhale/releases?per_page=40" \
  | jq -r '.[] | [.tag_name, .published_at, (if .prerelease then "prerelease" else "stable" end)] | @tsv'
```

Rules:

- Consider only **stable** (non-prerelease) releases.
- Filter to `published_at` older than 7 days from today.
- Pick the newest remaining.

### 3. Minor-version caution (0.8 → 0.10 crosses two minors)

A **minor** bump can carry breaking changes. 0.8 → 0.10 crosses two of them,
plus a product rebrand. Before adopting a new minor line:

- Read the release notes / `CHANGELOG.md` for the target:
  ```sh
  curl -sSL "https://api.github.com/repos/codewhale-hq/CodeWhale/releases/tags/vX.Y.Z" | jq -r .body
  curl -sSL "https://raw.githubusercontent.com/codewhale-hq/CodeWhale/vX.Y.Z/CHANGELOG.md" -o /tmp/ch.md
  ```
- Prefer the newest **patch** on a line you have already smoke-tested.

## 0.8.x → 0.10.x migration notes

Verified 2026-12-11 against `v0.10.4`. Classified by what actually needs work.

### Already compatible — no change required

- **Binaries.** The 0.10.4 image ships `/usr/local/bin/codewhale` and
  `/usr/local/bin/codew` only — **there is no `codewhale-tui` in the 0.10.x
  image** (the `codewhale-tui-<platform>` names are release *assets*, not image
  contents). 0.8.x / 0.9.x split the runtime into a dispatcher plus
  `codewhale-tui`. `docker/entrypoint-docker.sh` therefore probes
  `codewhale-tui`, then `codewhale`, then `codew`, and execs the first that
  exists, so one entrypoint serves both lines. If none is found it fails loudly
  instead of exec'ing a name that isn't there.
- **User / HOME / state paths.** The image still creates user `codewhale`
  (UID/GID 1000), `HOME=/home/codewhale`, and state dirs
  `/home/codewhale/.codewhale` plus `/home/codewhale/.deepseek`, both `0700`.
  The entrypoint's UID remap and `chown -R` therefore still target the right paths.
- **Upstream ENTRYPOINT.** The image sets `ENTRYPOINT ["codewhale"]`; our
  Dockerfile overrides it, as before. Upstream does no first-run init work that
  the override would skip.
- **Provider selection is in-session.** `CODEWHALE_PROVIDER` is still a documented
  variable in 0.10.4 (`docs/ENVIRONMENTS.md`), but this workspace no longer sets
  or forwards it: `bin/run.sh` warns and unsets an ambient export, and the
  provider is chosen with `/provider` or the saved config. The former
  `scripts/deepseek` / `scripts/qwen` / `scripts/gemini` wrappers were removed
  for that reason.
- **Legacy state.** `~/.deepseek/` remains a **read** fallback; the runtime
  always **writes** to `~/.codewhale/`. No state migration is required, and the
  legacy tree is never deleted automatically.

### Worth updating (harmless either way)

- **`DEEPSEEK_SANDBOX_MODE`** is still honored, but 0.10.x prefers
  **`CODEWHALE_SANDBOX_MODE`** (it checks the new name first, then the legacy
  one). Renaming is optional cleanup, not a fix.
- **Bundled skills changed.** `feishu` and `v4-best-practices` are no longer
  bundled upstream. Local copies under `~/.codewhale/skills/` keep working as
  user-installed skills; nothing needs migrating.

### Do not rely on

- **`CODEWHALE_EXECPOLICY` is inert.** It has zero occurrences in the 0.8.66
  binaries and is absent from 0.10.4's `crates/config/src/env_overrides.rs`.
  `bin/run.sh` still passes it (and AGENTS.md forbids removing it), but it does
  **not** enforce an execution policy. The real controls are the container
  boundary, the non-root remapped user, and the approval prompts.
- **`DEEPSEEK_YOLO`** is removed in 0.10. This workspace never sets it.

### State and rollback

- `state.db`, sessions, tasks and skills are opened and possibly rewritten by
  the new runtime on first run. Downgrade safety for that state is **not**
  documented upstream, so treat rollback as "restore the backup", not "install
  the old version and hope".
- `codewhale uninstall --purge-data` deletes `~/.codewhale` and
  `~/.deepseek/snapshots`. Never run it as part of an upgrade.

## Step-by-step upgrade

1. **Snapshot current state** — note the current `CODEWHALE_VERSION` so you can
   roll back the image, and back up the state volume:

   ```sh
   docker volume create codewhale-home >/dev/null
   docker run --rm -v codewhale-home:/from -v "$PWD:/backup" alpine \
     tar czf "/backup/codewhale-home-$(date +%Y%m%d-%H%M%S).tgz" -C /from .
   ```

   This volume holds conversations, config, skills, tasks and `state.db`
   (expect ~100 MB). Do this **before** the first 0.10.x run, not after.
2. **Run the checks above** (advisories + releases) and apply the gates.
3. **Review release notes** for the chosen tag (breaking changes, hardening
   changes, config/sandbox defaults).
4. **Edit the version** in `~/.config/codewhale/docker/env`:
   ```sh
   export CODEWHALE_VERSION="x.y.z"
   ```
5. **Rebuild** (optionally `-f` to also wipe the `codewhale-home` state volume):
   ```sh
   ./bin/build.sh          # rebuild only
   ./bin/build.sh -f       # rebuild AND nuke the state volume (loses history)
   ```
6. **Smoke-test**:
   ```sh
   ./bin/run.sh -- codewhale --version   # confirm the new version boots
   ./bin/run.sh -- codewhale doctor      # route, credentials, state repairs
   ./bin/run.sh -- bash                  # drop into a shell to inspect hardening
   ```
7. **Validate migrated config** — `codewhale doctor` reports where the active
   route comes from (`config.toml`, a profile, `settings.toml`, env, or the
   built-in default). `codewhale config schema` emits the settings schema if you
   want to diff keys by hand.
8. **Verify hardening still applies** (in the shell from step 6):
   - `iptables -S OUTPUT` shows the four private-range DROPs; `ip6tables -S OUTPUT`
     shows the five IPv6 DROPs (an empty IPv6 ruleset means the entrypoint did
     not finish — check `docker logs`)
   - `sudo iptables -F OUTPUT` is **refused** with "Permission denied (you must
     be root)" — that is the capability drop working; if it succeeds, the agent
     can undo the network isolation
   - the process runs as the remapped `codewhale` UID (not root) after entrypoint
   - the state volume is owned by the remapped UID

   None of these depend on the CodeWhale version: they are container-OS level,
   so the same checks pass on the 0.8.x and 0.10.x lines.
9. **Commit** the change (profile/config edits live under `local/docker`, which
   should stay untracked; commit the repo only for `samples/docker`, docs, or
   scripts).

## Rollback

```sh
# Put the previous version back and rebuild:
edit ~/.config/codewhale/docker/env        # CODEWHALE_VERSION="<previous>"
./bin/build.sh
```

No other change is needed — `build.sh` re-derives the registry for the older
line, and the old tag is still pulled from GHCR.

If the new runtime already rewrote `state.db` or session files, restoring the
tarball from step 1 is the reliable path back:

```sh
docker run --rm -v codewhale-home:/to -v "$PWD:/backup" alpine \
  sh -c 'cd /to && tar xzf /backup/codewhale-home-YYYYmmdd-HHMMSS.tgz'
```

## Gotchas

- **`./bin/build.sh -f` nukes the `codewhale-home` volume.** It deletes agent
  state (conversations/config/notes). Only use it for a clean rebuild; plain
  `./bin/build.sh` preserves the volume.
- **The floor can move.** `0.9.0` is the floor *as of 2026-12-11*; a new
  advisory raises it. Re-check advisories before every upgrade.
- **Published-only coverage.** No advisory list proves a version has no flaws;
  it only proves no flaw has been *published*. Treat brand-new releases as
  higher-risk regardless.
- **Two registries.** `hmbown` serves ≤ 0.9.x, `codewhale-hq` serves ≥ 0.10.x.
  A hand-edited `FROM` line pinned to one org will fail on the other's line.
- **Redirects.** The repo moved to `codewhale-hq/CodeWhale`; every `curl`
  against the old path needs `-L` or it returns a 301 stub.

## Status snapshot (reviewed 2026-12-11; 0.10.5 pin applied 2026-12-20)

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

## Hardening backlog: egress allowlist (deferred 2026-12-12)

Design agreed, nothing implemented. Container limits and the workspace guard
are in place; this is the remaining item, and the only one that addresses
prompt-injection **exfiltration**. Everything else we hardened contains the
agent; it does not limit where the agent can send data.

Planned shape:

- A proxy container (squid) on a dedicated network, its config generated from a
  domain allowlist (`CONNECT 443` + `dstdomain`), everything else denied.
  Domain rules rather than IPs, so CDN rotation does not break it.
- `bin/run.sh` ensures the network and proxy, then passes
  `HTTPS_PROXY` / `HTTP_PROXY` / `NO_PROXY` and the proxy IP to the app
  container.
- `docker/entrypoint-docker.sh` adds, in the same fail-closed style as the existing
  blocks: `ACCEPT` loopback, `ACCEPT` proxy IP:3128, `ACCEPT` DNS to the pinned
  resolvers, then `DROP` the rest — each verified with `iptables -C`, and gated
  on an env var so unproxied runs keep working.
- `bin/preflight.sh` gains a check that a non-allowlisted host is actually
  refused.

Settled fact (researched, no longer open): the runtime honours
`HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` (lowercase too) for downloads,
skill/plugin fetches and model-run children — so a CONNECT proxy carries API
traffic without TLS interception.

**Open decision — allowlist scope.** Allowing only the provider endpoints,
GitHub and the Debian mirror blocks web search and arbitrary doc fetching.
Decide whether that loss is acceptable *before* writing any of it; the
architecture does not change with the answer, only the ACL contents.

Deliberately out of scope for that pass: host-side key injection. It needs TLS
interception (a CA baked into the image, mitmproxy), and an allowlist already
removes the exfiltration target.
