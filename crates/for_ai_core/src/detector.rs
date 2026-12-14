use crate::parser::{evaluate_dual_os_status, infer_app_id};
use std::collections::HashMap;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WorkDecisionKind {
    DispatchNow,
    WaitIdle,
    Skip,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkDecision {
    pub kind: WorkDecisionKind,
    pub reason: String,
    pub priority: u8,
    pub app_id: String,
    pub dual_os_status: String,
    pub added_lines: Vec<String>,
    pub remaining_ms: i64,
}

impl WorkDecision {
    pub fn to_json(&self) -> String {
        let kind_str = match self.kind {
            WorkDecisionKind::DispatchNow => "dispatch_now",
            WorkDecisionKind::WaitIdle => "wait_idle",
            WorkDecisionKind::Skip => "skip",
        };
        let added_json: Vec<String> = self
            .added_lines
            .iter()
            .map(|l| format!("\"{}\"", escape_json(l)))
            .collect();
        format!(
            "{{\"decision\":\"{}\",\"reason\":\"{}\",\"priority\":{},\"appId\":\"{}\",\"dualOsStatus\":\"{}\",\"remainingMs\":{},\"addedLines\":[{}]}}",
            kind_str,
            escape_json(&self.reason),
            self.priority,
            escape_json(&self.app_id),
            escape_json(&self.dual_os_status),
            self.remaining_ms,
            added_json.join(",")
        )
    }
}

fn escape_json(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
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

fn strip_html_status_comments(text: &str) -> String {
    let mut result = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find("<!--") {
        let before = &rest[..start];
        result.push_str(before);
        let after_open = &rest[start + 4..];
        if let Some(end) = after_open.find("-->") {
            let inside = &after_open[..end];
            if !inside.to_lowercase().contains("for_ai_os_status:") {
                result.push_str(&rest[start..start + 4 + end + 3]);
            }
            rest = &after_open[end + 3..];
        } else {
            result.push_str(&rest[start..]);
            rest = "";
            break;
        }
    }
    result.push_str(rest);
    result
}

fn is_checked_box(line: &str) -> bool {
    let t = line.trim_start();
    if !(t.starts_with('-') || t.starts_with('*')) {
        return false;
    }
    let after = t[1..].trim_start();
    after.starts_with("[x]") || after.starts_with("[X]")
}

fn is_unchecked_box(line: &str) -> bool {
    let t = line.trim_start();
    if !(t.starts_with('-') || t.starts_with('*')) {
        return false;
    }
    let after = t[1..].trim_start();
    after.starts_with("[ ]")
}

fn strip_checkbox_prefix(line: &str) -> &str {
    let t = line.trim_start();
    if t.starts_with('-') || t.starts_with('*') {
        let after = t[1..].trim_start();
        if after.starts_with("[ ]") || after.starts_with("[x]") || after.starts_with("[X]") {
            return after[3..].trim_start();
        }
    }
    t
}

fn is_auto_footer_meta_line(unboxed: &str) -> bool {
    unboxed.starts_with("[Auto FOR AI 상태]")
        || unboxed.starts_with("상태:")
        || unboxed.starts_with("상태 :")
        || unboxed.starts_with("모델/실행:")
        || unboxed.starts_with("모델/실행 :")
        || unboxed.starts_with("비고:")
        || unboxed.starts_with("비고 :")
        || unboxed.starts_with("마지막 업데이트:")
        || unboxed.starts_with("마지막 업데이트 :")
        || unboxed.starts_with("처리 시각:")
        || unboxed.starts_with("처리 시각 :")
        || (unboxed.chars().count() >= 3 && unboxed.chars().all(|c| c == '─'))
}

fn collapse_ws(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn normalize_lines_for_diff(text: &str) -> Vec<String> {
    let cleaned = strip_html_status_comments(&text.replace("\r\n", "\n").replace('\r', "\n"));
    let mut out = Vec::new();
    let mut in_auto_footer = false;
    for raw_line in cleaned.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let unboxed = strip_checkbox_prefix(trimmed);
        if unboxed.starts_with("─── 🤖 Auto FOR AI") {
            in_auto_footer = true;
            continue;
        }
        if in_auto_footer {
            if trimmed.starts_with("─") {
                in_auto_footer = false;
            }
            continue;
        }
        if is_auto_footer_meta_line(unboxed) {
            continue;
        }
        if is_checked_box(trimmed) {
            continue;
        }
        out.push(collapse_ws(trimmed));
    }
    out
}

const EXPLICIT_TRIGGERS: &[&str] = &["ㄱㄱ", "#run", "[run]", "!run"];

const ACTION_VERBS: &[&str] = &[
    "해줘", "해주", "해줄", "해줄래", "줄래", "해봐", "하게", "되게", "고쳐", "고치",
    "바꿔", "넣어", "안뜨게", "있을까", "수정", "추가", "구현",
    "개선", "개발", "버그", "오류", "에러", "연동", "동기화", "빌드", "배포", "적용",
    "만들", "요청", "확인", "할것", "미완", "필요", "원해", "스킵", "감지",
    "fix", "add", "implement", "update", "remove", "bug", "error", "build", "sync",
    "deploy", "todo", "check", "please", "want", "support", "?",
];

pub fn has_explicit_trigger(lines: &[String]) -> bool {
    let joined = lines.join("\n").to_lowercase();
    EXPLICIT_TRIGGERS.iter().any(|tok| joined.contains(tok))
}

fn strip_urls(s: &str) -> String {
    s.split_whitespace()
        .filter(|tok| !tok.starts_with("http://") && !tok.starts_with("https://"))
        .collect::<Vec<_>>()
        .join(" ")
}

fn non_symbol_chars_count(s: &str) -> usize {
    s.chars()
        .filter(|c| !c.is_whitespace() && !matches!(c, '#' | '-' | '=' | '_' | '*' | '`' | '~' | '>' | '[' | ']' | '(' | ')' | '!' | '.' | ',' | ':' | ';' | '|'))
        .count()
}

pub fn line_is_actionable(line: &str) -> bool {
    if is_unchecked_box(line) {
        return true;
    }
    let lower = line.to_lowercase();
    if EXPLICIT_TRIGGERS.iter().any(|tok| lower.contains(tok)) {
        return true;
    }
    let without_urls = strip_urls(&lower);
    let compact_count = non_symbol_chars_count(&without_urls);
    if compact_count < 4 {
        return false;
    }
    if ACTION_VERBS.iter().any(|verb| without_urls.contains(verb)) {
        return true;
    }
    compact_count >= 20
}

pub fn detect_added_actionable_lines(prev_body: &str, new_body: &str) -> (Vec<String>, bool, bool) {
    let mut prev_counts: HashMap<String, usize> = HashMap::new();
    for l in normalize_lines_for_diff(prev_body) {
        *prev_counts.entry(l).or_insert(0) += 1;
    }

    let mut added = Vec::new();
    for l in normalize_lines_for_diff(new_body) {
        if let Some(cnt) = prev_counts.get_mut(&l) {
            if *cnt > 0 {
                *cnt -= 1;
                continue;
            }
        }
        added.push(l);
    }

    if added.is_empty() {
        return (added, false, false);
    }

    let immediate = has_explicit_trigger(&added);
    let has_actionable = immediate || added.iter().any(|l| line_is_actionable(l));
    (added, has_actionable, immediate)
}

/// Deterministic work detector enforcing all 5 non-skip invariants:
/// 1. Never baseline-skip uncompleted backlog
/// 2. Never drop terse real requests (>= 4 non-ws chars with verb/trigger/checkbox)
/// 3. Never miss new actionable lines added even if note had `Mac 완료` footer
/// 4. Never stall on `interrupted` or recoverable `blocked` dispatches
/// 5. Still skip pure deletions / formatting cleanups / `[x]` completion toggles
#[allow(clippy::too_many_arguments)]
pub fn evaluate_note_work(
    title: &str,
    prev_body: &str,
    new_body: &str,
    platform: &str,
    already_dispatched_same_hash: bool,
    last_inbox_status: &str,
    idle_elapsed_ms: i64,
    idle_threshold_ms: i64,
) -> WorkDecision {
    let dual = evaluate_dual_os_status(title, new_body);
    let app_id = infer_app_id(title, new_body);
    let dual_str = dual.as_str().to_string();

    let is_mac = platform == "darwin" || platform == "mac" || platform == "macos";
    let is_win = platform.starts_with("win");
    let os_done_in = |body: &str| {
        let status = evaluate_dual_os_status(title, body);
        if is_mac {
            status.mac_done()
        } else if is_win {
            status.win_done()
        } else {
            false
        }
    };
    // A new unchecked item can make the current status incomplete. Preserve the
    // previous completion signal long enough to classify that item as new work.
    let os_done = os_done_in(new_body) || os_done_in(prev_body);

    let priority: u8 = if (is_mac && dual_str == "mac_todo") || (is_win && dual_str == "windows_todo") {
        0
    } else {
        1
    };

    // Explicit Mac opt-out respected on macOS
    if is_mac {
        let lower_body = new_body.to_lowercase();
        if lower_body.contains("작업 하지마 맥") || lower_body.contains("맥은 작업 하지마") || lower_body.contains("이건 아직 맥에 없어") {
            return WorkDecision {
                kind: WorkDecisionKind::Skip,
                reason: "mac_explicitly_excluded".to_string(),
                priority,
                app_id,
                dual_os_status: dual_str,
                added_lines: Vec::new(),
                remaining_ms: 0,
            };
        }
    }

    // Never duplicate-dispatch a note whose previous job is still running or queued
    let inbox_lower = last_inbox_status.trim().to_lowercase();
    if matches!(inbox_lower.as_str(), "running" | "queued" | "pending" | "in_progress") {
        return WorkDecision {
            kind: WorkDecisionKind::Skip,
            reason: "already_in_flight".to_string(),
            priority,
            app_id,
            dual_os_status: dual_str,
            added_lines: Vec::new(),
            remaining_ms: 0,
        };
    }

    // Invariant 4: Recover stalled / interrupted dispatches even if same hash
    if already_dispatched_same_hash {
        if inbox_lower == "interrupted" {
            let (added, _, _) = detect_added_actionable_lines("", new_body);
            return WorkDecision {
                kind: WorkDecisionKind::DispatchNow,
                reason: "recover_stalled_dispatch".to_string(),
                priority,
                app_id,
                dual_os_status: dual_str,
                added_lines: added,
                remaining_ms: 0,
            };
        }
        return WorkDecision {
            kind: WorkDecisionKind::Skip,
            reason: "already_dispatched".to_string(),
            priority,
            app_id,
            dual_os_status: dual_str,
            added_lines: Vec::new(),
            remaining_ms: 0,
        };
    }

    // Invariant 3: Even if `os_done`, check whether net new actionable lines were added on top of prev_body!
    if os_done {
        if prev_body.is_empty() {
            return WorkDecision {
                kind: WorkDecisionKind::Skip,
                reason: "os_already_done".to_string(),
                priority,
                app_id,
                dual_os_status: dual_str,
                added_lines: Vec::new(),
                remaining_ms: 0,
            };
        }
        let (added_post, actionable_post, immediate_post) = detect_added_actionable_lines(prev_body, new_body);
        if !actionable_post {
            return WorkDecision {
                kind: WorkDecisionKind::Skip,
                reason: "os_already_done".to_string(),
                priority,
                app_id,
                dual_os_status: dual_str,
                added_lines: Vec::new(),
                remaining_ms: 0,
            };
        }
        return apply_idle_gate(
            added_post,
            immediate_post,
            "new_work_after_completion",
            priority,
            app_id,
            dual_str,
            idle_elapsed_ms,
            idle_threshold_ms,
        );
    }

    // Standard path (os_done == false):
    // Invariant 1: If never dispatched yet (prev_body empty or first evaluation), inspect full body!
    let baseline = prev_body;
    let (added, has_actionable, immediate) = detect_added_actionable_lines(baseline, new_body);

    // Recover interrupted dispatches even if only footer/status changed on Blue Cloud (`added` empty)
    if !has_actionable {
        if inbox_lower == "interrupted" {
            let (full_added, _, _) = detect_added_actionable_lines("", new_body);
            return WorkDecision {
                kind: WorkDecisionKind::DispatchNow,
                reason: "recover_stalled_dispatch".to_string(),
                priority,
                app_id,
                dual_os_status: dual_str,
                added_lines: full_added,
                remaining_ms: 0,
            };
        }
        return WorkDecision {
            kind: WorkDecisionKind::Skip,
            reason: if added.is_empty() {
                "deletion_or_cleanup_only".to_string()
            } else {
                "non_actionable_memo".to_string()
            },
            priority,
            app_id,
            dual_os_status: dual_str,
            added_lines: Vec::new(),
            remaining_ms: 0,
        };
    }

    let reason = if prev_body.is_empty() {
        "uncompleted_backlog"
    } else {
        "new_actionable_edit"
    };
    apply_idle_gate(
        added,
        immediate,
        reason,
        priority,
        app_id,
        dual_str,
        idle_elapsed_ms,
        idle_threshold_ms,
    )
}

#[allow(clippy::too_many_arguments)]
fn apply_idle_gate(
    added_lines: Vec<String>,
    immediate: bool,
    reason: &str,
    priority: u8,
    app_id: String,
    dual_os_status: String,
    idle_elapsed_ms: i64,
    idle_threshold_ms: i64,
) -> WorkDecision {
    if immediate || idle_threshold_ms <= 0 || idle_elapsed_ms >= idle_threshold_ms {
        WorkDecision {
            kind: WorkDecisionKind::DispatchNow,
            reason: if immediate {
                "explicit_trigger".to_string()
            } else {
                reason.to_string()
            },
            priority,
            app_id,
            dual_os_status,
            added_lines,
            remaining_ms: 0,
        }
    } else {
        WorkDecision {
            kind: WorkDecisionKind::WaitIdle,
            reason: "waiting_idle_stabilization".to_string(),
            priority,
            app_id,
            dual_os_status,
            added_lines,
            remaining_ms: idle_threshold_ms - idle_elapsed_ms.max(0),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invariant_1_never_skips_uncompleted_backlog_and_prioritizes_mac_todo() {
        let body = "## Windows\n- [x] 완료\n## Mac\n- [ ] 맥 빌드";
        let d = evaluate_note_work("for ai", "", body, "darwin", false, "", 200_000, 180_000);
        assert_eq!(d.kind, WorkDecisionKind::DispatchNow);
        assert_eq!(d.priority, 0);
        assert_eq!(d.dual_os_status, "mac_todo");
        assert_eq!(d.app_id, "for_ai");
    }

    #[test]
    fn invariant_2_never_drops_terse_real_requests() {
        let d = evaluate_note_work("detox", "기존 메모", "기존 메모\n버그 고쳐줘", "darwin", false, "", 200_000, 180_000);
        assert_eq!(d.kind, WorkDecisionKind::DispatchNow);
        assert_eq!(d.app_id, "detox");

        let d_short = evaluate_note_work("risesync", "", "알람 수정!", "darwin", false, "", 200_000, 180_000);
        assert_eq!(d_short.kind, WorkDecisionKind::DispatchNow);
    }

    #[test]
    fn invariant_3_catches_new_work_appended_after_mac_complete_footer() {
        let prev = "이전 작업\n[Auto FOR AI 상태] Mac 완료 (Windows 대기)";
        let next = "이전 작업\n[Auto FOR AI 상태] Mac 완료 (Windows 대기)\n- [ ] 새 기능 추가해줘";
        let d = evaluate_note_work("pomodoro", prev, next, "darwin", false, "", 200_000, 180_000);
        assert_eq!(d.kind, WorkDecisionKind::DispatchNow);
        assert_eq!(d.reason, "new_work_after_completion");
    }

    #[test]
    fn checkbox_prefixed_status_footer_line_does_not_trigger_dispatch() {
        let prev = "이전 작업\n- [ ] 실제 할 일";
        let next = "이전 작업\n- [ ] 실제 할 일\n- [ ] 상태: ⚠️ 검토필요 | 프로젝트: focus_fence";
        assert!(detect_added_actionable_lines(prev, next).0.is_empty());
        let d = evaluate_note_work("for_ai", prev, next, "darwin", false, "", 200_000, 180_000);
        assert_eq!(d.kind, WorkDecisionKind::Skip);
        assert_eq!(d.reason, "deletion_or_cleanup_only");
    }

    #[test]
    fn invariant_4_recovers_interrupted_dispatch() {
        let d = evaluate_note_work("detox", "유튜브 차단 고쳐줘", "유튜브 차단 고쳐줘", "darwin", true, "interrupted", 200_000, 180_000);
        assert_eq!(d.kind, WorkDecisionKind::DispatchNow);
        assert_eq!(d.reason, "recover_stalled_dispatch");
    }

    #[test]
    fn invariant_5_skips_pure_deletion_and_checkbox_toggles() {
        let prev = "# 작업\n- [ ] 고쳐줘\n옛날 설명";
        let next = "# 작업\n- [x] 고쳐줘";
        let d_done = evaluate_note_work("detox", prev, next, "darwin", false, "", 200_000, 180_000);
        assert_eq!(d_done.kind, WorkDecisionKind::Skip);
        assert_eq!(d_done.reason, "os_already_done");

        let prev_del = "# 작업\n- [ ] 기능 A\n지울 옛날 메모";
        let next_del = "# 작업\n- [ ] 기능 A";
        let d_del = evaluate_note_work("detox", prev_del, next_del, "darwin", false, "", 200_000, 180_000);
        assert_eq!(d_del.kind, WorkDecisionKind::Skip);
        assert_eq!(d_del.reason, "deletion_or_cleanup_only");
    }

    #[test]
    fn idle_gate_waits_when_below_threshold_unless_triggered() {
        let d_wait = evaluate_note_work("detox", "메모", "메모\n새로운 버그 수정해줘", "darwin", false, "", 10_000, 180_000);
        assert_eq!(d_wait.kind, WorkDecisionKind::WaitIdle);
        assert_eq!(d_wait.remaining_ms, 170_000);

        let d_now = evaluate_note_work("detox", "메모", "메모\n수정 ㄱㄱ", "darwin", false, "", 1_000, 180_000);
        assert_eq!(d_now.kind, WorkDecisionKind::DispatchNow);
        assert_eq!(d_now.reason, "explicit_trigger");
    }

    #[test]
    fn provider_outage_recovers_without_burning_retry_budget() {
        let now_ms = 1_800_000_000_000i64;
        let ref_ms = now_ms - 310_000;
        let d = classify_inbox_retry(
            "failed",
            r#"All eligible provider tiers failed. Provider attempts: [{"category":"provider_failure","provider":"account-router"}]"#,
            now_ms,
            ref_ms,
            3, // even when transient retries were already at 3!
            5,
            1_200_000,
            300_000,
        );
        assert_eq!(d.classification, RetryClassification::ProviderOutage);
        assert!(d.should_retry);
        assert!(!d.consumes_retry_budget);
        assert_eq!(d.effective_status, "interrupted");
        assert_eq!(d.cooldown_remaining_ms, 0);

        let d_wait = classify_inbox_retry(
            "blocked",
            "작업 카드에 사용할 수 있는 검증된 AI Account Router 계정...",
            now_ms,
            now_ms - 60_000,
            0,
            5,
            1_200_000,
            300_000,
        );
        assert_eq!(d_wait.classification, RetryClassification::ProviderOutage);
        assert!(!d_wait.should_retry);
        assert!(!d_wait.consumes_retry_budget);
        assert_eq!(d_wait.effective_status, "blocked");
        assert_eq!(d_wait.cooldown_remaining_ms, 240_000);
    }

    #[test]
    fn deterministic_policy_block_never_retries() {
        let now_ms = 1_800_000_000_000i64;
        let d = classify_inbox_retry(
            "blocked",
            "작업 허용 목록 밖의 제공자 도구 이벤트가 감지되어 완료를 차단했습니다.",
            now_ms,
            now_ms - 3_600_000,
            0,
            5,
            1_200_000,
            300_000,
        );
        assert_eq!(d.classification, RetryClassification::DeterministicPolicyBlock);
        assert!(!d.should_retry);
        assert!(!d.consumes_retry_budget);
        assert_eq!(d.effective_status, "blocked");
    }

    #[test]
    fn transient_failure_respects_budget_and_cooldown() {
        let now_ms = 1_800_000_000_000i64;
        let d_ready = classify_inbox_retry(
            "blocked",
            "실패한 Codex 도구 실행이 남아 있거나 성공 증거가 부족합니다.",
            now_ms,
            now_ms - 1_250_000,
            2,
            5,
            1_200_000,
            300_000,
        );
        assert_eq!(d_ready.classification, RetryClassification::TransientFailure);
        assert!(d_ready.should_retry);
        assert!(d_ready.consumes_retry_budget);
        assert_eq!(d_ready.effective_status, "interrupted");

        let d_exhausted = classify_inbox_retry(
            "blocked",
            "실패한 Codex 도구 실행이 남아 있거나 성공 증거가 부족합니다.",
            now_ms,
            now_ms - 1_250_000,
            5,
            5,
            1_200_000,
            300_000,
        );
        assert_eq!(d_exhausted.classification, RetryClassification::TransientFailure);
        assert!(!d_exhausted.should_retry);
        assert_eq!(d_exhausted.effective_status, "blocked");
    }

    #[test]
    fn plan_ingest_batch_splits_respects_byte_budget_and_keeps_oversized_single_item() {
        let budget = 180 * 1024;
        let sizes = vec![90_000, 90_000, 50_000, 210_000, 40_000];
        let batches = plan_ingest_batch_splits(&sizes, budget);
        assert_eq!(batches, vec![vec![0, 1], vec![2], vec![3], vec![4]]);
        assert!(plan_ingest_batch_splits(&[], budget).is_empty());
    }

    #[test]
    fn in_flight_running_or_queued_never_dispatches_duplicate() {
        let d_run = evaluate_note_work(
            "detox",
            "기존 메모",
            "기존 메모\n새 작업 추가해줘",
            "darwin",
            false,
            "running",
            200_000,
            180_000,
        );
        assert_eq!(d_run.kind, WorkDecisionKind::Skip);
        assert_eq!(d_run.reason, "already_in_flight");

        let d_q = evaluate_note_work(
            "detox",
            "",
            "긴급 수정 ㄱㄱ",
            "darwin",
            false,
            "queued",
            0,
            180_000,
        );
        assert_eq!(d_q.kind, WorkDecisionKind::Skip);
        assert_eq!(d_q.reason, "already_in_flight");
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryClassification {
    DeterministicPolicyBlock,
    ProviderOutage,
    TransientFailure,
    NonRetryable,
}

impl RetryClassification {
    pub fn as_str(&self) -> &'static str {
        match self {
            RetryClassification::DeterministicPolicyBlock => "deterministic_policy_block",
            RetryClassification::ProviderOutage => "provider_outage",
            RetryClassification::TransientFailure => "transient_failure",
            RetryClassification::NonRetryable => "non_retryable",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InboxRetryDecision {
    pub effective_status: String,
    pub classification: RetryClassification,
    pub should_retry: bool,
    pub consumes_retry_budget: bool,
    pub cooldown_remaining_ms: i64,
}

impl InboxRetryDecision {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"effectiveStatus\":\"{}\",\"classification\":\"{}\",\"shouldRetry\":{},\"consumesRetryBudget\":{},\"cooldownRemainingMs\":{}}}",
            escape_json(&self.effective_status),
            self.classification.as_str(),
            self.should_retry,
            self.consumes_retry_budget,
            self.cooldown_remaining_ms,
        )
    }
}

const DETERMINISTIC_POLICY_MARKERS: &[&str] = &[
    "작업 허용 목록 밖의 제공자 도구 이벤트",
    "허용 목록에 없습니다",
    "거절해 작업을 차단",
];

const PROVIDER_OUTAGE_MARKERS: &[&str] = &[
    "all eligible provider tiers failed",
    "provider_failure",
    "provider-unavailable",
    "provider_unavailable",
    "authentication required",
    "검증된 ai account router 계정",
    "antigravity_request_failed",
    "antigravity google 로그인이 필요",
    "temporarily_unavailable",
];

/// Classifies an OnlyChat inbox failure/block status so provider-outage failures
/// recover automatically without exhausting the transient retry budget.
#[allow(clippy::too_many_arguments)]
pub fn classify_inbox_retry(
    status: &str,
    failure_reason: &str,
    now_ms: i64,
    ref_ms: i64,
    transient_retry_count: i64,
    max_transient_retries: i64,
    transient_cooldown_ms: i64,
    provider_cooldown_ms: i64,
) -> InboxRetryDecision {
    let st = status.trim().to_lowercase();
    if st == "interrupted" {
        return InboxRetryDecision {
            effective_status: "interrupted".to_string(),
            classification: RetryClassification::TransientFailure,
            should_retry: true,
            consumes_retry_budget: false,
            cooldown_remaining_ms: 0,
        };
    }

    if st != "blocked" && st != "failed" {
        return InboxRetryDecision {
            effective_status: st,
            classification: RetryClassification::NonRetryable,
            should_retry: false,
            consumes_retry_budget: false,
            cooldown_remaining_ms: 0,
        };
    }

    let reason_lower = failure_reason.to_lowercase();
    if DETERMINISTIC_POLICY_MARKERS.iter().any(|m| reason_lower.contains(m)) {
        return InboxRetryDecision {
            effective_status: st,
            classification: RetryClassification::DeterministicPolicyBlock,
            should_retry: false,
            consumes_retry_budget: false,
            cooldown_remaining_ms: 0,
        };
    }

    let elapsed = if ref_ms > 0 { (now_ms - ref_ms).max(0) } else { 0 };
    if PROVIDER_OUTAGE_MARKERS.iter().any(|m| reason_lower.contains(m)) {
        let ready = provider_cooldown_ms <= 0 || (ref_ms > 0 && elapsed >= provider_cooldown_ms);
        let remaining = if ready {
            0
        } else if ref_ms > 0 {
            (provider_cooldown_ms - elapsed).max(0)
        } else {
            provider_cooldown_ms.max(0)
        };
        return InboxRetryDecision {
            effective_status: if ready { "interrupted".to_string() } else { st },
            classification: RetryClassification::ProviderOutage,
            should_retry: ready,
            consumes_retry_budget: false,
            cooldown_remaining_ms: remaining,
        };
    }

    if transient_retry_count < max_transient_retries {
        let ready = transient_cooldown_ms <= 0 || (ref_ms > 0 && elapsed >= transient_cooldown_ms);
        let remaining = if ready {
            0
        } else if ref_ms > 0 {
            (transient_cooldown_ms - elapsed).max(0)
        } else {
            transient_cooldown_ms.max(0)
        };
        return InboxRetryDecision {
            effective_status: if ready { "interrupted".to_string() } else { st },
            classification: RetryClassification::TransientFailure,
            should_retry: ready,
            consumes_retry_budget: true,
            cooldown_remaining_ms: remaining,
        };
    }

    InboxRetryDecision {
        effective_status: st,
        classification: RetryClassification::TransientFailure,
        should_retry: false,
        consumes_retry_budget: true,
        cooldown_remaining_ms: 0,
    }
}

/// Packs item indices into contiguous batches keeping total serialized UTF-8 bytes
/// within `max_batch_bytes` (while always keeping an oversized single item in its own batch).
pub fn plan_ingest_batch_splits(item_byte_sizes: &[usize], max_batch_bytes: usize) -> Vec<Vec<usize>> {
    if item_byte_sizes.is_empty() {
        return Vec::new();
    }
    let budget = max_batch_bytes.max(1024);
    const ENVELOPE_BYTES: usize = 128;
    const ITEM_FRAMING_BYTES: usize = 64;

    let mut batches: Vec<Vec<usize>> = Vec::new();
    let mut current: Vec<usize> = Vec::new();
    let mut current_bytes: usize = ENVELOPE_BYTES;

    for (idx, &sz) in item_byte_sizes.iter().enumerate() {
        let cost = sz.saturating_add(ITEM_FRAMING_BYTES);
        if !current.is_empty() && current_bytes.saturating_add(cost) > budget {
            batches.push(current);
            current = Vec::new();
            current_bytes = ENVELOPE_BYTES;
        }
        current.push(idx);
        current_bytes = current_bytes.saturating_add(cost);
    }

    if !current.is_empty() {
        batches.push(current);
    }
    batches
}

pub fn batch_splits_to_json(batches: &[Vec<usize>]) -> String {
    let inner: Vec<String> = batches
        .iter()
        .map(|b| {
            let nums: Vec<String> = b.iter().map(|i| i.to_string()).collect();
            format!("[{}]", nums.join(","))
        })
        .collect();
    format!("[{}]", inner.join(","))
}
