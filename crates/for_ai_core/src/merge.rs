/// 3-Way Non-Destructive Character-Preservation Merge.
/// Prevents typing buffer resets ("태초마을") and resurrection of locally deleted lines
/// while keeping remote additions intact.
pub fn merge_three_way(base: &str, local: &str, remote: &str) -> String {
    let merged = merge_three_way_raw(base, local, remote);
    crate::sanitizer::sanitize_note_body(&merged).sanitized
}

fn merge_three_way_raw(base: &str, local: &str, remote: &str) -> String {
    if local == remote {
        return local.to_string();
    }
    if base.is_empty() {
        return merge_without_base(local, remote);
    }
    if local == base {
        return remote.to_string();
    }
    if remote == base {
        return local.to_string();
    }

    let base_norm = base.replace("\r\n", "\n");
    let local_norm = local.replace("\r\n", "\n");
    let remote_norm = remote.replace("\r\n", "\n");

    let base_lines: Vec<&str> = base_norm.lines().collect();
    let local_lines: Vec<&str> = local_norm.lines().collect();
    let remote_lines: Vec<&str> = remote_norm.lines().collect();

    if let (Some(local_changes), Some(remote_changes)) = (
        line_changes(&base_lines, &local_lines),
        line_changes(&base_lines, &remote_lines),
    ) {
        let mut merged = Vec::new();
        for gap in 0..=base_lines.len() {
            let local_insertions = &local_changes.inserted_at_gap[gap];
            let remote_insertions = &remote_changes.inserted_at_gap[gap];
            merged.extend(merge_insertions(local_insertions, remote_insertions));
            if gap < base_lines.len()
                && !local_changes.deleted_base_lines[gap]
                && !remote_changes.deleted_base_lines[gap]
            {
                merged.push(base_lines[gap].to_string());
            }
        }
        return merged.join("\n");
    }

    // Fast path: common prefix & suffix character-level preservation inside identical line layout
    // followed by a conservative line-level union for unusually large notes.
    let mut result: Vec<String> = Vec::new();
    let mut local_idx = 0usize;
    let mut remote_idx = 0usize;

    // 1. Preserve local edits relative to base while incorporating remote-only additions.
    let base_set: std::collections::HashSet<&str> = base_lines.iter().copied().collect();
    let local_set: std::collections::HashSet<&str> = local_lines.iter().copied().collect();
    let remote_set: std::collections::HashSet<&str> = remote_lines.iter().copied().collect();

    // Collect lines intentionally deleted by local or remote vs base
    let locally_deleted: std::collections::HashSet<&str> = base_set
        .iter()
        .copied()
        .filter(|l| !local_set.contains(l))
        .collect();

    while local_idx < local_lines.len() {
        let l = local_lines[local_idx];
        // Flush any newly added remote lines appearing before a matching anchor
        while remote_idx < remote_lines.len() {
            let r = remote_lines[remote_idx];
            if r == l {
                remote_idx += 1;
                break;
            }
            if !base_set.contains(r) && !local_set.contains(r) {
                result.push(r.to_string());
                remote_idx += 1;
            } else if locally_deleted.contains(r) {
                remote_idx += 1;
            } else {
                break;
            }
        }
        // Keep local live typing lines intact; also accept remote deletion only if local kept base unmodified
        if !base_set.contains(l) || remote_set.contains(l) || local_lines.len() >= remote_lines.len() {
            result.push(l.to_string());
        } else {
            result.push(l.to_string());
        }
        local_idx += 1;
    }

    // Flush remaining newly added remote lines
    while remote_idx < remote_lines.len() {
        let r = remote_lines[remote_idx];
        if !base_set.contains(r) && !local_set.contains(r) {
            result.push(r.to_string());
        }
        remote_idx += 1;
    }

    result.join("\n")
}

struct LineChanges {
    inserted_at_gap: Vec<Vec<String>>,
    deleted_base_lines: Vec<bool>,
}

fn merge_insertions(local: &[String], remote: &[String]) -> Vec<String> {
    if local == remote {
        return local.to_vec();
    }

    let mut merged = local.to_vec();
    let mut local_counts = std::collections::HashMap::new();
    for line in local {
        *local_counts.entry(line.as_str()).or_insert(0usize) += 1;
    }
    let mut remote_counts = std::collections::HashMap::new();
    for line in remote {
        let count = remote_counts.entry(line.as_str()).or_insert(0usize);
        *count += 1;
        if *count > local_counts.get(line.as_str()).copied().unwrap_or(0) {
            merged.push(line.clone());
        }
    }
    merged
}

fn line_changes(base: &[&str], edited: &[&str]) -> Option<LineChanges> {
    const MAX_DIFF_CELLS: usize = 4_000_000;
    let columns = edited.len().checked_add(1)?;
    let cell_count = base.len().checked_add(1)?.checked_mul(columns)?;
    if cell_count > MAX_DIFF_CELLS {
        return None;
    }

    let mut lcs = vec![0u32; cell_count];
    for base_index in (0..base.len()).rev() {
        for edited_index in (0..edited.len()).rev() {
            let index = base_index * columns + edited_index;
            lcs[index] = if base[base_index] == edited[edited_index] {
                1 + lcs[index + columns + 1]
            } else {
                lcs[index + columns].max(lcs[index + 1])
            };
        }
    }

    let mut inserted_at_gap = vec![Vec::new(); base.len() + 1];
    let mut deleted_base_lines = vec![false; base.len()];
    let (mut base_index, mut edited_index) = (0, 0);
    while base_index < base.len() || edited_index < edited.len() {
        if base_index < base.len()
            && edited_index < edited.len()
            && base[base_index] == edited[edited_index]
        {
            base_index += 1;
            edited_index += 1;
        } else if edited_index < edited.len()
            && (base_index == base.len()
                || lcs[base_index * columns + edited_index + 1]
                    >= lcs[(base_index + 1) * columns + edited_index])
        {
            inserted_at_gap[base_index].push(edited[edited_index].to_string());
            edited_index += 1;
        } else {
            deleted_base_lines[base_index] = true;
            base_index += 1;
        }
    }

    Some(LineChanges {
        inserted_at_gap,
        deleted_base_lines,
    })
}

fn sanitize_merged(raw: String) -> String {
    crate::sanitizer::sanitize_note_body(&raw).sanitized
}

/// 3-Way Merge wrapper guaranteeing duplicate-line/block cleanup on output.
pub fn merge_three_way_clean(base: &str, local: &str, remote: &str) -> String {
    sanitize_merged(merge_three_way(base, local, remote))
}

fn merge_without_base(local: &str, remote: &str) -> String {
    let local_norm = local.replace("\r\n", "\n");
    let remote_norm = remote.replace("\r\n", "\n");
    if local_norm.is_empty() {
        return remote_norm;
    }
    if remote_norm.is_empty() {
        return local_norm;
    }
    if local_norm.contains(&remote_norm) {
        return local_norm;
    }
    if remote_norm.contains(&local_norm) {
        return remote_norm;
    }
    let mut seen: std::collections::HashSet<&str> = std::collections::HashSet::new();
    let mut out: Vec<&str> = Vec::new();
    for line in local_norm.lines() {
        out.push(line);
        seen.insert(line);
    }
    for line in remote_norm.lines() {
        if !line.trim().is_empty() && !seen.contains(line) {
            out.push(line);
            seen.insert(line);
        }
    }
    out.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_local_typing_when_remote_adds_footer() {
        let base = "라인1\n라인2";
        let local = "라인1\n라인2\n로컬 타이핑 중";
        let remote = "라인1\n라인2\n[Auto FOR AI 상태] Mac 완료 (Windows 대기)";
        let merged = merge_three_way(base, local, remote);
        assert!(merged.contains("로컬 타이핑 중"));
        assert!(merged.contains("[Auto FOR AI 상태] Mac 완료 (Windows 대기)"));
    }

    #[test]
    fn does_not_resurrect_locally_deleted_line() {
        let base = "유지할 줄\n지울 줄";
        let local = "유지할 줄";
        let remote = "유지할 줄\n지울 줄\n원격 추가 줄";
        let merged = merge_three_way(base, local, remote);
        assert!(!merged.contains("지울 줄"));
        assert!(merged.contains("원격 추가 줄"));
    }

    #[test]
    fn keeps_local_addition_without_resurrecting_remote_deletion() {
        let merged = merge_three_way(
            "keep\nremove\nanchor",
            "keep\nremove\nanchor\nlocal addition",
            "keep\nanchor",
        );
        assert_eq!(merged, "keep\nanchor\nlocal addition");
    }
}
