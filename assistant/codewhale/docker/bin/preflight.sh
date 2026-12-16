#!/usr/bin/env bash
# Pre-flight readiness check for running this workspace on the current Docker
# daemon, rootful or rootless. It answers the questions that a version bump or a
# move to rootless mode turns on.
#
# Usage:
#   bin/preflight.sh [--image IMAGE] [--full]
#
#   --image IMAGE  image for the container probes. Default: the local hardened
#                  image for the active version if it is built, else
#                  debian:bookworm-slim (installs iptables on the fly, slower).
#   --full         also boot the hardened image and verify the live contract:
#                  the four IPv4 blocks land and `sudo iptables -F` is refused.
#
# Exit status: 0 = every check passed, 1 = at least one failed, 2 = cannot run.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd -P)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

IMAGE=""
FULL=0
WITH_APT=0
HARDENED_IMAGE=""
PASS=0
FAIL=0
SKIP=0

if [ -t 1 ]; then
    C_PASS=$'\033[32m'
    C_FAIL=$'\033[31m'
    C_SKIP=$'\033[33m'
    C_OFF=$'\033[0m'
else
    C_PASS="" C_FAIL="" C_SKIP="" C_OFF=""
fi

usage() {
    cat <<'EOF'
usage: bin/preflight.sh [--image IMAGE] [--full]

  --image IMAGE  image for the container probes (default: the local hardened
                 image for the active version, else debian:bookworm-slim)
  --full         additionally boot the hardened image and verify that the IPv4
                 blocks land and that `sudo iptables -F` is refused

Checks: daemon reachability and mode, rootless prerequisites, NET_ADMIN for
iptables/ip6tables, whether --dns is honoured, the workspace UID mapping
against the entrypoint guard, and optionally the live hardening contract.

Exit status: 0 all passed, 1 something failed, 2 cannot run.
EOF
    exit "${1:-0}"
}

pass() { printf '  %sPASS%s %s\n' "$C_PASS" "$C_OFF" "$1"; PASS=$((PASS + 1)); }
fail() {
    printf '  %sFAIL%s %s\n' "$C_FAIL" "$C_OFF" "$1"
    [ -n "${2:-}" ] && printf '       %s\n' "$2"
    FAIL=$((FAIL + 1))
}
skip() { printf '  %sSKIP%s %s\n' "$C_SKIP" "$C_OFF" "$1"; SKIP=$((SKIP + 1)); }
note() { printf '       %s\n' "$1"; }
section() { printf '\n%s\n' "$1"; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage 0 ;;
        --image)
            IMAGE="${2:-}"
            [ -z "$IMAGE" ] && usage 2
            shift 2
            ;;
        --full)
            FULL=1
            shift
            ;;
        *)
            echo "preflight: unknown argument '$1'" >&2
            usage 2
            ;;
    esac
done

# Resolve the active version in a subshell so the profile does not leak here.
active_version() {
    (
        . "${PROJECT_ROOT}/bin/profile.sh" >/dev/null 2>&1 || exit 0
        printf '%s' "${CODEWHALE_VERSION:-}"
    )
}

# Read "<inside> <outside> <count>" from a uid_map on stdin and print <outside>.
uid_map_outside() {
    head -n 1 | while read -r _inside outside _count; do printf '%s' "$outside"; done
}

# ── 1. daemon reachable, and in which mode ──────────────────────────────────
section "Docker daemon"
if ! docker info >/dev/null 2>&1; then
    fail "docker daemon is not reachable" "check DOCKER_HOST / docker context ls"
    printf '\npreflight: cannot continue\n'
    exit 2
fi

SECOPTS="$(docker info --format '{{.SecurityOptions}}' 2>/dev/null || true)"
case "$SECOPTS" in
    *rootless*) DAEMON_MODE="rootless" ;;
    *) DAEMON_MODE="rootful" ;;
esac
pass "daemon reachable (${DAEMON_MODE})"

VERSION="$(active_version)"
if [ -n "$VERSION" ]; then
    HARDENED_IMAGE="local/codewhale:v${VERSION}-hardened"
    note "active profile version: ${VERSION}"
else
    note "no active version profile deployed — hardened-image checks will skip"
fi

# ── 2. choose a probe image ─────────────────────────────────────────────────
if [ -z "$IMAGE" ]; then
    if [ -n "$HARDENED_IMAGE" ] && docker image inspect "$HARDENED_IMAGE" >/dev/null 2>&1; then
        IMAGE="$HARDENED_IMAGE"
    else
        IMAGE="debian:bookworm-slim"
        WITH_APT=1
    fi
fi
note "probe image: ${IMAGE}"

PREP=""
if [ "$WITH_APT" -eq 1 ]; then
    PREP='apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq iptables >/dev/null 2>&1; '
fi

# Probes deliberately bypass the image's ENTRYPOINT and run as uid 0: on the
# hardened image the entrypoint applies the firewall, drops CAP_NET_ADMIN and
# execs as the agent, so an in-container iptables probe would test the *agent's*
# (intentionally absent) capability instead of the daemon's. --full is the one
# place the real entrypoint runs.
probe() {
    docker run --rm --user 0 --entrypoint /bin/sh --cap-add=NET_ADMIN \
        --network bridge "$IMAGE" -c "${PREP}$1" 2>&1
}

# Prefer an error-looking line, but never report an empty reason.
detail() {
    printf '%s\n' "$1" | grep -iE 'permission|denied|error|fatal|not found|no such' | head -n 1 ||
        printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | head -n 1
}

# ── 3. rootless prerequisites ───────────────────────────────────────────────
section "Rootless prerequisites"
if [ "$DAEMON_MODE" = "rootless" ]; then
    for helper in newuidmap newgidmap; do
        if command -v "$helper" >/dev/null 2>&1; then
            pass "$helper present"
        else
            fail "$helper missing" "install the uidmap package"
        fi
    done
    SUBS="$(grep "^$(id -un):" /etc/subuid 2>/dev/null | cut -d: -f3)"
    SUBSG="$(grep "^$(id -un):" /etc/subgid 2>/dev/null | cut -d: -f3)"
    if [ "${SUBS:-0}" -ge 65536 ] 2>/dev/null && [ "${SUBSG:-0}" -ge 65536 ] 2>/dev/null; then
        pass "subordinate IDs configured (${SUBS} uids, ${SUBSG} gids)"
    else
        fail "subordinate IDs missing or below 65536" \
            "add '$(id -un):START:65536' to /etc/subuid and /etc/subgid"
    fi
    case "$(stat -fc %T /sys/fs/cgroup 2>/dev/null || true)" in
        cgroup2fs) pass "cgroup v2" ;;
        *) fail "cgroup v2 not detected" "rootless resource limits need unified cgroups" ;;
    esac
else
    skip "rootless prerequisites (daemon is rootful)"
fi

# ── 4. NET_ADMIN usable for iptables ────────────────────────────────────────
section "Network capability"
OUT="$(probe 'iptables -A OUTPUT -d 10.0.0.0/8 -j DROP && iptables -S OUTPUT')"
if printf '%s' "$OUT" | grep -q -- '-A OUTPUT -d 10\.0\.0\.0/8 -j DROP'; then
    pass "NET_ADMIN allows iptables (IPv4)"
else
    fail "iptables is not usable under this daemon" "$(detail "$OUT")"
fi

OUT="$(probe 'if [ -f /proc/net/if_inet6 ]; then ip6tables -A OUTPUT -d fc00::/7 -j DROP && ip6tables -S OUTPUT; else echo NO_IPV6; fi')"
if printf '%s' "$OUT" | grep -q 'NO_IPV6'; then
    skip "IPv6 blocks (container has no IPv6 stack)"
elif printf '%s' "$OUT" | grep -q -- '-A OUTPUT -d fc00::/7 -j DROP'; then
    pass "NET_ADMIN allows ip6tables (IPv6)"
else
    fail "ip6tables is not usable under this daemon" "$(detail "$OUT")"
fi

# ── 5. is --dns honoured ────────────────────────────────────────────────────
section "DNS pinning"
RESOLV="$(docker run --rm --user 0 --entrypoint /bin/sh --dns 1.1.1.1 --dns 8.8.8.8 \
    "$IMAGE" -c 'cat /etc/resolv.conf' 2>&1)"
if printf '%s' "$RESOLV" | grep -q '1\.1\.1\.1' && printf '%s' "$RESOLV" | grep -q '8\.8\.8\.8'; then
    pass "--dns is honoured"
elif printf '%s' "$RESOLV" | grep -qi nameserver; then
    fail "--dns is ignored; DNS would fall back to the host resolver" \
        "$(printf '%s' "$RESOLV" | grep -i nameserver | head -n 2 | tr '\n' ' ')"
else
    fail "could not read /etc/resolv.conf in the probe container" "$(detail "$RESOLV")"
fi

# ── 6. workspace UID mapping vs the entrypoint guard ────────────────────────
section "Workspace UID mapping"
CUID="$(docker run --rm --user 0 --entrypoint /bin/sh -v "${PWD}:/workspace" \
    "$IMAGE" -c 'stat -c "%u" /workspace' 2>&1)"
ROOT_OUT="$(docker run --rm --user 0 --entrypoint /bin/sh \
    "$IMAGE" -c 'cat /proc/self/uid_map' 2>/dev/null | uid_map_outside)"

case "$CUID" in
    '' | *[!0-9]*)
        fail "could not read the workspace uid inside a container" "$(detail "$CUID")"
        ;;
    *)
        case "$ROOT_OUT" in
            '' | *[!0-9]*)
                fail "could not read /proc/self/uid_map" "$(detail "$ROOT_OUT")"
                ;;
            *)
                note "workspace reads as uid ${CUID} inside; container root maps to host uid ${ROOT_OUT}"
                if [ "$CUID" = "0" ] && [ "$ROOT_OUT" = "0" ]; then
                    fail "entrypoint will refuse to start: root-owned workspace where container root is host root" \
                        "chown the workspace to your user, or move to rootless / --userns-remap"
                else
                    pass "entrypoint guard accepts this mapping"
                fi
                ;;
        esac
        ;;
esac

# ── 7. optional live hardening contract ─────────────────────────────────────
section "Hardening contract (--full)"
INNER="$(cat <<'EOF'
echo "ALIVE=1"
if sudo -n iptables -F OUTPUT >/dev/null 2>&1; then echo "FLUSH=ALLOWED"; else echo "FLUSH=REFUSED"; fi
if iptables -S OUTPUT >/dev/null 2>&1; then echo "READ=ALLOWED"; else echo "READ=REFUSED"; fi
if [ -d /workspace/.git ]; then
  if [ -w /workspace/.git ]; then echo "GIT=WRITABLE"; else echo "GIT=READONLY"; fi
fi
EOF
)"

if [ "$FULL" -eq 0 ]; then
    skip "end-to-end check (pass --full to run it)"
elif [ -z "$HARDENED_IMAGE" ] || ! docker image inspect "$HARDENED_IMAGE" >/dev/null 2>&1; then
    skip "end-to-end check (no built image at ${HARDENED_IMAGE:-<none>})"
else
    # Mirror run.sh: history protection is a read-only overlay on .git.
    GIT_RO=()
    if [ -d "${PWD}/.git" ]; then
        GIT_RO=(-v "${PWD}/.git:/workspace/.git:ro")
    fi
    LIVE="$(docker run --rm --cap-add=NET_ADMIN --network bridge \
        -v "${PWD}:/workspace" "${GIT_RO[@]}" "$HARDENED_IMAGE" sh -c "$INNER" 2>&1)"
    if printf '%s' "$LIVE" | grep -q 'ALIVE=1'; then
        # The entrypoint verifies its own rules and exits non-zero when one is
        # missing, so reaching the agent exec at all means the blocks landed.
        # It cannot report the rule count: reading iptables needs NET_ADMIN,
        # which is dropped before this point on purpose.
        pass "entrypoint completed (it verified the four IPv4 blocks before exec)"
    else
        fail "entrypoint did not reach the agent exec" "$(detail "$LIVE")"
    fi
    if printf '%s' "$LIVE" | grep -q 'FLUSH=REFUSED'; then
        pass "CAP_NET_ADMIN drop holds (sudo iptables -F refused)"
    else
        fail "the agent can flush the firewall" "capability drop is ineffective on this kernel"
    fi
    if printf '%s' "$LIVE" | grep -q 'READ=REFUSED'; then
        note "the agent cannot read the ruleset either (NET_ADMIN dropped)"
    fi
    case "$LIVE" in
        *GIT=READONLY*) pass "git history is read-only inside the container" ;;
        *GIT=WRITABLE*) fail "the .git overlay is writable" "history protection is not active — check the -v '.../.git:/workspace/.git:ro' mount" ;;
        *) skip "git history check (workspace has no .git)" ;;
    esac
fi

# ── summary ─────────────────────────────────────────────────────────────────
printf '\n%s passed, %s failed, %s skipped\n' "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -gt 0 ]; then
    printf 'preflight: NOT ready\n'
    exit 1
fi
printf 'preflight: ready\n'
exit 0
