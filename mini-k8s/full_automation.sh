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

# ─── PowerPoint Control ───
PPTX_PATH="$(cd "$(dirname "$0")" && pwd)/mini-k8s-presentation.pptx"

ppt_open() {
  osascript <<'APPLESCRIPT' 2>/dev/null || true
    tell application "Microsoft PowerPoint"
      activate
    end tell
APPLESCRIPT
  sleep 1
  open "$PPTX_PATH"
  sleep 3
  # Start slideshow with Cmd+Shift+Return (standard PPT Mac shortcut)
  osascript -e '
    tell application "Microsoft PowerPoint" to activate
    delay 0.5
    tell application "System Events"
      keystroke return using {command down, shift down}
    end tell
  ' 2>/dev/null || true
  sleep 2
}

ppt_goto() {
  # Type the slide number then Enter to jump to that slide during slideshow
  osascript -e "
    tell application \"Microsoft PowerPoint\" to activate
    delay 0.3
    tell application \"System Events\"
      keystroke \"$1\"
      keystroke return
    end tell
  " 2>/dev/null || true
}

ppt_next() {
  osascript -e '
    tell application "Microsoft PowerPoint" to activate
    delay 0.3
    tell application "System Events"
      key code 124
    end tell
  ' 2>/dev/null || true
}

ppt_quit() {
  osascript -e '
    tell application "Microsoft PowerPoint" to activate
    delay 0.3
    tell application "System Events"
      keystroke "." using {command down}
    end tell
  ' 2>/dev/null || true
}

# ─── Helpers ───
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

wait_sec() {
  local secs=$1
  local msg=${2:-""}
  for ((i=secs; i>0; i--)); do
    echo -ne "\r${GOLD}  ${msg} (${i}s)  ${NC}"
    sleep 1
  done
  echo ""
}

# ═══════════════════════════════════════════════
# SETUP
# ═══════════════════════════════════════════════
banner "SETUP"

step "Building demo image..."
docker build -t mini-k8s-demo:latest . -q
pass "Image built"

step "Killing any old daemon..."
pkill -f "mini-k8s.*up.*$MANIFEST" 2>/dev/null || true
sleep 1

step "Force-removing all stale cluster containers..."
docker ps -a --filter "label=mini-k8s.cluster=$CLUSTER" -q | xargs docker rm -f 2>/dev/null || true
sleep 1

step "Removing stale networks..."
for net in $(docker network ls --filter "label=mini-k8s.cluster=$CLUSTER" -q 2>/dev/null); do
  docker network rm "$net" 2>/dev/null || true
done
docker network rm "${CLUSTER}-backbone" 2>/dev/null || true

step "Starting cluster daemon..."
cargo run --quiet --bin mini-k8s -- up -m "$MANIFEST" > /tmp/mini-k8s-daemon.log 2>&1 &
DAEMON_PID=$!
wait_sec 10 "Cluster starting"
pass "Cluster running (PID: $DAEMON_PID)"

step "Opening presentation..."
ppt_open
pass "Slideshow started"

# ═══════════════════════════════════════════════
# SLIDE 1 — Title
# ═══════════════════════════════════════════════
ppt_goto 1
banner "mini-k8s — A Local Container Orchestrator in Rust"
wait_sec 5 "Title"

# SLIDE 2 — Problem
ppt_next
banner "The Problem"
echo "  Exa: one cluster, nodes across AWS + bare metal + private networks."
echo "  Some talk directly. Others need encrypted tunnels. Firewall rules vary."
wait_sec 8 ""

# SLIDE 3 — Architecture
ppt_next
banner "Architecture Overview"
echo "  5 routing scenarios: direct, cross-subnet, proxy, blocked, self-heal"
wait_sec 8 ""

# SLIDE 4 — Manifest
ppt_next
banner "System 1: Declarative Manifest"
echo "  YAML → serde → Rust types. Validate before touching Docker."
wait_sec 6 ""

# SLIDE 5 — Network Isolation
ppt_next
banner "System 2: Network Isolation"
cargo run --quiet --bin mini-k8s -- status -m "$MANIFEST"
wait_sec 6 ""

# SLIDE 6 — Proxy
ppt_next
banner "System 3: Centralized Proxy"
step "nginx stream config (first 15 lines):"
docker exec ${CLUSTER}-proxy cat /etc/nginx/nginx.conf | head -15
wait_sec 6 ""

# SLIDE 7 — Service Mesh
ppt_next
banner "System 4: Client-Side Service Mesh"
step "Round-robin: pod-b → pod-a (same subnet, direct):"
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 6 --strategy round-robin
echo ""
step "Round-robin: pod-c → pod-a (cross-subnet, via proxy):"
docker exec ${CLUSTER}-pod-c-0 test_client pod-a --count 6 --strategy round-robin
wait_sec 3 ""

# SLIDE 8 — Self-Healing
ppt_next
banner "System 5: Self-Healing"
step "Killing pod-a-0..."
docker kill ${CLUSTER}-pod-a-0 > /dev/null 2>&1
echo -e "  ${RED}✕ pod-a-0 killed${NC}"
wait_sec 8 "Daemon detecting and restarting"
docker ps --format "table {{.Names}}\t{{.Status}}" | grep pod-a
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 4
pass "Self-healed"
wait_sec 3 ""

# SLIDE 9 — Demo Results
ppt_next
banner "Live Results"
step "Firewall: pod-c → pod-d (DENIED):"
docker exec ${CLUSTER}-pod-c-0 test_client pod-d --count 1 2>&1 || true
echo ""
step "Allowed: pod-a → pod-d:"
docker exec ${CLUSTER}-pod-a-0 test_client pod-d --count 2
echo ""
step "Latency-aware:"
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 10 --strategy fastest
wait_sec 3 ""

# SLIDE 10 — Challenges
ppt_next
banner "Challenges & Iterations"
echo "  • Firewall: topology → iptables"
echo "  • Proxy scope: too broad → precise per (src_subnet, pod, replica)"
echo "  • Env vars: missing routes → direct IP / VIA_PROXY / nothing"
echo "  • macOS Docker: can't reach container IPs → docker exec pattern"
wait_sec 8 ""

# SLIDE 11 — What's Next
ppt_next
banner "What's Next — now let's show what we built..."
wait_sec 4 ""

# SLIDE 12 — Health-Checked Restarts
ppt_next
banner "Feature: Health-Checked Restarts"
step "Killing pod-a-0..."
docker kill ${CLUSTER}-pod-a-0 > /dev/null 2>&1
echo -e "  ${RED}✕ killed${NC}"
wait_sec 8 "Daemon: restart → poll /health → confirm"
step "Health check logs:"
grep -E "health|healthy|Health" /tmp/mini-k8s-daemon.log | tail -3
docker exec ${CLUSTER}-pod-b-0 test_client pod-a --count 2
pass "Health-checked restart works"
wait_sec 3 ""

# SLIDE 13 — iptables Firewall
ppt_next
banner "Feature: Real iptables Firewall"
step "Backbone IPs (all pods routable):"
echo "  pod-a-0: $(docker inspect ${CLUSTER}-pod-a-0 --format '{{(index .NetworkSettings.Networks "'${CLUSTER}'-backbone").IPAddress}}' 2>/dev/null || echo 'N/A')"
echo "  pod-c-0: $(docker inspect ${CLUSTER}-pod-c-0 --format '{{(index .NetworkSettings.Networks "'${CLUSTER}'-backbone").IPAddress}}' 2>/dev/null || echo 'N/A')"
echo "  pod-d-0: $(docker inspect ${CLUSTER}-pod-d-0 --format '{{(index .NetworkSettings.Networks "'${CLUSTER}'-backbone").IPAddress}}' 2>/dev/null || echo 'N/A')"
step "pod-a → pod-d (allowed):"
docker exec ${CLUSTER}-pod-a-0 test_client pod-d --count 1
step "pod-c → pod-d (iptables DROP):"
docker exec ${CLUSTER}-pod-c-0 test_client pod-d --count 1 2>&1 || true
pass "iptables enforcement"
wait_sec 3 ""

# SLIDE 14 — DNS
ppt_next
banner "Feature: DNS Service Discovery"
step "nslookup pod-a.cluster.local:"
docker exec ${CLUSTER}-pod-b-0 nslookup pod-a.cluster.local 2>/dev/null | grep -E "Name:|Address:" | head -4
echo ""
step "HTTP via DNS name:"
docker exec ${CLUSTER}-pod-b-0 wget -qO- http://pod-a.cluster.local:80/
echo ""
echo ""
step "Kill pod-a-0, verify DNS updates..."
docker kill ${CLUSTER}-pod-a-0 > /dev/null 2>&1
wait_sec 10 "Restart + DNS zone regen"
docker exec ${CLUSTER}-pod-b-0 wget -qO- http://pod-a.cluster.local:80/
echo ""
pass "DNS auto-updated"
wait_sec 3 ""

# SLIDE 15 — Autoscaling
ppt_next
banner "Feature: Autoscaling"
step "Current replicas:"
docker ps --format "{{.Names}}" | grep pod-a | sort
echo ""
step "Generating load..."
docker exec -d ${CLUSTER}-pod-b-0 sh -c 'test_client pod-a --count 5000 --interval-ms 5 > /dev/null 2>&1'
docker exec -d ${CLUSTER}-pod-c-0 sh -c 'test_client pod-a --count 5000 --interval-ms 5 > /dev/null 2>&1'
docker exec -d ${CLUSTER}-pod-a-1 sh -c 'test_client pod-a --count 5000 --interval-ms 5 > /dev/null 2>&1'
wait_sec 25 "Autoscaler reacting"
step "After load:"
docker ps --format "{{.Names}}" | grep pod-a | sort
SCALED=$(docker ps --format "{{.Names}}" | grep -c "pod-a")
echo -e "  ${GREEN}→ ${SCALED} replicas${NC}"
step "Scale events:"
grep -i "scale" /tmp/mini-k8s-daemon.log | tail -5
echo ""
step "Waiting for scale-down..."
wait_sec 75 "Cooldown"
step "After cooldown:"
docker ps --format "{{.Names}}" | grep pod-a | sort
FINAL=$(docker ps --format "{{.Names}}" | grep -c "pod-a")
echo -e "  ${GREEN}→ ${FINAL} replicas (back to minimum)${NC}"
pass "Autoscaling complete"
wait_sec 3 ""

# SLIDE 16 — Closing
ppt_next
banner "ALL FEATURES DEMONSTRATED"
echo ""
echo -e "  ${GREEN}✓${NC} Declarative YAML manifest"
echo -e "  ${GREEN}✓${NC} Subnet isolation (Docker networks)"
echo -e "  ${GREEN}✓${NC} Centralized proxy (nginx TCP stream)"
echo -e "  ${GREEN}✓${NC} Firewall (topology + iptables)"
echo -e "  ${GREEN}✓${NC} Client-side load balancing"
echo -e "  ${GREEN}✓${NC} DNS service discovery"
echo -e "  ${GREEN}✓${NC} Health-checked self-healing"
echo -e "  ${GREEN}✓${NC} Autoscaling"
echo ""

# CLEANUP
banner "TEARDOWN"
kill $DAEMON_PID 2>/dev/null || true
wait $DAEMON_PID 2>/dev/null || true
cargo run --quiet --bin mini-k8s -- down -m "$MANIFEST" 2>/dev/null || true
ppt_quit
pass "Done."
