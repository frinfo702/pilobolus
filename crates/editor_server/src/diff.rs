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
    let mut delta: isize = 0;

    for op in diff_ops {
        match op {
            DiffOp::Equal { .. } => {}
            DiffOp::Delete {
                old_index, old_len, ..
            } => {
                let index = (old_index as isize + delta) as u32;
                out.push(LinePatchOp::Splice {
                    index,
                    delete_count: old_len as u32,
                    insert: Vec::new(),
                });
                delta -= old_len as isize;
            }
            DiffOp::Insert {
                old_index,
                new_index,
                new_len,
            } => {
                let index = (old_index as isize + delta) as u32;
                out.push(LinePatchOp::Splice {
                    index,
                    delete_count: 0,
                    insert: new[new_index..new_index + new_len].to_vec(),
                });
                delta += new_len as isize;
            }
            DiffOp::Replace {
                old_index,
                old_len,
                new_index,
                new_len,
            } => {
                let index = (old_index as isize + delta) as u32;
                out.push(LinePatchOp::Splice {
                    index,
                    delete_count: old_len as u32,
                    insert: new[new_index..new_index + new_len].to_vec(),
                });
                delta += new_len as isize - old_len as isize;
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
}
