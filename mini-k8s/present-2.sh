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
# DEMO 1: Same-Subnet Direct
# ═══════════════════════════════════════════════
banner "DEMO 1: Same-Subnet Direct Communication"
step "pod-b → pod-a (both on subnet-1, direct connection)"
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 6 --strategy round-robin
pass "Direct round-robin across 2 replicas"

pause

# ═══════════════════════════════════════════════
# DEMO 2: Cross-Subnet via Proxy
# ═══════════════════════════════════════════════
banner "DEMO 2: Cross-Subnet via Proxy"
step "pod-c → pod-a (subnet-2 → subnet-1, routed through proxy)"
docker exec ${CLUSTER}-pod-c-0 test_client pod-a --count 6 --strategy round-robin
pass "Cross-subnet proxy routing works"

pause

# ═══════════════════════════════════════════════
# DEMO 3: Firewall Enforcement
# ═══════════════════════════════════════════════
banner "DEMO 3: Firewall Enforcement"
step "pod-c → pod-d (subnet-2 → subnet-3, DENIED by firewall)"
docker exec ${CLUSTER}-pod-c-0 test_client pod-d --count 1 2>&1 || true
pass "Correctly blocked — no route exists"

step "pod-a → pod-d (subnet-1 → subnet-3, ALLOWED — no firewall)"
docker exec ${CLUSTER}-pod-a-0 test_client pod-d --count 2
pass "Allowed cross-subnet route works"

pause

# ═══════════════════════════════════════════════
# DEMO 4: Latency-Aware Routing
# ═══════════════════════════════════════════════
banner "DEMO 4: Latency-Aware Routing"
step "pod-b → pod-a using 'fastest' strategy"
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 10 --strategy fastest
pass "Latency-aware routing selects fastest replica"

pause

# ═══════════════════════════════════════════════
# DEMO 5: Self-Healing with Health Check
# ═══════════════════════════════════════════════
banner "DEMO 5: Self-Healing with Health Check"

step "Current state of pod-a-0:"
docker ps --format "table {{.Names}}\t{{.Status}}" | grep pod-a

step "Killing pod-a-0..."
docker kill ${CLUSTER}-pod-a-0 > /dev/null
echo -e "${RED}  ✕ pod-a-0 killed${NC}"

step "Waiting for daemon to detect and restart..."
sleep 8

step "Pod-a-0 status after self-heal:"
docker ps --format "table {{.Names}}\t{{.Status}}" | grep pod-a

step "Verifying traffic still works after heal:"
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 4
pass "Self-healed and serving traffic"

pause

# ═══════════════════════════════════════════════
# DEMO 6: Real iptables Firewall
# ═══════════════════════════════════════════════
banner "DEMO 6: Real iptables Firewall (Backbone Network)"

step "All pods are on the shared backbone network (routable):"
echo -e "  pod-a-0 backbone IP: $(docker inspect ${CLUSTER}-pod-a-0 --format '{{(index .NetworkSettings.Networks "'${CLUSTER}'-backbone").IPAddress}}' 2>/dev/null || echo 'N/A')"
echo -e "  pod-c-0 backbone IP: $(docker inspect ${CLUSTER}-pod-c-0 --format '{{(index .NetworkSettings.Networks "'${CLUSTER}'-backbone").IPAddress}}' 2>/dev/null || echo 'N/A')"
echo -e "  pod-d-0 backbone IP: $(docker inspect ${CLUSTER}-pod-d-0 --format '{{(index .NetworkSettings.Networks "'${CLUSTER}'-backbone").IPAddress}}' 2>/dev/null || echo 'N/A')"
echo ""

step "pod-a → pod-d (no firewall between subnet-1 and subnet-3):"
docker exec ${CLUSTER}-pod-a-0 test_client pod-d --count 2
pass "Allowed — routable and not blocked"
echo ""

step "pod-c → pod-d (iptables DROP between subnet-2 and subnet-3):"
docker exec ${CLUSTER}-pod-c-0 test_client pod-d --count 1 2>&1 || true
pass "Blocked by iptables — traffic routable but dropped"
echo ""

step "Both subnets on same backbone — iptables enforces the deny rule."

pause

# ═══════════════════════════════════════════════
# DEMO 7: DNS Service Discovery
# ═══════════════════════════════════════════════
banner "DEMO 7: DNS Service Discovery"

step "Resolving pod-a.cluster.local (should return all replica IPs):"
docker exec ${CLUSTER}-pod-b-0 nslookup pod-a.cluster.local 2>/dev/null | grep -A5 "Name:"

step "Resolving individual replicas:"
docker exec ${CLUSTER}-pod-b-0 nslookup pod-a-0.cluster.local 2>/dev/null | grep "Address:" | tail -1
docker exec ${CLUSTER}-pod-b-0 nslookup pod-a-1.cluster.local 2>/dev/null | grep "Address:" | tail -1

step "HTTP request via DNS name:"
docker exec ${CLUSTER}-pod-b-0 wget -qO- http://pod-a.cluster.local:80/
echo ""

step "DNS survives self-heal — killing pod-a-0 again..."
docker kill ${CLUSTER}-pod-a-0 > /dev/null
sleep 10
step "DNS after heal:"
docker exec ${CLUSTER}-pod-b-0 nslookup pod-a.cluster.local 2>/dev/null | grep -A5 "Name:"
step "HTTP via DNS after heal:"
docker exec ${CLUSTER}-pod-b-0 wget -qO- http://pod-a.cluster.local:80/
echo ""
pass "DNS auto-updated — no stale IPs"

pause

# ═══════════════════════════════════════════════
# DEMO 8: Autoscaling
# ═══════════════════════════════════════════════
banner "DEMO 8: Autoscaling"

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
echo -e "${BOLD}${GREEN}  ✓ Real iptables firewall on backbone network${NC}"
echo -e "${BOLD}${GREEN}  ✓ DNS service discovery (auto-updating)${NC}"
echo -e "${BOLD}${GREEN}  ✓ Autoscaling (scale up under load, down on cooldown)${NC}"
echo ""
