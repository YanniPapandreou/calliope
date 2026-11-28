//! Owned edits and editor snapshots intended to form one undo/redo step.
//! Records are stored in application order; each record's original coordinates
//! refer to the document after all preceding records have been applied.
//! Future undo must reverse this order; redo must use the original order.
//! This is an ownership container only: recording, atomic replay, and grouping
//! are not implemented here. Assignment transfers ownership by convention;
//! copied values must not independently deinitialize the same records.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const std = @import("std");
const EditRecord = @import("EditRecord.zig");
const EditorSnapshot = @import("EditorSnapshot.zig");
const Buffer = @import("Buffer.zig");
const Pos = @import("Pos.zig");

const Transaction = @This();

/// Owns the list allocation and every record's removed/inserted byte slices.
edit_records: std.ArrayList(EditRecord) = .empty,
/// State to restore after undo has restored the pre-transaction text.
before: EditorSnapshot,
/// State to restore after redo has restored the post-transaction text.
after: EditorSnapshot,

/// Release every record, then the outer list, using their allocating allocator.
/// Snapshots own no memory. Call exactly once; the transaction is invalid afterward.
pub fn deinit(self: *Transaction, alloc: std.mem.Allocator) void {
    for (self.edit_records.items) |*record| record.deinit(alloc);
    self.edit_records.deinit(alloc);
    self.* = undefined;
}

test "Transaction owns ordered edit records and before after snapshots" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "hello");
    const before: EditorSnapshot = .{
        .sel = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } },
        .goal_col = 1,
        .mode = .select,
    };
    var transaction: Transaction = .{ .before = before, .after = before };
    defer transaction.deinit(alloc);
    // Reserve first so transferring each prepared record cannot fail or leave
    // its owned slices without an owner.
    try transaction.edit_records.ensureTotalCapacity(alloc, 2);

    const first_start = Pos{ .col = 1 };
    const first_end = Pos{ .col = 4 };
    const first = try EditRecord.init(alloc, &buffer, first_start, first_end, "XY");
    transaction.edit_records.appendAssumeCapacity(first);
    transaction.edit_records.items[0].inserted_end = try buffer.replaceRange(first_start, first_end, "XY");

    const second_start = Pos{ .col = 4 };
    const second = try EditRecord.init(alloc, &buffer, second_start, second_start, "!");
    transaction.edit_records.appendAssumeCapacity(second);
    transaction.edit_records.items[1].inserted_end = try buffer.replaceRange(second_start, second_start, "!");
    transaction.after = .{
        .sel = .{ .anchor = .{ .col = 4 }, .head = .{ .col = 4 } },
        .goal_col = 4,
        .mode = .normal,
    };

    try std.testing.expectEqual(@as(usize, 2), transaction.edit_records.items.len);
    const recorded_first = transaction.edit_records.items[0];
    try std.testing.expectEqualStrings("ell", recorded_first.removed);
    try std.testing.expectEqualStrings("XY", recorded_first.inserted);
    try std.testing.expectEqualDeep(first_start, recorded_first.start);
    try std.testing.expectEqualDeep(first_end, recorded_first.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, recorded_first.inserted_end);
    const recorded_second = transaction.edit_records.items[1];
    try std.testing.expectEqualStrings("", recorded_second.removed);
    try std.testing.expectEqualStrings("!", recorded_second.inserted);
    try std.testing.expectEqualDeep(second_start, recorded_second.start);
    try std.testing.expectEqualDeep(second_start, recorded_second.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 5 }, recorded_second.inserted_end);
    try std.testing.expectEqualStrings("hXYo!", buffer.line(0));
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(EditorSnapshot{
        .sel = .{ .anchor = .{ .col = 4 }, .head = .{ .col = 4 } },
        .goal_col = 4,
        .mode = .normal,
    }, transaction.after);
    // The testing allocator detects leaks if Transaction.deinit fails to free
    // either record's byte slices or the outer list storage.
}
