//! A helix-style selection: a range from `anchor` to `head`, both
//! inclusive. The cursor is always drawn at `head`. When `anchor == head`
//! the selection is a single character wide (helix has no zero-width
//! selections).

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const std = @import("std");
const Pos = @import("Pos.zig");
const Buffer = @import("Buffer.zig");

const Selection = @This();

/// The fixed endpoint of the inclusive selection.
anchor: Pos = .{},
/// The moving endpoint, where the cursor is drawn.
head: Pos = .{},

/// Collapse the selection to its current head.
pub fn collapse(self: *Selection) void {
    self.anchor = self.head;
}

/// Return the earlier endpoint in buffer order.
pub fn min(self: Selection) Pos {
    return if (Pos.lessThan(self.head, self.anchor)) self.head else self.anchor;
}

/// Return the later endpoint in buffer order.
pub fn max(self: Selection) Pos {
    return if (Pos.lessThan(self.head, self.anchor)) self.anchor else self.head;
}

/// Report whether `pos` lies within the inclusive selection.
pub fn contains(self: Selection, pos: Pos) bool {
    const lo = self.min();
    const hi = self.max();
    // lo <= pos <= hi
    return !Pos.lessThan(pos, lo) and !Pos.lessThan(hi, pos);
}

/// Trim whitespace, collapsing an all-whitespace selection to its head.
pub fn trim(self: *Selection, buffer: *const Buffer) void {
    const reversed = Pos.lessThan(self.head, self.anchor);
    var lo = self.min();
    var hi = self.max();

    // advance lo while its byte is whitespace
    while (true) {
        const byte = buffer.byteAt(lo) orelse return;
        if (!std.ascii.isWhitespace(byte)) break;

        // All selected bytes were whitespace; keep the original head.
        if (Pos.eql(lo, hi)) {
            self.collapse();
            return;
        }

        lo = buffer.posForward(lo) orelse return;
    }

    // retreat hi while its byte is whitespace
    while (true) {
        const byte = buffer.byteAt(hi) orelse return;
        if (!std.ascii.isWhitespace(byte)) break;

        // The leading scan stopped at a non-whitespace byte.
        if (Pos.eql(lo, hi)) return;

        hi = buffer.posBackward(hi) orelse return;
    }

    if (reversed) {
        self.head = lo;
        self.anchor = hi;
    } else {
        self.anchor = lo;
        self.head = hi;
    }
}

test "Selection.trim removes surrounding whitespace" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "  hello  ");
    var sel: Selection = .{ .anchor = .{ .col = 0 }, .head = .{ .col = 8 } };
    const expected: Selection = .{ .anchor = .{ .col = 2 }, .head = .{ .col = 6 } };
    sel.trim(&buf);
    try std.testing.expectEqualDeep(expected, sel);
    try std.testing.expectEqualStrings("  hello  ", buf.line(0));
}

test "Selection.trim collapses all-whitespace selection at head" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "         ");
    var sel: Selection = .{ .anchor = .{ .col = 0 }, .head = .{ .col = 8 } };
    const expected: Selection = .{ .anchor = .{ .col = 8 }, .head = .{ .col = 8 } };
    sel.trim(&buf);
    try std.testing.expectEqualDeep(expected, sel);
    try std.testing.expectEqualStrings("         ", buf.line(0));
}
