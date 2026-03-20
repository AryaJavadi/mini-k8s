#!/usr/bin/env bash
# demo.sh — Build the demo image, start the cluster, and run load-balancing tests.
set -euo pipefail

MANIFEST="manifest_demo.yaml"
CLUSTER="exa-demo"

# ── Helper ────────────────────────────────────────────────────────────────────
section() { echo; echo "═══════════════════════════════════════════════════════"; echo "  $*"; echo "═══════════════════════════════════════════════════════"; }

section "Building demo image (mini-k8s-demo:latest)"
docker build -t mini-k8s-demo:latest .

section "Tearing down any previous cluster"
cargo run --quiet --bin mini-k8s -- down -m "$MANIFEST" 2>/dev/null || true

section "Starting cluster"
cargo run --quiet --bin mini-k8s -- up -m "$MANIFEST" &
DAEMON_PID=$!
trap 'kill "$DAEMON_PID" 2>/dev/null; cargo run --quiet --bin mini-k8s -- down -m "$MANIFEST" 2>/dev/null' EXIT

echo "Waiting 12 s for cluster to stabilise (image pulls + two-phase pod launch)..."
sleep 12

section "Cluster status"
cargo run --quiet --bin mini-k8s -- status -m "$MANIFEST"

# ── Same-subnet round-robin ───────────────────────────────────────────────────
section "Test 1: same-subnet round-robin  (pod-b → pod-a, direct)"
docker exec "${CLUSTER}-pod-b-0" test_client pod-a --count 10 --strategy round-robin

# ── Cross-subnet via proxy ────────────────────────────────────────────────────
section "Test 2: cross-subnet via proxy  (pod-c → pod-a, via nginx)"
docker exec "${CLUSTER}-pod-c-0" test_client pod-a --count 10 --strategy round-robin

# ── Latency-aware routing ─────────────────────────────────────────────────────
section "Test 3: latency-aware routing  (pod-b → pod-a, fastest)"
docker exec "${CLUSTER}-pod-b-0" test_client pod-a --count 20 --strategy fastest

# ── Firewall enforcement ──────────────────────────────────────────────────────
section "Test 4: firewall enforcement  (pod-c → pod-d, should be blocked)"
docker exec "${CLUSTER}-pod-c-0" test_client pod-d --count 3 \
  && echo "ERROR: Expected firewall block!" \
  || echo "✓ Correctly blocked — no route to pod-d from pod-c."

# ── Self-healing ──────────────────────────────────────────────────────────────
section "Test 5: self-healing after pod-a-0 is killed"
echo "Killing ${CLUSTER}-pod-a-0..."
docker kill "${CLUSTER}-pod-a-0"
echo "Waiting 8 s for reconciliation loop to restart it..."
sleep 8
cargo run --quiet --bin mini-k8s -- status -m "$MANIFEST"
echo
echo "Traffic after self-heal (pod-b → pod-a, should balance across both replicas):"
docker exec "${CLUSTER}-pod-b-0" test_client pod-a --count 10 --strategy round-robin

section "All tests done. Tearing down."
# trap handles teardown
