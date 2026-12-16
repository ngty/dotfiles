#!/bin/sh
set -eu

# NOTE: everything in this file is container-OS level (iptables, sudoers, UID
# remap, exec chain). None of it depends on the CodeWhale version, so it behaves
# identically on the 0.8.x and 0.10.x lines.

# 1. Block outbound access to private network spaces
iptables -A OUTPUT -d 10.0.0.0/8 -j DROP 2>/dev/null || true
iptables -A OUTPUT -d 172.16.0.0/12 -j DROP 2>/dev/null || true
iptables -A OUTPUT -d 192.168.0.0/16 -j DROP 2>/dev/null || true
iptables -A OUTPUT -d 169.254.169.254/32 -j DROP 2>/dev/null || true

# 1a. Fail closed. The four rules above swallow errors so that re-running the
# entrypoint never aborts the boot, which means a missing NET_ADMIN or an
# iptables failure would silently start the container unhardened. Verify the
# rules landed and refuse to continue if they did not.
IPV4_BLOCKS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.169.254/32"
for net in $IPV4_BLOCKS; do
    if ! iptables -C OUTPUT -d "$net" -j DROP 2>/dev/null; then
        echo "FATAL: iptables DROP for ${net} is missing - refusing to start unhardened" >&2
        echo "       the container needs --cap-add=NET_ADMIN (see bin/run.sh)" >&2
        exit 1
    fi
done

# 1b. The same blocks for IPv6. ULA (fc00::/7), link-local (fe80::/10) and the
# IPv4-mapped forms of the ranges above. Without these the IPv4 rules are
# bypassed on any IPv6-capable network. Skipped when the kernel has no IPv6 at
# all, which is the only case where there is nothing to block.
if [ -f /proc/net/if_inet6 ]; then
    IPV6_BLOCKS="fc00::/7 fe80::/10 ::ffff:10.0.0.0/104 ::ffff:172.16.0.0/108 ::ffff:192.168.0.0/112"
    for net in $IPV6_BLOCKS; do
        ip6tables -A OUTPUT -d "$net" -j DROP 2>/dev/null || true
    done
    for net in $IPV6_BLOCKS; do
        if ! ip6tables -C OUTPUT -d "$net" -j DROP 2>/dev/null; then
            echo "FATAL: ip6tables DROP for ${net} is missing - refusing to start unhardened" >&2
            echo "       install the iptables package, or disable IPv6 with" >&2
            echo "       --sysctl net.ipv6.conf.all.disable_ipv6=1" >&2
            exit 1
        fi
    done
fi

# 2. Match the container user's ID with the host directory owner ID
HOST_UID=$(stat -c '%u' /workspace)
HOST_GID=$(stat -c '%g' /workspace)

# 2a. Refuse a root-owned workspace *when container root is host root*. The remap
# below would otherwise set `codewhale` to uid 0, so the agent would run as root
# while every message still calls it non-root.
# Under rootless Docker (and daemon `--userns-remap`) /proc/self/uid_map maps
# container uid 0 to an unprivileged host uid, and bind mounts of your own files
# appear as uid 0 inside — there, remapping codewhale to 0 is exactly right.
# Only the initial user namespace makes uid 0 mean real root.
ROOT_HOST_UID=""
if [ -r /proc/self/uid_map ]; then
    # First line is "<inside> <outside> <count>"; `read` collapses the padding
    # the kernel writes between fields.
    read -r _root_inside ROOT_HOST_UID _root_rest < /proc/self/uid_map || true
fi
if [ "$HOST_UID" -eq 0 ]; then
    case "${ROOT_HOST_UID:-unmapped}" in
        0 | unmapped)
            echo "FATAL: /workspace is owned by root (uid 0) - refusing to start" >&2
            echo "       container root maps to host root here, so the agent would run as root;" >&2
            echo "       chown the workspace to the user that launches the container" >&2
            exit 1
            ;;
        *)
            echo "hardened-entrypoint: /workspace reads as uid 0 inside this user namespace" >&2
            echo "hardened-entrypoint: container root maps to host uid ${ROOT_HOST_UID}; continuing" >&2
            ;;
    esac
fi

# Remap the container's codewhale user to match your host terminal user context
usermod -o -u "$HOST_UID" codewhale >/dev/null 2>&1 || true
groupmod -o -g "$HOST_GID" codewhale >/dev/null 2>&1 || true

# Allow passwordless sudo for the codewhale user (prevents sudo from hanging on password prompts).
# Kept broad on purpose: session tool scripts install packages with
# `sudo apt-get`, `sudo install`, `sudo tar`, `sudo ln`, which is effectively
# root anyway, so a command allowlist would add breakage without a boundary.
# The capability drop in step 4a is what keeps root from touching the firewall.
echo "codewhale ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/codewhale
chmod 440 /etc/sudoers.d/codewhale

# 3. CRITICAL: Force fix the internal state volume permissions
# This ensures that no matter what UID the volume initialized with, 
# your dynamically remapped user owns it completely.
chown -R codewhale:codewhale /home/codewhale/.codewhale

# 3a. The same for the legacy state dir, which the 0.10.x image also creates (0700,
# owned by the build-time uid). Without this the read-fallback is unreadable
# after a remap. Guarded because older images may not create it.
if [ -d /home/codewhale/.deepseek ]; then
    chown -R codewhale:codewhale /home/codewhale/.deepseek
fi

# 3b. Symlink /tmp/session.d → the mounted session tools directory for convenience
if [ -n "${CODEWHALE_TOOLS_DIR:-}" ] && [ -d "$CODEWHALE_TOOLS_DIR" ]; then
    ln -sfn "$CODEWHALE_TOOLS_DIR" /tmp/session.d
fi

# 4a. Drop CAP_NET_ADMIN from the inherited capability set before the agent
# starts. Steps 2 and 4 hand the agent root via sudo, and root could otherwise
# flush the firewall from steps 1/1b. Once the capability is gone from the
# bounding set it cannot be regained through sudo or a setuid binary, so the
# egress rules hold for the life of the container. Package installs and tool
# scripts are unaffected - they need no NET_ADMIN.
# Falls back to plain gosu when setpriv is missing or too old to understand the
# flag, so an unusual base image still boots.
run_as_agent() {
    if command -v setpriv >/dev/null 2>&1 \
        && setpriv --bounding-set=-net_admin -- true 2>/dev/null; then
        exec setpriv --bounding-set=-net_admin -- gosu codewhale "$@"
    fi
    echo "hardened-entrypoint: WARNING: setpriv unusable; CAP_NET_ADMIN stays inherited" >&2
    exec gosu codewhale "$@"
}

# 4. Handle Executable Routing
# If the first argument passed in is an executable shell or command, run it directly.
# Otherwise, launch the CodeWhale runtime.
if [ "$#" -gt 0 ] && { [ "$1" = "sh" ] || [ "$1" = "bash" ] || [ -x "$1" ]; }; then
    run_as_agent "$@"
else
    # The runtime's name differs per line: 0.8.x / 0.9.x ship a dispatcher plus
    # `codewhale-tui`, while 0.10.x ships one runtime as `codewhale` and `codew`
    # with no `codewhale-tui` in the image at all. Pick the first name that
    # exists so this entrypoint serves both lines unchanged.
    for runtime in codewhale-tui codewhale codew; do
        if command -v "$runtime" >/dev/null 2>&1; then
            run_as_agent "$runtime" "$@"
        fi
    done
    echo "FATAL: no CodeWhale runtime in PATH (tried codewhale-tui, codewhale, codew)" >&2
    exit 1
fi
