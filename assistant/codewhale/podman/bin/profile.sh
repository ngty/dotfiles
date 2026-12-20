# shellcheck shell=bash
# Resolve and source the active version-line profile for the podman tree.
#
# Sourced by bin/codew-safe and scripts/codewhale — never executed.
#
# Same contract as 0.8.x/bin/profile.sh, with one difference: the profile
# directory is the podman tree's own (~/.config/codewhale-podman), so the
# version pins here cannot drift with (or overwrite) the docker workspace's.
#
# Sets CODEWHALE_VERSION, plus CODEWHALE_REGISTRY when the profile sets one.
# No-op when the caller already supplied a version.

if [ -n "${CODEWHALE_VERSION:-}" ]; then
    return 0
fi

CW_PROFILE="${CODEWHALE_ENV_PROFILE:-env-10}"
CW_PROFILE_FILE="${CW_CONFIG_DIR}/${CW_PROFILE}"

if [ -f "$CW_PROFILE_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CW_PROFILE_FILE"
else
    printf 'codewhale-podman: profile not found: %s\n' "$CW_PROFILE_FILE" >&2
    printf 'codewhale-podman: deploy it with: cp samples/podman/%s.sample %s\n' "$CW_PROFILE" "$CW_PROFILE_FILE" >&2
    exit 1
fi
