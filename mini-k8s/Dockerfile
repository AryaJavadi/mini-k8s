# ── Stage 1: Build ────────────────────────────────────────────────────────────
FROM rust:latest AS builder

WORKDIR /app
COPY . .

# Build both demo binaries (echo_server needs the tiny_http feature flag).
RUN cargo build --release --bin echo_server --features echo_server \
 && cargo build --release --bin test_client

# ── Stage 2: Runtime ──────────────────────────────────────────────────────────
FROM debian:bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      wget \
      iputils-ping \
      dnsutils \
 && rm -rf /var/lib/apt/lists/*

COPY --from=builder /app/target/release/echo_server  /usr/local/bin/echo_server
COPY --from=builder /app/target/release/test_client  /usr/local/bin/test_client

# Pods run the echo server by default; test_client is invoked via `docker exec`.
CMD ["echo_server"]
