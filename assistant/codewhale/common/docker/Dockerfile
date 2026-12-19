# check=skip=InvalidDefaultArgInFrom
# ^ BuildKit lint exemption: the two ARGs below are deliberately defaultless so a
#   bare `docker build` fails instead of silently pulling the wrong org's line.
#   bin/build.sh always supplies both.
#
# Both args are supplied by bin/build.sh. The registry moved with the v0.9
# rebrand: 0.8.x/0.9.x are published under `hmbown`, 0.10.x only under
# `codewhale-hq` (each org 404s for the other's line). build.sh derives the
# registry from CODEWHALE_VERSION so a rollback stays a one-line version edit.
# The image bundles the docker, podman, and dispatcher entrypoints; the
# launcher selects one at run time via CODEWHALE_CONTAINER_ENGINE.
ARG CODEWHALE_VERSION
ARG CODEWHALE_REGISTRY
FROM ${CODEWHALE_REGISTRY}:v${CODEWHALE_VERSION}

# Switch to root temporarily to configure network utilities and permissions
USER root

# Install tool dependencies — tools.sh dispatches to every script in tools.d/
# (single RUN layer — each script handles its own cleanup)
COPY tools.sh /tmp/tools.sh
COPY tools.d/ /tmp/tools.d/
RUN bash /tmp/tools.sh && rm -rf /tmp/tools.sh /tmp/tools.d

# Bundle both entrypoints plus the dispatcher. The dispatcher selects one from
# CODEWHALE_CONTAINER_ENGINE (default: docker, the hardened entrypoint).
# entrypoint-docker.sh applies iptables, UID remap, sudoers and capability
# drop; entrypoint-podman.sh only routes the command, because the podman
# launcher applies its hardening at run time (bin/codew-safe).
COPY entrypoint.sh entrypoint-docker.sh entrypoint-podman.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/entrypoint-docker.sh \
    /usr/local/bin/entrypoint-podman.sh

# Instruct Docker/Podman to run the dispatcher first on startup
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
