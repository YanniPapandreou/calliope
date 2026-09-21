//! A text buffer: the in-memory representation of the file being edited.

const std = @import("std");

const Buffer = @This();

/// A position in the buffer. `col` may be equal to the line length, in
/// which case it addresses the implicit newline at the end of the line.
pub const Pos = struct {
    row: usize = 0,
    col: usize = 0,

    pub fn lessThan(a: Pos, b: Pos) bool {
        if (a.row != b.row) return a.row < b.row;
        return a.col < b.col;
    }

    pub fn eql(a: Pos, b: Pos) bool {
        return a.row == b.row and a.col == b.col;
    }
};

pub const Line = std.ArrayList(u8);

alloc: std.mem.Allocator,
lines: std.ArrayList(Line),
/// The file this buffer was loaded from (owned by the buffer), if any.
path: ?[]const u8,
/// Set whenever the buffer differs from what is on disk.
modified: bool,

/// A buffer always contains at least one (possibly empty) line.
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

pub fn deinit(self: *Buffer) void {
    for (self.lines.items) |*l| l.deinit(self.alloc);
    self.lines.deinit(self.alloc);
    if (self.path) |p| self.alloc.free(p);
    self.* = undefined;
}

pub fn lineCount(self: *const Buffer) usize {
    return self.lines.items.len;
}

/// The bytes of one line, without its trailing newline.
pub fn line(self: *const Buffer, row: usize) []const u8 {
    return self.lines.items[row].items;
}

pub fn lineLen(self: *const Buffer, row: usize) usize {
    return self.line(row).len;
}

/// Clamp a position so it addresses at most the implicit newline of a
/// valid row.
pub fn clamp(self: *const Buffer, pos: Pos) Pos {
    const row = @min(pos.row, self.lineCount() - 1);
    const col = @min(pos.col, self.lineLen(row));
    return .{ .row = row, .col = col };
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
    while (it.next()) |raw| {
        const trimmed = std.mem.trimEnd(u8, raw, "\r");
        var l: Line = .empty;
        errdefer l.deinit(self.alloc);
        for (trimmed) |ch| {
            if (ch == '\t') {
                // Cheat: expand tabs so one byte == one screen column
                const width = 4 - (l.items.len % 4);
                try l.appendNTimes(self.alloc, ' ', width);
            } else {
                try l.append(self.alloc, ch);
            }
        }
        try self.lines.append(self.alloc, l);
    }
    // splitScalar yields a trailing empty entry for a final newline;
    // that conveniently models "the file ends with a newline".
    if (self.lines.items.len > 1 and self.lastLineLen() == 0) {
        var last = self.lines.pop().?;
        last.deinit(self.alloc);
    }
    if (self.lines.items.len == 0) {
        try self.lines.append(self.alloc, .empty);
    }

    if (self.path) |p| self.alloc.free(p);
    self.path = try self.alloc.dupe(u8, path);
    self.modified = false;
}

fn lastLineLen(self: *const Buffer) usize {
    return self.lines.items[self.lines.items.len - 1].items.len;
}

pub fn setPath(self: *Buffer, path: []const u8) !void {
    const owned = try self.alloc.dupe(u8, path);
    if (self.path) |p| self.alloc.free(p);
    self.path = owned;
}
