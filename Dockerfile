FROM node:24.22.1-bookworm@sha256:0925478b811e8890f5508ad2a75135933310effd45492696ecf7c111c8339d02
RUN apt-get update && cd /opt && apt-get download ripgrep && dpkg-deb -x ripgrep_*.deb /opt/ratchet-tools && /opt/ratchet-tools/usr/bin/rg --version
RUN apt-get update && apt-get install -y --no-install-recommends chromium fonts-liberation jq cmake ninja-build python3 python3-pil make g++ libsqlite3-dev && rm -rf /var/lib/apt/lists/*
RUN npm install --prefix /opt/proof --no-audit --no-fund pnpm@12.15.0 bun@1.4.4
ENV PATH="/opt/proof/node_modules/.bin:${PATH}"
RUN test "$(node -v)" = v24.22.1 && test "$(pnpm -v)" = 12.15.0 && test "$(bun -v)" = 1.4.4
RUN npm --version | node -e 'const [major,minor]=require("fs").readFileSync(0,"utf8").trim().split(".").map(Number);if (!(major>11 || (major===11 && minor>=19)))process.exit(1)'
USER node
WORKDIR /home/node
