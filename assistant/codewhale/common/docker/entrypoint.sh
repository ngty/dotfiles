#!/bin/sh
set -eu

# Entrypoint dispatcher. The image bundles two entrypoints:
#   entrypoint-docker.sh — iptables, UID remap, sudoers, capability drop
#   entrypoint-podman.sh — routing only; the podman launcher hardens the run
# CODEWHALE_CONTAINER_ENGINE selects one. Default is "docker" (the hardened
# entrypoint), so running the image without the variable never silently skips
# Docker's firewall/UID hardening. The launchers set it explicitly.
ENGINE="${CODEWHALE_CONTAINER_ENGINE:-docker}"
case "$ENGINE" in
    docker | podman) ;;
    *)
        echo "FATAL: unknown CODEWHALE_CONTAINER_ENGINE='${ENGINE}' (expected docker or podman)" >&2
        exit 1
        ;;
esac

ENTRYPOINT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
exec "${ENTRYPOINT_DIR}/entrypoint-${ENGINE}.sh" "$@"
