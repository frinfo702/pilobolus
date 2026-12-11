//! Command capture from a shell's terminal output (OSC 133). Port of `crates/editor_capture`.

pub const recorder = @import("recorder.zig");
pub const Recorder = recorder.Recorder;
pub const LineCleaner = recorder.LineCleaner;

test {
    _ = @import("recorder_test.zig");
    @import("std").testing.refAllDecls(@This());
}
