//! CommandParser: module to parse commands passed to the editor.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

/// Standard library facilities used by the editor.
const std = @import("std");

pub const Command = union(enum) {
    quit,
    force_quit,
    write: ?[]const u8,
    write_quit: ?[]const u8,
    goto_line_num: usize,
    unknown,
};

pub fn parse(cmd: []const u8) Command {
    var it = std.mem.tokenizeScalar(u8, cmd, ' ');
    const name = it.next() orelse return .unknown;
    const maybe_arg = it.next();
    if (maybe_arg) |arg| {
        if (std.mem.eql(u8, name, "w")) {
            return .{ .write = arg };
        }
        if (std.mem.eql(u8, name, "wq")) {
            return .{ .write_quit = arg };
        }
        return .unknown;
    }
    if (std.mem.eql(u8, name, "q")) {
        return .quit;
    }
    if (std.mem.eql(u8, name, "q!")) {
        return .force_quit;
    }
    if (std.mem.eql(u8, name, "w")) {
        return .{ .write = null };
    }
    if (std.mem.eql(u8, name, "wq")) {
        return .{ .write_quit = null };
    }
    // check if command is an integer
    const line_num = std.fmt.parseInt(usize, name, 10) catch {
        return .unknown;
    };
    return .{ .goto_line_num = line_num };
}

test "parse correctly parses command strings" {
    switch (parse("q")) {
        .quit => {},
        else => return error.TestUnexpectedResult,
    }

    switch (parse("q!")) {
        .force_quit => {},
        else => return error.TestUnexpectedResult,
    }

    switch (parse("w")) {
        .write => |path| try std.testing.expect(path == null),
        else => return error.TestUnexpectedResult,
    }

    switch (parse("wq")) {
        .write_quit => |path| try std.testing.expect(path == null),
        else => return error.TestUnexpectedResult,
    }

    switch (parse("w notes.txt")) {
        .write => |path| {
            try std.testing.expect(path != null);
            try std.testing.expectEqualStrings("notes.txt", path.?);
        },
        else => return error.TestUnexpectedResult,
    }

    switch (parse("wq notes.txt")) {
        .write_quit => |path| {
            try std.testing.expect(path != null);
            try std.testing.expectEqualStrings("notes.txt", path.?);
        },
        else => return error.TestUnexpectedResult,
    }

    switch (parse("42")) {
        .goto_line_num => |line_num| {
            try std.testing.expectEqual(@as(usize, 42), line_num);
        },
        else => return error.TestUnexpectedResult,
    }

    switch (parse("w!")) {
        .unknown => {},
        else => return error.TestUnexpectedResult,
    }
}
