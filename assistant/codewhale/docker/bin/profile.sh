# shellcheck shell=sh
# Resolve and source the active version-line profile.
#
# Sourced by bin/run.sh, bin/build.sh and scripts/codewhale after they read
# ~/.config/codewhale/docker/env. That file only *declares* which line is active
# (CODEWHALE_ENV_PROFILE); loading the pin happens here so the data file stays
# data. scripts/codewhale exports CODEWHALE_ENV_PROFILE to pick another line.
#
# Sets CODEWHALE_VERSION, plus CODEWHALE_REGISTRY when the profile sets one.
# Exits non-zero when the selected profile has not been deployed.
#
# No-op when the caller already supplied a version (shell override), so
# `CODEWHALE_VERSION=0.10.5 ./bin/build.sh` works without any profile deployed.

if [ -n "${CODEWHALE_VERSION:-}" ]; then
    return 0
fi

CW_PROFILE="${CODEWHALE_ENV_PROFILE:-env-10}"
CW_PROFILE_FILE="${HOME}/.config/codewhale/docker/${CW_PROFILE}"

if [ -f "$CW_PROFILE_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CW_PROFILE_FILE"
else
    printf 'codewhale: profile not found: %s\n' "$CW_PROFILE_FILE" >&2
    printf 'codewhale: deploy it with: cp samples/docker/%s.sample %s\n' "$CW_PROFILE" "$CW_PROFILE_FILE" >&2
    exit 1
fi
