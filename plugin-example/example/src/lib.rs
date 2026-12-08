//! A sample Pilobolus plugin: `:example.upper`, `:example.count` and `:example.events`, and
//! `:example.nap`, `:example.spin` and `:example.crash` to show the host's limits.

use pilobolus_plugin::*;
use std::sync::Mutex;

/// The latest buffer events, newest last. An instance keeps its memory between calls, until
/// it traps or runs out of time.
static EVENTS: Mutex<Vec<String>> = Mutex::new(Vec::new());
const KEEP_EVENTS: usize = 8;

struct Example;

impl Guest for Example {
    fn register() -> Registration {
        Registration {
            commands: ["upper", "count", "events", "nap", "spin", "crash"]
                .map(String::from)
                .to_vec(),
            events: vec![
                EventKind::Opened,
                EventKind::Closed,
                EventKind::Changed,
                EventKind::Saved,
                EventKind::Focused,
            ],
        }
    }

    async fn run(command: String, ctx: CommandContext) -> Result<Option<String>, String> {
        let buffer = Buffer(ctx.buffer);
        match command.as_str() {
            "upper" => upper(buffer).await.map(Some),
            "count" => count(buffer).await.map(Some),
            "events" => Ok(Some(EVENTS.lock().unwrap().join(", "))),
            "nap" => nap(&ctx.args).await.map(Some),
            // Never returns: the host stops a call that runs past its time limit.
            "spin" => loop {
                std::hint::black_box(());
            },
            // Traps: the host drops the instance and starts a fresh one on the next call.
            "crash" => panic!("asked to crash"),
            other => Err(format!("unknown command {other}")),
        }
    }

    async fn on_event(event: BufferEvent) -> Result<(), String> {
        let text = match event {
            BufferEvent::Opened(b) => format!("opened {b}"),
            BufferEvent::Closed(b) => format!("closed {b}"),
            BufferEvent::Changed(c) => format!("changed {} v{}", c.buffer, c.version),
            BufferEvent::Saved(b) => format!("saved {b}"),
            BufferEvent::Focused(f) => format!("focused {} in {}", f.buffer, f.view),
        };
        let mut events = EVENTS.lock().unwrap();
        events.push(text);
        let over = events.len().saturating_sub(KEEP_EVENTS);
        events.drain(..over);
        Ok(())
    }
}

/// Uppercases the buffer, one edit per changed line.
async fn upper(buffer: Buffer) -> Result<String, String> {
    let changed = buffer
        .update(|snapshot| {
            snapshot
                .lines
                .iter()
                .enumerate()
                .filter(|(_, line)| line.to_uppercase() != **line)
                .map(|(row, line)| {
                    let row = row as u32;
                    let range = Range {
                        start: pos(row, 0),
                        end: pos(row, line.len() as u32),
                    };
                    TextEdit::replace(range, line.to_uppercase())
                })
                .collect()
        })
        .await?;
    Ok(match changed {
        0 => "already uppercase".into(),
        n => format!("uppercased {n} line(s)"),
    })
}

/// Counts the buffer's lines and words, and records the count in the message history too.
async fn count(buffer: Buffer) -> Result<String, String> {
    let snapshot = buffer.read_all().await?;
    let words: usize = snapshot
        .lines
        .iter()
        .map(|l| l.split_whitespace().count())
        .sum();
    let text = format!("{} line(s), {words} word(s)", snapshot.info.line_count);
    info(&text);
    Ok(text)
}

/// Sleeps for `args` milliseconds (default 100): the host bounds a call by wall-clock time,
/// so a long nap is stopped like a long loop.
async fn nap(args: &str) -> Result<String, String> {
    let ms: u64 = match args {
        "" => 100,
        n => n
            .parse()
            .map_err(|_| format!("not a number of milliseconds: {n}"))?,
    };
    sleep_ms(ms).await;
    Ok(format!("slept {ms} ms"))
}

export_plugin!(Example);
