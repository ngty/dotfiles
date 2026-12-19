#!/usr/bin/env bash
# Podman
set -euo pipefail
apt-get update
apt-get install -y podman
apt-get clean
rm -rf /var/lib/apt/lists/*
