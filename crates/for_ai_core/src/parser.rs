/// Extracts `[[wikilink]]` targets preserving order without duplicates.
pub fn extract_wikilinks(text: &str) -> Vec<String> {
    let mut links = Vec::new();
    let mut cursor = 0usize;
    let bytes = text.as_bytes();
    while cursor + 3 < bytes.len() {
        if let Some(start_rel) = text[cursor..].find("[[") {
            let after_open = cursor + start_rel + 2;
            if let Some(end_rel) = text[after_open..].find("]]") {
                let candidate = text[after_open..after_open + end_rel].trim();
                if !candidate.is_empty()
                    && !candidate.contains('\n')
                    && !links.iter().any(|existing| existing == candidate)
                {
                    links.push(candidate.to_string());
                }
                cursor = after_open + end_rel + 2;
            } else {
                break;
            }
        } else {
            break;
        }
    }
    links
}

/// Classifies whether a note belongs in the `[프롬프트 보관함]` category tab.
pub fn is_prompt_note(title: &str, body: &str) -> bool {
    let lower_title = title.to_lowercase();
    let lower_body = body.to_lowercase();
    lower_title.contains("[프롬프트]")
        || lower_title.contains("프롬프트")
        || lower_title.contains("prompt")
        || lower_body.trim_start().starts_with("[프롬프트]")
        || lower_body.contains("#프롬프트")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DualOsStatus {
    BothPending,
    WindowsTodo,
    MacTodo,
    BothCompleted,
}

impl DualOsStatus {
    pub fn as_str(&self) -> &'static str {
        match self {
            DualOsStatus::BothPending => "both_pending",
            DualOsStatus::WindowsTodo => "windows_todo",
            DualOsStatus::MacTodo => "mac_todo",
            DualOsStatus::BothCompleted => "both_completed",
        }
    }

    pub fn from_flags(win_done: bool, mac_done: bool) -> Self {
        match (win_done, mac_done) {
            (true, true) => DualOsStatus::BothCompleted,
            (false, true) => DualOsStatus::WindowsTodo,
            (true, false) => DualOsStatus::MacTodo,
            (false, false) => DualOsStatus::BothPending,
        }
    }

    pub fn win_done(&self) -> bool {
        matches!(self, DualOsStatus::MacTodo | DualOsStatus::BothCompleted)
    }

    pub fn mac_done(&self) -> bool {
        matches!(self, DualOsStatus::WindowsTodo | DualOsStatus::BothCompleted)
    }
}

fn parse_os_comment_tag(combined: &str) -> Option<(bool, bool)> {
    let lower = combined.to_lowercase();
    let idx = lower.rfind("for_ai_os_status:")?;
    let rest = &lower[idx..];
    let end = rest.find("-->").unwrap_or_else(|| rest.len().min(80));
    let slice = &rest[..end];
    let win_done = if slice.contains("win=true") {
        true
    } else if slice.contains("win=false") {
        false
    } else {
        return None;
    };
    let mac_done = if slice.contains("mac=true") {
        true
    } else if slice.contains("mac=false") {
        false
    } else {
        return None;
    };
    Some((win_done, mac_done))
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

/// Evaluates Dual-OS status matching `ForAiDualOsStatusHelper`.
/// Explicit status is a fallback; unchecked work overrides a done flag.
pub fn evaluate_dual_os_status(title: &str, body: &str) -> DualOsStatus {
    let combined = format!("{title}\n{body}");
    let status_hint = parse_os_comment_tag(&combined).or_else(|| {
        if combined.contains("양쪽(Win+Mac) 완료") || combined.contains("both_completed") {
            Some((true, true))
        } else if combined.contains("Mac 완료 (Windows 대기)") {
            Some((false, true))
        } else if combined.contains("Windows 완료 (Mac 대기)") {
            Some((true, false))
        } else {
            None
        }
    });

    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Section {
        Shared,
        Windows,
        Mac,
    }

    let mut section = Section::Shared;
    let mut win_checked = 0usize;
    let mut win_unchecked = 0usize;
    let mut mac_checked = 0usize;
    let mut mac_unchecked = 0usize;
    let mut shared_checked = 0usize;
    let mut shared_unchecked = 0usize;
    let mut in_auto_footer = false;

    for raw_line in body.lines() {
        let line = raw_line.trim();
        let unboxed = strip_checkbox_prefix(line);
        if unboxed.starts_with("─── 🤖 Auto FOR AI") {
            in_auto_footer = true;
            continue;
        }
        if in_auto_footer {
            if line.starts_with('─') {
                in_auto_footer = false;
            }
            continue;
        }
        if unboxed.starts_with("[Auto FOR AI 상태]")
            || unboxed.starts_with("상태:")
            || unboxed.starts_with("상태 :")
        {
            continue;
        }
        let lower = line.to_lowercase();
        let has_win = lower.contains("windows") || lower.contains("윈도우");
        let has_mac = lower.contains("mac") || lower.contains("맥") || lower.contains("ios") || lower.contains("아이폰");

        if line.starts_with('#') || line.ends_with(':') || lower.contains("후속 과제") || lower.contains("대기 내역") || lower.contains("완료 내역") {
            if has_win && !has_mac {
                section = Section::Windows;
            } else if has_mac && !has_win {
                section = Section::Mac;
            } else if lower.contains("공통") || lower.contains("both") || lower.contains("양쪽") {
                section = Section::Shared;
            }
        }

        let checked = is_checked_box(line);
        let unchecked = is_unchecked_box(line);
        if !checked && !unchecked {
            continue;
        }

        let target = if has_win && !has_mac {
            Section::Windows
        } else if has_mac && !has_win {
            Section::Mac
        } else {
            section
        };

        match target {
            Section::Windows => {
                if checked {
                    win_checked += 1;
                } else {
                    win_unchecked += 1;
                }
            }
            Section::Mac => {
                if checked {
                    mac_checked += 1;
                } else {
                    mac_unchecked += 1;
                }
            }
            Section::Shared => {
                if checked {
                    shared_checked += 1;
                } else {
                    shared_unchecked += 1;
                }
            }
        }
    }

    let has_win_items = win_checked + win_unchecked > 0;
    let has_mac_items = mac_checked + mac_unchecked > 0;
    let has_shared_items = shared_checked + shared_unchecked > 0;

    if let Some((win_done, mac_done)) = status_hint {
        let shared_pending = has_shared_items && shared_unchecked > 0;
        return DualOsStatus::from_flags(
            win_done && win_unchecked == 0 && !shared_pending,
            mac_done && mac_unchecked == 0 && !shared_pending,
        );
    }

    if has_win_items || has_mac_items {
        let win_done = if has_win_items {
            win_unchecked == 0 && win_checked > 0
        } else {
            has_shared_items && shared_unchecked == 0 && shared_checked > 0
        };
        let mac_done = if has_mac_items {
            mac_unchecked == 0 && mac_checked > 0
        } else {
            has_shared_items && shared_unchecked == 0 && shared_checked > 0
        };
        return DualOsStatus::from_flags(win_done, mac_done);
    }

    if has_shared_items {
        let all_done = shared_unchecked == 0 && shared_checked > 0;
        return DualOsStatus::from_flags(all_done, all_done);
    }

    DualOsStatus::BothPending
}

fn contains_token_word(text: &str, token: &str) -> bool {
    let tlen = token.len();
    for (idx, _) in text.match_indices(token) {
        let before_ok = idx == 0
            || text[..idx]
                .chars()
                .next_back()
                .map(|c| c.is_whitespace() || matches!(c, '[' | '/' | ':' | '-' | '('))
                .unwrap_or(true);
        let after_idx = idx + tlen;
        let after_ok = after_idx >= text.len()
            || text[after_idx..]
                .chars()
                .next()
                .map(|c| c.is_whitespace() || matches!(c, ']' | '/' | ':' | '-' | ')' | ','))
                .unwrap_or(true);
        if before_ok && after_ok {
            return true;
        }
    }
    false
}

fn match_app_id_text(text: &str) -> Option<&'static str> {
    let lower = text.to_lowercase();
    if lower.contains("3f 브라우저")
        || lower.contains("3f browser")
        || lower.contains("threef_browser")
        || contains_token_word(&lower, "3f")
    {
        return Some("threef_browser");
    }
    if lower.contains("focus fence")
        || lower.contains("focusfence")
        || lower.contains("focus_fence")
        || contains_token_word(&lower, "ff")
    {
        return Some("focus_fence");
    }
    if lower.contains("포모도로")
        || lower.contains("pomodoro")
        || lower.contains("pomdoro")
        || lower.contains("vintage pomodro")
    {
        return Some("pomodoro");
    }
    if lower.contains("aieb") || lower.contains("educational book") || lower.contains("디지털북") {
        return Some("aieb");
    }
    if lower.contains("secom") || lower.contains("세콤") {
        return Some("secom");
    }
    if lower.contains("속기")
        || lower.contains("plover")
        || lower.contains("steno")
        || lower.contains("plover_steno")
    {
        return Some("plover_steno");
    }
    if lower.contains("detox") || lower.contains("디톡스") {
        return Some("detox");
    }
    if lower.contains("risesync")
        || lower.contains("라이즈싱크")
        || lower.contains("auto_alarm")
        || lower.contains("auto alarm")
    {
        return Some("risesync");
    }
    if lower.contains("수업 알리미") || lower.contains("everytime") {
        return Some("everytime_reminder");
    }
    if lower.contains("errand_radar") || lower.contains("errand radar") || lower.contains("챙겨줘") {
        return Some("errand_radar");
    }
    if lower.contains("ai auto router")
        || lower.contains("only chat")
        || lower.contains("onlychat")
        || lower.contains("only_chat")
    {
        return Some("only_chat");
    }
    if lower.contains("for ai") || lower.contains("for_ai") || lower.contains("forai") {
        return Some("for_ai");
    }
    None
}

fn extract_explicit_project(combined: &str) -> Option<String> {
    let lower = combined.to_lowercase();
    let idx = lower.find("[project:")?;
    let after = &lower[idx + "[project:".len()..];
    let end = after.find(']')?;
    let raw = after[..end].trim();
    if raw.is_empty()
        || !raw
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    {
        return None;
    }
    if raw == "idea" || raw == "forai" {
        return Some("for_ai".to_string());
    }
    Some(raw.to_string())
}

pub fn infer_app_id(title: &str, body: &str) -> String {
    let combined = format!("{title}\n{body}");
    if let Some(explicit) = extract_explicit_project(&combined) {
        return explicit;
    }
    let resolved = if let Some(from_title) = match_app_id_text(title) {
        from_title
    } else {
        match_app_id_text(&combined).unwrap_or("for_ai")
    };
    if resolved == "aieb" {
        let lower_body = body.to_lowercase();
        if lower_body.contains("for ai") || lower_body.contains("for_ai") || lower_body.contains("forai") {
            return "for_ai".to_string();
        }
    }
    resolved.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_wikilinks_and_prompt_classification() {
        let links = extract_wikilinks("참고 [[노트 A]] 및 [[노트 B]] 그리고 [[노트 A]]");
        assert_eq!(links, vec!["노트 A", "노트 B"]);
        assert!(is_prompt_note("[프롬프트] 코드 리뷰", "내용"));
        assert!(!is_prompt_note("detox", "광고 차단 수정"));
        assert_eq!(
            evaluate_dual_os_status("T", "[Auto FOR AI 상태] Mac 완료 (Windows 대기)"),
            DualOsStatus::WindowsTodo
        );
    }

    #[test]
    fn detects_section_based_win_done_mac_todo() {
        let body = r#"
## 1. 윈도우 작업 완료 내역 [Windows Complete]
- [x] **목록 우클릭 창 ID 복사**

## 3. 맥 작업 대기 내역 [Mac Pending]
- [ ] **맥 환경 Rust 코어 빌드**

## 4. iOS / 아이폰 앱 작업 대기 내역 [iPhone Pending]
- [ ] **첨부 사진 하단 본문 작성**
"#;
        let st = evaluate_dual_os_status("for ai", body);
        assert_eq!(st, DualOsStatus::MacTodo);
        assert!(st.win_done());
        assert!(!st.mac_done());
    }

    #[test]
    fn stale_os_status_marker_cannot_hide_unscoped_windows_work() {
        let body = "<!-- for_ai_os_status: win=true, mac=false -->\n\
- [ ] Windows status correction remains unverified";
        assert_eq!(
            evaluate_dual_os_status("AIEB", body),
            DualOsStatus::BothPending
        );
    }

    #[test]
    fn the_last_os_status_marker_wins_when_no_checklist_exists() {
        let body = "<!-- for_ai_os_status: win=true, mac=false -->\n\
<!-- for_ai_os_status: win=false, mac=false -->";
        assert_eq!(
            evaluate_dual_os_status("AIEB", body),
            DualOsStatus::BothPending
        );
    }

    #[test]
    fn title_first_app_inference_keeps_for_ai_even_when_body_mentions_onlychat() {
        let app = infer_app_id("for ai", "OnlyChat과 연동하고 Antigravity 모델 추가해줘");
        assert_eq!(app, "for_ai");
        assert_eq!(infer_app_id("risesync", "위치 체크해줘"), "risesync");
    }

    #[test]
    fn checkbox_wrapped_auto_for_ai_footer_does_not_mark_pending() {
        let body = "<!-- for_ai_os_status: win=true, mac=true -->\n\
## 🍎 Mac 할 일 [Mac]\n\
- [x] 완료된 작업\n\
- [ ] ─── 🤖 Auto FOR AI 처리 현황 ───\n\
상태: 완료\n\
─────────────────────────────";
        assert_eq!(
            evaluate_dual_os_status("For AI", body),
            DualOsStatus::BothCompleted
        );
    }
}
