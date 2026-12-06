use criterion::{Criterion, criterion_group, criterion_main};
use editor_core::{
    Actor, Command, Dialect, Document, EditCommand, HelixDialect, MoveBehavior, SelectionTransform,
    parse_key_notation,
};
use std::hint::black_box;

fn make_sample_source(approx_bytes: usize) -> String {
    let line = "fn process_item(idx: usize, value: &str) -> usize { idx + value.len() }\n";
    let repeats = (approx_bytes / line.len()).max(1);
    line.repeat(repeats)
}

fn bench_single_keystroke_dispatch(c: &mut Criterion) {
    let source = make_sample_source(100 * 1024);
    let keys = parse_key_notation("w").unwrap();
    let key = keys[0];

    c.bench_function("helix_single_keystroke_100kb", |b| {
        let mut doc = Document::new(source.clone());
        let mut helix = HelixDialect::new();
        b.iter(|| {
            let cmds = helix.on_key(black_box(key));
            doc.execute_all(cmds);
            if doc.selections().primary().to() + 64 >= doc.len() {
                doc.execute(Command::Select(SelectionTransform::GotoLine {
                    line_1_based: Some(1),
                    behavior: MoveBehavior::Move,
                }));
            }
        });
    });
}

fn bench_100_cursor_edit(c: &mut Criterion) {
    let mut text = String::new();
    for i in 0..150 {
        text.push_str(&format!("line_{i:03} = value;\n"));
    }

    c.bench_function("multicursor_100_insert_and_delete", |b| {
        b.iter(|| {
            let mut doc = Document::new(text.clone());
            let mut helix = HelixDialect::new();
            for ev in parse_key_notation("99C").unwrap() {
                let cmds = helix.on_key(ev);
                doc.execute_all(cmds);
            }
            doc.execute(Command::Edit(EditCommand::InsertText("pub ".to_owned())));
            doc.execute(Command::Edit(EditCommand::DeleteBackward { count: 4 }));
            black_box(doc.len());
        });
    });
}

fn bench_external_diff_and_actor_undo(c: &mut Criterion) {
    let base = make_sample_source(20 * 1024);
    let mut modified = base.clone();
    modified.insert_str(0, "// External header added by agent\n");
    modified.push_str("// External footer added by agent\n");

    c.bench_function("external_diff_merge_and_actor_undo_20kb", |b| {
        let mut doc = Document::new(base.clone());
        let disk_snap = doc.snapshot().clone();
        doc.execute(Command::Select(SelectionTransform::GotoLine {
            line_1_based: Some(150),
            behavior: MoveBehavior::Move,
        }));
        doc.execute(Command::Edit(EditCommand::InsertText(
            "// human\n".to_owned(),
        )));

        b.iter(|| {
            doc.apply_external_text_diff(black_box(&disk_snap), black_box(&modified));
            doc.undo_actor(Actor::External);
        });
    });
}

criterion_group!(
    benches,
    bench_single_keystroke_dispatch,
    bench_100_cursor_edit,
    bench_external_diff_and_actor_undo
);
criterion_main!(benches);
