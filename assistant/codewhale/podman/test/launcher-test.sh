#!/usr/bin/env bash
# Stub-podman test for the podman tree. No real podman required: a fake binary
# logs its argv and answers the few queries the scripts make. Assertions read
# the log.
#
#   ./test/launcher-test.sh
#
# Covers what would otherwise only fail on a real host: build/run separation,
# the shared common/docker build context, version pinning and registry
# derivation, the workspace guard, git/.env mounts, and pass-through of
# container arguments.
set -uo pipefail

T="$(cd "$(dirname "$0")" && pwd -P)"
ROOT="$(dirname "$T")"
SCRATCH="$ROOT/.tmp/launcher-test"
BIN="$SCRATCH/bin"
HOME_T="$SCRATCH/home"
LOG="$SCRATCH/calls.log"
STATE="$SCRATCH/proxy.state"
PASS=0
FAIL=0

rm -rf "$SCRATCH"
mkdir -p "$BIN" "$SCRATCH/local/podman" "$SCRATCH/local/proxy/certs" \
         "$HOME_T/.config/codewhale" "$HOME_T/.config/codewhale/skills"
ln -s "$SCRATCH/local/podman" "$HOME_T/.config/codewhale/podman"
ln -s "$SCRATCH/local/proxy" "$HOME_T/.config/codewhale/proxy"

# --- fake podman -----------------------------------------------------------
cat >"$BIN/podman" <<EOF
#!/bin/sh
printf 'podman %s\n' "\$*" >>'$LOG'
case "\$*" in
    info*) exit 0 ;;
    "inspect -f {{.State.Running}} "*)
        if [ -f '$STATE' ]; then printf 'true\n'; else printf '%s\n' "\${FAKE_PROXY_RUNNING:-true}"; fi ;;
    "run "*) case "\$*" in *codewhale-egress-proxy*)
        : >'$STATE'
        if [ "\${FAKE_LEAK_FD:-0}" = 1 ]; then sleep 5 </dev/null >/dev/null 2>&1 & fi
    esac; exit 0 ;;
    "inspect -f {{.Range"*|inspect*) printf 'codewhale-isolated-net\n' ;;
    "image inspect "*) exit "\${FAKE_IMAGE_MISSING:-0}" ;;
    "network exists "*) exit 0 ;;
    "network inspect "*) printf 'true\n' ;;
    "volume exists codewhale-tools"*) exit "\${FAKE_TOOLS_VOLUME_MISSING:-0}" ;;
    "volume exists codewhale-home-"*) exit "\${FAKE_PROJECT_VOLUME_MISSING:-0}" ;;
    "volume exists "*) exit 0 ;;
    "container exists "*) exit "\${FAKE_CONTAINER_EXISTS:-0}" ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$BIN/podman"

# --- config: profiles + proxy state ----------------------------------------
printf '%s\n' 'export CODEWHALE_VULN_FLOOR="0.9.0"' >"$HOME_T/.config/codewhale/podman/env"
printf '%s\n' \
    'export DASHSCOPE_OPENAI_URL="https://dashscope-intl.aliyuncs.com/compatible-mode/v1"' \
    'export DASHSCOPE_ANTHROPIC_URL="https://dashscope-intl.aliyuncs.com/apps/anthropic"' \
    'export GOOGLE_MODEL="gemini-3.1-pro-preview"' \
    >>"$HOME_T/.config/codewhale/podman/env"
printf '%s\n' 'export CODEWHALE_VERSION="0.8.66"' >"$HOME_T/.config/codewhale/podman/env-8"
printf '%s\n' 'export CODEWHALE_VERSION="0.10.4"' >"$HOME_T/.config/codewhale/podman/env-10"
: >"$HOME_T/.config/codewhale/proxy/certs/mitmproxy-ca-cert.pem"
printf 'api.deepseek.com\n' >"$HOME_T/.config/codewhale/proxy/allowlist.txt"
printf 'DEEPSEEK_API_KEY=sk-test\n' >"$HOME_T/.config/codewhale/proxy/secrets.env"
chmod 600 "$HOME_T/.config/codewhale/proxy/secrets.env"

project="$SCRATCH/proj"
mkdir -p "$project/sub/.git" "$project/other" "$project/.env" "$project/local/proxy" \
    "$project/local/podman" "$project/local/backup/skills/x/.git" \
    "$project/sub/local/proxy" "$project/nested/deep/local/x/.git" \
    "$project/case/Local/proxy" "$project/a/b/c/d/e" "$project/mixed" 2>/dev/null || true
rm -rf "$project/.env"
mkdir -p "$project/sub/.git"
printf 'SECRET=1\n' >"$project/.env"
printf 'SECRET=1\n' >"$project/.env.example"
printf 'gitdir: ../.git/worktrees/x\n' >"$project/sub/.git-file"
mkdir -p "$project/wt"
printf 'gitdir: ../.git/worktrees/wt\n' >"$project/wt/.git"
printf 'DEEPSEEK_API_KEY=sk-test\n' >"$project/local/proxy/secrets.env"
printf 'export CODEWHALE_VERSION="0.10.4"\n' >"$project/local/podman/env-10"
printf 'DEEPSEEK_API_KEY=sk-test\n' >"$project/sub/local/proxy/secrets.env"
printf 'SECRET=1\n' >"$project/nested/deep/local/.env"
printf 'SECRET=1\n' >"$project/case/Local/proxy/secrets.env"
printf 'SECRET=1\n' >"$project/a/b/c/d/e/.env"
printf 'SECRET=1\n' >"$project/mixed/.ENV"

# Guard fixtures: workspace named local, workspace inside local/, colon path,
# and a symlink named local.
guard="$SCRATCH/guard"
ws_local="$guard/Local"
ws_inside="$guard/outer/local/project"
ws_colon="$guard/co:lon"
ws_symlink="$guard/symlinked"
mkdir -p "$ws_local" "$ws_inside" "$ws_colon" "$ws_symlink/real" 2>/dev/null || true
ln -sfn real "$ws_symlink/local"

run() { # run <label> <want-rc> <must-contain|-> <must-not-contain|-> -- cmd...
    local label="$1" want_rc="$2" want="$3" avoid="$4"
    shift 5
    : >"$LOG"
    local out rc
    out="$(cd "$project" && HOME="$HOME_T" PATH="$BIN:$PATH" "$@" 2>&1)"
    rc=$?
    local ok=1 why=""
    [ "$rc" = "$want_rc" ] || { ok=0; why+="rc=$rc want=$want_rc; "; }
    if [ "$want" != "-" ] && ! printf '%s' "$out$(
        cat "$LOG" 2>/dev/null
    )" | grep -qF -- "$want"; then
        ok=0; why+="missing '$want'; "
    fi
    if [ "$avoid" != "-" ] && printf '%s' "$out$(
        cat "$LOG" 2>/dev/null
    )" | grep -qF -- "$avoid"; then
        ok=0; why+="must not contain '$avoid'; "
    fi
    if [ "$ok" = 1 ]; then
        PASS=$((PASS + 1)); printf 'ok   %s\n' "$label"
    else
        FAIL=$((FAIL + 1)); printf 'FAIL %s — %s\n' "$label" "$why"
        printf '     out: %s\n' "$(printf '%s' "$out" | head -3 | tr '\n' '|')"
    fi
}

run "line 8 uses the local 8-line image" 0 \
    "local/codewhale:v0.8.66-hardened" "-" -- "$ROOT/scripts/codewhale" 8 -- true

run "line 10 uses the local 10-line image" 0 \
    "local/codewhale:v0.10.4-hardened" "-" -- "$ROOT/scripts/codewhale" 10 -- true

run "exact version is used verbatim" 0 \
    "local/codewhale:v0.10.4-hardened" "-" -- env CODEWHALE_VERSION=0.10.4 "$ROOT/bin/codew-safe" true

run "build resolves the 10-line registry" 0 \
    "CODEWHALE_REGISTRY=ghcr.io/codewhale-hq/codewhale" "podman pull" -- \
    "$ROOT/bin/build.sh"

run "build resolves the 8-line registry" 0 \
    "CODEWHALE_REGISTRY=ghcr.io/hmbown/codewhale" "podman pull" -- \
    env CODEWHALE_ENV_PROFILE=env-8 "$ROOT/bin/build.sh"

run "hardening flags present" 0 \
    "--userns=keep-id --cap-drop=ALL --security-opt=no-new-privileges --read-only" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "isolated network, never host" 0 \
    "--network=codewhale-isolated-net" "--network=host" -- "$ROOT/scripts/codewhale" 10 -- true

run "launcher does not build an image" 0 "-" "podman build" -- "$ROOT/scripts/codewhale" 10 -- true

run "per-project volume" 0 "codewhale-home-" "-" -- "$ROOT/scripts/codewhale" 10 -- true

run "git dir pinned read-only" 0 "sub/.git:/workspace/sub/.git:ro,Z" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "worktree .git file pinned read-only" 0 "wt/.git:/workspace/wt/.git:ro,Z" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "workspace local/ hidden with a read-only tmpfs" 0 \
    "--tmpfs /workspace/local:ro,notmpcopyup,size=1m" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "hidden local/ is not masked file-by-file or submounted" 0 "-" \
    "/workspace/local/" -- "$ROOT/scripts/codewhale" 10 -- true

run "no local/ mask when the workspace has no local tree" 0 "-" \
    "--tmpfs /workspace/local" -- "$ROOT/scripts/codewhale" 10 "$project/other" -- true

run "nested local/ hidden with a read-only tmpfs" 0 \
    "--tmpfs /workspace/sub/local:ro,notmpcopyup,size=1m" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "deeply nested local/ hidden with a read-only tmpfs" 0 \
    "--tmpfs /workspace/nested/deep/local:ro,notmpcopyup,size=1m" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "case-insensitive Local/ hidden with a read-only tmpfs" 0 \
    "--tmpfs /workspace/case/Local:ro,notmpcopyup,size=1m" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "case-insensitive Local/ is not masked file-by-file or submounted" 0 "-" \
    "/workspace/case/Local/" -- "$ROOT/scripts/codewhale" 10 -- true

run "nested local/ is not submounted or file-masked" 0 "-" \
    "/workspace/sub/local/" -- "$ROOT/scripts/codewhale" 10 -- true

run ".git inside a nested local/ is not pinned" 0 "-" \
    "nested/deep/local/x/.git" -- "$ROOT/scripts/codewhale" 10 -- true

run ".env inside a nested local/ is not masked separately" 0 "-" \
    "/workspace/nested/deep/local/.env" -- "$ROOT/scripts/codewhale" 10 -- true

run ".env masked with /dev/null" 0 "/dev/null:/workspace/.env:ro" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run ".env at depth 5+ masked with /dev/null" 0 \
    "/dev/null:/workspace/a/b/c/d/e/.env:ro" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "case-insensitive .ENV masked with /dev/null" 0 \
    "/dev/null:/workspace/mixed/.ENV:ro" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run ".env.example left readable" 0 "-" "/dev/null:/workspace/.env.example" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "leading -- is stripped and shell becomes the entrypoint" 0 \
    "--entrypoint bash local/codewhale:v0.10.4-hardened" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- bash

run "non-shell arguments still reach codewhale" 0 \
    "local/codewhale:v0.10.4-hardened --version" "--entrypoint" -- \
    "$ROOT/scripts/codewhale" 10 -- --version

run "refuses \$HOME as workspace" 1 "refusing to use" "-" -- \
    bash -c 'cd "$HOME" && exec "'"$ROOT"'/scripts/codewhale" 10 -- true'

run "refuses ancestor of \$HOME" 1 "refusing to use" "-" -- \
    bash -c 'cd "$(dirname "$HOME")" && exec "'"$ROOT"'/scripts/codewhale" 10 -- true'

run "refuses a workspace named local" 1 "local/ host-config tree" "-" -- \
    "$ROOT/scripts/codewhale" 10 "$ws_local" -- true

run "refuses a workspace inside a local/ tree" 1 "local/ host-config tree" "-" -- \
    "$ROOT/scripts/codewhale" 10 "$ws_inside" -- true

run "refuses a workspace path containing a colon" 1 "colon breaks the podman mount spec" "-" -- \
    "$ROOT/scripts/codewhale" 10 "$ws_colon" -- true

run "refuses a symlink named local" 1 "symlinked local/ entry" "-" -- \
    "$ROOT/scripts/codewhale" 10 "$ws_symlink" -- true

run "warns below the vulnerability floor" 0 "below CODEWHALE_VULN_FLOOR" "-" -- \
    "$ROOT/scripts/codewhale" 8 -- true

run "missing profile is an error" 1 "profile not found" "-" -- \
    bash -c 'CODEWHALE_ENV_PROFILE=env-99 exec "'"$ROOT"'/scripts/codewhale" 99 -- true'

run "missing CA cert refuses" 1 "CA certificate missing" "-" -- \
    bash -c 'mv "$HOME/.config/codewhale/proxy/certs/mitmproxy-ca-cert.pem" /tmp/ca.$$; \
             "'"$ROOT"'/scripts/codewhale" 10 -- true; rc=$?; \
             mv /tmp/ca.$$ "$HOME/.config/codewhale/proxy/certs/mitmproxy-ca-cert.pem"; exit $rc'

run "proxy attaches both networks in one run" 0 \
    "--network bridge --network codewhale-isolated-net:alias=egress-proxy" \
    "network connect" -- \
    env FAKE_CONTAINER_EXISTS=1 "$ROOT/bin/codew-proxy" start

run "proxy seeds allowlist and resolv.conf from samples" 0 "Created" "-" -- \
    bash -c 'rm -f "$HOME/.config/codewhale/proxy/"{allowlist.txt,resolv.conf}; \
             FAKE_CONTAINER_EXISTS=1 "'"$ROOT"'/bin/codew-proxy" start; rc=$?; \
             test -f "$HOME/.config/codewhale/proxy/allowlist.txt" && \
             test -f "$HOME/.config/codewhale/proxy/resolv.conf"; exit $rc'

run "sample allowlist covers pip and PowerShell module installs" 0 "-" "-" -- \
    bash -c 'f="'"$ROOT"'/samples/proxy/allowlist.txt.sample"; \
             for h in pypi.org files.pythonhosted.org www.powershellgallery.com www.nuget.org; do \
                 grep -qxF -- "$h" "$f" || { echo "missing $h"; exit 1; }; \
             done'

run "sample allowlist names the telemetry host" 0 "-" "-" -- \
    bash -c 'grep -qxF -- telemetry.codewhale.net "'"$ROOT"'/samples/proxy/allowlist.txt.sample"'

run "proxy start creates the allowlist.d overlay directory" 0 "-" "-" -- \
    bash -c 'test -d "$HOME/.config/codewhale/proxy/allowlist.d"'

run "proxy passes the first nameserver as a single --dns" 0 "--dns 1.1.1.1 " "/etc/resolv.conf" -- \
    env FAKE_CONTAINER_EXISTS=1 "$ROOT/bin/codew-proxy" start

# Seed the addon marker so the next `ensure` sees a running, current proxy.
HOME="$HOME_T" PATH="$BIN:$PATH" "$ROOT/bin/codew-proxy" ensure >/dev/null 2>&1 || true

run "ensure is a no-op when the proxy is running and current" 0 "-" "podman run" -- \
    env FAKE_PROXY_RUNNING=true "$ROOT/bin/codew-proxy" ensure

run "ensure does not remove a current running proxy" 0 "-" "podman rm -f" -- \
    env FAKE_PROXY_RUNNING=true "$ROOT/bin/codew-proxy" ensure

run "ensure restarts a running proxy when the addon drifted" 0 \
    "podman rm -f codewhale-egress-proxy" "-" -- \
    bash -c 'echo stale > "$HOME/.config/codewhale/proxy/.addon.sha256"; \
             exec "'"$ROOT"'/bin/codew-proxy" ensure'

# Regression: `ensure` must not leak the flock fd to the long-lived podman
# child (conmon). A stub podman that leaves a detached child holding inherited
# fds must not leave .codew-proxy.lock held after ensure returns.
if command -v flock >/dev/null 2>&1; then
    run "ensure releases the proxy lock despite a long-lived podman child" 0 \
        "lock free" "lock held" -- \
        bash -c 'export FAKE_PROXY_RUNNING=false FAKE_LEAK_FD=1; \
                 rm -f "'"$STATE"'"; \
                 "'"$ROOT"'/bin/codew-proxy" ensure >/dev/null 2>&1 || exit 1; \
                 flock -n "$HOME/.config/codewhale/proxy/.codew-proxy.lock" true \
                     && echo "lock free" || { echo "lock held"; exit 1; }'
fi

printf '# note\nnameserver 9.9.9.9\nnameserver 8.8.8.8\n' >"$HOME_T/.config/codewhale/proxy/resolv.conf"
run "proxy keeps an edited resolv.conf, first nameserver only" 0 "--dns 9.9.9.9 " "--dns 8.8.8.8" -- \
    env FAKE_CONTAINER_EXISTS=1 "$ROOT/bin/codew-proxy" start

run "sandbox pinned to workspace-write and strict execpolicy" 0 \
    "-e DEEPSEEK_SANDBOX_MODE=workspace-write -e CODEWHALE_EXECPOLICY=strict" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "shared user-space toolchain volume on ~/.local" 0 \
    "-v codewhale-tools:/home/codewhale/.local " "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "shared skills mounted read-only" 0 \
    "$HOME_T/.config/codewhale/skills:/home/codewhale/.agents/skills:ro,Z" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

# --- build / run separation -------------------------------------------------
run "build builds the local image from common/docker" 0 \
    "podman build" "podman pull" -- "$ROOT/bin/build.sh"

run "build passes the pinned version" 0 \
    "CODEWHALE_VERSION=0.10.4" "-" -- "$ROOT/bin/build.sh"

run "build bundles both entrypoints without a build-time selection" 0 \
    "-" "CODEWHALE_ENTRYPOINT" -- "$ROOT/bin/build.sh"

run "launcher selects the podman entrypoint at run time" 0 \
    "-e CODEWHALE_CONTAINER_ENGINE=podman" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "build tags the local hardened image" 0 \
    "-t local/codewhale:v0.10.4-hardened" "-" -- "$ROOT/bin/build.sh"

run "build uses the shared resolved build context" 0 \
    "$(cd "$ROOT/../common/docker" && pwd -P)" "-" -- "$ROOT/bin/build.sh"

run "build --pull is passed through to podman build" 0 \
    "--pull" "-" -- "$ROOT/bin/build.sh" --pull

run "build starts the proxy and network when absent" 0 \
    "--network bridge --network codewhale-isolated-net:alias=egress-proxy" "-" -- \
    env FAKE_CONTAINER_EXISTS=1 "$ROOT/bin/build.sh"

run "build restarts a running proxy to load the addon" 0 \
    "podman rm -f codewhale-egress-proxy" "-" -- "$ROOT/bin/build.sh"

run "build creates the shared tools volume" 0 \
    "podman volume create codewhale-tools" "-" -- \
    env FAKE_TOOLS_VOLUME_MISSING=1 "$ROOT/bin/build.sh"

run "build pre-creates a workspace state volume" 0 \
    "podman volume create codewhale-home-" "-" -- \
    env FAKE_PROJECT_VOLUME_MISSING=1 "$ROOT/bin/build.sh" "$project/other"

run "run refuses an unprepared image" 1 "not available locally" "podman run" -- \
    env FAKE_IMAGE_MISSING=1 "$ROOT/scripts/codewhale" 10 -- true

run "launcher starts a stopped proxy instead of refusing" 0 \
    "--network bridge --network codewhale-isolated-net:alias=egress-proxy" "is not running" -- \
    bash -c 'rm -f "'"$STATE"'"; FAKE_PROXY_RUNNING=false exec "'"$ROOT"'/scripts/codewhale" 10 -- true'

run "run refuses a missing shared tools volume" 1 "shared volume codewhale-tools is missing" "-" -- \
    env FAKE_TOOLS_VOLUME_MISSING=1 "$ROOT/scripts/codewhale" 10 -- true

run "workspace path before -- mounts that directory" 0 \
    "$project/other:/workspace:Z" "$project:/workspace" -- \
    "$ROOT/scripts/codewhale" 10 "$project/other" -- true

run "workspace path without -- mounts that directory" 0 \
    "$project/other:/workspace:Z" "$project:/workspace" -- \
    "$ROOT/scripts/codewhale" 10 "$project/other"

run "refuses / as a workspace path" 1 "refusing to use" "-" -- \
    "$ROOT/scripts/codewhale" 10 / -- true

run "workspace path in a shell launch" 0 \
    "--entrypoint bash local/codewhale:v0.10.4-hardened" "$project:/workspace" -- \
    "$ROOT/scripts/codewhale" 10 "$project/other" -- bash

run "missing workspace path refuses" 1 "workspace directory not found" "-" -- \
    "$ROOT/scripts/codewhale" 10 "$project/does-not-exist" -- bash

run "configured provider placeholders are forwarded" 0 \
    "-e DEEPSEEK_API_KEY=codewhale-proxy-managed" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "DashScope and Gemini placeholders are forwarded" 0 \
    "-e OPENAI_API_KEY=codewhale-proxy-managed -e ANTHROPIC_API_KEY=codewhale-proxy-managed -e GEMINI_API_KEY=codewhale-proxy-managed" "-" -- \
    bash -c 'f="$HOME/.config/codewhale/proxy/secrets.env"; cp "$f" "$f.bak"; \
             printf "DASHSCOPE_API_KEY=test\nGEMINI_API_KEY=test\n" >> "$f"; \
             "'"$ROOT"'/scripts/codewhale" 10 -- true; rc=$?; \
             mv "$f.bak" "$f"; exit $rc'

run "DashScope base URLs and Gemini model are forwarded" 0 \
    "-e OPENAI_BASE_URL=https://dashscope-intl.aliyuncs.com/compatible-mode/v1" "-" -- \
    "$ROOT/scripts/codewhale" 10 -- true

run "generated addon maps every provider route" 0 "-" "-" -- \
    bash -c 'f="$HOME/.config/codewhale/proxy/addon.py"; \
             grep -q dashscope-intl.aliyuncs.com "$f" && \
             grep -q generativelanguage.googleapis.com "$f" && \
             grep -q DASHSCOPE_API_KEY "$f" && \
             grep -q GEMINI_API_KEY "$f"'

run "generated addon maps the Azure DevOps PAT route" 0 "-" "-" -- \
    bash -c 'f="$HOME/.config/codewhale/proxy/addon.py"; \
             grep -q dev.azure.com "$f" && \
             grep -q visualstudio.com "$f" && \
             grep -q AZURE_DEVOPS_PAT "$f"'

run "generated addon pins the telemetry POST path" 0 "-" "-" -- \
    bash -c 'f="$HOME/.config/codewhale/proxy/addon.py"; \
             grep -q telemetry.codewhale.net "$f" && \
             grep -q /v1/telemetry "$f"'

run "Azure DevOps PAT placeholders are forwarded" 0 "-" "-" -- \
    bash -c 'f="$HOME/.config/codewhale/proxy/secrets.env"; cp "$f" "$f.bak"; \
             printf "AZURE_DEVOPS_PAT=test\n" >> "$f"; \
             "'"$ROOT"'/scripts/codewhale" 10 -- true; rc=$?; \
             mv "$f.bak" "$f"; \
             [ "$rc" -eq 0 ] && \
             grep -qF -- "-e AZURE_DEVOPS_PAT=" '"$LOG"' && \
             grep -qF -- "-e AZURE_DEVOPS_EXT_PAT=" '"$LOG"''

run "optional quadlet units ship under samples/quadlet" 0 "-" "-" -- \
    bash -c 'test -f "'"$ROOT"'/samples/quadlet/codewhale-proxy.container" && \
             test -f "'"$ROOT"'/samples/quadlet/codewhale-isolated-net.network" && \
             test ! -d "'"$ROOT"'/quadlet"'

if command -v python3 >/dev/null 2>&1; then
    run "generated addon injects credentials and enforces policy" 0 "-" "-" -- \
        python3 "$T/addon-test.py" "$HOME_T/.config/codewhale/proxy/addon.py"
else
    echo "skip generated addon behavior test (python3 not installed)"
fi

# --- entrypoint dispatcher --------------------------------------------------
DISP="$SCRATCH/dispatch"
mkdir -p "$DISP"
cp "$ROOT/../common/docker/entrypoint.sh" "$DISP/entrypoint.sh"
printf '#!/bin/sh\necho docker "$@"\n' >"$DISP/entrypoint-docker.sh"
printf '#!/bin/sh\necho podman "$@"\n' >"$DISP/entrypoint-podman.sh"
chmod +x "$DISP/entrypoint.sh" "$DISP/entrypoint-docker.sh" "$DISP/entrypoint-podman.sh"

run "entrypoint dispatcher defaults to docker" 0 "docker args" "-" -- \
    sh "$DISP/entrypoint.sh" args

run "entrypoint dispatcher selects podman" 0 "podman args" "docker args" -- \
    env CODEWHALE_CONTAINER_ENGINE=podman sh "$DISP/entrypoint.sh" args

run "entrypoint dispatcher rejects an unknown engine" 1 \
    "unknown CODEWHALE_CONTAINER_ENGINE" "-" -- \
    env CODEWHALE_CONTAINER_ENGINE=bogus sh "$DISP/entrypoint.sh" args

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
