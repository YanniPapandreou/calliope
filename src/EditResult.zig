//! Byte-position metadata for one successful half-open range replacement.
//! Owns no text or buffer references; mapping remains usable after storage changes.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const std = @import("std");
const Pos = @import("Pos.zig");

const EditResult = @This();

/// Exclusive endpoint of inserted bytes in the resulting document.
/// Equals start for deletion or an empty edit; not necessarily the desired cursor.
inserted_end: Pos,
/// Start boundary shared by the old and new ranges.
start: Pos,
/// Exclusive endpoint in the original document. Equal to start for insertion.
old_end: Pos,

/// Map a valid pre-edit byte position through deletion, then insertion.
/// Positions before start remain fixed. Removed positions collapse to start,
/// then move to inserted_end, as does a position exactly at the insertion boundary.
/// Surviving suffix positions retain their offset from the old endpoint.
/// This fixed affinity follows inserted text; commands choose cursor/selection
/// policy separately. No allocation, buffer access, or position validation occurs.
pub fn mapPos(self: *const EditResult, pos: Pos) Pos {
    return posAfterInsertion(posAfterDeletion(pos, self.start, self.old_end), self.start, self.inserted_end);
}

/// Map a position through deletion of the half-open range [start, end).
fn posAfterDeletion(pos: Pos, start: Pos, end: Pos) Pos {
    if (Pos.lessThan(pos, start)) return pos;
    if (Pos.lessThan(pos, end)) return start;
    return .{
        .row = pos.row - (end.row - start.row),
        .col = if (pos.row == end.row) start.col + pos.col - end.col else pos.col,
    };
}

/// Map a pre-insertion position through text inserted at `start`, where `end`
/// is the position just after the inserted text (as returned by insertText).
/// Positions before `start` stay unchanged; `start` itself maps to `end`.
/// Positions at or after `start` shift by the number of inserted rows. Those
/// on the original insertion row keep their byte offset from `start`, now
/// measured from `end`; positions on later rows keep their original column.
fn posAfterInsertion(pos: Pos, start: Pos, end: Pos) Pos {
    if (Pos.lessThan(pos, start)) return pos;
    return .{
        .row = pos.row + end.row - start.row,
        .col = if (pos.row == start.row) end.col + pos.col - start.col else pos.col,
    };
}

test "EditResult.mapPos maps positions through same-line replacement" {
    // replacing 'ell' in 'hello' with 'XY'
    // before
    // -------------
    // h e l l o
    // 0 1 2 3 4
    // -------------
    // after
    // h X Y o
    // 0 1 2 3
    const edit_result: EditResult = .{
        .inserted_end = .{ .col = 3 },
        .start = .{ .col = 1 },
        .old_end = .{ .col = 4 },
    };
    try std.testing.expectEqualDeep(Pos{}, edit_result.mapPos(.{}));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, edit_result.mapPos(.{ .col = 1 }));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, edit_result.mapPos(.{ .col = 2 }));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, edit_result.mapPos(.{ .col = 3 }));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, edit_result.mapPos(.{ .col = 4 }));
    try std.testing.expectEqualDeep(Pos{ .col = 4 }, edit_result.mapPos(.{ .col = 5 }));
}

test "EditResult.mapPos maps positions through pure insertion edit" {
    // inserting 2 characters before cursor at col 1
    // before
    // -------------
    // a b c d e
    // 0 1 2 3 4
    // -------------
    // after
    // a X X b c d e
    // 0 1 2 3 4 5 6
    const edit_result: EditResult = .{
        .inserted_end = .{ .col = 3 },
        .start = .{ .col = 1 },
        .old_end = .{ .col = 1 },
    };
    try std.testing.expectEqualDeep(Pos{}, edit_result.mapPos(.{}));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, edit_result.mapPos(.{ .col = 1 }));
    try std.testing.expectEqualDeep(Pos{ .col = 4 }, edit_result.mapPos(.{ .col = 2 }));
    try std.testing.expectEqualDeep(Pos{ .col = 5 }, edit_result.mapPos(.{ .col = 3 }));
    try std.testing.expectEqualDeep(Pos{ .col = 6 }, edit_result.mapPos(.{ .col = 4 }));
    try std.testing.expectEqualDeep(Pos{ .col = 7 }, edit_result.mapPos(.{ .col = 5 }));
}

test "EditResult.mapPos maps positions through pure deletion edit" {
    // Delete [2,4), the bytes "cd", from "abcde".
    // before
    // -------------
    // a b c d e
    // 0 1 2 3 4
    // -------------
    // after
    // a b e
    // 0 1 2
    const edit_result: EditResult = .{
        .inserted_end = .{ .col = 2 },
        .start = .{ .col = 2 },
        .old_end = .{ .col = 4 },
    };
    try std.testing.expectEqualDeep(Pos{}, edit_result.mapPos(.{}));
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, edit_result.mapPos(.{ .col = 1 }));
    try std.testing.expectEqualDeep(Pos{ .col = 2 }, edit_result.mapPos(.{ .col = 2 }));
    try std.testing.expectEqualDeep(Pos{ .col = 2 }, edit_result.mapPos(.{ .col = 3 }));
    try std.testing.expectEqualDeep(Pos{ .col = 2 }, edit_result.mapPos(.{ .col = 4 }));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, edit_result.mapPos(.{ .col = 5 }));
}

test "EditResult.mapPos maps positions through an empty (no-op) edit" {
    // Empty insertion at document start leaves every position unchanged.
    const edit_result: EditResult = .{
        .inserted_end = .{},
        .start = .{},
        .old_end = .{},
    };
    try std.testing.expectEqualDeep(Pos{}, edit_result.mapPos(.{}));
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, edit_result.mapPos(.{ .col = 1 }));
    try std.testing.expectEqualDeep(Pos{ .col = 2 }, edit_result.mapPos(.{ .col = 2 }));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, edit_result.mapPos(.{ .col = 3 }));
    try std.testing.expectEqualDeep(Pos{ .col = 4 }, edit_result.mapPos(.{ .col = 4 }));
    try std.testing.expectEqualDeep(Pos{ .col = 5 }, edit_result.mapPos(.{ .col = 5 }));
}

test "EditResult.mapPos maps positions through multiline insertion" {
    // insert "X\nY" at (0, 1) in "abc"
    // before
    // -------------
    //        a b c
    // col 0: 0 1 2
    // -------------
    // after
    //        a X
    //        Y b c
    // col 0: 0 1
    // col 1: 0 1 2
    const edit_result: EditResult = .{
        .inserted_end = .{ .row = 1, .col = 1 },
        .start = .{ .col = 1 },
        .old_end = .{ .col = 1 },
    };
    try std.testing.expectEqualDeep(Pos{}, edit_result.mapPos(.{}));
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 1 }, edit_result.mapPos(.{ .col = 1 }));
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 2 }, edit_result.mapPos(.{ .col = 2 }));
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 3 }, edit_result.mapPos(.{ .col = 3 }));
}

test "EditResult.mapPos maps multiline replacement boundaries and surviving suffix" {
    // "ab\ncd\nef\ngh" -> "aX\nYZf\ngh": replace [(0,1),(2,1)) with "X\nYZ".
    const result: EditResult = .{
        .start = .{ .col = 1 },
        .old_end = .{ .row = 2, .col = 1 },
        .inserted_end = .{ .row = 1, .col = 2 },
    };
    const old = [_]Pos{ .{}, .{ .col = 1 }, .{ .row = 1, .col = 1 }, .{ .row = 2 }, .{ .row = 2, .col = 1 }, .{ .row = 2, .col = 2 }, .{ .row = 3, .col = 1 }, .{ .row = 3, .col = 2 } };
    const expected = [_]Pos{ .{}, .{ .row = 1, .col = 2 }, .{ .row = 1, .col = 2 }, .{ .row = 1, .col = 2 }, .{ .row = 1, .col = 2 }, .{ .row = 1, .col = 3 }, .{ .row = 2, .col = 1 }, .{ .row = 2, .col = 2 } };
    for (old, expected) |before, after| try std.testing.expectEqualDeep(after, result.mapPos(before));
}

test "EditResult.mapPos maps newline deletion and later rows" {
    // "ab\ncd\nef" -> "abcd\nef": remove only the first newline.
    const result: EditResult = .{
        .start = .{ .col = 2 },
        .old_end = .{ .row = 1 },
        .inserted_end = .{ .col = 2 },
    };
    const old = [_]Pos{ .{ .col = 1 }, .{ .col = 2 }, .{ .row = 1 }, .{ .row = 1, .col = 1 }, .{ .row = 1, .col = 2 }, .{ .row = 2, .col = 2 } };
    const expected = [_]Pos{ .{ .col = 1 }, .{ .col = 2 }, .{ .col = 2 }, .{ .col = 3 }, .{ .col = 4 }, .{ .row = 1, .col = 2 } };
    for (old, expected) |before, after| try std.testing.expectEqualDeep(after, result.mapPos(before));
}

test "EditResult.mapPos preserves positions around a nonorigin empty edit" {
    const boundary = Pos{ .row = 1, .col = 2 };
    const result: EditResult = .{ .start = boundary, .old_end = boundary, .inserted_end = boundary };
    const positions = [_]Pos{ .{}, .{ .row = 1, .col = 1 }, boundary, .{ .row = 1, .col = 4 }, .{ .row = 2, .col = 3 } };
    for (positions) |pos| try std.testing.expectEqualDeep(pos, result.mapPos(pos));
}

test "EditResult.mapPos maps EOF insertion and whole document deletion" {
    // Append "X\nY" to "abc"; the old EOF follows the inserted bytes.
    const insertion: EditResult = .{ .start = .{ .col = 3 }, .old_end = .{ .col = 3 }, .inserted_end = .{ .row = 1, .col = 1 } };
    try std.testing.expectEqualDeep(Pos{ .col = 2 }, insertion.mapPos(.{ .col = 2 }));
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 1 }, insertion.mapPos(.{ .col = 3 }));
    // Delete all of "ab\ncd", including its old EOF boundary in the mapping.
    const deletion: EditResult = .{ .start = .{}, .old_end = .{ .row = 1, .col = 2 }, .inserted_end = .{} };
    const positions = [_]Pos{ .{}, .{ .col = 1 }, .{ .col = 2 }, .{ .row = 1 }, .{ .row = 1, .col = 2 } };
    for (positions) |pos| try std.testing.expectEqualDeep(Pos{}, deletion.mapPos(pos));
}
