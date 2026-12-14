use crate::merge::merge_three_way;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EditorSyncAction {
    KeepLocal,
    DeferRemote,
    ApplyRemote,
    ApplyMerged,
}

impl EditorSyncAction {
    pub fn as_str(&self) -> &'static str {
        match self {
            EditorSyncAction::KeepLocal => "keep_local",
            EditorSyncAction::DeferRemote => "defer_remote",
            EditorSyncAction::ApplyRemote => "apply_remote",
            EditorSyncAction::ApplyMerged => "apply_merged",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EditorSyncDecision {
    pub action: EditorSyncAction,
    pub merged_text: String,
    pub cursor_utf16: usize,
    pub needs_push: bool,
    pub reason: String,
}

impl EditorSyncDecision {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"action\":\"{}\",\"mergedText\":\"{}\",\"cursorUtf16\":{},\"needsPush\":{},\"reason\":\"{}\"}}",
            self.action.as_str(),
            escape_json(&self.merged_text),
            self.cursor_utf16,
            self.needs_push,
            escape_json(&self.reason),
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
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

/// Reconciles incoming remote state with local editor state without losing active user typing
/// or resetting cursor position ("태초마을").
#[allow(clippy::too_many_arguments)]
pub fn reconcile_editor_sync(
    base: &str,
    local: &str,
    remote: &str,
    cursor_utf16: usize,
    is_typing_active: bool,
    last_local_edit_age_ms: i64,
    typing_quiet_window_ms: i64,
    local_edit_epoch: i64,
    synced_edit_epoch: i64,
) -> EditorSyncDecision {
    let local_u16_len = local.encode_utf16().count();
    let clamped_cursor = cursor_utf16.min(local_u16_len);

    if local == remote {
        return EditorSyncDecision {
            action: EditorSyncAction::KeepLocal,
            merged_text: local.to_string(),
            cursor_utf16: clamped_cursor,
            needs_push: false,
            reason: "already_in_sync".to_string(),
        };
    }

    let in_quiet_window =
        last_local_edit_age_ms >= 0 && last_local_edit_age_ms < typing_quiet_window_ms.max(0);
    if is_typing_active || in_quiet_window {
        let remote_changed = !remote.is_empty() && remote != base;
        return EditorSyncDecision {
            action: if remote_changed {
                EditorSyncAction::DeferRemote
            } else {
                EditorSyncAction::KeepLocal
            },
            merged_text: local.to_string(),
            cursor_utf16: clamped_cursor,
            needs_push: true,
            reason: if is_typing_active {
                "active_typing_deferred".to_string()
            } else {
                "typing_quiet_window_deferred".to_string()
            },
        };
    }

    let has_unsynced_local = local_edit_epoch > synced_edit_epoch;
    if has_unsynced_local && !local.trim().is_empty() {
        let remote_empty_wipe = remote.trim().is_empty();
        let severe_truncation = local.len() >= 40
            && remote.len().saturating_mul(2) < local.len()
            && base.len() <= local.len();
        if remote_empty_wipe || severe_truncation {
            return EditorSyncDecision {
                action: EditorSyncAction::KeepLocal,
                merged_text: local.to_string(),
                cursor_utf16: clamped_cursor,
                needs_push: true,
                reason: "anti_wipe_protected_unsynced_local".to_string(),
            };
        }
    }

    if !base.is_empty() && remote == base {
        return EditorSyncDecision {
            action: EditorSyncAction::KeepLocal,
            merged_text: local.to_string(),
            cursor_utf16: clamped_cursor,
            needs_push: true,
            reason: "remote_unchanged_local_ahead".to_string(),
        };
    }

    if !base.is_empty() && local == base {
        let remapped = remap_cursor_utf16(local, remote, clamped_cursor);
        return EditorSyncDecision {
            action: EditorSyncAction::ApplyRemote,
            merged_text: remote.to_string(),
            cursor_utf16: remapped,
            needs_push: false,
            reason: "local_clean_fast_forward".to_string(),
        };
    }

    let merged = merge_with_intraline_preservation(base, local, remote);
    if merged == local {
        return EditorSyncDecision {
            action: EditorSyncAction::KeepLocal,
            merged_text: merged,
            cursor_utf16: clamped_cursor,
            needs_push: local != remote,
            reason: "merged_equals_local".to_string(),
        };
    }

    let remapped = remap_cursor_utf16(local, &merged, clamped_cursor);
    let needs_push = merged != remote;
    EditorSyncDecision {
        action: if merged == remote && local.trim().is_empty() {
            EditorSyncAction::ApplyRemote
        } else {
            EditorSyncAction::ApplyMerged
        },
        merged_text: merged,
        cursor_utf16: remapped,
        needs_push,
        reason: "three_way_non_destructive_merge".to_string(),
    }
}

fn merge_with_intraline_preservation(base: &str, local: &str, remote: &str) -> String {
    let base_norm = base.replace("\r\n", "\n");
    let local_norm = local.replace("\r\n", "\n");
    let remote_norm = remote.replace("\r\n", "\n");

    let base_lines: Vec<&str> = base_norm.lines().collect();
    let local_lines: Vec<&str> = local_norm.lines().collect();
    let remote_lines: Vec<&str> = remote_norm.lines().collect();

    // Common case while user is typing at the end or middle of a single line while remote
    // concurrently modified the same line (e.g., status tag or suffix).
    if base_lines.len() == local_lines.len()
        && local_lines.len() == remote_lines.len()
        && !local_lines.is_empty()
    {
        let mut out = Vec::with_capacity(local_lines.len());
        let mut handled_all = true;
        for i in 0..local_lines.len() {
            let b = base_lines[i];
            let l = local_lines[i];
            let r = remote_lines[i];
            if l == r {
                out.push(l.to_string());
            } else if l == b {
                out.push(r.to_string());
            } else if r == b {
                out.push(l.to_string());
            } else if !b.is_empty() && l.starts_with(b) && r.starts_with(b) {
                let l_tail = &l[b.len()..];
                let r_tail = &r[b.len()..];
                if l_tail.contains(r_tail) {
                    out.push(l.to_string());
                } else if r_tail.contains(l_tail) {
                    out.push(r.to_string());
                } else {
                    out.push(format!("{b}{l_tail} {r_tail}"));
                }
            } else {
                handled_all = false;
                break;
            }
        }
        if handled_all {
            return out.join("\n");
        }
    }

    merge_three_way(base, local, remote)
}

/// Remaps a UTF-16 cursor offset from `local` to `merged` using longest common UTF-16
/// prefix and suffix so unaffected text around the caret keeps exact selection offsets.
pub fn remap_cursor_utf16(local: &str, merged: &str, cursor_utf16: usize) -> usize {
    let local_u16: Vec<u16> = local.encode_utf16().collect();
    let merged_u16: Vec<u16> = merged.encode_utf16().collect();
    let local_len = local_u16.len();
    let merged_len = merged_u16.len();
    let clamped = cursor_utf16.min(local_len);

    let min_len = local_len.min(merged_len);
    let mut lcp = 0usize;
    while lcp < min_len && local_u16[lcp] == merged_u16[lcp] {
        lcp += 1;
    }

    let mut lcs = 0usize;
    let remaining = min_len - lcp;
    while lcs < remaining && local_u16[local_len - 1 - lcs] == merged_u16[merged_len - 1 - lcs] {
        lcs += 1;
    }

    if clamped <= lcp {
        return clamped;
    }
    let suffix_start_local = local_len.saturating_sub(lcs);
    if clamped >= suffix_start_local {
        let dist_from_end = local_len - clamped;
        return merged_len.saturating_sub(dist_from_end);
    }

    // Caret was inside the changed window: keep relative offset without escaping changed bounds.
    let offset_in_changed = clamped - lcp;
    let merged_changed_end = merged_len.saturating_sub(lcs);
    (lcp + offset_in_changed).min(merged_changed_end)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn active_typing_defers_remote_without_touching_buffer_or_cursor() {
        let decision = reconcile_editor_sync(
            "초기 본문",
            "초기 본문\n지금 막 치고 있는 문장",
            "초기 본문\n다른 기기 수정",
            18,
            true,
            100,
            3000,
            5,
            4,
        );
        assert_eq!(decision.action, EditorSyncAction::DeferRemote);
        assert_eq!(decision.merged_text, "초기 본문\n지금 막 치고 있는 문장");
        assert_eq!(decision.cursor_utf16, 18);
        assert!(decision.needs_push);
    }

    #[test]
    fn anti_wipe_blocks_empty_or_truncated_remote_overwrite() {
        let long_local = "사용자가 방금 작성한 긴 요청 내용입니다. 동기화 도중 서버의 빈 응답으로 인해 날아가면 안 됩니다.";
        let decision = reconcile_editor_sync(
            "이전 텍스트",
            long_local,
            "",
            32,
            false,
            5000,
            3000,
            9,
            8,
        );
        assert_eq!(decision.action, EditorSyncAction::KeepLocal);
        assert_eq!(decision.merged_text, long_local);
        assert_eq!(decision.cursor_utf16, 32);
        assert!(decision.needs_push);
    }

    #[test]
    fn intraline_and_multiline_merge_preserves_typing_and_cursor() {
        let decision = reconcile_editor_sync(
            "line1\nline2",
            "line1\nline2 typing\nline3",
            "prefix remote\nline1\nline2",
            18,
            false,
            4000,
            3000,
            3,
            2,
        );
        assert_eq!(decision.action, EditorSyncAction::ApplyMerged);
        assert!(decision.merged_text.contains("line2 typing"));
        assert!(decision.merged_text.contains("prefix remote"));
        assert!(decision.cursor_utf16 >= 18);
    }
}
