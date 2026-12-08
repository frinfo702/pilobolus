//! A sample Pilobolus plugin: `:example.upper`, `:example.count`, and `:example.nap`,
//! `:example.spin` and `:example.crash` to show the host's limits.

wit_bindgen::generate!({
    path: "wit",
    world: "example",
    generate_all,
});

use pilobolus::plugin::types::{BufferId, EditError, TextEdit};
use pilobolus::plugin::ui::{Level, message};
use pilobolus::plugin::{buffer_edit, buffer_read};

struct Example;

impl Guest for Example {
    fn commands() -> Vec<String> {
        ["upper", "count", "nap", "spin", "crash"]
            .map(String::from)
            .to_vec()
    }

    async fn run(command: String, ctx: CommandContext) -> Result<Option<String>, String> {
        match command.as_str() {
            "upper" => upper(ctx.buffer).await.map(Some),
            "count" => count(ctx.buffer).await.map(Some),
            "nap" => nap(&ctx.args).await.map(Some),
            // Never returns: shows the host stopping a plugin that runs too long.
            "spin" => loop {
                std::hint::black_box(());
            },
            // Traps: the host drops the instance and starts a fresh one on the next call.
            "crash" => panic!("asked to crash"),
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

/// Sleeps for `args` milliseconds (default 100): the host bounds a call by wall-clock time, so
/// a long nap is stopped like a long loop.
async fn nap(args: &str) -> Result<String, String> {
    let ms: u64 = match args {
        "" => 100,
        n => n.parse().map_err(|_| format!("not a number of milliseconds: {n}"))?,
    };
    wasi::clocks::monotonic_clock::wait_for(ms.saturating_mul(1_000_000)).await;
    Ok(format!("slept {ms} ms"))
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
