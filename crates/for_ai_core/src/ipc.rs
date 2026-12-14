use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::time::{Duration, Instant};

#[cfg(unix)]
use std::os::unix::net::UnixStream;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IpcTarget {
    UnixSocket(PathBuf),
    LoopbackTcp {
        host: String,
        port: u16,
        base_path: String,
    },
}

#[derive(Debug, Clone)]
pub struct IpcResponse {
    pub ok: bool,
    pub status_code: u16,
    pub transport: String,
    pub latency_us: u128,
    pub body: String,
    pub error: String,
}

impl IpcResponse {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"ok\":{},\"statusCode\":{},\"transport\":\"{}\",\"latencyUs\":{},\"body\":{},\"error\":\"{}\"}}",
            self.ok,
            self.status_code,
            json_escape(&self.transport),
            self.latency_us,
            if self.body.trim_start().starts_with('{') || self.body.trim_start().starts_with('[') {
                self.body.clone()
            } else {
                format!("\"{}\"", json_escape(&self.body))
            },
            json_escape(&self.error),
        )
    }
}

pub fn json_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 8);
    for ch in input.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out
}

/// Build a compact local socket/IPC envelope for `for_ai`, `only_chat`, and `aieb` (Mac Auto Router).
pub fn build_ipc_envelope_json(
    action: &str,
    payload_json: &str,
    source: &str,
    target: &str,
    router_target: &str,
) -> String {
    let src = if source.trim().is_empty() { "for_ai" } else { source.trim() };
    let dst = if target.trim().is_empty() { "only_chat" } else { target.trim() };
    let router = if router_target.trim().is_empty() { "aieb" } else { router_target.trim() };
    let act = if action.trim().is_empty() { "ingest" } else { action.trim() };
    let trimmed_payload = payload_json.trim();
    let payload_literal = if trimmed_payload.is_empty() {
        "{}"
    } else if trimmed_payload.starts_with('{') || trimmed_payload.starts_with('[') {
        trimmed_payload
    } else {
        "{}"
    };
    let transport = if cfg!(unix) {
        "unix_or_tcp_nodelay"
    } else {
        "tcp_nodelay"
    };

    format!(
        "{{\"v\":1,\"source\":\"{}\",\"target\":\"{}\",\"router\":\"{}\",\"action\":\"{}\",\"transport\":\"{}\",\"rustCore\":true,\"payload\":{}}}",
        json_escape(src),
        json_escape(dst),
        json_escape(router),
        json_escape(act),
        transport,
        payload_literal,
    )
}

/// Parse a local IPC endpoint (`unix:///path/to.sock` or `http://127.0.0.1:8899`).
/// Rejects non-local hosts to prevent accidental external traffic.
pub fn parse_local_target(endpoint: &str) -> Result<IpcTarget, String> {
    let trimmed = endpoint.trim();
    if let Some(rest) = trimmed.strip_prefix("unix://") {
        if rest.is_empty() {
            return Err("empty_unix_socket_path".to_string());
        }
        return Ok(IpcTarget::UnixSocket(PathBuf::from(rest)));
    }

    let without_scheme = trimmed
        .strip_prefix("http://")
        .ok_or_else(|| "unsupported_scheme_only_http_or_unix_allowed".to_string())?;

    let (host_port, base_path) = match without_scheme.find('/') {
        Some(idx) => (&without_scheme[..idx], &without_scheme[idx..]),
        None => (without_scheme, ""),
    };

    let (host, port) = match host_port.rsplit_once(':') {
        Some((h, p)) => {
            let parsed_port = p
                .parse::<u16>()
                .map_err(|_| "invalid_port".to_string())?;
            (h, parsed_port)
        }
        None => (host_port, 8899),
    };

    if host != "127.0.0.1" && host != "localhost" && host != "::1" && host != "[::1]" {
        return Err(format!("non_local_host_rejected:{}", host));
    }

    let normalized_host = if host == "localhost" {
        "127.0.0.1".to_string()
    } else {
        host.trim_matches(|c| c == '[' || c == ']').to_string()
    };

    Ok(IpcTarget::LoopbackTcp {
        host: normalized_host,
        port,
        base_path: base_path.trim_end_matches('/').to_string(),
    })
}

fn format_http_post(host_header: &str, path: &str, bearer_token: &str, body_json: &str) -> Vec<u8> {
    let normalized_path = if path.starts_with('/') {
        path.to_string()
    } else {
        format!("/{}", path)
    };
    let mut req = String::with_capacity(256 + body_json.len());
    req.push_str(&format!("POST {} HTTP/1.1\r\n", normalized_path));
    req.push_str(&format!("Host: {}\r\n", host_header));
    req.push_str("Content-Type: application/json\r\n");
    if !bearer_token.trim().is_empty() {
        req.push_str(&format!("Authorization: Bearer {}\r\n", bearer_token.trim()));
    }
    req.push_str(&format!("Content-Length: {}\r\n", body_json.len()));
    req.push_str("Connection: close\r\n\r\n");
    req.push_str(body_json);
    req.into_bytes()
}

fn read_http_response<R: Read>(stream: R) -> Result<(u16, String), String> {
    let mut reader = BufReader::new(stream);
    let mut status_line = String::new();
    let n = reader
        .read_line(&mut status_line)
        .map_err(|e| format!("read_status_failed:{}", e))?;
    if n == 0 {
        return Err("empty_http_response".to_string());
    }
    let status_code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .ok_or_else(|| format!("invalid_status_line:{}", status_line.trim()))?;

    let mut content_length: Option<usize> = None;
    let mut is_chunked = false;
    loop {
        let mut line = String::new();
        let bytes = reader
            .read_line(&mut line)
            .map_err(|e| format!("read_header_failed:{}", e))?;
        if bytes == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim().to_ascii_lowercase();
            let val = v.trim();
            if key == "content-length" {
                content_length = val.parse::<usize>().ok();
            } else if key == "transfer-encoding" && val.to_ascii_lowercase().contains("chunked") {
                is_chunked = true;
            }
        }
    }

    let body = if is_chunked {
        let mut out = Vec::new();
        loop {
            let mut size_line = String::new();
            let b = reader
                .read_line(&mut size_line)
                .map_err(|e| format!("read_chunk_size_failed:{}", e))?;
            if b == 0 {
                break;
            }
            let hex_part = size_line.split(';').next().unwrap_or("").trim();
            let chunk_size = usize::from_str_radix(hex_part, 16).unwrap_or(0);
            if chunk_size == 0 {
                break;
            }
            let mut buf = vec![0u8; chunk_size];
            reader
                .read_exact(&mut buf)
                .map_err(|e| format!("read_chunk_body_failed:{}", e))?;
            out.extend_from_slice(&buf);
            let mut crlf = String::new();
            let _ = reader.read_line(&mut crlf);
        }
        String::from_utf8_lossy(&out).into_owned()
    } else if let Some(len) = content_length {
        let mut buf = vec![0u8; len];
        reader
            .read_exact(&mut buf)
            .map_err(|e| format!("read_exact_body_failed:{}", e))?;
        String::from_utf8_lossy(&buf).into_owned()
    } else {
        let mut buf = Vec::new();
        reader
            .read_to_end(&mut buf)
            .map_err(|e| format!("read_to_end_failed:{}", e))?;
        String::from_utf8_lossy(&buf).into_owned()
    };

    Ok((status_code, body))
}

/// Send an HTTP/1.1 POST over Unix Domain Socket (macOS/Unix) or TCP_NODELAY loopback.
pub fn post_local_ipc(
    endpoint: &str,
    path: &str,
    bearer_token: &str,
    body_json: &str,
    timeout_ms: u64,
) -> IpcResponse {
    let start = Instant::now();
    let timeout = Duration::from_millis(if timeout_ms == 0 { 5000 } else { timeout_ms });

    let target = match parse_local_target(endpoint) {
        Ok(t) => t,
        Err(err) => {
            return IpcResponse {
                ok: false,
                status_code: 0,
                transport: "invalid".to_string(),
                latency_us: start.elapsed().as_micros(),
                body: String::new(),
                error: err,
            };
        }
    };

    match target {
        IpcTarget::UnixSocket(sock_path) => {
            #[cfg(unix)]
            {
                let mut stream = match UnixStream::connect(&sock_path) {
                    Ok(s) => s,
                    Err(e) => {
                        return IpcResponse {
                            ok: false,
                            status_code: 0,
                            transport: "unix_socket".to_string(),
                            latency_us: start.elapsed().as_micros(),
                            body: String::new(),
                            error: format!("unix_connect_failed:{}", e),
                        };
                    }
                };
                let _ = stream.set_read_timeout(Some(timeout));
                let _ = stream.set_write_timeout(Some(timeout));
                let raw_req = format_http_post("localhost", path, bearer_token, body_json);
                if let Err(e) = stream.write_all(&raw_req) {
                    return IpcResponse {
                        ok: false,
                        status_code: 0,
                        transport: "unix_socket".to_string(),
                        latency_us: start.elapsed().as_micros(),
                        body: String::new(),
                        error: format!("unix_write_failed:{}", e),
                    };
                }
                match read_http_response(stream) {
                    Ok((code, body)) => IpcResponse {
                        ok: (200..300).contains(&code),
                        status_code: code,
                        transport: "unix_socket".to_string(),
                        latency_us: start.elapsed().as_micros(),
                        body,
                        error: String::new(),
                    },
                    Err(e) => IpcResponse {
                        ok: false,
                        status_code: 0,
                        transport: "unix_socket".to_string(),
                        latency_us: start.elapsed().as_micros(),
                        body: String::new(),
                        error: e,
                    },
                }
            }
            #[cfg(not(unix))]
            {
                let _ = sock_path;
                IpcResponse {
                    ok: false,
                    status_code: 0,
                    transport: "unix_socket".to_string(),
                    latency_us: start.elapsed().as_micros(),
                    body: String::new(),
                    error: "unix_socket_unsupported_on_platform".to_string(),
                }
            }
        }
        IpcTarget::LoopbackTcp {
            host,
            port,
            base_path,
        } => {
            let addr_str = format!("{}:{}", host, port);
            let addr: SocketAddr = match addr_str.parse() {
                Ok(a) => a,
                Err(e) => {
                    return IpcResponse {
                        ok: false,
                        status_code: 0,
                        transport: "tcp_loopback_nodelay".to_string(),
                        latency_us: start.elapsed().as_micros(),
                        body: String::new(),
                        error: format!("invalid_socket_addr:{}", e),
                    };
                }
            };

            let mut stream = match TcpStream::connect_timeout(&addr, timeout) {
                Ok(s) => s,
                Err(e) => {
                    return IpcResponse {
                        ok: false,
                        status_code: 0,
                        transport: "tcp_loopback_nodelay".to_string(),
                        latency_us: start.elapsed().as_micros(),
                        body: String::new(),
                        error: format!("tcp_connect_failed:{}", e),
                    };
                }
            };

            let _ = stream.set_nodelay(true);
            let _ = stream.set_read_timeout(Some(timeout));
            let _ = stream.set_write_timeout(Some(timeout));

            let full_path = if base_path.is_empty() {
                path.to_string()
            } else if path.starts_with('/') {
                format!("{}{}", base_path, path)
            } else {
                format!("{}/{}", base_path, path)
            };

            let raw_req = format_http_post(&addr_str, &full_path, bearer_token, body_json);
            if let Err(e) = stream.write_all(&raw_req) {
                return IpcResponse {
                    ok: false,
                    status_code: 0,
                    transport: "tcp_loopback_nodelay".to_string(),
                    latency_us: start.elapsed().as_micros(),
                    body: String::new(),
                    error: format!("tcp_write_failed:{}", e),
                };
            }

            match read_http_response(stream) {
                Ok((code, body)) => IpcResponse {
                    ok: (200..300).contains(&code),
                    status_code: code,
                    transport: "tcp_loopback_nodelay".to_string(),
                    latency_us: start.elapsed().as_micros(),
                    body,
                    error: String::new(),
                },
                Err(e) => IpcResponse {
                    ok: false,
                    status_code: 0,
                    transport: "tcp_loopback_nodelay".to_string(),
                    latency_us: start.elapsed().as_micros(),
                    body: String::new(),
                    error: e,
                },
            }
        }
    }
}

/// Fast-path probe for local OnlyChat / Mac Auto Router IPC availability.
/// Checks Unix Domain Socket first (on macOS/Unix) before falling back to 127.0.0.1:<port>.
pub fn probe_local_ipc_json(unix_socket_path: &str, tcp_port: u16, timeout_ms: u64) -> String {
    let start = Instant::now();
    let timeout = Duration::from_millis(if timeout_ms == 0 { 250 } else { timeout_ms });
    let port = if tcp_port == 0 { 8899 } else { tcp_port };

    #[cfg(unix)]
    {
        let sock = unix_socket_path.trim();
        if !sock.is_empty() && UnixStream::connect(sock).is_ok() {
            return format!(
                "{{\"available\":true,\"transport\":\"unix_socket\",\"endpoint\":\"unix://{}\",\"latencyUs\":{},\"tcpNoDelay\":true}}",
                json_escape(sock),
                start.elapsed().as_micros()
            );
        }
    }
    #[cfg(not(unix))]
    let _ = unix_socket_path;

    let addr: SocketAddr = format!("127.0.0.1:{}", port).parse().unwrap();
    if let Ok(stream) = TcpStream::connect_timeout(&addr, timeout) {
        let _ = stream.set_nodelay(true);
        return format!(
            "{{\"available\":true,\"transport\":\"tcp_loopback_nodelay\",\"endpoint\":\"http://127.0.0.1:{}\",\"latencyUs\":{},\"tcpNoDelay\":true}}",
            port,
            start.elapsed().as_micros()
        );
    }

    format!(
        "{{\"available\":false,\"transport\":\"none\",\"endpoint\":\"http://127.0.0.1:{}\",\"latencyUs\":{},\"tcpNoDelay\":true}}",
        port,
        start.elapsed().as_micros()
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    #[test]
    fn rejects_non_local_hosts() {
        assert!(parse_local_target("https://example.com:8899").is_err());
        assert!(parse_local_target("http://192.168.1.10:8899").is_err());
        assert!(parse_local_target("http://127.0.0.1:8899").is_ok());
        assert!(parse_local_target("unix:///tmp/onlychat.sock").is_ok());
    }

    #[test]
    fn builds_compact_ipc_envelope_for_for_ai_and_aieb() {
        let env = build_ipc_envelope_json(
            "route_feedback",
            r#"{"noteId":"n1","priority":"mac"}"#,
            "for_ai",
            "only_chat",
            "aieb",
        );
        assert!(env.contains(r#""v":1"#));
        assert!(env.contains(r#""source":"for_ai""#));
        assert!(env.contains(r#""target":"only_chat""#));
        assert!(env.contains(r#""router":"aieb""#));
        assert!(env.contains(r#""rustCore":true"#));
        assert!(env.contains(r#""noteId":"n1""#));
    }

    #[test]
    fn loopback_tcp_nodelay_post_and_probe_roundtrip() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();

        let handle = thread::spawn(move || {
            for _ in 0..2 {
                if let Ok((mut conn, _)) = listener.accept() {
                    let mut buf = [0u8; 2048];
                    let n = conn.read(&mut buf).unwrap_or(0);
                    if n > 0 {
                        let resp_body = r#"{"ok":true,"added":1,"router":"aieb"}"#;
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            resp_body.len(),
                            resp_body
                        );
                        let _ = conn.write_all(resp.as_bytes());
                    }
                }
            }
        });

        let probe = probe_local_ipc_json("", port, 500);
        assert!(probe.contains(r#""available":true"#), "probe={}", probe);
        assert!(probe.contains(r#""tcpNoDelay":true"#), "probe={}", probe);

        let res = post_local_ipc(
            &format!("http://127.0.0.1:{}", port),
            "/api/forai-feedback/ingest",
            "test-token",
            r#"{"items":[{"id":"1"}]}"#,
            2000,
        );
        assert!(res.ok, "err={}", res.error);
        assert_eq!(res.status_code, 200);
        assert_eq!(res.transport, "tcp_loopback_nodelay");
        assert!(res.body.contains(r#""added":1"#));

        let _ = handle.join();
    }

    #[cfg(unix)]
    #[test]
    fn unix_domain_socket_post_and_probe_roundtrip() {
        use std::os::unix::net::UnixListener;

        let sock_path = std::env::temp_dir().join(format!(
            "for_ai_ipc_test_{}.sock",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&sock_path);
        let listener = UnixListener::bind(&sock_path).unwrap();
        let sock_str = sock_path.to_string_lossy().to_string();

        let handle = thread::spawn(move || {
            for _ in 0..2 {
                if let Ok((mut conn, _)) = listener.accept() {
                    let mut buf = [0u8; 2048];
                    let n = conn.read(&mut buf).unwrap_or(0);
                    if n > 0 {
                        let resp_body = r#"{"ok":true,"added":2}"#;
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            resp_body.len(),
                            resp_body
                        );
                        let _ = conn.write_all(resp.as_bytes());
                    }
                }
            }
        });

        let probe = probe_local_ipc_json(&sock_str, 8899, 500);
        assert!(probe.contains(r#""available":true"#), "probe={}", probe);
        assert!(probe.contains(r#""transport":"unix_socket""#), "probe={}", probe);

        let res = post_local_ipc(
            &format!("unix://{}", sock_str),
            "/api/forai-feedback/ingest",
            "tok",
            r#"{"items":[{"id":"u1"}]}"#,
            2000,
        );
        assert!(res.ok, "err={}", res.error);
        assert_eq!(res.status_code, 200);
        assert_eq!(res.transport, "unix_socket");
        assert!(res.body.contains(r#""added":2"#));

        let _ = handle.join();
        let _ = std::fs::remove_file(&sock_path);
    }
}
