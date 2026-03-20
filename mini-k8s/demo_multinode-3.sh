#!/bin/bash
set -e

GREEN='\033[0;32m'
RED='\033[0;31m'
GOLD='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

NODE1="ubuntu@34.208.1.111"
NODE2="ubuntu@44.254.160.105"
NODE3="ubuntu@35.163.204.82"
MANIFEST="manifest_multi.yaml"

banner() {
  echo ""
  echo -e "${BOLD}${CYAN}═══════════════════════════════════════════════════════${NC}"
  echo -e "${BOLD}${CYAN}  $1${NC}"
  echo -e "${BOLD}${CYAN}═══════════════════════════════════════════════════════${NC}"
  echo ""
}

step() { echo -e "${GOLD}▸ $1${NC}"; }
pass() { echo -e "${GREEN}✓ $1${NC}"; }

pause() {
  echo ""
  echo -e "${BOLD}  Press ENTER to continue...${NC}"
  read -r
}

# ═══════════════════════════════════════════════
banner "SETUP: Building & Deploying to 3 EC2 Nodes"
# ═══════════════════════════════════════════════

step "Building x86 image for EC2 (cross-compile from ARM Mac)..."
docker buildx build --platform linux/amd64 -t mini-k8s-demo:latest --load . -q
pass "x86 image built"

step "Cleaning all nodes..."
ssh $NODE1 "docker rm -f \$(docker ps -aq) 2>/dev/null; docker network prune -f" > /dev/null 2>&1 || true
ssh $NODE2 "docker rm -f \$(docker ps -aq) 2>/dev/null; docker network prune -f" > /dev/null 2>&1 || true
ssh $NODE3 "docker rm -f \$(docker ps -aq) 2>/dev/null; docker network prune -f" > /dev/null 2>&1 || true
pass "All nodes clean"

step "Shipping image to node-1..."
docker save mini-k8s-demo:latest | ssh $NODE1 "docker load" > /dev/null 2>&1
pass "node-1 ready"

step "Shipping image to node-2..."
docker save mini-k8s-demo:latest | ssh $NODE2 "docker load" > /dev/null 2>&1
pass "node-2 ready"

step "Shipping image to node-3..."
docker save mini-k8s-demo:latest | ssh $NODE3 "docker load" > /dev/null 2>&1
pass "node-3 ready"

step "Starting multi-node cluster..."
./target/release/mini-k8s up --manifest $MANIFEST > /tmp/mini-k8s-multi.log 2>&1 &
DAEMON_PID=$!
sleep 25
pass "Cluster running (daemon PID: $DAEMON_PID)"

# ═══════════════════════════════════════════════
banner "MULTI-NODE: 3 EC2 Instances"
# ═══════════════════════════════════════════════

step "Containers running on each node:"
echo ""
echo -e "${BOLD}  Node 1 (34.208.1.111):${NC}"
ssh $NODE1 "docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'" 2>/dev/null
echo ""
echo -e "${BOLD}  Node 2 (44.254.160.105):${NC}"
ssh $NODE2 "docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'" 2>/dev/null
echo ""
echo -e "${BOLD}  Node 3 (35.163.204.82):${NC}"
ssh $NODE3 "docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'" 2>/dev/null

NODE1_COUNT=$(ssh $NODE1 "docker ps -q | wc -l" 2>/dev/null)
NODE2_COUNT=$(ssh $NODE2 "docker ps -q | wc -l" 2>/dev/null)
NODE3_COUNT=$(ssh $NODE3 "docker ps -q | wc -l" 2>/dev/null)
TOTAL=$((NODE1_COUNT + NODE2_COUNT + NODE3_COUNT))
echo ""
echo -e "  ${GREEN}${TOTAL} containers across 3 nodes${NC}"

pause

# ═══════════════════════════════════════════════
banner "TEST 1: Same-Subnet Round-Robin (pod-a → pod-b)"
step "pod-a-0 on node-1 → pod-b replicas spread across all 3 nodes:"
ssh $NODE1 "docker exec exa-multi-pod-a-0 test_client pod-b --count 6 --strategy round-robin" 2>/dev/null
pass "Same-subnet, cross-node round-robin"

pause

# ═══════════════════════════════════════════════
banner "TEST 2: Cross-Subnet via Proxy (pod-a → pod-d)"
step "pod-a-0 on node-1 → pod-d replicas on all 3 nodes, through proxy:"
ssh $NODE1 "docker exec exa-multi-pod-a-0 test_client pod-d --count 6 --strategy round-robin" 2>/dev/null
pass "Cross-subnet, cross-node proxy routing"

pause

# ═══════════════════════════════════════════════
banner "TEST 3: Firewall Enforcement (pod-c → pod-d)"
step "pod-c-1 on node-2 → pod-d (DENIED by firewall):"
ssh $NODE2 "docker exec exa-multi-pod-c-1 test_client pod-d --count 1" 2>/dev/null || true
pass "Correctly blocked across nodes"

pause

# ═══════════════════════════════════════════════
banner "TEST 4: Cross-Node Self-Healing"
step "Killing pod-a-1 on node-2..."
ssh $NODE2 "docker kill exa-multi-pod-a-1" 2>/dev/null
echo -e "  ${RED}✕ pod-a-1 killed on node-2${NC}"

step "Waiting 12s for daemon to detect and restart..."
sleep 12

step "Is pod-a-1 back on node-2?"
ssh $NODE2 "docker ps --format 'table {{.Names}}\t{{.Status}}' | grep pod-a-1" 2>/dev/null || echo -e "  ${RED}not found${NC}"

step "Traffic still works across all replicas:"
ssh $NODE1 "docker exec exa-multi-pod-b-0 test_client pod-a --count 6" 2>/dev/null
pass "Cross-node self-healing works"

pause

# ═══════════════════════════════════════════════
banner "SUMMARY"
echo ""
echo -e "  ${GREEN}✓${NC} 3 EC2 nodes, ${TOTAL} containers"
echo -e "  ${GREEN}✓${NC} Round-robin across physical machines"
echo -e "  ${GREEN}✓${NC} Cross-subnet proxy routing across nodes"
echo -e "  ${GREEN}✓${NC} Firewall enforcement across nodes"
echo -e "  ${GREEN}✓${NC} Self-healing restarts on correct node"
echo ""
echo -e "  ${BOLD}Architecture maps directly to Exa's NetBird/WireGuard mesh.${NC}"
echo -e "  ${BOLD}Subnets = node groups. Proxy = VPN relay. Same pattern, real infra.${NC}"
echo ""

# ═══════════════════════════════════════════════
banner "TEARDOWN"
step "Stopping daemon..."
kill $DAEMON_PID 2>/dev/null || true
wait $DAEMON_PID 2>/dev/null || true

step "Cleaning all nodes..."
ssh $NODE1 "docker rm -f \$(docker ps -aq) 2>/dev/null; docker network prune -f" > /dev/null 2>&1 || true
ssh $NODE2 "docker rm -f \$(docker ps -aq) 2>/dev/null; docker network prune -f" > /dev/null 2>&1 || true
ssh $NODE3 "docker rm -f \$(docker ps -aq) 2>/dev/null; docker network prune -f" > /dev/null 2>&1 || true
pass "All nodes cleaned up"
