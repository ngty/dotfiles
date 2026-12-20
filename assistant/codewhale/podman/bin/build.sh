#!/usr/bin/env bash
# Build the podman image and prepare the runtime — separate from launching.
#
#   ./bin/build.sh                    # build local image + prepare proxy/network
#   ./bin/build.sh --pull             # pass --pull to podman build
#   ./bin/build.sh /path/to/project   # also pre-create that project's state volume
#
# The build context is the shared common/docker tree (podman/docker and
# docker/docker are symlinks to it). The image bundles both entrypoints; the
# podman launcher selects entrypoint-podman.sh at run time via
# CODEWHALE_CONTAINER_ENGINE=podman, so hardening stays run-time. bin/build.sh also
# starts/restarts the egress proxy (which creates the isolated network, seeds
# config files and regenerates addon.py) and creates the shared toolchain
# volume. bin/codew-safe then only launches the built image.
#
# Version comes from a profile (~/.config/codewhale/podman/env-<line>), selected
# with CODEWHALE_ENV_PROFILE (default env-10) or pinned directly:
#
#   CODEWHALE_VERSION=0.10.4 ./bin/build.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd -P)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

CW_CONFIG_DIR="${CODEWHALE_PODMAN_CONFIG:-${HOME}/.config/codewhale/podman}"
PROXY_CONFIG_DIR="${CODEWHALE_PROXY_CONFIG:-${HOME}/.config/codewhale/proxy}"
ENV_FILE="${CW_CONFIG_DIR}/env"

NET_NAME="codewhale-isolated-net"
PROXY_CONTAINER="codewhale-egress-proxy"
TOOLS_VOLUME="codewhale-tools"

# Capture a caller-provided version before the env file can overwrite it.
VERSION_OVERRIDE="${CODEWHALE_VERSION:-}"

usage() {
    cat <<'EOF'
usage: bin/build.sh [--pull] [WORKSPACE]

  Build the local podman image and prepare the runtime before launching:

    - build local/codewhale:v<VERSION>-hardened from common/docker
      (shared build context; podman/docker is a symlink to it)
    - start/restart the egress proxy and its isolated internal network
      (seeds proxy config files and regenerates addon.py)
    - create the shared codewhale-tools volume
    - if WORKSPACE is given, also create that project's state volume

  --pull is passed through to `podman build` to refresh the base image.

  Version comes from a profile (~/.config/codewhale/podman/env-<line>),
  selected with CODEWHALE_ENV_PROFILE (default env-10) or pinned directly:

    CODEWHALE_VERSION=0.10.4 ./bin/build.sh

  Then launch with scripts/codewhale or bin/codew-safe.
EOF
    exit "${1:-0}"
}

FORCE_PULL=0
WORKSPACE_ARG=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h | --help)
            usage 0
            ;;
        --pull)
            FORCE_PULL=1
            ;;
        -*)
            echo "❌ Error: unknown option '$1'" >&2
            usage 2
            ;;
        *)
            if [ -n "$WORKSPACE_ARG" ]; then
                echo "❌ Error: too many arguments (unexpected '$1')" >&2
                usage 2
            fi
            WORKSPACE_ARG="$1"
            ;;
    esac
    shift
done

# Load the optional base env (floor, default line, limits, provider URLs).
if [ -f "$ENV_FILE" ]; then
    # shellcheck disable=SC1090
    . "$ENV_FILE"
fi

# shellcheck source=bin/profile.sh
. "${SCRIPT_DIR}/profile.sh"

VERSION="${VERSION_OVERRIDE:-${CODEWHALE_VERSION:-}}"
if [ -z "$VERSION" ]; then
    echo "❌ Error: CODEWHALE_VERSION is not set (profile ${CW_CONFIG_DIR}/${CODEWHALE_ENV_PROFILE:-env-10})" >&2
    exit 1
fi

# Derive the upstream registry from the version, exactly as bin/codew-safe does.
VERSION_BARE="${VERSION#v}"
VERSION_MAJOR="${VERSION_BARE%%.*}"
VERSION_REST="${VERSION_BARE#*.}"
VERSION_MINOR="${VERSION_REST%%.*}"
case "${VERSION_MAJOR}:${VERSION_MINOR}" in
    *[!0-9:]* | :* | *:)
        echo "❌ Error: CODEWHALE_VERSION '${VERSION}' is not a numeric x.y.z version" >&2
        exit 1
        ;;
esac
if [ "$VERSION_MAJOR" -gt 0 ] || [ "$VERSION_MINOR" -ge 10 ]; then
    DERIVED_REGISTRY="ghcr.io/codewhale-hq/codewhale"
else
    DERIVED_REGISTRY="ghcr.io/hmbown/codewhale"
fi
REGISTRY="${CODEWHALE_REGISTRY:-$DERIVED_REGISTRY}"
IMAGE="local/codewhale:v${VERSION}-hardened"

# Warn — never block — when the selected line sits below the recorded floor.
if [ -n "${CODEWHALE_VULN_FLOOR:-}" ] && [ "$VERSION" != "${CODEWHALE_VULN_FLOOR#v}" ]; then
    if printf '%s\n%s\n' "${VERSION#v}" "${CODEWHALE_VULN_FLOOR#v}" | sort -V -C; then
        echo "⚠  ${VERSION} is below CODEWHALE_VULN_FLOOR (${CODEWHALE_VULN_FLOOR})" >&2
    fi
fi

if ! command -v podman >/dev/null 2>&1; then
    echo "❌ Error: podman is not installed" >&2
    exit 1
fi

# Validate an optional workspace path before creating anything for it.
WORKSPACE_DIR=""
if [ -n "$WORKSPACE_ARG" ]; then
    if [ ! -d "$WORKSPACE_ARG" ]; then
        echo "❌ Error: workspace directory not found: ${WORKSPACE_ARG}" >&2
        exit 1
    fi
    WORKSPACE_DIR="$(cd "$WORKSPACE_ARG" && pwd -P)"
    HOME_REAL="$(cd "$HOME" && pwd -P)"
    case "$WORKSPACE_DIR" in
        / | /etc | /usr | /var | /boot | /root)
            echo "❌ Error: refusing to prepare ${WORKSPACE_DIR} as the workspace" >&2
            exit 1
            ;;
    esac
    if [ "$WORKSPACE_DIR" = "$HOME_REAL" ] || [ "${HOME_REAL#"$WORKSPACE_DIR"/}" != "$HOME_REAL" ]; then
        echo "❌ Error: refusing to prepare ${WORKSPACE_DIR} as the workspace" >&2
        echo "   that path contains your home directory (SSH keys, proxy secrets)" >&2
        exit 1
    fi
fi

echo "ℹ  building ${IMAGE}" >&2

# 1. Build the local hardened image from the shared common/docker context.
#    podman/docker is a symlink to ../common/docker; resolve it so the build
#    context is unambiguous. The image bundles both entrypoints; the podman
#    launcher passes CODEWHALE_CONTAINER_ENGINE=podman at run time, so Docker's
#    iptables/UID-remap entrypoint is not used.
BUILD_CONTEXT="${CODEWHALE_BUILD_CONTEXT:-}"
if [ -z "$BUILD_CONTEXT" ]; then
    if [ ! -d "${PROJECT_ROOT}/docker" ]; then
        echo "❌ Error: shared build context not found at ${PROJECT_ROOT}/docker" >&2
        echo "   run build.sh from the podman checkout, or set CODEWHALE_BUILD_CONTEXT" >&2
        exit 1
    fi
    BUILD_CONTEXT="$(cd "${PROJECT_ROOT}/docker" && pwd -P)"
fi
BUILD_ARGS=(
    --build-arg "CODEWHALE_VERSION=${VERSION}"
    --build-arg "CODEWHALE_REGISTRY=${REGISTRY}"
    -t "$IMAGE"
)
if [ "$FORCE_PULL" -eq 1 ]; then
    BUILD_ARGS+=(--pull)
fi
podman build "${BUILD_ARGS[@]}" "$BUILD_CONTEXT"

# 2. Prepare the shared egress proxy and the isolated internal network.
#    codew-proxy's ensure_files seeds missing config files, regenerates addon.py
#    and ensure_network creates the internal network. A running proxy is
#    restarted so it loads the freshly generated addon.
if podman container exists "$PROXY_CONTAINER" 2>/dev/null; then
    "${SCRIPT_DIR}/codew-proxy" restart
else
    "${SCRIPT_DIR}/codew-proxy" start
fi

# 3. Shared user-space toolchain volume (~/.local). Per-project state volumes
#    are derived from the workspace path (and can be pre-created with WORKSPACE).
if podman volume exists "$TOOLS_VOLUME" 2>/dev/null; then
    echo "ℹ  volume present: ${TOOLS_VOLUME}" >&2
else
    podman volume create "$TOOLS_VOLUME" >/dev/null
    echo "ℹ  created volume: ${TOOLS_VOLUME}" >&2
fi

if [ -n "$WORKSPACE_DIR" ]; then
    PROJECT_HASH="$(printf '%s' "$WORKSPACE_DIR" | sha256sum | cut -c1-12)"
    VOLUME_NAME="codewhale-home-${PROJECT_HASH}"
    if podman volume exists "$VOLUME_NAME" 2>/dev/null; then
        echo "ℹ  volume present: ${VOLUME_NAME}" >&2
    else
        podman volume create "$VOLUME_NAME" >/dev/null
        echo "ℹ  created volume: ${VOLUME_NAME}" >&2
    fi
fi

echo "✅ build complete: ${IMAGE} on ${NET_NAME}; ready to launch" >&2
