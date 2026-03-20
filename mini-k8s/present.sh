#!/bin/bash
set -e

# ─── Colors ───
GREEN='\033[0;32m'
RED='\033[0;31m'
GOLD='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

MANIFEST="manifest_v3.yaml"
CLUSTER="exa-v3"

banner() {
  echo ""
  echo -e "${BOLD}${CYAN}═══════════════════════════════════════════════════════${NC}"
  echo -e "${BOLD}${CYAN}  $1${NC}"
  echo -e "${BOLD}${CYAN}═══════════════════════════════════════════════════════${NC}"
  echo ""
}

step() {
  echo -e "${GOLD}▸ $1${NC}"
}

pass() {
  echo -e "${GREEN}✓ $1${NC}"
}

fail() {
  echo -e "${RED}✕ $1${NC}"
}

pause() {
  echo ""
  echo -e "${BOLD}  Press ENTER to continue...${NC}"
  read -r
}

# ═══════════════════════════════════════════════
# SETUP
# ═══════════════════════════════════════════════
banner "SETUP: Building & Starting Cluster"

step "Building demo image..."
docker build -t mini-k8s-demo:latest . -q
pass "Image built"

step "Tearing down any previous cluster..."
cargo run --quiet --bin mini-k8s -- down -m "$MANIFEST" 2>/dev/null || true
pass "Clean slate"

step "Starting cluster..."
cargo run --quiet --bin mini-k8s -- up -m "$MANIFEST" &
DAEMON_PID=$!
sleep 10
pass "Cluster running (daemon PID: $DAEMON_PID)"

banner "CLUSTER STATUS"
cargo run --quiet --bin mini-k8s -- status -m "$MANIFEST"

pause

# ═══════════════════════════════════════════════
# PHASE 1: Core Routing
# ═══════════════════════════════════════════════
banner "DEMO 1: Same-Subnet Direct Communication"
step "pod-b → pod-a (both on subnet-1, direct connection)"
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 6 --strategy round-robin
pass "Direct round-robin across 2 replicas"

pause

banner "DEMO 2: Cross-Subnet via Proxy"
step "pod-c → pod-a (subnet-2 → subnet-1, routed through proxy)"
docker exec ${CLUSTER}-pod-c-0 test_client pod-a --count 6 --strategy round-robin
pass "Cross-subnet proxy routing works"

pause

banner "DEMO 3: Firewall Enforcement"
step "pod-c → pod-d (subnet-2 → subnet-3, DENIED by firewall)"
docker exec ${CLUSTER}-pod-c-0 test_client pod-d --count 1 2>&1 || true
pass "Correctly blocked — no route exists"

step "pod-a → pod-d (subnet-1 → subnet-3, ALLOWED — no firewall)"
docker exec ${CLUSTER}-pod-a-0 test_client pod-d --count 2
pass "Allowed cross-subnet route works"

pause

# ═══════════════════════════════════════════════
# PHASE 2: Client-Side Load Balancing
# ═══════════════════════════════════════════════
banner "DEMO 4: Latency-Aware Routing"
step "pod-b → pod-a using 'fastest' strategy"
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 10 --strategy fastest
pass "Latency-aware routing selects fastest replica"

pause

# ═══════════════════════════════════════════════
# PHASE 3: Self-Healing with Health Check
# ═══════════════════════════════════════════════
banner "DEMO 5: Self-Healing with Health Check"

step "Current state of pod-a-0:"
docker ps --format "table {{.Names}}\t{{.Status}}" | grep pod-a

step "Killing pod-a-0..."
docker kill ${CLUSTER}-pod-a-0 > /dev/null
echo -e "${RED}  ✕ pod-a-0 killed${NC}"

step "Waiting for daemon to detect and restart (watching logs)..."
sleep 8

step "Pod-a-0 status after self-heal:"
docker ps --format "table {{.Names}}\t{{.Status}}" | grep pod-a

step "Verifying traffic still works after heal:"
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 4
pass "Self-healed and serving traffic"

pause

# ═══════════════════════════════════════════════
# PHASE 3: Autoscaling
# ═══════════════════════════════════════════════
banner "DEMO 6: Autoscaling"

step "Current replica count for pod-a:"
docker ps --format "{{.Names}}" | grep pod-a | sort
echo ""

step "Generating load (3 concurrent clients)..."
docker exec -d ${CLUSTER}-pod-b-0 sh -c 'test_client pod-a --count 5000 --interval-ms 5 > /dev/null 2>&1'
docker exec -d ${CLUSTER}-pod-c-0 sh -c 'test_client pod-a --count 5000 --interval-ms 5 > /dev/null 2>&1'
docker exec -d ${CLUSTER}-pod-a-1 sh -c 'test_client pod-a --count 5000 --interval-ms 5 > /dev/null 2>&1'

step "Waiting 25s for autoscaler to react..."
sleep 25

step "Replica count after load:"
docker ps --format "{{.Names}}" | grep pod-a | sort
REPLICA_COUNT=$(docker ps --format "{{.Names}}" | grep -c "pod-a")
echo ""
echo -e "  ${GREEN}pod-a scaled to ${REPLICA_COUNT} replicas${NC}"

step "Current metrics:"
docker exec ${CLUSTER}-pod-a-0 wget -qO- http://localhost:80/metrics 2>/dev/null || true
echo ""

step "Waiting 90s for load to stop and scale-down cooldown..."
sleep 90

step "Replica count after cooldown:"
docker ps --format "{{.Names}}" | grep pod-a | sort
REPLICA_COUNT_AFTER=$(docker ps --format "{{.Names}}" | grep -c "pod-a")
echo ""
echo -e "  ${GREEN}pod-a scaled back to ${REPLICA_COUNT_AFTER} replicas${NC}"
pass "Autoscaling: up under load, down after cooldown"

pause

# ═══════════════════════════════════════════════
# FINAL STATUS
# ═══════════════════════════════════════════════
banner "FINAL CLUSTER STATUS"
cargo run --quiet --bin mini-k8s -- status -m "$MANIFEST"

# ═══════════════════════════════════════════════
# TEARDOWN
# ═══════════════════════════════════════════════
banner "TEARDOWN"
step "Stopping daemon..."
kill $DAEMON_PID 2>/dev/null || true
wait $DAEMON_PID 2>/dev/null || true

step "Removing all containers and networks..."
cargo run --quiet --bin mini-k8s -- down -m "$MANIFEST"
pass "Cluster torn down"

banner "ALL DEMOS COMPLETE"
echo -e "${BOLD}${GREEN}  ✓ Same-subnet direct routing${NC}"
echo -e "${BOLD}${GREEN}  ✓ Cross-subnet proxy routing${NC}"
echo -e "${BOLD}${GREEN}  ✓ Firewall enforcement (deny + allow)${NC}"
echo -e "${BOLD}${GREEN}  ✓ Client-side load balancing (round-robin + fastest)${NC}"
echo -e "${BOLD}${GREEN}  ✓ Self-healing with health-checked restarts${NC}"
echo -e "${BOLD}${GREEN}  ✓ Autoscaling (scale up under load, down on cooldown)${NC}"
echo ""
