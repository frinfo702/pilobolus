//! Surround: `:surround.add <pair>` wraps every selection in a pair, `:surround.delete` takes
//! the pair off selections that start and end with one.
//!
//! A pair is `(`, `[`, `{`, `<`, a quote, or any two characters as `<open><close>`. Selections
//! are as Helix has them: `wd` on `word`, `:surround.add (` gives `(word)`, still selected.

use pilobolus_plugin::*;

const CHANGED: &str = "the buffer changed since the command ran; run it again";

struct Surround;

impl Guest for Surround {
    fn register() -> Registration {
        Registration {
            commands: vec!["add".into(), "delete".into()],
            events: vec![],
        }
    }

    async fn run(command: String, ctx: CommandContext) -> Result<Option<String>, String> {
        match command.as_str() {
            "add" => add(&ctx).await.map(Some),
            "delete" => delete(&ctx).await.map(Some),
            other => Err(format!("unknown command {other}")),
        }
    }

    async fn on_event(_event: BufferEvent) -> Result<(), String> {
        Ok(())
    }
}

/// The pair `args` names.
fn pair(args: &str) -> Result<(String, String), String> {
    let mut chars = args.chars();
    let (open, close) = match (chars.next(), chars.next(), chars.next()) {
        (Some(open), None, None) => (open, closing(open).unwrap_or(open)),
        (Some(open), Some(close), None) => (open, close),
        _ => return Err("usage: :surround.add <char> or <open><close>".into()),
    };
    if open == '\n' || close == '\n' {
        return Err("a pair cannot be a line break".into());
    }
    Ok((open.to_string(), close.to_string()))
}

fn closing(open: char) -> Option<char> {
    Some(match open {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        '<' => '>',
        _ => return None,
    })
}

async fn add(ctx: &CommandContext) -> Result<String, String> {
    let (open, close) = pair(&ctx.args)?;
    let ranges: Vec<Range> = ctx.selections.iter().map(Selection::range).collect();
    let edits = ranges
        .iter()
        .flat_map(|r| {
            [
                TextEdit::insert(r.start, open.clone()),
                TextEdit::insert(r.end, close.clone()),
            ]
        })
        .collect();
    let version = apply(ctx, edits).await?;

    // Keep each selection on its text and the new pair. Inserts move later positions on
    // their line; inserts at the same column land in list order (open 0, close 0, open 1, ...),
    // so a selection starts before its own open and ends after its own close.
    let inserts: Vec<(Position, u32)> = ranges
        .iter()
        .flat_map(|r| [(r.start, open.len() as u32), (r.end, close.len() as u32)])
        .collect();
    let shifted = |p: Position, before: usize| {
        let by: u32 = inserts
            .iter()
            .enumerate()
            .filter(|(i, (at, _))| {
                at.line == p.line && (at.col < p.col || at.col == p.col && *i < before)
            })
            .map(|(_, (_, len))| len)
            .sum();
        pos(p.line, p.col + by)
    };
    let selections = ctx
        .selections
        .iter()
        .zip(&ranges)
        .enumerate()
        .map(|(i, (sel, r))| {
            let (start, end) = (shifted(r.start, 2 * i), shifted(r.end, 2 * i + 2));
            let forward = (sel.anchor.line, sel.anchor.col) <= (sel.head.line, sel.head.col);
            if forward {
                Selection {
                    anchor: start,
                    head: end,
                }
            } else {
                Selection {
                    anchor: end,
                    head: start,
                }
            }
        })
        .collect();
    // The text changed already; a view that moved on is not worth failing over.
    let _ = buffer_edit::select(ctx.view, ctx.buffer, version, selections, ctx.primary).await;
    Ok(format!("surrounded {} selection(s)", ranges.len()))
}

async fn delete(ctx: &CommandContext) -> Result<String, String> {
    let ranges: Vec<Range> = ctx.selections.iter().map(Selection::range).collect();
    // The selections are positions at `ctx.version`: read that version or give up.
    let snapshot = Buffer(ctx.buffer).read_all().await?;
    if snapshot.info.version != ctx.version {
        return Err(CHANGED.into());
    }
    let edits: Vec<TextEdit> = {
        let char_at = |p: Position| {
            snapshot
                .lines
                .get(p.line as usize)
                .and_then(|l| l.get(p.col as usize..)?.chars().next())
        };
        let char_before = |p: Position| {
            snapshot
                .lines
                .get(p.line as usize)
                .and_then(|l| l.get(..p.col as usize)?.chars().next_back())
        };
        ranges
            .iter()
            .filter_map(|r| {
                let open = char_at(r.start)?;
                let close = char_before(r.end)?;
                let matches = closing(open).unwrap_or(open) == close;
                let wide_enough = (r.start.line, r.start.col + open.len_utf8() as u32)
                    <= (r.end.line, r.end.col - close.len_utf8() as u32);
                (matches && wide_enough).then(|| {
                    [
                        TextEdit::replace(
                            Range {
                                start: r.start,
                                end: pos(r.start.line, r.start.col + open.len_utf8() as u32),
                            },
                            "",
                        ),
                        TextEdit::replace(
                            Range {
                                start: pos(r.end.line, r.end.col - close.len_utf8() as u32),
                                end: r.end,
                            },
                            "",
                        ),
                    ]
                })
            })
            .flatten()
            .collect()
    };
    let removed = edits.len() / 2;
    if removed > 0 {
        apply(ctx, edits).await?;
    }
    Ok(match removed {
        0 => "no selection is surrounded by a pair".into(),
        n => format!("removed {n} pair(s)"),
    })
}

/// Applies `edits` at the version the command ran on, and returns the new version.
async fn apply(ctx: &CommandContext, edits: Vec<TextEdit>) -> Result<u64, String> {
    buffer_edit::apply(ctx.buffer, ctx.version, edits)
        .await
        .map_err(|e| match e {
            EditError::Stale(_) => CHANGED.to_owned(),
            EditError::Invalid(e) | EditError::Unavailable(e) => e,
        })
}

export_plugin!(Surround);
