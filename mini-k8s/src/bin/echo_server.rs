//! Lightweight HTTP echo server that runs inside each demo pod.
//!
//! Reads its identity from `MINI_K8S_SELF` and responds with JSON on:
//!   GET /        → pod identity + atomic request counter
//!   GET /health  → uptime
//!   GET /slow    → 2-second delay (for testing latency-aware routing)
//!   GET /metrics → request count, uptime, and requests_per_second

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tiny_http::{Header, Response, Server};

const RPS_WINDOW_SECS: f64 = 10.0;

fn main() {
    // Health-check mode: make one HTTP GET to 127.0.0.1:80/health and exit 0/1.
    // Used by the daemon (via docker exec) to verify the server is up without
    // needing a direct TCP connection from the macOS host to the container.
    if std::env::args().any(|a| a == "--health-check") {
        std::process::exit(health_check_probe());
    }
    if std::env::args().any(|a| a == "--metrics") {
        std::process::exit(metrics_probe());
    }

    let self_name =
        std::env::var("MINI_K8S_SELF").unwrap_or_else(|_| "unknown-0".to_string());
    let (pod_name, replica_index) = parse_self(&self_name);
    let hostname =
        std::env::var("HOSTNAME").unwrap_or_else(|_| self_name.clone());

    let request_count = Arc::new(AtomicU64::new(0));
    let start_time = Instant::now();
    let recent_timestamps = Arc::new(Mutex::new(Vec::<Instant>::new()));

    let server = Server::http("0.0.0.0:80").expect("Failed to bind to 0.0.0.0:80");
    eprintln!(
        "[echo_server] {} (pod={}, replica={}) listening on :80",
        self_name, pod_name, replica_index
    );

    for request in server.incoming_requests() {
        let pod_name = pod_name.clone();
        let hostname = hostname.clone();
        let request_count = Arc::clone(&request_count);
        let recent_timestamps = Arc::clone(&recent_timestamps);
        let start_time = start_time;

        std::thread::spawn(move || {
            handle(request, &pod_name, replica_index, &hostname, &request_count, start_time, &recent_timestamps);
        });
    }
}

fn handle(
    request: tiny_http::Request,
    pod_name: &str,
    replica_index: u32,
    hostname: &str,
    request_count: &Arc<AtomicU64>,
    start_time: Instant,
    recent_timestamps: &Arc<Mutex<Vec<Instant>>>,
) {
    let count = request_count.fetch_add(1, Ordering::Relaxed) + 1;
    let path = request.url().to_string();
    let now = Instant::now();

    // Record this request timestamp for sliding-window RPS
    if let Ok(mut ts) = recent_timestamps.lock() {
        ts.push(now);
    }

    let json_header = Header::from_bytes(b"Content-Type", b"application/json").unwrap();

    let (status_code, body) = match path.trim_end_matches('/') {
        p if p == "/health" || p.starts_with("/health") => {
            let uptime = start_time.elapsed().as_secs();
            (
                200,
                format!(r#"{{"status":"healthy","uptime_secs":{}}}"#, uptime),
            )
        }
        "/metrics" => {
            let uptime_secs = start_time.elapsed().as_secs_f64();
            let rps = sliding_window_rps(recent_timestamps, now);
            (
                200,
                format!(
                    r#"{{"request_count":{},"uptime_secs":{:.3},"requests_per_second":{:.4}}}"#,
                    count, uptime_secs, rps
                ),
            )
        }
        "/slow" => {
            std::thread::sleep(Duration::from_secs(2));
            (
                200,
                format!(
                    r#"{{"pod":"{}","replica":{},"slow":true,"request_count":{}}}"#,
                    pod_name, replica_index, count
                ),
            )
        }
        _ if path == "/" || path.is_empty() => {
            let ts = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or(0);
            (
                200,
                format!(
                    r#"{{"pod":"{}","replica":{},"hostname":"{}","timestamp":{},"request_count":{}}}"#,
                    pod_name, replica_index, hostname, ts, count
                ),
            )
        }
        _ => (404, r#"{"error":"not found"}"#.to_string()),
    };

    let response = Response::from_string(body)
        .with_status_code(status_code)
        .with_header(json_header);
    let _ = request.respond(response);
}

/// GET /metrics from 127.0.0.1:80, strip HTTP headers, print JSON body to
/// stdout, exit 0. The caller (autoscaler via docker exec) captures stdout.
fn metrics_probe() -> i32 {
    use std::io::{Read, Write};
    use std::net::TcpStream;

    let Ok(mut stream) =
        TcpStream::connect_timeout(&"127.0.0.1:80".parse().unwrap(), Duration::from_secs(2))
    else {
        return 1;
    };
    stream.set_read_timeout(Some(Duration::from_secs(2))).ok();
    let req = b"GET /metrics HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    if stream.write_all(req).is_err() {
        return 1;
    }
    let mut buf = Vec::new();
    if stream.read_to_end(&mut buf).is_err() {
        return 1;
    }
    let response = String::from_utf8_lossy(&buf);
    // Strip HTTP headers — body starts after the first blank line.
    let body = if let Some(pos) = response.find("\r\n\r\n") {
        &response[pos + 4..]
    } else {
        response.as_ref()
    };
    print!("{}", body);
    0
}

/// Single HTTP GET to 127.0.0.1:80/health. Returns 0 if the server responds
/// with "200", 1 otherwise. No external dependencies — pure std::net.
fn health_check_probe() -> i32 {
    use std::io::{Read, Write};
    use std::net::TcpStream;

    let Ok(mut stream) =
        TcpStream::connect_timeout(&"127.0.0.1:80".parse().unwrap(), Duration::from_secs(2))
    else {
        return 1;
    };
    stream.set_read_timeout(Some(Duration::from_secs(2))).ok();
    let req = b"GET /health HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    if stream.write_all(req).is_err() {
        return 1;
    }
    let mut buf = [0u8; 256];
    match stream.read(&mut buf) {
        Ok(n) if n > 0 && String::from_utf8_lossy(&buf[..n]).contains("200") => 0,
        _ => 1,
    }
}

/// Compute RPS over the last RPS_WINDOW_SECS using a sliding window.
/// Evicts timestamps older than the window.
fn sliding_window_rps(recent: &Arc<Mutex<Vec<Instant>>>, now: Instant) -> f64 {
    let mut ts = match recent.lock() {
        Ok(g) => g,
        Err(_) => return 0.0,
    };
    let cutoff = now - Duration::from_secs_f64(RPS_WINDOW_SECS);
    ts.retain(|t| *t >= cutoff);
    ts.len() as f64 / RPS_WINDOW_SECS
}

/// Parse `"pod-a-0"` into `("pod-a", 0)`.
fn parse_self(self_name: &str) -> (String, u32) {
    if let Some(pos) = self_name.rfind('-') {
        let suffix = &self_name[pos + 1..];
        if let Ok(replica) = suffix.parse::<u32>() {
            return (self_name[..pos].to_string(), replica);
        }
    }
    (self_name.to_string(), 0)
}
