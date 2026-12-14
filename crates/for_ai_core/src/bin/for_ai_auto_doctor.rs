use std::env;
use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::time::Duration;

fn http_get_local(port: u16, path: &str) -> Result<String, String> {
    let addr: SocketAddr = format!("127.0.0.1:{port}")
        .parse()
        .map_err(|e| format!("invalid addr: {e}"))?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))
        .map_err(|e| format!("connect 127.0.0.1:{port} failed: {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
    let req = format!("GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    stream
        .write_all(req.as_bytes())
        .map_err(|e| format!("write failed: {e}"))?;
    let mut raw = Vec::new();
    stream
        .read_to_end(&mut raw)
        .map_err(|e| format!("read failed: {e}"))?;
    let text = String::from_utf8_lossy(&raw);
    if let Some((_, body)) = text.split_once("\r\n\r\n") {
        Ok(body.to_string())
    } else {
        Ok(text.to_string())
    }
}

fn extract_json_str_after(haystack: &str, key: &str) -> Option<String> {
    let pattern = format!("\"{key}\":");
    let mut pos = haystack.find(&pattern)? + pattern.len();
    let bytes = haystack.as_bytes();
    while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
        pos += 1;
    }
    if bytes.get(pos) != Some(&b'"') {
        return None;
    }
    pos += 1;
    let rest = &haystack[pos..];
    let end = rest.find('"')?;
    Some(rest[..end].to_string())
}

fn count_occurrences(haystack: &str, needle: &str) -> usize {
    haystack.match_indices(needle).count()
}

fn safe_slice(s: &str, start: usize, max_bytes: usize) -> &str {
    let mut lo = start.min(s.len());
    while lo < s.len() && !s.is_char_boundary(lo) {
        lo += 1;
    }
    let mut hi = lo.saturating_add(max_bytes).min(s.len());
    while hi > lo && !s.is_char_boundary(hi) {
        hi -= 1;
    }
    &s[lo..hi]
}

fn audit_mac_backlog(state_raw: &str, inbox_raw: &str) -> (usize, usize) {
    let mut mac_pending = 0usize;
    let mut false_done = 0usize;
    let mut pos = 0usize;
    let marker = "\"bodyHash\":";
    let starts: Vec<usize> = state_raw.match_indices(marker).map(|(i, _)| i).collect();
    for (idx, &start) in starts.iter().enumerate() {
        let end = starts.get(idx + 1).copied().unwrap_or(state_raw.len());
        if start < pos {
            continue;
        }
        pos = end;
        let slice = &state_raw[start..end];
        let body_slice = slice
            .find("\"lastBody\":")
            .map(|bi| {
                let b_end = slice[bi..].find("\"chunks\":").map(|ci| bi + ci).unwrap_or(slice.len());
                &slice[bi..b_end]
            })
            .unwrap_or("");
        let has_mac_false = body_slice.contains("mac=false") || body_slice.contains("mac=false ");
        let has_mac_todo = body_slice.contains("## 🍎") && body_slice.contains("- [ ]");
        if has_mac_false || has_mac_todo {
            mac_pending += 1;
            if let Some(fk) = extract_json_str_after(slice, "lastFeedbackKey") {
                let key_pat = format!("\"{fk}\":");
                if let Some(ki) = inbox_raw.find(&key_pat) {
                    let entry_slice = safe_slice(inbox_raw, ki, 900);
                    let entry_end = entry_slice.find('}').map(|e| e + 1).unwrap_or(entry_slice.len());
                    let entry_obj = &entry_slice[..entry_end];
                    let is_completed = entry_obj.contains("\"status\": \"completed\"")
                        || entry_obj.contains("\"status\":\"completed\"");
                    let has_impl = entry_obj.contains("\"implementationEvidence\"")
                        || entry_obj.contains("\"implementationCompleted\": true")
                        || entry_obj.contains("\"implementationCompleted\":true");
                    if is_completed && !has_impl {
                        false_done += 1;
                    }
                }
            }
        }
    }
    (mac_pending, false_done)
}

fn main() {
    let home = env::var("HOME").map(PathBuf::from).unwrap_or_else(|_| PathBuf::from("."));
    let mut healthy = true;

    println!("=== For AI Auto Doctor (Rust) ===");

    // 1. Check libfor_ai_core.dylib
    let exe_dir = env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.to_path_buf()));
    let mut dylib_candidates = Vec::new();
    if let Some(dir) = exe_dir {
        dylib_candidates.push(dir.join("libfor_ai_core.dylib"));
    }
    dylib_candidates.push(
        home.join("appDev/note_app_memo/22appmemosquare/tools/for-ai-bridge/bin/libfor_ai_core.dylib"),
    );
    match dylib_candidates.into_iter().find(|p| p.exists()) {
        Some(path) => {
            let size = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
            println!("[OK] Rust core dylib: {} ({} bytes)", path.display(), size);
        }
        None => {
            println!("[FAIL] libfor_ai_core.dylib missing");
            healthy = false;
        }
    }

    // 2. Check AI Account Router (18880)
    match http_get_local(18880, "/api/accounts") {
        Ok(body) => {
            let active_slice = body
                .find("\"activeAccount\":")
                .map(|i| &body[i..(i + 400).min(body.len())])
                .unwrap_or(&body);
            let active_id = extract_json_str_after(active_slice, "id").unwrap_or_else(|| "unknown".into());
            let active_model = extract_json_str_after(active_slice, "model").unwrap_or_else(|| "unknown".into());
            let antigravity_err = body
                .find("\"id\":\"antigravity-google\"")
                .map(|i| &body[i..(i + 1500).min(body.len())])
                .map(|s| s.contains("\"requestState\":\"provider_error\""))
                .unwrap_or(false);

            if active_id == "ollama-local" || antigravity_err {
                println!(
                    "[WARN/FAIL] AI Account Router active={} ({}) | antigravity-google provider_error={}",
                    active_id, active_model, antigravity_err
                );
                healthy = false;
            } else {
                println!("[OK] AI Account Router active={} ({})", active_id, active_model);
            }
        }
        Err(e) => {
            println!("[FAIL] AI Account Router (127.0.0.1:18880): {e}");
            healthy = false;
        }
    }

    // 3. Check OnlyChat (8899)
    match http_get_local(8899, "/api/status") {
        Ok(body) => {
            let active_slice = body
                .find("\"activeTier\":")
                .map(|i| safe_slice(&body, i, 900))
                .unwrap_or(&body);
            let active_tier = extract_json_str_after(active_slice, "id").unwrap_or_else(|| "unknown".into());
            let active_state = extract_json_str_after(active_slice, "state").unwrap_or_else(|| "unknown".into());
            let router_unavail = active_slice.contains("\"quotaState\":\"provider-unavailable\"");

            let ag_slice = body
                .find("\"id\":\"antigravity-hydrogen\"")
                .or_else(|| body.find("\"id\":\"antigravity-flash-med\""))
                .map(|i| safe_slice(&body, i, 1200))
                .unwrap_or("");
            if ag_slice.is_empty() {
                if router_unavail {
                    println!(
                        "[FAIL] OnlyChat (8899) activeTier={} state={} | flash-med=removed routerUnavailable=true",
                        active_tier, active_state
                    );
                    healthy = false;
                } else {
                    println!(
                        "[OK] OnlyChat (8899) activeTier={} state={} | flash-med=removed",
                        active_tier, active_state
                    );
                }
            } else {
                let ag_model = extract_json_str_after(ag_slice, "model").unwrap_or_else(|| "unknown".into());
                let antigravity_auth_req = ag_slice.contains("\"authenticationRequired\":true");
                let antigravity_connected = ag_slice.contains("\"connected\":true");
                let model_is_hydrogen = ag_model.contains("hydrogen") && !ag_model.contains("gemini-3.8-flash");

                if !model_is_hydrogen || antigravity_auth_req {
                    println!(
                        "[FAIL] OnlyChat (8899) activeTier={} state={} | tier2Model={} connected={} authRequired={}",
                        active_tier, active_state, ag_model, antigravity_connected, antigravity_auth_req
                    );
                    healthy = false;
                } else if router_unavail && antigravity_connected {
                    println!(
                        "[OK] OnlyChat (8899) activeTier={} ({}) | Tier2 fallback={} connected=true",
                        active_tier, active_state, ag_model
                    );
                } else if router_unavail {
                    println!(
                        "[FAIL] OnlyChat (8899) activeTier={} state={} | routerUnavailable=true tier2Model={} connected={}",
                        active_tier, active_state, ag_model, antigravity_connected
                    );
                    healthy = false;
                } else {
                    println!(
                        "[OK] OnlyChat (8899) activeTier={} state={} | tier2Model={}",
                        active_tier, active_state, ag_model
                    );
                }
            }
        }
        Err(e) => {
            println!("[FAIL] OnlyChat (127.0.0.1:8899): {e}");
            healthy = false;
        }
    }

    // 4. Check inbox & sync state files
    let inbox_path = home.join(".my-codex/for-ai-feedback-inbox.json");
    match fs::read_to_string(&inbox_path) {
        Ok(raw) => {
            let running = count_occurrences(&raw, "\"status\": \"running\"") + count_occurrences(&raw, "\"status\":\"running\"");
            let queued = count_occurrences(&raw, "\"status\": \"queued\"") + count_occurrences(&raw, "\"status\":\"queued\"");
            let completed = count_occurrences(&raw, "\"status\": \"completed\"") + count_occurrences(&raw, "\"status\":\"completed\"");
            let blocked = count_occurrences(&raw, "\"status\": \"blocked\"") + count_occurrences(&raw, "\"status\":\"blocked\"");
            let failed = count_occurrences(&raw, "\"status\": \"failed\"") + count_occurrences(&raw, "\"status\":\"failed\"");
            let interrupted = count_occurrences(&raw, "\"status\": \"interrupted\"") + count_occurrences(&raw, "\"status\":\"interrupted\"");
            println!(
                "[OK] Inbox ({} bytes): running={} queued={} completed={} blocked={} failed={} interrupted={}",
                raw.len(), running, queued, completed, blocked, failed, interrupted
            );
        }
        Err(e) => {
            println!("[FAIL] Inbox unreadable ({}): {e}", inbox_path.display());
            healthy = false;
        }
    }

    let state_path = home.join("Library/Application Support/For_AI/onlychat_sync_state.json");
    let state_raw = match fs::read_to_string(&state_path) {
        Ok(raw) => {
            println!("[OK] Sync state: {} ({} bytes)", state_path.display(), raw.len());
            Some(raw)
        }
        Err(e) => {
            println!("[FAIL] Sync state missing ({}): {e}", state_path.display());
            healthy = false;
            None
        }
    };

    if let (Some(state_text), Ok(inbox_text)) = (state_raw.as_deref(), fs::read_to_string(&inbox_path)) {
        let (mac_pending, false_done) = audit_mac_backlog(state_text, &inbox_text);
        if false_done > 0 {
            println!(
                "[WARN] Mac backlog audit: mac_pending={} false_done_analysis_only={}",
                mac_pending, false_done
            );
        } else {
            println!(
                "[OK] Mac backlog audit: mac_pending={} false_done_analysis_only=0",
                mac_pending
            );
        }
    }

    if healthy {
        println!("STATUS: HEALTHY");
    } else {
        println!("STATUS: DEGRADED");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::audit_mac_backlog;

    #[test]
    fn detects_false_done_analysis_only_entries() {
        let state = r#"{
  "notes": {
    "n1": {
      "bodyHash": "a",
      "lastBody": "<!-- for_ai_os_status: win=true, mac=false -->\n## 🍎 Mac\n- [ ] todo",
      "chunks": [],
      "lastFeedbackKey": "k1"
    }
  }
}"#;
        let inbox = r#"{"entries":{"k1":{"status":"completed","outcomeCode":"result_available_in_only_chat_session"}}}"#;
        assert_eq!(audit_mac_backlog(state, inbox), (1, 1));
    }

    #[test]
    fn safe_slice_respects_utf8_boundaries() {
        let s = "abc카나";
        let sliced = super::safe_slice(s, 0, 4);
        assert_eq!(sliced, "abc");
    }

    #[test]
    fn clears_when_implementation_evidence_present() {
        let state = r#"{"notes":{"n1":{"bodyHash":"a","lastBody":"<!-- for_ai_os_status: win=true, mac=false -->","chunks":[],"lastFeedbackKey":"k1"}}}"#;
        let inbox = r#"{"entries":{"k1":{"status":"completed","implementationCompleted":true,"implementationEvidence":{"verifiedTest":true}}}}"#;
        assert_eq!(audit_mac_backlog(state, inbox), (1, 0));
    }
}
