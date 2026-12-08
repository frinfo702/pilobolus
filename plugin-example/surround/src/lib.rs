//! Surround: `:surround.add <pair>` wraps every selection in a pair, `:surround.delete` takes
//! the pair off selections that start and end with one.
//!
//! A pair is `(`, `[`, `{`, `<`, a quote, or any two characters as `<open><close>`. Selections
//! are as Helix has them: `wd` on `word`, `:surround.add (` gives `(word)`, still selected.

use pilobolus_plugin::*;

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
    let buffer = Buffer(ctx.buffer);
    let version = buffer.info().await?.version;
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
    let version = match buffer_edit::apply(ctx.buffer, version, edits).await {
        Ok(v) => v,
        Err(EditError::Stale(_)) => return Err("the buffer changed; run it again".into()),
        Err(EditError::Invalid(e) | EditError::Unavailable(e)) => return Err(e),
    };

    // Keep each selection on its text and the new pair. Inserts move later positions on
    // their line.
    let inserts: Vec<(Position, u32)> = ranges
        .iter()
        .flat_map(|r| [(r.start, open.len() as u32), (r.end, close.len() as u32)])
        .collect();
    let shifted = |p: Position, inclusive: bool| {
        let by: u32 = inserts
            .iter()
            .filter(|(at, _)| at.line == p.line && (at.col < p.col || inclusive && at.col == p.col))
            .map(|(_, len)| len)
            .sum();
        pos(p.line, p.col + by)
    };
    let selections = ctx
        .selections
        .iter()
        .zip(&ranges)
        .map(|(sel, r)| {
            let (start, end) = (shifted(r.start, false), shifted(r.end, true));
            let forward = (sel.anchor.line, sel.anchor.col) <= (sel.head.line, sel.head.col);
            if forward {
                Selection { anchor: start, head: end }
            } else {
                Selection { anchor: end, head: start }
            }
        })
        .collect();
    // The text changed already; a view that moved on is not worth failing over.
    let _ = buffer_edit::select(ctx.view, version, selections, ctx.primary).await;
    Ok(format!("surrounded {} selection(s)", ranges.len()))
}

async fn delete(ctx: &CommandContext) -> Result<String, String> {
    let buffer = Buffer(ctx.buffer);
    let ranges: Vec<Range> = ctx.selections.iter().map(Selection::range).collect();
    let removed = buffer
        .update(|snapshot| {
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
        })
        .await?;
    Ok(match removed / 2 {
        0 => "no selection is surrounded by a pair".into(),
        n => format!("removed {n} pair(s)"),
    })
}

export_plugin!(Surround);
