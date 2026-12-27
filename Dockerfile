# Build .build/main.uc with make backend. Keep the runner in sync with scripts/setup.sh.
FROM debian:trixie-slim AS unison-amd64
ADD --checksum=sha256:fbac62b4ef3938a35f18e75d6af2548836e8967ec5c91cddf0502f95816823fe https://github.com/unisonweb/unison/releases/download/release/2.0.2/ucm-linux-x64.tar.gz /ucm.tar.gz

FROM debian:trixie-slim AS unison-arm64
ADD --checksum=sha256:1ee5883fd5234d6e752c805f4355d6779c259dd0df0c33a1087ee41459512ad4 https://github.com/unisonweb/unison/releases/download/release/2.0.2/ucm-linux-arm64.tar.gz /ucm.tar.gz

FROM unison-${TARGETARCH} AS runtime
RUN tar -xzf /ucm.tar.gz ./unison/unisonrt

FROM debian:trixie-slim
WORKDIR /app
COPY --from=runtime /unison/unisonrt .build/ucm/unison/unisonrt
RUN .build/ucm/unison/unisonrt --version
COPY scripts/run.sh scripts/run.sh
COPY .build/main.uc .build/main.uc
USER 1000:1000
ENV BIND_ADDR=0.0.0.0
EXPOSE 8125/udp 8080
ENTRYPOINT ["./scripts/run.sh"]
