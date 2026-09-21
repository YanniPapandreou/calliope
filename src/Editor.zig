//! The editor: a modal state machine.

const std = @import("std");
const vaxis = @import("vaxis");

const Buffer = @import("Buffer.zig");
const Pos = Buffer.Pos;

const Editor = @This();

pub const Mode = enum {
    normal,
    insert,
    goto, // minor mode entered by pressing `g` in normal mode

    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .normal => "NOR",
            .insert => "INS",
            .goto => "NOR",
        };
    }
};

alloc: std.mem.Allocator,
io: std.Io,
buffer: Buffer,
/// First buffer row visible on screen (vertical scroll offset).
top: usize = 0,
/// First buffer column visible in the text area (horizontal scroll offset).
left: usize = 0,
mode: Mode = .normal,
cursor: Pos = .{},
/// The column we *want* to be in when moving vertically through short lines.
goal_col: usize = 0,
should_quit: bool = false,
/// One-line message shown at the bottom of the screen.
status: std.ArrayList(u8) = .empty,

pub fn init(alloc: std.mem.Allocator, io: std.Io) !Editor {
    return .{
        .alloc = alloc,
        .io = io,
        .buffer = try .init(alloc),
    };
}

pub fn deinit(self: *Editor) void {
    self.buffer.deinit();
    self.status.deinit(self.alloc);
    self.* = undefined;
}

pub fn open(self: *Editor, path: []const u8) !void {
    self.buffer.loadFile(self.io, path) catch |err| switch (err) {
        error.FileNotFound => {
            // Editing a new file: keep the empty buffer, remember the path.
            try self.buffer.setPath(path);
            try self.setStatus("\"{s}\" [new file]", .{path});
            return;
        },
        else => return err,
    };
    try self.setStatus("\"{s}\" {d} lines", .{ path, self.buffer.lineCount() });
}

pub fn setStatus(self: *Editor, comptime fmt: []const u8, args: anytype) !void {
    self.status.clearRetainingCapacity();
    try self.status.print(self.alloc, fmt, args);
}

// ------------------------------------------------------------------------------------
//  Key handling
// ------------------------------------------------------------------------------------

pub fn handleKey(self: *Editor, key: vaxis.Key) !void {
    switch (self.mode) {
        .normal => try self.normalKey(key),
        .insert => try self.insertKey(key),
        .goto => try self.gotoKey(key),
    }
}

fn normalKey(self: *Editor, key: vaxis.Key) !void {
    if (key.matchesAny(&.{ 'h', vaxis.Key.left }, .{})) {
        self.moveTo(self.posLeft(self.cursor));
    } else if (key.matchesAny(&.{ 'l', vaxis.Key.right }, .{})) {
        self.moveTo(self.posRight(self.cursor));
    } else if (key.matchesAny(&.{ 'j', vaxis.Key.down }, .{})) {
        self.moveVertical(1);
    } else if (key.matchesAny(&.{ 'k', vaxis.Key.up }, .{})) {
        self.moveVertical(-1);
    } else if (key.matches('d', .{ .ctrl = true })) {
        self.halfPage(1);
    } else if (key.matches('u', .{ .ctrl = true })) {
        self.halfPage(-1);
    } else if (key.matches('i', .{})) {
        self.mode = .insert;
    } else if (key.matches('q', .{})) {
        self.should_quit = true;
    } else if (key.matches('c', .{ .ctrl = true })) {
        self.should_quit = true;
    } else if (key.matches('g', .{})) {
        self.mode = .goto;
    }
}

fn insertKey(self: *Editor, key: vaxis.Key) !void {
    if (key.matches(vaxis.Key.escape, .{})) {
        self.mode = .normal;
    } else if (key.text) |text| {
        try self.setStatus("you typed: {s}", .{text});
    }
}

fn gotoKey(self: *Editor, key: vaxis.Key) !void {
    self.mode = .normal;
    if (key.matches('g', .{})) {
        self.moveTo(.{ .row = 0, .col = 0 });
    } else if (key.matches('e', .{})) {
        const row = self.buffer.lineCount() - 1;
        self.moveTo(.{ .row = row, .col = self.buffer.lineLen(row) });
    } else if (key.matches('h', .{})) {
        self.moveTo(.{ .row = self.cursor.row, .col = 0 });
    } else if (key.matches('l', .{})) {
        self.moveTo(.{ .row = self.cursor.row, .col = self.buffer.lineLen(self.cursor.row) });
    } else if (key.matches('s', .{})) {
        self.moveTo(.{ .row = self.cursor.row, .col = self.firstNonBlank(self.cursor.row) });
    }
}

fn firstNonBlank(self: *Editor, row: usize) usize {
    const l = self.buffer.line(row);
    for (l, 0..) |ch, i| {
        if (ch != ' ') return i;
    }
    return 0;
}

// ------------------------------------------------------------------------------------
//  Drawing
// ------------------------------------------------------------------------------------

pub fn draw(self: *Editor, win: vaxis.Window) void {
    win.clear();
    if (win.height < 3 or win.width < 8) return;

    const text_height: usize = win.height - 2;

    // Gutter: line numbers, right aligned, plus one space of padding.
    const digits = numDigits(self.buffer.lineCount());
    const gutter: usize = digits + 2;
    const text_width: usize = win.width - gutter;

    self.scrollToCursor(text_width, text_height);

    var screen_row: usize = 0;
    while (screen_row < text_height) : (screen_row += 1) {
        const row = self.top + screen_row;
        if (row >= self.buffer.lineCount()) break;
        self.drawLine(win, row, @intCast(screen_row), gutter, digits);
    }

    self.drawStatusLine(win);
    self.drawMessageLine(win);

    // Place the terminal cursor on the editor cursor.
    const cur = self.cursor;
    if (cur.row >= self.top and cur.row - self.top < text_height and cur.col >= self.left) {
        const cx = gutter + cur.col - self.left;
        if (cx < win.width) {
            win.showCursor(@intCast(cx), @intCast(cur.row - self.top));
        }
    }
    win.setCursorShape(if (self.mode == .insert) .beam else .block);
}

fn drawLine(self: *Editor, win: vaxis.Window, row: usize, y: u16, gutter: usize, digits: usize) void {
    // Line number.
    var num_buf: [32]u8 = undefined;
    const num = std.fmt.bufPrint(&num_buf, "{d}", .{row + 1}) catch unreachable;
    const num_style: vaxis.Style = if (row == self.cursor.row)
        .{ .fg = .{ .index = 15 } }
    else
        .{ .fg = .{ .index = 8 }, .dim = true };
    var x: usize = 1 + digits - num.len;
    for (num, 0..) |ch, i| {
        win.writeCell(@intCast(x + i), y, .{
            .char = .{ .grapheme = charGrapheme(ch), .width = 1 },
            .style = num_style,
        });
    }

    // The text itself, one cell per byte (we assume ASCII).
    const l = self.buffer.line(row);
    var col = self.left;
    x = gutter;
    while (col < l.len and x < win.width) : ({
        col += 1;
        x += 1;
    }) {
        win.writeCell(@intCast(x), y, .{
            .char = .{ .grapheme = charGrapheme(l[col]), .width = 1 },
            .style = .{},
        });
    }
}

fn drawStatusLine(self: *Editor, win: vaxis.Window) void {
    const y: u16 = win.height - 2;
    const bar_style: vaxis.Style = .{ .bg = .{ .index = 8 }, .fg = .{ .index = 15 } };

    var x: u16 = 0;
    while (x < win.width) : (x += 1) {
        win.writeCell(x, y, .{
            .char = .{ .grapheme = " ", .width = 1 },
            .style = bar_style,
        });
    }

    var buf: [256]u8 = undefined;
    const left_text = std.fmt.bufPrint(&buf, " {s}  {s}{s}", .{
        self.mode.label(),
        self.buffer.path orelse "[scratch]",
        if (self.buffer.modified) " [+]" else "",
    }) catch return;
    writeText(win, 0, y, left_text, bar_style);

    var rbuf: [64]u8 = undefined;
    const right_text = std.fmt.bufPrint(&rbuf, "{d}:{d} ", .{
        self.cursor.row + 1,
        self.cursor.col + 1,
    }) catch return;
    if (right_text.len < win.width) {
        writeText(win, @intCast(win.width - right_text.len), y, right_text, bar_style);
    }
}

fn drawMessageLine(self: *Editor, win: vaxis.Window) void {
    writeText(win, 0, win.height - 1, self.status.items, .{});
}

/// A stable slice for every ASCII character, so cells can point at it.
const ascii_table: [128]u8 = blk: {
    var table: [128]u8 = undefined;
    for (&table, 0..) |*ch, i| ch.* = i;
    break :blk table;
};

fn charGrapheme(ch: u8) []const u8 {
    if (ch < 128) return ascii_table[ch .. ch + 1];
    return "?";
}

fn writeText(win: vaxis.Window, x_start: u16, y: u16, text: []const u8, style: vaxis.Style) void {
    var x = x_start;
    for (text) |ch| {
        if (x >= win.width) break;
        win.writeCell(x, y, .{
            .char = .{ .grapheme = charGrapheme(ch), .width = 1 },
            .style = style,
        });
        x += 1;
    }
}

fn numDigits(n: usize) usize {
    var digits: usize = 1;
    var value = n;
    while (value >= 10) : (value /= 10) digits += 1;
    return digits;
}

fn scrollToCursor(self: *Editor, text_width: usize, text_height: usize) void {
    const cur = self.cursor;
    if (cur.row < self.top) self.top = cur.row;
    if (cur.row >= self.top + text_height) self.top = cur.row - text_height + 1;
    if (cur.col < self.left) self.left = cur.col;
    if (cur.col >= self.left + text_width) self.left = cur.col - text_width + 1;
}

// ------------------------------------------------------------------------------------
//  Movement
// ------------------------------------------------------------------------------------

fn moveTo(self: *Editor, pos: Pos) void {
    self.cursor = self.buffer.clamp(pos);
    self.goal_col = self.cursor.col;
}

fn posLeft(self: *Editor, pos: Pos) Pos {
    _ = self;
    if (pos.col > 0) return .{ .row = pos.row, .col = pos.col - 1 };
    return pos;
}

fn posRight(self: *Editor, pos: Pos) Pos {
    if (pos.col < self.buffer.lineLen(pos.row)) {
        return .{ .row = pos.row, .col = pos.col + 1 };
    }
    return pos;
}

fn moveVertical(self: *Editor, delta: isize) void {
    const row_i: isize = @as(isize, @intCast(self.cursor.row)) + delta;
    const last: isize = @intCast(self.buffer.lineCount() - 1);
    const row: usize = @intCast(std.math.clamp(row_i, 0, last));
    const goal = self.goal_col;
    self.moveTo(.{ .row = row, .col = goal });
    // moveTo clamps the column; remember the column we aimed for.
    self.goal_col = goal;
}

fn halfPage(self: *Editor, sign: isize) void {
    const jump: isize = 15;
    self.moveVertical(sign * jump);
}
