# PLAN — Per-host egress policy (generic, config-driven)

Status: **proposed** (not started). Follow-up to the `allowlist.d` overlay work.

## Context

`allowlist.d` now lets a host be allowlisted by dropping a private `*.txt`
file into `~/.config/codewhale/proxy/allowlist.d/` — no code change, live on the
next request, and `preflight.sh` checks the same merged list. That covers
"is this host reachable at all".

It does **not** cover the rest of the per-host decision. The generated
`addon.py` still hardcodes:

- `ALLOWED_READ_METHODS = {"GET", "HEAD", "OPTIONS"}` — every other method on a
  non-LLM host returns 405 (step 5 of `request()`);
- `Authorization` is stripped on every non-LLM host (step 5);
- credential injection is the fixed `PROVIDER_ROUTES` table plus the Azure
  DevOps PAT route and the telemetry `POST /v1/telemetry` pin.

So a private host that needs `POST` (or needs its auth header preserved) still
requires editing `bin/codew-proxy` and regenerating the addon. That is the gap
this plan closes.

## Goal

Make adding a private domain a **config-only** operation: the generated addon
contains the enforcement engine, and every per-host decision (methods, header
handling, optionally injection) comes from files under
`~/.config/codewhale/proxy/allowlist.d/`. Adding or changing a host must not
require a code change or a proxy restart.

Non-goal: replacing the built-in provider routes, the Azure DevOps PAT route or
the telemetry pin. Those stay in code (they are public and tied to
`secrets.env`).

## Proposed design

Keep existing files unchanged:

- `allowlist.txt` / `allowlist.d/*.txt` — bare hostnames, default policy:
  read-only (`GET, HEAD, OPTIONS`), `Authorization` stripped.
- `allowlist.d/*.conf` — one small key=value file per host that needs more:

```
# allowlist.d/idp.example.com.conf
host    = idp.example.com
methods = GET, POST
auth    = pass            # strip (default) | pass | inject
# optional, only when the proxy should inject a credential:
# secret = IDP_TOKEN
# header = Authorization
# scheme = bearer
```

Defaults when a key is omitted or no `.conf` exists:

- `methods` → `GET, HEAD, OPTIONS`
- `auth` → `strip` (current behaviour)

Rules:

- `host` supports the same exact and `*.domain` wildcard matching as the `.txt`
  list. The filename is for humans only.
- `auth = pass` preserves the caller's `Authorization` header for that exact
  host; `inject` reads a secret from `secrets.env` via `secret`/`header`/`scheme`.
  `strip` remains the default and stays in force for `.txt` entries. Other
  auth-ish headers (e.g. `x-api-key`) stay out of scope unless a host needs
  them.
- Unknown keys or unknown verbs: warn, ignore that entry/token, and fail
  closed (no permissions granted from a malformed file). `preflight.sh`
  reports malformed `.conf` files.
- `.conf` files are merged with the `.txt` list; most-specific match wins
  (exact host beats wildcard, longer suffix beats shorter, `allowlist.d`
  overlays beat the main file). The union behaviour of the `.txt` list is
  unchanged.
- 405 responses should name the allowed method set for that host.
- Files are re-read on every request, same as the `.txt` overlays — no restart.

## Touch points

- `bin/codew-proxy` (`render_addon`): parse `*.conf`, method/auth policy lookup
  in `request()`, 405 body, `start`/`status` output.
- `bin/preflight.sh`: parse `.conf` for validation/reporting; keep `.txt`
  handling as-is.
- `test/addon-test.py`: method grant respects `.conf`; bare host stays
  read-only; `auth=pass` preserves the header only for its host; malformed file
  grants nothing; wildcard/exact precedence; `.conf` in the main dir vs
  overlay.
- `test/preflight-test.sh`: malformed `.conf` reported; valid `.conf` accepted.
- `test/launcher-test.sh`: sample/doc assertions if the sample gains an example.
- `README.md`, `samples/proxy/allowlist.txt.sample`: document the `.conf`
  format, defaults, and security notes.

## Deferred (do not build upfront)

- Inline grammar such as `host:post,get` or aliases (`read`, `write`,
  `read+write`) — the key=value file format makes these unnecessary.
- Directory-as-policy (`allowlist.d/write/...`) — all-or-nothing, cannot
  express POST-only or auth handling.
- A private mitmproxy addon (`-s /config/allowlist.d/local_addon.py`) — full
  power, but it is code to own and it has to re-assert the read-only default.
  Keep as an escape hatch only if a host needs logic the policy file cannot
  express.
- Path-level restrictions (allow POST only under a prefix) — add later only if
  a real host needs it.

## Security notes

- `auth = pass` means the proxy no longer strips the header for that host; the
  caller's credential is forwarded. Keep it opt-in per exact host, not a
  wildcard.
- `auth = inject` follows the existing provider-route model: the real secret
  lives only in `secrets.env` (`0600`), the agent holds a placeholder.
- The private hostnames live only in the private `allowlist.d/` overlay (never
  in this repo's samples/tests/README), consistent with the earlier
  "don't expose non-public domains" requirement. Use `*.example.com` in docs
  and tests.

## Acceptance

- Drop a new `allowlist.d/<host>.conf` with `methods = POST, GET`, next request
  to that host passes the method gate with no code change or restart.
- Dropping a `.txt` entry keeps today's read-only + strip behaviour.
- Deleting the `.conf` restores the default immediately.
- `preflight.sh` flags malformed `.conf` files and still passes the merged
  `.txt` + `.conf` provider checks.
