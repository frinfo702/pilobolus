//! The interned symbol names, searchable by exact, prefix and fuzzy match.
//!
//! Every name a definition or reference uses gets a numeric id (stored in SQLite's `names`
//! table). This table keeps them in memory, sorted case-insensitively, with a 64-bit mask of
//! the characters each one contains. A fuzzy search drops every name whose mask lacks a
//! character of the query before it looks at the name itself, which keeps a scan of millions
//! of names within a few milliseconds.
//!
//! Names are added to a small unsorted delta and merged into the sorted base in batches.

use rayon::prelude::*;
use rustc_hash::FxHashMap;
use std::cmp::Ordering;
use std::sync::Arc;

/// How a name query matches.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MatchMode {
    Exact,
    Prefix,
    Fuzzy,
}

#[derive(Clone, Copy)]
struct Entry {
    off: u32,
    id: u32,
    len: u16,
}

#[derive(Default)]
struct Base {
    arena: Vec<u8>,
    /// Sorted by (ASCII-lowercased name, name).
    entries: Vec<Entry>,
    masks: Vec<u64>,
}

impl Base {
    fn name(&self, e: Entry) -> &[u8] {
        &self.arena[e.off as usize..e.off as usize + usize::from(e.len)]
    }
}

/// Merge the delta into the sorted base once it holds this many names.
const DELTA_LIMIT: usize = 1 << 16;
/// Scan in parallel above this many names.
const PARALLEL_MIN: usize = 1 << 16;

/// In-memory name table. Cheap to clone (the sorted base is shared).
#[derive(Clone, Default)]
pub struct NameTable {
    base: Arc<Base>,
    delta: Vec<(Box<str>, u32)>,
    delta_index: FxHashMap<Box<str>, u32>,
    max_id: u32,
}

/// One name a search found, with its score (higher is better).
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct NameHit {
    pub id: u32,
    pub name: String,
    pub score: i64,
}

fn char_bit(b: u8) -> u64 {
    match b.to_ascii_lowercase() {
        c @ b'a'..=b'z' => 1 << (c - b'a'),
        c @ b'0'..=b'9' => 1 << (26 + c - b'0'),
        b'_' => 1 << 36,
        b'-' => 1 << 37,
        b'.' | b':' => 1 << 38,
        c if c >= 0x80 => 1 << 39,
        _ => 1 << 40,
    }
}

fn mask_of(s: &[u8]) -> u64 {
    s.iter().fold(0, |m, &b| m | char_bit(b))
}

fn cmp_lower(a: &[u8], b: &[u8]) -> Ordering {
    let n = a.len().min(b.len());
    for i in 0..n {
        let (x, y) = (a[i].to_ascii_lowercase(), b[i].to_ascii_lowercase());
        if x != y {
            return x.cmp(&y);
        }
    }
    a.len().cmp(&b.len())
}

fn cmp_entry(a: &[u8], b: &[u8]) -> Ordering {
    cmp_lower(a, b).then_with(|| a.cmp(b))
}

fn starts_with_lower(name: &[u8], prefix_lower: &[u8]) -> bool {
    name.len() >= prefix_lower.len()
        && name
            .iter()
            .zip(prefix_lower)
            .all(|(a, b)| a.to_ascii_lowercase() == *b)
}

/// Scores `name` as a fuzzy match for `query` (already lowercased): every query character must
/// appear in order. Rewards matches at word starts (after `_`, `.`, `:` or at a lower-to-upper
/// case change) and runs of consecutive matches; penalizes gaps and extra length.
pub fn fuzzy_score(name: &[u8], query_lower: &[u8]) -> Option<i64> {
    if query_lower.is_empty() {
        return Some(0);
    }
    let mut score: i64 = 0;
    let mut qi = 0;
    let mut prev_match: Option<usize> = None;
    for (i, &c) in name.iter().enumerate() {
        if qi == query_lower.len() {
            break;
        }
        if c.to_ascii_lowercase() != query_lower[qi] {
            continue;
        }
        let at_word_start = i == 0
            || matches!(name[i - 1], b'_' | b'.' | b':' | b'-' | b'/')
            || (name[i - 1].is_ascii_lowercase() && c.is_ascii_uppercase());
        score += 10;
        if at_word_start {
            score += 15;
        }
        match prev_match {
            Some(p) if p + 1 == i => score += 12,
            Some(p) => score -= (i - p - 1).min(8) as i64,
            None => score -= i.min(10) as i64,
        }
        prev_match = Some(i);
        qi += 1;
    }
    (qi == query_lower.len())
        .then(|| score - (name.len().saturating_sub(query_lower.len())) as i64 / 2)
}

impl NameTable {
    /// Builds a table from `(id, name)` pairs in any order.
    pub fn from_pairs(pairs: impl IntoIterator<Item = (u32, String)>) -> Self {
        let mut table = Self::default();
        let mut items: Vec<(u32, String)> = pairs.into_iter().collect();
        items.par_sort_unstable_by(|a, b| cmp_entry(a.1.as_bytes(), b.1.as_bytes()));
        let mut base = Base::default();
        base.entries.reserve(items.len());
        base.masks.reserve(items.len());
        for (id, name) in items {
            table.max_id = table.max_id.max(id);
            let bytes = name.as_bytes();
            base.entries.push(Entry {
                off: base.arena.len() as u32,
                id,
                len: bytes.len().min(usize::from(u16::MAX)) as u16,
            });
            base.masks.push(mask_of(bytes));
            base.arena.extend_from_slice(bytes);
        }
        table.base = Arc::new(base);
        table
    }

    pub fn len(&self) -> usize {
        self.base.entries.len() + self.delta.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// The largest id in the table.
    pub fn max_id(&self) -> u32 {
        self.max_id
    }

    /// Approximate heap bytes held.
    pub fn heap_bytes(&self) -> usize {
        self.base.arena.capacity()
            + self.base.entries.capacity() * std::mem::size_of::<Entry>()
            + self.base.masks.capacity() * 8
            + self
                .delta
                .iter()
                .map(|(n, _)| n.len() * 2 + 32)
                .sum::<usize>()
    }

    /// The id of exactly `name`, if interned.
    pub fn get(&self, name: &str) -> Option<u32> {
        if let Some(&id) = self.delta_index.get(name) {
            return Some(id);
        }
        let base = &self.base;
        let bytes = name.as_bytes();
        let i = base
            .entries
            .binary_search_by(|e| cmp_entry(base.name(*e), bytes))
            .ok()?;
        Some(base.entries[i].id)
    }

    /// Adds `name` under `id` (a new id).
    pub fn insert(&mut self, name: &str, id: u32) {
        self.max_id = self.max_id.max(id);
        self.delta.push((name.into(), id));
        self.delta_index.insert(name.into(), id);
        if self.delta.len() >= DELTA_LIMIT {
            self.compact();
        }
    }

    /// Merges the delta into the sorted base.
    pub fn compact(&mut self) {
        if self.delta.is_empty() {
            return;
        }
        let mut delta = std::mem::take(&mut self.delta);
        self.delta_index.clear();
        delta.sort_unstable_by(|a, b| cmp_entry(a.0.as_bytes(), b.0.as_bytes()));
        let old = &self.base;
        let mut base = Base {
            arena: Vec::with_capacity(
                old.arena.len() + delta.iter().map(|d| d.0.len()).sum::<usize>(),
            ),
            entries: Vec::with_capacity(old.entries.len() + delta.len()),
            masks: Vec::with_capacity(old.entries.len() + delta.len()),
        };
        let push = |base: &mut Base, name: &[u8], id: u32, mask: u64| {
            base.entries.push(Entry {
                off: base.arena.len() as u32,
                id,
                len: name.len().min(usize::from(u16::MAX)) as u16,
            });
            base.masks.push(mask);
            base.arena.extend_from_slice(name);
        };
        let (mut i, mut j) = (0, 0);
        while i < old.entries.len() || j < delta.len() {
            let take_old = match (old.entries.get(i), delta.get(j)) {
                (Some(e), Some(d)) => cmp_entry(old.name(*e), d.0.as_bytes()) != Ordering::Greater,
                (Some(_), None) => true,
                _ => false,
            };
            if take_old {
                let e = old.entries[i];
                push(&mut base, old.name(e), e.id, old.masks[i]);
                i += 1;
            } else {
                let d = &delta[j];
                push(&mut base, d.0.as_bytes(), d.1, mask_of(d.0.as_bytes()));
                j += 1;
            }
        }
        self.base = Arc::new(base);
    }

    /// Up to `limit` names matching `query`, best first.
    pub fn search(
        &self,
        query: &str,
        mode: MatchMode,
        case_sensitive: bool,
        limit: usize,
    ) -> Vec<NameHit> {
        if limit == 0 || query.is_empty() {
            return Vec::new();
        }
        let q = query.as_bytes();
        let q_lower: Vec<u8> = q.iter().map(u8::to_ascii_lowercase).collect();
        let base = &self.base;
        let mut hits: Vec<NameHit> = Vec::new();
        let exact_case_bonus = |name: &[u8]| -> i64 { if name.starts_with(q) { 5 } else { 0 } };
        match mode {
            MatchMode::Exact | MatchMode::Prefix => {
                let lo = base
                    .entries
                    .partition_point(|e| cmp_lower(base.name(*e), &q_lower) == Ordering::Less);
                // Prefix ranges can be huge ("a"); rank the first stretch by length.
                let cap = if mode == MatchMode::Exact {
                    usize::MAX
                } else {
                    limit.max(64) * 64
                };
                for e in base.entries[lo..].iter().take(cap) {
                    let name = base.name(*e);
                    let keep = match mode {
                        MatchMode::Exact => cmp_lower(name, &q_lower) == Ordering::Equal,
                        _ => starts_with_lower(name, &q_lower),
                    };
                    if !keep {
                        break;
                    }
                    if case_sensitive && !name.starts_with(q) {
                        continue;
                    }
                    hits.push(NameHit {
                        id: e.id,
                        name: String::from_utf8_lossy(name).into_owned(),
                        score: 1000 - (name.len() - q.len()) as i64 + exact_case_bonus(name),
                    });
                }
                for (name, id) in &self.delta {
                    let n = name.as_bytes();
                    let keep = match mode {
                        MatchMode::Exact => cmp_lower(n, &q_lower) == Ordering::Equal,
                        _ => starts_with_lower(n, &q_lower),
                    };
                    if keep && (!case_sensitive || n.starts_with(q)) {
                        hits.push(NameHit {
                            id: *id,
                            name: name.to_string(),
                            score: 1000 - (n.len() - q.len()) as i64 + exact_case_bonus(n),
                        });
                    }
                }
            }
            MatchMode::Fuzzy => {
                let q_mask = mask_of(&q_lower);
                let score_entry = |idx: usize| -> Option<(usize, i64)> {
                    if base.masks[idx] & q_mask != q_mask {
                        return None;
                    }
                    let name = base.name(base.entries[idx]);
                    if case_sensitive && !is_case_subsequence(name, q) {
                        return None;
                    }
                    fuzzy_score(name, &q_lower).map(|s| (idx, s + exact_case_bonus(name)))
                };
                let mut scored: Vec<(usize, i64)> = if base.entries.len() >= PARALLEL_MIN {
                    base.masks
                        .par_iter()
                        .enumerate()
                        .with_min_len(PARALLEL_MIN / 4)
                        .filter_map(|(i, _)| score_entry(i))
                        .collect()
                } else {
                    (0..base.entries.len()).filter_map(score_entry).collect()
                };
                keep_top(&mut scored, limit, |s| s.1);
                for (idx, score) in scored {
                    let e = base.entries[idx];
                    hits.push(NameHit {
                        id: e.id,
                        name: String::from_utf8_lossy(base.name(e)).into_owned(),
                        score,
                    });
                }
                for (name, id) in &self.delta {
                    let n = name.as_bytes();
                    if mask_of(n) & q_mask != q_mask
                        || (case_sensitive && !is_case_subsequence(n, q))
                    {
                        continue;
                    }
                    if let Some(s) = fuzzy_score(n, &q_lower) {
                        hits.push(NameHit {
                            id: *id,
                            name: name.to_string(),
                            score: s + exact_case_bonus(n),
                        });
                    }
                }
            }
        }
        hits.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.name.cmp(&b.name)));
        hits.truncate(limit);
        hits
    }
}

fn is_case_subsequence(name: &[u8], q: &[u8]) -> bool {
    let mut it = name.iter();
    q.iter().all(|c| it.any(|n| n == c))
}

/// Keeps the `limit` highest-scoring items (unordered).
fn keep_top<T>(items: &mut Vec<T>, limit: usize, key: impl Fn(&T) -> i64) {
    if items.len() > limit {
        items.select_nth_unstable_by(limit - 1, |a, b| key(b).cmp(&key(a)));
        items.truncate(limit);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn table() -> NameTable {
        let names = [
            "parse_config",
            "ParseConfig",
            "parse",
            "Parser",
            "compare_files",
            "load_config",
            "p",
        ];
        let mut t = NameTable::from_pairs(
            names
                .iter()
                .enumerate()
                .map(|(i, n)| (i as u32 + 1, n.to_string())),
        );
        t.insert("parse_args", 100);
        t
    }

    fn names(hits: &[NameHit]) -> Vec<&str> {
        hits.iter().map(|h| h.name.as_str()).collect()
    }

    #[test]
    fn exact_prefix_and_fuzzy() {
        let t = table();
        assert_eq!(t.get("Parser"), Some(4));
        assert_eq!(t.get("parse_args"), Some(100));
        assert_eq!(t.get("nope"), None);
        assert_eq!(
            names(&t.search("parse", MatchMode::Exact, false, 10)),
            vec!["parse"]
        );
        assert_eq!(
            names(&t.search("PARSE", MatchMode::Exact, true, 10)),
            Vec::<&str>::new()
        );
        let prefix = t.search("parse_", MatchMode::Prefix, false, 10);
        assert_eq!(names(&prefix), vec!["parse_args", "parse_config"]);
        let fuzzy = t.search("pcfg", MatchMode::Fuzzy, false, 10);
        assert_eq!(names(&fuzzy)[..2], ["ParseConfig", "parse_config"]);
        assert!(!names(&fuzzy).contains(&"compare_files"));
        let cased = t.search("PC", MatchMode::Fuzzy, true, 10);
        assert_eq!(names(&cased), vec!["ParseConfig"]);
    }

    #[test]
    fn compaction_keeps_every_name_findable() {
        let mut t = NameTable::default();
        for i in 0..1000u32 {
            t.insert(&format!("name_{i:04}"), i + 1);
            if i % 300 == 0 {
                t.compact();
            }
        }
        t.compact();
        for i in 0..1000u32 {
            assert_eq!(t.get(&format!("name_{i:04}")), Some(i + 1));
        }
        assert_eq!(
            t.search("name_09", MatchMode::Prefix, false, 1000).len(),
            100
        );
        assert_eq!(t.max_id(), 1000);
    }

    #[test]
    fn word_starts_beat_scattered_matches() {
        let a = fuzzy_score(b"get_user_name", b"gun").unwrap();
        let b = fuzzy_score(b"debugging_unknown", b"gun").unwrap();
        assert!(a > b, "{a} vs {b}");
    }
}
