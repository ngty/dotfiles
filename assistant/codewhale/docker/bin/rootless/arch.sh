#!/usr/bin/env bash
# Set up rootless Docker on Arch Linux.
#
# This intentionally diverges from Docker's upstream instructions: on Arch the
# rootless extras are AUR-only (`docker-rootless-extras`) and ship systemd *user*
# units instead of `dockerd-rootless-setuptool.sh`. So there is no setuptool step
# here — enable the user socket and create the context yourself.
#
#   bin/rootless/arch.sh            # check only; prints what is missing
#   bin/rootless/arch.sh --apply    # execute the printed steps
#
# Rootful Docker is left alone: the rootless daemon runs as you, on its own
# socket, and both can coexist.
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
            echo "arch.sh: unknown argument '$arg'" >&2
            exit 2
            ;;
    esac
done

# shellcheck source=bin/rootless/_common.sh
. "${SCRIPT_DIR}/_common.sh"

printf '\nArch Linux — rootless Docker\n\n'

if [ "$(distro_id)" != "arch" ]; then
    printf '  %sFAIL%s this host reports %s, not arch\n' "$C_FAIL" "$C_OFF" "$(distro_id)"
    printf '         use bin/rootless/ubuntu-wsl.sh on Ubuntu / WSL\n'
    exit 1
fi

step "Prerequisites"
if have docker; then
    ok "docker present"
else
    bad "docker missing"
    hint "sudo pacman -S docker"
fi

if have newuidmap && have newgidmap; then
    ok "newuidmap/newgidmap present (core/shadow)"
else
    bad "newuidmap/newgidmap missing"
    hint "sudo pacman -S shadow"
fi

if have rootlesskit; then
    ok "rootlesskit present"
else
    bad "rootlesskit missing"
    hint "sudo pacman -S rootlesskit"
fi

if userns_ok; then
    ok "unprivileged user namespaces enabled"
else
    bad "unprivileged user namespaces disabled"
    hint "echo 1 | sudo tee /proc/sys/kernel/unprivileged_userns_clone"
    hint "make it persistent in /etc/sysctl.d/ (Arch's linux, linux-lts and linux-zen enable it by default)"
fi

if subid_ok; then
    ok "subordinate IDs: $(subid_state)"
else
    bad "no 65536-long subordinate range: $(subid_state)"
    grant_subids
fi

step "Rootless extras (AUR)"
if have dockerd-rootless.sh; then
    ok "docker-rootless-extras present"
else
    bad "docker-rootless-extras not installed"
    if have paru; then
        run paru -S --needed docker-rootless-extras
    elif have yay; then
        run yay -S --needed docker-rootless-extras
    else
        hint "install an AUR helper (paru/yay), or build docker-rootless-extras manually"
    fi
fi

step "User units"
if systemctl --user list-unit-files docker.socket >/dev/null 2>&1; then
    run systemctl --user enable --now docker.socket
else
    bad "docker.socket user unit not found"
    hint "it ships with docker-rootless-extras; install that first"
fi
hint "recommended: loginctl enable-linger $(id -un)  — starts the socket without an interactive login"
run loginctl enable-linger "$(id -un)"

step "Client context"
SOCK="unix:///run/user/$(id -u)/docker.sock"
if docker_context_exists rootless; then
    ok "context 'rootless' already exists"
else
    run docker context create rootless --description "Rootless mode" --docker "host=${SOCK}"
fi
run docker context use rootless

step "Verify"
if [ "$APPLY" -eq 1 ]; then
    verify_rootless || true
    print_docker_host
else
    hint "run with --apply to execute, then: docker info --format '{{.SecurityOptions}}'"
fi

summary
