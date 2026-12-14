use crate::merge::merge_three_way;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteRecord {
    pub id: String,
    pub title: String,
    pub body: String,
    pub updated_at_ms: i64,
}

/// Twin duplicate note deduplication engine:
/// Merges notes with identical normalized title and near-identical or overlapping body
/// into a single canonical note, preserving the fuller / newer text without data loss.
pub fn deduplicate_notes(notes: Vec<NoteRecord>) -> Vec<NoteRecord> {
    let mut canonical: Vec<NoteRecord> = Vec::new();

    for incoming in notes {
        let norm_title = normalize_key(&incoming.title);
        let norm_body = normalize_key(&incoming.body);

        if let Some(existing) = canonical.iter_mut().find(|c| {
            let ct = normalize_key(&c.title);
            let cb = normalize_key(&c.body);
            !norm_title.is_empty()
                && ct == norm_title
                && (cb == norm_body
                    || cb.is_empty()
                    || norm_body.is_empty()
                    || cb.contains(&norm_body)
                    || norm_body.contains(&cb))
        }) {
            let merged_body = merge_three_way("", &existing.body, &incoming.body);
            if incoming.updated_at_ms >= existing.updated_at_ms && !incoming.id.is_empty() {
                existing.updated_at_ms = incoming.updated_at_ms;
            }
            existing.body = merged_body;
        } else {
            canonical.push(incoming);
        }
    }

    canonical
}

fn normalize_key(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn merges_twin_notes_preserving_longer_content() {
        let n1 = NoteRecord {
            id: "a1".into(),
            title: "For AI ".into(),
            body: "첫 번째 줄".into(),
            updated_at_ms: 100,
        };
        let n2 = NoteRecord {
            id: "a2".into(),
            title: "for ai".into(),
            body: "첫 번째 줄\n두 번째 줄".into(),
            updated_at_ms: 200,
        };
        let deduped = deduplicate_notes(vec![n1, n2]);
        assert_eq!(deduped.len(), 1);
        assert!(deduped[0].body.contains("두 번째 줄"));
        assert_eq!(deduped[0].updated_at_ms, 200);
    }
}
