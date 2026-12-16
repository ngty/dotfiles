# check=skip=InvalidDefaultArgInFrom
# ^ BuildKit lint exemption: the two ARGs below are deliberately defaultless so a
#   bare `docker build` fails instead of silently pulling the wrong org's line.
#   bin/build.sh always supplies both.
#
# Both args are supplied by bin/build.sh. The registry moved with the v0.9
# rebrand: 0.8.x/0.9.x are published under `hmbown`, 0.10.x only under
# `codewhale-hq` (each org 404s for the other's line). build.sh derives the
# registry from CODEWHALE_VERSION so a rollback stays a one-line version edit.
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

# Copy your entrypoint script into the system path
COPY entrypoint.sh /usr/local/bin/hardened-entrypoint.sh
RUN chmod +x /usr/local/bin/hardened-entrypoint.sh

# Instruct Docker to run our script first on startup
ENTRYPOINT ["/usr/local/bin/hardened-entrypoint.sh"]
