//! Byte-oriented movement calculations over a read-only buffer. Helpers return
//! positions or inclusive selections without changing editor state or buffer text.
//! Callers apply results and manage mode, goal column, status, and repetition.
//! Inputs must be valid buffer positions/selections; horizontal counts must be positive.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const std = @import("std");
const Pos = @import("Pos.zig");
const Buffer = @import("Buffer.zig");
const Selection = @import("Selection.zig");

/// Step left by one byte or across a line boundary, stopping at buffer start.
fn posLeftOnce(buffer: *const Buffer, pos: Pos) Pos {
    if (pos.col > 0) return .{ .row = pos.row, .col = pos.col - 1 };
    if (pos.row > 0) return .{ .row = pos.row - 1, .col = buffer.lineLen(pos.row - 1) };
    return pos;
}

/// Step left `count` times, stopping at buffer start.
pub fn posLeft(buffer: *const Buffer, pos: Pos, count: usize) Pos {
    std.debug.assert(count > 0);
    var new_pos: Pos = pos;
    for (0..count) |_| new_pos = posLeftOnce(buffer, new_pos);
    return new_pos;
}

/// Step right by one byte or across a line boundary, stopping at buffer end.
fn posRightOnce(buffer: *const Buffer, pos: Pos) Pos {
    if (pos.col < buffer.lineLen(pos.row)) {
        return .{ .row = pos.row, .col = pos.col + 1 };
    }
    if (pos.row + 1 < buffer.lineCount()) {
        return .{ .row = pos.row + 1, .col = 0 };
    }
    return pos;
}

/// Step right `count` times, stopping at buffer end.
pub fn posRight(buffer: *const Buffer, pos: Pos, count: usize) Pos {
    std.debug.assert(count > 0);
    var new_pos: Pos = pos;
    for (0..count) |_| new_pos = posRightOnce(buffer, new_pos);
    return new_pos;
}

test "posRight reaches trailing empty line and stops at EOF" {
    for ([_][]const u8{ "}", "}\n", "" }) |text| {
        var buf = try Buffer.init(std.testing.allocator);
        defer buf.deinit();
        const end = try buf.insertText(.{}, text);
        var pos: Pos = .{};
        if (text.len > 0) {
            pos = posRight(&buf, pos, 1);
            try std.testing.expectEqualDeep(Pos{ .col = 1 }, pos);
            if (std.mem.endsWith(u8, text, "\n")) {
                pos = posRight(&buf, pos, 1);
                try std.testing.expectEqualDeep(Pos{ .row = 1 }, pos);
            }
        }
        for (0..3) |_| {
            pos = posRight(&buf, pos, 1);
            try std.testing.expectEqualDeep(end, pos);
        }
    }
}

/// Calculate a vertical target by adding delta rows and clamping to existing rows.
/// The returned column is the requested goal_col, which may exceed the target
/// line length; the caller must clamp it before use as a valid buffer position.
/// Does not change the stored goal, allowing vertical movement through short lines
/// to retain its preferred column. Row conversion/addition must fit in isize.
pub fn posVertical(buffer: *const Buffer, from: Pos, delta: isize, goal_col: usize) Pos {
    const row_i: isize = @as(isize, @intCast(from.row)) + delta;
    const last: isize = @intCast(buffer.lineCount() - 1);
    const row: usize = @intCast(std.math.clamp(row_i, 0, last));
    return .{ .row = row, .col = goal_col };
}

/// Return the start of the final non-trailing line in the buffer.
pub fn posFileEnd(buffer: *const Buffer) Pos {
    return .{ .row = buffer.fileLineCount() - 1, .col = 0 };
}

test "posFileEnd handles empty and nonempty last lines" {
    const cases = [_]struct { text: []const u8, expected: Pos }{
        .{ .text = "", .expected = .{} },
        .{ .text = "}\n", .expected = .{} },
        .{ .text = "}\n\n", .expected = .{ .row = 1 } },
        .{ .text = "alpha", .expected = .{} },
        .{ .text = "alpha\nbeta", .expected = .{ .row = 1 } },
        .{ .text = "alpha\nbeta\n", .expected = .{ .row = 1 } },
    };
    for (cases) |case| {
        var buffer = try Buffer.init(std.testing.allocator);
        defer buffer.deinit();
        _ = try buffer.insertText(.{}, case.text);
        try std.testing.expectEqualDeep(case.expected, posFileEnd(&buffer));
    }
}

/// Byte categories used to identify word-motion boundaries.
const CharClass = enum {
    /// A literal space or an implicit newline when classified by `classAt`.
    space,
    /// An ASCII alphanumeric byte or underscore.
    word,
    /// Any other byte.
    punct,
};

/// Choose how word motions group letters and punctuation.
/// Both kinds retain the same selection, count, and newline handling.
pub const WordKind = enum {
    /// Lowercase `w/e/b`: separate ASCII word bytes from punctuation.
    short,
    /// Uppercase `W/E/B`: group word bytes and punctuation into one run.
    long,
};

/// Classify a space, ASCII word byte, or punctuation byte.
fn classify(ch: u8) CharClass {
    if (ch == ' ') return .space;
    if (std.ascii.isAlphanumeric(ch) or ch == '_') return .word;
    return .punct;
}

/// The class of the character at `pos`, treating the implicit newline as
/// whitespace.
fn classAt(buffer: *const Buffer, pos: Pos) CharClass {
    const l = buffer.line(pos.row);
    if (pos.col >= l.len) return .space;
    return classify(l[pos.col]);
}

/// Report whether a position is at its line end, including the final EOF boundary.
fn isNewline(buffer: *const Buffer, pos: Pos) bool {
    return pos.col == buffer.lineLen(pos.row);
}

/// Report a word boundary between positions, normally adjacent in a motion.
/// Short words split at any class change; long words split only when entering
/// or leaving the space class. For example, `o -> .` in `foo.bar` is a short-word
/// boundary but not a long-word boundary.
/// Entering or leaving a newline is a boundary for both kinds, even next to
/// indentation spaces. Motion loops decide which boundaries end a selection.
fn wordBoundary(buffer: *const Buffer, a: Pos, b: Pos, kind: WordKind) bool {
    if (isNewline(buffer, a) != isNewline(buffer, b)) return true;

    const ca = classAt(buffer, a);
    const cb = classAt(buffer, b);

    return switch (kind) {
        .short => ca != cb,
        .long => (ca == .space) != (cb == .space),
    };
}

/// Calculate one w/W selection toward the next short/long word start.
/// Initial line ends are crossed; later newline boundaries end a motion step,
/// with indentation handled separately from the following word. With extend,
/// retain current.anchor; otherwise choose a fresh anchor along the traversed range.
/// Return null if traversal cannot form a result, leaving the caller to retain state.
pub fn selWordForward(buffer: *const Buffer, current: Selection, extend: bool, kind: WordKind) ?Selection {
    var previous = current.head;
    var next = buffer.posForward(previous) orelse return null;
    var anchor = if (extend) current.anchor else previous;

    // Helix skips initial newlines and starts a fresh selection on the
    // following line. Indentation is a separate step before its first word.
    while (next.col == buffer.lineLen(next.row)) {
        previous = next;
        next = buffer.posForward(next) orelse return null;
        if (!extend) anchor = next;
    }
    if (previous.col == buffer.lineLen(previous.row) and !extend) anchor = next;

    const start = next;
    while (true) {
        const boundary = wordBoundary(buffer, previous, next, kind) and
            (next.col == buffer.lineLen(next.row) or classAt(buffer, next) != .space);
        if (boundary) {
            if (Pos.eql(next, start)) {
                if (!extend) anchor = next;
            } else {
                break;
            }
        }
        previous = next;
        next = buffer.posForward(next) orelse break;
    }
    return .{ .anchor = anchor, .head = previous };
}

test "selWordForward short-word traversal separates punctuation and indentation at newline boundaries" {
    var buffer = try Buffer.init(std.testing.allocator);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    var current: Selection = .{};

    const expected = [_][]const u8{
        "pub ", "const ", "Mode ", "= ",   "enum ",  "{",
        "    ", "normal", ",",     "    ", "insert", ",",
        "    ", "select", ",",     "    ", "goto",   ", ",
        "// ",
    };
    for (expected) |word| {
        const next = selWordForward(&buffer, current, false, .short);
        try std.testing.expect(next != null);
        current = next.?;
        const selected = try buffer.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(selected);
        try std.testing.expectEqualStrings(word, selected);
    }
}

test "selWordForward long-word traversal separates punctuation and indentation at newline boundaries" {
    var buffer = try Buffer.init(std.testing.allocator);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    var current: Selection = .{};

    const expected = [_][]const u8{ "pub ", "const ", "Mode ", "= ", "enum ", "{", "    ", "normal,", "    ", "insert,", "    ", "select,", "    ", "goto, ", "// ", "minor" };
    for (expected) |word| {
        const next = selWordForward(&buffer, current, false, .long);
        try std.testing.expect(next != null);
        current = next.?;
        const selected = try buffer.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(selected);
        try std.testing.expectEqualStrings(word, selected);
    }
}

test "selWordForward short words include trailing whitespace" {
    var buffer = try Buffer.init(std.testing.allocator);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "pub const Mode = enum {");
    var current: Selection = .{};

    const expected = [_][]const u8{ "pub ", "const ", "Mode ", "= ", "enum " };
    for (expected) |word| {
        const next = selWordForward(&buffer, current, false, .short);
        try std.testing.expect(next != null);
        current = next.?;
        const selected = try buffer.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(selected);
        try std.testing.expectEqualStrings(word, selected);
    }
}

/// Calculate one e/E selection toward the next short/long word end.
/// Skip initial line ends; when already at a word end, advance through following
/// whitespace toward the next word end. With extend, retain current.anchor;
/// otherwise calculate a fresh anchor. Return null when traversal cannot proceed.
pub fn selWordEnd(buffer: *const Buffer, current: Selection, extend: bool, kind: WordKind) ?Selection {
    var previous = current.head;
    var next = buffer.posForward(previous) orelse return null;
    var anchor = if (extend) current.anchor else previous;

    while (isNewline(buffer, next)) {
        previous = next;
        next = buffer.posForward(next) orelse return null;
        if (!extend) anchor = next;
    }
    if (isNewline(buffer, previous) and !extend) anchor = next;

    const start = next;
    while (true) {
        const boundary = wordBoundary(buffer, previous, next, kind) and
            (classAt(buffer, previous) != .space or isNewline(buffer, previous) or isNewline(buffer, next));
        if (boundary) {
            if (Pos.eql(next, start)) {
                // At a word end, leave the old endpoint behind and select
                // the following whitespace through the next word's end.
                if (!extend) anchor = next;
            } else {
                break;
            }
        }
        previous = next;
        next = buffer.posForward(next) orelse break;
    }
    return .{ .anchor = anchor, .head = previous };
}

test "selWordEnd includes the starting byte and skips initial blank lines" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "alpha\n\n    beta ");
    var current: Selection = .{ .anchor = .{ .col = 2 }, .head = .{ .col = 2 } };
    const expected = [_][]const u8{ "pha", "    beta" };
    for (expected) |word| {
        const next = selWordEnd(&buf, current, false, .short);
        try std.testing.expect(next != null);
        current = next.?;
        const result_text = try buf.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(result_text);
        try std.testing.expectEqualStrings(word, result_text);
    }
}

test "selWordEnd long words preserve punctuation and newline boundaries" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    var current: Selection = .{};
    const expected = [_][]const u8{ "pub", " const", " Mode", " =", " enum", " {", "    normal,", "    insert,", "    select,", "    goto,", " //", " minor" };
    for (expected) |word| {
        const next = selWordEnd(&buf, current, false, .long);
        try std.testing.expect(next != null);
        current = next.?;
        const result_text = try buf.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(result_text);
        try std.testing.expectEqualStrings(word, result_text);
    }
}

test "selWordEnd short words select successive word ends" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor mode ");
    var current: Selection = .{};
    const expected = [_][]const u8{
        "pub",        " const", " Mode",      " =",     " enum",      " {",
        "    normal", ",",      "    insert", ",",      "    select", ",",
        "    goto",   ",",      " //",        " minor", " mode",
    };
    for (expected) |word| {
        const next = selWordEnd(&buf, current, false, .short);
        try std.testing.expect(next != null);
        current = next.?;
        const result_text = try buf.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(result_text);
        try std.testing.expectEqualStrings(word, result_text);
    }
}

/// Calculate one b/B selection toward the previous short/long word start.
/// Cross initial line ends and stop at subsequent word/newline boundaries.
/// With extend, retain current.anchor; otherwise calculate a fresh anchor,
/// excluding the old endpoint when it belongs to the range being left.
/// Return null when traversal cannot proceed toward the buffer start.
pub fn selWordBackward(buffer: *const Buffer, current: Selection, extend: bool, kind: WordKind) ?Selection {
    var previous = current.head;
    var next = buffer.posBackward(previous) orelse return null;
    var anchor = if (extend) current.anchor else previous;

    // Cross initial newlines without including them in the new selection.
    while (isNewline(buffer, next)) {
        previous = next;
        next = buffer.posBackward(next) orelse return null;
        if (!extend) anchor = next;
    }
    if (isNewline(buffer, previous) and !extend) anchor = next;

    const start = next;
    while (true) {
        const boundary = wordBoundary(buffer, previous, next, kind) and
            (classAt(buffer, previous) != .space or isNewline(buffer, previous) or isNewline(buffer, next));
        if (boundary) {
            if (Pos.eql(next, start)) {
                // The old cursor belongs to the selection we just left.
                if (!extend) anchor = next;
            } else {
                break;
            }
        }
        previous = next;
        next = buffer.posBackward(next) orelse break;
    }
    return .{ .anchor = anchor, .head = previous };
}

test "selWordBackward short words separate indentation and punctuation" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    var current: Selection = .{ .anchor = .{ .row = 4, .col = 8 }, .head = .{ .row = 4, .col = 8 } };
    const expected = [_][]const u8{
        "goto",   "    ", ",",     "select", "    ", ",",
        "insert", "    ", ",",     "normal", "    ", "{",
        "enum ",  "= ",   "Mode ", "const ", "pub ",
    };
    for (expected) |word| {
        const next = selWordBackward(&buf, current, false, .short);
        try std.testing.expect(next != null);
        current = next.?;
        const result_text = try buf.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(result_text);
        try std.testing.expectEqualStrings(word, result_text);
    }
    try std.testing.expect(selWordBackward(&buf, current, false, .short) == null);
}

test "selWordBackward long words group punctuation and preserve newline boundaries" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    var current: Selection = .{ .anchor = .{ .row = 4, .col = 8 }, .head = .{ .row = 4, .col = 8 } };
    const expected = [_][]const u8{
        "goto,", "    ", "select,", "    ",   "insert,", "    ", "normal,", "    ", "{",
        "enum ", "= ",   "Mode ",   "const ", "pub ",
    };
    for (expected) |word| {
        const next = selWordBackward(&buf, current, false, .long);
        try std.testing.expect(next != null);
        current = next.?;
        const result_text = try buf.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(result_text);
        try std.testing.expectEqualStrings(word, result_text);
    }
    try std.testing.expect(selWordBackward(&buf, current, false, .long) == null);
}

test "selWordBackward short words include cursor and skip initial blank lines" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "alpha\n\n    beta");
    var current: Selection = .{ .anchor = .{ .row = 2, .col = 6 }, .head = .{ .row = 2, .col = 6 } };
    const expected = [_][]const u8{ "bet", "    ", "alpha" };
    for (expected) |word| {
        const next = selWordBackward(&buf, current, false, .short);
        try std.testing.expect(next != null);
        current = next.?;
        const result_text = try buf.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(result_text);
        try std.testing.expectEqualStrings(word, result_text);
    }
}

test "selWordBackward long words include cursor and skip initial blank lines" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "alpha\n\n    beta");
    var current: Selection = .{ .anchor = .{ .row = 2, .col = 6 }, .head = .{ .row = 2, .col = 6 } };
    const expected = [_][]const u8{ "bet", "    ", "alpha" };
    for (expected) |word| {
        const next = selWordBackward(&buf, current, false, .long);
        try std.testing.expect(next != null);
        current = next.?;
        const result_text = try buf.copyRange(current.min(), current.max(), std.testing.allocator);
        defer std.testing.allocator.free(result_text);
        try std.testing.expectEqualStrings(word, result_text);
    }
}

/// Expand the selected rows to whole-line bounds, returning a forward selection.
/// If the anchor already starts the earliest selected row and the head-side
/// bound reaches the last selected line end, include one more row when available.
/// The returned head is the final selected row's line end (possibly EOF).
pub fn selLineOnce(buffer: *const Buffer, current: Selection) Selection {
    const lo = current.min();
    var hi = current.max();
    const full_line = current.anchor.col == 0 and
        lo.row == current.anchor.row and
        hi.col >= buffer.lineLen(hi.row);
    if (full_line and hi.row + 1 < buffer.lineCount()) {
        hi.row += 1;
    }
    return .{
        .anchor = .{ .row = lo.row, .col = 0 },
        .head = .{ .row = hi.row, .col = buffer.lineLen(hi.row) },
    };
}

/// Expand the current selection to the bounds of its earliest and latest rows.
/// Preserve anchor/head direction while covering column zero of the earliest row
/// through the latest row's line end, including its implicit newline boundary or EOF.
/// Does not add another row when already at line bounds or modify editor state.
pub fn selExtendToLineBounds(buffer: *const Buffer, current: Selection) Selection {
    const reversed = Pos.lessThan(current.head, current.anchor);
    const lo = current.min();
    const hi = current.max();
    var sel = Selection{
        .anchor = .{ .row = lo.row, .col = 0 },
        .head = .{ .row = hi.row, .col = buffer.lineLen(hi.row) },
    };
    if (reversed) std.mem.swap(Pos, &sel.anchor, &sel.head);
    return sel;
}

test "selExtendToLineBounds preserves direction and is idempotent" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "Hello from Calliope!\nThis is cool!\nLike really cool!\nYay!");
    for ([_]bool{ false, true }) |reversed| {
        var current: Selection = .{ .anchor = .{ .row = 1, .col = 3 }, .head = .{ .row = 2, .col = 7 } };
        var expected: Selection = .{ .anchor = .{ .row = 1 }, .head = .{ .row = 2, .col = 17 } };
        if (reversed) {
            std.mem.swap(Pos, &current.anchor, &current.head);
            std.mem.swap(Pos, &expected.anchor, &expected.head);
        }
        const result = selExtendToLineBounds(&buffer, current);
        try std.testing.expectEqualDeep(expected, result);
        const selected = try buffer.copyRange(result.min(), result.max(), alloc);
        defer alloc.free(selected);
        try std.testing.expectEqualStrings("This is cool!\nLike really cool!\n", selected);
        try std.testing.expectEqualDeep(result, selExtendToLineBounds(&buffer, result));
    }
}

/// Shrink a multiline selection inward to line bounds, preserving its direction.
/// Exclude a partially selected first row and a partially selected last row;
/// retain edges already at column zero or their line-end boundary. If trimming
/// leaves only a partial final row, collapse to column zero of that row.
/// Single-row selections are unchanged. Only calculates a selection; the caller
/// applies it and decides whether to update status or the preferred column.
pub fn selShrinkToLineBounds(buffer: *const Buffer, current: Selection) Selection {
    // if current selection is only on one line do nothing and return selection unchanged
    if (current.anchor.row == current.head.row) return current;
    const reversed = Pos.lessThan(current.head, current.anchor);
    var lo = current.min();
    var hi = current.max();
    if (lo.col != 0 and lo.row + 1 < buffer.lineCount()) {
        lo.row += 1;
        lo.col = 0;
    }
    if (lo.row == hi.row and hi.col < buffer.lineLen(hi.row)) {
        hi.col = 0;
    } else if (hi.col < buffer.lineLen(hi.row) and hi.row - 1 >= 0) {
        hi.row -= 1;
        hi.col = buffer.lineLen(hi.row);
    }
    if (reversed) std.mem.swap(Pos, &lo, &hi);
    return .{ .anchor = lo, .head = hi };
}

test "shrinking to line bounds only removes partially selected edge lines" {
    const cases = .{
        .{ Pos{ .row = 0, .col = 2 }, Pos{ .row = 2, .col = 5 }, Pos{ .row = 1, .col = 0 }, Pos{ .row = 2, .col = 5 }, "beta\ngamma\n" },
        .{ Pos{ .row = 0, .col = 0 }, Pos{ .row = 2, .col = 2 }, Pos{ .row = 0, .col = 0 }, Pos{ .row = 1, .col = 4 }, "alpha\nbeta\n" },
        .{ Pos{ .row = 0, .col = 0 }, Pos{ .row = 2, .col = 5 }, Pos{ .row = 0, .col = 0 }, Pos{ .row = 2, .col = 5 }, "alpha\nbeta\ngamma\n" },
        .{ Pos{ .row = 0, .col = 2 }, Pos{ .row = 2, .col = 2 }, Pos{ .row = 1, .col = 0 }, Pos{ .row = 1, .col = 4 }, "beta\n" },
    };
    inline for (cases) |case| {
        for ([_]bool{ false, true }) |reversed| {
            var buf = try Buffer.init(std.testing.allocator);
            defer buf.deinit();
            _ = try buf.insertText(.{}, "alpha\nbeta\ngamma\ndelta");
            var current: Selection = .{ .anchor = case[0], .head = case[1] };
            var expected: Selection = .{ .anchor = case[2], .head = case[3] };
            if (reversed) {
                std.mem.swap(Pos, &current.anchor, &current.head);
                std.mem.swap(Pos, &expected.anchor, &expected.head);
            }
            const result = selShrinkToLineBounds(&buf, current);
            const result_text = try buf.copyRange(result.min(), result.max(), std.testing.allocator);
            defer std.testing.allocator.free(result_text);
            try std.testing.expectEqualStrings(case[4], result_text);
            try std.testing.expectEqualDeep(expected, result);
        }
    }
}

test "shrinking to line bounds leaves single-line selections unchanged" {
    for ([_]bool{ false, true }) |reversed| {
        var buf = try Buffer.init(std.testing.allocator);
        defer buf.deinit();
        _ = try buf.insertText(.{}, "alpha\nbeta\ngamma\ndelta");
        var current: Selection = .{ .anchor = .{ .row = 1, .col = 1 }, .head = .{ .row = 1, .col = 2 } };
        if (reversed) std.mem.swap(Pos, &current.anchor, &current.head);
        const expected = current;
        const result = selShrinkToLineBounds(&buf, current);
        const result_text = try buf.copyRange(result.min(), result.max(), std.testing.allocator);
        defer std.testing.allocator.free(result_text);
        try std.testing.expectEqualDeep(expected, result);
        try std.testing.expectEqualStrings("et", result_text);
    }
}

test "shrinking to line bounds behaves correctly when partially selected only two lines" {
    for ([_]bool{ false, true }) |reversed| {
        var buf = try Buffer.init(std.testing.allocator);
        defer buf.deinit();
        _ = try buf.insertText(.{}, "alpha\nbeta\ngamma\ndelta");
        var current: Selection = .{ .anchor = .{ .row = 1, .col = 1 }, .head = .{ .row = 2, .col = 3 } };
        if (reversed) std.mem.swap(Pos, &current.anchor, &current.head);
        const expected_pos = Pos{ .col = 0, .row = 2 };
        const expected_sel = Selection{ .anchor = expected_pos, .head = expected_pos };
        const result = selShrinkToLineBounds(&buf, current);
        const result_text = try buf.copyRange(result.min(), result.max(), std.testing.allocator);
        defer std.testing.allocator.free(result_text);
        try std.testing.expectEqualDeep(expected_sel, result);
        try std.testing.expectEqualStrings("g", result_text);
    }
}

/// Find the first non-space byte in a line, or return zero for an all-space line.
pub fn firstNonBlank(buffer: *const Buffer, row: usize) usize {
    const l = buffer.line(row);
    for (l, 0..) |ch, i| {
        if (ch != ' ') return i;
    }
    return 0;
}
