//! Case: `:case.upper`, `:case.lower`, `:case.snake`, `:case.kebab` and `:case.camel`
//! transform each selection, or the word under the cursor when the selection is empty, and
//! keep the selections on the new text.

use pilobolus_plugin::*;

const CHANGED: &str = "the buffer changed since the command ran; run it again";

struct Case;

impl Guest for Case {
    fn register() -> Registration {
        Registration {
            commands: ["upper", "lower", "snake", "kebab", "camel"]
                .map(Into::into)
                .to_vec(),
            events: vec![],
        }
    }

    async fn run(command: String, ctx: CommandContext) -> Result<Option<String>, String> {
        let transform: fn(&str) -> String = match command.as_str() {
            "upper" => |s| s.to_uppercase(),
            "lower" => |s| s.to_lowercase(),
            "snake" => |s| words(s).join("_"),
            "kebab" => |s| words(s).join("-"),
            "camel" => camel,
            other => return Err(format!("unknown command {other}")),
        };
        case(&ctx, transform).await.map(Some)
    }

    async fn on_event(_event: BufferEvent) -> Result<(), String> {
        Ok(())
    }
}

async fn case(ctx: &CommandContext, transform: fn(&str) -> String) -> Result<String, String> {
    let snapshot = Buffer(ctx.buffer).read_all().await?;
    if snapshot.info.version != ctx.version {
        return Err(CHANGED.into());
    }
    let mut edits = Vec::new();
    let mut selections = Vec::new();
    for sel in &ctx.selections {
        let r = sel.range();
        let Some((start, end, text)) = target(&snapshot, r, ctx.cursor) else {
            continue;
        };
        let new = transform(&text);
        if new == text {
            continue;
        }
        let head = advance(start, &new);
        edits.push(TextEdit::replace(Range { start, end }, new));
        selections.push((sel, start, head));
    }
    if edits.is_empty() {
        return Ok("nothing to change".into());
    }
    let version = buffer_edit::apply(ctx.buffer, ctx.version, edits)
        .await
        .map_err(|e| match e {
            EditError::Stale(_) => CHANGED.to_owned(),
            EditError::Invalid(e) | EditError::Unavailable(e) => e,
        })?;
    let n = selections.len();
    // The text changed already; a view that moved on is not worth failing over.
    let reselect = selections
        .iter()
        .map(|(sel, start, head)| {
            if (sel.anchor.line, sel.anchor.col) == (sel.head.line, sel.head.col) {
                Selection {
                    anchor: *start,
                    head: *head,
                }
            } else if (sel.anchor.line, sel.anchor.col) <= (sel.head.line, sel.head.col) {
                Selection {
                    anchor: *start,
                    head: *head,
                }
            } else {
                Selection {
                    anchor: *head,
                    head: *start,
                }
            }
        })
        .collect();
    let _ = buffer_edit::select(ctx.view, ctx.buffer, version, reselect, ctx.primary).await;
    Ok(format!("cased {n} selection(s)"))
}

/// The text a selection names: itself, or the word under `cursor` when it is empty.
fn target(snapshot: &Snapshot, r: Range, cursor: Position) -> Option<(Position, Position, String)> {
    if (r.start.line, r.start.col) != (r.end.line, r.end.col) {
        return Some((r.start, r.end, text_in(snapshot, r)?));
    }
    let line = snapshot.lines.get(cursor.line as usize)?;
    let col = (cursor.col as usize).min(line.len());
    let is_word = |c: char| c.is_alphanumeric() || c == '_';
    let start = line[..col]
        .char_indices()
        .rev()
        .take_while(|(_, c)| is_word(*c))
        .last()
        .map_or(col, |(i, _)| i);
    let end = line[col..]
        .char_indices()
        .find(|(_, c)| !is_word(*c))
        .map_or(line.len(), |(i, _)| col + i);
    if start >= end {
        return None;
    }
    let start = pos(cursor.line, start as u32);
    let end = pos(cursor.line, end as u32);
    Some((start, end, line[start.col as usize..end.col as usize].to_owned()))
}

/// The text of `r`, lines joined with `\n`.
fn text_in(snapshot: &Snapshot, r: Range) -> Option<String> {
    let mut out = String::new();
    for line_no in r.start.line..=r.end.line {
        let line = snapshot.lines.get(line_no as usize)?;
        let start = if line_no == r.start.line {
            r.start.col as usize
        } else {
            0
        };
        let end = if line_no == r.end.line {
            r.end.col as usize
        } else {
            line.len()
        };
        out.push_str(line.get(start..end)?);
        if line_no != r.end.line {
            out.push('\n');
        }
    }
    Some(out)
}

/// `start` moved past `text`.
fn advance(start: Position, text: &str) -> Position {
    let mut line = start.line;
    let mut col = start.col;
    for c in text.chars() {
        if c == '\n' {
            line += 1;
            col = 0;
        } else {
            col += c.len_utf8() as u32;
        }
    }
    pos(line, col)
}

/// The words of `text`: split at separators and where an uppercase letter follows a
/// lowercase or digit one, lowercased.
fn words(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut prev_lower = false;
    for c in text.chars() {
        if !c.is_alphanumeric() {
            if !cur.is_empty() {
                out.push(std::mem::take(&mut cur).to_lowercase());
            }
            prev_lower = false;
            continue;
        }
        if c.is_uppercase() && prev_lower && !cur.is_empty() {
            out.push(std::mem::take(&mut cur).to_lowercase());
        }
        cur.push(c);
        prev_lower = c.is_lowercase() || c.is_numeric();
    }
    if !cur.is_empty() {
        out.push(cur.to_lowercase());
    }
    out
}

/// lowerCamelCase of the words.
fn camel(text: &str) -> String {
    let mut out = String::new();
    for (i, word) in words(text).into_iter().enumerate() {
        if i == 0 {
            out.push_str(&word);
        } else {
            let mut chars = word.chars();
            if let Some(first) = chars.next() {
                out.extend(first.to_uppercase());
                out.push_str(chars.as_str());
            }
        }
    }
    out
}

export_plugin!(Case);
