//! Minimal incremental line-splice diffing over visible lines.

use editor_protocol::{LinePatchOp, VisibleLine};
use similar::{Algorithm, DiffOp, capture_diff_slices};

/// Computes minimal [`LinePatchOp::Splice`] operations transforming `old` into `new`.
pub fn compute_line_ops(old: &[VisibleLine], new: &[VisibleLine]) -> Vec<LinePatchOp> {
    if old == new {
        return Vec::new();
    }

    let diff_ops = capture_diff_slices(Algorithm::Myers, old, new);
    let mut out = Vec::new();
    // Current position inside the post-splice slice: `lines[..pos]` already equals `new[..pos]`
    // and `lines[pos..]` holds the remaining suffix of `old`. Tracking `pos` directly avoids
    // relying on `similar::DiffOp`'s inactive-side indices (`Delete::new_index`, `Insert::old_index`).
    let mut pos = 0usize;

    for op in diff_ops {
        match op {
            DiffOp::Equal { len, .. } => {
                pos += len;
            }
            DiffOp::Delete { old_len, .. } => {
                out.push(LinePatchOp::Splice {
                    index: pos as u32,
                    delete_count: old_len as u32,
                    insert: Vec::new(),
                });
            }
            DiffOp::Insert {
                new_index, new_len, ..
            } => {
                out.push(LinePatchOp::Splice {
                    index: pos as u32,
                    delete_count: 0,
                    insert: new[new_index..new_index + new_len].to_vec(),
                });
                pos += new_len;
            }
            DiffOp::Replace {
                old_len,
                new_index,
                new_len,
                ..
            } => {
                out.push(LinePatchOp::Splice {
                    index: pos as u32,
                    delete_count: old_len as u32,
                    insert: new[new_index..new_index + new_len].to_vec(),
                });
                pos += new_len;
            }
        }
    }

    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn apply_ops(lines: &mut Vec<VisibleLine>, ops: &[LinePatchOp]) {
        for op in ops {
            match op {
                LinePatchOp::Splice {
                    index,
                    delete_count,
                    insert,
                } => {
                    let start = *index as usize;
                    let end = start + *delete_count as usize;
                    lines.splice(start..end, insert.iter().cloned());
                }
            }
        }
    }

    #[test]
    fn identical_slices_produce_zero_ops() {
        let a = vec![VisibleLine::plain("one"), VisibleLine::plain("two")];
        assert!(compute_line_ops(&a, &a).is_empty());
    }

    #[test]
    fn splice_ops_transform_old_to_new_exactly() {
        let old = vec![
            VisibleLine::plain("a"),
            VisibleLine::plain("b"),
            VisibleLine::plain("c"),
            VisibleLine::plain("d"),
        ];
        let new = vec![
            VisibleLine::plain("a"),
            VisibleLine::plain("B1"),
            VisibleLine::plain("B2"),
            VisibleLine::plain("d"),
            VisibleLine::plain("e"),
        ];
        let ops = compute_line_ops(&old, &new);
        let mut patched = old;
        apply_ops(&mut patched, &ops);
        assert_eq!(patched, new);
    }

    #[test]
    fn splice_ops_handle_duplicate_prefix_insert() {
        let old = vec![
            VisibleLine {
                text: "b".into(),
                spans: vec![editor_protocol::SemanticSpan {
                    start_byte: 0,
                    end_byte: 1,
                    kind: editor_protocol::SpanKind::ExternalEdit,
                }],
            },
            VisibleLine::plain("pa"),
            VisibleLine::plain("stbeta"),
        ];
        let new = vec![
            VisibleLine::plain("pa"),
            VisibleLine {
                text: "stb".into(),
                spans: vec![editor_protocol::SemanticSpan {
                    start_byte: 2,
                    end_byte: 3,
                    kind: editor_protocol::SpanKind::ExternalEdit,
                }],
            },
            VisibleLine::plain("pa"),
            VisibleLine::plain("stbeta"),
        ];
        let ops = compute_line_ops(&old, &new);
        let mut patched = old;
        apply_ops(&mut patched, &ops);
        assert_eq!(patched, new);
    }
}
