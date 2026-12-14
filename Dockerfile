# syntax=docker/dockerfile:1

FROM rust:1-alpine AS builder
WORKDIR /src/backend

RUN apk add --no-cache musl-dev gcc make perl

ARG QINGYA_BUILD_VERSION=""
ENV QINGYA_BUILD_VERSION=${QINGYA_BUILD_VERSION}
# 纯静态链接 musl CRT，零宿主机 libc/OpenSSL 动态依赖
ENV RUSTFLAGS="-C target-feature=+crt-static"

COPY backend/ ./
RUN mkdir -p /out \
    && cargo build --release --locked --bin qingya \
    && cp target/release/qingya /out/qingya

FROM alpine:3.21
RUN apk add --no-cache ca-certificates tzdata \
    && mkdir -p /data

COPY --from=builder /out/qingya /usr/local/bin/qingya

# 兼容 QINGYA_* 与旧版 AGENT_STATUS_* 环境变量，并将 :PORT 规范化为 0.0.0.0:PORT
RUN printf '%s\n' \
    '#!/bin/sh' \
    'set -eu' \
    'export QINGYA_ADDR="${QINGYA_ADDR:-${AGENT_STATUS_ADDR:-0.0.0.0:8080}}"' \
    'case "$QINGYA_ADDR" in' \
    '  :*) export QINGYA_ADDR="0.0.0.0${QINGYA_ADDR}" ;;' \
    'esac' \
    '[ -n "${QINGYA_KEY:-}" ] || [ -z "${AGENT_STATUS_KEY:-}" ] || export QINGYA_KEY="${AGENT_STATUS_KEY}"' \
    '[ -n "${QINGYA_DB:-}" ] || [ -z "${AGENT_STATUS_DB:-}" ] || export QINGYA_DB="${AGENT_STATUS_DB}"' \
    '[ -n "${QINGYA_SECRET_KEY:-}" ] || [ -z "${AGENT_STATUS_SECRET_KEY:-}" ] || export QINGYA_SECRET_KEY="${AGENT_STATUS_SECRET_KEY}"' \
    '[ -n "${QINGYA_PUBLIC_URL:-}" ] || [ -z "${AGENT_STATUS_PUBLIC_URL:-}" ] || export QINGYA_PUBLIC_URL="${AGENT_STATUS_PUBLIC_URL}"' \
    '[ -n "${QINGYA_RELEASE_REPO:-}" ] || [ -z "${AGENT_STATUS_RELEASE_REPO:-}" ] || export QINGYA_RELEASE_REPO="${AGENT_STATUS_RELEASE_REPO}"' \
    '[ -n "${QINGYA_RELEASE_BASE_URL:-}" ] || [ -z "${AGENT_STATUS_RELEASE_BASE_URL:-}" ] || export QINGYA_RELEASE_BASE_URL="${AGENT_STATUS_RELEASE_BASE_URL}"' \
    'if [ "$#" -eq 0 ]; then' \
    '  exec /usr/local/bin/qingya serve --addr "$QINGYA_ADDR"' \
    'fi' \
    'exec /usr/local/bin/qingya "$@"' \
    > /usr/local/bin/qingya-entrypoint.sh \
    && chmod 755 /usr/local/bin/qingya-entrypoint.sh

ENV QINGYA_ADDR=0.0.0.0:8080
ENV QINGYA_DB=/data/qingya.db
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
    CMD wget -qO- "http://127.0.0.1:${QINGYA_ADDR##*:}/healthz" >/dev/null || exit 1

ENTRYPOINT ["/usr/local/bin/qingya-entrypoint.sh"]
CMD ["serve"]
