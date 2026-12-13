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

const Pos = @import("Pos.zig");

/// The text buffer state and operations defined by this module.
const Buffer = @This();

// ---------------------------------------------------------------------------
// Line storage
// ---------------------------------------------------------------------------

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

/// Check whether a position is a valid boundary, including line ends and EOF.
pub fn isValidPos(self: *const Buffer, pos: Pos) bool {
    if (pos.row >= self.lineCount()) return false;
    return pos.col <= self.lineLen(pos.row);
}

test "isValidPos accepts text boundaries and rejects out of bounds positions" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();

    try std.testing.expect(buf.isValidPos(.{}));

    const text = "hello";
    _ = try buf.insertText(.{}, text);

    for (0..text.len + 1) |i| {
        try std.testing.expect(buf.isValidPos(.{ .col = i }));
    }
    try std.testing.expect(!buf.isValidPos(.{ .col = text.len + 1 }));
    try std.testing.expect(!buf.isValidPos(.{ .row = 1 }));
}

/// Validate a half-open edit range. Equal endpoints allow insertion.
pub fn validateRange(self: *const Buffer, start: Pos, end: Pos) !void {
    if (!self.isValidPos(start) or !self.isValidPos(end)) {
        return error.InvalidRange;
    }

    if (end.lessThan(start)) {
        return error.InvalidRange;
    }
}

test "validateRange accepts ordered boundaries and rejects invalid ranges" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();

    const text = "hello";
    _ = try buf.insertText(.{}, text);

    try buf.validateRange(.{ .col = 1 }, .{ .col = 4 });
    try buf.validateRange(.{ .col = text.len }, .{ .col = text.len });

    try std.testing.expectError(
        error.InvalidRange,
        buf.validateRange(.{ .col = 4 }, .{ .col = 1 }),
    );
    try std.testing.expectError(
        error.InvalidRange,
        buf.validateRange(.{}, .{ .col = text.len + 1 }),
    );
    try std.testing.expectError(
        error.InvalidRange,
        buf.validateRange(.{ .row = 1 }, .{ .row = 1 }),
    );
}

test "validateRange works for multiline text" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "one\ntwo");

    try buf.validateRange(.{ .col = 3 }, .{ .row = 1 });
    try buf.validateRange(.{}, .{ .row = 1, .col = 3 });
    try buf.validateRange(.{ .row = 1, .col = 3 }, .{ .row = 1, .col = 3 });
    try std.testing.expectError(
        error.InvalidRange,
        buf.validateRange(.{ .row = 1 }, .{ .col = 3 }),
    );
    try std.testing.expectError(
        error.InvalidRange,
        buf.validateRange(.{ .col = 4 }, .{ .row = 1 }),
    );
}

// ---------------------------------------------------------------------------
// Cloning and staged publication
// ---------------------------------------------------------------------------

/// Deep-copy text storage and modified state, without copying the file path.
pub fn cloneText(self: *const Buffer) !Buffer {
    var cloned = try Buffer.init(self.alloc);
    errdefer cloned.deinit();

    // Discard Buffer.init's single empty line; retain its outer-list capacity.
    cloned.lines.clearRetainingCapacity();
    try cloned.lines.ensureUnusedCapacity(self.alloc, self.lines.items.len);

    for (self.lines.items) |source_line| {
        var copied_line: Line = .empty;
        errdefer copied_line.deinit(self.alloc);

        try copied_line.appendSlice(self.alloc, source_line.items);
        cloned.lines.appendAssumeCapacity(copied_line);
    }

    cloned.modified = self.modified;
    return cloned;
}

/// Exchange text storage and modified state while preserving both file paths.
pub fn swapText(self: *Buffer, other: *Buffer) void {
    std.mem.swap(std.ArrayList(Line), &self.lines, &other.lines);
    std.mem.swap(bool, &self.modified, &other.modified);
}

test "cloneText duplicates text without copying path" {
    var original = try Buffer.init(std.testing.allocator);
    defer original.deinit();

    _ = try original.insertText(.{}, "one\ntwo");
    try original.setPath("original.txt");
    original.modified = false;

    var cloned = try original.cloneText();
    defer cloned.deinit();

    try std.testing.expectEqual(@as(usize, 2), cloned.lineCount());
    try std.testing.expectEqualStrings("one", cloned.line(0));
    try std.testing.expectEqualStrings("two", cloned.line(1));
    try std.testing.expect(cloned.path == null);
    try std.testing.expect(!cloned.modified);

    // This verifies the clone owns distinct per-line storage.
    try std.testing.expect(
        original.lines.items[0].items.ptr != cloned.lines.items[0].items.ptr,
    );
    try std.testing.expect(
        original.lines.items[1].items.ptr != cloned.lines.items[1].items.ptr,
    );
}

test "swapText exchanges text and modified state but preserves paths" {
    var live = try Buffer.init(std.testing.allocator);
    defer live.deinit();
    _ = try live.insertText(.{}, "live text");
    try live.setPath("live.txt");
    live.modified = false;

    var staged = try Buffer.init(std.testing.allocator);
    defer staged.deinit();
    _ = try staged.insertText(.{}, "staged\ntext");
    try staged.setPath("staged.txt");
    staged.modified = true;

    live.swapText(&staged);

    try std.testing.expectEqual(@as(usize, 2), live.lineCount());
    try std.testing.expectEqualStrings("staged", live.line(0));
    try std.testing.expectEqualStrings("text", live.line(1));
    try std.testing.expectEqualStrings("live.txt", live.path.?);
    try std.testing.expect(live.modified);

    try std.testing.expectEqual(@as(usize, 1), staged.lineCount());
    try std.testing.expectEqualStrings("live text", staged.line(0));
    try std.testing.expectEqualStrings("staged.txt", staged.path.?);
    try std.testing.expect(!staged.modified);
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

    var temp_lines: std.ArrayList(Line) = .empty;
    defer {
        for (temp_lines.items) |*l| l.deinit(self.alloc);
        temp_lines.deinit(self.alloc);
    }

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
        try temp_lines.append(self.alloc, l);
    }
    if (temp_lines.items.len == 0) {
        try temp_lines.append(self.alloc, .empty);
    }

    var temp_path: ?[]const u8 = try self.alloc.dupe(u8, path);
    defer if (temp_path) |p| self.alloc.free(p);

    std.mem.swap(std.ArrayList(Line), &self.lines, &temp_lines);
    std.mem.swap(?[]const u8, &self.path, &temp_path);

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

test "loadFile preserves text path and dirty state at every allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const file_path = try std.fs.path.join(std.testing.allocator, &.{ directory, "new-file" });
    defer std.testing.allocator.free(file_path);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "new-file",
        .data = "a\tb\r\n\tsecond\n\n",
    });

    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = failing.allocator();
        var buf = try Buffer.init(alloc);
        defer buf.deinit();
        _ = try buf.insertText(.{}, "original\ndocument");
        try buf.setPath("old-file.txt");
        try std.testing.expect(buf.modified);
        failing.fail_index = failing.alloc_index + offset;

        if (buf.loadFile(std.testing.io, file_path)) |_| {
            const expected_lines = [_][]const u8{ "a   b", "    second", "", "" };
            try std.testing.expectEqual(expected_lines.len, buf.lineCount());
            for (expected_lines, 0..) |expected, row| {
                try std.testing.expectEqualStrings(expected, buf.line(row));
            }
            try std.testing.expectEqualStrings(file_path, buf.path.?);
            try std.testing.expect(!buf.modified);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(@as(usize, 2), buf.lineCount());
            try std.testing.expectEqualStrings("original", buf.line(0));
            try std.testing.expectEqualStrings("document", buf.line(1));
            try std.testing.expectEqualStrings("old-file.txt", buf.path.?);
            try std.testing.expect(buf.modified);
        }
    }
}

test "loadFile preserves the original text, path, and dirty state when loading a nonexistent path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const file_path = try std.fs.path.join(std.testing.allocator, &.{ directory, "non-existent-file.txt" });
    defer std.testing.allocator.free(file_path);

    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "original\ndocument");
    try buf.setPath("old-file.txt");
    buf.modified = false;

    try std.testing.expectError(error.FileNotFound, buf.loadFile(std.testing.io, file_path));
    try std.testing.expectEqual(@as(usize, 2), buf.lineCount());
    try std.testing.expectEqualStrings("original", buf.line(0));
    try std.testing.expectEqualStrings("document", buf.line(1));
    try std.testing.expectEqualStrings("old-file.txt", buf.path.?);
    try std.testing.expect(!buf.modified);
}

test "loadFile safely reloads file when called with current path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const file_path = try std.fs.path.join(std.testing.allocator, &.{ directory, "original-file.txt" });
    defer std.testing.allocator.free(file_path);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "original-file.txt",
        .data = "original\ndocument",
    });
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    try buf.loadFile(std.testing.io, file_path);
    // modified the contents
    _ = try buf.insertText(.{ .row = 1 }, "another line");

    // reload same file path
    try buf.loadFile(std.testing.io, buf.path.?);
    try std.testing.expectEqual(@as(usize, 2), buf.lineCount());
    try std.testing.expectEqualStrings("original", buf.line(0));
    try std.testing.expectEqualStrings("document", buf.line(1));
    try std.testing.expectEqualStrings(file_path, buf.path.?);
    try std.testing.expect(!buf.modified);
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

/// Return the previous byte position, retaining `pos` when already at buffer start.
pub fn posBackwardOrEnd(self: *const Buffer, pos: Pos) Pos {
    return self.posBackward(pos) orelse pos;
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

/// Replace the text in the buffer in the half-open range [start, end) with the
/// the replacement text `text`. Returns the position just after the inserted text.
pub fn replaceRange(self: *Buffer, start: Pos, end: Pos, text: []const u8) !Pos {
    try self.validateRange(start, end);

    if (start.eql(end) and text.len == 0) return start;

    // optimization for single line edits
    if (start.row == end.row and std.mem.indexOfScalar(u8, text, '\n') == null) {
        const orig_line = self.line(start.row);
        var temp_line: Line = .empty;
        defer temp_line.deinit(self.alloc);
        try temp_line.appendSlice(self.alloc, orig_line[0..start.col]);
        try temp_line.appendSlice(self.alloc, text);
        try temp_line.appendSlice(self.alloc, orig_line[end.col..]);
        std.mem.swap(Line, &self.lines.items[start.row], &temp_line);
        self.modified = true;
        return .{ .row = start.row, .col = start.col + text.len };
    }

    const last_row = self.lineCount() - 1;
    const eof_pos: Pos = .{ .col = self.line(last_row).len, .row = last_row };

    const prefix = try self.sliceRange(.{}, start, self.alloc);
    defer self.alloc.free(prefix);
    const suffix = try self.sliceRange(end, eof_pos, self.alloc);
    defer self.alloc.free(suffix);

    var temp_buf = try Buffer.init(self.alloc);
    defer temp_buf.deinit();

    const after_prefix = try temp_buf.insertText(.{}, prefix);
    const after_replacement = try temp_buf.insertText(after_prefix, text);
    _ = try temp_buf.insertText(after_replacement, suffix);

    std.mem.swap(std.ArrayList(Line), &self.lines, &temp_buf.lines);
    self.modified = true;
    return after_replacement;
}

test "replaceRange works for empty replacement in empty buffer" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();
    buf.modified = false;

    const pos = try buf.replaceRange(.{}, .{}, "");
    try std.testing.expectEqualDeep(Pos{}, pos);
    try std.testing.expect(!buf.modified);
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("", buf.line(0));
}

test "replaceRange works for empty replacement at EOF in non-empty buffer" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;

    const pos = try buf.replaceRange(.{ .col = 5 }, .{ .col = 5 }, "");
    try std.testing.expectEqualDeep(Pos{ .col = 5 }, pos);
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("hello", buf.line(0));
    try std.testing.expect(!buf.modified);
}

test "replaceRange errors with error.InvalidRange for invalid equal endpoints with empty replacement" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;

    try std.testing.expectError(
        error.InvalidRange,
        buf.replaceRange(.{ .col = 6 }, .{ .col = 6 }, ""),
    );
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("hello", buf.line(0));
    try std.testing.expect(!buf.modified);
}

test "replaceRange works in simple replacement case" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;

    const pos = try buf.replaceRange(.{ .col = 1 }, .{ .col = 4 }, "XY");
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("hXYo", buf.line(0));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, pos);
    try std.testing.expect(buf.modified);
}

test "replaceRange works in insertion case" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;

    const pos = try buf.replaceRange(.{ .col = 5 }, .{ .col = 5 }, "!");
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("hello!", buf.line(0));
    try std.testing.expectEqualDeep(Pos{ .col = 6 }, pos);
    try std.testing.expect(buf.modified);
}

test "replaceRange works in deletion case" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;

    const pos = try buf.replaceRange(.{ .col = 1 }, .{ .col = 4 }, "");
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("ho", buf.line(0));
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, pos);
    try std.testing.expect(buf.modified);
}

test "replaceRange works in deletion case across newline boundaries" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "one\ntwo");
    buf.modified = false;

    const pos = try buf.replaceRange(.{ .col = 3 }, .{ .row = 1 }, "");
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("onetwo", buf.line(0));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, pos);
    try std.testing.expect(buf.modified);
}

test "replaceRange works in insertion case which adds a new line" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;

    const pos = try buf.replaceRange(.{ .col = 1 }, .{ .col = 4 }, "X\nY");
    try std.testing.expectEqual(2, buf.lineCount());
    try std.testing.expectEqualStrings("hX", buf.line(0));
    try std.testing.expectEqualStrings("Yo", buf.line(1));
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 1 }, pos);
    try std.testing.expect(buf.modified);
}

test "replaceRange can delete entire document" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "one\ntwo\n");
    buf.modified = false;

    const pos = try buf.replaceRange(.{}, .{ .row = 2 }, "");
    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("", buf.line(0));
    try std.testing.expectEqualDeep(Pos{}, pos);
    try std.testing.expect(buf.modified);
}

test "replaceRange gracefully handles allocation failures" {
    var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var buf = try Buffer.init(failing_alloc_state.allocator());
    defer buf.deinit();

    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;

    // this makes the next allocation fail
    failing_alloc_state.fail_index = failing_alloc_state.alloc_index;
    try std.testing.expectError(
        error.OutOfMemory,
        buf.replaceRange(.{ .col = 1 }, .{ .col = 4 }, "X\nY"),
    );

    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("hello", buf.line(0));
    try std.testing.expect(!buf.modified);
}

test "replaceRange preserves buffer state at every allocation failure" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = failing_alloc_state.allocator();
        var buf = try Buffer.init(alloc);
        defer buf.deinit();
        _ = try buf.insertText(.{}, "hello");
        buf.modified = false;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (buf.replaceRange(.{ .col = 1 }, .{ .col = 4 }, "X\nY")) |pos| {
            // Success: pos is the returned Pos
            try std.testing.expectEqual(2, buf.lineCount());
            try std.testing.expectEqualStrings("hX", buf.line(0));
            try std.testing.expectEqualStrings("Yo", buf.line(1));
            try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 1 }, pos);
            try std.testing.expect(buf.modified);
            break;
        } else |err| {
            // Failure: err is the returned error.
            try std.testing.expectEqual(1, buf.lineCount());
            try std.testing.expectEqualStrings("hello", buf.line(0));
            try std.testing.expect(!buf.modified);
            if (err != error.OutOfMemory) return err;
        }
    }
}

test "replaceRange single-line edits preserve buffer state at every allocation failure" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing_alloc_state = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{},
        );
        var buf = try Buffer.init(failing_alloc_state.allocator());
        defer buf.deinit();

        _ = try buf.insertText(.{}, "hello");
        buf.modified = false;
        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (buf.replaceRange(.{ .col = 1 }, .{ .col = 4 }, "XY")) |pos| {
            try std.testing.expectEqual(1, buf.lineCount());
            try std.testing.expectEqualStrings("hXYo", buf.line(0));
            try std.testing.expectEqualDeep(Pos{ .col = 3 }, pos);
            try std.testing.expect(buf.modified);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(1, buf.lineCount());
            try std.testing.expectEqualStrings("hello", buf.line(0));
            try std.testing.expect(!buf.modified);
        }
    }
}

test "replaceRange preserves buffer path" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;
    try buf.setPath("example.txt");

    _ = try buf.replaceRange(.{ .col = 1 }, .{ .col = 4 }, "XY");
    try std.testing.expectEqualStrings("example.txt", buf.path.?);
}

test "replaceRange can replace text borrowed from buffer itself" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;

    // borrow slice containing "ell" from buf.line(0)
    const text = buf.line(0)[1..4];
    const pos = try buf.replaceRange(.{ .col = 5 }, .{ .col = 5 }, text);

    try std.testing.expectEqual(1, buf.lineCount());
    try std.testing.expectEqualStrings("helloell", buf.line(0));
    try std.testing.expectEqualDeep(Pos{ .col = 8 }, pos);
}

// ---------------------------------------------------------------------------
// Range copying
// ---------------------------------------------------------------------------

/// Copy the half-open range [start, end) into a newly allocated string.
/// Newlines are included where the range crosses line ends.
/// The caller owns the returned slice and must free it with `alloc`.
pub fn sliceRange(self: *const Buffer, start: Pos, end: Pos, alloc: std.mem.Allocator) ![]u8 {
    try self.validateRange(start, end);

    if (start.row == end.row) {
        const bytes = self.line(start.row)[start.col..end.col];
        return alloc.dupe(u8, bytes);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var row = start.row;
    while (row <= end.row) : (row += 1) {
        const l = self.line(row);
        if (row == start.row) {
            try out.appendSlice(alloc, l[start.col..]);
        } else if (row == end.row) {
            try out.appendSlice(alloc, l[0..end.col]);
        } else {
            try out.appendSlice(alloc, l);
        }
        if (row < end.row) {
            try out.append(alloc, '\n');
        }
    }
    return out.toOwnedSlice(alloc);
}

test "sliceRange works for ranges on the same row" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "hello");
    buf.modified = false;

    const Range = struct {
        start: usize,
        end: usize,
    };
    const expected_slices = [_][]const u8{ "ell", "hello", "" };
    const ranges = [_]Range{ .{ .start = 1, .end = 4 }, .{ .start = 0, .end = 5 }, .{ .start = 5, .end = 5 } };
    for (expected_slices, ranges) |expected, range| {
        const slice = try buf.sliceRange(.{ .col = range.start }, .{ .col = range.end }, alloc);
        defer alloc.free(slice);
        try std.testing.expectEqualStrings(expected, slice);
    }

    try std.testing.expectError(
        error.InvalidRange,
        buf.sliceRange(.{ .col = 4 }, .{ .col = 1 }, alloc),
    );
    try std.testing.expectError(
        error.InvalidRange,
        buf.sliceRange(.{ .col = 0 }, .{ .col = 6 }, alloc),
    );
    try std.testing.expect(!buf.modified);
    try std.testing.expectEqualStrings("hello", buf.line(0));
}

test "sliceRange works for ranges across multiple rows" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "one\ntwo\nthree");
    buf.modified = false;

    const Range = struct {
        start: Pos,
        end: Pos,
    };
    const expected_slices = [_][]const u8{ "ne\ntwo\nth", "\n", "one\ntwo\nthree" };
    const ranges = [_]Range{
        .{ .start = .{ .col = 1 }, .end = .{ .row = 2, .col = 2 } },
        .{ .start = .{ .col = 3 }, .end = .{ .row = 1 } },
        .{ .start = .{}, .end = .{ .row = 2, .col = 5 } },
    };
    for (expected_slices, ranges) |expected, range| {
        const slice = try buf.sliceRange(range.start, range.end, alloc);
        defer alloc.free(slice);
        try std.testing.expectEqualStrings(expected, slice);
    }

    try std.testing.expect(!buf.modified);
    try std.testing.expectEqualStrings("one", buf.line(0));
    try std.testing.expectEqualStrings("two", buf.line(1));
    try std.testing.expectEqualStrings("three", buf.line(2));
}

test "sliceRange works for ranges across multiple lines with some lines empty" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc);
    defer buf.deinit();

    _ = try buf.insertText(.{}, "one\n\n");
    buf.modified = false;

    const Range = struct {
        start: Pos,
        end: Pos,
    };
    const expected_slices = [_][]const u8{ "one\n\n", "\n", "" };
    const ranges = [_]Range{
        .{ .start = .{}, .end = .{ .row = 2 } },
        .{ .start = .{ .row = 1 }, .end = .{ .row = 2 } },
        .{ .start = .{ .row = 2 }, .end = .{ .row = 2 } },
    };
    for (expected_slices, ranges) |expected, range| {
        const slice = try buf.sliceRange(range.start, range.end, alloc);
        defer alloc.free(slice);
        try std.testing.expectEqualStrings(expected, slice);
    }

    try std.testing.expect(!buf.modified);
    try std.testing.expectEqualStrings("one", buf.line(0));
    try std.testing.expectEqualStrings("", buf.line(1));
    try std.testing.expectEqualStrings("", buf.line(2));
}

/// Copy the inclusive range [start, end] into a newly allocated string.
/// Newlines are included where the range crosses line ends.
/// The caller owns the returned slice and must free it with `alloc`.
pub fn copyRange(self: *const Buffer, start: Pos, end: Pos, alloc: std.mem.Allocator) ![]u8 {
    var start_pos = self.clamp(start);
    var end_pos = self.clamp(end);
    if (Pos.lessThan(end_pos, start_pos)) std.mem.swap(Pos, &start_pos, &end_pos);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var row = start_pos.row;
    while (row <= end_pos.row) : (row += 1) {
        const l = self.line(row);
        const from = if (row == start_pos.row) start_pos.col else 0;
        const to = if (row == end_pos.row) @min(end_pos.col + 1, l.len) else l.len;
        if (from < to) try out.appendSlice(alloc, l[from..to]);
        const newline_included = row < end_pos.row or end_pos.col >= l.len;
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
