//! Sort: `:sort.asc`, `:sort.desc` and `:sort.unique` sort the selected lines (the whole
//! buffer when nothing is selected), byte order as `:sort` has it.

use pilobolus_plugin::*;

const CHANGED: &str = "the buffer changed since the command ran; run it again";

struct Sort;

impl Guest for Sort {
    fn register() -> Registration {
        Registration {
            commands: ["asc", "desc", "unique"].map(Into::into).to_vec(),
            events: vec![],
        }
    }

    async fn run(command: String, ctx: CommandContext) -> Result<Option<String>, String> {
        let unique = command == "unique";
        let descending = command == "desc";
        if !matches!(command.as_str(), "asc" | "desc" | "unique") {
            return Err(format!("unknown command {command}"));
        }
        sort(&ctx, descending, unique).await.map(Some)
    }

    async fn on_event(_event: BufferEvent) -> Result<(), String> {
        Ok(())
    }
}

async fn sort(ctx: &CommandContext, descending: bool, unique: bool) -> Result<String, String> {
    let snapshot = Buffer(ctx.buffer).read_all().await?;
    if snapshot.info.version != ctx.version {
        return Err(CHANGED.into());
    }
    let (first, last) = span(ctx, &snapshot);
    if first > last || snapshot.lines.is_empty() {
        return Ok("nothing to sort".into());
    }
    let mut block: Vec<&str> = snapshot.lines[first..=last]
        .iter()
        .map(String::as_str)
        .collect();
    block.sort_unstable();
    if unique {
        block.dedup();
    }
    if descending {
        block.reverse();
    }
    let text = block.join("\n");
    let start = pos(first as u32, 0);
    let end = pos(last as u32, snapshot.lines[last].len() as u32);
    if text == snapshot.lines[first..=last].join("\n") {
        return Ok("already sorted".into());
    }
    buffer_edit::apply(ctx.buffer, ctx.version, vec![TextEdit::replace(Range { start, end }, text)])
        .await
        .map_err(|e| match e {
            EditError::Stale(_) => CHANGED.to_owned(),
            EditError::Invalid(e) | EditError::Unavailable(e) => e,
        })?;
    Ok(format!("sorted {} line(s)", block.len()))
}

/// The lines the command covers: the selections' lines, or all of them.
fn span(ctx: &CommandContext, snapshot: &Snapshot) -> (usize, usize) {
    let mut first = u32::MAX;
    let mut last = 0;
    for sel in &ctx.selections {
        let r = sel.range();
        if (r.start.line, r.start.col) == (r.end.line, r.end.col) {
            continue;
        }
        first = first.min(r.start.line);
        last = last.max(r.end.line);
    }
    if first == u32::MAX {
        return (0, snapshot.lines.len().saturating_sub(1));
    }
    let last = (last as usize).min(snapshot.lines.len().saturating_sub(1));
    ((first as usize).min(last), last)
}

export_plugin!(Sort);
