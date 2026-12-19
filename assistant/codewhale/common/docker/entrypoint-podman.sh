#!/bin/sh
set -eu

# Podman entrypoint. Unlike entrypoint-docker.sh, this does NOT apply iptables,
# remap UIDs, write sudoers, or drop capabilities: the podman tree applies its
# hardening at run time in bin/codew-safe (--userns=keep-id, --cap-drop=ALL,
# --read-only, the internal network and the egress proxy). It only routes the
# command to a shell or the CodeWhale runtime, matching the routing half of the
# Docker entrypoint so the same image works on the 0.8.x/0.9.x and 0.10.x lines.

if [ "$#" -gt 0 ] && { [ "$1" = "sh" ] || [ "$1" = "bash" ] || [ -x "$1" ]; }; then
    exec "$@"
fi

# 0.8.x / 0.9.x ship a dispatcher plus `codewhale-tui`; 0.10.x ships the runtime
# as `codewhale` and `codew` with no `codewhale-tui` at all. Pick the first name
# that exists so one entrypoint serves both lines.
for runtime in codewhale-tui codewhale codew; do
    if command -v "$runtime" >/dev/null 2>&1; then
        exec "$runtime" "$@"
    fi
done

echo "FATAL: no CodeWhale runtime in PATH (tried codewhale-tui, codewhale, codew)" >&2
exit 1
