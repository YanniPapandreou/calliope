//! Owned text and byte-position metadata for one edit, intended for future history.
//! Removed bytes describe [start, old_end) before the edit; inserted bytes describe
//! [start, inserted_end) afterward once the caller finalizes inserted_end following
//! a successful edit. Both slices are independent allocator-owned
//! copies, not views into buffer storage. This record does not capture editor state
//! or transaction grouping, and is not yet connected to recording or replay.
//! Treat assignment as an ownership transfer: only one owner may deinitialize it.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const std = @import("std");
const Pos = @import("Pos.zig");
const Buffer = @import("Buffer.zig");

const EditRecord = @This();

/// Start boundary shared by the original and resulting document ranges.
start: Pos,
/// Exclusive endpoint of inserted bytes in the resulting document once finalized.
/// init uses start as a placeholder; the caller must set the actual endpoint
/// after successful replacement, before treating this as a completed edit record.
inserted_end: Pos,
/// Exclusive endpoint of removed bytes in the original document.
old_end: Pos,
/// Exact removed bytes, including actual newlines but no synthetic EOF newline.
removed: []u8,
/// Exact replacement bytes; empty for deletion.
inserted: []u8,

/// Prepare owned copies of exact removed and replacement bytes without editing
/// the buffer. Reject invalid/reversed ranges and propagate allocation errors,
/// freeing partially prepared storage on failure. On success, the caller owns
/// the record and must deinitialize it with alloc or transfer ownership.
/// inserted_end starts at start as a placeholder; finalize it from the successful
/// replacement result. If that edit fails, discard this prepared record.
pub fn init(alloc: std.mem.Allocator, buffer: *const Buffer, start: Pos, end: Pos, replacement_text: []const u8) !EditRecord {
    const removed = try buffer.sliceRange(start, end, alloc);
    errdefer alloc.free(removed);
    const inserted = try alloc.dupe(u8, replacement_text);
    return .{
        .start = start,
        // we do not yet know the inserted_end so initialize to `start`
        .inserted_end = start,
        .old_end = end,
        .removed = removed,
        .inserted = inserted,
    };
}

/// Free both owned slices using their allocating allocator. Call exactly once;
/// the record and any borrowed views of its bytes are invalid afterward.
pub fn deinit(self: *EditRecord, allocator: std.mem.Allocator) void {
    allocator.free(self.removed);
    allocator.free(self.inserted);
    self.* = undefined;
}

test "EditRecord owns its text and releases it on cleanup" {
    const alloc = std.testing.allocator;
    var edit_record: EditRecord = record: {
        const removed = try alloc.dupe(u8, "ell");
        errdefer alloc.free(removed);
        const inserted = try alloc.dupe(u8, "XY");
        // Leaving this block transfers both allocations to the record. The
        // errdefer above only handles failure while preparing the second slice.
        break :record .{
            .inserted_end = .{ .col = 3 },
            .start = .{ .col = 1 },
            .old_end = .{ .col = 4 },
            .inserted = inserted,
            .removed = removed,
        };
    };
    defer edit_record.deinit(alloc);
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, edit_record.start);
    try std.testing.expectEqualDeep(Pos{ .col = 4 }, edit_record.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, edit_record.inserted_end);
    try std.testing.expectEqualStrings("XY", edit_record.inserted);
    try std.testing.expectEqualStrings("ell", edit_record.removed);
}

test "EditRecord.init captures exact bytes and owns independent copies" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "ab\ncd");
    try buffer.setPath("original.txt");
    buffer.modified = false;
    var replacement = [_]u8{ 'X', '\n', 'Y' };
    const start = Pos{ .col = 1 };
    const end = Pos{ .row = 1, .col = 1 };
    var record = try EditRecord.init(alloc, &buffer, start, end, &replacement);
    defer record.deinit(alloc);

    try std.testing.expectEqualDeep(start, record.start);
    try std.testing.expectEqualDeep(end, record.old_end);
    try std.testing.expectEqualDeep(start, record.inserted_end);
    try std.testing.expectEqualStrings("b\nc", record.removed);
    try std.testing.expectEqualStrings("X\nY", record.inserted);
    try std.testing.expectEqualStrings("ab", buffer.line(0));
    try std.testing.expectEqualStrings("cd", buffer.line(1));
    try std.testing.expectEqualStrings("original.txt", buffer.path.?);
    try std.testing.expect(!buffer.modified);

    replacement[0] = 'Z';
    _ = try buffer.replaceRange(.{}, .{ .row = 1, .col = 2 }, "changed");
    try std.testing.expectEqualStrings("b\nc", record.removed);
    try std.testing.expectEqualStrings("X\nY", record.inserted);
}

test "EditRecord.init captures whole document without synthetic EOF newline" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "ab\ncd", "ab\n\n", "" }) |original| {
        var buffer = try Buffer.init(alloc);
        defer buffer.deinit();
        _ = try buffer.insertText(.{}, original);
        const last_row = buffer.lineCount() - 1;
        const eof = Pos{ .row = last_row, .col = buffer.lineLen(last_row) };
        var empty: [0]u8 = .{};
        var record = try EditRecord.init(alloc, &buffer, .{}, eof, &empty);
        defer record.deinit(alloc);
        try std.testing.expectEqualStrings(original, record.removed);
        try std.testing.expectEqualStrings("", record.inserted);
        try std.testing.expectEqualDeep(eof, record.old_end);
        try std.testing.expectEqualDeep(Pos{}, record.inserted_end);
    }
}

test "EditRecord.init accepts insertion at EOF and rejects invalid ranges" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "hello");
    buffer.modified = false;
    var replacement = [_]u8{'!'};
    const eof = Pos{ .col = 5 };
    var record = try EditRecord.init(alloc, &buffer, eof, eof, &replacement);
    defer record.deinit(alloc);
    try std.testing.expectEqualStrings("", record.removed);
    try std.testing.expectEqualStrings("!", record.inserted);
    try std.testing.expectEqualDeep(eof, record.inserted_end);
    try std.testing.expectError(error.InvalidRange, EditRecord.init(alloc, &buffer, .{ .col = 4 }, .{ .col = 1 }, &replacement));
    try std.testing.expectError(error.InvalidRange, EditRecord.init(alloc, &buffer, .{}, .{ .col = 6 }, &replacement));
    try std.testing.expectEqualStrings("hello", buffer.line(0));
    try std.testing.expect(!buffer.modified);
}

test "EditRecord.init preserves buffer state at every preparation allocation failure" {
    var buffer = try Buffer.init(std.testing.allocator);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "ab\ncd");
    try buffer.setPath("original.txt");
    buffer.modified = false;
    var replacement = [_]u8{ 'X', '\n', 'Y' };
    const start = Pos{ .col = 1 };
    const end = Pos{ .row = 1, .col = 1 };
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
        const alloc = failing.allocator();
        failing.fail_index = offset;
        const prepared = EditRecord.init(alloc, &buffer, start, end, &replacement);
        try std.testing.expectEqual(@as(usize, 2), buffer.lineCount());
        try std.testing.expectEqualStrings("ab", buffer.line(0));
        try std.testing.expectEqualStrings("cd", buffer.line(1));
        try std.testing.expectEqualStrings("original.txt", buffer.path.?);
        try std.testing.expect(!buffer.modified);
        if (prepared) |value| {
            var record = value;
            record.deinit(alloc);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}
