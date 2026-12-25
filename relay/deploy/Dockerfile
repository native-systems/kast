# Build, from the top of the repository:
#   docker build -f relay/deploy/Dockerfile -t kast-relay .
#
# Run, with the setup key in a file that only root can read, as the line
# KAST_RELAY_SETUP_KEY=<your key> (docs/RELAY.md shows how to make it):
#   sudo docker run -d --name kast-relay -p 127.0.0.1:8787:8787 \
#     -v kast-relay-data:/data --env-file /etc/kast-relay.env kast-relay
#
# The Rust version is the one the project is built and tested with. To move
# to another: change it here and in .github/workflows/ci.yml, to a tag that
# https://hub.docker.com/_/rust lists. Both stages name the same Debian
# release, the current stable one, so that the program runs with the C
# library it was built against: change the two together. The tags still
# move when Debian publishes fixes, which a rebuild is meant to pick up; for
# an image that can be built again byte for byte, add the digest that
# "docker buildx imagetools inspect <tag>" prints, as <tag>@sha256:...
FROM rust:1.100.1-trixie AS build
WORKDIR /src
# The relay is a member of the workspace at the top of the repository, and
# the workspace's Cargo.lock is what fixes the version of every crate. src/
# is the workspace's other package, the Linux client: cargo does not load
# the workspace without it, and does not build it here.
COPY Cargo.toml Cargo.lock ./
COPY src ./src
COPY relay ./relay
RUN cargo build --release --locked -p kast-relay

FROM debian:trixie-slim
RUN useradd --system --home /data --shell /usr/sbin/nologin kast && mkdir /data && chown kast /data
COPY --from=build /src/target/release/kast-relay /usr/local/bin/kast-relay
USER kast
VOLUME /data
EXPOSE 8787
ENTRYPOINT ["kast-relay", "--listen", "0.0.0.0:8787", "--dir", "/data"]
