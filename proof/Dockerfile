FROM node:24.22.1-bookworm@sha256:d862bb5d082c5ae0210ac07e8c0344cb8cf7bef6d78e9b8c50c179da923108ea
RUN apt-get update && apt-get install -y --no-install-recommends chromium fonts-liberation python3 unzip libdigest-sha-perl && rm -rf /var/lib/apt/lists/*
RUN set -eu; cp_target="$(readlink -f /usr/local/bin/corepack)"; test -f "$cp_target"; \
    rm /usr/local/bin/corepack; printf '%s\n' '#!/bin/sh' 'export COREPACK_HOME=/work/home/corepack COREPACK_ENABLE_NETWORK=0 COREPACK_DEFAULT_TO_LATEST=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0' "exec /usr/local/bin/node '$cp_target' \"\$@\"" > /usr/local/bin/corepack; \
    rm -f /usr/local/bin/pnpm /usr/local/bin/pnpx; \
    for tool in pnpm pnpx; do printf '%s\n' '#!/bin/sh' "exec /usr/local/bin/corepack $tool \"\$@\"" > "/usr/local/bin/$tool"; done; \
    chmod 755 /usr/local/bin/corepack /usr/local/bin/pnpm /usr/local/bin/pnpx
