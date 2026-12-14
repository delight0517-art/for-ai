use std::collections::HashSet;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SanitizeReport {
    pub sanitized: String,
    pub raw_bytes: usize,
    pub sanitized_bytes: usize,
    pub dropped_duplicate_lines: usize,
    pub dropped_duplicate_blocks: usize,
    pub collapsed_blank_lines: usize,
    pub anomaly: bool,
}

fn is_stage1_start_marker(trimmed: &str) -> bool {
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("<!--") && lower.contains("for_ai_stage1_structured:v1")
}

fn is_stage1_end_marker(trimmed: &str) -> bool {
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("<!--") && lower.contains("for_ai_stage1_end")
}

fn is_checklist_line(trimmed: &str) -> bool {
    trimmed.starts_with("- [ ] ")
        || trimmed.starts_with("- [x] ")
        || trimmed.starts_with("- [X] ")
        || trimmed.starts_with("* [ ] ")
        || trimmed.starts_with("* [x] ")
        || trimmed.starts_with("* [X] ")
}

fn is_structural_marker(trimmed: &str) -> bool {
    trimmed == "---"
        || trimmed.starts_with("```")
        || trimmed.starts_with("'''")
        || trimmed.starts_with("───")
        || trimmed.starts_with("────")
}

pub fn sanitize_note_body(raw: &str) -> SanitizeReport {
    let raw_bytes = raw.len();
    let normalized = raw.replace("\r\n", "\n");
    let lines: Vec<&str> = normalized.lines().collect();

    let mut out: Vec<String> = Vec::with_capacity(lines.len());
    let mut current_section = String::from("_root");
    let mut seen_start_marker = false;
    let mut saw_end_marker = false;
    let mut last_non_empty: Option<String> = None;
    let mut seen_section_checklists: HashSet<(String, String)> = HashSet::new();
    let mut seen_section_prose: HashSet<(String, String)> = HashSet::new();
    let mut consecutive_blanks = 0usize;

    let mut dropped_duplicate_lines = 0usize;
    let mut dropped_duplicate_blocks = 0usize;
    let mut collapsed_blank_lines = 0usize;

    for raw_line in lines {
        let trimmed = raw_line.trim();

        if trimmed.is_empty() {
            if out.is_empty() || consecutive_blanks >= 1 {
                collapsed_blank_lines += 1;
                continue;
            }
            consecutive_blanks += 1;
            out.push(String::new());
            continue;
        }

        consecutive_blanks = 0;

        if is_stage1_start_marker(trimmed) {
            if seen_start_marker {
                dropped_duplicate_lines += 1;
                continue;
            }
            seen_start_marker = true;
            out.push(trimmed.to_string());
            last_non_empty = Some(trimmed.to_string());
            continue;
        }

        if is_stage1_end_marker(trimmed) {
            if saw_end_marker {
                dropped_duplicate_lines += 1;
            }
            saw_end_marker = true;
            // Defer keeping a single canonical end marker at the very end.
            continue;
        }

        if trimmed.starts_with('#') {
            current_section = trimmed.to_string();
            if last_non_empty.as_deref() == Some(trimmed) {
                dropped_duplicate_lines += 1;
                continue;
            }
            out.push(raw_line.to_string());
            last_non_empty = Some(trimmed.to_string());
            continue;
        }

        if is_structural_marker(trimmed) {
            if trimmed == "---" && last_non_empty.as_deref() == Some("---") {
                dropped_duplicate_lines += 1;
                continue;
            }
            out.push(raw_line.to_string());
            last_non_empty = Some(trimmed.to_string());
            continue;
        }

        if last_non_empty.as_deref() == Some(trimmed) {
            dropped_duplicate_lines += 1;
            continue;
        }

        if is_checklist_line(trimmed) {
            let key = (current_section.clone(), trimmed.to_string());
            if !seen_section_checklists.insert(key) {
                dropped_duplicate_lines += 1;
                continue;
            }
            out.push(raw_line.to_string());
            last_non_empty = Some(trimmed.to_string());
            continue;
        }

        let prose_key = (current_section.clone(), trimmed.to_string());
        if trimmed.chars().count() >= 5 && !seen_section_prose.insert(prose_key) {
            dropped_duplicate_lines += 1;
            if trimmed.chars().count() >= 20 {
                dropped_duplicate_blocks += 1;
            }
            continue;
        }

        out.push(raw_line.to_string());
        last_non_empty = Some(trimmed.to_string());
    }

    while out.last().map(|l| l.is_empty()).unwrap_or(false) {
        out.pop();
    }
    if saw_end_marker {
        out.push("<!-- for_ai_stage1_end -->".to_string());
    }

    let sanitized = out.join("\n");
    let sanitized_bytes = sanitized.len();
    let anomaly = dropped_duplicate_lines >= 3 || dropped_duplicate_blocks >= 1;

    SanitizeReport {
        sanitized,
        raw_bytes,
        sanitized_bytes,
        dropped_duplicate_lines,
        dropped_duplicate_blocks,
        collapsed_blank_lines,
        anomaly,
    }
}

pub fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 16);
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

pub fn sanitize_and_audit_json(
    raw: &str,
    writer: &str,
    os: &str,
    note_id: &str,
    ts_ms: i64,
    audit_log_path: &str,
) -> String {
    let report = sanitize_note_body(raw);
    let trimmed_path = audit_log_path.trim();
    if !trimmed_path.is_empty() {
        let audit_line = format!(
            "{{\"tsMs\":{},\"writer\":\"{}\",\"os\":\"{}\",\"noteId\":\"{}\",\"rawBytes\":{},\"sanitizedBytes\":{},\"droppedDuplicateLines\":{},\"droppedDuplicateBlocks\":{},\"collapsedBlankLines\":{},\"anomaly\":{}}}\n",
            ts_ms,
            json_escape(writer),
            json_escape(os),
            json_escape(note_id),
            report.raw_bytes,
            report.sanitized_bytes,
            report.dropped_duplicate_lines,
            report.dropped_duplicate_blocks,
            report.collapsed_blank_lines,
            report.anomaly,
        );
        let p = Path::new(trimmed_path);
        if let Some(parent) = p.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(p) {
            let _ = file.write_all(audit_line.as_bytes());
        }
    }

    format!(
        "{{\"sanitized\":\"{}\",\"rawBytes\":{},\"sanitizedBytes\":{},\"droppedDuplicateLines\":{},\"droppedDuplicateBlocks\":{},\"collapsedBlankLines\":{},\"anomaly\":{}}}",
        json_escape(&report.sanitized),
        report.raw_bytes,
        report.sanitized_bytes,
        report.dropped_duplicate_lines,
        report.dropped_duplicate_blocks,
        report.collapsed_blank_lines,
        report.anomaly,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn collapses_repeated_short_lines_and_blank_runs() {
        let mut raw = String::from("요구사항 시작\n");
        for _ in 0..20 {
            raw.push_str("detox 앱에서\n\n\n\n");
        }
        let r = sanitize_note_body(&raw);
        assert!(r.anomaly);
        assert!(r.dropped_duplicate_lines >= 19);
        assert!(r.collapsed_blank_lines >= 30);
        assert_eq!(r.sanitized.matches("detox 앱에서").count(), 1);
    }

    #[test]
    fn collapses_repeated_paragraphs_and_stage1_markers() {
        let raw = concat!(
            "<!-- for_ai_stage1_structured:v1 raw_hash=aaaa1111 -->\n",
            "<!-- for_ai_stage1_structured:v1 raw_hash=bbbb2222 -->\n",
            "## 📝 원문 (보존)\n",
            "```text\n",
            "___wild card 차단하기를 만들어줄래 ? ?\n",
            "___wild card 차단하기를 만들어줄래 ? ?\n",
            "그래서 지금 내가 접속한 사이트의 웹사이트의 url 일부를 입력을 하면 확인 누르면 숨겨줘\n",
            "\n",
            "그래서 지금 내가 접속한 사이트의 웹사이트의 url 일부를 입력을 하면 확인 누르면 숨겨줘\n",
            "```\n",
            "<!-- for_ai_stage1_end -->\n",
            "<!-- for_ai_stage1_end -->\n"
        );
        let r = sanitize_note_body(raw);
        assert!(r.anomaly);
        assert_eq!(r.sanitized.matches("for_ai_stage1_structured:v1").count(), 1);
        assert_eq!(r.sanitized.matches("for_ai_stage1_end").count(), 1);
        assert_eq!(r.sanitized.matches("___wild card 차단하기를 만들어줄래 ? ?").count(), 1);
    }

    #[test]
    fn preserves_identical_checklist_items_across_windows_and_mac_sections() {
        let raw = concat!(
            "<!-- for_ai_stage1_structured:v1 raw_hash=123456 -->\n",
            "## 🖥️ Windows 할 일 [Windows]\n",
            "- [ ] 와일드카드 차단 UI를 구현합니다.\n\n",
            "## 🍎 Mac 할 일 [Mac]\n",
            "- [ ] 와일드카드 차단 UI를 구현합니다.\n",
            "<!-- for_ai_stage1_end -->"
        );
        let r = sanitize_note_body(raw);
        assert!(!r.anomaly);
        assert_eq!(r.dropped_duplicate_lines, 0);
        assert_eq!(r.sanitized.matches("와일드카드 차단 UI를 구현합니다.").count(), 2);
    }

    #[test]
    fn preserves_identical_prose_across_distinct_sections() {
        let raw = concat!(
            "## Mac 상태\n",
            "현재 동기화 상태를 확인합니다.\n\n",
            "## Windows 상태\n",
            "현재 동기화 상태를 확인합니다.\n"
        );
        let r = sanitize_note_body(raw);

        assert_eq!(r.dropped_duplicate_lines, 0);
        assert_eq!(r.sanitized.matches("현재 동기화 상태를 확인합니다.").count(), 2);
    }

    #[test]
    fn writes_provenance_audit_jsonl_entry() {
        let tmp = std::env::temp_dir().join(format!("for_ai_sanitizer_audit_{}.jsonl", std::process::id()));
        let _ = fs::remove_file(&tmp);
        let json_out = sanitize_and_audit_json(
            "abc\nabcdef\nabcdef\nabcdef\nabcdef",
            "test_writer",
            "mac",
            "note-123",
            1700000000000,
            tmp.to_str().unwrap(),
        );
        assert!(json_out.contains("\"anomaly\":true"));
        let logged = fs::read_to_string(&tmp).unwrap();
        assert!(logged.contains("\"writer\":\"test_writer\""));
        assert!(logged.contains("\"noteId\":\"note-123\""));
        assert!(logged.contains("\"droppedDuplicateLines\":3"));
        let _ = fs::remove_file(&tmp);
    }
}
