#!/usr/bin/env bash
# Set up rootless Docker on Ubuntu, including Ubuntu under WSL2.
#
# Uses Docker's upstream path here: `docker-ce-rootless-extras` provides
# `dockerd-rootless-setuptool.sh`, which creates the user units and the
# `rootless` context for you.
#
#   bin/rootless/ubuntu-wsl.sh            # check only; prints what is missing
#   bin/rootless/ubuntu-wsl.sh --apply    # execute the printed steps
#
# WSL needs systemd enabled first (see /etc/wsl.conf below); without a user
# systemd session the setuptool cannot install its units.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd -P)"
APPLY=0
for arg in "$@"; do
    case "$arg" in
        --apply) APPLY=1 ;;
        -h | --help)
            sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "ubuntu-wsl.sh: unknown argument '$arg'" >&2
            exit 2
            ;;
    esac
done

# shellcheck source=bin/rootless/_common.sh
. "${SCRIPT_DIR}/_common.sh"

printf '\nUbuntu / WSL — rootless Docker\n\n'

DISTRO="$(distro_id)"
case "$DISTRO" in
    ubuntu | debian) ;;
    *)
        printf '  %sFAIL%s this host reports %s, not ubuntu/debian\n' "$C_FAIL" "$C_OFF" "${DISTRO:-unknown}"
        printf '         use bin/rootless/arch.sh on Arch Linux\n'
        exit 1
        ;;
esac

step "Environment"
if in_wsl; then
    ok "running under WSL"
else
    warn "not detected as WSL — continuing (this snippet works on plain Ubuntu too)"
fi

# systemd user session: the setuptool installs systemd --user units.
if systemctl --user is-system-running 2>/dev/null | grep -qE 'running|degraded'; then
    ok "systemd user session available"
else
    bad "no systemd user session"
    if in_wsl; then
        hint "enable systemd in WSL — add to /etc/wsl.conf:"
        hint "    [boot]"
        hint "    systemd=true"
        hint "then from Windows: wsl --shutdown   (restart WSL for it to take effect)"
    else
        hint "systemd must be PID 1 with a reachable user manager"
    fi
fi

step "Prerequisites"
if have newuidmap && have newgidmap; then
    ok "newuidmap/newgidmap present (uidmap)"
else
    bad "newuidmap/newgidmap missing"
fi

if userns_ok; then
    ok "unprivileged user namespaces enabled"
else
    bad "unprivileged user namespaces disabled"
    hint "sudo sysctl -w kernel.unprivileged_userns_clone=1"
fi

if subid_ok; then
    ok "subordinate IDs: $(subid_state)"
else
    bad "no 65536-long subordinate range: $(subid_state)"
    grant_subids
fi

step "Packages"
NEED=()
for pair in newuidmap:uidmap slirp4netns:slirp4netns fuse-overlayfs:fuse-overlayfs; do
    BIN="${pair%%:*}"
    PKG="${pair##*:}"
    have "$BIN" || NEED+=("$PKG")
done
if [ "${#NEED[@]}" -gt 0 ]; then
    bad "missing: ${NEED[*]}"
    run sudo apt-get install -y --no-install-recommends "${NEED[@]}" dbus-user-session
else
    ok "uidmap, slirp4netns and fuse-overlayfs present"
fi

step "Rootless extras"
if have dockerd-rootless-setuptool.sh; then
    ok "dockerd-rootless-setuptool.sh present"
else
    bad "dockerd-rootless-setuptool.sh missing"
    if [ -f /etc/apt/sources.list.d/docker.list ]; then
        run sudo apt-get install -y docker-ce-rootless-extras
    else
        hint "Docker's apt repository is not configured. Either add it"
        hint "(https://docs.docker.com/engine/install/ubuntu/) or install"
        hint "docker-ce-rootless-extras from it once available:"
        hint "  sudo apt-get install -y docker-ce-rootless-extras"
    fi
fi

step "Daemon and context"
if have dockerd-rootless-setuptool.sh; then
    run dockerd-rootless-setuptool.sh install
    if docker_context_exists rootless; then
        run docker context use rootless
    else
        hint "setuptool creates a 'rootless' context; if it did not, create it with:"
        hint "  docker context create rootless --docker host=unix:///run/user/$(id -u)/docker.sock"
    fi
else
    hint "skipped — install docker-ce-rootless-extras first (it provides the setuptool)"
fi

step "Verify"
if [ "$APPLY" -eq 1 ]; then
    verify_rootless || true
    print_docker_host
    if in_wsl; then
        printf '\n%s\n' "WSL note: confirm in-container iptables still works —"
        printf '  %s\n' "./bin/preflight.sh --full"
        printf '%s\n' "If it reports the capability problem, the egress rules have to be applied"
        printf '%s\n' "on the Windows/host side instead of inside the container."
    fi
else
    hint "run with --apply to execute, then: docker info --format '{{.SecurityOptions}}'"
fi

summary
