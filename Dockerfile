# syntax=docker/dockerfile:1
# Operator-owned packaging of upstream OpenCodex (https://github.com/lidge-jun/opencodex).
# Upstream does not publish an official container image; this Dockerfile follows the
# official "Remote Hub Deployment" recipe (https://opencodex.me/guides/remote-hub/).
#
# Build args are provided by CI (build.yml); local builds can pass them explicitly:
#   docker build \
#     --build-arg UPSTREAM_VERSION=2.40.0 \
#     --build-arg UPSTREAM_COMMIT=35ff3a462e786bd5efc394dfb1a8a5cc946e454f \
#     .

# Both stages must pin the SAME oven/bun tag BY DIGEST; a tag alone is not a production pin.
# Digest resolved from docker.io for oven/bun:1.4.4 (multi-arch OCI index); same pin as
# upstream lidge-jun/opencodex v2.95.0 (runtime Bun 1.4.4). Bundled omp requires Bun >= 1.4.4.
ARG BUN_IMAGE=oven/bun:1.4.4@sha256:1d22548f177f4ff38e0c15baa3c2c46c6c2060ba2d1bc573bb4720b407548f1d

FROM ${BUN_IMAGE} AS build
RUN apt-get update && apt-get install -y --no-install-recommends git ca-certificates curl && rm -rf /var/lib/apt/lists/*
WORKDIR /home/bun/app

# Upstream sources are fetched from the exact verified tag; the build context carries
# only this packaging repo (workflows, scripts, docs) — never a modified copy of OpenCodex.
# If UPSTREAM_VERSION is not provided, defaults to the latest stable tag (auto-resolved).
# Fail-closed tag↔npm-release verification (also patches the version field
# for tags upstream cut without committing the bump, e.g. v2.100.1/v2.100.2).
COPY --chown=bun:bun scripts/verify-upstream-release.sh /tmp/verify-upstream-release.sh
RUN chmod +x /tmp/verify-upstream-release.sh

ARG UPSTREAM_VERSION=latest
ARG UPSTREAM_COMMIT
RUN set -euo pipefail \
    && if [ "${UPSTREAM_VERSION}" = "latest" ]; then \
         UPSTREAM_VERSION="$(curl -fsSL https://registry.npmjs.org/@bitkyc08%2Fopencodex/latest | node -e 'let r=\"\";process.stdin.on(\"data\",c=>r+=c).on(\"end\",()=>{const p=JSON.parse(r);process.stdout.write(p.version)})')"; \
         echo "Resolved latest upstream version: v${UPSTREAM_VERSION}"; \
       fi \
    && git clone --depth 1 --branch "v${UPSTREAM_VERSION}" \
         https://github.com/lidge-jun/opencodex.git /tmp/opencodex-src \
    && cd /tmp/opencodex-src \
    && if [ "$(node -p "require('./package.json').version")" != "${UPSTREAM_VERSION}" ]; then \
         bash /tmp/verify-upstream-release.sh "${UPSTREAM_VERSION}" "$(git rev-parse HEAD)" /tmp/opencodex-src --patch-version; \
       fi \
    && if [ -n "${UPSTREAM_COMMIT:-}" ]; then \
         test "$(git rev-parse HEAD)" = "${UPSTREAM_COMMIT}"; \
       fi \
    && echo "upstream verified: v${UPSTREAM_VERSION} @ $(git rev-parse HEAD)"

COPY --chown=bun:bun scripts/verify-version.sh /tmp/verify-version.sh
RUN chmod +x /tmp/verify-version.sh

WORKDIR /tmp/opencodex-src
RUN --mount=type=cache,target=/home/bun/.bun/install/cache \
    bun install --frozen-lockfile

# Patch fast-uri to >=3.1.6 within upstream's specified "^3.1.5" range to resolve CVE-2026-75899 et al.
RUN bun update fast-uri

# Patch @modelcontextprotocol/sdk to >=1.31.0 within upstream "^1.30.0" (CVE-2026-104850 / GHSA-6qxp-vccf-f47h).
RUN bun update @modelcontextprotocol/sdk

# Patch proxy-addr to >=2.0.8 (CVE-2026-90711 / GHSA-jqcg-44mw-7w3h).
RUN bun update proxy-addr

# Patch cross-spawn to >=7.1.0 (CVE-2026-137199 / GHSA-ghv9-86vm-4v8m).
RUN bun update cross-spawn

# Build the GUI (vite) exactly as upstream's own `build:gui` does.
RUN cd gui && bun install --frozen-lockfile && bun run build

# Upstream source-build Dockerfile requires this Git-tracked-source hash
# (scripts/generate-compatibility-version.ts). Generate it here from the cloned
# tag so runtime verify-compatibility.ts can fail the image if src/ drifts.
RUN bun scripts/generate-compatibility-version.ts \
    && bun docker/verify-compatibility.ts /tmp/opencodex-src

# Remove development-only toolchains containing native binaries (e.g. tsc) before copying to runtime
RUN rm -rf /tmp/opencodex-src/node_modules/@typescript /tmp/opencodex-src/node_modules/typescript

FROM ${BUN_IMAGE} AS runtime
# Apply Debian security updates to patch base image CVEs (e.g. openssl, util-linux).
# Pin krb5 to the trixie-security fix (DSA-6650-1, 1.21.3-5+deb13u2) and zstd/libzstd1
# to DSA-6657-1 (1.5.7+dfsg-1+deb13u1). The generic apt-get upgrade already present
# here can be reused from a stale GHA layer cache and leave the image on unfixed
# versions; the pins change this instruction and fail-close if the fixed packages
# are missing. oven/bun:1.4.4 predates both DSAs and does not include the fixes.
# Install nodejs, npm, zstd, and ca-certificates for coding CLI runtimes
# (codex, claude, grok, omp)
RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
         nodejs \
         npm \
         zstd=1.5.7+dfsg-1+deb13u1 \
         curl \
         ca-certificates \
         libgssapi-krb5-2=1.21.3-5+deb13u2 \
         libk5crypto3=1.21.3-5+deb13u2 \
         libkrb5-3=1.21.3-5+deb13u2 \
         libkrb5support0=1.21.3-5+deb13u2 \
         libzstd1=1.5.7+dfsg-1+deb13u1 \
    && rm -rf /var/lib/apt/lists/*

# Install official AI coding CLIs into global PATH (always latest releases):
#   1. codex: @openai/codex@latest
#   2. claude: @anthropic-ai/claude-code@latest
#   3. grok: @xai-official/grok — official npm distribution. Its postinstall extracts
#      the per-platform binary into $GROK_HOME/bin; we pin GROK_HOME to the runtime
#      user's home (/home/bun/.grok) so the binary survives on the state volume and
#      is reachable by the non-root `bun` user. Dist-tag `latest` still points at the
#      retired 0.1.4 line, so the version is resolved at build time to the newest
#      published 1.x release (the active stable channel) — no hardcoded version.
#   4. omp (oh-my-pi): @oh-my-pi/pi-coding-agent — installed from scripts/omp/package.json
#      into /opt/omp (not -g). Its chromium-bidi still declares zod ^3 (CVE-2023-54404,
#      fixed in zod 4.6.6); the root override forces one top-level zod 4.6.6. Drop the
#      override once upstream puppeteer-core/chromium-bidi move to zod 4.
COPY --chown=root:root scripts/omp/package.json /opt/omp/package.json
RUN cd /opt/omp \
    && npm install --no-audit --no-fund \
    && ln -sf /opt/omp/node_modules/.bin/omp /usr/local/bin/omp \
    && rm -rf /root/.npm

# grok's postinstall runs npm config get for its registry with a 5 s timeout.
# On slow linux/arm64 under qemu that npm can outlive the timeout and write a
# debug log into /root/.npm/_logs while rm walks the directory, so a single
# rm -rf fails with "Directory not empty". Retry until the cache is gone
# (bounded), then fail closed.
# Global CLIs (codex, claude, grok) keep their npm -g install.
RUN npm install -g @openai/codex@latest @anthropic-ai/claude-code@latest \
    && GROK_VERSION="$(npm view '@xai-official/grok@>=1.0.0 <2.0.0' version --json | grep -oE '\"[0-9]+\.[0-9]+\.[0-9]+\"' | tail -1 | tr -d '\"')" \
    && GROK_HOME=/home/bun/.grok npm install -g "@xai-official/grok@${GROK_VERSION}" \
    && rm_npm_cache() { \
         n=0; \
         while :; do \
           rm -rf /root/.npm /home/bun/.npm 2>/dev/null || true; \
           if [ ! -e /root/.npm ] && [ ! -e /home/bun/.npm ]; then return 0; fi; \
           n=$((n + 1)); \
           if [ "$n" -ge 10 ]; then rm -rf /root/.npm /home/bun/.npm; return 1; fi; \
           sleep 1; \
         done; \
       } \
    && rm_npm_cache \
    && chmod -R a+rX /home/bun/.grok \
    && ln -sf /home/bun/.grok/bin/grok /usr/local/bin/grok \
    && ln -sf /usr/local/bin/grok /usr/local/bin/agent \
    && grok --version \
    && omp --version

WORKDIR /home/bun/app

ARG UPSTREAM_VERSION
ARG UPSTREAM_COMMIT

# Docker supervises this foreground process (upstream OCX_SERVICE=1).
# OPENCODEX_HOME and CODEX_HOME use incompatible auth.json formats — keep
# both directories. Production k3s remaps CODEX_HOME onto the state PVC
# (`/home/bun/.opencodex/codex-home`); the image default matches upstream.
# Token path stays the Docker-secret mount used by docker run / k3s VSO;
# do not copy upstream's /home/bun/.opencodex/service-api-token default.
ENV NODE_ENV=production \
    OCX_SERVICE=1 \
    OPENCODEX_HOME=/home/bun/.opencodex \
    CODEX_HOME=/home/bun/.codex \
    OCX_API_TOKEN_FILE=/run/secrets/ocx_api_token

COPY --from=build --chown=bun:bun /tmp/opencodex-src/package.json ./package.json
COPY --from=build --chown=bun:bun /tmp/opencodex-src/bun.lock ./bun.lock
COPY --from=build --chown=bun:bun /tmp/opencodex-src/node_modules ./node_modules
COPY --from=build --chown=bun:bun /tmp/opencodex-src/src ./src
COPY --from=build --chown=bun:bun /tmp/opencodex-src/gui/dist ./gui/dist
COPY --from=build --chown=bun:bun /tmp/opencodex-src/bin ./bin
COPY --from=build --chown=bun:bun /tmp/opencodex-src/docker ./docker
COPY --chown=bun:bun scripts/docker-entrypoint.sh ./docker-entrypoint.sh
RUN mkdir -p /home/bun/app/scripts \
    && chmod +x ./docker-entrypoint.sh \
    && install -d -m 0700 -o bun -g bun /home/bun/.opencodex /home/bun/.codex \
    && chown -R bun:bun /home/bun
# Upstream hub seed (runtimeRole=hub, hostname=0.0.0.0). Empty named volumes
# pick this up on first start; a populated k8s PVC keeps operator config —
# entrypoint copies the same file only when config.json is missing.
COPY --from=build --chown=bun:bun --chmod=0600 /tmp/opencodex-src/docker/config.json /home/bun/.opencodex/config.json
COPY --from=build --chown=bun:bun /tmp/opencodex-src/scripts/model-metadata.source.json ./scripts/model-metadata.source.json

# OCI provenance labels: where the code came from, exactly.
LABEL org.opencontainers.image.title="opencodex" \
      org.opencontainers.image.description="Universal provider proxy for OpenAI Codex, Claude Code, Claude Desktop, Grok Build & omp (oh-my-pi)" \
      org.opencontainers.image.url="https://opencodex.me/" \
      org.opencontainers.image.source="https://github.com/lidge-jun/opencodex" \
      org.opencontainers.image.version="${UPSTREAM_VERSION}" \
      org.opencontainers.image.revision="${UPSTREAM_COMMIT}" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.vendor="opencodex contributors"

USER bun

# Fail the image if the cloned src tree does not match the generated
# compatibility manifest (same gate as upstream's source-build Dockerfile).
RUN ["bun", "docker/verify-compatibility.ts"]
RUN ["bun", "-e", "import { readOpenCodexCompatibilityVersion } from './src/routing/compatibility/version.ts'; if (!/^[0-9a-f]{64}$/.test(readOpenCodexCompatibilityVersion() ?? '')) throw new Error('Missing or invalid generated compatibility manifest');"]

VOLUME ["/home/bun/.opencodex", "/home/bun/.codex"]

EXPOSE 10100

HEALTHCHECK --interval=30s --timeout=5s --start-period=45s --retries=3 \
  CMD ["bun", "-e", "const r=await fetch('http://127.0.0.1:10100/healthz');if(!r.ok)process.exit(1)"]

ENTRYPOINT ["/home/bun/app/docker-entrypoint.sh"]
CMD ["bun", "run", "src/cli/index.ts", "start", "--port", "10100"]
