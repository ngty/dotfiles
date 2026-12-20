#!/bin/sh
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
ENV_FILE="${HOME}/.config/codewhale/docker/env"

# Capture a caller-provided version override (e.g. CODEWHALE_VERSION=x.y.z ./bin/build.sh)
# before sourcing the env file, which would otherwise overwrite it.
VERSION_OVERRIDE="${CODEWHALE_VERSION:-}"
# Same treatment for the optional registry override (e.g. an internal mirror).
REGISTRY_OVERRIDE="${CODEWHALE_REGISTRY:-}"

if [ -f "$ENV_FILE" ]; then
    . "$ENV_FILE"
fi

# Load the active version profile — env names the line, the pin lives in it.
# No-op when CODEWHALE_VERSION was supplied explicitly.
. "${SCRIPT_DIR}/profile.sh"

# A shell-provided override wins over the env file's pinned value.
VERSION="${VERSION_OVERRIDE:-${CODEWHALE_VERSION:-}}"
if [ -z "$VERSION" ]; then
    echo "Error: CODEWHALE_VERSION is not set (set it in ${ENV_FILE} or export it)" >&2
    exit 1
fi

# Derive the upstream registry from the version. The v0.9 rebrand moved the
# published image: 0.8.x / 0.9.x live under ghcr.io/hmbown/codewhale, while
# 0.10.x exists only under ghcr.io/codewhale-hq/codewhale (each org 404s for
# the other's line). Deriving it here keeps rollback to an older line a
# one-line CODEWHALE_VERSION edit.
VERSION_BARE="${VERSION#v}"
VERSION_MAJOR="${VERSION_BARE%%.*}"
VERSION_REST="${VERSION_BARE#*.}"
VERSION_MINOR="${VERSION_REST%%.*}"

case "${VERSION_MAJOR}:${VERSION_MINOR}" in
    *[!0-9:]* | :* | *:)
        echo "Error: CODEWHALE_VERSION '${VERSION}' is not a numeric x.y.z version" >&2
        exit 1
        ;;
esac

if [ "$VERSION_MAJOR" -gt 0 ] || [ "$VERSION_MINOR" -ge 10 ]; then
    DERIVED_REGISTRY="ghcr.io/codewhale-hq/codewhale"
else
    DERIVED_REGISTRY="ghcr.io/hmbown/codewhale"
fi

# Precedence: shell override > CODEWHALE_REGISTRY in the env file > derived.
# The override exists for internal mirrors; leaving it unset keeps rollback
# across the 0.9 / 0.10 boundary a one-line version edit.
CODEWHALE_REGISTRY="${REGISTRY_OVERRIDE:-${CODEWHALE_REGISTRY:-$DERIVED_REGISTRY}}"

IMAGE="local/codewhale:v${VERSION}-hardened"

if [ "${1:-}" = "-f" ]; then
    docker volume rm -f codewhale-home
fi
# Build context: docker/docker is a symlink to the shared common/docker tree.
BUILD_CONTEXT="$(cd "${SCRIPT_DIR}/../docker" && pwd -P)"
docker rmi "$IMAGE"
docker build \
    --build-arg CODEWHALE_VERSION="$VERSION" \
    --build-arg CODEWHALE_REGISTRY="$CODEWHALE_REGISTRY" \
    -t "$IMAGE" "$BUILD_CONTEXT"
