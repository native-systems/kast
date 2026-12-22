# Build:  docker build -f relay/deploy/Dockerfile -t kast-relay .
# Run:    docker run -d --name kast-relay -p 127.0.0.1:8787:8787 \
#           -v kast-relay-data:/data -e KAST_RELAY_SETUP_KEY=<your key> kast-relay
FROM rust:1-bookworm AS build
WORKDIR /src
COPY relay ./relay
RUN cargo build --release --manifest-path relay/Cargo.toml

FROM debian:bookworm-slim
RUN useradd --system --home /data --shell /usr/sbin/nologin kast && mkdir /data && chown kast /data
COPY --from=build /src/relay/target/release/kast-relay /usr/local/bin/kast-relay
USER kast
VOLUME /data
EXPOSE 8787
ENTRYPOINT ["kast-relay", "--listen", "0.0.0.0:8787", "--dir", "/data"]
