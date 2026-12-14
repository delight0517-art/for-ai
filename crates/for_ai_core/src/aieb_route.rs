use crate::ipc::json_escape;

#[derive(Debug, Clone, PartialEq, Eq)]
struct AccountCandidate {
    id: String,
    email: String,
    rank: i64,
    status: String,
    auth_required: bool,
    cooldown_until_ms: i64,
    active_model: String,
    models: Vec<String>,
    original_index: usize,
}

/// Stage 1 Rust core module for `aieb` (AI Account Router):
/// Parses `/api/v1/account-chain` JSON, filters out `authRequired`, exhausted,
/// or cooling-down accounts, applies priority ordering, and selects the best
/// available model with deterministic fallback.
pub fn resolve_aieb_route_json(
    chain_json: &str,
    preferred_model: &str,
    priority_order_csv: &str,
    allow_fallback: bool,
    now_epoch_ms: i64,
) -> String {
    let candidates = parse_account_candidates(chain_json);
    if candidates.is_empty() {
        return "{\"ok\":false,\"router\":\"aieb\",\"rustCore\":true,\"selectedAccountId\":\"\",\"selectedEmail\":\"\",\"selectedModel\":\"\",\"fallbackUsed\":false,\"availableAccounts\":0,\"skippedAccounts\":0,\"reason\":\"empty_account_chain\"}".to_string();
    }

    let priority_order: Vec<String> = priority_order_csv
        .split(',')
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect();

    let mut ordered = candidates;
    ordered.sort_by(|a, b| {
        let pa = priority_index(&priority_order, a);
        let pb = priority_index(&priority_order, b);
        pa.cmp(&pb)
            .then_with(|| a.rank.cmp(&b.rank))
            .then_with(|| a.original_index.cmp(&b.original_index))
    });

    let mut available: Vec<AccountCandidate> = Vec::new();
    let mut skipped_count: usize = 0;

    for acct in ordered {
        if is_account_available(&acct, now_epoch_ms) {
            available.push(acct);
        } else {
            skipped_count += 1;
        }
    }

    if available.is_empty() {
        return format!(
            "{{\"ok\":false,\"router\":\"aieb\",\"rustCore\":true,\"selectedAccountId\":\"\",\"selectedEmail\":\"\",\"selectedModel\":\"\",\"fallbackUsed\":false,\"availableAccounts\":0,\"skippedAccounts\":{},\"reason\":\"no_available_account\"}}",
            skipped_count
        );
    }

    let pref = preferred_model.trim();
    if !pref.is_empty() {
        if let Some(matched) = available
            .iter()
            .find(|a| account_supports_model(a, pref))
        {
            let selected_model = matched
                .models
                .iter()
                .find(|m| m.eq_ignore_ascii_case(pref))
                .cloned()
                .unwrap_or_else(|| pref.to_string());
            return format_resolution(
                true,
                matched,
                &selected_model,
                false,
                available.len(),
                skipped_count,
                "matched_preferred",
            );
        }
        if !allow_fallback {
            return format!(
                "{{\"ok\":false,\"router\":\"aieb\",\"rustCore\":true,\"selectedAccountId\":\"\",\"selectedEmail\":\"\",\"selectedModel\":\"\",\"fallbackUsed\":false,\"availableAccounts\":{},\"skippedAccounts\":{},\"reason\":\"preferred_model_unavailable\"}}",
                available.len(),
                skipped_count
            );
        }
        let top = &available[0];
        let model = pick_default_model(top, pref);
        return format_resolution(
            true,
            top,
            &model,
            true,
            available.len(),
            skipped_count,
            "preferred_model_unavailable_fallback",
        );
    }

    let top = &available[0];
    let model = pick_default_model(top, "");
    format_resolution(
        true,
        top,
        &model,
        false,
        available.len(),
        skipped_count,
        "highest_priority_available",
    )
}

fn format_resolution(
    ok: bool,
    acct: &AccountCandidate,
    selected_model: &str,
    fallback_used: bool,
    available_count: usize,
    skipped_count: usize,
    reason: &str,
) -> String {
    format!(
        "{{\"ok\":{},\"router\":\"aieb\",\"rustCore\":true,\"selectedAccountId\":\"{}\",\"selectedEmail\":\"{}\",\"selectedModel\":\"{}\",\"fallbackUsed\":{},\"availableAccounts\":{},\"skippedAccounts\":{},\"reason\":\"{}\"}}",
        ok,
        json_escape(&acct.id),
        json_escape(&acct.email),
        json_escape(selected_model),
        fallback_used,
        available_count,
        skipped_count,
        json_escape(reason),
    )
}

fn priority_index(order: &[String], acct: &AccountCandidate) -> usize {
    if order.is_empty() {
        return usize::MAX;
    }
    let id_lower = acct.id.trim().to_ascii_lowercase();
    let email_lower = acct.email.trim().to_ascii_lowercase();
    order
        .iter()
        .position(|p| (!id_lower.is_empty() && p == &id_lower) || (!email_lower.is_empty() && p == &email_lower))
        .unwrap_or(usize::MAX)
}

fn is_account_available(acct: &AccountCandidate, now_epoch_ms: i64) -> bool {
    if acct.auth_required {
        return false;
    }
    let status = acct.status.trim().to_ascii_lowercase();
    if matches!(
        status.as_str(),
        "exhausted" | "disabled" | "cooldown" | "blocked" | "error" | "auth_required"
    ) {
        return false;
    }
    if acct.cooldown_until_ms > 0 && acct.cooldown_until_ms > now_epoch_ms {
        return false;
    }
    true
}

fn account_supports_model(acct: &AccountCandidate, preferred_model: &str) -> bool {
    if acct.active_model.eq_ignore_ascii_case(preferred_model) {
        return true;
    }
    acct.models
        .iter()
        .any(|m| m.eq_ignore_ascii_case(preferred_model))
}

fn pick_default_model(acct: &AccountCandidate, fallback_hint: &str) -> String {
    if !acct.active_model.trim().is_empty() {
        return acct.active_model.clone();
    }
    if let Some(first) = acct.models.first() {
        if !first.trim().is_empty() {
            return first.clone();
        }
    }
    fallback_hint.to_string()
}

fn parse_account_candidates(chain_json: &str) -> Vec<AccountCandidate> {
    let objects = extract_account_objects(chain_json);
    objects
        .into_iter()
        .enumerate()
        .map(|(idx, obj)| AccountCandidate {
            id: extract_json_string(&obj, "id")
                .or_else(|| extract_json_string(&obj, "accountId"))
                .unwrap_or_default(),
            email: extract_json_string(&obj, "email").unwrap_or_default(),
            rank: extract_json_i64(&obj, "rank")
                .or_else(|| extract_json_i64(&obj, "priority"))
                .unwrap_or(9999),
            status: extract_json_string(&obj, "status").unwrap_or_else(|| "ready".to_string()),
            auth_required: extract_json_bool(&obj, "authRequired").unwrap_or(false),
            cooldown_until_ms: extract_json_i64(&obj, "cooldownUntilMs").unwrap_or(0),
            active_model: extract_json_string(&obj, "activeModel")
                .or_else(|| extract_json_string(&obj, "model"))
                .unwrap_or_default(),
            models: extract_json_string_array(&obj, "models")
                .or_else(|| extract_json_string_array(&obj, "availableModels"))
                .unwrap_or_default(),
            original_index: idx,
        })
        .collect()
}

fn extract_account_objects(json: &str) -> Vec<String> {
    let trimmed = json.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let array_slice = if let Some(idx) = find_key_value_start(trimmed, "accounts") {
        &trimmed[idx..]
    } else if trimmed.starts_with('[') {
        trimmed
    } else {
        return Vec::new();
    };

    let bytes = array_slice.as_bytes();
    let Some(arr_start) = array_slice.find('[') else {
        return Vec::new();
    };

    let mut out = Vec::new();
    let mut i = arr_start + 1;
    let mut in_str = false;
    let mut escaped = false;
    let mut brace_depth = 0usize;
    let mut obj_start: Option<usize> = None;

    while i < bytes.len() {
        let ch = bytes[i] as char;
        if in_str {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_str = false;
            }
            i += 1;
            continue;
        }
        match ch {
            '"' => in_str = true,
            '{' => {
                if brace_depth == 0 {
                    obj_start = Some(i);
                }
                brace_depth += 1;
            }
            '}' => {
                if brace_depth > 0 {
                    brace_depth -= 1;
                    if brace_depth == 0 {
                        if let Some(start) = obj_start.take() {
                            out.push(array_slice[start..=i].to_string());
                        }
                    }
                }
            }
            ']' if brace_depth == 0 => break,
            _ => {}
        }
        i += 1;
    }
    out
}

fn find_key_value_start(json: &str, key: &str) -> Option<usize> {
    let needle = format!("\"{}\"", key);
    let mut search_from = 0usize;
    while let Some(rel) = json[search_from..].find(&needle) {
        let key_end = search_from + rel + needle.len();
        let rest = &json[key_end..];
        let trimmed_ws = rest.trim_start();
        if let Some(after_colon) = trimmed_ws.strip_prefix(':') {
            let ws_len = rest.len() - trimmed_ws.len();
            let after_ws = after_colon.trim_start();
            let colon_ws = after_colon.len() - after_ws.len();
            return Some(key_end + ws_len + 1 + colon_ws);
        }
        search_from = key_end;
    }
    None
}

fn extract_json_string(json: &str, key: &str) -> Option<String> {
    let start = find_key_value_start(json, key)?;
    let rest = &json[start..];
    if !rest.starts_with('"') {
        return None;
    }
    let mut out = String::new();
    let mut chars = rest[1..].chars();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            if let Some(esc) = chars.next() {
                match esc {
                    '"' => out.push('"'),
                    '\\' => out.push('\\'),
                    'n' => out.push('\n'),
                    'r' => out.push('\r'),
                    't' => out.push('\t'),
                    other => out.push(other),
                }
            }
        } else if ch == '"' {
            return Some(out);
        } else {
            out.push(ch);
        }
    }
    None
}

fn extract_json_bool(json: &str, key: &str) -> Option<bool> {
    let start = find_key_value_start(json, key)?;
    let rest = &json[start..];
    if rest.starts_with("true") {
        Some(true)
    } else if rest.starts_with("false") {
        Some(false)
    } else {
        None
    }
}

fn extract_json_i64(json: &str, key: &str) -> Option<i64> {
    let start = find_key_value_start(json, key)?;
    let rest = &json[start..];
    let end = rest
        .find(|c: char| !c.is_ascii_digit() && c != '-')
        .unwrap_or(rest.len());
    if end == 0 {
        return None;
    }
    rest[..end].parse::<i64>().ok()
}

fn extract_json_string_array(json: &str, key: &str) -> Option<Vec<String>> {
    let start = find_key_value_start(json, key)?;
    let rest = &json[start..];
    if !rest.starts_with('[') {
        return None;
    }
    let mut items = Vec::new();
    let mut i = 1usize;
    let bytes = rest.as_bytes();
    while i < bytes.len() {
        let ch = bytes[i] as char;
        if ch == ']' {
            return Some(items);
        }
        if ch == '"' {
            let mut s = String::new();
            i += 1;
            while i < bytes.len() {
                let c = bytes[i] as char;
                if c == '\\' && i + 1 < bytes.len() {
                    s.push(bytes[i + 1] as char);
                    i += 2;
                    continue;
                }
                if c == '"' {
                    i += 1;
                    break;
                }
                s.push(c);
                i += 1;
            }
            items.push(s);
            continue;
        }
        i += 1;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skips_auth_required_and_cooldown_and_picks_priority_account() {
        let chain = r#"{
            "accounts": [
                {"id": "acct-1", "email": "a@example.com", "rank": 1, "status": "ready", "authRequired": true, "models": ["gemini-2.5-pro"]},
                {"id": "acct-2", "email": "b@example.com", "rank": 2, "status": "cooldown", "cooldownUntilMs": 9999999999999, "models": ["gemini-2.5-pro"]},
                {"id": "acct-3", "email": "c@example.com", "rank": 3, "status": "ready", "authRequired": false, "activeModel": "gemini-2.5-flash", "models": ["gemini-2.5-flash", "gpt-4o-mini"]}
            ]
        }"#;
        let out = resolve_aieb_route_json(chain, "gemini-2.5-pro", "acct-3,acct-2", true, 1000);
        assert!(out.contains("\"ok\":true"));
        assert!(out.contains("\"selectedAccountId\":\"acct-3\""));
        assert!(out.contains("\"selectedModel\":\"gemini-2.5-flash\""));
        assert!(out.contains("\"fallbackUsed\":true"));
        assert!(out.contains("\"availableAccounts\":1"));
        assert!(out.contains("\"skippedAccounts\":2"));
    }

    #[test]
    fn matches_preferred_model_without_fallback_when_available() {
        let chain = r#"{
            "accounts": [
                {"id": "acct-a", "email": "a@example.com", "rank": 1, "status": "ready", "models": ["gpt-4o-mini"]},
                {"id": "acct-b", "email": "b@example.com", "rank": 2, "status": "ready", "models": ["claude-sonnet-4", "gpt-4o-mini"]}
            ]
        }"#;
        let out = resolve_aieb_route_json(chain, "claude-sonnet-4", "", false, 1000);
        assert!(out.contains("\"ok\":true"));
        assert!(out.contains("\"selectedAccountId\":\"acct-b\""));
        assert!(out.contains("\"selectedModel\":\"claude-sonnet-4\""));
        assert!(out.contains("\"fallbackUsed\":false"));
        assert!(out.contains("\"reason\":\"matched_preferred\""));
    }
}
