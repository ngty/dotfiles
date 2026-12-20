#!/usr/bin/env bash
# ==============================================================================
# CodeWhale Consolidated Hardened Workspace Runner (version from the env-<line> profile)
# Loads environment keys, mounts physical PWD, and applies network drop logic.
# ==============================================================================
set -euo pipefail

# 1. Load Local Credentials
ENV_FILE="${HOME}/.config/codewhale/docker/env"
# Capture a caller-provided version override (e.g. CODEWHALE_VERSION=x.y.z) before
# sourcing the env file, which would otherwise overwrite it.
VERSION_OVERRIDE="${CODEWHALE_VERSION:-}"

if [[ -f "$ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$ENV_FILE"
else
    echo "❌ Error: config file not found at ${ENV_FILE}" >&2
    exit 1
fi

# 1a. Require at least one provider credential. The runtime picks the provider
#     itself (saved config, else its default) and `/provider` switches in-session;
#     every key present in the env file is forwarded, so any configured provider
#     is reachable without relaunching.
#
#     CODEWHALE_PROVIDER is ignored on purpose: this workspace has one launch
#     path (scripts/codewhale), and a stray export in a shell rc must not pin the
#     starting provider behind the session's back.
if [[ -n "${CODEWHALE_PROVIDER:-}" ]]; then
    echo "⚠  ignoring CODEWHALE_PROVIDER=${CODEWHALE_PROVIDER} from the environment" >&2
    echo "   the provider is chosen in-session with /provider (or the saved config)" >&2
    unset CODEWHALE_PROVIDER
fi

# Report only which credentials exist — never the values.
AVAILABLE=()
if [[ -n "${DEEPSEEK_API_KEY:-}" ]]; then
    AVAILABLE+=(deepseek)
fi
if [[ -n "${DASHSCOPE_API_KEY:-}" ]]; then
    AVAILABLE+=(openai/anthropic)
fi
if [[ -n "${GEMINI_API_KEY:-${GOOGLE_API_KEY:-}}" ]]; then
    AVAILABLE+=(google)
fi
if [[ ${#AVAILABLE[@]} -eq 0 ]]; then
    echo "❌ Error: none of DEEPSEEK_API_KEY, DASHSCOPE_API_KEY, GEMINI_API_KEY is set in ${ENV_FILE}" >&2
    echo "   set the key for at least one provider; see samples/docker/env.sample" >&2
    exit 1
fi
echo "ℹ  credentials forwarded for in-session switching: ${AVAILABLE[*]}" >&2

# 2. Resolve project root (follows symlinks, e.g. ~/bin/codewhale → scripts/codewhale → bin/run.sh)
PROJECT_ROOT="$(dirname "$(dirname "$(readlink -f "$0")")")"

# 2a. Load the active version profile — env names the line, the pin lives in it.
# shellcheck source=bin/profile.sh
source "${PROJECT_ROOT}/bin/profile.sh"

# 2b. Resolve the CodeWhale version — shell override wins over the env file value.
VERSION="${VERSION_OVERRIDE:-${CODEWHALE_VERSION:-}}"
if [[ -z "$VERSION" ]]; then
    echo "❌ Error: CODEWHALE_VERSION is not set (set it in ${ENV_FILE} or export it)" >&2
    exit 1
fi
IMAGE="local/codewhale:v${VERSION}-hardened"

# 2c. Create per-session tools tracking directory (tools files created on-demand by the agent)
SESSION_DIR="session-$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "${PROJECT_ROOT}/sessions/${SESSION_DIR}"

# 3. Rename tmux window; the restore runs from the shared cleanup trap below.
original_window=""
if [[ -n "${TMUX:-}" ]]; then
    original_window=$(tmux display-message -p '#W')
    tmux rename-window "CWT"
fi

# 4. Parse workspace path and container command
#    -- separates workspace (before) from command (after).
#    run.sh                          → PWD, default command
#    run.sh -- bash                  → PWD, bash
#    run.sh /some/project            → /some/project, default command
#    run.sh /some/project -- bash    → /some/project, bash
workspace_args=()
cmd_args=()
split=false
for arg in "$@"; do
    if [[ "$split" == false && "$arg" == "--" ]]; then
        split=true
        continue
    fi
    if [[ "$split" == false ]]; then
        workspace_args+=("$arg")
    else
        cmd_args+=("$arg")
    fi
done

if [[ ${#workspace_args[@]} -gt 0 ]]; then
    TARGET_DIR=$(cd "${workspace_args[0]}" && pwd -P)
else
    TARGET_DIR=$(pwd -P)
fi
if [[ ! -d "$TARGET_DIR" ]]; then
    echo "❌ Error: Could not reliably evaluate working directory." >&2
    exit 1
fi

# 4a. Refuse to bind-mount the home directory (or anything containing it) as the
# workspace. Launching from ~ would otherwise hand the agent ~/.ssh and
# ~/.config/codewhale/docker/env — the real API keys — read-write.
HOME_REAL=$(cd "$HOME" && pwd -P)
if [[ "$TARGET_DIR" == "/" ]] || [[ "$HOME_REAL" == "$TARGET_DIR" ]] || [[ "$HOME_REAL" == "$TARGET_DIR"/* ]]; then
    echo "❌ Error: refusing to use ${TARGET_DIR} as the workspace" >&2
    echo "   that path contains your home directory (SSH keys, ${ENV_FILE})" >&2
    echo "   point at a project instead: ./bin/run.sh /path/to/project" >&2
    exit 1
fi

# 4b. Protect git history. Every `.git` found under the workspace is bind-mounted
# read-only on top of itself — the top-level repo, nested/vendored repos, and
# worktree `.git` files alike — so commit/reset/gc/prune/reflog-expire and any ref
# or object write fail. Reads (status, log, diff, show) still work: git only
# needs write access for mutations, and a failed index refresh is non-fatal.
# A read-only bind mount cannot be remounted rw from inside the container: that
# needs CAP_SYS_ADMIN, which is not in the bounding set, so root via sudo cannot
# undo it either.
# Not covered: `git checkout` / `restore` / `clean` rewrite the *working tree*,
# which stays writable by design — they do not touch history.
GIT_MOUNT=()
GIT_COUNT=0
while IFS= read -r gitdir; do
    [[ -n "$gitdir" ]] || continue
    case "$gitdir" in
        *:*)
            echo "⚠  skipping ${gitdir} — a colon breaks Docker's mount spec" >&2
            continue
            ;;
    esac
    GIT_MOUNT+=(-v "${gitdir}:/workspace/${gitdir#"$TARGET_DIR"/}:ro")
    GIT_COUNT=$((GIT_COUNT + 1))
done < <(find "$TARGET_DIR" -name .git -prune -print 2>/dev/null)

if [[ "$GIT_COUNT" -gt 0 ]]; then
    echo "ℹ  ${GIT_COUNT} git dir(s) pinned read-only" >&2
else
    echo "ℹ  no .git under ${TARGET_DIR} — history protection not applicable" >&2
fi

# 5. Maintain State Infrastructure Volume
VOLUME_NAME="codewhale-home"
docker volume create "$VOLUME_NAME" >/dev/null

# 6. Pass secrets through a 0600 file instead of argv, so they do not appear in
#    `ps` output for the lifetime of the docker CLI. Removed by the trap below.
SECRETS_FILE=$(mktemp "${TMPDIR:-/tmp}/codewhale-env.XXXXXXXX")
chmod 600 "$SECRETS_FILE"
{
    if [[ -n "${DEEPSEEK_API_KEY:-}" ]]; then
        printf 'DEEPSEEK_API_KEY=%s\n' "$DEEPSEEK_API_KEY"
    fi
    if [[ -n "${DASHSCOPE_API_KEY:-}" ]]; then
        printf 'OPENAI_API_KEY=%s\n' "$DASHSCOPE_API_KEY"
        printf 'ANTHROPIC_API_KEY=%s\n' "$DASHSCOPE_API_KEY"
    fi
    GEMINI_KEY="${GEMINI_API_KEY:-${GOOGLE_API_KEY:-}}"
    if [[ -n "$GEMINI_KEY" ]]; then
        printf 'GEMINI_API_KEY=%s\n' "$GEMINI_KEY"
    fi
} >"$SECRETS_FILE"

cleanup() {
    rm -f "$SECRETS_FILE"
    if [[ -n "${TMUX:-}" ]]; then
        tmux rename-window "${original_window:-}" 2>/dev/null || true
        "${PROJECT_ROOT}/bin/consolidate-tools.sh" "${SESSION_DIR}" || true
    fi
}
trap cleanup EXIT

# 7. Fire the Containerized Terminal TUI Session
# --cap-add=NET_ADMIN grants permission to drop internal private subnet routing routes.
# --cap-drop=NET_RAW removes packet-crafting sockets, which nothing here uses.
# Limits bound the blast radius of a runaway command; override with env vars.
# --tmpfs /tmp keeps scratch writes off the container's writable layer.
CONTAINER_MEMORY="${CODEWHALE_MEMORY:-8g}"
CONTAINER_TMPFS="${CODEWHALE_TMPFS_SIZE:-1g}"

# Approval policy is per-line. 0.10.x defaults to `on-request`, which asks for
# every command; a profile can relax that. Forwarded only when set, so the 0.8
# line keeps whatever behaviour it has today.
#   auto   — auto-reviewer approves routine commands, still asks on risky ones
#   bypass — never asks (aliases: yolo, full-access, dontask, bypass-permissions)
#   never  — auto-deny instead of asking
# The sandbox is unaffected: DEEPSEEK_SANDBOX_MODE is pinned to workspace-write
# below and overrides the baseline that a relaxed approval mode would imply.
APPROVAL_ENV=()
if [[ -n "${CODEWHALE_APPROVAL_POLICY:-}" ]]; then
    APPROVAL_ENV=(-e "CODEWHALE_APPROVAL_POLICY=${CODEWHALE_APPROVAL_POLICY}")
fi

# Base URLs belong to the OpenAI/Anthropic-compatible routes. Pass them only
# when the profile defines them — an empty OPENAI_BASE_URL= must not shadow the
# built-in endpoint of a native provider such as `google`.
BASE_URL_ENV=()
if [[ -n "${DASHSCOPE_OPENAI_URL:-}" ]]; then
    BASE_URL_ENV+=(-e "OPENAI_BASE_URL=${DASHSCOPE_OPENAI_URL}")
fi
if [[ -n "${DASHSCOPE_ANTHROPIC_URL:-}" ]]; then
    BASE_URL_ENV+=(-e "ANTHROPIC_BASE_URL=${DASHSCOPE_ANTHROPIC_URL}")
fi

# Model pins. GOOGLE_MODEL is read only on the `google` route, so it is safe to
# keep set while a session switches to DeepSeek (verified on 0.10.4: under
# provider=deepseek it resolves deepseek-flash, model_source "provider default").
# DEEPSEEK_MODEL is deliberately not forwarded — it is not provider-scoped and
# would break a Google session.
MODEL_ENV=()
if [[ -n "${GOOGLE_MODEL:-}" ]]; then
    MODEL_ENV+=(-e "GOOGLE_MODEL=${GOOGLE_MODEL}")
fi

docker run --rm -it \
  --name "codewhale-session-$(date +%s)" \
  --network bridge \
  --init \
  --pids-limit 2048 \
  --memory "${CONTAINER_MEMORY}" \
  --memory-swap "${CONTAINER_MEMORY}" \
  --tmpfs "/tmp:rw,nosuid,size=${CONTAINER_TMPFS}" \
  --cap-add=NET_ADMIN \
  --cap-drop=NET_RAW \
  --env-file "$SECRETS_FILE" \
  "${BASE_URL_ENV[@]}" \
  "${MODEL_ENV[@]}" \
  -e DEEPSEEK_SANDBOX_MODE="workspace-write" \
  -e CODEWHALE_EXECPOLICY="strict" \
  -e CODEWHALE_CONTAINER_ENGINE="docker" \
  "${APPROVAL_ENV[@]}" \
  --dns 1.1.1.1 \
  --dns 8.8.8.8 \
  -v "${VOLUME_NAME}:/home/codewhale/.codewhale" \
  -v "${TARGET_DIR}:/workspace" \
  "${GIT_MOUNT[@]}" \
  $( [ -d "${HOME}/.config/codewhale/skills" ] && echo "-v ${HOME}/.config/codewhale/skills:/home/codewhale/.agents/skills:ro" ) \
  -e CODEWHALE_TOOLS_DIR="/tmp/${SESSION_DIR}" \
  -v "${PROJECT_ROOT}/sessions/${SESSION_DIR}:/tmp/${SESSION_DIR}" \
  -w /workspace \
  "${IMAGE}" "${cmd_args[@]}"
