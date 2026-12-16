#!/usr/bin/env bash
# Stub-podman test for the podman tree. No real podman required: a fake binary
# logs its argv and answers the few queries the scripts make. Assertions read
# the log.
#
#   ./test/launcher-test.sh
#
# Covers what would otherwise only fail on a real host: version pinning and
# registry derivation, the workspace guard, git/.env mounts, pass-through of
# container arguments, and the absence of any build step.
set -uo pipefail

T="$(cd "$(dirname "$0")" && pwd -P)"
ROOT="$(dirname "$T")"
BIN="$T/.tmp/bin"
HOME_T="$T/.tmp/home"
LOG="$T/.tmp/calls.log"
PASS=0
FAIL=0

rm -rf "$T/.tmp"
mkdir -p "$BIN" "$HOME_T/.config/codewhale-podman" "$HOME_T/.config/codewhale-proxy/certs"

# --- fake podman -----------------------------------------------------------
cat >"$BIN/podman" <<EOF
#!/bin/sh
printf 'podman %s\n' "\$*" >>'$LOG'
case "\$*" in
    info*) exit 0 ;;
    "inspect -f {{.State.Running}} "*) printf 'true\n' ;;
    "inspect -f {{.Range"*|inspect*) printf 'codewhale-isolated-net\n' ;;
    "network exists "*) exit 0 ;;
    "network inspect "*) printf 'true\n' ;;
    "volume exists "*) exit 0 ;;
    "container exists "*) exit "\${FAKE_CONTAINER_EXISTS:-0}" ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$BIN/podman"

# --- config: profiles + proxy state ----------------------------------------
printf '%s\n' 'export CODEWHALE_VULN_FLOOR="0.9.0"' >"$HOME_T/.config/codewhale-podman/env"
printf '%s\n' 'export CODEWHALE_VERSION="0.8.66"' >"$HOME_T/.config/codewhale-podman/env-8"
printf '%s\n' 'export CODEWHALE_VERSION="0.10.4"' >"$HOME_T/.config/codewhale-podman/env-10"
: >"$HOME_T/.config/codewhale-proxy/certs/mitmproxy-ca-cert.pem"
printf 'api.deepseek.com\n' >"$HOME_T/.config/codewhale-proxy/allowlist.txt"
printf 'DEEPSEEK_API_KEY=sk-test\n' >"$HOME_T/.config/codewhale-proxy/secrets.env"
chmod 600 "$HOME_T/.config/codewhale-proxy/secrets.env"

project="$T/.tmp/proj"
mkdir -p "$project/sub/.git" "$project/.env" 2>/dev/null || true
rm -rf "$project/.env"
mkdir -p "$project/sub/.git"
printf 'SECRET=1\n' >"$project/.env"
printf 'SECRET=1\n' >"$project/.env.example"
printf 'gitdir: ../.git/worktrees/x\n' >"$project/sub/.git-file"
mkdir -p "$project/wt"
printf 'gitdir: ../.git/worktrees/wt\n' >"$project/wt/.git"

run() { # run <label> <want-rc> <must-contain|-> <must-not-contain|-> -- cmd...
    local label="$1" want_rc="$2" want="$3" avoid="$4"
    shift 5
    : >"$LOG"
    local out rc
    out="$(cd "$project" && HOME="$HOME_T" PATH="$BIN:$PATH" "$@" 2>&1)"
    rc=$?
    local ok=1 why=""
    [ "$rc" = "$want_rc" ] || { ok=0; why+="rc=$rc want=$want_rc; "; }
    if [ "$want" != "-" ] && ! printf '%s' "$out$(
        cat "$LOG" 2>/dev/null
    )" | grep -qF -- "$want"; then
        ok=0; why+="missing '$want'; "
    fi
    if [ "$avoid" != "-" ] && printf '%s' "$out$(
        cat "$LOG" 2>/dev/null
    )" | grep -qF -- "$avoid"; then
        ok=0; why+="must not contain '$avoid'; "
    fi
    if [ "$ok" = 1 ]; then
        PASS=$((PASS + 1)); printf 'ok   %s\n' "$label"
    else
        FAIL=$((FAIL + 1)); printf 'FAIL %s — %s\n' "$label" "$why"
        printf '     out: %s\n' "$(printf '%s' "$out" | head -3 | tr '\n' '|')"
    fi
}

run "line 8 pulls hmbown registry" 0 \
    "ghcr.io/hmbown/codewhale:v0.8.66" "-" -- "$ROOT/bin/codewhale" 8 -- true

run "line 10 pulls codewhale-hq registry" 0 \
    "ghcr.io/codewhale-hq/codewhale:v0.10.4" "-" -- "$ROOT/bin/codewhale" 10 -- true

run "exact version is used verbatim" 0 \
    "ghcr.io/codewhale-hq/codewhale:v0.10.4" "-" -- env CODEWHALE_VERSION=0.10.4 "$ROOT/bin/codew-safe" true

run "hardening flags present" 0 \
    "--userns=keep-id --cap-drop=ALL --security-opt=no-new-privileges --read-only" "-" -- \
    "$ROOT/bin/codewhale" 10 -- true

run "isolated network, never host" 0 \
    "--network=codewhale-isolated-net" "--network=host" -- "$ROOT/bin/codewhale" 10 -- true

run "no build step at all" 0 "-" "podman build" -- "$ROOT/bin/codewhale" 10 -- true

run "per-project volume" 0 "codewhale-home-" "-" -- "$ROOT/bin/codewhale" 10 -- true

run "git dir pinned read-only" 0 "sub/.git:/workspace/sub/.git:ro,Z" "-" -- \
    "$ROOT/bin/codewhale" 10 -- true

run "worktree .git file pinned read-only" 0 "wt/.git:/workspace/wt/.git:ro,Z" "-" -- \
    "$ROOT/bin/codewhale" 10 -- true

run ".env masked with /dev/null" 0 "/dev/null:/workspace/.env:ro" "-" -- \
    "$ROOT/bin/codewhale" 10 -- true

run ".env.example left readable" 0 "-" "/dev/null:/workspace/.env.example" -- \
    "$ROOT/bin/codewhale" 10 -- true

run "leading -- is stripped" 0 "ghcr.io/codewhale-hq/codewhale:v0.10.4 bash" "-" -- \
    "$ROOT/bin/codewhale" 10 -- bash

run "refuses \$HOME as workspace" 1 "refusing to use" "-" -- \
    bash -c 'cd "$HOME" && exec "'"$ROOT"'/bin/codewhale" 10 -- true'

run "refuses ancestor of \$HOME" 1 "refusing to use" "-" -- \
    bash -c 'cd "$(dirname "$HOME")" && exec "'"$ROOT"'/bin/codewhale" 10 -- true'

run "warns below the vulnerability floor" 0 "below CODEWHALE_VULN_FLOOR" "-" -- \
    "$ROOT/bin/codewhale" 8 -- true

run "missing profile is an error" 1 "profile not found" "-" -- \
    bash -c 'CODEWHALE_ENV_PROFILE=env-99 exec "'"$ROOT"'/bin/codewhale" 99 -- true'

run "missing CA cert refuses" 1 "CA certificate missing" "-" -- \
    bash -c 'mv "$HOME/.config/codewhale-proxy/certs/mitmproxy-ca-cert.pem" /tmp/ca.$$; \
             "'"$ROOT"'/bin/codewhale" 10 -- true; rc=$?; \
             mv /tmp/ca.$$ "$HOME/.config/codewhale-proxy/certs/mitmproxy-ca-cert.pem"; exit $rc'

run "proxy attaches both networks in one run" 0 \
    "--network bridge --network codewhale-isolated-net:alias=egress-proxy" \
    "network connect" -- \
    env FAKE_CONTAINER_EXISTS=1 "$ROOT/bin/codew-proxy" start

run "proxy seeds allowlist and resolv.conf from samples" 0 "Created" "-" -- \
    bash -c 'rm -f "$HOME/.config/codewhale-proxy/"{allowlist.txt,resolv.conf}; \
             FAKE_CONTAINER_EXISTS=1 "'"$ROOT"'/bin/codew-proxy" start; rc=$?; \
             test -f "$HOME/.config/codewhale-proxy/allowlist.txt" && \
             test -f "$HOME/.config/codewhale-proxy/resolv.conf"; exit $rc'

run "proxy passes the first nameserver as a single --dns" 0 "--dns 1.1.1.1 " "/etc/resolv.conf" -- \
    env FAKE_CONTAINER_EXISTS=1 "$ROOT/bin/codew-proxy" start

printf '# note\nnameserver 9.9.9.9\nnameserver 8.8.8.8\n' >"$HOME_T/.config/codewhale-proxy/resolv.conf"
run "proxy keeps an edited resolv.conf, first nameserver only" 0 "--dns 9.9.9.9 " "--dns 8.8.8.8" -- \
    env FAKE_CONTAINER_EXISTS=1 "$ROOT/bin/codew-proxy" start

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
