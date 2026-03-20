# mini-k8s

A Rust daemon that orchestrates Docker containers across isolated subnets with proxy-based cross-subnet routing, topology-enforced firewall rules, service discovery via environment variables, and a self-healing reconciliation loop. Built as a ground-up model of how distributed compute clusters manage networking — containers as pods, bridge networks as subnets, nginx as a WireGuard-style relay.

> **Demo video:** `MiniK8sNetwork.mp4` (in root directory) — shows cluster bring-up, traffic flow, firewall enforcement, and self-healing live.

---

## Table of Contents

1. [Quick Start](#quick-start)
2. [Architecture Overview](#architecture-overview)
3. [Traffic Flow — Step by Step](#traffic-flow--step-by-step)
4. [Core Subsystems](#core-subsystems)
   - [Topology-Based Firewall](#1-topology-based-firewall-not-iptables)
   - [Deterministic Port Assignment](#2-deterministic-port-assignment)
   - [Nginx TCP Proxy Generation](#3-nginx-tcp-proxy-generation)
   - [Service Discovery via Env Vars](#4-service-discovery-via-environment-variables)
   - [Self-Healing Reconciliation Loop](#5-self-healing-reconciliation-loop)
   - [Client-Side Load Balancing with EMA](#6-client-side-load-balancing-with-ema)
   - [RPS-Based Autoscaling](#7-rps-based-autoscaling)
   - [Multi-Node Scheduling](#8-multi-node-scheduling)
5. [Manifest Format](#manifest-format)
6. [Project Structure](#project-structure)
7. [Build Stages with Tests](#build-stages-with-tests)
8. [Dependencies](#dependencies)
9. [Design Decisions Q&A](#design-decisions-qa)

---

## Quick Start

**Prerequisites:** Rust, Docker Desktop

```bash
# Clone and build
git clone <repo>
cd mini-k8s
cargo build --release

# Start cluster (runs daemon in foreground, Ctrl-C to stop)
cargo run -- up -m manifest.yaml

# In another terminal: check status
cargo run -- status -m manifest.yaml

# Tear down all containers and networks
cargo run -- down -m manifest.yaml
```

---

## Architecture Overview

```
╔══════════════════════════════════════════════════════════════════╗
║                    mini-k8s daemon (Rust)                        ║
║                                                                  ║
║  ┌─────────────┐  ┌─────────────┐  ┌────────────┐  ┌─────────┐ ║
║  │  Manifest   │  │   Docker    │  │Reconciler  │  │Service  │ ║
║  │  Parser     │  │   Client   │  │ (5s loop)  │  │Registry │ ║
║  │ (serde_yaml)│  │ (bollard)  │  │            │  │         │ ║
║  └──────┬──────┘  └──────┬──────┘  └─────┬──────┘  └────┬────┘ ║
╚═════════╪═══════════════╪════════════════╪══════════════╪══════╝
          │               │                │              │
          └───────────────┴────────────────┴──────────────┘
                                   │
                           Docker API (bollard)
                                   │
          ┌────────────────────────┼────────────────────────┐
          ▼                        ▼                         ▼
   ╔═════════════╗         ╔═════════════╗          ╔═════════════╗
   ║  subnet-1   ║         ║  subnet-2   ║          ║  subnet-3   ║
   ║ 172.20.0/24 ║         ║ 172.21.0/24 ║          ║ 172.22.0/24 ║
   ║             ║         ║             ║          ║             ║
   ║  pod-a-0 ●  ║         ║  pod-c-0 ●  ║          ║  pod-d-0 ●  ║
   ║  pod-a-1 ●  ║         ║  pod-c-1 ●  ║          ║             ║
   ║  pod-b-0 ●  ║         ║             ║          ║             ║
   ╚══════╤══════╝         ╚══════╤══════╝          ╚══════╤══════╝
          │                       │                         │
          └───────────────────────┼─────────────────────────┘
                                  ▼
                        ╔═════════════════╗
                        ║     PROXY       ║
                        ║   (nginx:TCP)   ║
                        ║                 ║
                        ║  subnet-1 ● ────╫── 172.20.0.2
                        ║  subnet-2 ● ────╫── 172.21.0.2
                        ║  subnet-3 ● ────╫── 172.22.0.2
                        ╚═════════════════╝

  Firewall rules:   subnet-2 ✕──✕ subnet-3  (bidirectional deny)

  pod-a → pod-b   : DIRECT    (same subnet, Docker bridge)
  pod-a → pod-c   : VIA PROXY (cross-subnet, allowed)
  pod-a → pod-d   : VIA PROXY (cross-subnet, allowed)
  pod-c → pod-d   : BLOCKED   (firewall deny — no proxy route exists)
```

---

## Traffic Flow — Step by Step

### Frame 1: Same-Subnet Direct Communication

```
  subnet-1 (172.20.0.0/24)
  ┌─────────────────────────────────┐
  │                                 │
  │  pod-a-0           pod-b-0      │
  │  172.20.0.3        172.20.0.5   │
  │      │                 ▲        │
  │      └──── TCP:80 ─────┘        │
  │          (direct, same bridge)  │
  └─────────────────────────────────┘

  Env var in pod-a-0:
    MINI_K8S_POD_B_0=172.20.0.5      ← bare IP, no proxy
```

### Frame 2: Cross-Subnet Allowed (via Proxy)

```
  subnet-1 (172.20.0.0/24)        subnet-2 (172.21.0.0/24)
  ┌───────────────────┐            ┌───────────────────┐
  │  pod-a-0          │            │  pod-c-0          │
  │  172.20.0.3       │            │  172.21.0.4       │
  │      │            │            │       ▲           │
  │      ▼            │            │       │           │
  │  172.20.0.2:9000  │            │  172.21.0.2       │
  └────────┬──────────┘            └────────▲──────────┘
           │          ╔═══════════╗         │
           └─────────►║   PROXY   ╠─────────┘
                      ║  (nginx)  ║
                      ╚═══════════╝
           listen :9000  →  upstream 172.21.0.4:80

  Env var in pod-a-0:
    MINI_K8S_POD_C_0_VIA_PROXY=172.20.0.2:9000   ← proxy IP:port on MY subnet
```

### Frame 3: Cross-Subnet Blocked (Firewall Deny)

```
  subnet-2 (172.21.0.0/24)        subnet-3 (172.22.0.0/24)
  ┌───────────────────┐            ┌───────────────────┐
  │  pod-c-0          │            │  pod-d-0          │
  │  172.21.0.4       │            │  172.22.0.3       │
  │      │            │            │                   │
  │      ▼            │            │                   │
  │  ??? no route     │            │                   │
  └───────────────────┘            └───────────────────┘
         ✕ BLOCKED — no nginx listener for (subnet-2 → pod-d)

  firewall:
    - deny: { from: subnet-2, to: subnet-3 }
    - deny: { from: subnet-3, to: subnet-2 }

  Env var in pod-c-0:
    (nothing for pod-d — variable omitted entirely)
```

### Frame 4: Self-Healing After Container Kill

```
  t=0s  pod-a-0 running    ●  [healthy]
         │
  t=1s  docker kill pod-a-0
         │
  t=0-5s daemon reconciliation loop polls Docker API
         │
  t=5s  reconcile() detects: desired=pod-a-0, actual=missing
         │
  t=5s  force-remove ghost entry, recreate container
         │
  t=6s  pod-a-0 running    ●  [healthy, new container ID]
         │
         └── new env vars injected with fresh registry state
```

---

## Core Subsystems

### 1. Topology-Based Firewall (not iptables)

**File:** [mini-k8s/src/firewall.rs](mini-k8s/src/firewall.rs)

Each subnet is a separate Docker bridge network with a dedicated CIDR. Containers on different Docker networks have **zero connectivity** — they are on different L2 segments with no routing between them. The only container connected to multiple subnets is the proxy.

Firewall deny rules are enforced by **omission**: if subnet-2 → subnet-3 is denied, the proxy simply has no `listen` block for that path. There is no route, therefore no traffic is possible.

```
  ALLOW path:
    manifest has no deny rule for (from=subnet-1, to=subnet-2)
    → proxy port assigned for (subnet-1, pod-c, replica-0)
    → nginx: listen 9000; proxy_pass 172.21.0.4:80;
    → env var MINI_K8S_POD_C_0_VIA_PROXY=172.20.0.2:9000

  DENY path:
    manifest has deny rule for (from=subnet-2, to=subnet-3)
    → can_communicate_directly() returns false
    → port table skips this pair entirely
    → nginx has NO listener
    → env var omitted
    → traffic is physically impossible
```

```rust
// firewall.rs — core predicate
pub fn can_communicate_directly(from: &str, to: &str, rules: &[FirewallRule]) -> bool {
    !rules.iter().any(|r| r.deny.from == from && r.deny.to == to)
}
```

---

### 2. Deterministic Port Assignment

**File:** [mini-k8s/src/proxy.rs](mini-k8s/src/proxy.rs)

The port table is computed by a single function `compute_port_table()` that iterates in a fixed order:

```
for source_subnet in manifest_subnets:       # outer loop
  for target_pod in manifest_pods:           # middle loop
    if same_subnet → skip
    if firewall_deny → skip
    for replica in 0..target_pod.replicas:   # inner loop
      assign port = BASE_PORT + counter
      counter++
```

**Why this matters:** Both the nginx config generator (`compute_proxy_routes`) and the env var builder (`build_env_for_pod`) call `compute_port_table` with the same manifest slices. Because the iteration is deterministic and the manifest is immutable during a run, both modules always agree on the port for any given `(source_subnet, pod_name, replica_index)` triple.

```
Example with manifest above (base port 9000):

  source=subnet-1, pod=pod-c, replica=0  →  port 9000
  source=subnet-1, pod=pod-c, replica=1  →  port 9001
  source=subnet-1, pod=pod-d, replica=0  →  port 9002
  source=subnet-2, pod=pod-a, replica=0  →  port 9003
  source=subnet-2, pod=pod-a, replica=1  →  port 9004
  source=subnet-2, pod=pod-b, replica=0  →  port 9005
  source=subnet-2, pod=pod-d, …          →  SKIPPED (deny rule)
  source=subnet-3, pod=pod-a, replica=0  →  port 9006
  source=subnet-3, pod=pod-a, replica=1  →  port 9007
  source=subnet-3, pod=pod-b, replica=0  →  port 9008
  source=subnet-3, pod=pod-c, …          →  SKIPPED (deny rule)
```

---

### 3. Nginx TCP Proxy Generation

**File:** [mini-k8s/src/proxy.rs](mini-k8s/src/proxy.rs)

The proxy runs in nginx `stream` mode — L4 TCP forwarding, protocol-agnostic. For every allowed `(source_subnet → target_pod_replica)` pair, the generated config has:

```nginx
stream {
    upstream subnet-1--pod-c-0 {
        server 172.21.0.4:80;     # pod-c replica 0's Docker IP on subnet-2
    }
    server {
        listen 9000;              # what pod-a connects to on subnet-1's proxy IP
        proxy_pass subnet-1--pod-c-0;
    }

    upstream subnet-1--pod-c-1 {
        server 172.21.0.5:80;
    }
    server {
        listen 9001;
        proxy_pass subnet-1--pod-c-1;
    }

    # ... and so on for all allowed paths
    # NO entry for subnet-2 → pod-d (firewall deny)
}
```

**Key bollard detail:** Docker only allows attaching one network at container creation time. The proxy is created on subnet-1, then `connect_network()` is called for each remaining subnet *before* `start_container()`. This ensures the proxy has IPs on all subnets before nginx starts.

---

### 4. Service Discovery via Environment Variables

**File:** [mini-k8s/src/registry.rs](mini-k8s/src/registry.rs)

After all containers start, the daemon inspects each one to record its Docker-assigned IP per network. It then generates env vars for each pod at creation time:

```
Pod pod-a-0 (subnet-1) receives:

  MINI_K8S_SELF=pod-a-0

  # Same-subnet pods → direct IP (no proxy)
  MINI_K8S_POD_A_1=172.20.0.4
  MINI_K8S_POD_B_0=172.20.0.5

  # Cross-subnet pods (allowed) → proxy IP:port ON MY SUBNET
  MINI_K8S_POD_C_0_VIA_PROXY=172.20.0.2:9000
  MINI_K8S_POD_C_1_VIA_PROXY=172.20.0.2:9001
  MINI_K8S_POD_D_0_VIA_PROXY=172.20.0.2:9002

  # Firewalled pods → nothing (var is absent, not empty)


Pod pod-c-0 (subnet-2) receives:

  MINI_K8S_SELF=pod-c-0

  # Same-subnet
  MINI_K8S_POD_C_1=172.21.0.5

  # Cross-subnet allowed
  MINI_K8S_POD_A_0_VIA_PROXY=172.21.0.2:9003
  MINI_K8S_POD_A_1_VIA_PROXY=172.21.0.2:9004
  MINI_K8S_POD_B_0_VIA_PROXY=172.21.0.2:9005

  # pod-d (subnet-3) → ABSENT — firewall deny enforced here too
```

The naming convention encodes routing semantics:
- Bare name → direct IP, connect as-is
- `_VIA_PROXY` suffix → address is `proxy_ip:port`, the proxy routes it onward

---

### 5. Self-Healing Reconciliation Loop

**File:** [mini-k8s/src/daemon.rs](mini-k8s/src/daemon.rs)

```
Every 5 seconds:

  1. List all containers with label cluster=<name>
  2. Build set: actual = { container_name → status }
  3. For each desired pod × replica in manifest:
       if not in actual → create
       if in actual but Exited/Dead → force-remove, recreate
  4. Check proxy container:
       if missing/dead → regenerate nginx config, recreate proxy
  5. Run health check (docker exec echo_server --health-check)
       wait up to 30s for container to report healthy
```

```
Timeline visualization:

  t=00s  [reconcile] all containers healthy ✓
  t=05s  [reconcile] all containers healthy ✓
  t=06s  pod-a-0 killed externally
  t=10s  [reconcile] pod-a-0 missing → remove ghost → recreate
  t=11s  pod-a-0 starting...
  t=13s  [wait_for_healthy] pod-a-0 healthy ✓
  t=15s  [reconcile] all containers healthy ✓
```

---

### 6. Client-Side Load Balancing with EMA

**File:** [mini-k8s/src/client.rs](mini-k8s/src/client.rs)

`ServiceMesh` reads `MINI_K8S_*` env vars from within a pod and provides two routing strategies:

**Round-robin** (`resolve`): cycles through healthy replicas in order.

**Latency-aware** (`resolve_fastest`): picks the replica with the lowest exponential moving average latency.

```
EMA formula (α = 0.3):
  new_latency = old_latency × 0.7 + sample_latency × 0.3

  Replica 0:  50ms, 45ms, 60ms, 40ms → EMA converges to ~48ms
  Replica 1:  20ms, 18ms, 22ms, 19ms → EMA converges to ~20ms
  → resolve_fastest always routes to replica 1 until load shifts
```

**Health tracking:**

```
  3 consecutive failures → mark replica unhealthy
  Next success           → reset failure counter, mark healthy again

  [replica-0] req ✓ req ✓ req ✗ req ✗ req ✗ → UNHEALTHY
  [replica-1] gets all traffic
  [replica-0] next req ✓ → HEALTHY again
```

All state uses `AtomicU64` / `AtomicU32` — lock-free, safe to call from multiple threads concurrently.

---

### 7. RPS-Based Autoscaling

**File:** [mini-k8s/src/autoscaler.rs](mini-k8s/src/autoscaler.rs)

Metrics are collected via `docker exec echo_server --metrics` inside each running replica (returns JSON with `requests_per_second`). No network call needed — exec runs inside the container where `127.0.0.1` always resolves.

```
Scale-up trigger:
  total_rps > target_rps × current_replicas × 1.2
  AND current_replicas < max_replicas
  AND time_since_last_scale_up >= scale_up_cooldown (default: 15s)

Scale-down trigger:
  total_rps < target_rps × current_replicas × 0.5
  AND current_replicas > min_replicas (from manifest)
  AND time_since_last_scale_down >= scale_down_cooldown (default: 60s)

Example:
  target_rps=100, current_replicas=2, total_rps=260
  → 260 > 100 × 2 × 1.2 = 240 → SCALE UP to 3

  target_rps=100, current_replicas=3, total_rps=80
  → 80 < 100 × 3 × 0.5 = 150 → SCALE DOWN to 2
```

Cooldown periods prevent scale thrash. The longer scale-down cooldown (60s default) protects against temporary traffic dips.

Manifest autoscale config:

```yaml
pods:
  - name: pod-a
    replicas: 2          # minimum replicas
    autoscale:
      target_rps: 100
      max_replicas: 5
      scale_up_cooldown: 15
      scale_down_cooldown: 60
```

---

### 8. Multi-Node Scheduling

**File:** [mini-k8s/src/node_pool.rs](mini-k8s/src/node_pool.rs)

In multi-node mode, the daemon connects to multiple Docker hosts via TCP API and schedules replicas across them:

```
  Replica placement (round-robin):
    replica_index % num_nodes → node assignment

    pod-a-0 → node-0   (0 % 2 = 0)
    pod-a-1 → node-1   (1 % 2 = 1)
    pod-a-2 → node-0   (2 % 2 = 0)
    pod-a-3 → node-1   (3 % 2 = 1)

  Host port assignment (deterministic):
    port = 9000 + node_index + (subnet_index << 8)

  Image distribution:
    docker save <image> | ssh <node> docker load
    (run once per image per node before scheduling)
```

```
  Multi-node topology:

  ┌─────────────────────────────────────────────────────┐
  │              backbone (10.200.0.0/16)               │
  │                                                     │
  │  ┌──────────────────┐    ┌──────────────────┐       │
  │  │     node-0       │    │     node-1       │       │
  │  │  (Docker TCP)    │    │  (Docker TCP)    │       │
  │  │                  │    │                  │       │
  │  │  pod-a-0  ●      │    │  pod-a-1  ●      │       │
  │  │  pod-c-0  ●      │    │  pod-c-1  ●      │       │
  │  └──────────────────┘    └──────────────────┘       │
  └─────────────────────────────────────────────────────┘
                        proxy (node-0)
```

---

## Manifest Format

```yaml
cluster:
  name: exa-local          # prefix for all container/network names

subnets:
  - name: subnet-1
    cidr: 172.20.0.0/24
  - name: subnet-2
    cidr: 172.21.0.0/24
  - name: subnet-3
    cidr: 172.22.0.0/24

pods:
  - name: pod-a
    image: alpine:latest
    command: ["sh", "-c", "while true; do echo pod-a-$HOSTNAME alive; sleep 5; done"]
    subnet: subnet-1
    replicas: 2
    # optional autoscaler config:
    autoscale:
      target_rps: 100
      max_replicas: 5
      scale_up_cooldown: 15    # seconds
      scale_down_cooldown: 60

  - name: pod-b
    image: alpine:latest
    command: ["sh", "-c", "while true; do echo pod-b alive; sleep 5; done"]
    subnet: subnet-1
    replicas: 1

  - name: pod-c
    image: alpine:latest
    command: ["sh", "-c", "while true; do echo pod-c alive; sleep 5; done"]
    subnet: subnet-2
    replicas: 2

  - name: pod-d
    image: alpine:latest
    command: ["sh", "-c", "while true; do echo pod-d alive; sleep 5; done"]
    subnet: subnet-3
    replicas: 1

firewall:
  - deny:
      from: subnet-2
      to: subnet-3
  - deny:
      from: subnet-3
      to: subnet-2

proxy:
  image: nginx:latest
  subnets:
    - subnet-1
    - subnet-2
    - subnet-3

# optional DNS config
dns:
  image: coredns/coredns:latest
  zone: cluster.local
```

---

## Project Structure

```
K_CITE/
├── README.md                        # This file
├── MiniK8sNetwork.mp4               # Demo video
│
└── mini-k8s/                        # Rust crate
    ├── Cargo.toml                   # bollard, tokio, serde, clap, tracing, anyhow
    ├── Dockerfile                   # Container image for mini-k8s itself
    │
    ├── src/
    │   ├── main.rs                  # CLI entry: up / down / status subcommands
    │   ├── lib.rs                   # Module re-exports
    │   ├── manifest.rs              # YAML schema (ClusterConfig, PodSpec, FirewallRule…)
    │   ├── docker.rs                # Bollard wrappers: networks, containers, proxy
    │   ├── firewall.rs              # can_communicate_directly() + deny logic + tests
    │   ├── proxy.rs                 # compute_port_table(), nginx config generation
    │   ├── registry.rs              # ServiceRegistry: IP tracking, env var builder
    │   ├── daemon.rs                # reconcile loop, self-healing, status, teardown
    │   ├── client.rs                # ServiceMesh: EMA latency, round-robin, health
    │   ├── autoscaler.rs            # RPS-based HPA with cooldown
    │   ├── node_pool.rs             # Multi-node Docker TCP pool, round-robin placement
    │   ├── dns.rs                   # CoreDNS zone file + Corefile generation
    │   └── bin/
    │       ├── echo_server.rs       # Test HTTP server with /metrics and --health-check
    │       └── test_client.rs       # Load test client using MINI_K8S_* env vars
    │
    ├── proxy/
    │   └── nginx.conf.template      # Reference template (actual config is generated)
    │
    ├── manifest.yaml                # Default 3-subnet cluster definition
    ├── manifest_demo.yaml           # Demo configuration
    ├── manifest_multi.yaml          # Multi-node example
    ├── manifest_v3.yaml             # Extended feature demo
    │
    ├── demo.sh                      # Single-node demo script
    ├── demo_multinode.sh            # Multi-node demo
    ├── full_automation.sh           # Automated end-to-end setup
    └── present.sh                   # Presentation demo
```

---

## Build Stages with Tests

### Stage 1 — Manifest Parsing

```bash
cargo run -- up -m manifest.yaml
# Should parse successfully and print cluster name
```

### Stage 2 — Docker Network Creation

```bash
docker network ls | grep exa-local
# exa-local-subnet-1   bridge    local
# exa-local-subnet-2   bridge    local
# exa-local-subnet-3   bridge    local
```

### Stage 3 — Container Lifecycle

```bash
docker ps | grep exa-local
# exa-local-pod-a-0, exa-local-pod-a-1, exa-local-pod-b-0,
# exa-local-pod-c-0, exa-local-pod-c-1, exa-local-pod-d-0

# Same-subnet direct ping works:
docker exec exa-local-pod-a-0 ping -c 2 exa-local-pod-b-0

# Cross-subnet is isolated by topology:
docker exec exa-local-pod-c-0 ping -c 2 -W 2 exa-local-pod-d-0
# ping: bad address 'exa-local-pod-d-0' (not even resolvable — different network)
```

### Stage 4 — Proxy Container & TCP Routing

```bash
# Proxy is on all three networks:
docker inspect exa-local-proxy --format '{{json .NetworkSettings.Networks}}' | python3 -m json.tool

# Generated nginx config:
docker exec exa-local-proxy cat /etc/nginx/nginx.conf

# End-to-end TCP test:
docker exec -d exa-local-pod-d-0 sh -c \
  'while true; do printf "HTTP/1.0 200 OK\r\n\r\nhello from pod-d" | nc -l -p 80; done'
sleep 1
docker exec exa-local-pod-a-0 wget -qO- http://172.20.0.2:9002/
# hello from pod-d
```

### Stage 5 — Service Discovery

```bash
# pod-a-0 (subnet-1) sees everyone except firewalled:
docker exec exa-local-pod-a-0 env | grep MINI_K8S | sort
# MINI_K8S_POD_A_1=172.20.0.4
# MINI_K8S_POD_B_0=172.20.0.5
# MINI_K8S_POD_C_0_VIA_PROXY=172.20.0.2:9000
# MINI_K8S_POD_D_0_VIA_PROXY=172.20.0.2:9002

# pod-c-0 (subnet-2) cannot see pod-d (subnet-3):
docker exec exa-local-pod-c-0 env | grep POD_D
# (empty — var omitted, firewall enforced)
```

### Stage 6 — Self-Healing

```bash
docker kill exa-local-pod-a-0
sleep 6
docker ps | grep pod-a-0
# new pod-a-0 container, uptime ~1s
```

### Stage 7 — Status & Teardown

```bash
cargo run -- status -m manifest.yaml

cargo run -- down -m manifest.yaml
docker ps | grep exa-local         # nothing
docker network ls | grep exa-local # nothing
```

---

## Dependencies

| Crate | Version | Purpose |
|-------|---------|---------|
| `bollard` | 0.18 | Async Docker Engine API client |
| `tokio` | 1.x | Async runtime (full features) |
| `serde` + `serde_yaml` | 1.0 / 0.9 | YAML manifest parsing |
| `clap` | 4.x | CLI subcommands and arguments |
| `tracing` + `tracing-subscriber` | 0.1 | Structured logging with env filter |
| `anyhow` | 1.x | Ergonomic error propagation |
| `tempfile` | 3.x | Temporary nginx config files |
| `tar` + `bytes` | 0.4 / 1.x | Docker image save/load for multi-node |
| `futures-util` | 0.3 | Async stream utilities (exec output) |
| `tiny_http` | 0.12 | Lightweight HTTP server in echo_server |

---

## Design Decisions Q&A

**Why topology-based firewalling instead of iptables?**

Network topology isolation is simpler, more robust, and mirrors real infrastructure. Separate Docker bridge networks have no connectivity by default. The proxy is the only multi-homed container. If there's no proxy route, there's no traffic — no rule can override that. This is exactly how VPC isolation works: you don't add deny rules between VPCs, you simply don't peer them.

**Why a centralized proxy instead of per-subnet proxies?**

Simpler to manage and reason about. A single proxy on all networks guarantees any-to-any routing for allowed paths. The tradeoff is that all cross-subnet traffic flows through one container. A hierarchical approach (per-subnet proxies forwarding to a central relay) would reduce latency for common paths but adds management complexity.

**Why nginx stream mode (L4) instead of L7?**

TCP-level proxying is protocol-agnostic. Pods can run HTTP, gRPC, or custom binary protocols — the proxy doesn't care. The `stream` module does L4 forwarding with minimal overhead: no TLS termination, no HTTP parsing, no buffering beyond what the OS provides.

**How does deterministic port assignment guarantee consistency?**

Both `proxy.rs` and `registry.rs` call `compute_port_table(all_subnets, all_pods, firewall_rules)` with the same manifest slices. The function iterates in a fixed order: `source_subnets × pods × replicas`, skipping same-subnet and denied pairs, assigning `base_port + counter` sequentially. Because the manifest is immutable during a run and iteration is deterministic, both modules always produce the same `(source_subnet, pod_name, replica_index) → port` mapping.

**What happens when a pod dies?**

The reconciliation loop runs every 5 seconds. It lists all containers with the cluster label, compares against the manifest's desired state, and restarts anything missing or dead. The new container gets fresh env vars from the current registry state.

**Why env vars instead of DNS or a sidecar?**

Simplicity. Env vars require no additional infrastructure — no DNS server, no sidecar process, no watched config file. The tradeoff is that env vars are baked in at container creation time, so if a pod IP changes (e.g., after self-heal), other pods' env vars become stale until they are also restarted. The optional CoreDNS integration (`dns.rs`) solves this with zone files that reload every 5 seconds.

**How does this map to real distributed compute infrastructure?**

Subnets = groups of nodes in a WireGuard/NetBird mesh. Proxy = the WireGuard relay/gateway for cross-network traffic. Firewall rules = network policies controlling which segments communicate. The reconciliation loop = a controller watching desired vs. actual state — the same pattern as Kubernetes controllers, just smaller.
