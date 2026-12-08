//! Trigram extraction and the trigram query a literal or regex search must satisfy.
//!
//! Trigrams are three consecutive bytes with ASCII letters folded to lowercase, so one index
//! serves case-sensitive and case-insensitive searches; candidates are always verified against
//! the text. Trigrams spanning a line break are not indexed: matches are verified per line.

use regex_syntax::hir::{Class, Hir, HirKind};

/// A trigram packed as `b0 << 16 | b1 << 8 | b2`.
pub type Trigram = u32;

#[inline]
fn fold(b: u8) -> u8 {
    b.to_ascii_lowercase()
}

/// Reusable scratch space for [`TrigramScratch::extract`]: a 2 MiB bit set over every
/// possible trigram, cleared after each file by walking only the bits that were set.
pub struct TrigramScratch {
    bits: Vec<u64>,
    keys: Vec<Trigram>,
}

impl Default for TrigramScratch {
    fn default() -> Self {
        Self {
            bits: vec![0; (1 << 24) / 64],
            keys: Vec::new(),
        }
    }
}

impl TrigramScratch {
    /// The sorted, distinct trigrams of `text`.
    pub fn extract(&mut self, text: &[u8]) -> &[Trigram] {
        self.keys.clear();
        if text.len() >= 3 {
            let mut key: u32 = (u32::from(fold(text[0])) << 8) | u32::from(fold(text[1]));
            // Index just past the latest newline seen: a window starting before it spans one.
            let mut clean_from = text[..2]
                .iter()
                .rposition(|&b| b == b'\n')
                .map_or(0, |i| i + 1);
            for (i, &b) in text.iter().enumerate().skip(2) {
                key = ((key << 8) | u32::from(fold(b))) & 0x00FF_FFFF;
                if b == b'\n' {
                    clean_from = i + 1;
                }
                if i - 2 < clean_from {
                    continue;
                }
                let word = (key >> 6) as usize;
                let bit = 1u64 << (key & 63);
                if self.bits[word] & bit == 0 {
                    self.bits[word] |= bit;
                    self.keys.push(key);
                }
            }
            for &k in &self.keys {
                self.bits[(k >> 6) as usize] = 0;
            }
            self.keys.sort_unstable();
        }
        &self.keys
    }
}

/// The trigrams of `s` as a literal search would require them (no newlines in `s`).
pub fn literal_trigrams(s: &[u8]) -> Vec<Trigram> {
    let mut out: Vec<Trigram> = s
        .windows(3)
        .filter(|w| !w.contains(&b'\n'))
        .map(|w| {
            (u32::from(fold(w[0])) << 16) | (u32::from(fold(w[1])) << 8) | u32::from(fold(w[2]))
        })
        .collect();
    out.sort_unstable();
    out.dedup();
    out
}

/// What a file must contain to possibly match a search.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum TrigramQuery {
    /// Any file may match.
    All,
    /// The file must contain this trigram.
    Tri(Trigram),
    And(Vec<TrigramQuery>),
    Or(Vec<TrigramQuery>),
}

impl TrigramQuery {
    /// Files containing `s` (case-insensitively, as trigrams are folded).
    pub fn literal(s: &str) -> Self {
        // Lines are matched one at a time, so only the parts between newlines count.
        let parts: Vec<Self> = s
            .split('\n')
            .map(|part| {
                Self::and(
                    literal_trigrams(part.as_bytes())
                        .into_iter()
                        .map(Self::Tri)
                        .collect(),
                )
            })
            .collect();
        Self::and(parts)
    }

    /// Files a match of `hir` could be in. Sound (never excludes a matching file) and as
    /// selective as the literal strings `hir` requires allow.
    pub fn regex(hir: &Hir) -> Self {
        analyze(hir).into_query()
    }

    fn and(mut parts: Vec<Self>) -> Self {
        let mut flat = Vec::with_capacity(parts.len());
        for p in parts.drain(..) {
            match p {
                Self::All => {}
                Self::And(inner) => flat.extend(inner),
                other => flat.push(other),
            }
        }
        flat.sort_by_key(|q| match q {
            Self::Tri(t) => (0, *t),
            _ => (1, 0),
        });
        flat.dedup();
        match flat.len() {
            0 => Self::All,
            1 => flat.pop().unwrap_or(Self::All),
            _ => Self::And(flat),
        }
    }

    fn or(parts: Vec<Self>) -> Self {
        let mut flat = Vec::with_capacity(parts.len());
        for p in parts {
            match p {
                Self::All => return Self::All,
                Self::Or(inner) => flat.extend(inner),
                other => flat.push(other),
            }
        }
        flat.dedup();
        match flat.len() {
            0 => Self::All,
            1 => flat.pop().unwrap_or(Self::All),
            _ => Self::Or(flat),
        }
    }
}

/// Bound on the number of strings an exact set may hold before it is turned into a query.
const MAX_EXACT: usize = 64;
/// Classes with more characters than this are treated as "any character".
const MAX_CLASS_CHARS: usize = 16;

struct Info {
    /// Every string the expression can match (ASCII-folded), when there are few of them.
    exact: Option<Vec<Vec<u8>>>,
    /// What any match requires, beyond what `exact` already says.
    query: TrigramQuery,
}

impl Info {
    fn exact(set: Vec<Vec<u8>>) -> Self {
        let mut set = set;
        set.sort();
        set.dedup();
        Self {
            exact: Some(set),
            query: TrigramQuery::All,
        }
    }

    fn any() -> Self {
        Self {
            exact: None,
            query: TrigramQuery::All,
        }
    }

    fn into_query(self) -> TrigramQuery {
        match self.exact {
            Some(set) => {
                let alts = set
                    .iter()
                    .map(|s| {
                        TrigramQuery::and(
                            literal_trigrams(s)
                                .into_iter()
                                .map(TrigramQuery::Tri)
                                .collect(),
                        )
                    })
                    .collect();
                TrigramQuery::and(vec![self.query, TrigramQuery::or(alts)])
            }
            None => self.query,
        }
    }
}

fn analyze(hir: &Hir) -> Info {
    match hir.kind() {
        HirKind::Empty | HirKind::Look(_) => Info::exact(vec![Vec::new()]),
        HirKind::Literal(lit) => Info::exact(vec![lit.0.iter().map(|&b| fold(b)).collect()]),
        HirKind::Class(class) => match class_strings(class) {
            Some(set) => Info::exact(set),
            None => Info::any(),
        },
        HirKind::Repetition(rep) => {
            if rep.min == 0 {
                return Info::any();
            }
            let sub = analyze(&rep.sub);
            if rep.max == Some(1) {
                sub
            } else {
                Info {
                    exact: None,
                    query: sub.into_query(),
                }
            }
        }
        HirKind::Capture(cap) => analyze(&cap.sub),
        HirKind::Concat(subs) => {
            // `run` is the exact set of the current stretch of exact sub-expressions; `done`
            // collects what earlier stretches and non-exact parts require.
            let mut done: Vec<TrigramQuery> = Vec::new();
            let mut run: Option<Vec<Vec<u8>>> = Some(vec![Vec::new()]);
            let mut whole_is_exact = true;
            for sub in subs {
                let info = analyze(sub);
                if info.query != TrigramQuery::All {
                    whole_is_exact = false;
                }
                done.push(info.query);
                match (run.take(), info.exact) {
                    (Some(acc), Some(next)) if acc.len() * next.len() <= MAX_EXACT => {
                        let mut product = Vec::with_capacity(acc.len() * next.len());
                        for a in &acc {
                            for b in &next {
                                let mut s = a.clone();
                                s.extend_from_slice(b);
                                product.push(s);
                            }
                        }
                        product.sort();
                        product.dedup();
                        run = Some(product);
                    }
                    (Some(acc), next) => {
                        whole_is_exact = false;
                        done.push(Info::exact(acc).into_query());
                        run = next;
                    }
                    (None, next) => run = next,
                }
            }
            match run {
                // Every part was exact and the product stayed small: keep it exact so an
                // enclosing concatenation can extend it.
                Some(set) if whole_is_exact => Info::exact(set),
                Some(set) => {
                    done.push(Info::exact(set).into_query());
                    Info {
                        exact: None,
                        query: TrigramQuery::and(done),
                    }
                }
                None => Info {
                    exact: None,
                    query: TrigramQuery::and(done),
                },
            }
        }
        HirKind::Alternation(subs) => {
            let infos: Vec<Info> = subs.iter().map(analyze).collect();
            let all_exact = infos
                .iter()
                .all(|i| i.exact.is_some() && i.query == TrigramQuery::All);
            let total: usize = infos
                .iter()
                .map(|i| i.exact.as_ref().map_or(0, Vec::len))
                .sum();
            if all_exact && total <= MAX_EXACT {
                Info::exact(
                    infos
                        .into_iter()
                        .flat_map(|i| i.exact.unwrap_or_default())
                        .collect(),
                )
            } else {
                Info {
                    exact: None,
                    query: TrigramQuery::or(infos.into_iter().map(Info::into_query).collect()),
                }
            }
        }
    }
}

/// The ASCII-folded strings a small class matches, or `None` for a large class.
fn class_strings(class: &Class) -> Option<Vec<Vec<u8>>> {
    let mut out = Vec::new();
    match class {
        Class::Unicode(u) => {
            let total: usize = u
                .iter()
                .map(|r| (u32::from(r.end()) - u32::from(r.start()) + 1) as usize)
                .sum();
            if total > MAX_CLASS_CHARS * 2 {
                return None;
            }
            for r in u.iter() {
                for c in r.start()..=r.end() {
                    let mut buf = [0u8; 4];
                    out.push(c.encode_utf8(&mut buf).bytes().map(fold).collect());
                }
            }
        }
        Class::Bytes(b) => {
            let total: usize = b.iter().map(|r| usize::from(r.end() - r.start()) + 1).sum();
            if total > MAX_CLASS_CHARS * 2 {
                return None;
            }
            for r in b.iter() {
                for c in r.start()..=r.end() {
                    out.push(vec![fold(c)]);
                }
            }
        }
    }
    out.sort();
    out.dedup();
    (out.len() <= MAX_CLASS_CHARS).then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tri(s: &str) -> Trigram {
        let b = s.as_bytes();
        (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2])
    }

    fn regex_query(re: &str) -> TrigramQuery {
        TrigramQuery::regex(&regex_syntax::parse(re).unwrap())
    }

    #[test]
    fn extraction_folds_case_and_skips_newlines() {
        let mut s = TrigramScratch::default();
        assert_eq!(s.extract(b"AbC\nab"), &[tri("abc")]);
        assert_eq!(
            s.extract(b"xyz xyz"),
            &[tri(" xy"), tri("xyz"), tri("yz "), tri("z x")]
        );
        // The scratch set is cleared between files.
        assert_eq!(s.extract(b"xyz"), &[tri("xyz")]);
        assert!(s.extract(b"\n\n\n\n").is_empty());
        assert_eq!(s.extract(b"\nabc"), &[tri("abc")]);
        assert_eq!(s.extract(b"a\nbcd\ne"), &[tri("bcd")]);
    }

    #[test]
    fn literal_query_requires_every_trigram() {
        assert_eq!(TrigramQuery::literal("ab"), TrigramQuery::All);
        assert_eq!(
            TrigramQuery::literal("Abcd"),
            TrigramQuery::And(vec![
                TrigramQuery::Tri(tri("abc")),
                TrigramQuery::Tri(tri("bcd"))
            ])
        );
    }

    #[test]
    fn regex_queries_keep_required_literals() {
        assert_eq!(regex_query("foo.*"), TrigramQuery::Tri(tri("foo")));
        assert_eq!(regex_query("a*"), TrigramQuery::All);
        assert_eq!(
            regex_query("(?i)Load"),
            TrigramQuery::And(vec![
                TrigramQuery::Tri(tri("loa")),
                TrigramQuery::Tri(tri("oad"))
            ])
        );
        assert_eq!(
            regex_query("abc|xyz"),
            TrigramQuery::Or(vec![
                TrigramQuery::Tri(tri("abc")),
                TrigramQuery::Tri(tri("xyz"))
            ])
        );
        // Concatenation across a large class: both sides still required.
        assert_eq!(
            regex_query(r"load_\w+_config"),
            TrigramQuery::And(vec![
                TrigramQuery::Tri(tri("_co")),
                TrigramQuery::Tri(tri("ad_")),
                TrigramQuery::Tri(tri("con")),
                TrigramQuery::Tri(tri("fig")),
                TrigramQuery::Tri(tri("loa")),
                TrigramQuery::Tri(tri("nfi")),
                TrigramQuery::Tri(tri("oad")),
                TrigramQuery::Tri(tri("onf")),
            ])
        );
        assert_eq!(
            regex_query("x[0-9]y"),
            TrigramQuery::Or(
                (b'0'..=b'9')
                    .map(|d| TrigramQuery::Tri(
                        (u32::from(b'x') << 16) | (u32::from(d) << 8) | u32::from(b'y')
                    ))
                    .collect()
            )
        );
        assert_eq!(regex_query("(ab)+c"), TrigramQuery::All);
    }
}
