#!/usr/bin/env bash
# Readiness gate for the podman tree. Probes the live podman service and the
# proxy, not the config files.
#
# Usage:
#   bin/preflight.sh [--full]
#
#   --full   additionally run the locally built image and verify that a
#            container on the isolated network starts, is mounted at /workspace,
#            and has no direct default route.
#
# Without --full the live contract is reported as NOT RUN (untested), never as
# a pass or a failure.
#
# Exit status: 0 = all checks passed, 1 = at least one failed, 2 = cannot run.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd -P)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

CW_CONFIG_DIR="${CODEWHALE_PODMAN_CONFIG:-${HOME}/.config/codewhale/podman}"
PROXY_CONFIG_DIR="${CODEWHALE_PROXY_CONFIG:-${HOME}/.config/codewhale/proxy}"
NET_NAME="codewhale-isolated-net"
PROXY_CONTAINER="codewhale-egress-proxy"
CA_CERT="${PROXY_CONFIG_DIR}/certs/mitmproxy-ca-cert.pem"
ALLOWLIST="${PROXY_CONFIG_DIR}/allowlist.txt"
ALLOWLIST_DIR="${PROXY_CONFIG_DIR}/allowlist.d"
SECRETS="${PROXY_CONFIG_DIR}/secrets.env"

FULL=0
PASS=0
FAIL=0
SKIP=0

if [ -t 1 ]; then
    C_PASS=$'\033[32m' C_FAIL=$'\033[31m' C_SKIP=$'\033[33m' C_OFF=$'\033[0m'
else
    C_PASS="" C_FAIL="" C_SKIP="" C_OFF=""
fi

pass() { printf '  %sPASS%s %s\n' "$C_PASS" "$C_OFF" "$1"; PASS=$((PASS + 1)); }
fail() {
    printf '  %sFAIL%s %s\n' "$C_FAIL" "$C_OFF" "$1"
    [ -n "${2:-}" ] && printf '       %s\n' "$2"
    FAIL=$((FAIL + 1))
}
skip() { printf '  %sSKIP%s %s\n' "$C_SKIP" "$C_OFF" "$1"; SKIP=$((SKIP + 1)); }
note() { printf '       %s\n' "$1"; }
section() { printf '\n%s\n' "$1"; }

usage() {
    cat <<'EOF'
usage: bin/preflight.sh [--full]

Checks: podman reachability and mode, rootless prerequisites (network backend,
cgroup v2, subordinate IDs), the isolated network, the egress proxy, the CA
certificate, the allowlist, configured provider keys, and the credential file's
permissions.

  --full   also run the locally built image on the network and verify the
           container comes up, sees /workspace, and has no direct default route.

Exit status: 0 all passed, 1 something failed, 2 cannot run.
EOF
    exit "${1:-0}"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help) usage 0 ;;
        --full) FULL=1 ;;
        *)
            echo "preflight: unknown argument '$1'" >&2
            usage 2
            ;;
    esac
    shift
done

# ── 1. podman reachable, and in which mode ──────────────────────────────────
section "Podman"
if ! command -v podman >/dev/null 2>&1; then
    fail "podman is not installed" "install podman, then re-run"
    printf '\npreflight: cannot continue\n'
    exit 2
fi
if ! podman info >/dev/null 2>&1; then
    fail "podman service is not reachable" "check podman info / podman system connection list"
    printf '\npreflight: cannot continue\n'
    exit 2
fi

ROOTLESS="$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null || true)"
case "$ROOTLESS" in
    true) MODE="rootless" ;;
    *) MODE="rootful" ;;
esac
pass "podman reachable (${MODE})"
[ "$MODE" = rootful ] && note "rootful podman still works, but the agent gets a real uid 0 mapping"

# ── 2. rootless prerequisites ───────────────────────────────────────────────
section "Rootless prerequisites"
if [ "$MODE" = rootless ]; then
    found=""
    for backend in pasta slirp4netns; do
        command -v "$backend" >/dev/null 2>&1 && found="$backend"
    done
    if [ -n "$found" ]; then
        pass "network backend present (${found})"
    else
        fail "no rootless network backend (pasta or slirp4netns)" \
            "install slirp4netns; podman cannot create a network namespace without one"
    fi

    case "$(stat -fc %T /sys/fs/cgroup 2>/dev/null || true)" in
        cgroup2fs) pass "cgroup v2" ;;
        *) fail "cgroup v2 not detected" "rootless limits need unified cgroups" ;;
    esac

    SUBS="$(grep "^$(id -un):" /etc/subuid 2>/dev/null | cut -d: -f3)"
    SUBSG="$(grep "^$(id -un):" /etc/subgid 2>/dev/null | cut -d: -f3)"
    if [ "${SUBS:-0}" -ge 65536 ] 2>/dev/null && [ "${SUBSG:-0}" -ge 65536 ] 2>/dev/null; then
        pass "subordinate IDs configured (${SUBS} uids, ${SUBSG} gids)"
    else
        fail "subordinate IDs missing or below 65536" \
            "add '$(id -un):START:65536' to /etc/subuid and /etc/subgid"
    fi
else
    skip "rootless prerequisites (podman is rootful)"
fi

# ── 3. isolated network ─────────────────────────────────────────────────────
section "Isolated network"
if podman network exists "$NET_NAME" 2>/dev/null; then
    INTERNAL="$(podman network inspect -f '{{.Internal}}' "$NET_NAME" 2>/dev/null || true)"
    if [ "$INTERNAL" = "true" ]; then
        pass "'${NET_NAME}' exists and is internal"
    else
        fail "'${NET_NAME}' exists but is NOT internal" \
            "a network with a gateway lets the agent bypass the proxy"
    fi
    if podman inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$PROXY_CONTAINER" 2>/dev/null | grep -qw "$NET_NAME"; then
        pass "proxy is attached to '${NET_NAME}'"
    else
        fail "proxy is not attached to '${NET_NAME}'" "run: codew-proxy restart"
    fi
else
    fail "'${NET_NAME}' does not exist" "run: codew-proxy start"
fi

# ── 4. egress proxy ─────────────────────────────────────────────────────────
section "Egress proxy"
if podman container exists "$PROXY_CONTAINER" 2>/dev/null; then
    RUNNING="$(podman inspect -f '{{.State.Running}}' "$PROXY_CONTAINER" 2>/dev/null || true)"
    if [ "$RUNNING" = "true" ]; then
        pass "'${PROXY_CONTAINER}' is running"
    else
        fail "'${PROXY_CONTAINER}' exists but is stopped" "run: codew-proxy start"
    fi
else
    fail "'${PROXY_CONTAINER}' does not exist" "run: codew-proxy start"
fi

if [ -f "$CA_CERT" ]; then
    pass "proxy CA certificate present"
else
    fail "proxy CA certificate missing at ${CA_CERT}" "run: codew-proxy restart"
fi

# ── 5. allowlist and credentials ────────────────────────────────────────────
section "Allowlist and credentials"

# Provider host must be an active allowlist entry (comments/URL scheme ignored).
# The main allowlist and the private allowlist.d/*.txt overlays are merged the
# same way the generated addon merges them.
allowlist_stream() {
    [ -f "$ALLOWLIST" ] && cat "$ALLOWLIST"
    if [ -d "$ALLOWLIST_DIR" ]; then
        local f
        for f in "$ALLOWLIST_DIR"/*.txt; do
            [ -f "$f" ] || continue
            case "${f##*/}" in .*) continue ;; esac
            cat "$f"
        done
    fi
    return 0
}

allowlist_has() {
    allowlist_stream | awk -v host="$1" '
        { sub(/#.*/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); sub(/^https?:\/\//, ""); sub(/\/$/, "") }
        tolower($0) == host { found = 1 }
        END { exit !found }
    '
}

# A populated key line in the proxy secrets; tests only the key's presence.
secret_has() {
    [ -f "$SECRETS" ] && grep -qE "^[[:space:]]*${1}[[:space:]]*=[[:space:]]*..*" "$SECRETS"
}

COUNT="$(allowlist_stream | awk '!/^[[:space:]]*(#|$)/ { n++ } END { print n + 0 }')"
if [ "${COUNT:-0}" -gt 0 ]; then
    note "${COUNT} active allowlist entr(y/ies)"
else
    fail "allowlist missing or empty at ${ALLOWLIST}" "run: codew-proxy start"
fi

if [ -f "$SECRETS" ]; then
    PERM="$(stat -c '%a' "$SECRETS" 2>/dev/null || echo '')"
    case "$PERM" in
        600 | 400) pass "secrets.env is ${PERM}" ;;
        *) fail "secrets.env is ${PERM:-unknown}, expected 600" "run: chmod 600 ${SECRETS}" ;;
    esac
else
    fail "secrets.env missing at ${SECRETS}" "cp samples/proxy/secrets.env.sample ${SECRETS} && chmod 600 ${SECRETS}"
fi

PROVIDERS=0

if secret_has DEEPSEEK_API_KEY; then
    pass "DEEPSEEK_API_KEY is populated in secrets.env"
    PROVIDERS=$((PROVIDERS + 1))
    if allowlist_has api.deepseek.com; then
        pass "allowlist names api.deepseek.com"
    else
        fail "allowlist does not contain api.deepseek.com" "the agent has no route to the DeepSeek API"
    fi
fi

if secret_has DASHSCOPE_API_KEY; then
    pass "DASHSCOPE_API_KEY is populated in secrets.env"
    PROVIDERS=$((PROVIDERS + 1))
    if allowlist_has dashscope-intl.aliyuncs.com || allowlist_has dashscope.aliyuncs.com; then
        pass "allowlist names a DashScope endpoint"
    else
        fail "allowlist does not contain dashscope-intl.aliyuncs.com" "the agent has no route to the DashScope API"
    fi
fi

if secret_has GEMINI_API_KEY || secret_has GOOGLE_API_KEY; then
    pass "GEMINI_API_KEY is populated in secrets.env"
    PROVIDERS=$((PROVIDERS + 1))
    if allowlist_has generativelanguage.googleapis.com; then
        pass "allowlist names generativelanguage.googleapis.com"
    else
        fail "allowlist does not contain generativelanguage.googleapis.com" "the agent has no route to the Gemini API"
    fi
fi

if secret_has AZURE_DEVOPS_PAT; then
    pass "AZURE_DEVOPS_PAT is populated in secrets.env"
    if allowlist_has dev.azure.com || allowlist_has '*.dev.azure.com'; then
        pass "allowlist names Azure DevOps"
    else
        fail "allowlist does not contain dev.azure.com" "the agent has no route to Azure DevOps"
    fi
fi

if [ "$PROVIDERS" -eq 0 ] && [ -f "$SECRETS" ]; then
    fail "no provider API key is populated in secrets.env" \
        "set at least one of DEEPSEEK_API_KEY, DASHSCOPE_API_KEY, GEMINI_API_KEY"
fi

# ── 6. version pin ──────────────────────────────────────────────────────────
section "Version pin"
VERSION="$(
    CW_CONFIG_DIR="$CW_CONFIG_DIR" bash -c '
        . "$1" >/dev/null 2>&1 || exit 0
        printf "%s" "${CODEWHALE_VERSION:-}"
    ' _ "${SCRIPT_DIR}/profile.sh" 2>/dev/null
)"
if [ -n "$VERSION" ]; then
    IMAGE="local/codewhale:v${VERSION}-hardened"
    pass "active version ${VERSION}"
    note "image ${IMAGE}"
else
    IMAGE=""
    skip "version pin (no profile in ${CW_CONFIG_DIR})"
fi

# ── 7. optional live contract ───────────────────────────────────────────────
section "Live contract (--full)"
LIVE_RAN=0
if [ "$FULL" -eq 0 ]; then
    skip "end-to-end check NOT RUN — untested, not a failure (pass --full to run it)"
elif [ -z "$IMAGE" ]; then
    skip "end-to-end check NOT RUN — untested (no image resolved)"
elif [ "$FAIL" -gt 0 ]; then
    skip "end-to-end check NOT RUN — untested (earlier checks failed)"
else
    LIVE_RAN=1
    if ! podman image inspect "$IMAGE" >/dev/null 2>&1; then
        fail "image ${IMAGE} is not available" "build it with: bin/build.sh"
    else
        OUT="$(podman run --rm --userns=keep-id --cap-drop=ALL \
            --security-opt=no-new-privileges --read-only \
            --tmpfs /tmp:rw,noexec,nosuid,size=64m \
            --entrypoint sh \
            --network="$NET_NAME" -v "${PWD}:/workspace:Z" -w /workspace \
            "$IMAGE" -c 'echo ALIVE=1; cat /proc/net/route' 2>&1)"

        if printf '%s' "$OUT" | grep -q 'ALIVE=1'; then
            pass "hardened container starts on '${NET_NAME}'"
            # A default route (destination 00000000 with a gateway) would mean
            # the agent can reach the internet without the proxy.
            if printf '%s' "$OUT" | awk 'NR>1 && $2=="00000000" {found=1} END {exit !found}'; then
                fail "container has a default route on the isolated network" \
                    "egress bypasses the proxy; check that the network is internal"
            else
                pass "container has no default route (egress must go via the proxy)"
            fi
        else
            fail "hardened container did not start" "$(printf '%s' "$OUT" | head -n 3 | tr '\n' ' ')"
        fi
    fi
fi

# ── summary ─────────────────────────────────────────────────────────────────
printf '\n%s passed, %s failed, %s skipped\n' "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -gt 0 ]; then
    printf 'preflight: NOT ready\n'
    exit 1
fi
if [ "$LIVE_RAN" -eq 1 ]; then
    printf 'preflight: ready\n'
else
    printf 'preflight: ready (static checks only; live contract untested — run with --full)\n'
fi
exit 0
