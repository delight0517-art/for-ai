pub mod aieb_route;
pub mod dedup;
pub mod detector;
pub mod impl_promoter;
pub mod ipc;
pub mod merge;
pub mod migration;
pub mod parser;
pub mod sanitizer;
pub mod typing_guard;

use std::ffi::{CStr, CString};
use std::os::raw::c_char;

fn to_str<'a>(ptr: *const c_char) -> &'a str {
    if ptr.is_null() {
        return "";
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().unwrap_or("")
}

fn into_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("").unwrap())
        .into_raw()
}

#[no_mangle]
pub extern "C" fn for_ai_merge_three_way(
    base: *const c_char,
    local: *const c_char,
    remote: *const c_char,
) -> *mut c_char {
    let merged = merge::merge_three_way(to_str(base), to_str(local), to_str(remote));
    into_c_string(merged)
}

#[no_mangle]
pub extern "C" fn for_ai_is_prompt_note(title: *const c_char, body: *const c_char) -> bool {
    parser::is_prompt_note(to_str(title), to_str(body))
}

#[no_mangle]
pub extern "C" fn for_ai_extract_wikilinks(text: *const c_char) -> *mut c_char {
    let links = parser::extract_wikilinks(to_str(text));
    into_c_string(links.join("\n"))
}

#[no_mangle]
pub extern "C" fn for_ai_evaluate_note_json(
    title: *const c_char,
    prev_body: *const c_char,
    new_body: *const c_char,
    platform: *const c_char,
    already_dispatched_same_hash: bool,
    last_inbox_status: *const c_char,
    idle_elapsed_ms: i64,
    idle_threshold_ms: i64,
) -> *mut c_char {
    let decision = detector::evaluate_note_work(
        to_str(title),
        to_str(prev_body),
        to_str(new_body),
        to_str(platform),
        already_dispatched_same_hash,
        to_str(last_inbox_status),
        idle_elapsed_ms,
        idle_threshold_ms,
    );
    into_c_string(decision.to_json())
}

#[no_mangle]
pub extern "C" fn for_ai_classify_inbox_retry_json(
    status: *const c_char,
    failure_reason: *const c_char,
    now_ms: i64,
    ref_ms: i64,
    transient_retry_count: i64,
    max_transient_retries: i64,
    transient_cooldown_ms: i64,
    provider_cooldown_ms: i64,
) -> *mut c_char {
    let decision = detector::classify_inbox_retry(
        to_str(status),
        to_str(failure_reason),
        now_ms,
        ref_ms,
        transient_retry_count,
        max_transient_retries,
        transient_cooldown_ms,
        provider_cooldown_ms,
    );
    into_c_string(decision.to_json())
}

#[no_mangle]
pub extern "C" fn for_ai_plan_batch_splits_json(
    sizes_csv: *const c_char,
    max_batch_bytes: usize,
) -> *mut c_char {
    let raw = to_str(sizes_csv);
    let sizes: Vec<usize> = raw
        .split(',')
        .filter_map(|part| {
            let trimmed = part.trim();
            if trimmed.is_empty() {
                None
            } else {
                trimmed.parse::<usize>().ok()
            }
        })
        .collect();
    let batches = detector::plan_ingest_batch_splits(&sizes, max_batch_bytes);
    into_c_string(detector::batch_splits_to_json(&batches))
}

#[no_mangle]
pub extern "C" fn for_ai_sanitize_note_body_json(
    raw: *const c_char,
    writer: *const c_char,
    os: *const c_char,
    note_id: *const c_char,
    ts_ms: i64,
    audit_log_path: *const c_char,
) -> *mut c_char {
    let out = sanitizer::sanitize_and_audit_json(
        to_str(raw),
        to_str(writer),
        to_str(os),
        to_str(note_id),
        ts_ms,
        to_str(audit_log_path),
    );
    into_c_string(out)
}

#[no_mangle]
pub extern "C" fn for_ai_plan_impl_promotion_json(
    project: *const c_char,
    repo_root: *const c_char,
    session_text: *const c_char,
    max_paths: usize,
) -> *mut c_char {
    let plan = impl_promoter::evaluate_promotion(
        to_str(project),
        std::path::Path::new(to_str(repo_root)),
        to_str(session_text),
        max_paths,
    );
    into_c_string(plan.to_json())
}

#[no_mangle]
pub extern "C" fn for_ai_reconcile_editor_sync_json(
    base: *const c_char,
    local: *const c_char,
    remote: *const c_char,
    cursor_utf16: usize,
    is_typing_active: bool,
    last_local_edit_age_ms: i64,
    typing_quiet_window_ms: i64,
    local_edit_epoch: i64,
    synced_edit_epoch: i64,
) -> *mut c_char {
    let decision = typing_guard::reconcile_editor_sync(
        to_str(base),
        to_str(local),
        to_str(remote),
        cursor_utf16,
        is_typing_active,
        last_local_edit_age_ms,
        typing_quiet_window_ms,
        local_edit_epoch,
        synced_edit_epoch,
    );
    into_c_string(decision.to_json())
}

#[no_mangle]
pub extern "C" fn for_ai_onlychat_migration_plan_json(
    stage: i32,
    platform: *const c_char,
    daemon_port: u16,
) -> *mut c_char {
    let plat = to_str(platform);
    let port = if daemon_port == 0 { 8899 } else { daemon_port };
    let (stage_num, title, target) = match stage {
        1 => (1, "large_json_log_parsing", "rust_cdylib_napi_pyo3"),
        2 => (2, "standalone_background_daemon", "rust_daemon_binary"),
        _ => (3, "cross_platform_common_core", "shared_rust_ipc_core"),
    };
    let json = format!(
        "{{\"stage\":{},\"title\":\"{}\",\"target\":\"{}\",\"platform\":\"{}\",\"daemonPort\":{},\"ipcEndpoint\":\"http://127.0.0.1:{}/api/forai-feedback/ingest\",\"unixSocketSupported\":{},\"tcpNoDelay\":true}}",
        stage_num,
        title,
        target,
        if plat.is_empty() { "mac" } else { plat },
        port,
        port,
        cfg!(unix)
    );
    into_c_string(json)
}

#[no_mangle]
pub extern "C" fn for_ai_onlychat_migration_roadmap_json(
    system_name: *const c_char,
    platform: *const c_char,
    daemon_port: u16,
    daemon_reachable: bool,
) -> *mut c_char {
    let roadmap = migration::build_incremental_roadmap(
        to_str(system_name),
        to_str(platform),
        daemon_port,
        true,
        daemon_reachable,
        true,
    );
    into_c_string(roadmap.to_json())
}

#[no_mangle]
pub extern "C" fn for_ai_build_ipc_envelope_json(
    action: *const c_char,
    payload_json: *const c_char,
    source: *const c_char,
    target: *const c_char,
    router_target: *const c_char,
) -> *mut c_char {
    let envelope = ipc::build_ipc_envelope_json(
        to_str(action),
        to_str(payload_json),
        to_str(source),
        to_str(target),
        to_str(router_target),
    );
    into_c_string(envelope)
}

#[no_mangle]
pub extern "C" fn for_ai_probe_local_ipc_json(
    unix_socket_path: *const c_char,
    tcp_port: u16,
    timeout_ms: u64,
) -> *mut c_char {
    let json = ipc::probe_local_ipc_json(to_str(unix_socket_path), tcp_port, timeout_ms);
    into_c_string(json)
}

#[no_mangle]
pub extern "C" fn for_ai_resolve_aieb_route_json(
    chain_json: *const c_char,
    preferred_model: *const c_char,
    priority_order_csv: *const c_char,
    allow_fallback: bool,
    now_epoch_ms: i64,
) -> *mut c_char {
    let json = aieb_route::resolve_aieb_route_json(
        to_str(chain_json),
        to_str(preferred_model),
        to_str(priority_order_csv),
        allow_fallback,
        now_epoch_ms,
    );
    into_c_string(json)
}

#[no_mangle]
pub extern "C" fn for_ai_ipc_post_json(
    endpoint: *const c_char,
    path: *const c_char,
    bearer_token: *const c_char,
    body_json: *const c_char,
    timeout_ms: u64,
) -> *mut c_char {
    let resp = ipc::post_local_ipc(
        to_str(endpoint),
        to_str(path),
        to_str(bearer_token),
        to_str(body_json),
        timeout_ms,
    );
    into_c_string(resp.to_json())
}

#[no_mangle]
pub extern "C" fn for_ai_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}
