use std::collections::HashSet;
use std::fs;
use std::path::{Component, Path};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromotionPlan {
    pub eligible: bool,
    pub project: String,
    pub repo_root: String,
    pub allowed_paths: Vec<String>,
    pub rejected_paths: Vec<String>,
    pub reason: String,
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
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
    out.push('"');
    out
}

fn json_str_array(items: &[String]) -> String {
    let mut out = String::from("[");
    for (i, item) in items.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&json_escape(item));
    }
    out.push(']');
    out
}

impl PromotionPlan {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"eligible\":{},\"project\":{},\"repoRoot\":{},\"allowedPaths\":{},\"rejectedPaths\":{},\"reason\":{}}}",
            if self.eligible { "true" } else { "false" },
            json_escape(&self.project),
            json_escape(&self.repo_root),
            json_str_array(&self.allowed_paths),
            json_str_array(&self.rejected_paths),
            json_escape(&self.reason),
        )
    }
}

const ALLOWED_EXTENSIONS: &[&str] = &[
    ".rs", ".py", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx", ".swift", ".dart",
    ".kt", ".java", ".go", ".c", ".cc", ".cpp", ".h", ".hpp", ".m", ".mm",
    ".json", ".yaml", ".yml", ".toml", ".md", ".html", ".css", ".scss", ".sh",
    ".plist", ".xml", ".sql",
];

const CODE_EXTENSIONS: &[&str] = &[
    ".rs", ".py", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx", ".swift", ".dart",
    ".kt", ".java", ".go", ".c", ".cc", ".cpp", ".h", ".hpp", ".m", ".mm", ".sh",
    ".html", ".css", ".scss",
];

const FORBIDDEN_DIR_SEGMENTS: &[&str] = &[
    ".git", "node_modules", "build", "dist", ".build", "deriveddata", "target",
    "pods", ".dart_tool", "__pycache__", ".venv", "vendor", ".idea", ".gradle",
];

const FORBIDDEN_BASENAMES: &[&str] = &[
    "vintage-pomodoro-data.json",
    "state_mac.json",
    "state_windows.json",
    "package-lock.json",
    "cargo.lock",
    "podfile.lock",
    "pubspec.lock",
    "auth.json",
    "passkeys.json",
    "for-ai-connector.json",
];

const FORBIDDEN_SUBSTRINGS: &[&str] = &[
    ".env", "secret", "credential", "keychain", ".pem", ".p12", ".keystore",
];

pub fn has_supported_extension(path: &str) -> bool {
    let lower = path.to_ascii_lowercase();
    ALLOWED_EXTENSIONS.iter().any(|ext| lower.ends_with(ext))
}

fn is_code_file(path: &str) -> bool {
    let lower = path.to_ascii_lowercase();
    CODE_EXTENSIONS.iter().any(|ext| lower.ends_with(ext))
}

pub fn is_forbidden_path(rel_path: &str) -> bool {
    let norm = rel_path.replace('\\', "/");
    let lower = norm.to_ascii_lowercase();
    if lower.is_empty() || lower.starts_with('/') || lower.contains("..") {
        return true;
    }
    let parts: Vec<&str> = lower.split('/').filter(|s| !s.is_empty()).collect();
    if parts.is_empty() {
        return true;
    }
    for seg in &parts {
        if FORBIDDEN_DIR_SEGMENTS.contains(seg) {
            return true;
        }
    }
    if let Some(base) = parts.last() {
        if FORBIDDEN_BASENAMES.contains(base) {
            return true;
        }
    }
    for bad in FORBIDDEN_SUBSTRINGS {
        if lower.contains(bad) {
            return true;
        }
    }
    false
}

fn strip_token_wrappers(raw: &str) -> &str {
    let mut s = raw.trim();
    loop {
        let before = s;
        s = s.trim_matches(|c: char| {
            matches!(
                c,
                '`' | '"' | '\'' | '(' | ')' | '[' | ']' | '{' | '}' | '<' | '>' | ',' | ';' | ':' | '*'
            )
        });
        // Strip trailing line/column numbers like :123 or :123:45 or #L12-L34
        if let Some(idx) = s.find("#L") {
            s = &s[..idx];
        }
        if let Some(colon) = s.rfind(':') {
            let tail = &s[colon + 1..];
            if !tail.is_empty() && tail.chars().all(|c| c.is_ascii_digit() || c == '-') {
                s = &s[..colon];
            }
        }
        if s == before {
            break;
        }
    }
    s
}

/// Extract candidate file paths (and optional unique bare filenames) from session text.
pub fn extract_candidate_candidates(text: &str) -> (Vec<String>, Vec<String>) {
    let mut path_out = Vec::new();
    let mut bare_out = Vec::new();
    let mut seen_path = HashSet::new();
    let mut seen_bare = HashSet::new();

    let mut current = String::new();
    let flush = |tok: &mut String,
                 path_out: &mut Vec<String>,
                 bare_out: &mut Vec<String>,
                 seen_path: &mut HashSet<String>,
                 seen_bare: &mut HashSet<String>| {
        if tok.is_empty() {
            return;
        }
        let cleaned = strip_token_wrappers(tok);
        if cleaned.len() >= 3
            && cleaned.len() <= 260
            && !cleaned.contains("://")
            && has_supported_extension(cleaned)
        {
            if cleaned.contains('/') || cleaned.contains('\\') {
                let normalized = cleaned.replace('\\', "/");
                if seen_path.insert(normalized.clone()) {
                    path_out.push(normalized);
                }
            } else if !cleaned.contains(':') && seen_bare.insert(cleaned.to_string()) {
                bare_out.push(cleaned.to_string());
            }
        }
        tok.clear();
    };

    for ch in text.chars() {
        if ch.is_whitespace() || matches!(ch, '"' | '\'' | '`' | ',' | ';' | '(' | ')' | '[' | ']' | '{' | '}' | '<' | '>') {
            flush(&mut current, &mut path_out, &mut bare_out, &mut seen_path, &mut seen_bare);
        } else {
            current.push(ch);
        }
    }
    flush(&mut current, &mut path_out, &mut bare_out, &mut seen_path, &mut seen_bare);

    (path_out, bare_out)
}

/// Extract candidate file paths from OnlyChat session JSONL and/or exploration markdown text.
pub fn extract_candidate_paths(text: &str) -> Vec<String> {
    extract_candidate_candidates(text).0
}

fn find_unique_basename_in_repo(canon_root: &Path, basenames: &[String]) -> Vec<String> {
    if basenames.is_empty() {
        return Vec::new();
    }
    let targets: HashSet<&str> = basenames.iter().map(|s| s.as_str()).collect();
    let mut counts: std::collections::HashMap<String, Vec<String>> = std::collections::HashMap::new();
    let mut stack = vec![canon_root.to_path_buf()];
    let mut visited_dirs = 0usize;

    while let Some(dir) = stack.pop() {
        visited_dirs += 1;
        if visited_dirs > 4000 {
            break;
        }
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(name_os) = path.file_name() else { continue };
            let name = name_os.to_string_lossy();
            let lower_name = name.to_ascii_lowercase();
            if path.is_dir() {
                if !FORBIDDEN_DIR_SEGMENTS.contains(&lower_name.as_str()) {
                    stack.push(path);
                }
            } else if path.is_file() && targets.contains(name.as_ref()) {
                if let Ok(rel_p) = path.strip_prefix(canon_root) {
                    let rel = rel_p.to_string_lossy().replace('\\', "/");
                    if !is_forbidden_path(&rel) {
                        counts.entry(name.to_string()).or_default().push(rel);
                    }
                }
            }
        }
    }

    let mut resolved = Vec::new();
    for base in basenames {
        if let Some(matches) = counts.get(base) {
            if matches.len() == 1 {
                resolved.push(matches[0].clone());
            }
        }
    }
    resolved
}

fn normalize_relative_candidate(candidate: &str, canon_root: &Path, raw_root: &Path) -> Option<String> {
    let mut c = candidate.trim().replace('\\', "/");
    while let Some(rest) = c.strip_prefix("./") {
        c = rest.to_string();
    }
    if c.starts_with('/') {
        let p = Path::new(&c);
        if let Ok(rel) = p.strip_prefix(canon_root) {
            c = rel.to_string_lossy().replace('\\', "/");
        } else if let Ok(rel) = p.strip_prefix(raw_root) {
            c = rel.to_string_lossy().replace('\\', "/");
        } else {
            return None;
        }
    }
    let p = Path::new(&c);
    for comp in p.components() {
        match comp {
            Component::Normal(_) => {}
            _ => return None,
        }
    }
    if c.is_empty() {
        None
    } else {
        Some(c)
    }
}

pub fn evaluate_promotion(
    project: &str,
    repo_root: &Path,
    session_text: &str,
    max_paths: usize,
) -> PromotionPlan {
    let cap = max_paths.clamp(1, 10);
    let canon_root = match fs::canonicalize(repo_root) {
        Ok(p) if p.is_dir() => p,
        _ => {
            return PromotionPlan {
                eligible: false,
                project: project.to_string(),
                repo_root: repo_root.display().to_string(),
                allowed_paths: Vec::new(),
                rejected_paths: Vec::new(),
                reason: "repo_root_missing".to_string(),
            };
        }
    };

    let (candidates, bare_candidates) = extract_candidate_candidates(session_text);
    let mut verified_code = Vec::new();
    let mut verified_other = Vec::new();
    let mut rejected = Vec::new();
    let mut seen_rel = HashSet::new();

    for cand in candidates {
        let Some(rel) = normalize_relative_candidate(&cand, &canon_root, repo_root) else {
            continue;
        };
        if !seen_rel.insert(rel.clone()) {
            continue;
        }
        if is_forbidden_path(&rel) {
            rejected.push(rel);
            continue;
        }
        let full = canon_root.join(&rel);
        match fs::canonicalize(&full) {
            Ok(canon_file) if canon_file.starts_with(&canon_root) && canon_file.is_file() => {
                if is_code_file(&rel) {
                    verified_code.push(rel);
                } else {
                    verified_other.push(rel);
                }
            }
            _ => {}
        }
    }

    if verified_code.is_empty() && verified_other.is_empty() && !bare_candidates.is_empty() {
        for rel in find_unique_basename_in_repo(&canon_root, &bare_candidates) {
            if !seen_rel.insert(rel.clone()) {
                continue;
            }
            if is_code_file(&rel) {
                verified_code.push(rel);
            } else {
                verified_other.push(rel);
            }
        }
    }

    let mut allowed = Vec::new();
    for p in verified_code.into_iter().chain(verified_other.into_iter()) {
        if allowed.len() >= cap {
            break;
        }
        allowed.push(p);
    }

    if allowed.is_empty() {
        PromotionPlan {
            eligible: false,
            project: project.to_string(),
            repo_root: canon_root.display().to_string(),
            allowed_paths: Vec::new(),
            rejected_paths: rejected,
            reason: "no_verified_target_paths".to_string(),
        }
    } else {
        PromotionPlan {
            eligible: true,
            project: project.to_string(),
            repo_root: canon_root.display().to_string(),
            allowed_paths: allowed,
            rejected_paths: rejected,
            reason: "ready_for_scoped_implementation".to_string(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn make_temp_repo(tag: &str) -> std::path::PathBuf {
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("for_ai_promoter_{tag}_{ts}"));
        fs::create_dir_all(dir.join("src")).unwrap();
        fs::create_dir_all(dir.join("docs")).unwrap();
        fs::create_dir_all(dir.join("node_modules/pkg")).unwrap();
        fs::write(dir.join("src/app.swift"), "// swift\n").unwrap();
        fs::write(dir.join("src/helper.rs"), "// rust\n").unwrap();
        fs::write(dir.join("docs/guide.md"), "# guide\n").unwrap();
        fs::write(dir.join("node_modules/pkg/index.js"), "// dep\n").unwrap();
        fs::write(dir.join("src/vintage-pomodoro-data.json"), "{}\n").unwrap();
        dir
    }

    #[test]
    fn extracts_and_prioritizes_verified_code_files_and_rejects_forbidden() {
        let repo = make_temp_repo("verify");
        let text = format!(
            r#"{{"tool":"read_file","path":"docs/guide.md"}}
            Found issue in `src/app.swift:42` and `{}/src/helper.rs#L10-L20`.
            Ignore node_modules/pkg/index.js, src/vintage-pomodoro-data.json, ../escape.rs, and src/missing.swift."#,
            repo.display()
        );
        let plan = evaluate_promotion("focus_fence", &repo, &text, 5);
        assert!(plan.eligible);
        assert_eq!(plan.allowed_paths, vec!["src/app.swift", "src/helper.rs", "docs/guide.md"]);
        assert!(plan.rejected_paths.contains(&"node_modules/pkg/index.js".to_string()));
        assert!(plan.rejected_paths.contains(&"src/vintage-pomodoro-data.json".to_string()));
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn returns_ineligible_when_no_existing_files_found() {
        let repo = make_temp_repo("empty");
        let plan = evaluate_promotion("detox", &repo, "Only discussed src/nonexistent.dart", 5);
        assert!(!plan.eligible);
        assert_eq!(plan.reason, "no_verified_target_paths");
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn respects_max_paths_cap() {
        let repo = make_temp_repo("cap");
        let text = "Check src/app.swift, src/helper.rs, docs/guide.md";
        let plan = evaluate_promotion("for_ai", &repo, text, 2);
        assert!(plan.eligible);
        assert_eq!(plan.allowed_paths.len(), 2);
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn strips_trailing_colon_grep_line_format() {
        let repo = make_temp_repo("grep_colon");
        let text = format!("1. `{}/src/helper.rs:21: only_chat`", repo.display());
        let plan = evaluate_promotion("only_chat", &repo, &text, 5);
        assert!(plan.eligible);
        assert_eq!(plan.allowed_paths, vec!["src/helper.rs"]);
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn resolves_unique_bare_filename_and_skips_ambiguous() {
        let repo = make_temp_repo("bare_name");
        fs::create_dir_all(repo.join("Features/Nested")).unwrap();
        fs::write(repo.join("Features/Nested/FeedbackService.swift"), "// unique\n").unwrap();
        fs::write(repo.join("src/common.swift"), "// dup 1\n").unwrap();
        fs::write(repo.join("Features/common.swift"), "// dup 2\n").unwrap();

        let plan = evaluate_promotion(
            "risesync",
            &repo,
            "### In `FeedbackService.swift`: look at `common.swift`.",
            5,
        );
        assert!(plan.eligible);
        assert_eq!(plan.allowed_paths, vec!["Features/Nested/FeedbackService.swift"]);
        let _ = fs::remove_dir_all(&repo);
    }
}
