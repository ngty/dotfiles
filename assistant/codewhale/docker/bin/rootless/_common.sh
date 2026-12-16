# shellcheck shell=bash
# Shared helpers for the bin/rootless/* setup snippets. Sourced, never executed.
#
# Every snippet is check-first: it prints the commands it would run and exits
# non-zero when something is missing. Pass --apply to execute them. Nothing here
# touches the rootful daemon; rootful and rootless can coexist.
#
# OS_RELEASE / FORCE_WSL exist so the snippets can be exercised against fixture
# files instead of the host they happen to run on.

APPLY="${APPLY:-0}"
FAILS=0

# Colour only on a terminal, so `| tee out/rootless.log` stays clean.
if [ -t 1 ]; then
    C_OK=$'\033[32m'
    C_WARN=$'\033[33m'
    C_FAIL=$'\033[31m'
    C_STEP=$'\033[36m'
    C_OFF=$'\033[0m'
else
    C_OK="" C_WARN="" C_FAIL="" C_STEP="" C_OFF=""
fi

have() { command -v "$1" >/dev/null 2>&1; }

ok() { printf '  %sOK%s   %s\n' "$C_OK" "$C_OFF" "$1"; }
warn() { printf '  %sWARN%s %s\n' "$C_WARN" "$C_OFF" "$1"; }
bad() {
    printf '  %sFAIL%s %s\n' "$C_FAIL" "$C_OFF" "$1"
    FAILS=$((FAILS + 1))
}
hint() { printf '         %s\n' "$1"; }
step() { printf '  %s-->%s  %s\n' "$C_STEP" "$C_OFF" "$1"; }

# run CMD... — execute when --apply was passed, otherwise print for review.
# Arguments containing spaces are quoted in the displayed form so the printed
# command stays copy-pasteable.
run() {
    local display="" arg
    for arg in "$@"; do
        case "$arg" in
            *" "*) display="${display}\"${arg}\" " ;;
            *) display="${display}${arg} " ;;
        esac
    done
    display="${display% }"
    if [ "$APPLY" -eq 1 ]; then
        printf '  %s$%s %s\n' "$C_STEP" "$C_OFF" "$display"
        "$@" || {
            bad "command failed: ${display}"
            return 1
        }
    else
        printf '  %s %s %s\n' "$C_STEP" "$C_OFF" "$display"
    fi
}

os_release_get() {
    local key="$1" file="${OS_RELEASE:-/etc/os-release}"
    [ -r "$file" ] || return 0
    sed -n "s/^${key}=//p" "$file" | tr -d '"' | head -n 1
}

distro_id() { os_release_get ID; }

in_wsl() {
    [ "${FORCE_WSL:-0}" = "1" ] && return 0
    grep -qi microsoft /proc/version 2>/dev/null
}

# Unprivileged user namespaces are what rootless mode is built on.
userns_ok() {
    local v
    v="$(cat /proc/sys/kernel/unprivileged_userns_clone 2>/dev/null || echo 1)"
    [ "$v" = "1" ]
}

subid_state() {
    local user u g
    user="$(id -un)"
    u="$(awk -F: -v x="$user" '$1 == x { print $2 ":" $3 }' /etc/subuid 2>/dev/null | head -n 1)"
    g="$(awk -F: -v x="$user" '$1 == x { print $2 ":" $3 }' /etc/subgid 2>/dev/null | head -n 1)"
    printf 'subuid=%s subgid=%s' "${u:-absent}" "${g:-absent}"
}

subid_ok() {
    local user
    user="$(id -un)"
    awk -F: -v x="$user" '$1 == x && $3 >= 65536 { found = 1 } END { exit !found }' \
        /etc/subuid /etc/subgid 2>/dev/null
}

# Rootless needs its own subordinate range. `usermod` is idempotent for this.
grant_subids() {
    printf '  %s %s %s\n' "$C_STEP" "$C_OFF" \
        "sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $(id -un)"
    printf '  %s %s %s\n' "$C_STEP" "$C_OFF" \
        "# or append '$(id -un):100000:65536' to /etc/subuid and /etc/subgid"
}

docker_context_exists() {
    docker context ls -q 2>/dev/null | grep -qx "$1"
}

verify_rootless() {
    local opts
    opts="$(docker info --format '{{.SecurityOptions}}' 2>/dev/null || true)"
    case "$opts" in
        *rootless*)
            ok "daemon reports name=rootless"
            return 0
            ;;
        *)
            bad "daemon is not rootless (SecurityOptions: ${opts:-none})"
            return 1
            ;;
    esac
}

# What bin/run.sh and bin/build.sh need — contexts are only a convenience.
print_docker_host() {
    printf '\n%s\n' "scripts point at the daemon through the environment:"
    printf '  export DOCKER_HOST="unix://%s/docker.sock"\n' "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    printf '  %s\n' "./bin/preflight.sh --full      # verifies it end to end"
}

summary() {
    printf '\n'
    if [ "$FAILS" -gt 0 ]; then
        printf '%s item(s) still need attention%s\n' "$FAILS" \
            "$([ "$APPLY" -eq 1 ] && printf '' || printf ' — re-run with --apply to execute the printed commands')"
        return 1
    fi
    printf 'all checks passed\n'
    return 0
}
