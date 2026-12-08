//! TODO list: `:todo.list` finds `TODO` and `FIXME` across the workspace through the index,
//! `:todo.count` counts them in the buffer, and saving a buffer that has some says how many.

use pilobolus_plugin::*;

/// What counts as a to-do: the words, as `grep -w` would match them.
const PATTERN: &str = r"\b(TODO|FIXME)\b";
/// Hits listed at most.
const LIMIT: u32 = 200;

struct Todo;

impl Guest for Todo {
    fn register() -> Registration {
        Registration {
            commands: vec!["list".into(), "count".into()],
            events: vec![EventKind::Saved],
        }
    }

    async fn run(command: String, ctx: CommandContext) -> Result<Option<String>, String> {
        match command.as_str() {
            "list" => list().await.map(Some),
            "count" => {
                let n = count(Buffer(ctx.buffer)).await?;
                Ok(Some(format!("{n} to-do(s) in this buffer")))
            }
            other => Err(format!("unknown command {other}")),
        }
    }

    async fn on_event(event: BufferEvent) -> Result<(), String> {
        if let BufferEvent::Saved(buffer) = event {
            let n = count(Buffer(buffer)).await?;
            if n > 0 {
                let path = Buffer(buffer).info().await?.path.unwrap_or_default();
                info(&format!("{path}: {n} to-do(s)"));
            }
        }
        Ok(())
    }
}

fn is_todo(line: &str) -> bool {
    line.split(|c: char| !c.is_alphanumeric() && c != '_')
        .any(|word| word == "TODO" || word == "FIXME")
}

async fn count(buffer: Buffer) -> Result<usize, String> {
    let snapshot = buffer.read_all().await?;
    Ok(snapshot.lines.iter().filter(|l| is_todo(l)).count())
}

/// Lists every hit in the message history, `path:line: text`, and returns how many.
async fn list() -> Result<String, String> {
    let request = serde_json::json!({
        "kind": "grep",
        "pattern": PATTERN,
        "regex": true,
        "limit": LIMIT,
    });
    let reply = query::run(request.to_string()).await?;
    let reply: serde_json::Value =
        serde_json::from_str(&reply).map_err(|e| format!("unreadable reply: {e}"))?;
    let hits = reply["items"].as_array().cloned().unwrap_or_default();
    for hit in &hits {
        let line = hit["line"].as_u64().unwrap_or(0) + 1;
        info(&format!(
            "{}:{line}: {}",
            hit["path"].as_str().unwrap_or("?"),
            hit["text"].as_str().unwrap_or("").trim()
        ));
    }
    Ok(match hits.len() {
        0 => "no to-dos in the workspace".into(),
        n if n as u32 >= LIMIT => format!("{n}+ to-do(s); the first {LIMIT} are in the messages"),
        n => format!("{n} to-do(s); they are in the messages"),
    })
}

export_plugin!(Todo);
