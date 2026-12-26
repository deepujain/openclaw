FROM docker.io/library/node:26.8.1-bookworm-slim@sha256:367679cf9792759492a486e4aa4b421764d71a9546a6dae8aab81a99eb797b3e
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/browsers
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates git python3 make g++ procps passwd unzip \
 && npm install -g --ignore-scripts --no-fund --no-audit pnpm@12.15.0 \
 && npm install --prefix /opt/tools --ignore-scripts --no-fund --no-audit playwright@1.66.0 \
 && node /opt/tools/node_modules/playwright/cli.js install --with-deps --only-shell chromium \
 && chmod -R a+rX /opt/browsers
RUN npm install --prefix /opt/stable --ignore-scripts --no-fund --no-audit openclaw@2026.12.13 \
 && node -e 'const p=require("/opt/stable/package-lock.json").packages["node_modules/openclaw"]; require("node:assert/strict").equal(p.integrity,"sha512-VZ68nIhFMUZyaABdaCT4Th8ptJwcQEyoHiirrOnWn/wELty20HLeHTm/yQGm2wZJlxn+fzViNia4yfriLkSkaA==")'
ARG WORKER_UID
RUN test "$WORKER_UID" -gt 0 && usermod -u "$WORKER_UID" node
ENV HOME=/home/node CI=true OPENCLAW_LOCAL_CHECK_MODE=low-memory RAYON_NUM_THREADS=2 GOMAXPROCS=2
WORKDIR /home/node/work
USER node
