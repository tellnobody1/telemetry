# Build .build/main.uc with make backend. Keep the runner in sync with scripts/setup.sh.
FROM debian:trixie-slim AS unison-amd64
ADD --checksum=sha256:fbac62b4ef3938a35f18e75d6af2548836e8967ec5c91cddf0502f95816823fe https://github.com/unisonweb/unison/releases/download/release/2.0.2/ucm-linux-x64.tar.gz /ucm.tar.gz

FROM debian:trixie-slim AS unison-arm64
ADD --checksum=sha256:1ee5883fd5234d6e752c805f4355d6779c259dd0df0c33a1087ee41459512ad4 https://github.com/unisonweb/unison/releases/download/release/2.0.2/ucm-linux-arm64.tar.gz /ucm.tar.gz

FROM unison-${TARGETARCH} AS runtime
RUN tar -xzf /ucm.tar.gz ./unison/unisonrt

FROM debian:trixie-slim AS collector
WORKDIR /app
COPY --from=runtime /unison/unisonrt .build/ucm/unison/unisonrt
RUN .build/ucm/unison/unisonrt --version
COPY scripts/run.sh scripts/run.sh
RUN install -d -o 1000 -g 1000 /data/errors
ENV ERROR_HISTORY_DIR=/data/errors
USER 1000:1000
ENV BIND_ADDR=0.0.0.0
EXPOSE 8125/udp 8080
ENTRYPOINT ["./scripts/run.sh"]

# The source target includes the dashboard and needs no host build tools.
FROM oven/bun:1.5.0 AS tools
USER root
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl git make unzip libgmp10 libtinfo6 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Makefile ./
COPY scripts/ scripts/

FROM tools AS backend-build
RUN make setup
COPY backend/ backend/
RUN make backend

FROM tools AS web-build
ARG TARGETARCH
RUN set -eu; \
    case "$TARGETARCH" in \
        amd64) arch=x86_64; sha=46f17ec11a31c78aee697c1e588924b8a3c85d72ffbd10690f6b617a331e4bd8 ;; \
        arm64) arch=aarch_64; sha=9a7af4dd2e1fbfd72d84cf8c98733198d0aae28966871e57dca5e90236cc7462 ;; \
        *) exit 1 ;; \
    esac; \
    curl -fsSL --retry 3 "https://github.com/protocolbuffers/protobuf/releases/download/v37.1/protoc-37.1-linux-${arch}.zip" -o /tmp/protoc.zip; \
    echo "$sha  /tmp/protoc.zip" | sha256sum -c -; \
    unzip -q /tmp/protoc.zip -d /usr/local
# Install the pinned compiler directly. Its npm installer requires Node.
COPY web/package.json web/bun.lock web/
RUN set -eu; cd web; bun install --frozen-lockfile --ignore-scripts; \
    case "$TARGETARCH" in \
        amd64) arch=linux64; sha=f4e59f915efeeaa1eceda6c746472f6c790c164dbe0ea54a98b08da330f5cde2 ;; \
        arm64) arch=linux-arm64; sha=6a2ab4b2750d37eff592695c35e73ee3d84d9f0ff644d5ba3e3b46c4602e22d9 ;; \
    esac; \
    curl -fsSL --retry 3 "https://github.com/purescript/purescript/releases/download/v0.15.17/$arch.tar.gz" -o /tmp/purs.tar.gz; \
    echo "$sha  /tmp/purs.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/purs.tar.gz -C /tmp; \
    cp /tmp/purescript/purs node_modules/purescript/purs.bin
COPY proto/ proto/
COPY web/ web/
RUN make web

FROM collector AS from-source
COPY --from=backend-build /src/.build/main.uc .build/main.uc
COPY --from=web-build /src/web/dist/ web/dist/

FROM collector AS prebuilt
COPY .build/main.uc .build/main.uc
