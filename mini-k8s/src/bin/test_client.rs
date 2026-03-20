//! Test client: demonstrates service discovery and load balancing via ServiceMesh.
//!
//! Usage (run inside a pod with `docker exec`):
//!   test_client <pod_name> [--count N] [--strategy round-robin|fastest] [--interval-ms N]
//!
//! Example:
//!   docker exec exa-demo-pod-c-0 test_client pod-a --count 20 --strategy round-robin

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::{Duration, Instant};

use mini_k8s::client::ServiceMesh;

fn main() {
    let args: Vec<String> = std::env::args().collect();

    // ── Parse arguments ───────────────────────────────────────────────────────
    let mut pod_name: Option<String> = None;
    let mut count: usize = 10;
    let mut strategy = "round-robin".to_string();
    let mut interval_ms: u64 = 0;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--count" => {
                count = args.get(i + 1).and_then(|s| s.parse().ok()).unwrap_or(10);
                i += 2;
            }
            "--strategy" => {
                strategy = args.get(i + 1).cloned().unwrap_or_else(|| "round-robin".into());
                i += 2;
            }
            "--interval-ms" => {
                interval_ms = args.get(i + 1).and_then(|s| s.parse().ok()).unwrap_or(0);
                i += 2;
            }
            s if !s.starts_with("--") && pod_name.is_none() => {
                pod_name = Some(s.to_string());
                i += 1;
            }
            _ => {
                i += 1;
            }
        }
    }

    let pod_name = match pod_name {
        Some(p) => p,
        None => {
            eprintln!(
                "Usage: test_client <pod_name> [--count N] [--strategy round-robin|fastest] [--interval-ms N]"
            );
            std::process::exit(1);
        }
    };

    // ── Build ServiceMesh from env vars ───────────────────────────────────────
    let mesh = ServiceMesh::from_env();

    let replicas = match mesh.replicas(&pod_name) {
        Some(r) if !r.is_empty() => r,
        _ => {
            println!(
                "No route to pod '{}' — not in env vars (firewall may be blocking it).",
                pod_name
            );
            std::process::exit(1);
        }
    };

    // ── Header ────────────────────────────────────────────────────────────────
    println!("Self:     {}", mesh.self_id);
    println!("Target:   {} ({} replica(s))", pod_name, replicas.len());
    println!("Strategy: {}", strategy);
    println!();
    println!(
        "{:<8} {:<20} {:<10} {:<8} {}",
        "Req", "Replica", "Via", "Latency", "Status"
    );
    println!("{}", "─".repeat(58));

    // ── Send requests ─────────────────────────────────────────────────────────
    for n in 1..=count {
        let addr = match strategy.as_str() {
            "fastest" => mesh.resolve_fastest(&pod_name),
            _ => mesh.resolve(&pod_name),
        };

        let addr = match addr {
            Some(a) => a,
            None => {
                println!(
                    "{:<8} {:<20} {:<10} {:<8} all replicas unhealthy",
                    n, "-", "-", "-"
                );
                continue;
            }
        };

        let start = Instant::now();
        let result = http_get(addr, "/");
        let latency_ms = start.elapsed().as_millis() as u64;

        let (status_sym, success) = match &result {
            Ok(_) => ("✓ ok", true),
            Err(e) => {
                let _ = e;
                ("✗ err", false)
            }
        };

        mesh.report(&pod_name, addr, latency_ms, success);

        let replica_label = replica_label_for(&mesh, &pod_name, addr);
        let via_label = if via_proxy_for(&mesh, &pod_name, addr) {
            "proxy"
        } else {
            "direct"
        };

        println!(
            "{:<8} {:<20} {:<10} {:>5}ms   {}",
            n, replica_label, via_label, latency_ms, status_sym
        );

        if interval_ms > 0 {
            std::thread::sleep(Duration::from_millis(interval_ms));
        }
    }

    // ── Summary ───────────────────────────────────────────────────────────────
    println!();
    println!("Summary:");
    println!("{}", "─".repeat(58));
    for s in mesh.status().iter().filter(|s| s.pod_name == pod_name) {
        let via = if s.via_proxy { " (via proxy)" } else { " (direct)  " };
        let health = if s.healthy { "healthy" } else { "UNHEALTHY" };
        println!(
            "  {}-{}{} addr={:<21} {:>3} req  avg {:>4}ms  {} fail  [{}]",
            s.pod_name,
            s.replica_index,
            via,
            s.addr.to_string(),
            s.total_requests,
            s.avg_latency_ms,
            s.total_failures,
            health,
        );
    }
}

// ── HTTP helpers ──────────────────────────────────────────────────────────────

fn http_get(addr: SocketAddr, path: &str) -> Result<String, String> {
    let mut stream =
        TcpStream::connect_timeout(&addr, Duration::from_secs(5)).map_err(|e| e.to_string())?;
    stream
        .set_read_timeout(Some(Duration::from_secs(10)))
        .ok();

    let request = format!(
        "GET {} HTTP/1.0\r\nHost: {}\r\nConnection: close\r\n\r\n",
        path, addr
    );
    stream
        .write_all(request.as_bytes())
        .map_err(|e| e.to_string())?;

    let mut buf = String::new();
    stream.read_to_string(&mut buf).map_err(|e| e.to_string())?;

    // Return the body after the blank header line.
    if let Some(pos) = buf.find("\r\n\r\n") {
        Ok(buf[pos + 4..].to_string())
    } else {
        Ok(buf)
    }
}

fn replica_label_for(mesh: &ServiceMesh, pod_name: &str, addr: SocketAddr) -> String {
    if let Some(replicas) = mesh.replicas(pod_name) {
        for r in replicas {
            if r.addr == addr {
                return format!("{}-{}", pod_name, r.replica_index);
            }
        }
    }
    addr.to_string()
}

fn via_proxy_for(mesh: &ServiceMesh, pod_name: &str, addr: SocketAddr) -> bool {
    mesh.replicas(pod_name)
        .and_then(|rs| rs.iter().find(|r| r.addr == addr))
        .map(|r| r.via_proxy)
        .unwrap_or(false)
}
