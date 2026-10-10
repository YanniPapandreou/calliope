const std = @import("std");
const vaxis = @import("vaxis");

const Editor = @import("Editor.zig");

/// Restore the terminal before printing panic messages.
pub const panic = vaxis.panic_handler;

/// Every event our application cares about. The vaxis event loop posts a
/// variant whenever the corresponding field exists in this union.
const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());

    // 1. A TTY: opens /dev/tty and puts the terminal in raw mode.
    var write_buffer: [8192]u8 = undefined;
    var tty: vaxis.Tty = try .init(io, &write_buffer);
    defer tty.deinit();

    // 2. A Vaxis instance: owns the screen state (cells, capabilities).
    var vx = try vaxis.init(io, alloc, init.environ_map, .{});
    defer vx.deinit(alloc, tty.writer());

    // 3. An event loop: reads the tty on a second thread and parses input.
    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));

    var editor: Editor = try .init(alloc, io);
    defer editor.deinit();

    if (args.len > 1) try editor.open(args[1]);

    try vx.resize(alloc, tty.writer(), try tty.getWinsize());
    editor.draw(vx.window());
    try vx.render(tty.writer());

    while (!editor.should_quit) {
        // Block until at least one event arrives...
        try loop.pollEvent();
        // ...then drain the queue before drawing a single frame.
        while (try loop.tryEvent()) |event| {
            switch (event) {
                .key_press => |key| try editor.handleKey(key),
                .winsize => |ws| try vx.resize(alloc, tty.writer(), ws),
            }
        }

        editor.draw(vx.window());
        try vx.render(tty.writer());
    }
}

test {
    _ = Editor;
}
