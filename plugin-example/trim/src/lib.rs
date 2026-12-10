//! Trim: `:trim.trailing` removes spaces and tabs at the ends of lines, and saving a buffer
//! trims it too (the plugin subscribes to the `saved` event).

use pilobolus_plugin::*;

const CHANGED: &str = "the buffer changed since the command ran; run it again";

struct Trim;

impl Guest for Trim {
    fn register() -> Registration {
        Registration {
            commands: vec!["trailing".into()],
            events: vec![EventKind::Saved],
        }
    }

    async fn run(command: String, ctx: CommandContext) -> Result<Option<String>, String> {
        match command.as_str() {
            "trailing" => trim(&ctx).await.map(Some),
            other => Err(format!("unknown command {other}")),
        }
    }

    async fn on_event(event: BufferEvent) -> Result<(), String> {
        if let BufferEvent::Saved(buffer) = event {
            let snapshot = Buffer(buffer).read_all().await?;
            let edits = trailing(&snapshot);
            if !edits.is_empty() {
                let n = edits.len();
                buffer_edit::apply(buffer, snapshot.info.version, edits)
                    .await
                    .map_err(|e| match e {
                        EditError::Stale(_) => CHANGED.to_owned(),
                        EditError::Invalid(e) | EditError::Unavailable(e) => e,
                    })?;
                info(&format!("trimmed {n} line(s) on save"));
            }
        }
        Ok(())
    }
}

async fn trim(ctx: &CommandContext) -> Result<String, String> {
    let snapshot = Buffer(ctx.buffer).read_all().await?;
    if snapshot.info.version != ctx.version {
        return Err(CHANGED.into());
    }
    let edits = trailing(&snapshot);
    if edits.is_empty() {
        return Ok("no trailing whitespace".into());
    }
    let n = edits.len();
    buffer_edit::apply(ctx.buffer, ctx.version, edits)
        .await
        .map_err(|e| match e {
            EditError::Stale(_) => CHANGED.to_owned(),
            EditError::Invalid(e) | EditError::Unavailable(e) => e,
        })?;
    Ok(format!("trimmed {n} line(s)"))
}

/// One edit per line with trailing spaces or tabs.
fn trailing(snapshot: &Snapshot) -> Vec<TextEdit> {
    let mut edits = Vec::new();
    for (line_no, line) in snapshot.lines.iter().enumerate() {
        let kept = line.trim_end_matches([' ', '\t']).len();
        if kept == line.len() {
            continue;
        }
        edits.push(TextEdit::replace(
            Range {
                start: pos(line_no as u32, kept as u32),
                end: pos(line_no as u32, line.len() as u32),
            },
            "",
        ));
    }
    edits
}

export_plugin!(Trim);
