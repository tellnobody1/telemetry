FROM oven/bun:1.5.0 AS collector
WORKDIR /app
USER bun
ENV BIND_ADDR=0.0.0.0
EXPOSE 8125/udp 8080
ENTRYPOINT ["bun", ".build/collector.mjs"]

# The source target includes the dashboard and needs no host build tools.
FROM oven/bun:1.5.0 AS build
USER root
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl git make unzip libgmp10 libtinfo6 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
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
COPY package.json bun.lock ./
RUN set -eu; bun install --frozen-lockfile --ignore-scripts; \
    case "$TARGETARCH" in \
        amd64) arch=linux64; sha=f4e59f915efeeaa1eceda6c746472f6c790c164dbe0ea54a98b08da330f5cde2 ;; \
        arm64) arch=linux-arm64; sha=6a2ab4b2750d37eff592695c35e73ee3d84d9f0ff644d5ba3e3b46c4602e22d9 ;; \
    esac; \
    curl -fsSL --retry 3 "https://github.com/purescript/purescript/releases/download/v0.15.17/$arch.tar.gz" -o /tmp/purs.tar.gz; \
    echo "$sha  /tmp/purs.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/purs.tar.gz -C /tmp; \
    cp /tmp/purescript/purs node_modules/purescript/purs.bin
COPY Makefile spago.yaml spago.lock ./
COPY scripts/ scripts/
COPY proto/ proto/
COPY backend/ backend/
COPY web/ web/
RUN make build

FROM collector AS from-source
COPY --from=build /src/.build/collector.mjs .build/collector.mjs
COPY --from=build /src/web/dist/ web/dist/

FROM collector AS prebuilt
COPY .build/collector.mjs .build/collector.mjs
