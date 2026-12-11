//! The CRDT buffer: text with anchors, undo and concurrent edits. Port of `crates/text`
//! (from Zed).

pub const Locator = @import("locator.zig").Locator;
pub const Patch = @import("patch.zig").Patch;
pub const Edit = @import("patch.zig").Edit;
pub const Range = @import("patch.zig").Range;
pub const Topic = @import("subscription.zig").Topic;
pub const Subscription = @import("subscription.zig").Subscription;
pub const OperationQueue = @import("operation_queue.zig").OperationQueue;
pub const UndoMap = @import("undo_map.zig").UndoMap;
const operation = @import("operation.zig");
pub const Operation = operation.Operation;
pub const EditOperation = operation.EditOperation;
pub const UndoOperation = operation.UndoOperation;
pub const UndoCount = operation.UndoCount;
pub const FullOffset = operation.FullOffset;
const text_ = @import("text.zig");
pub const Buffer = text_.Buffer;
pub const BufferSnapshot = text_.BufferSnapshot;
pub const BufferId = text_.BufferId;
pub const EditSpec = text_.EditSpec;
pub const Edits = text_.Edits;
pub const EditedBufferSnapshot = text_.EditedBufferSnapshot;
pub const Transaction = text_.Transaction;
pub const TransactionId = text_.TransactionId;
pub const HistoryEntry = text_.HistoryEntry;
pub const LineEnding = text_.LineEnding;
pub const LineIndent = text_.LineIndent;
pub const Instant = text_.Instant;
pub const Duration = text_.Duration;
pub const max_insertion_len = text_.max_insertion_len;
pub const writeWithLineEnding = text_.writeWithLineEnding;
pub const Anchor = @import("anchor.zig").Anchor;
pub const AnchorRange = @import("anchor.zig").AnchorRange;
pub const Selection = @import("selection.zig").Selection;
pub const SelectionGoal = @import("selection.zig").SelectionGoal;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(@import("locator.zig"));
    std.testing.refAllDecls(@import("patch.zig"));
    std.testing.refAllDecls(@import("subscription.zig"));
    std.testing.refAllDecls(@import("operation_queue.zig"));
    std.testing.refAllDecls(@import("undo_map.zig"));
    std.testing.refAllDecls(operation);
    std.testing.refAllDecls(text_);
    std.testing.refAllDecls(@import("anchor.zig"));
    std.testing.refAllDecls(@import("selection.zig"));
    _ = @import("text_test.zig");
    _ = @import("text_fixture_test.zig");
}
