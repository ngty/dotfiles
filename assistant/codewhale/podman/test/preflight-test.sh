#!/usr/bin/env bash
# Stub-podman test for bin/preflight.sh. Asserts the *policy* decisions the
# gate makes (network must be internal, secrets must be 0600, the allowlist must
# reach the model API) without depending on this host's cgroup/subuid state.
set -uo pipefail

T="$(cd "$(dirname "$0")" && pwd -P)"
ROOT="$(dirname "$T")"
SCRATCH="$ROOT/.tmp/preflight-test"
BIN="$SCRATCH/bin"
HOME_T="$SCRATCH/home"
PASS=0
FAIL=0

rm -rf "$SCRATCH"
mkdir -p "$BIN" "$SCRATCH/local/podman" "$SCRATCH/local/proxy/certs" \
    "$HOME_T/.config/codewhale"
ln -s "$SCRATCH/local/podman" "$HOME_T/.config/codewhale/podman"
ln -s "$SCRATCH/local/proxy" "$HOME_T/.config/codewhale/proxy"

# Toggles: PODMAN_INTERNAL=false exposes a network with a gateway.
cat >"$BIN/podman" <<'EOF'
#!/bin/sh
case "$*" in
    info*) exit 0 ;;
    "network exists "*) exit 0 ;;
    "network inspect "*) printf '%s\n' "${PODMAN_INTERNAL:-true}" ;;
    *"Range"*|*NetworkSettings*) printf 'codewhale-isolated-net\n' ;;
    "inspect -f {{.State.Running}} "*) printf '%s\n' "${PODMAN_PROXY_RUNNING:-true}" ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$BIN/podman"

printf '%s\n' 'export CODEWHALE_VERSION="0.10.4"' \
    >"$HOME_T/.config/codewhale/podman/env-10"
: >"$HOME_T/.config/codewhale/proxy/certs/mitmproxy-ca-cert.pem"
printf 'api.deepseek.com\n' >"$HOME_T/.config/codewhale/proxy/allowlist.txt"
printf 'DEEPSEEK_API_KEY=sk-test\n' >"$HOME_T/.config/codewhale/proxy/secrets.env"
chmod 600 "$HOME_T/.config/codewhale/proxy/secrets.env"

check() { # check <label> <needle> [<avoid>]
    local label="$1" needle="$2" avoid="${3:-}"
    local out
    out="$(HOME="$HOME_T" PATH="$BIN:$PATH" "$ROOT/bin/preflight.sh" 2>&1)"
    if printf '%s' "$out" | grep -qF -- "$needle" &&
        { [ -z "$avoid" ] || ! printf '%s' "$out" | grep -qF -- "$avoid"; }; then
        PASS=$((PASS + 1)); printf 'ok   %s\n' "$label"
    else
        FAIL=$((FAIL + 1)); printf 'FAIL %s — wanted %s\n' "$label" "$needle"
        printf '%s\n' "$out" | sed 's/^/     /' | head -20
    fi
}

check "healthy setup accepts the internal network" "'codewhale-isolated-net' exists and is internal"
check "healthy setup accepts 0600 secrets" "secrets.env is 600"
check "healthy setup sees the populated key" "DEEPSEEK_API_KEY is populated"

PODMAN_INTERNAL=false check "a network with a gateway is rejected" "is NOT internal"
PODMAN_PROXY_RUNNING=false check "a stopped proxy is rejected" "exists but is stopped"

chmod 644 "$HOME_T/.config/codewhale/proxy/secrets.env"
check "world-readable secrets are rejected" "expected 600"

printf 'example.com\n' >"$HOME_T/.config/codewhale/proxy/allowlist.txt"
check "an allowlist without the model API is rejected" "does not contain api.deepseek.com"

rm -f "$HOME_T/.config/codewhale/proxy/certs/mitmproxy-ca-cert.pem"
check "a missing CA certificate is rejected" "CA certificate missing"

# Restore a healthy baseline, then exercise provider-specific policy.
: >"$HOME_T/.config/codewhale/proxy/certs/mitmproxy-ca-cert.pem"
printf 'DASHSCOPE_API_KEY=sk-test\n' >"$HOME_T/.config/codewhale/proxy/secrets.env"
chmod 600 "$HOME_T/.config/codewhale/proxy/secrets.env"
printf 'api.deepseek.com\n' >"$HOME_T/.config/codewhale/proxy/allowlist.txt"
check "configured DashScope key requires its host" "does not contain dashscope-intl.aliyuncs.com"

printf 'GEMINI_API_KEY=sk-test\n' >"$HOME_T/.config/codewhale/proxy/secrets.env"
printf 'generativelanguage.googleapis.com\n' >"$HOME_T/.config/codewhale/proxy/allowlist.txt"
check "configured Gemini key accepts its host" "allowlist names generativelanguage.googleapis.com"

printf 'DEEPSEEK_API_KEY=sk-test\nAZURE_DEVOPS_PAT=pat-test\n' >"$HOME_T/.config/codewhale/proxy/secrets.env"
printf 'api.deepseek.com\n' >"$HOME_T/.config/codewhale/proxy/allowlist.txt"
check "configured Azure DevOps PAT requires its host" "does not contain dev.azure.com"

printf 'api.deepseek.com\ndev.azure.com\n' >"$HOME_T/.config/codewhale/proxy/allowlist.txt"
check "configured Azure DevOps PAT accepts its host" "allowlist names Azure DevOps"

# Private overlays: a provider host may live only in allowlist.d/*.txt.
mkdir -p "$HOME_T/.config/codewhale/proxy/allowlist.d"
printf 'api.deepseek.com\n' >"$HOME_T/.config/codewhale/proxy/allowlist.txt"
printf 'dev.azure.com\n' >"$HOME_T/.config/codewhale/proxy/allowlist.d/private.txt"
check "allowlist.d overlay satisfies the Azure DevOps host check" "allowlist names Azure DevOps"
rm -rf "$HOME_T/.config/codewhale/proxy/allowlist.d"

printf '# no provider keys\n' >"$HOME_T/.config/codewhale/proxy/secrets.env"
chmod 600 "$HOME_T/.config/codewhale/proxy/secrets.env"
check "no configured provider key is rejected" "no provider API key is populated"

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
