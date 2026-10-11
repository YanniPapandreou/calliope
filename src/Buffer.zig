//! A text buffer: the in-memory representation of the file being edited.
//!
//! The buffer stores the text as a list of lines. Every line is a growable
//! array of bytes. Between every pair of lines there is an *implicit*
//! newline: position `(row, line_len)` addresses that newline character.
//! This makes deleting across line boundaries fall out naturally.

// ---------------------------------------------------------------------------
// Imports and module alias
// ---------------------------------------------------------------------------

/// Standard library collections, allocation, and file I/O.
const std = @import("std");

/// The text buffer state and operations defined by this module.
const Buffer = @This();

// ---------------------------------------------------------------------------
// Positions and line storage
// ---------------------------------------------------------------------------

/// A position in the buffer. `col` may be equal to the line length, in
/// which case it addresses the implicit newline at the end of the line.
pub const Pos = struct {
    /// Zero-based line index.
    row: usize = 0,
    /// Zero-based byte column, including the implicit newline position.
    col: usize = 0,

    /// Compare positions in buffer order, first by row and then by column.
    pub fn lessThan(a: Pos, b: Pos) bool {
        if (a.row != b.row) return a.row < b.row;
        return a.col < b.col;
    }

    /// Report whether both row and column are equal.
    pub fn eql(a: Pos, b: Pos) bool {
        return a.row == b.row and a.col == b.col;
    }
};

/// A growable byte array containing one line without its implicit newline.
pub const Line = std.ArrayList(u8);

// ---------------------------------------------------------------------------
// Buffer state
// ---------------------------------------------------------------------------

/// Allocator for line storage and the owned file path.
alloc: std.mem.Allocator,
/// Stored lines, with implicit newlines between adjacent entries.
lines: std.ArrayList(Line),
/// The file this buffer was loaded from (owned by the buffer), if any.
path: ?[]const u8,
/// Set whenever the buffer differs from what is on disk.
modified: bool,

// ---------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------

/// Create a buffer containing one empty line with no file path or modifications.
pub fn init(alloc: std.mem.Allocator) !Buffer {
    var lines: std.ArrayList(Line) = .empty;
    try lines.append(alloc, .empty);
    return .{
        .alloc = alloc,
        .lines = lines,
        .path = null,
        .modified = false,
    };
}

/// Release all lines and the owned file path.
pub fn deinit(self: *Buffer) void {
    for (self.lines.items) |*l| l.deinit(self.alloc);
    self.lines.deinit(self.alloc);
    if (self.path) |p| self.alloc.free(p);
    self.* = undefined;
}

// ---------------------------------------------------------------------------
// Line access and position bounds
// ---------------------------------------------------------------------------

/// Return the number of stored lines, including an empty EOF line after a final newline.
pub fn lineCount(self: *const Buffer) usize {
    return self.lines.items.len;
}

/// Number of file lines, excluding the empty EOF position after a final newline.
pub fn fileLineCount(self: *const Buffer) usize {
    const count = self.lineCount();
    return if (count > 1 and self.lineLen(count - 1) == 0) count - 1 else count;
}

/// The bytes of one line, without its trailing newline.
pub fn line(self: *const Buffer, row: usize) []const u8 {
    return self.lines.items[row].items;
}

/// Return the byte length of a line, excluding its implicit newline.
pub fn lineLen(self: *const Buffer, row: usize) usize {
    return self.line(row).len;
}

/// Clamp a position so it addresses at most the implicit newline of a
/// valid row.
pub fn clamp(self: *const Buffer, pos: Pos) Pos {
    const row = @min(pos.row, self.lineCount() - 1);
    return .{ .row = row, .col = @min(pos.col, self.lineLen(row)) };
}

// ---------------------------------------------------------------------------
// Character/byte/grapheme access
// ---------------------------------------------------------------------------

// TODO: when allowing unicode maybe rename this or refactor?
/// Read a byte or implicit newline at a valid position.
/// The final line-end position is EOF, so it returns null.
pub fn byteAt(self: *const Buffer, pos: Pos) ?u8 {
    if (pos.row >= self.lineCount()) return null;
    const text = self.line(pos.row);
    if (pos.col < text.len) return text[pos.col];
    if (pos.col == text.len and pos.row + 1 < self.lineCount()) return '\n';
    return null;
}

// ---------------------------------------------------------------------------
// File access
// ---------------------------------------------------------------------------

/// Replace the file path with a buffer-owned copy of `path`.
pub fn setPath(self: *Buffer, path: []const u8) !void {
    const owned = try self.alloc.dupe(u8, path);
    if (self.path) |p| self.alloc.free(p);
    self.path = owned;
}

/// Replace the buffer contents with the contents of the file at `path`.
/// Tabs are expanded to spaces to keep the rendering code simple.
pub fn loadFile(self: *Buffer, io: std.Io, path: []const u8) !void {
    const text = try std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        self.alloc,
        .limited(100 * 1024 * 1024),
    );
    defer self.alloc.free(text);

    // Throw away the old contents.
    for (self.lines.items) |*l| l.deinit(self.alloc);
    self.lines.clearRetainingCapacity();

    var it = std.mem.splitScalar(u8, text, '\n');
    // splitScalar yields a trailing empty entry for a final newline;
    // that conveniently models "the file ends with a newline".
    while (it.next()) |raw| {
        const trimmed = std.mem.trimEnd(u8, raw, "\r");
        var l: Line = .empty;
        errdefer l.deinit(self.alloc);
        for (trimmed) |ch| {
            if (ch == '\t') {
                // Cheat: expand tabs so one byte == one screen column.
                const width = 4 - (l.items.len % 4);
                try l.appendNTimes(self.alloc, ' ', width);
            } else {
                try l.append(self.alloc, ch);
            }
        }
        try self.lines.append(self.alloc, l);
    }
    if (self.lines.items.len == 0) {
        try self.lines.append(self.alloc, .empty);
    }

    if (self.path) |p| self.alloc.free(p);
    self.path = try self.alloc.dupe(u8, path);
    self.modified = false;
}

/// Write the buffer to `self.path`. Returns the number of bytes written.
pub fn save(self: *Buffer, io: std.Io) !usize {
    const path = self.path orelse return error.NoFileName;

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(self.alloc);
    for (self.lines.items, 0..) |l, row| {
        if (row > 0) try text.append(self.alloc, '\n');
        try text.appendSlice(self.alloc, l.items);
    }

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = text.items,
    });
    self.modified = false;
    return text.items.len;
}

test "loading and saving preserves trailing newline positions and file contents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const file_path = try std.fs.path.join(std.testing.allocator, &.{ path, "sample" });
    defer std.testing.allocator.free(file_path);

    for ([_][]const u8{ "}", "}\n", "}\n\n", "" }) |original| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sample", .data = original });
        var buf = try Buffer.init(std.testing.allocator);
        defer buf.deinit();
        try buf.loadFile(std.testing.io, file_path);
        try std.testing.expectEqual(1 + std.mem.count(u8, original, "\n"), buf.lineCount());
        if (std.mem.endsWith(u8, original, "\n")) {
            try std.testing.expectEqualStrings("", buf.line(buf.lineCount() - 1));
        }
        try std.testing.expectEqual(original.len, try buf.save(std.testing.io));
        const saved = try tmp.dir.readFileAlloc(std.testing.io, "sample", std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(saved);
        try std.testing.expectEqualStrings(original, saved);
    }
}

// ---------------------------------------------------------------------------
// Movement
// ---------------------------------------------------------------------------

/// Return the next byte position across line boundaries, or null at buffer end.
pub fn posForward(self: *const Buffer, pos: Pos) ?Pos {
    if (pos.col < self.lineLen(pos.row)) {
        return .{ .row = pos.row, .col = pos.col + 1 };
    }
    if (pos.row + 1 < self.lineCount()) {
        return .{ .row = pos.row + 1, .col = 0 };
    }
    return null;
}

/// Return the next position, retaining `pos` when already at buffer end.
pub fn posForwardOrEnd(self: *const Buffer, pos: Pos) Pos {
    return self.posForward(pos) orelse pos;
}

/// Return the previous byte position across line boundaries, or null at buffer start.
pub fn posBackward(self: *const Buffer, pos: Pos) ?Pos {
    if (pos.col > 0) return .{ .row = pos.row, .col = pos.col - 1 };
    if (pos.row > 0) {
        return .{ .row = pos.row - 1, .col = self.lineLen(pos.row - 1) };
    }
    return null;
}

// ---------------------------------------------------------------------------
// Text insertion
// ---------------------------------------------------------------------------

/// Insert `text` (no newlines allowed) at `pos`.
pub fn insertSlice(self: *Buffer, pos: Pos, text: []const u8) !void {
    std.debug.assert(std.mem.indexOfScalar(u8, text, '\n') == null);
    try self.lines.items[pos.row].insertSlice(self.alloc, pos.col, text);
    self.modified = true;
}

/// Split the line at `pos` in two, as if a newline was typed.
pub fn splitLine(self: *Buffer, pos: Pos) !void {
    const l = &self.lines.items[pos.row];
    var rest: Line = .empty;
    errdefer rest.deinit(self.alloc);
    try rest.appendSlice(self.alloc, l.items[pos.col..]);
    try self.lines.insert(self.alloc, pos.row + 1, rest);
    // Careful: `insert` may move the lines in memory, so re-index.
    self.lines.items[pos.row].shrinkRetainingCapacity(pos.col);
    self.modified = true;
}

/// Insert text that may contain newlines at `pos`. Returns the position
/// just after the inserted text.
pub fn insertText(self: *Buffer, pos: Pos, text: []const u8) !Pos {
    var cur = self.clamp(pos);
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |chunk| {
        if (!first) {
            try self.splitLine(cur);
            cur = .{ .row = cur.row + 1, .col = 0 };
        }
        first = false;
        try self.insertSlice(cur, chunk);
        cur.col += chunk.len;
    }
    self.modified = true;
    return cur;
}

// ---------------------------------------------------------------------------
// Text replacement
// ---------------------------------------------------------------------------

/// Replace text at `pos` by `text`.
pub fn replaceText(self: *Buffer, pos: Pos, text: u8) void {
    const clamped = self.clamp(pos);
    // assert we got a valid position
    std.debug.assert(clamped.eql(pos));
    self.lines.items[pos.row].items[pos.col] = text;
}

// ---------------------------------------------------------------------------
// Range deletion
// ---------------------------------------------------------------------------

/// Delete the inclusive range [start, end]. A position with
/// `col == lineLen(row)` addresses the newline at the end of that row, so
/// deleting it joins two lines.
pub fn deleteRange(self: *Buffer, a: Pos, b: Pos) !void {
    var start = self.clamp(a);
    var end = self.clamp(b);
    if (Pos.lessThan(end, start)) std.mem.swap(Pos, &start, &end);
    self.modified = true;

    // Simple case: the range stays inside one line and does not touch
    // the newline.
    if (start.row == end.row and end.col < self.lineLen(end.row)) {
        try self.lines.items[start.row].replaceRange(
            self.alloc,
            start.col,
            end.col + 1 - start.col,
            &.{},
        );
        return;
    }

    // The range ends either on the newline of `end.row` (the tail we keep
    // comes from the *next* line) or inside `end.row`.
    var tail: Line = .empty;
    defer tail.deinit(self.alloc);
    var last_deleted_row = end.row;
    if (end.col >= self.lineLen(end.row)) {
        if (end.row + 1 < self.lineCount()) {
            last_deleted_row = end.row + 1;
            try tail.appendSlice(self.alloc, self.line(end.row + 1));
        }
    } else {
        try tail.appendSlice(self.alloc, self.line(end.row)[end.col + 1 ..]);
    }

    // Keep everything before the range, then append the tail.
    self.lines.items[start.row].shrinkRetainingCapacity(start.col);
    try self.lines.items[start.row].appendSlice(self.alloc, tail.items);

    // Remove the fully-consumed rows.
    var row = last_deleted_row;
    while (row > start.row) : (row -= 1) {
        var removed = self.lines.orderedRemove(row);
        removed.deinit(self.alloc);
    }
}

test "deleteRange within a line" {
    var buf: Buffer = try .init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "hello world");
    try buf.deleteRange(.{ .col = 5 }, .{ .col = 10 });
    try std.testing.expectEqualStrings("hello", buf.line(0));
}

test "deleting the newline joins lines" {
    var buf: Buffer = try .init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "one\ntwo");
    try buf.deleteRange(.{ .col = 3 }, .{ .col = 3 });
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("onetwo", buf.line(0));
}

test "deleteRange across lines" {
    var buf: Buffer = try .init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "alpha\nbeta\ngamma");
    try buf.deleteRange(.{ .row = 0, .col = 2 }, .{ .row = 2, .col = 1 });
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("almma", buf.line(0));
}

test "delete a whole line including its newline" {
    var buf: Buffer = try .init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "one\ntwo\nthree");
    // x on line 1 selects (1,0) ..= (1,3): "two" plus its newline
    try buf.deleteRange(.{ .row = 1, .col = 0 }, .{ .row = 1, .col = 3 });
    try std.testing.expectEqual(2, buf.lineCount());
    try std.testing.expectEqualStrings("one", buf.line(0));
    try std.testing.expectEqualStrings("three", buf.line(1));
}

// ---------------------------------------------------------------------------
// Range copying
// ---------------------------------------------------------------------------

/// Copy the inclusive range [start, end] into a newly allocated string.
/// Newlines are included where the range crosses line ends.
/// The caller owns the returned slice and must free it with `alloc`.
pub fn copyRange(self: *const Buffer, a: Pos, b: Pos, alloc: std.mem.Allocator) ![]u8 {
    var start = self.clamp(a);
    var end = self.clamp(b);
    if (Pos.lessThan(end, start)) std.mem.swap(Pos, &start, &end);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var row = start.row;
    while (row <= end.row) : (row += 1) {
        const l = self.line(row);
        const from = if (row == start.row) start.col else 0;
        const to = if (row == end.row) @min(end.col + 1, l.len) else l.len;
        if (from < to) try out.appendSlice(alloc, l[from..to]);
        const newline_included = row < end.row or end.col >= l.len;
        if (newline_included) try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

test "copyRange round trips through insertText" {
    var buf: Buffer = try .init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "one\ntwo\nthree");
    const text = try buf.copyRange(.{ .row = 0, .col = 1 }, .{ .row = 1, .col = 1 }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("ne\ntw", text);
}
