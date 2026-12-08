//! A sample Pilobolus plugin: `:example.upper`, `:example.count` and `:example.spin`.

wit_bindgen::generate!({
    path: "../crates/editor_plugin/wit",
    world: "plugin",
});

use pilobolus::plugin::types::{BufferId, EditError, TextEdit};
use pilobolus::plugin::ui::{Level, message};
use pilobolus::plugin::{buffer_edit, buffer_read};

struct Example;

impl Guest for Example {
    fn commands() -> Vec<String> {
        vec!["upper".into(), "count".into(), "spin".into()]
    }

    async fn run(command: String, ctx: CommandContext) -> Result<Option<String>, String> {
        match command.as_str() {
            "upper" => upper(ctx.buffer).await.map(Some),
            "count" => count(ctx.buffer).await.map(Some),
            // Never returns: shows the host stopping a plugin that runs too long.
            "spin" => loop {
                std::hint::black_box(());
            },
            other => Err(format!("unknown command {other}")),
        }
    }
}

/// Uppercases the buffer, one edit per changed line. If the buffer changes between reading it
/// and writing back, reads it again, up to three times.
async fn upper(buffer: BufferId) -> Result<String, String> {
    for _ in 0..3 {
        let info = buffer_read::info(buffer).await?;
        let lines = buffer_read::lines(buffer, 0, info.line_count).await?;
        let edits: Vec<TextEdit> = lines
            .iter()
            .enumerate()
            .filter(|(_, line)| line.to_uppercase() != **line)
            .map(|(row, line)| TextEdit {
                start_line: row as u32,
                start_col: 0,
                end_line: row as u32,
                end_col: line.len() as u32,
                text: line.to_uppercase(),
            })
            .collect();
        let changed = edits.len();
        if changed == 0 {
            return Ok("already uppercase".into());
        }
        match buffer_edit::apply(buffer, info.version, edits).await {
            Ok(_) => return Ok(format!("uppercased {changed} line(s)")),
            Err(EditError::Stale(_)) => continue,
            Err(EditError::Invalid(e) | EditError::Unavailable(e)) => return Err(e),
        }
    }
    Err("the buffer kept changing; try again".into())
}

/// Counts the buffer's lines and words, and records the count in the message history too.
async fn count(buffer: BufferId) -> Result<String, String> {
    let info = buffer_read::info(buffer).await?;
    let lines = buffer_read::lines(buffer, 0, info.line_count).await?;
    let words: usize = lines.iter().map(|l| l.split_whitespace().count()).sum();
    let text = format!("{} line(s), {words} word(s)", info.line_count);
    message(Level::Info, &text);
    Ok(text)
}

export!(Example);
