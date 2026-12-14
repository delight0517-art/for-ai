#![forbid(unsafe_code)]

//! Stage 1 top-priority bottleneck module for OnlyChat / For AI sync:
//! Safe, `unsafe`-free Rust implementation of `split_chunks` and `diff_chunks`
//! with exact Python UTF-32 char-offset & UTF-8 SHA-256 parity.

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chunk {
    pub index: usize,
    pub start: usize,
    pub end: usize,
    pub heading: String,
    pub sha256: String,
    pub char_count: usize,
    pub preview: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrevChunk {
    pub index: i64,
    pub sha256: String,
    pub char_count: usize,
    pub updated_at: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiffChunk {
    pub index: usize,
    pub start: usize,
    pub end: usize,
    pub heading: String,
    pub sha256: String,
    pub char_count: usize,
    pub preview: String,
    pub status: &'static str,
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiffResult {
    pub updated: Vec<DiffChunk>,
    pub changed: Vec<DiffChunk>,
    pub delta: usize,
}

const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

const SHA256_H0: [u32; 8] = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];

/// Pure-Rust, zero-`unsafe` SHA-256 hex digest.
pub fn sha256_hex(data: &[u8]) -> String {
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity(data.len() + 72);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    let mut h = SHA256_H0;
    for block in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for (i, word) in w.iter_mut().take(16).enumerate() {
            let j = i * 4;
            *word = u32::from_be_bytes([block[j], block[j + 1], block[j + 2], block[j + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(SHA256_K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(64);
    for word in h {
        for byte in word.to_be_bytes() {
            out.push(HEX[(byte >> 4) as usize] as char);
            out.push(HEX[(byte & 0x0f) as usize] as char);
        }
    }
    out
}

fn normalize_newlines(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\r' {
            if chars.peek() == Some(&'\n') {
                chars.next();
            }
            out.push('\n');
        } else {
            out.push(ch);
        }
    }
    out
}

fn take_chars(s: &str, max_chars: usize) -> String {
    s.chars().take(max_chars).collect()
}

fn extract_heading(part: &str) -> String {
    for line in part.split('\n') {
        let mut chars = line.chars().peekable();
        let mut ws = 0usize;
        while let Some(&ch) = chars.peek() {
            if ch.is_whitespace() && ws < 3 {
                ws += 1;
                chars.next();
            } else {
                break;
            }
        }
        let mut hashes = 0usize;
        while let Some(&ch) = chars.peek() {
            if ch == '#' && hashes < 4 {
                hashes += 1;
                chars.next();
            } else {
                break;
            }
        }
        if (1..=4).contains(&hashes) {
            let mut has_space = false;
            while let Some(&ch) = chars.peek() {
                if ch.is_whitespace() {
                    has_space = true;
                    chars.next();
                } else {
                    break;
                }
            }
            if has_space {
                let rest: String = chars.collect();
                let trimmed = rest.trim();
                if !trimmed.is_empty() {
                    return take_chars(trimmed, 80);
                }
            }
        }
    }

    let trimmed = part.trim();
    if trimmed.is_empty() {
        String::new()
    } else {
        let first_line = trimmed.split('\n').next().unwrap_or("").trim();
        take_chars(first_line, 80)
    }
}

fn extract_preview(part: &str) -> String {
    let mut collapsed = String::with_capacity(part.len().min(160));
    let mut in_ws = true;
    for ch in part.chars() {
        if ch.is_whitespace() {
            if !in_ws {
                collapsed.push(' ');
                in_ws = true;
            }
        } else {
            collapsed.push(ch);
            in_ws = false;
        }
        if collapsed.chars().count() >= 121 {
            break;
        }
    }
    let trimmed = collapsed.trim();
    take_chars(trimmed, 120)
}

fn rfind_char_pattern(slice: &str, char_offsets: &[usize], base_char: usize, pat: &str) -> Option<usize> {
    let byte_pos = slice.rfind(pat)?;
    // Binary search byte_pos in char_offsets[base_char..] to get exact char offset relative to slice.
    let sub = &char_offsets[base_char..];
    let base_byte = char_offsets[base_char];
    let target_byte = base_byte + byte_pos;
    sub.binary_search(&target_byte).ok()
}

/// Splits normalized text into chunks matching `for_ai_onlychat_sync.split_chunks`.
pub fn split_chunks(text: &str, chunk_size: usize) -> Vec<Chunk> {
    let raw = normalize_newlines(text);
    if raw.trim().is_empty() {
        return Vec::new();
    }

    let limit = chunk_size.clamp(200, 4000);
    let mut char_offsets: Vec<usize> = raw.char_indices().map(|(b, _)| b).collect();
    char_offsets.push(raw.len());
    let total_chars = char_offsets.len() - 1;

    let thresh_45 = (limit as f64 * 0.45) as usize;
    let thresh_55 = (limit as f64 * 0.55) as usize;

    let mut chunks = Vec::new();
    let mut cursor = 0usize;
    let mut idx = 0usize;

    while cursor < total_chars {
        let mut end = total_chars.min(cursor + limit);
        if end < total_chars {
            let sl = &raw[char_offsets[cursor]..char_offsets[end]];
            if let Some(h_idx) = rfind_char_pattern(sl, &char_offsets, cursor, "\n#") {
                if h_idx > thresh_45 {
                    end = cursor + h_idx;
                } else if let Some(p_idx) = rfind_char_pattern(sl, &char_offsets, cursor, "\n\n") {
                    if p_idx > thresh_45 {
                        end = cursor + p_idx + 2;
                    } else if let Some(l_idx) = rfind_char_pattern(sl, &char_offsets, cursor, "\n") {
                        if l_idx > thresh_55 {
                            end = cursor + l_idx + 1;
                        }
                    }
                } else if let Some(l_idx) = rfind_char_pattern(sl, &char_offsets, cursor, "\n") {
                    if l_idx > thresh_55 {
                        end = cursor + l_idx + 1;
                    }
                }
            } else if let Some(p_idx) = rfind_char_pattern(sl, &char_offsets, cursor, "\n\n") {
                if p_idx > thresh_45 {
                    end = cursor + p_idx + 2;
                } else if let Some(l_idx) = rfind_char_pattern(sl, &char_offsets, cursor, "\n") {
                    if l_idx > thresh_55 {
                        end = cursor + l_idx + 1;
                    }
                }
            } else if let Some(l_idx) = rfind_char_pattern(sl, &char_offsets, cursor, "\n") {
                if l_idx > thresh_55 {
                    end = cursor + l_idx + 1;
                }
            }
        }

        let part = &raw[char_offsets[cursor]..char_offsets[end]];
        chunks.push(Chunk {
            index: idx,
            start: cursor,
            end,
            heading: extract_heading(part),
            sha256: sha256_hex(part.as_bytes()),
            char_count: end - cursor,
            preview: extract_preview(part),
        });
        cursor = end;
        idx += 1;
    }

    chunks
}

/// Computes incremental chunk diff matching `for_ai_onlychat_sync.diff_chunks`.
pub fn diff_chunks(prev_chunks: &[PrevChunk], body: &str, now_ms: i64) -> DiffResult {
    use std::collections::HashMap;

    let mut prev_by_idx: HashMap<i64, &PrevChunk> = HashMap::with_capacity(prev_chunks.len());
    let mut prev_by_hash: HashMap<&str, &PrevChunk> = HashMap::with_capacity(prev_chunks.len());
    for c in prev_chunks {
        prev_by_idx.insert(c.index, c);
        if !c.sha256.is_empty() {
            prev_by_hash.insert(c.sha256.as_str(), c);
        }
    }

    let new_raw = split_chunks(body, 1000);
    let mut updated = Vec::with_capacity(new_raw.len());
    let mut changed = Vec::new();
    let mut delta = 0usize;

    for c in &new_raw {
        let same_pos = prev_by_idx.get(&(c.index as i64)).copied();
        let matched = match same_pos {
            Some(sp) if sp.sha256 == c.sha256 => Some(sp),
            _ => prev_by_hash.get(c.sha256.as_str()).copied(),
        };

        if let Some(m) = matched {
            updated.push(DiffChunk {
                index: c.index,
                start: c.start,
                end: c.end,
                heading: c.heading.clone(),
                sha256: c.sha256.clone(),
                char_count: c.char_count,
                preview: c.preview.clone(),
                status: "unchanged",
                updated_at: m.updated_at.unwrap_or(now_ms),
            });
        } else {
            let prev_len = same_pos.map(|s| s.char_count).unwrap_or(0);
            let d = c.char_count.abs_diff(prev_len);
            delta += if d > 0 { d } else { c.char_count };
            let entry = DiffChunk {
                index: c.index,
                start: c.start,
                end: c.end,
                heading: c.heading.clone(),
                sha256: c.sha256.clone(),
                char_count: c.char_count,
                preview: c.preview.clone(),
                status: if same_pos.is_some() { "modified" } else { "added" },
                updated_at: now_ms,
            };
            changed.push(entry.clone());
            updated.push(entry);
        }
    }

    if prev_chunks.len() > new_raw.len() {
        for old in &prev_chunks[new_raw.len()..] {
            delta += old.char_count;
        }
    }

    DiffResult {
        updated,
        changed,
        delta,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_sha256_known_vector() {
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
    }

    #[test]
    fn test_split_chunks_empty_and_heading() {
        assert!(split_chunks("   \n\t ", 1000).is_empty());
        let chunks = split_chunks("## 온리챗 제목\n본문 내용입니다.", 1000);
        assert_eq!(chunks.len(), 1);
        assert_eq!(chunks[0].heading, "온리챗 제목");
        assert_eq!(chunks[0].char_count, 19);
        assert_eq!(chunks[0].preview, "## 온리챗 제목 본문 내용입니다.");
    }

    #[test]
    fn test_diff_chunks_added_unchanged_modified() {
        let initial = split_chunks("# First\nhello world", 1000);
        let prev: Vec<PrevChunk> = initial
            .iter()
            .map(|c| PrevChunk {
                index: c.index as i64,
                sha256: c.sha256.clone(),
                char_count: c.char_count,
                updated_at: Some(100),
            })
            .collect();

        let same = diff_chunks(&prev, "# First\nhello world", 200);
        assert!(same.changed.is_empty());
        assert_eq!(same.delta, 0);
        assert_eq!(same.updated[0].updated_at, 100);
        assert_eq!(same.updated[0].status, "unchanged");

        let mod_res = diff_chunks(&prev, "# First\nhello rust!", 200);
        assert_eq!(mod_res.changed.len(), 1);
        assert_eq!(mod_res.changed[0].status, "modified");
        assert_eq!(mod_res.updated[0].updated_at, 200);
    }
}
