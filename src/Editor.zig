//! The editor: a modal state machine.

const std = @import("std");
const vaxis = @import("vaxis");

const Editor = @This();

pub const Mode = enum {
    normal,
    insert,

    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .normal => "NOR",
            .insert => "INS",
        };
    }
};

alloc: std.mem.Allocator,
io: std.Io,
mode: Mode = .normal,
should_quit: bool = false,
/// One-line message shown at the bottom of the screen.
status: std.ArrayList(u8) = .empty,

pub fn init(alloc: std.mem.Allocator, io: std.Io) Editor {
    return .{ .alloc = alloc, .io = io };
}

pub fn deinit(self: *Editor) void {
    self.status.deinit(self.alloc);
    self.* = undefined;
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
    }
}

fn normalKey(self: *Editor, key: vaxis.Key) !void {
    if (key.matches('i', .{})) {
        self.mode = .insert;
    } else if (key.matches('q', .{})) {
        self.should_quit = true;
    } else if (key.matches('c', .{ .ctrl = true })) {
        self.should_quit = true;
    }
}

fn insertKey(self: *Editor, key: vaxis.Key) !void {
    if (key.matches(vaxis.Key.escape, .{})) {
        self.mode = .normal;
    } else if (key.text) |text| {
        try self.setStatus("you typed: {s}", .{text});
    }
}

// ------------------------------------------------------------------------------------
//  Drawing
// ------------------------------------------------------------------------------------

pub fn draw(self: *Editor, win: vaxis.Window) void {
    win.clear();
    if (win.height < 3 or win.width < 8) return;

    self.drawStatusLine(win);
    self.drawMessageLine(win);

    win.setCursorShape(if (self.mode == .insert) .beam else .block);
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
    const text = std.fmt.bufPrint(&buf, " {s}", .{self.mode.label()}) catch return;
    writeText(win, 0, y, text, bar_style);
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
