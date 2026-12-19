#!/usr/bin/env bash
# Install the Azure CLI from Microsoft's Debian package repository.
#
# The package is installed via apt (not a curl|bash installer) so the
# repository is pinned to Microsoft's signing key and the OS codename from
# /etc/os-release. Works on Debian 12 (bookworm) x86_64/arm64.
set -euo pipefail

KEYRING_DIR="/etc/apt/keyrings"
KEYRING="${KEYRING_DIR}/microsoft.gpg"
APT_LIST="/etc/apt/sources.list.d/azure-cli.list"

# ── already installed? ────────────────────────────────────────────────────────
if command -v az >/dev/null 2>&1; then
    echo "==> az already installed ($(az --version 2>/dev/null | sed -n '1p' || echo az))"
    exit 0
fi

# ── OS codename and prerequisites ────────────────────────────────────────────
if [ ! -r /etc/os-release ]; then
    echo "ERROR: /etc/os-release is missing; cannot determine the Debian codename" >&2
    exit 1
fi
# shellcheck disable=SC1091
. /etc/os-release
AZ_REPO="${VERSION_CODENAME:-}"
if [ -z "${AZ_REPO}" ]; then
    echo "ERROR: VERSION_CODENAME is not set in /etc/os-release" >&2
    exit 1
fi

echo "==> Installing Azure CLI for Debian/${AZ_REPO}..."
sudo apt-get update
sudo apt-get install -y --no-install-recommends ca-certificates curl gnupg

# ── Microsoft signing key + Azure CLI apt source ─────────────────────────────
echo "==> Adding Microsoft's Azure CLI apt repository..."
sudo install -m 0755 -d "${KEYRING_DIR}"
curl -fsSL --retry 3 --retry-delay 2 https://packages.microsoft.com/keys/microsoft.asc \
    | gpg --dearmor \
    | sudo tee "${KEYRING}" >/dev/null
sudo chmod 0644 "${KEYRING}"

ARCH="$(dpkg --print-architecture)"
echo "deb [arch=${ARCH} signed-by=${KEYRING}] https://packages.microsoft.com/repos/azure-cli/ ${AZ_REPO} main" \
    | sudo tee "${APT_LIST}" >/dev/null

# ── install ───────────────────────────────────────────────────────────────────
sudo apt-get update
sudo apt-get install -y azure-cli
sudo apt-get clean
sudo rm -rf /var/lib/apt/lists/*

# ── verify ────────────────────────────────────────────────────────────────────
echo "==> Verifying install..."
az --version | sed -n '1p'
echo "==> Done. Azure CLI installed."
