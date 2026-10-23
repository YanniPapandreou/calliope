//! The editor: modal state machine, selection, drawing.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

/// Standard library facilities used by the editor.
const std = @import("std");

/// Terminal input, windows, and cell styles.
const vaxis = @import("vaxis");

/// Owned text storage and file operations.
const Buffer = @import("Buffer.zig");

test {
    _ = Buffer;
}

/// A row and byte-column position in the buffer.
const Pos = Buffer.Pos;

/// The editor state and operations defined by this module.
const Editor = @This();

// ---------------------------------------------------------------------------
// Modes and selections
// ---------------------------------------------------------------------------

/// Primary editing modes and temporary goto, command or replace modes.
pub const Mode = enum {
    /// Plain motions collapse the selection; changes act on selected text.
    normal,
    /// Typed text is inserted at the selection head.
    insert,
    /// Motions extend the selection from its anchor.
    select,
    /// Temporary goto mode entered from normal mode.
    goto, // minor mode entered by pressing `g` in normal mode
    /// Temporary goto mode that extends a select-mode range.
    goto_extend, // minor mode entered by pressing `g` in select mode
    /// Command-line mode entered from normal mode.
    command, // entered with `:` in normal mode
    /// Command-line mode entered from select mode.
    command_extend, // entered with `:` in select mode
    replace, // temporary replace-mode entered from normal mode when pressing `r`

    /// Return the short mode label displayed in the status bar.
    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .normal => "NOR",
            .insert => "INS",
            .select => "SEL",
            // TODO: should goto and goto_extend be both displayed as NOR?
            .goto => "GOTO",
            .goto_extend => "GOTO_EXT",
            .command => "CMD",
            .command_extend => "CMD",
            .replace => "REPLACE",
        };
    }
};

/// A helix-style selection: a range from `anchor` to `head`, both
/// inclusive. The cursor is always drawn at `head`. When `anchor == head`
/// the selection is a single character wide (helix has no zero-width
/// selections).
pub const Selection = struct {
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
};

// ---------------------------------------------------------------------------
// Editor state
// ---------------------------------------------------------------------------

/// Allocator for the buffer and editor-owned lists.
alloc: std.mem.Allocator,
/// I/O context used to load and save files.
io: std.Io,
/// The text buffer being edited.
buffer: Buffer,
/// The active editing or temporary input mode.
mode: Mode = .normal,
/// The current inclusive selection and cursor position.
sel: Selection = .{},
/// The column we *want* to be in when moving vertically through short lines.
goal_col: usize = 0,
/// First buffer row visible on screen (vertical scroll offset).
top: usize = 0,
/// First buffer column visible in the text area (horizontal scroll offset).
left: usize = 0,
/// Whether the main loop should terminate.
should_quit: bool = false,
/// One-line message shown at the bottom of the screen.
status: std.ArrayList(u8) = .empty,
/// Contents of the `:` command line while in command mode.
cmd: std.ArrayList(u8) = .empty,
/// The yank register used by `y` and `p`.
register: std.ArrayList(u8) = .empty,
/// Pending decimal count digits for normal- and select-mode actions.
count: std.ArrayList(u8) = .empty,

// ---------------------------------------------------------------------------
// Lifecycle and file access
// ---------------------------------------------------------------------------

/// Create an editor with an empty buffer using the supplied allocator and I/O.
pub fn init(alloc: std.mem.Allocator, io: std.Io) !Editor {
    return .{
        .alloc = alloc,
        .io = io,
        .buffer = try .init(alloc),
    };
}

/// Release the buffer and all editor-owned storage.
pub fn deinit(self: *Editor) void {
    self.buffer.deinit();
    self.status.deinit(self.alloc);
    self.cmd.deinit(self.alloc);
    self.register.deinit(self.alloc);
    self.count.deinit(self.alloc);
    self.* = undefined;
}

/// Load a file, or remember its path for a new buffer, and report its status.
pub fn open(self: *Editor, path: []const u8) !void {
    var temp_buffer = try Buffer.init(self.alloc);
    defer temp_buffer.deinit();

    var temp_status: std.ArrayList(u8) = .empty;
    defer temp_status.deinit(self.alloc);

    var is_new_file = false;
    temp_buffer.loadFile(self.io, path) catch |err| switch (err) {
        error.FileNotFound => {
            // Editing a new file: keep the empty buffer, remember the path.
            try temp_buffer.setPath(path);
            is_new_file = true;
        },
        else => return err,
    };
    if (is_new_file) {
        try temp_status.print(self.alloc, "\"{s}\" [new file]", .{path});
    } else {
        try temp_status.print(self.alloc, "\"{s}\" {d} lines", .{ path, temp_buffer.lineCount() });
    }

    // swap
    std.mem.swap(Buffer, &self.buffer, &temp_buffer);
    std.mem.swap(std.ArrayList(u8), &self.status, &temp_status);
}

/// Replace the message line with formatted text.
pub fn setStatus(self: *Editor, comptime fmt: []const u8, args: anytype) !void {
    self.status.clearRetainingCapacity();
    try self.status.print(self.alloc, fmt, args);
}

test "open existing file preserves buffer path and status at every allocation failure" {
    try expectOpenAllocationFailureAtomicity(true);
}

test "open new file preserves buffer path and status at every allocation failure" {
    try expectOpenAllocationFailureAtomicity(false);
}

fn expectOpenAllocationFailureAtomicity(existing_file: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "sample.txt" });
    defer std.testing.allocator.free(path);
    if (existing_file) {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sample.txt", .data = "loaded\ntext" });
    }
    const expected_status = if (existing_file)
        try std.fmt.allocPrint(std.testing.allocator, "\"{s}\" 2 lines", .{path})
    else
        try std.fmt.allocPrint(std.testing.allocator, "\"{s}\" [new file]", .{path});
    defer std.testing.allocator.free(expected_status);

    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
        var editor = try Editor.init(failing.allocator(), std.testing.io);
        defer editor.deinit();
        // Keep startup buffer semantics, but make loss of the old status observable.
        // The absolute path makes the new message larger than this allocation.
        editor.status = .{ .items = try failing.allocator().dupe(u8, "old"), .capacity = 3 };
        failing.fail_index = failing.alloc_index + offset;

        if (editor.open(path)) |_| {
            try std.testing.expectEqualStrings(path, editor.buffer.path.?);
            try std.testing.expectEqualStrings(expected_status, editor.status.items);
            try std.testing.expect(!editor.buffer.modified);
            if (existing_file) {
                try std.testing.expectEqual(@as(usize, 2), editor.buffer.lineCount());
                try std.testing.expectEqualStrings("loaded", editor.buffer.line(0));
                try std.testing.expectEqualStrings("text", editor.buffer.line(1));
            } else {
                try std.testing.expectEqual(@as(usize, 1), editor.buffer.lineCount());
                try std.testing.expectEqualStrings("", editor.buffer.line(0));
            }
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(@as(usize, 1), editor.buffer.lineCount());
            try std.testing.expectEqualStrings("", editor.buffer.line(0));
            try std.testing.expect(editor.buffer.path == null);
            try std.testing.expect(!editor.buffer.modified);
            try std.testing.expectEqualStrings("old", editor.status.items);
        }
    }
}

// ---------------------------------------------------------------------------
// Key handling
// ---------------------------------------------------------------------------

/// Dispatch a terminal key to the handler for the current mode.
pub fn handleKey(self: *Editor, key: vaxis.Key) !void {
    switch (self.mode) {
        .normal => try self.normalKey(key),
        .insert => try self.insertKey(key),
        .select => try self.selectKey(key),
        .goto => try self.gotoKey(key, false),
        .goto_extend => try self.gotoKey(key, true),
        .command => try self.commandKey(key, false),
        .command_extend => try self.commandKey(key, true),
        .replace => try self.replaceKey(key),
    }
}

/// Handle normal-mode motions, changes, mode switches, and count digits.
fn normalKey(self: *Editor, key: vaxis.Key) !void {
    // Movement: plain motions collapse the selection to the cursor.
    if (key.matchesAny(&.{ 'h', vaxis.Key.left }, .{})) {
        const count = try self.parseCount();
        self.moveTo(self.posLeft(self.sel.head, count), false);
    } else if (key.matchesAny(&.{ 'l', vaxis.Key.right }, .{})) {
        const count = try self.parseCount();
        self.moveTo(self.posRight(self.sel.head, count), false);
    } else if (key.matchesAny(&.{ 'j', vaxis.Key.down }, .{})) {
        const count = try self.parseCount();
        self.moveVertical(@intCast(count), false);
    } else if (key.matchesAny(&.{ 'k', vaxis.Key.up }, .{})) {
        const count = try self.parseCount();
        self.moveVertical(-@as(isize, @intCast(count)), false);
    } else if (key.matches('d', .{ .ctrl = true })) {
        self.halfPage(1, false);
    } else if (key.matches('u', .{ .ctrl = true })) {
        self.halfPage(-1, false);
    }
    // Word motions: these *extend* from where the cursor was, forming a
    // selection over the text they moved across.
    else if (key.matches('w', .{})) {
        const count = try self.parseCount();
        self.wordForward(false, count, .short);
    } else if (key.matches('e', .{})) {
        const count = try self.parseCount();
        self.wordEnd(false, count, .short);
    } else if (key.matches('b', .{})) {
        const count = try self.parseCount();
        self.wordBackward(false, count, .short);
    } else if (key.matches('W', .{})) {
        const count = try self.parseCount();
        self.wordForward(false, count, .long);
    } else if (key.matches('E', .{})) {
        const count = try self.parseCount();
        self.wordEnd(false, count, .long);
    } else if (key.matches('B', .{})) {
        const count = try self.parseCount();
        self.wordBackward(false, count, .long);
    }
    // Selections
    else if (key.matches('x', .{})) {
        const count = try self.parseCount();
        self.selectLine(count);
    } else if (key.matches('X', .{})) {
        self.extendToLineBounds();
    } else if (key.matches('x', .{ .alt = true })) {
        self.shrinkToLineBounds();
    } else if (key.matches(';', .{})) {
        self.sel.collapse();
    } else if (key.matches(';', .{ .alt = true })) {
        std.mem.swap(Pos, &self.sel.anchor, &self.sel.head);
    }
    // trim whitespace from selections
    else if (key.matches('_', .{})) {
        self.status.clearRetainingCapacity();
        self.sel.trim(&self.buffer);
        self.goal_col = self.sel.head.col;
    }
    // Changes
    else if (key.matches('d', .{})) {
        try self.deleteSelection(true);
    } else if (key.matches('c', .{})) {
        try self.changeSelection();
    } else if (key.matches('y', .{})) {
        try self.yank();
    } else if (key.matches('p', .{})) {
        const count = try self.parseCount();
        try self.paste(.after, count);
    } else if (key.matches('P', .{})) {
        const count = try self.parseCount();
        try self.paste(.before, count);
    } else if (key.matches('R', .{})) {
        try self.replaceSelectionWithRegister();
    }
    // Entering insert mode
    else if (key.matches('i', .{})) {
        self.moveTo(self.sel.min(), false);
        self.enterInsert();
    } else if (key.matches('a', .{})) {
        var pos = self.sel.max();
        pos.col = @min(pos.col + 1, self.buffer.lineLen(pos.row));
        self.moveTo(pos, false);
        self.enterInsert();
    } else if (key.matches('I', .{})) {
        self.moveTo(.{ .row = self.sel.head.row, .col = self.firstNonBlank(self.sel.head.row) }, false);
        self.enterInsert();
    } else if (key.matches('A', .{})) {
        self.moveTo(.{ .row = self.sel.head.row, .col = self.buffer.lineLen(self.sel.head.row) }, false);
        self.enterInsert();
    } else if (key.matches('o', .{})) {
        const count = try self.parseCount();
        try self.openBelow(count);
    } else if (key.matches('O', .{})) {
        const count = try self.parseCount();
        try self.openAbove(count);
    }
    // Select mode
    else if (key.matches('v', .{})) {
        self.mode = .select;
    }
    // Minor modes
    else if (key.matches('g', .{})) {
        self.mode = .goto;
    } else if (key.matches(':', .{})) {
        self.mode = .command;
        self.cmd.clearRetainingCapacity();
    } else if (key.matches('r', .{})) {
        self.mode = .replace;
    }
    // Misc
    else if (key.matches(vaxis.Key.escape, .{})) {
        self.count.clearRetainingCapacity();
        self.sel.collapse();
    } else if (key.matches('c', .{ .ctrl = true })) {
        self.should_quit = true;
    }
    // handle digits (append into `count` field)
    else if (key.matchesAny(&.{ '0', '1', '2', '3', '4', '5', '6', '7', '8', '9' }, .{})) {
        const digit: u8 = @intCast(key.codepoint);
        try self.count.append(self.alloc, digit);
    }
}

/// Handle select-mode keys, extending selections for motions.
fn selectKey(self: *Editor, key: vaxis.Key) !void {
    if (key.matches(vaxis.Key.escape, .{})) {
        self.mode = .normal;
    }
    // motions which extend selections
    else if (key.matchesAny(&.{ 'h', vaxis.Key.left }, .{})) {
        const count = try self.parseCount();
        self.moveTo(self.posLeft(self.sel.head, count), true);
    } else if (key.matchesAny(&.{ 'l', vaxis.Key.right }, .{})) {
        const count = try self.parseCount();
        self.moveTo(self.posRight(self.sel.head, count), true);
    } else if (key.matchesAny(&.{ 'j', vaxis.Key.down }, .{})) {
        const count = try self.parseCount();
        self.moveVertical(@intCast(count), true);
    } else if (key.matchesAny(&.{ 'k', vaxis.Key.up }, .{})) {
        const count = try self.parseCount();
        self.moveVertical(-@as(isize, @intCast(count)), true);
    } else if (key.matches('d', .{ .ctrl = true })) {
        self.halfPage(1, true);
    } else if (key.matches('u', .{ .ctrl = true })) {
        self.halfPage(-1, true);
    }
    // word motions which extend selections
    else if (key.matches('w', .{})) {
        const count = try self.parseCount();
        self.wordForward(true, count, .short);
    } else if (key.matches('e', .{})) {
        const count = try self.parseCount();
        self.wordEnd(true, count, .short);
    } else if (key.matches('b', .{})) {
        const count = try self.parseCount();
        self.wordBackward(true, count, .short);
    } else if (key.matches('W', .{})) {
        const count = try self.parseCount();
        self.wordForward(true, count, .long);
    } else if (key.matches('E', .{})) {
        const count = try self.parseCount();
        self.wordEnd(true, count, .long);
    } else if (key.matches('B', .{})) {
        const count = try self.parseCount();
        self.wordBackward(true, count, .long);
    }
    // selections
    else if (key.matches('x', .{})) {
        const count = try self.parseCount();
        self.selectLine(count);
    } else if (key.matches('X', .{})) {
        self.extendToLineBounds();
    } else if (key.matches('x', .{ .alt = true })) {
        self.shrinkToLineBounds();
    } else if (key.matches(';', .{})) {
        self.sel.collapse();
    } else if (key.matches(';', .{ .alt = true })) {
        std.mem.swap(Pos, &self.sel.anchor, &self.sel.head);
    }
    // trim whitespace from selections
    else if (key.matches('_', .{})) {
        self.status.clearRetainingCapacity();
        self.sel.trim(&self.buffer);
        self.goal_col = self.sel.head.col;
    }
    // changes
    else if (key.matches('d', .{})) {
        try self.deleteSelection(true);
        self.enterNormal();
    } else if (key.matches('c', .{})) {
        try self.changeSelection();
    } else if (key.matches('y', .{})) {
        try self.yank();
        self.mode = .normal;
    } else if (key.matches('p', .{})) {
        const count = try self.parseCount();
        try self.paste(.after, count);
        self.mode = .normal;
    } else if (key.matches('P', .{})) {
        const count = try self.parseCount();
        try self.paste(.before, count);
        self.mode = .normal;
    } else if (key.matches('R', .{})) {
        try self.replaceSelectionWithRegister();
    }
    // Entering insert mode
    else if (key.matches('i', .{})) {
        if (Pos.lessThan(self.sel.anchor, self.sel.head)) {
            std.mem.swap(Pos, &self.sel.anchor, &self.sel.head);
        }
        self.goal_col = self.sel.head.col;
        self.mode = .insert;
    } else if (key.matches('I', .{})) {
        self.moveTo(.{ .row = self.sel.head.row, .col = self.firstNonBlank(self.sel.head.row) }, true);
        self.goal_col = self.sel.head.col;
        self.mode = .insert;
    } else if (key.matches('A', .{})) {
        self.moveTo(.{ .row = self.sel.head.row, .col = self.buffer.lineLen(self.sel.head.row) }, true);
        self.goal_col = self.sel.head.col;
        self.mode = .insert;
    } else if (key.matches('o', .{})) {
        const count = try self.parseCount();
        try self.openBelow(count);
    } else if (key.matches('O', .{})) {
        const count = try self.parseCount();
        try self.openAbove(count);
    }
    // Minor modes
    else if (key.matches('g', .{})) {
        self.mode = .goto_extend;
    } else if (key.matches(':', .{})) {
        self.mode = .command_extend;
        self.cmd.clearRetainingCapacity();
    }
    // Misc
    else if (key.matches(vaxis.Key.escape, .{})) {
        self.sel.collapse();
    } else if (key.matches('c', .{ .ctrl = true })) {
        self.should_quit = true;
    }
    // handle digits (append into `count` field)
    else if (key.matchesAny(&.{ '0', '1', '2', '3', '4', '5', '6', '7', '8', '9' }, .{})) {
        const digit: u8 = @intCast(key.codepoint);
        try self.count.append(self.alloc, digit);
    }
}

test "_ trims whitespace from selection" {
    var editor: Editor = .{
        .alloc = std.testing.allocator,
        .io = undefined,
        .buffer = try .init(std.testing.allocator),
        .sel = .{
            .anchor = .{ .col = 0 },
            .head = .{ .col = 8 },
        },
    };
    defer editor.deinit();
    _ = try editor.buffer.insertText(.{}, "  hello  ");

    try simulateKeySequence(&editor, "_");

    try std.testing.expectEqualDeep(Pos{ .col = 2 }, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .col = 6 }, editor.sel.head);
    try std.testing.expectEqualStrings("  hello  ", editor.buffer.line(0));
}

test "_ collapses selection of just whitespace to a single space located at head" {
    var editor: Editor = .{
        .alloc = std.testing.allocator,
        .io = undefined,
        .buffer = try .init(std.testing.allocator),
        .sel = .{
            .anchor = .{ .col = 0 },
            .head = .{ .col = 8 },
        },
    };
    defer editor.deinit();
    _ = try editor.buffer.insertText(.{}, "         ");

    try simulateKeySequence(&editor, "_");

    try std.testing.expectEqualDeep(Pos{ .col = 8 }, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .col = 8 }, editor.sel.head);
    try std.testing.expectEqualStrings("         ", editor.buffer.line(0));
}

test "i in select mode preserves the range with the cursor at its beginning" {
    for ([_]bool{ false, true }) |reverse| {
        var editor: Editor = .{
            .alloc = std.testing.allocator,
            .io = undefined,
            .buffer = try .init(std.testing.allocator),
            .mode = .select,
            .sel = .{ .anchor = .{ .col = 1 }, .head = .{ .row = 1, .col = 2 } },
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "alpha\nbeta");
        if (reverse) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
        const original = editor.sel;
        try editor.handleKey(.{ .codepoint = 'i' });
        try std.testing.expectEqual(Mode.insert, editor.mode);
        try std.testing.expectEqualDeep(original.min(), editor.sel.head);
        try std.testing.expectEqualDeep(original.max(), editor.sel.anchor);
        try std.testing.expectEqual(editor.sel.head.col, editor.goal_col);
    }
}

/// Handle inserted text, deletion, cursor movement, and leaving insert mode.
fn insertKey(self: *Editor, key: vaxis.Key) !void {
    if (key.matches(vaxis.Key.escape, .{})) {
        self.mode = .normal;
    } else if (key.matches(vaxis.Key.enter, .{})) {
        try self.insertBytes("\n");
    } else if (key.matches(vaxis.Key.backspace, .{})) {
        try self.backspace();
    } else if (key.matches(vaxis.Key.tab, .{})) {
        try self.insertBytes("    ");
    } else if (key.matchesAny(&.{ vaxis.Key.left, vaxis.Key.right, vaxis.Key.up, vaxis.Key.down }, .{})) {
        switch (key.codepoint) {
            vaxis.Key.left => self.moveTo(self.posLeft(self.sel.head, 1), false),
            vaxis.Key.right => self.moveTo(self.posRight(self.sel.head, 1), false),
            vaxis.Key.up => self.moveVertical(-1, false),
            vaxis.Key.down => self.moveVertical(1, false),
            else => unreachable,
        }
    } else if (key.text) |text| {
        try self.insertTypedText(text);
    }
}

const auto_pairs = [_]struct { open: u8, close: u8 }{
    .{ .open = '(', .close = ')' },
    .{ .open = '{', .close = '}' },
    .{ .open = '[', .close = ']' },
    .{ .open = '\'', .close = '\'' },
    .{ .open = '"', .close = '"' },
    .{ .open = '`', .close = '`' },
};

/// Return a closer when a single-byte opener is allowed by its surrounding text.
fn autoPairClosing(self: *const Editor, text: []const u8) ?u8 {
    if (text.len != 1) return null;
    for (auto_pairs) |pair| {
        if (text[0] != pair.open) continue;
        if (self.buffer.byteAt(self.sel.head)) |next| {
            if (std.ascii.isAlphanumeric(next)) return null;
        }
        // Symmetric pairs (quotes) should not add a closer after a word.
        if (pair.open == pair.close) {
            if (self.buffer.posBackward(self.sel.head)) |prev_pos| {
                if (self.buffer.byteAt(prev_pos)) |prev| {
                    if (std.ascii.isAlphanumeric(prev)) return null;
                }
            }
        }
        return pair.close;
    }
    return null;
}

/// Return the inclusive Backspace deletion endpoint: `head` for an empty
/// matching auto-pair, or `prev` for ordinary single-character deletion.
fn backspaceEnd(self: *const Editor, prev: Pos, head: Pos) Pos {
    const previous_byte = self.buffer.byteAt(prev) orelse return prev;
    const current_byte = self.buffer.byteAt(head) orelse return prev;

    for (auto_pairs) |pair| {
        if (pair.open == previous_byte and pair.close == current_byte) {
            return head;
        }
    }
    return prev;
}

/// Delete the previous character or an empty matching pair, updating the selection.
fn backspace(self: *Editor) !void {
    const head = self.sel.head;
    const prev = self.buffer.posBackward(head) orelse return;
    const end = self.backspaceEnd(prev, head);
    const after_deleted = self.buffer.posForwardOrEnd(end);
    const edit_result = try self.applyEdit(prev, after_deleted, "");
    self.sel.anchor = edit_result.mapPos(self.sel.anchor);
    self.sel.head = prev;
    self.goal_col = prev.col;
}

test "backspace preserves editor state at every allocation failure when deleting empty pair" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = failing_alloc_state.allocator();

        var editor: Editor = .{
            .alloc = alloc,
            .io = undefined,
            .buffer = try .init(alloc),
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "a()b");
        const mode: Mode = .insert;
        const sel: Selection = .{ .anchor = .{ .col = 2 }, .head = .{ .col = 2 } };
        const goal_col: usize = 2;
        editor.mode = mode;
        editor.sel = sel;
        editor.goal_col = goal_col;
        editor.buffer.modified = false;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (editor.backspace()) |_| {
            // Success: check the resulting state, then break
            try std.testing.expectEqual(1, editor.buffer.lineCount());
            try std.testing.expectEqualStrings("ab", editor.buffer.line(0));
            try std.testing.expectEqualDeep(Pos{ .col = 1 }, editor.sel.anchor);
            try std.testing.expectEqualDeep(Pos{ .col = 1 }, editor.sel.head);
            try std.testing.expectEqual(1, editor.goal_col);
            try std.testing.expectEqual(mode, editor.mode);
            try std.testing.expect(editor.buffer.modified);
            break;
        } else |err| {
            // Failures: err is the returned error
            try std.testing.expectEqual(1, editor.buffer.lineCount());
            try std.testing.expectEqualStrings("a()b", editor.buffer.line(0));
            try std.testing.expectEqualDeep(sel, editor.sel);
            try std.testing.expectEqualDeep(mode, editor.mode);
            try std.testing.expectEqual(goal_col, editor.goal_col);
            try std.testing.expect(!editor.buffer.modified);
            if (err != error.OutOfMemory) return err;
        }
    }
}

/// Insert typed text, adding a matching closer when allowed by the surrounding text.
fn insertTypedText(self: *Editor, text: []const u8) !void {
    // Inspect the original neighbors before inserting the opening character.
    const closing = self.autoPairClosing(text);
    if (closing == null) {
        try self.insertBytes(text);
        return;
    }

    if (closing) |byte| {
        const to_insert = [2]u8{ text[0], byte };
        const start = self.sel.head;
        const collapsed = Pos.eql(self.sel.anchor, self.sel.head);
        const desired_cursor = Pos{ .row = start.row, .col = start.col + 1 };
        const edit_result = try self.applyEdit(start, start, &to_insert);
        self.sel.anchor = edit_result.mapPos(self.sel.anchor);
        self.sel.head = desired_cursor;
        if (collapsed) {
            self.sel.anchor = desired_cursor;
        }
        self.goal_col = desired_cursor.col;
    }
}

test "insertTypedText preserves a reversed selection when inserting an auto-pair" {
    var editor = try initTestEditor(" abc");
    defer editor.deinit();

    editor.mode = .insert;
    editor.sel = .{ .anchor = .{ .col = 3 }, .head = .{} };
    editor.buffer.modified = false;

    try editor.insertTypedText("(");

    try std.testing.expectEqual(1, editor.buffer.lineCount());
    try std.testing.expectEqualStrings("() abc", editor.buffer.line(0));
    try std.testing.expectEqualDeep(Pos{ .col = 5 }, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, editor.sel.head);
    try std.testing.expectEqual(1, editor.goal_col);
    try std.testing.expectEqual(Mode.insert, editor.mode);
    try std.testing.expect(editor.buffer.modified);
}

test "insertTypedText preserves editor state at every auto-pair allocation failure" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = failing_alloc_state.allocator();

        var editor: Editor = .{
            .alloc = alloc,
            .io = undefined,
            .buffer = try .init(alloc),
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, " abc");
        const mode: Mode = .insert;
        const sel: Selection = .{ .anchor = .{ .col = 3 }, .head = .{} };
        const goal_col: usize = 0;
        editor.mode = mode;
        editor.sel = sel;
        editor.goal_col = goal_col;
        editor.buffer.modified = false;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (editor.insertTypedText("(")) |_| {
            // Success: check the resulting state, then break
            try std.testing.expectEqual(1, editor.buffer.lineCount());
            try std.testing.expectEqualStrings("() abc", editor.buffer.line(0));
            try std.testing.expectEqualDeep(Pos{ .col = 5 }, editor.sel.anchor);
            try std.testing.expectEqualDeep(Pos{ .col = 1 }, editor.sel.head);
            try std.testing.expectEqual(1, editor.goal_col);
            try std.testing.expectEqual(mode, editor.mode);
            try std.testing.expect(editor.buffer.modified);
            break;
        } else |err| {
            // Failures: err is the returned error
            try std.testing.expectEqual(1, editor.buffer.lineCount());
            try std.testing.expectEqualStrings(" abc", editor.buffer.line(0));
            try std.testing.expectEqualDeep(sel, editor.sel);
            try std.testing.expectEqualDeep(mode, editor.mode);
            try std.testing.expectEqual(goal_col, editor.goal_col);
            try std.testing.expect(!editor.buffer.modified);
            if (err != error.OutOfMemory) return err;
        }
    }
}

test "insert before a selection keeps original text selected through typing and escape" {
    for ([_]bool{ false, true }) |reverse| {
        var editor: Editor = .{
            .alloc = std.testing.allocator,
            .io = undefined,
            .buffer = try .init(std.testing.allocator),
            .mode = .select,
            .sel = .{ .anchor = .{}, .head = .{ .col = 7 } },
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "const std = value;");
        if (reverse) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
        try editor.handleKey(.{ .codepoint = 'i' });
        try editor.handleKey(.{ .codepoint = 'o', .text = "o" });
        try editor.handleKey(.{ .codepoint = 'k', .text = "k" });
        try std.testing.expectEqualStrings("okconst std = value;", editor.buffer.line(0));
        try std.testing.expectEqualDeep(Pos{ .col = 2 }, editor.sel.head);
        try std.testing.expectEqualDeep(Pos{ .col = 9 }, editor.sel.anchor);
        const before_escape = editor.sel;
        try editor.handleKey(.{ .codepoint = vaxis.Key.escape });
        try std.testing.expectEqual(Mode.normal, editor.mode);
        try std.testing.expectEqualDeep(before_escape, editor.sel);
        try expectSelectedText(&editor, "const st");
    }
}

test "insert tab newline and backspace preserve a multiline selection" {
    var editor: Editor = .{
        .alloc = std.testing.allocator,
        .io = undefined,
        .buffer = try .init(std.testing.allocator),
        .mode = .select,
        .sel = .{ .anchor = .{ .col = 2 }, .head = .{ .row = 1, .col = 1 } },
    };
    defer editor.deinit();
    _ = try editor.buffer.insertText(.{}, "alpha\nbeta");
    try editor.handleKey(.{ .codepoint = 'i' });
    const original = editor.sel;
    try editor.handleKey(.{ .codepoint = vaxis.Key.tab });
    try editor.handleKey(.{ .codepoint = vaxis.Key.enter });
    try expectSelectedText(&editor, "pha\nbe");
    // Delete the inserted newline, then the four inserted spaces.
    for (0..5) |_| try editor.handleKey(.{ .codepoint = vaxis.Key.backspace });
    try std.testing.expectEqualDeep(original, editor.sel);
    try std.testing.expectEqualStrings("alpha", editor.buffer.line(0));
    try std.testing.expectEqualStrings("beta", editor.buffer.line(1));
}

test "auto-pair works and when exiting selection is on closing pair" {
    const openings = [_][]const u8{ "(", "{", "[", "'", "\"", "`" };
    const closings = [_][]const u8{ ")", "}", "]", "'", "\"", "`" };
    const pairs = [_][]const u8{ "()", "{}", "[]", "''", "\"\"", "``" };
    for (openings, closings, pairs) |opening, closing, pair| {
        var editor = try initTestEditor("");
        defer editor.deinit();
        editor.mode = .insert;
        try editor.handleKey(.{ .codepoint = opening[0], .text = opening });
        try std.testing.expectEqual(Mode.insert, editor.mode);
        try std.testing.expectEqualStrings(pair, editor.buffer.line(0));
        try editor.handleKey(.{ .codepoint = vaxis.Key.escape });
        try std.testing.expectEqual(Mode.normal, editor.mode);
        try std.testing.expectEqualDeep(Pos{ .col = 1 }, editor.sel.head);
        try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);
        try expectSelectedText(&editor, closing);
    }
}

test "backspace after auto-pair insertion erases the whole pair" {
    const openings = [_][]const u8{ "(", "{", "[", "'", "\"", "`" };
    const pairs = [_][]const u8{ "()", "{}", "[]", "''", "\"\"", "``" };
    for (openings, pairs) |opening, pair| {
        var editor = try initTestEditor("");
        defer editor.deinit();
        editor.mode = .insert;
        try editor.handleKey(.{ .codepoint = opening[0], .text = opening });
        try std.testing.expectEqualStrings(pair, editor.buffer.line(0));
        try editor.handleKey(.{ .codepoint = vaxis.Key.backspace });
        try std.testing.expectEqual(Mode.insert, editor.mode);
        try std.testing.expectEqualStrings("", editor.buffer.line(0));
        try std.testing.expectEqual(@as(usize, 1), editor.buffer.lineCount());
        try std.testing.expectEqualDeep(Pos{}, editor.sel.head);
        try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);
        try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
    }
}

test "backspace inside an existing empty pair erases the whole pair" {
    const pairs = [_][]const u8{ "()", "{}", "[]", "''", "\"\"", "``" };
    for (pairs) |pair| {
        var editor = try initTestEditor(pair);
        defer editor.deinit();
        editor.mode = .insert;
        editor.sel = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 1 } };
        editor.goal_col = 1;

        try editor.handleKey(.{ .codepoint = vaxis.Key.backspace });
        try std.testing.expectEqual(Mode.insert, editor.mode);
        try std.testing.expectEqualStrings("", editor.buffer.line(0));
        try std.testing.expectEqual(@as(usize, 1), editor.buffer.lineCount());
        try std.testing.expectEqualDeep(Pos{}, editor.sel.head);
        try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);
        try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
    }
}

test "auto-pair closing depends on the character after the cursor" {
    const openings = [_][]const u8{ "(", "{", "[", "'", "\"", "`" };
    const pairs = [_][]const u8{ "()", "{}", "[]", "''", "\"\"", "``" };
    const cases = [_]struct { text: []const u8, should_close: bool }{
        .{ .text = "hello", .should_close = false },
        .{ .text = "Hello", .should_close = false },
        .{ .text = "123", .should_close = false },
        .{ .text = "", .should_close = true },
        .{ .text = " hello", .should_close = true },
        .{ .text = "\thello", .should_close = true },
        .{ .text = ";", .should_close = true },
    };
    for (openings, pairs) |opening, pair| {
        for (cases) |case| {
            var editor = try initTestEditor(case.text);
            defer editor.deinit();
            editor.mode = .insert;
            try editor.handleKey(.{ .codepoint = opening[0], .text = opening });

            const expected = try std.mem.concat(std.testing.allocator, u8, &.{
                if (case.should_close) pair else opening,
                case.text,
            });
            defer std.testing.allocator.free(expected);
            try std.testing.expectEqualStrings(expected, editor.buffer.line(0));
            try std.testing.expectEqual(Mode.insert, editor.mode);
            try std.testing.expectEqualDeep(Pos{ .col = 1 }, editor.sel.head);
            try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
        }
    }
}

test "quote auto-pairs also depend on the character before the cursor" {
    const quotes = [_][]const u8{ "'", "\"", "`" };
    const cases = [_]struct { text: []const u8, should_close: bool }{
        .{ .text = "don", .should_close = false },
        .{ .text = "DON", .should_close = false },
        .{ .text = "123", .should_close = false },
        .{ .text = "", .should_close = true },
        .{ .text = "word ", .should_close = true },
        .{ .text = "\t", .should_close = true },
        .{ .text = "=", .should_close = true },
    };
    for (quotes) |quote| {
        for (cases) |case| {
            var editor = try initTestEditor(case.text);
            defer editor.deinit();
            editor.mode = .insert;
            const start = Pos{ .col = case.text.len };
            editor.sel = .{ .anchor = start, .head = start };
            editor.goal_col = start.col;
            try editor.handleKey(.{ .codepoint = quote[0], .text = quote });

            const expected = try std.mem.concat(std.testing.allocator, u8, &.{
                case.text,
                quote,
                if (case.should_close) quote else "",
            });
            defer std.testing.allocator.free(expected);
            try std.testing.expectEqualStrings(expected, editor.buffer.line(0));
            try std.testing.expectEqual(Mode.insert, editor.mode);
            try std.testing.expectEqualDeep(Pos{ .col = start.col + 1 }, editor.sel.head);
            try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);
            try std.testing.expectEqual(start.col + 1, editor.goal_col);
        }
    }
}

test "bracket auto-pairs still close after alphanumeric characters" {
    const openings = [_][]const u8{ "(", "{", "[" };
    const pairs = [_][]const u8{ "()", "{}", "[]" };
    for (openings, pairs) |opening, pair| {
        for ([_][]const u8{ "word", "123" }) |prefix| {
            var editor = try initTestEditor(prefix);
            defer editor.deinit();
            editor.mode = .insert;
            const start = Pos{ .col = prefix.len };
            editor.sel = .{ .anchor = start, .head = start };
            editor.goal_col = start.col;
            try editor.handleKey(.{ .codepoint = opening[0], .text = opening });

            const expected = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, pair });
            defer std.testing.allocator.free(expected);
            try std.testing.expectEqualStrings(expected, editor.buffer.line(0));
            try std.testing.expectEqualDeep(Pos{ .col = start.col + 1 }, editor.sel.head);
            try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);
        }
    }
}

/// Handle a goto-mode key and return to normal or select mode.
fn gotoKey(self: *Editor, key: vaxis.Key, extend: bool) !void {
    if (!extend) {
        self.mode = .normal;
    } else {
        self.mode = .select;
    }
    if (key.matches('g', .{})) {
        self.moveTo(.{ .row = 0, .col = 0 }, extend);
    } else if (key.matches('e', .{})) {
        const row = self.buffer.fileLineCount() - 1;
        self.moveTo(.{ .row = row, .col = 0 }, extend);
    } else if (key.matches('h', .{})) {
        self.moveTo(.{ .row = self.sel.head.row, .col = 0 }, extend);
    } else if (key.matches('l', .{})) {
        self.moveTo(.{ .row = self.sel.head.row, .col = self.buffer.lineLen(self.sel.head.row) }, extend);
    } else if (key.matches('s', .{})) {
        self.moveTo(.{ .row = self.sel.head.row, .col = self.firstNonBlank(self.sel.head.row) }, extend);
    }
}

test "ge handles empty last lines and nonempty last lines" {
    const cases = [_]struct { text: []const u8, expected: Pos }{
        .{ .text = "", .expected = .{} },
        .{ .text = "}\n", .expected = .{} },
        .{ .text = "}\n\n", .expected = .{ .row = 1 } },
        .{ .text = "alpha", .expected = .{} },
        .{ .text = "alpha\nbeta", .expected = .{ .row = 1 } },
        .{ .text = "alpha\nbeta\n", .expected = .{ .row = 1 } },
    };
    for (cases) |case| {
        var editor = try initTestEditor(case.text);
        defer editor.deinit();
        editor.buffer.modified = false;
        const line_count = editor.buffer.lineCount();
        try editor.handleKey(.{ .codepoint = 'g' });
        try editor.handleKey(.{ .codepoint = 'e' });
        try std.testing.expectEqual(Mode.normal, editor.mode);
        try std.testing.expectEqualDeep(case.expected, editor.sel.head);
        try std.testing.expectEqualDeep(case.expected, editor.sel.anchor);
        try std.testing.expect(!editor.buffer.modified);
        try std.testing.expectEqual(line_count, editor.buffer.lineCount());
    }
}

// ---------------------------------------------------------------------------
// Commands and mode transitions
// ---------------------------------------------------------------------------

/// Edit or execute the command line and restore the appropriate mode.
fn commandKey(self: *Editor, key: vaxis.Key, extend: bool) !void {
    if (key.matches(vaxis.Key.escape, .{})) {
        self.mode = .normal;
    } else if (key.matches(vaxis.Key.enter, .{})) {
        try self.runCommand(extend);
        // restore appropriate mode
        self.mode = if (extend) .select else .normal;
    } else if (key.matches(vaxis.Key.backspace, .{})) {
        if (self.cmd.items.len == 0) {
            self.mode = .normal;
        } else {
            _ = self.cmd.pop();
        }
    } else if (key.text) |text| {
        try self.cmd.appendSlice(self.alloc, text);
    }
}

/// Execute a file, quit, or line-number command from the command line.
fn runCommand(self: *Editor, extend: bool) !void {
    self.status.clearRetainingCapacity();
    var it = std.mem.tokenizeScalar(u8, self.cmd.items, ' ');
    const name = it.next() orelse return;
    const arg = it.next();

    if (std.mem.eql(u8, name, "q")) {
        if (self.buffer.modified) {
            try self.setStatus("unsaved changes (use :q! to discard)", .{});
        } else {
            self.should_quit = true;
        }
    } else if (std.mem.eql(u8, name, "q!")) {
        self.should_quit = true;
    } else if (std.mem.eql(u8, name, "w") or std.mem.eql(u8, name, "wq")) {
        if (arg) |path| try self.buffer.setPath(path);
        const written = self.buffer.save(self.io) catch |err| switch (err) {
            error.NoFileName => {
                try self.setStatus("no file name (use :w <path>)", .{});
                return;
            },
            else => return err,
        };
        try self.setStatus("\"{s}\" {d} bytes written", .{ self.buffer.path.?, written });
        if (std.mem.eql(u8, name, "wq")) self.should_quit = true;
    } else {
        // check if command is an integer
        const line_num = std.fmt.parseInt(usize, name, 10) catch {
            try self.setStatus("unknown command: {s}", .{name});
            return;
        };
        const goto_line = if (line_num < self.buffer.lineCount())
            line_num - 1
        else if (line_num == self.buffer.lineCount())
            self.buffer.lineCount() - 2
        else
            self.buffer.lineCount() - 2;
        self.moveTo(.{ .row = goto_line, .col = 0 }, extend);
    }
}

/// Enter normal mode and collapse the selection to its head.
fn enterNormal(self: *Editor) void {
    self.mode = .normal;
    self.sel.collapse();
}

/// Enter insert mode and collapse the selection to its head.
fn enterInsert(self: *Editor) void {
    self.mode = .insert;
    self.sel.collapse();
}

// ---------------------------------------------------------------------------
// Replace mode
// ---------------------------------------------------------------------------

/// Handle replace-mode keys; next key pressed is used to replace all text in selection.
fn replaceKey(self: *Editor, key: vaxis.Key) !void {
    if (key.matches(vaxis.Key.escape, .{})) {
        self.mode = .normal;
    } else {
        // Accept printable ASCII only for now.
        // This includes space and punctuation, ignores Enter/Tab/special keys/non-ASCII
        // and prevents replacement input from introducing new lines.
        // TODO: unicode replacement after adding UTF-8 aware behaviour
        if (key.codepoint < 0x20 or key.codepoint > 0x7e) return;
        const start = self.sel.min();
        const end = self.buffer.posForwardOrEnd(self.sel.max());
        const text = try self.buffer.sliceRange(start, end, self.alloc);
        defer self.alloc.free(text);
        const char: u8 = @intCast(key.codepoint);
        var has_replaceable_bytes = false;
        for (text) |*byte| {
            if (byte.* != '\n') {
                byte.* = char;
                has_replaceable_bytes = true;
            }
        }
        if (has_replaceable_bytes) _ = try self.applyEdit(start, end, text);
        self.mode = .normal;
    }
}

test "replaceKey leaves newline-only and EOF-only selections clean" {
    for ([_]bool{ false, true }) |at_eof| {
        var editor = try initTestEditor(if (at_eof) "ab" else "ab\ncd");
        defer editor.deinit();
        const selected = Pos{ .col = 2 };
        editor.sel = .{ .anchor = selected, .head = selected };
        editor.mode = .replace;
        editor.goal_col = 2;
        try editor.register.appendSlice(editor.alloc, "saved");
        editor.buffer.modified = false;

        try editor.replaceKey(.{ .codepoint = '!' });

        try std.testing.expectEqual(@as(usize, if (at_eof) 1 else 2), editor.buffer.lineCount());
        try std.testing.expectEqualStrings("ab", editor.buffer.line(0));
        if (!at_eof) try std.testing.expectEqualStrings("cd", editor.buffer.line(1));
        try std.testing.expectEqualDeep(Selection{ .anchor = selected, .head = selected }, editor.sel);
        try std.testing.expectEqual(@as(usize, 2), editor.goal_col);
        try std.testing.expectEqual(Mode.normal, editor.mode);
        try std.testing.expectEqualStrings("saved", editor.register.items);
        try std.testing.expect(!editor.buffer.modified);
    }
}

test "replaceKey ignores unsupported input without changing editor state" {
    for ([_]u21{ vaxis.Key.enter, vaxis.Key.tab, vaxis.Key.left, 0xe9 }) |codepoint| {
        var editor = try initTestEditor("ab\ncd");
        defer editor.deinit();
        const original_sel: Selection = .{ .anchor = .{ .row = 1, .col = 1 }, .head = .{} };
        editor.sel = original_sel;
        editor.mode = .replace;
        editor.goal_col = 0;
        try editor.register.appendSlice(editor.alloc, "saved");
        editor.buffer.modified = false;

        try editor.replaceKey(.{ .codepoint = codepoint });

        try std.testing.expectEqual(@as(usize, 2), editor.buffer.lineCount());
        try std.testing.expectEqualStrings("ab", editor.buffer.line(0));
        try std.testing.expectEqualStrings("cd", editor.buffer.line(1));
        try std.testing.expectEqualDeep(original_sel, editor.sel);
        try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
        try std.testing.expectEqual(Mode.replace, editor.mode);
        try std.testing.expectEqualStrings("saved", editor.register.items);
        try std.testing.expect(!editor.buffer.modified);
    }
}

test "replaceKey preserves editor state at every multiline replacement allocation failure" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = failing.allocator();
        var editor: Editor = .{ .alloc = alloc, .io = undefined, .buffer = try .init(alloc) };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "ab\ncd");
        try editor.register.appendSlice(alloc, "saved");
        const original_sel: Selection = .{ .anchor = .{ .row = 1, .col = 1 }, .head = .{} };
        editor.sel = original_sel;
        editor.mode = .replace;
        editor.goal_col = 0;
        editor.buffer.modified = false;
        failing.fail_index = failing.alloc_index + offset;

        if (editor.replaceKey(.{ .codepoint = '!' })) |_| {
            try std.testing.expectEqual(@as(usize, 2), editor.buffer.lineCount());
            try std.testing.expectEqualStrings("!!", editor.buffer.line(0));
            try std.testing.expectEqualStrings("!!", editor.buffer.line(1));
            try std.testing.expectEqualDeep(original_sel, editor.sel);
            try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
            try std.testing.expectEqual(Mode.normal, editor.mode);
            try std.testing.expectEqualStrings("saved", editor.register.items);
            try std.testing.expect(editor.buffer.modified);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(@as(usize, 2), editor.buffer.lineCount());
            try std.testing.expectEqualStrings("ab", editor.buffer.line(0));
            try std.testing.expectEqualStrings("cd", editor.buffer.line(1));
            try std.testing.expectEqualDeep(original_sel, editor.sel);
            try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
            try std.testing.expectEqual(Mode.replace, editor.mode);
            try std.testing.expectEqualStrings("saved", editor.register.items);
            try std.testing.expect(!editor.buffer.modified);
        }
    }
}

test "replaceKey preserves newlines and selection direction in multiline replacement" {
    for ([_]bool{ false, true }) |reverse| {
        var editor = try initTestEditor("ab\ncd");
        defer editor.deinit();
        editor.mode = .replace;
        editor.sel = .{ .anchor = .{}, .head = .{ .row = 1, .col = 1 } };
        if (reverse) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
        const original_sel = editor.sel;
        editor.goal_col = editor.sel.head.col;
        const original_goal = editor.goal_col;
        try editor.register.appendSlice(editor.alloc, "saved register");
        editor.buffer.modified = false;

        try editor.replaceKey(.{ .codepoint = '!' });

        try std.testing.expectEqual(@as(usize, 2), editor.buffer.lineCount());
        try std.testing.expectEqualStrings("!!", editor.buffer.line(0));
        try std.testing.expectEqualStrings("!!", editor.buffer.line(1));
        try std.testing.expectEqualDeep(original_sel, editor.sel);
        try std.testing.expectEqual(original_goal, editor.goal_col);
        try std.testing.expectEqual(Mode.normal, editor.mode);
        try std.testing.expectEqualStrings("saved register", editor.register.items);
        try std.testing.expect(editor.buffer.modified);
    }
}

test "replaceKey works for width 1 selections" {
    var editor = try initTestEditor("Hello");
    defer editor.deinit();
    try simulateKeySequence(&editor, "rh");
    try expectSelectedText(&editor, "h");
    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
}

test "replaceKey works for width > 1 selections" {
    var editor = try initTestEditor("Hello");
    defer editor.deinit();
    try simulateKeySequence(&editor, "wr!");
    try expectSelectedText(&editor, "!!!!!");
    try std.testing.expectEqualStrings("!!!!!", editor.buffer.line(0));
}

// ---------------------------------------------------------------------------
// Numeric counts
// ---------------------------------------------------------------------------

/// Consume the pending decimal count, treating an absent or zero count as one.
fn parseCount(self: *Editor) !usize {
    defer self.count.clearRetainingCapacity();
    if (self.count.items.len == 0) {
        return 1;
    }
    const num = try std.fmt.parseInt(usize, self.count.items, 10);
    // to avoid having to handle special case of 0
    if (num == 0) return 1;
    return num;
}

test "count works with h,j,k,l,w,e,b,x in normal mode" {
    var editor = try initTestEditor("Hello world from Calliope!\nThis is cool!\nLike really cool!\nYay!");
    defer editor.deinit();
    const key_sequences = [_][]const u8{ "6l", "5h", "2j", "3k", "3w", "2e", "4b", "3x" };
    const expected_selections = [_][]const u8{ "w", "e", "i", "e", "from ", "!", "Hello ", "Hello world from Calliope!\nThis is cool!\nLike really cool!\n" };
    for (expected_selections, key_sequences) |expected, sequence| {
        try simulateKeySequence(&editor, sequence);
        try expectSelectedText(&editor, expected);
    }
}

test "count works with h,j,k,l,w,e,b,x in select mode" {
    var editor = try initTestEditor("Hello world from Calliope!\nThis is cool!\nLike really cool!\nYay!");
    defer editor.deinit();
    const key_sequences = [_][]const u8{ "6l", "5h", "2j", "3k", "3w", "2e", "4b", "3x" };
    const expected_selections = [_][]const u8{ "Hello w", "He", "Hello world from Calliope!\nThis is cool!\nLi", "He", "Hello world from ", "Hello world from Calliope!", "H", "Hello world from Calliope!\nThis is cool!\nLike really cool!\n" };
    // enter select mode
    editor.mode = .select;
    for (expected_selections, key_sequences) |expected, sequence| {
        try simulateKeySequence(&editor, sequence);
        try expectSelectedText(&editor, expected);
    }
}

test "escape key invalidates count" {
    var editor = try initTestEditor("Hello from Calliope!");
    defer editor.deinit();
    try simulateKeySequence(&editor, "2");
    try std.testing.expectEqual(1, editor.count.items.len);
    try std.testing.expectEqual('2', editor.count.items[0]);
    try editor.handleKey(.{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(0, editor.count.items.len);
}

// ---------------------------------------------------------------------------
// Cursor movement
// ---------------------------------------------------------------------------

/// Move the cursor (the selection head) to `pos`. When `extend` is false
/// the anchor follows, collapsing the selection.
fn moveTo(self: *Editor, pos: Pos, extend: bool) void {
    self.status.clearRetainingCapacity();
    self.sel.head = self.buffer.clamp(pos);
    if (!extend) self.sel.anchor = self.sel.head;
    self.goal_col = self.sel.head.col;
}

test "motions dismiss status while ignored startup keys preserve it" {
    var editor = try initTestEditor("hello world\nnext line");
    defer editor.deinit();
    try editor.setStatus("opening message", .{});
    try editor.handleKey(.{ .codepoint = vaxis.Key.f3 });
    try std.testing.expectEqualStrings("opening message", editor.status.items);

    for ([_]Mode{ .normal, .select }) |mode| {
        for ([_]u21{ 'h', 'j', 'k', 'l', 'w', 'e', 'b', 'x', vaxis.Key.down }) |key| {
            editor.mode = mode;
            editor.sel = .{};
            try editor.setStatus("bytes written", .{});
            try editor.handleKey(.{ .codepoint = key });
            try std.testing.expectEqual(@as(usize, 0), editor.status.items.len);
        }
    }
}

/// Step left by one byte or across a line boundary, stopping at buffer start.
fn posLeftOnce(self: *Editor, pos: Pos) Pos {
    if (pos.col > 0) return .{ .row = pos.row, .col = pos.col - 1 };
    if (pos.row > 0) return .{ .row = pos.row - 1, .col = self.buffer.lineLen(pos.row - 1) };
    return pos;
}

/// Step left `count` times, stopping at buffer start.
fn posLeft(self: *Editor, pos: Pos, count: usize) Pos {
    std.debug.assert(count > 0);
    var new_pos: Pos = pos;
    for (0..count) |_| new_pos = self.posLeftOnce(new_pos);
    return new_pos;
}

/// Step right by one byte or across a line boundary, stopping at buffer end.
fn posRightOnce(self: *Editor, pos: Pos) Pos {
    if (pos.col < self.buffer.lineLen(pos.row)) {
        return .{ .row = pos.row, .col = pos.col + 1 };
    }
    if (pos.row + 1 < self.buffer.lineCount()) {
        return .{ .row = pos.row + 1, .col = 0 };
    }
    return pos;
}

/// Step right `count` times, stopping at buffer end.
fn posRight(self: *Editor, pos: Pos, count: usize) Pos {
    std.debug.assert(count > 0);
    var new_pos: Pos = pos;
    for (0..count) |_| new_pos = self.posRightOnce(new_pos);
    return new_pos;
}

test "right motion reaches trailing empty line and stops at EOF" {
    for ([_][]const u8{ "}", "}\n", "" }) |text| {
        var editor: Editor = .{
            .alloc = std.testing.allocator,
            .io = undefined,
            .buffer = try .init(std.testing.allocator),
        };
        defer editor.deinit();
        const end = try editor.buffer.insertText(.{}, text);
        if (text.len > 0) {
            try editor.handleKey(.{ .codepoint = 'l' });
            try std.testing.expectEqualDeep(Pos{ .col = 1 }, editor.sel.head);
            if (std.mem.endsWith(u8, text, "\n")) {
                try editor.handleKey(.{ .codepoint = 'l' });
                try std.testing.expectEqualDeep(Pos{ .row = 1 }, editor.sel.head);
            }
        }
        for (0..3) |_| try editor.handleKey(.{ .codepoint = 'l' });
        try std.testing.expectEqualDeep(end, editor.sel.head);
    }
}

/// Move by a signed row offset while retaining the desired column.
fn moveVertical(self: *Editor, delta: isize, extend: bool) void {
    const head = self.sel.head;
    const row_i: isize = @as(isize, @intCast(head.row)) + delta;
    const last: isize = @intCast(self.buffer.lineCount() - 1);
    const row: usize = @intCast(std.math.clamp(row_i, 0, last));
    const goal = self.goal_col;
    self.moveTo(.{ .row = row, .col = goal }, extend);
    // moveTo clamps the column; remember the column we aimed for.
    self.goal_col = goal;
}

test "numeric count moves the requested number of lines" {
    var editor = try initTestEditor("one\ntwo\nthree\nfour");
    defer editor.deinit();

    try editor.handleKey(.{ .codepoint = '2' });
    try editor.handleKey(.{ .codepoint = 'j' });

    try std.testing.expectEqual(@as(usize, 2), editor.sel.head.row);
    try std.testing.expectEqual(@as(usize, 0), editor.count.items.len);
}

/// Move fifteen rows in the given direction, optionally extending the selection.
fn halfPage(self: *Editor, sign: isize, extend: bool) void {
    // Roughly half a screen; the exact height lives in draw(), a plain
    // number keeps the key handler independent of the terminal size.
    const jump: isize = 15;
    self.moveVertical(sign * jump, extend);
}

/// Find the first non-space byte in a line, or return zero for an all-space line.
fn firstNonBlank(self: *Editor, row: usize) usize {
    const l = self.buffer.line(row);
    for (l, 0..) |ch, i| {
        if (ch != ' ') return i;
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Word motions
// ---------------------------------------------------------------------------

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
const WordKind = enum {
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
fn classAt(self: *Editor, pos: Pos) CharClass {
    const l = self.buffer.line(pos.row);
    if (pos.col >= l.len) return .space;
    return classify(l[pos.col]);
}

/// Report whether a position is at its line's implicit newline.
fn isNewline(self: *Editor, pos: Pos) bool {
    return pos.col == self.buffer.lineLen(pos.row);
}

/// Report a word boundary between positions, normally adjacent in a motion.
/// Short words split at any class change; long words split only when entering
/// or leaving the space class. For example, `o -> .` in `foo.bar` is a short-word
/// boundary but not a long-word boundary.
/// Entering or leaving a newline is a boundary for both kinds, even next to
/// indentation spaces. Motion loops decide which boundaries end a selection.
fn wordBoundary(self: *Editor, a: Pos, b: Pos, kind: WordKind) bool {
    if (self.isNewline(a) != self.isNewline(b)) return true;

    const ca = self.classAt(a);
    const cb = self.classAt(b);

    return switch (kind) {
        .short => ca != cb,
        .long => (ca == .space) != (cb == .space),
    };
}

/// `w/W`: select toward the next short/long word start, stopping at newline boundaries.
fn wordForwardOnce(self: *Editor, extend: bool, kind: WordKind) void {
    self.status.clearRetainingCapacity();
    var previous = self.sel.head;
    var next = self.buffer.posForward(previous) orelse return;
    var anchor = if (extend) self.sel.anchor else previous;

    // Helix skips initial newlines and starts a fresh selection on the
    // following line. Indentation is a separate step before its first word.
    while (next.col == self.buffer.lineLen(next.row)) {
        previous = next;
        next = self.buffer.posForward(next) orelse return;
        if (!extend) anchor = next;
    }
    if (previous.col == self.buffer.lineLen(previous.row) and !extend) anchor = next;

    const start = next;
    while (true) {
        const boundary = self.wordBoundary(previous, next, kind) and
            (next.col == self.buffer.lineLen(next.row) or self.classAt(next) != .space);
        if (boundary) {
            if (Pos.eql(next, start)) {
                if (!extend) anchor = next;
            } else {
                break;
            }
        }
        previous = next;
        next = self.buffer.posForward(next) orelse break;
    }
    self.sel = .{ .anchor = anchor, .head = previous };
    self.goal_col = previous.col;
}

/// Repeat `w/W` for the chosen word kind; `extend` retains the existing anchor.
fn wordForward(self: *Editor, extend: bool, count: usize, kind: WordKind) void {
    std.debug.assert(count > 0);
    for (0..count) |_| self.wordForwardOnce(extend, kind);
}

test "repeated w does not select the previous trailing space" {
    var editor = try initTestEditor("pub const Mode = enum {");
    defer editor.deinit();

    const expected = [_][]const u8{ "pub ", "const ", "Mode ", "= ", "enum " };
    for (expected) |word| {
        try editor.handleKey(.{ .codepoint = 'w' });
        try expectSelectedText(&editor, word);
        try std.testing.expectEqual(editor.sel.head.col, editor.goal_col);
    }
}

test "w separates punctuation and indentation at newline boundaries" {
    var editor = try initTestEditor("pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    defer editor.deinit();

    const expected = [_][]const u8{
        "pub ", "const ", "Mode ", "= ",   "enum ",  "{",
        "    ", "normal", ",",     "    ", "insert", ",",
        "    ", "select", ",",     "    ", "goto",   ", ",
        "// ",
    };
    for (expected) |word| {
        try editor.handleKey(.{ .codepoint = 'w' });
        try expectSelectedText(&editor, word);
    }
}

test "repeated w in select mode selects multiple words" {
    var editor = try initTestEditor("Hello world from Calliope! This is cool!");
    defer editor.deinit();
    const expected = "Hello world from Calliope";
    // enter select mode
    editor.mode = .select;
    // press `w` 4 times
    for (0..4) |_| try editor.handleKey(.{ .codepoint = 'w' });
    try expectSelectedText(&editor, expected);
}

test "W includes punctuation within a long word" {
    var editor = try initTestEditor("foo.bar(x) next");
    defer editor.deinit();

    try simulateKeySequence(&editor, "W");

    try expectSelectedText(&editor, "foo.bar(x) ");
    try std.testing.expectEqualDeep(Pos{ .col = 10 }, editor.sel.head);
}

test "W separates punctuation and indentation at newline boundaries" {
    var editor = try initTestEditor("pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    defer editor.deinit();

    const expected = [_][]const u8{ "pub ", "const ", "Mode ", "= ", "enum ", "{", "    ", "normal,", "    ", "insert,", "    ", "select,", "    ", "goto, ", "// ", "minor" };
    for (expected) |word| {
        try editor.handleKey(.{ .codepoint = 'W' });
        try expectSelectedText(&editor, word);
    }
}

test "repeated W in select mode selects multiple words including punctuation" {
    var editor = try initTestEditor("Hello world from Calliope! This is cool!");
    defer editor.deinit();
    const expected = "Hello world from Calliope! ";
    // enter select mode
    editor.mode = .select;
    // press `W` 4 times
    for (0..4) |_| try editor.handleKey(.{ .codepoint = 'W' });
    try expectSelectedText(&editor, expected);
}

/// `e/E`: select to the next short/long word end, skipping initial newlines.
fn wordEndOnce(self: *Editor, extend: bool, kind: WordKind) void {
    self.status.clearRetainingCapacity();
    var previous = self.sel.head;
    var next = self.buffer.posForward(previous) orelse return;
    var anchor = if (extend) self.sel.anchor else previous;

    while (self.isNewline(next)) {
        previous = next;
        next = self.buffer.posForward(next) orelse return;
        if (!extend) anchor = next;
    }
    if (self.isNewline(previous) and !extend) anchor = next;

    const start = next;
    while (true) {
        const boundary = self.wordBoundary(previous, next, kind) and
            (self.classAt(previous) != .space or self.isNewline(previous) or self.isNewline(next));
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
        next = self.buffer.posForward(next) orelse break;
    }
    self.sel = .{ .anchor = anchor, .head = previous };
    self.goal_col = previous.col;
}

/// Repeat `e/E` for the chosen word kind; `extend` retains the existing anchor.
fn wordEnd(self: *Editor, extend: bool, count: usize, kind: WordKind) void {
    std.debug.assert(count > 0);
    for (0..count) |_| self.wordEndOnce(extend, kind);
}

test "e selects successive word ends" {
    var editor = try initTestEditor("pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor mode ");
    defer editor.deinit();

    const expected = [_][]const u8{
        "pub",        " const", " Mode",      " =",     " enum",      " {",
        "    normal", ",",      "    insert", ",",      "    select", ",",
        "    goto",   ",",      " //",        " minor", " mode",
    };
    for (expected) |word| {
        try editor.handleKey(.{ .codepoint = 'e' });
        try expectSelectedText(&editor, word);
        try std.testing.expectEqual(editor.sel.head.col, editor.goal_col);
    }
}

test "e from within a word includes the cursor and skips initial blank lines" {
    var editor = try initTestEditor("alpha\n\n    beta ");
    defer editor.deinit();
    editor.moveTo(.{ .col = 2 }, false);
    const expected = [_][]const u8{ "pha", "    beta" };
    for (expected) |word| {
        editor.wordEnd(false, 1, .short);
        try expectSelectedText(&editor, word);
    }
}

test "repeated e in select mode selects multiple words" {
    var editor = try initTestEditor("Hello world from Calliope! This is cool!");
    defer editor.deinit();
    const expected = "Hello world from";
    // enter select mode
    editor.mode = .select;
    // press `e` e times
    for (0..3) |_| try editor.handleKey(.{ .codepoint = 'e' });
    try expectSelectedText(&editor, expected);
}

test "E includes punctuation within a long word" {
    var editor = try initTestEditor("foo.bar(x) next");
    defer editor.deinit();

    try simulateKeySequence(&editor, "E");

    try expectSelectedText(&editor, "foo.bar(x)");
    try std.testing.expectEqualDeep(Pos{ .col = 9 }, editor.sel.head);
}

test "E separates punctuation and indentation at newline boundaries" {
    var editor = try initTestEditor("pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    defer editor.deinit();

    const expected = [_][]const u8{ "pub", " const", " Mode", " =", " enum", " {", "    normal,", "    insert,", "    select,", "    goto,", " //", " minor" };
    for (expected) |word| {
        try editor.handleKey(.{ .codepoint = 'E' });
        try expectSelectedText(&editor, word);
    }
}

test "repeated E in select mode selects multiple words including punctuation" {
    var editor = try initTestEditor("Hello world from Calliope! This is cool!");
    defer editor.deinit();
    const expected = "Hello world from Calliope!";
    // enter select mode
    editor.mode = .select;
    // press `E` 4 times
    for (0..4) |_| try editor.handleKey(.{ .codepoint = 'E' });
    try expectSelectedText(&editor, expected);
}

/// `b/B`: select to the previous short/long word start, stopping at newline boundaries.
fn wordBackwardOnce(self: *Editor, extend: bool, kind: WordKind) void {
    self.status.clearRetainingCapacity();
    var previous = self.sel.head;
    var next = self.buffer.posBackward(previous) orelse return;
    var anchor = if (extend) self.sel.anchor else previous;

    // Cross initial newlines without including them in the new selection.
    while (self.isNewline(next)) {
        previous = next;
        next = self.buffer.posBackward(next) orelse return;
        if (!extend) anchor = next;
    }
    if (self.isNewline(previous) and !extend) anchor = next;

    const start = next;
    while (true) {
        const boundary = self.wordBoundary(previous, next, kind) and
            (self.classAt(previous) != .space or self.isNewline(previous) or self.isNewline(next));
        if (boundary) {
            if (Pos.eql(next, start)) {
                // The old cursor belongs to the selection we just left.
                if (!extend) anchor = next;
            } else {
                break;
            }
        }
        previous = next;
        next = self.buffer.posBackward(next) orelse break;
    }
    self.sel = .{ .anchor = anchor, .head = previous };
    self.goal_col = previous.col;
}

/// Repeat `b/B` for the chosen word kind; `extend` retains the existing anchor.
fn wordBackward(self: *Editor, extend: bool, count: usize, kind: WordKind) void {
    std.debug.assert(count > 0);
    for (0..count) |_| self.wordBackwardOnce(extend, kind);
}

test "b separates words indentation and punctuation" {
    var editor = try initTestEditor("pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    defer editor.deinit();
    // Start on the comma after goto, as in the Helix portion of the cast.
    editor.moveTo(.{ .row = 4, .col = 8 }, false);

    const expected = [_][]const u8{
        "goto",   "    ", ",",     "select", "    ", ",",
        "insert", "    ", ",",     "normal", "    ", "{",
        "enum ",  "= ",   "Mode ", "const ", "pub ",
    };
    for (expected) |word| {
        try editor.handleKey(.{ .codepoint = 'b' });
        try expectSelectedText(&editor, word);
        try std.testing.expectEqual(editor.sel.head.col, editor.goal_col);
    }
    const at_start = editor.sel;
    editor.wordBackward(false, 1, .short);
    try std.testing.expectEqualDeep(at_start, editor.sel);
}

test "b from within a word includes the cursor and skips initial blank lines" {
    var editor = try initTestEditor("alpha\n\n    beta");
    defer editor.deinit();
    editor.moveTo(.{ .row = 2, .col = 6 }, false);
    const expected = [_][]const u8{ "bet", "    ", "alpha" };
    for (expected) |word| {
        editor.wordBackward(false, 1, .short);
        try expectSelectedText(&editor, word);
    }
}

test "repeated b in select mode after w undoes selections" {
    var editor = try initTestEditor("Hello world from Calliope! This is cool!");
    defer editor.deinit();
    const expected = "H";
    // enter select mode
    editor.mode = .select;
    // press `w` 4 times
    for (0..4) |_| try editor.handleKey(.{ .codepoint = 'w' });
    // press `b` 4 times
    for (0..4) |_| try editor.handleKey(.{ .codepoint = 'b' });
    try expectSelectedText(&editor, expected);
}

test "B includes punctuation within a long word" {
    var editor = try initTestEditor("foo.bar(x) next");
    defer editor.deinit();
    editor.moveTo(.{ .col = 9 }, false);

    try simulateKeySequence(&editor, "B");

    try expectSelectedText(&editor, "foo.bar(x)");
    try std.testing.expectEqualDeep(Pos{ .col = 0 }, editor.sel.head);
}

test "B separates words indentation and punctuation" {
    var editor = try initTestEditor("pub const Mode = enum {\n    normal,\n    insert,\n    select,\n    goto, // minor");
    defer editor.deinit();
    // Start on the comma after goto, as in the Helix portion of the cast.
    editor.moveTo(.{ .row = 4, .col = 8 }, false);

    const expected = [_][]const u8{
        "goto,", "    ", "select,", "    ",   "insert,", "    ", "normal,", "    ", "{",
        "enum ", "= ",   "Mode ",   "const ", "pub ",
    };
    for (expected) |word| {
        try editor.handleKey(.{ .codepoint = 'B' });
        try expectSelectedText(&editor, word);
        try std.testing.expectEqual(editor.sel.head.col, editor.goal_col);
    }
    const at_start = editor.sel;
    editor.wordBackward(false, 1, .long);
    try std.testing.expectEqualDeep(at_start, editor.sel);
}

test "B from within a word includes the cursor and skips initial blank lines" {
    var editor = try initTestEditor("alpha\n\n    beta");
    defer editor.deinit();
    editor.moveTo(.{ .row = 2, .col = 6 }, false);
    const expected = [_][]const u8{ "bet", "    ", "alpha" };
    for (expected) |word| {
        editor.wordBackward(false, 1, .long);
        try expectSelectedText(&editor, word);
    }
}

test "repeated B in select mode after W undoes selections" {
    var editor = try initTestEditor("Hello world from Calliope! This is cool!");
    defer editor.deinit();
    const expected = "H";
    // enter select mode
    editor.mode = .select;
    // press `W` 4 times
    for (0..4) |_| try editor.handleKey(.{ .codepoint = 'W' });
    // press `B` 4 times
    for (0..4) |_| try editor.handleKey(.{ .codepoint = 'B' });
    try expectSelectedText(&editor, expected);
}

// ---------------------------------------------------------------------------
// Line selections
// ---------------------------------------------------------------------------

/// `x`: select the whole current line; press again to extend downwards.
fn selectLineOnce(self: *Editor) void {
    self.status.clearRetainingCapacity();
    const lo = self.sel.min();
    var hi = self.sel.max();
    const full_line = self.sel.anchor.col == 0 and
        lo.row == self.sel.anchor.row and
        hi.col >= self.buffer.lineLen(hi.row);
    if (full_line and hi.row + 1 < self.buffer.lineCount()) {
        hi.row += 1;
    }
    self.sel.anchor = .{ .row = lo.row, .col = 0 };
    self.sel.head = .{ .row = hi.row, .col = self.buffer.lineLen(hi.row) };
    self.goal_col = self.sel.head.col;
}

/// Repeat whole-line selection `count` times.
fn selectLine(self: *Editor, count: usize) void {
    std.debug.assert(count > 0);
    for (0..count) |_| self.selectLineOnce();
}

/// `X`: Extend selection to line bounds.
fn extendToLineBounds(self: *Editor) void {
    self.status.clearRetainingCapacity();
    const reversed = Pos.lessThan(self.sel.head, self.sel.anchor);
    const lo = self.sel.min();
    const hi = self.sel.max();
    self.sel.anchor = .{ .row = lo.row, .col = 0 };
    self.sel.head = .{ .row = hi.row, .col = self.buffer.lineLen(hi.row) };
    if (reversed) std.mem.swap(Pos, &self.sel.anchor, &self.sel.head);
}

test "extending to line bounds works in normal mode" {
    var editor = try initTestEditor("Hello from Calliope!\nThis is cool!\nLike really cool!\nYay!");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .row = 1, .col = 3 }, .head = .{ .row = 2, .col = 7 } };
    try simulateKeySequence(&editor, "X");
    try expectSelectedText(&editor, "This is cool!\nLike really cool!\n");
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, editor.sel.head);
    // press X again to ensure nothing changes
    try simulateKeySequence(&editor, "X");
    try expectSelectedText(&editor, "This is cool!\nLike really cool!\n");
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, editor.sel.head);
}

test "extending to line bounds works in select mode" {
    var editor = try initTestEditor("Hello from Calliope!\nThis is cool!\nLike really cool!\nYay!");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .row = 1, .col = 3 }, .head = .{ .row = 2, .col = 7 } };
    editor.mode = .select;
    try simulateKeySequence(&editor, "X");
    try expectSelectedText(&editor, "This is cool!\nLike really cool!\n");
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, editor.sel.head);
    // press X again to ensure nothing changes
    try simulateKeySequence(&editor, "X");
    try expectSelectedText(&editor, "This is cool!\nLike really cool!\n");
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, editor.sel.head);
}

test "extending to line bounds works in normal mode when head is before anchor" {
    var editor = try initTestEditor("Hello from Calliope!\nThis is cool!\nLike really cool!\nYay!");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .row = 1, .col = 3 }, .head = .{ .row = 2, .col = 7 } };
    // reverse
    std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
    try simulateKeySequence(&editor, "X");
    try expectSelectedText(&editor, "This is cool!\nLike really cool!\n");
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, editor.sel.anchor);
    // press X again to ensure nothing changes
    try simulateKeySequence(&editor, "X");
    try expectSelectedText(&editor, "This is cool!\nLike really cool!\n");
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, editor.sel.anchor);
}

test "extending to line bounds works in select mode when head is before anchor" {
    var editor = try initTestEditor("Hello from Calliope!\nThis is cool!\nLike really cool!\nYay!");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .row = 1, .col = 3 }, .head = .{ .row = 2, .col = 7 } };
    std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
    editor.mode = .select;
    try simulateKeySequence(&editor, "X");
    try expectSelectedText(&editor, "This is cool!\nLike really cool!\n");
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, editor.sel.anchor);
    // press X again to ensure nothing changes
    try simulateKeySequence(&editor, "X");
    try expectSelectedText(&editor, "This is cool!\nLike really cool!\n");
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, editor.sel.anchor);
}

/// `Alt-x`: Shrink selection to line bounds.
fn shrinkToLineBounds(self: *Editor) void {
    self.status.clearRetainingCapacity();
    // if selection is only on one line do nothing
    if (self.sel.anchor.row == self.sel.head.row) return;
    const reversed = Pos.lessThan(self.sel.head, self.sel.anchor);
    var lo = self.sel.min();
    var hi = self.sel.max();
    if (lo.col != 0 and lo.row + 1 < self.buffer.lineCount()) {
        lo.row += 1;
        lo.col = 0;
    }
    if (lo.row == hi.row and hi.col < self.buffer.lineLen(hi.row)) {
        hi.col = 0;
    } else if (hi.col < self.buffer.lineLen(hi.row) and hi.row - 1 >= 0) {
        hi.row -= 1;
        hi.col = self.buffer.lineLen(hi.row);
    }
    self.sel.anchor = lo;
    self.sel.head = hi;
    if (reversed) std.mem.swap(Pos, &self.sel.anchor, &self.sel.head);
}

test "shrinking to line bounds works in normal mode" {
    try expectShrinkToLineBounds(.normal, false);
}

test "shrinking to line bounds works in select mode" {
    try expectShrinkToLineBounds(.select, false);
}

test "shrinking to line bounds works in normal mode when head is before anchor" {
    try expectShrinkToLineBounds(.normal, true);
}

test "shrinking to line bounds works in select mode when head is before anchor" {
    try expectShrinkToLineBounds(.select, true);
}

fn expectShrinkToLineBounds(mode: Mode, reversed: bool) !void {
    var editor = try initTestEditor("Hello from Calliope!\nThis is cool!\nLike really cool!\nYay!");
    defer editor.deinit();
    editor.mode = mode;
    editor.sel = .{ .anchor = .{ .row = 0, .col = 3 }, .head = .{ .row = 3, .col = 2 } };
    var expected: Selection = .{ .anchor = .{ .row = 1, .col = 0 }, .head = .{ .row = 2, .col = 17 } };
    if (reversed) {
        std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
        std.mem.swap(Pos, &expected.anchor, &expected.head);
    }
    // Repeating Alt-x on whole lines must leave the selection unchanged.
    for (0..2) |_| {
        try editor.handleKey(.{ .codepoint = 'x', .mods = .{ .alt = true } });
        try expectSelectedText(&editor, "This is cool!\nLike really cool!\n");
        try std.testing.expectEqualDeep(expected, editor.sel);
        try std.testing.expectEqual(mode, editor.mode);
    }
}

test "shrinking to line bounds only removes partially selected edge lines" {
    const cases = .{
        .{ Pos{ .row = 0, .col = 2 }, Pos{ .row = 2, .col = 5 }, Pos{ .row = 1, .col = 0 }, Pos{ .row = 2, .col = 5 }, "beta\ngamma\n" },
        .{ Pos{ .row = 0, .col = 0 }, Pos{ .row = 2, .col = 2 }, Pos{ .row = 0, .col = 0 }, Pos{ .row = 1, .col = 4 }, "alpha\nbeta\n" },
        .{ Pos{ .row = 0, .col = 0 }, Pos{ .row = 2, .col = 5 }, Pos{ .row = 0, .col = 0 }, Pos{ .row = 2, .col = 5 }, "alpha\nbeta\ngamma\n" },
        .{ Pos{ .row = 0, .col = 2 }, Pos{ .row = 2, .col = 2 }, Pos{ .row = 1, .col = 0 }, Pos{ .row = 1, .col = 4 }, "beta\n" },
    };
    inline for (cases) |case| {
        for ([_]Mode{ .normal, .select }) |mode| {
            for ([_]bool{ false, true }) |reversed| {
                var editor = try initTestEditor("alpha\nbeta\ngamma\ndelta");
                defer editor.deinit();
                editor.mode = mode;
                editor.sel = .{ .anchor = case[0], .head = case[1] };
                var expected: Selection = .{ .anchor = case[2], .head = case[3] };
                if (reversed) {
                    std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
                    std.mem.swap(Pos, &expected.anchor, &expected.head);
                }
                try editor.handleKey(.{ .codepoint = 'x', .mods = .{ .alt = true } });
                try expectSelectedText(&editor, case[4]);
                try std.testing.expectEqualDeep(expected, editor.sel);
            }
        }
    }
}

test "shrinking to line bounds leaves single-line selections unchanged" {
    for ([_]Mode{ .normal, .select }) |mode| {
        for ([_]bool{ false, true }) |reversed| {
            var editor = try initTestEditor("alpha\nbeta\ngamma");
            defer editor.deinit();
            editor.mode = mode;
            editor.sel = .{ .anchor = .{ .row = 1, .col = 1 }, .head = .{ .row = 1, .col = 2 } };
            if (reversed) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
            const expected = editor.sel;
            try editor.handleKey(.{ .codepoint = 'x', .mods = .{ .alt = true } });
            try std.testing.expectEqualDeep(expected, editor.sel);
            try expectSelectedText(&editor, "et");
        }
    }
}

test "shrinking to line bounds behaves correctly when partially selected only two lines" {
    for ([_]Mode{ .normal, .select }) |mode| {
        for ([_]bool{ false, true }) |reversed| {
            var editor = try initTestEditor("alpha\nbeta\ngamma\ndelta");
            defer editor.deinit();
            editor.mode = mode;
            editor.sel = .{ .anchor = .{ .row = 1, .col = 1 }, .head = .{ .row = 2, .col = 3 } };
            if (reversed) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
            try editor.handleKey(.{ .codepoint = 'x', .mods = .{ .alt = true } });
            const expected_pos = Pos{ .col = 0, .row = 2 };
            const expected_sel = Selection{ .anchor = expected_pos, .head = expected_pos };
            try std.testing.expectEqualDeep(expected_sel, editor.sel);
            try expectSelectedText(&editor, "g");
        }
    }
}

// ---------------------------------------------------------------------------
// Text changes and selection remapping
// ---------------------------------------------------------------------------

/// Owned text and byte-position metadata for one edit, intended for future history.
/// Removed bytes describe [start, old_end) before the edit; inserted bytes describe
/// [start, inserted_end) afterward. Both slices are independent allocator-owned
/// copies, not views into buffer storage. This record does not capture editor state
/// or transaction grouping, and is not yet connected to recording or replay.
/// Treat assignment as an ownership transfer: only one owner may deinitialize it.
const EditRecord = struct {
    /// Start boundary shared by the original and resulting document ranges.
    start: Pos,
    /// Exclusive endpoint of inserted bytes in the resulting document.
    inserted_end: Pos,
    /// Exclusive endpoint of removed bytes in the original document.
    old_end: Pos,
    /// Exact removed bytes, including actual newlines but no synthetic EOF newline.
    removed: []u8,
    /// Exact replacement bytes; empty for deletion.
    inserted: []u8,

    fn init(alloc: std.mem.Allocator, buffer: *const Buffer, start: Pos, end: Pos, replacement_text: []const u8) !EditRecord {
        const removed = try buffer.sliceRange(start, end, alloc);
        errdefer alloc.free(removed);
        const inserted = try alloc.dupe(u8, replacement_text);
        return .{
            .start = start,
            // we do not yet know the inserted_end so initialize to `start`
            .inserted_end = start,
            .old_end = end,
            .removed = removed,
            .inserted = inserted,
        };
    }

    /// Free both owned slices using their allocating allocator. Call exactly once;
    /// the record and any borrowed views of its bytes are invalid afterward.
    fn deinit(self: *EditRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.removed);
        allocator.free(self.inserted);
        self.* = undefined;
    }
};

test "EditRecord owns its text and releases it on cleanup" {
    const alloc = std.testing.allocator;
    var edit_record: EditRecord = record: {
        const removed = try alloc.dupe(u8, "ell");
        errdefer alloc.free(removed);
        const inserted = try alloc.dupe(u8, "XY");
        // Leaving this block transfers both allocations to the record. The
        // errdefer above only handles failure while preparing the second slice.
        break :record .{
            .inserted_end = .{ .col = 3 },
            .start = .{ .col = 1 },
            .old_end = .{ .col = 4 },
            .inserted = inserted,
            .removed = removed,
        };
    };
    defer edit_record.deinit(alloc);
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, edit_record.start);
    try std.testing.expectEqualDeep(Pos{ .col = 4 }, edit_record.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, edit_record.inserted_end);
    try std.testing.expectEqualStrings("XY", edit_record.inserted);
    try std.testing.expectEqualStrings("ell", edit_record.removed);
}

test "EditRecord.init captures exact bytes and owns independent copies" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "ab\ncd");
    try buffer.setPath("original.txt");
    buffer.modified = false;
    var replacement = [_]u8{ 'X', '\n', 'Y' };
    const start = Pos{ .col = 1 };
    const end = Pos{ .row = 1, .col = 1 };
    var record = try EditRecord.init(alloc, &buffer, start, end, &replacement);
    defer record.deinit(alloc);

    try std.testing.expectEqualDeep(start, record.start);
    try std.testing.expectEqualDeep(end, record.old_end);
    try std.testing.expectEqualDeep(start, record.inserted_end);
    try std.testing.expectEqualStrings("b\nc", record.removed);
    try std.testing.expectEqualStrings("X\nY", record.inserted);
    try std.testing.expectEqualStrings("ab", buffer.line(0));
    try std.testing.expectEqualStrings("cd", buffer.line(1));
    try std.testing.expectEqualStrings("original.txt", buffer.path.?);
    try std.testing.expect(!buffer.modified);

    replacement[0] = 'Z';
    _ = try buffer.replaceRange(.{}, .{ .row = 1, .col = 2 }, "changed");
    try std.testing.expectEqualStrings("b\nc", record.removed);
    try std.testing.expectEqualStrings("X\nY", record.inserted);
}

test "EditRecord.init captures whole document without synthetic EOF newline" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "ab\ncd", "ab\n\n", "" }) |original| {
        var buffer = try Buffer.init(alloc);
        defer buffer.deinit();
        _ = try buffer.insertText(.{}, original);
        const last_row = buffer.lineCount() - 1;
        const eof = Pos{ .row = last_row, .col = buffer.lineLen(last_row) };
        var empty: [0]u8 = .{};
        var record = try EditRecord.init(alloc, &buffer, .{}, eof, &empty);
        defer record.deinit(alloc);
        try std.testing.expectEqualStrings(original, record.removed);
        try std.testing.expectEqualStrings("", record.inserted);
        try std.testing.expectEqualDeep(eof, record.old_end);
        try std.testing.expectEqualDeep(Pos{}, record.inserted_end);
    }
}

test "EditRecord.init accepts insertion at EOF and rejects invalid ranges" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "hello");
    buffer.modified = false;
    var replacement = [_]u8{'!'};
    const eof = Pos{ .col = 5 };
    var record = try EditRecord.init(alloc, &buffer, eof, eof, &replacement);
    defer record.deinit(alloc);
    try std.testing.expectEqualStrings("", record.removed);
    try std.testing.expectEqualStrings("!", record.inserted);
    try std.testing.expectEqualDeep(eof, record.inserted_end);
    try std.testing.expectError(error.InvalidRange, EditRecord.init(alloc, &buffer, .{ .col = 4 }, .{ .col = 1 }, &replacement));
    try std.testing.expectError(error.InvalidRange, EditRecord.init(alloc, &buffer, .{}, .{ .col = 6 }, &replacement));
    try std.testing.expectEqualStrings("hello", buffer.line(0));
    try std.testing.expect(!buffer.modified);
}

test "EditRecord.init preserves buffer state at every preparation allocation failure" {
    var buffer = try Buffer.init(std.testing.allocator);
    defer buffer.deinit();
    _ = try buffer.insertText(.{}, "ab\ncd");
    try buffer.setPath("original.txt");
    buffer.modified = false;
    var replacement = [_]u8{ 'X', '\n', 'Y' };
    const start = Pos{ .col = 1 };
    const end = Pos{ .row = 1, .col = 1 };
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
        const alloc = failing.allocator();
        failing.fail_index = offset;
        const prepared = EditRecord.init(alloc, &buffer, start, end, &replacement);
        try std.testing.expectEqual(@as(usize, 2), buffer.lineCount());
        try std.testing.expectEqualStrings("ab", buffer.line(0));
        try std.testing.expectEqualStrings("cd", buffer.line(1));
        try std.testing.expectEqualStrings("original.txt", buffer.path.?);
        try std.testing.expect(!buffer.modified);
        if (prepared) |value| {
            var record = value;
            record.deinit(alloc);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

/// Value-only editor state intended for the before/after boundaries of a history
/// transaction. Owns no memory and requires no cleanup. Text, register contents,
/// dirty/revision state, status, and scroll position are deliberately not captured.
const EditorSnapshot = struct {
    /// Inclusive selection with its original anchor/head direction intact.
    sel: Selection,
    /// Preferred byte column for subsequent vertical movement.
    goal_col: usize,
    /// Captured mode; transaction policy determines which mode to capture/restore.
    mode: Mode,

    /// Copy selection, preferred column, and mode without modifying the editor.
    fn capture(editor: *const Editor) EditorSnapshot {
        return .{
            .sel = editor.sel,
            .goal_col = editor.goal_col,
            .mode = editor.mode,
        };
    }

    /// Restore only the captured fields, without allocation, clamping, or text edits.
    /// The caller must first ensure the document matches this snapshot's positions
    /// (for history replay, restore text before restoring its matching snapshot).
    fn restore(self: *const EditorSnapshot, editor: *Editor) void {
        editor.sel = self.sel;
        editor.goal_col = self.goal_col;
        editor.mode = self.mode;
    }
};

test "EditorSnapshot can record and restore Editor state" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    const orig_sel: Selection = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    const orig_goal_col: usize = 1;
    const orig_mode: Mode = .select;
    editor.sel = orig_sel;
    editor.goal_col = orig_goal_col;
    editor.mode = orig_mode;

    const snapshot = EditorSnapshot.capture(&editor);

    editor.sel = .{ .anchor = .{ .col = 2 }, .head = .{ .col = 3 } };
    editor.goal_col = 2;
    editor.mode = .normal;

    snapshot.restore(&editor);
    try std.testing.expectEqualDeep(orig_sel, editor.sel);
    try std.testing.expectEqual(orig_goal_col, editor.goal_col);
    try std.testing.expectEqual(orig_mode, editor.mode);
}

/// Owned edits and editor snapshots intended to form one undo/redo step.
/// Records are stored in application order; each record's original coordinates
/// refer to the document after all preceding records have been applied.
/// Future undo must reverse this order; redo must use the original order.
/// This is an ownership container only: recording, atomic replay, and grouping
/// are not implemented here. Assignment transfers ownership by convention;
/// copied values must not independently deinitialize the same records.
const Transaction = struct {
    /// Owns the list allocation and every record's removed/inserted byte slices.
    edit_records: std.ArrayList(EditRecord) = .empty,
    /// State to restore after undo has restored the pre-transaction text.
    before: EditorSnapshot,
    /// State to restore after redo has restored the post-transaction text.
    after: EditorSnapshot,

    /// Release every record, then the outer list, using their allocating allocator.
    /// Snapshots own no memory. Call exactly once; the transaction is invalid afterward.
    fn deinit(self: *Transaction, alloc: std.mem.Allocator) void {
        for (self.edit_records.items) |*record| record.deinit(alloc);
        self.edit_records.deinit(alloc);
        self.* = undefined;
    }
};

test "Transaction owns ordered edit records and before after snapshots" {
    const alloc = std.testing.allocator;
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    editor.goal_col = 1;
    editor.mode = .select;
    const before = EditorSnapshot.capture(&editor);
    var transaction: Transaction = .{ .before = before, .after = before };
    defer transaction.deinit(alloc);
    // Reserve first so transferring each prepared record cannot fail or leave
    // its owned slices without an owner.
    try transaction.edit_records.ensureTotalCapacity(alloc, 2);

    const first_start = Pos{ .col = 1 };
    const first_end = Pos{ .col = 4 };
    const first = try EditRecord.init(alloc, &editor.buffer, first_start, first_end, "XY");
    transaction.edit_records.appendAssumeCapacity(first);
    transaction.edit_records.items[0].inserted_end = try editor.buffer.replaceRange(first_start, first_end, "XY");

    const second_start = Pos{ .col = 4 };
    const second = try EditRecord.init(alloc, &editor.buffer, second_start, second_start, "!");
    transaction.edit_records.appendAssumeCapacity(second);
    transaction.edit_records.items[1].inserted_end = try editor.buffer.replaceRange(second_start, second_start, "!");
    editor.sel = .{ .anchor = .{ .col = 4 }, .head = .{ .col = 4 } };
    editor.goal_col = 4;
    editor.mode = .normal;
    transaction.after = EditorSnapshot.capture(&editor);

    try std.testing.expectEqual(@as(usize, 2), transaction.edit_records.items.len);
    const recorded_first = transaction.edit_records.items[0];
    try std.testing.expectEqualStrings("ell", recorded_first.removed);
    try std.testing.expectEqualStrings("XY", recorded_first.inserted);
    try std.testing.expectEqualDeep(first_start, recorded_first.start);
    try std.testing.expectEqualDeep(first_end, recorded_first.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, recorded_first.inserted_end);
    const recorded_second = transaction.edit_records.items[1];
    try std.testing.expectEqualStrings("", recorded_second.removed);
    try std.testing.expectEqualStrings("!", recorded_second.inserted);
    try std.testing.expectEqualDeep(second_start, recorded_second.start);
    try std.testing.expectEqualDeep(second_start, recorded_second.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 5 }, recorded_second.inserted_end);
    try std.testing.expectEqualStrings("hXYo!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(EditorSnapshot{
        .sel = .{ .anchor = .{ .col = 4 }, .head = .{ .col = 4 } },
        .goal_col = 4,
        .mode = .normal,
    }, transaction.after);
    // The testing allocator detects leaks if Transaction.deinit fails to free
    // either record's byte slices or the outer list storage.
}

/// Byte-position metadata for one successful half-open range replacement.
/// Owns no text or buffer references; mapping remains usable after storage changes.
const EditResult = struct {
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
    fn mapPos(self: *const EditResult, pos: Pos) Pos {
        return posAfterInsertion(posAfterDeletion(pos, self.start, self.old_end), self.start, self.inserted_end);
    }
};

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

test "applyEdit returns metadata that maps positions in the resulting document" {
    var editor = try initTestEditor("ab\ncd\nef");
    defer editor.deinit();
    const start = Pos{ .col = 1 };
    const old_end = Pos{ .row = 1, .col = 1 };
    const result = try editor.applyEdit(start, old_end, "X\nYZ");
    try std.testing.expectEqualDeep(start, result.start);
    try std.testing.expectEqualDeep(old_end, result.old_end);
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 2 }, result.inserted_end);
    try std.testing.expectEqualStrings("aX", editor.buffer.line(0));
    try std.testing.expectEqualStrings("YZd", editor.buffer.line(1));
    try std.testing.expectEqualStrings("ef", editor.buffer.line(2));
    try std.testing.expectEqualDeep(Pos{}, result.mapPos(.{}));
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 2 }, result.mapPos(start));
    const mapped_d = result.mapPos(old_end);
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 2 }, mapped_d);
    try std.testing.expectEqual(@as(?u8, 'd'), editor.buffer.byteAt(mapped_d));
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 2 }, result.mapPos(.{ .row = 2, .col = 2 }));
}

/// Atomically replace the validated half-open byte range [start, end).
/// Return original boundaries and the inserted endpoint for subsequent position mapping.
/// An empty range with empty text is a no-op; mapping is the identity.
/// Leaves selection, mode, and goal_col unchanged for the caller to update.
/// On failure, leaves the buffer unchanged.
fn applyEdit(self: *Editor, start: Pos, end: Pos, text: []const u8) !EditResult {
    const pos = try self.buffer.replaceRange(start, end, text);
    return .{ .inserted_end = pos, .start = start, .old_end = end };
}

test "applyEdit can replace text but leaves editor selection, mode and goal_col alone" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    const sel: Selection = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 0 } };
    const mode: Mode = .select;
    const goal_col = 1;
    editor.sel = sel;
    editor.mode = mode;
    editor.goal_col = goal_col;

    const pos = (try editor.applyEdit(.{ .col = 1 }, .{ .col = 4 }, "XY")).inserted_end;
    try std.testing.expectEqual(1, editor.buffer.lineCount());
    try std.testing.expectEqualStrings("hXYo", editor.buffer.line(0));
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, pos);
    try std.testing.expectEqualDeep(sel, editor.sel);
    try std.testing.expectEqual(mode, editor.mode);
    try std.testing.expectEqual(goal_col, editor.goal_col);
}

/// Insert text at the head and shift selection endpoints to preserve selected text.
fn insertBytes(self: *Editor, text: []const u8) !void {
    const start = self.sel.head;
    const edit_result = try self.applyEdit(start, start, text);
    const end = edit_result.inserted_end;
    self.sel.anchor = edit_result.mapPos(self.sel.anchor);
    self.sel.head = end;
    self.goal_col = end.col;
}

test "insertBytes preserves editor state when editing fails" {
    var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var editor: Editor = .{
        .alloc = failing_alloc_state.allocator(),
        .io = undefined,
        .buffer = try .init(failing_alloc_state.allocator()),
    };
    defer editor.deinit();
    _ = try editor.buffer.insertText(.{}, "hello");
    const mode: Mode = .insert;
    const sel: Selection = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    const goal_col: usize = 1;
    editor.mode = mode;
    editor.sel = sel;
    editor.goal_col = goal_col;
    editor.buffer.modified = false;

    failing_alloc_state.fail_index = failing_alloc_state.alloc_index;

    try std.testing.expectError(
        error.OutOfMemory,
        editor.insertBytes("XY"),
    );

    try std.testing.expectEqual(1, editor.buffer.lineCount());
    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(sel, editor.sel);
    try std.testing.expectEqual(mode, editor.mode);
    try std.testing.expectEqual(goal_col, editor.goal_col);
    try std.testing.expect(!editor.buffer.modified);
}

test "insertBytes preserves a reversed selection when typing before it" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();

    editor.mode = .insert;
    editor.sel = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    editor.goal_col = 1;
    editor.buffer.modified = false;

    try editor.insertBytes("XY");

    try std.testing.expectEqualStrings("hXYello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(Pos{ .col = 5 }, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, editor.sel.head);
    try std.testing.expectEqual(@as(usize, 3), editor.goal_col);
    try std.testing.expectEqual(Mode.insert, editor.mode);
    try std.testing.expect(editor.buffer.modified);
    try expectSelectedText(&editor, "ell");
}

test "insertBytes preserves a reversed selection through multiline insertion" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();

    editor.mode = .insert;
    editor.sel = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    editor.goal_col = 1;
    editor.buffer.modified = false;

    try editor.insertBytes("X\nY");

    try std.testing.expectEqual(2, editor.buffer.lineCount());
    try std.testing.expectEqualStrings("hX", editor.buffer.line(0));
    try std.testing.expectEqualStrings("Yello", editor.buffer.line(1));
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 3 }, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 1 }, editor.sel.head);
    try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
    try std.testing.expectEqual(Mode.insert, editor.mode);
    try std.testing.expect(editor.buffer.modified);
    try expectSelectedText(&editor, "ell");
}

test "typing with a collapsed insert selection keeps it collapsed" {
    var editor: Editor = .{
        .alloc = std.testing.allocator,
        .io = undefined,
        .buffer = try .init(std.testing.allocator),
        .mode = .insert,
    };
    defer editor.deinit();
    try editor.insertBytes("hello\nworld");
    try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 5 }, editor.sel.head);
}

/// Delete the inclusive selection, optionally yanking it first, then collapse it.
fn deleteSelection(self: *Editor, yank_first: bool) !void {
    const start = self.sel.min();
    const end = self.buffer.posForwardOrEnd(self.sel.max());
    var temp_register: std.ArrayList(u8) = .empty;
    defer temp_register.deinit(self.alloc);
    if (yank_first) {
        const text = try self.buffer.copyRange(start, self.sel.max(), self.alloc);
        defer self.alloc.free(text);
        try temp_register.appendSlice(self.alloc, text);
    }
    _ = try self.applyEdit(start, end, "");
    if (yank_first) {
        std.mem.swap(std.ArrayList(u8), &self.register, &temp_register);
    }
    self.moveTo(start, false);
}

test "deleteSelection preserves editor and register state at every allocation failure" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = failing_alloc_state.allocator();

        var editor: Editor = .{
            .alloc = alloc,
            .io = undefined,
            .buffer = try .init(alloc),
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "hello");
        const mode: Mode = .select;
        const sel: Selection = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
        const goal_col: usize = 1;
        const original_register_value = "This is a really long original register value!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!";
        try editor.register.appendSlice(alloc, original_register_value);
        editor.mode = mode;
        editor.sel = sel;
        editor.goal_col = goal_col;
        editor.buffer.modified = false;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (editor.deleteSelection(true)) |_| {
            // Success: check the resulting state, then break
            try std.testing.expectEqual(1, editor.buffer.lineCount());
            try std.testing.expectEqualStrings("ho", editor.buffer.line(0));
            try std.testing.expectEqualDeep(Pos{ .col = 1 }, editor.sel.anchor);
            try std.testing.expectEqualDeep(Pos{ .col = 1 }, editor.sel.head);
            try std.testing.expectEqual(1, editor.goal_col);
            try std.testing.expectEqual(mode, editor.mode);
            try std.testing.expectEqualStrings("ell", editor.register.items);
            try std.testing.expect(editor.buffer.modified);
            break;
        } else |err| {
            // Failures: err is the returned error
            try std.testing.expectEqual(1, editor.buffer.lineCount());
            try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
            try std.testing.expectEqualDeep(sel, editor.sel);
            try std.testing.expectEqualDeep(mode, editor.mode);
            try std.testing.expectEqual(goal_col, editor.goal_col);
            try std.testing.expectEqualStrings(original_register_value, editor.register.items);
            try std.testing.expect(!editor.buffer.modified);
            if (err != error.OutOfMemory) return err;
        }
    }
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

/// Map a position through deletion of the half-open range [start, end).
fn posAfterDeletion(pos: Pos, start: Pos, end: Pos) Pos {
    if (Pos.lessThan(pos, start)) return pos;
    if (Pos.lessThan(pos, end)) return start;
    return .{
        .row = pos.row - (end.row - start.row),
        .col = if (pos.row == end.row) start.col + pos.col - end.col else pos.col,
    };
}

fn changeSelection(self: *Editor) !void {
    try self.deleteSelection(true);
    self.enterInsert();
}

// ---------------------------------------------------------------------------
// Yank and paste
// ---------------------------------------------------------------------------

/// Copy the selected text into the yank register without setting a status message.
fn yankQuiet(self: *Editor) !void {
    const text = try self.buffer.copyRange(self.sel.min(), self.sel.max(), self.alloc);
    defer self.alloc.free(text);
    self.register.clearRetainingCapacity();
    try self.register.appendSlice(self.alloc, text);
}

/// Copy the selection into the yank register and report its byte count.
fn yank(self: *Editor) !void {
    try self.yankQuiet();
    try self.setStatus("yanked {d} bytes", .{self.register.items.len});
}

/// The side of the selection at which pasted text is inserted.
const Where = enum {
    /// Insert at the beginning of the selection.
    before,
    /// Insert immediately after the end of the selection.
    after,
};

/// Insert the register `count` times, selecting pasted text or preserving a select-mode range.
fn paste(self: *Editor, where: Where, count: usize) !void {
    if (self.register.items.len == 0) return;
    std.debug.assert(count > 0);
    const target = switch (where) {
        .before => self.sel.min(),
        .after => self.buffer.posForwardOrEnd(self.sel.max()),
    };
    const total_len = try std.math.mul(usize, self.register.items.len, count);
    var to_insert: std.ArrayList(u8) = try .initCapacity(self.alloc, total_len);
    defer to_insert.deinit(self.alloc);
    for (0..count) |_| {
        to_insert.appendSliceAssumeCapacity(self.register.items);
    }
    const edit_result = try self.applyEdit(target, target, to_insert.items);
    if (self.mode == .select) {
        self.sel.anchor = edit_result.mapPos(self.sel.anchor);
        self.sel.head = edit_result.mapPos(self.sel.head);
    } else if (self.mode == .normal) {
        self.sel.anchor = target;
        self.sel.head = self.posLeftOnce(edit_result.inserted_end);
    } else {
        unreachable;
    }
    self.goal_col = self.sel.head.col;
}

test "counted paste preserves editor and register state at every allocation failure" {
    for ([_]Mode{ .normal, .select }) |mode| {
        for ([_]Where{ .before, .after }) |where| {
            var offset: usize = 0;
            while (true) : (offset += 1) {
                var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
                const alloc = failing.allocator();
                var editor: Editor = .{
                    .alloc = alloc,
                    .io = undefined,
                    .buffer = try .init(alloc),
                };
                defer editor.deinit();
                _ = try editor.buffer.insertText(.{}, "hello");
                try editor.register.appendSlice(alloc, "X\nY");
                const original_sel: Selection = .{
                    .anchor = .{ .col = 3 },
                    .head = .{ .col = 1 },
                };
                editor.sel = original_sel;
                editor.mode = mode;
                editor.goal_col = 1;
                editor.buffer.modified = false;
                failing.fail_index = failing.alloc_index + offset;

                if (editor.paste(where, 2)) |_| {
                    try std.testing.expectEqual(@as(usize, 3), editor.buffer.lineCount());
                    try std.testing.expectEqualStrings(if (where == .before) "hX" else "hellX", editor.buffer.line(0));
                    try std.testing.expectEqualStrings("YX", editor.buffer.line(1));
                    try std.testing.expectEqualStrings(if (where == .before) "Yello" else "Yo", editor.buffer.line(2));
                    const expected_sel: Selection = if (mode == .normal) .{
                        .anchor = .{ .col = if (where == .before) 1 else 4 },
                        .head = .{ .row = 2, .col = 0 },
                    } else if (where == .before) .{
                        .anchor = .{ .row = 2, .col = 3 },
                        .head = .{ .row = 2, .col = 1 },
                    } else original_sel;
                    try std.testing.expectEqualDeep(expected_sel, editor.sel);
                    try std.testing.expectEqual(expected_sel.head.col, editor.goal_col);
                    try std.testing.expectEqual(mode, editor.mode);
                    try std.testing.expectEqualStrings("X\nY", editor.register.items);
                    try std.testing.expect(editor.buffer.modified);
                    break;
                } else |err| {
                    if (err != error.OutOfMemory) return err;
                    try std.testing.expectEqual(@as(usize, 1), editor.buffer.lineCount());
                    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
                    try std.testing.expectEqualDeep(original_sel, editor.sel);
                    try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
                    try std.testing.expectEqual(mode, editor.mode);
                    try std.testing.expectEqualStrings("X\nY", editor.register.items);
                    try std.testing.expect(!editor.buffer.modified);
                }
            }
        }
    }
}

test "paste rejects count overflow without changing editor state" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    try editor.register.appendSlice(editor.alloc, "XY");
    const original_sel: Selection = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    editor.sel = original_sel;
    editor.mode = .select;
    editor.goal_col = 1;
    editor.buffer.modified = false;

    try std.testing.expectError(error.Overflow, editor.paste(.before, std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 1), editor.buffer.lineCount());
    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(original_sel, editor.sel);
    try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
    try std.testing.expectEqual(Mode.select, editor.mode);
    try std.testing.expectEqualStrings("XY", editor.register.items);
    try std.testing.expect(!editor.buffer.modified);
}

/// Replace the selection with the register and select the replacement in its original direction.
/// Note: if register is empty this is a no-op.
fn replaceSelectionWithRegister(self: *Editor) !void {
    if (self.register.items.len == 0) return;
    const reversed = Pos.lessThan(self.sel.head, self.sel.anchor);
    const start = self.sel.min();
    const end = self.buffer.posForwardOrEnd(self.sel.max());
    const pos = (try self.applyEdit(start, end, self.register.items)).inserted_end;
    self.sel.anchor = start;
    self.sel.head = self.buffer.posBackwardOrEnd(pos);
    self.mode = .normal;
    if (reversed) std.mem.swap(Pos, &self.sel.anchor, &self.sel.head);
    self.goal_col = self.sel.head.col;
}

test "replaceSelectionWithRegister is a no-op when register is empty" {
    var editor = try initTestEditor("hello there");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{}, .head = .{ .col = 4 } };
    editor.buffer.modified = false;
    try editor.replaceSelectionWithRegister();
    try expectSelectedText(&editor, "hello");
    try std.testing.expectEqualStrings("hello there", editor.buffer.line(0));
    try std.testing.expect(!editor.buffer.modified);
}

test "replaceSelectionWithRegister preserves editor state at every allocation failure" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = failing_alloc_state.allocator();

        var editor: Editor = .{
            .alloc = alloc,
            .io = undefined,
            .buffer = try .init(alloc),
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "Hello from the best editor, VScode!");
        try editor.register.appendSlice(editor.alloc, "Calliope");
        const sel: Selection = .{ .anchor = .{ .col = 28 }, .head = .{ .col = 33 } };
        const goal_col: usize = 33;
        editor.sel = sel;
        editor.goal_col = goal_col;
        editor.buffer.modified = false;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (editor.replaceSelectionWithRegister()) |_| {
            // Success: check the resulting state, then break
            try std.testing.expectEqual(1, editor.buffer.lineCount());
            try std.testing.expectEqualStrings("Hello from the best editor, Calliope!", editor.buffer.line(0));
            try std.testing.expectEqualDeep(Pos{ .col = 28 }, editor.sel.anchor);
            try std.testing.expectEqualDeep(Pos{ .col = 35 }, editor.sel.head);
            try std.testing.expectEqual(35, editor.goal_col);
            try std.testing.expectEqual(Mode.normal, editor.mode);
            try std.testing.expect(editor.buffer.modified);
            try std.testing.expectEqualStrings("Calliope", editor.register.items);
            break;
        } else |err| {
            // Failures: err is the returned error
            try std.testing.expectEqual(1, editor.buffer.lineCount());
            try std.testing.expectEqualStrings("Hello from the best editor, VScode!", editor.buffer.line(0));
            try std.testing.expectEqualDeep(sel, editor.sel);
            try std.testing.expectEqualDeep(Mode.normal, editor.mode);
            try std.testing.expectEqual(goal_col, editor.goal_col);
            try std.testing.expect(!editor.buffer.modified);
            try std.testing.expectEqualStrings("Calliope", editor.register.items);
            if (err != error.OutOfMemory) return err;
        }
    }
}

test "paste in normal mode moves selection to pasted text" {
    var editor: Editor = .{
        .alloc = std.testing.allocator,
        .io = undefined,
        .buffer = try .init(std.testing.allocator),
        .sel = .{ .anchor = .{ .col = 0 }, .head = .{ .col = 5 } },
    };
    defer editor.deinit();
    _ = try editor.buffer.insertText(.{}, "Hello Calliope");
    try editor.register.appendSlice(editor.alloc, "from ");
    try simulateKeySequence(&editor, "p");
    try expectSelectedText(&editor, "from ");
    try std.testing.expectEqualStrings("Hello from Calliope", editor.buffer.line(0));
}

test "paste in select mode preserves selected text and returns to normal" {
    for ([_]u21{ 'p', 'P' }) |key| {
        for ([_]bool{ false, true }) |reverse| {
            var editor: Editor = .{
                .alloc = std.testing.allocator,
                .io = undefined,
                .buffer = try .init(std.testing.allocator),
                .mode = .select,
                .sel = .{ .anchor = .{ .col = 6 }, .head = .{ .col = 11 } },
            };
            defer editor.deinit();
            _ = try editor.buffer.insertText(.{}, "const Buffer = value;");
            if (reverse) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
            try editor.register.appendSlice(editor.alloc, "new\ntext");
            const original = editor.sel;
            try editor.handleKey(.{ .codepoint = key });
            try std.testing.expectEqual(Mode.normal, editor.mode);
            try expectSelectedText(&editor, "Buffer");
            try std.testing.expectEqual(reverse, Pos.lessThan(editor.sel.head, editor.sel.anchor));
            if (key == 'p') try std.testing.expectEqualDeep(original, editor.sel);
            try std.testing.expectEqual(editor.sel.head.col, editor.goal_col);
        }
    }
}

test "count works with paste (p)" {
    var editor = try initTestEditor("const x = 42;");
    defer editor.deinit();
    try simulateKeySequence(&editor, "ey3p");
    const expected_selection = "constconstconst";
    try expectSelectedText(&editor, expected_selection);
    try std.testing.expectEqualStrings("constconstconstconst x = 42;", editor.buffer.line(0));
}

test "count works with paste (p) in select mode and preserves original selection" {
    for ([_]bool{ false, true }) |reverse| {
        var editor: Editor = .{
            .alloc = std.testing.allocator,
            .io = undefined,
            .buffer = try .init(std.testing.allocator),
            .mode = .select,
            .sel = .{ .anchor = .{ .col = 6 }, .head = .{ .col = 11 } },
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "const Buffer = value;");
        if (reverse) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
        try editor.register.appendSlice(editor.alloc, "new");
        const original = editor.sel;

        try simulateKeySequence(&editor, "3p");

        try std.testing.expectEqualDeep(original, editor.sel);
        try expectSelectedText(&editor, "Buffer");
        try std.testing.expectEqualStrings("const Buffernewnewnew = value;", editor.buffer.line(0));
        try std.testing.expectEqual(Mode.normal, editor.mode);
        try std.testing.expectEqual(@as(usize, 0), editor.count.items.len);
    }
}

test "count works with paste (P)" {
    var editor = try initTestEditor("const x = 42;");
    defer editor.deinit();
    try simulateKeySequence(&editor, "ey3P");
    try expectSelectedText(&editor, "constconstconst");
    try std.testing.expectEqualDeep(Pos{ .col = 0 }, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .col = 14 }, editor.sel.head);
    try std.testing.expectEqualStrings("constconstconstconst x = 42;", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 0), editor.count.items.len);
}

test "count works with paste (P) in select mode and preserves original selection" {
    for ([_]bool{ false, true }) |reverse| {
        var editor: Editor = .{
            .alloc = std.testing.allocator,
            .io = undefined,
            .buffer = try .init(std.testing.allocator),
            .mode = .select,
            .sel = .{ .anchor = .{ .col = 6 }, .head = .{ .col = 11 } },
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "const Buffer = value;");
        if (reverse) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
        try editor.register.appendSlice(editor.alloc, "new");
        var expected_selection = editor.sel;
        expected_selection.anchor.col += 9;
        expected_selection.head.col += 9;

        try simulateKeySequence(&editor, "3P");

        try std.testing.expectEqualDeep(expected_selection, editor.sel);
        try expectSelectedText(&editor, "Buffer");
        try std.testing.expectEqualStrings("const newnewnewBuffer = value;", editor.buffer.line(0));
        try std.testing.expectEqual(Mode.normal, editor.mode);
        try std.testing.expectEqual(@as(usize, 0), editor.count.items.len);
    }
}

test "R in normal/select mode replaces selection with yanked text and preserves orientation" {
    for ([_]Mode{ .normal, .select }) |mode| {
        for ([_]bool{ false, true }) |reverse| {
            var editor = try initTestEditor("Hello from the best editor, VScode!");
            defer editor.deinit();
            editor.mode = mode;
            editor.sel = .{ .anchor = .{ .col = 28 }, .head = .{ .col = 33 } };
            if (reverse) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
            try expectSelectedText(&editor, "VScode");
            try editor.register.appendSlice(editor.alloc, "Calliope");
            try simulateKeySequence(&editor, "R");
            try expectSelectedText(&editor, "Calliope");
            try std.testing.expectEqual(reverse, Pos.lessThan(editor.sel.head, editor.sel.anchor));
            try std.testing.expectEqual(Mode.normal, editor.mode);
            try std.testing.expectEqual(editor.sel.head.col, editor.goal_col);
            try std.testing.expectEqualStrings("Hello from the best editor, Calliope!", editor.buffer.line(0));
        }
    }
}

// ---------------------------------------------------------------------------
// Opening lines
// ---------------------------------------------------------------------------

/// Open `count` empty lines below the selection head and enter insert mode.
fn openBelow(self: *Editor, count: usize) !void {
    std.debug.assert(count > 0);
    const newlines = try self.alloc.alloc(u8, count);
    defer self.alloc.free(newlines);
    @memset(newlines, '\n');
    const max_pos = self.sel.max();
    const start: Pos = .{ .row = max_pos.row, .col = self.buffer.lineLen(max_pos.row) };
    const pos = (try self.applyEdit(start, start, newlines)).inserted_end;
    self.moveTo(pos, false);
    self.enterInsert();
}

test "openBelow opens below the maximum row of a multiline selection" {
    for ([_]bool{ false, true }) |reverse| {
        var editor = try initTestEditor("Hello from Calliope!\nThis is the best editor ever!\nYes it really is!\nAgree?");
        defer editor.deinit();
        editor.mode = .select;
        editor.sel = .{ .anchor = .{ .row = 1, .col = 8 }, .head = .{ .row = 2, .col = 9 } };
        if (reverse) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
        editor.buffer.modified = false;

        try editor.openBelow(1);

        const expected_lines = [_][]const u8{
            "Hello from Calliope!",
            "This is the best editor ever!",
            "Yes it really is!",
            "",
            "Agree?",
        };
        try std.testing.expectEqual(expected_lines.len, editor.buffer.lineCount());
        for (expected_lines, 0..) |expected, row| {
            try std.testing.expectEqualStrings(expected, editor.buffer.line(row));
        }
        try std.testing.expectEqualDeep(Pos{ .row = 3 }, editor.sel.head);
        try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);
        try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
        try std.testing.expectEqual(Mode.insert, editor.mode);
        try std.testing.expect(editor.buffer.modified);
    }
}

test "o opens a new line below" {
    var editor = try initTestEditor("Hello from Calliope!");
    defer editor.deinit();
    try simulateKeySequence(&editor, "o");
    try expectSelectedText(&editor, "\n");
    try std.testing.expectEqual(2, editor.buffer.lineCount());
    const expected_lines = [_][]const u8{ "Hello from Calliope!", "" };
    for (expected_lines, 0..) |expected, i| {
        try std.testing.expectEqualStrings(expected, editor.buffer.line(i));
    }
}

test "count with o opens several new lines below" {
    var editor = try initTestEditor("Hello from Calliope!");
    defer editor.deinit();
    try simulateKeySequence(&editor, "3o");
    try expectSelectedText(&editor, "\n");
    try std.testing.expectEqual(4, editor.buffer.lineCount());
    const expected_lines = [_][]const u8{ "Hello from Calliope!", "", "", "" };
    for (expected_lines, 0..) |expected, i| {
        try std.testing.expectEqualStrings(expected, editor.buffer.line(i));
    }
}

/// Open `count` empty lines above the selection anchor and enter insert mode.
fn openAbove(self: *Editor, count: usize) !void {
    std.debug.assert(count > 0);
    const newlines = try self.alloc.alloc(u8, count);
    defer self.alloc.free(newlines);
    @memset(newlines, '\n');
    const min_pos = self.sel.min();
    const start: Pos = .{ .row = min_pos.row };
    const pos = (try self.applyEdit(start, start, newlines)).inserted_end;
    self.moveTo(.{ .row = pos.row - count }, false);
    self.enterInsert();
}

test "openAbove opens above the minimum row of a multiline selection" {
    for ([_]bool{ false, true }) |reverse| {
        var editor = try initTestEditor("Hello from Calliope!\nThis is the best editor ever!\nYes it really is!\nAgree?");
        defer editor.deinit();
        editor.mode = .select;
        editor.sel = .{ .anchor = .{ .row = 1, .col = 8 }, .head = .{ .row = 2, .col = 9 } };
        if (reverse) std.mem.swap(Pos, &editor.sel.anchor, &editor.sel.head);
        editor.buffer.modified = false;

        try editor.openAbove(1);

        const expected_lines = [_][]const u8{
            "Hello from Calliope!",
            "",
            "This is the best editor ever!",
            "Yes it really is!",
            "Agree?",
        };
        try std.testing.expectEqual(expected_lines.len, editor.buffer.lineCount());
        for (expected_lines, 0..) |expected, row| {
            try std.testing.expectEqualStrings(expected, editor.buffer.line(row));
        }
        try std.testing.expectEqualDeep(Pos{ .row = 1 }, editor.sel.head);
        try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);
        try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
        try std.testing.expectEqual(Mode.insert, editor.mode);
        try std.testing.expect(editor.buffer.modified);
    }
}

test "O opens a new line above" {
    var editor = try initTestEditor("Hello from Calliope!");
    defer editor.deinit();
    try simulateKeySequence(&editor, "O");
    try expectSelectedText(&editor, "\n");
    try std.testing.expectEqual(2, editor.buffer.lineCount());
    const expected_lines = [_][]const u8{ "", "Hello from Calliope!" };
    for (expected_lines, 0..) |expected, i| {
        try std.testing.expectEqualStrings(expected, editor.buffer.line(i));
    }
}

test "count with O opens several new lines above" {
    var editor = try initTestEditor("Hello from Calliope!");
    defer editor.deinit();
    try simulateKeySequence(&editor, "3O");
    try expectSelectedText(&editor, "\n");
    try std.testing.expectEqual(4, editor.buffer.lineCount());
    const expected_lines = [_][]const u8{ "", "", "", "Hello from Calliope!" };
    for (expected_lines, 0..) |expected, i| {
        try std.testing.expectEqualStrings(expected, editor.buffer.line(i));
    }
}

test "counted line opening preserves editor state at every allocation failure" {
    for ([_]bool{ false, true }) |above| {
        var offset: usize = 0;
        while (true) : (offset += 1) {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            const alloc = failing.allocator();
            var editor: Editor = .{
                .alloc = alloc,
                .io = undefined,
                .buffer = try .init(alloc),
            };
            defer editor.deinit();
            _ = try editor.buffer.insertText(.{}, "one\ntwo\nthree\nfour");
            try editor.register.appendSlice(alloc, "saved register");
            const original_sel: Selection = .{
                .anchor = .{ .row = 2, .col = 3 },
                .head = .{ .row = 1, .col = 1 },
            };
            editor.sel = original_sel;
            editor.mode = .select;
            editor.goal_col = 1;
            editor.buffer.modified = false;
            failing.fail_index = failing.alloc_index + offset;

            const result = if (above) editor.openAbove(3) else editor.openBelow(3);
            if (result) |_| {
                const expected_above = [_][]const u8{ "one", "", "", "", "two", "three", "four" };
                const expected_below = [_][]const u8{ "one", "two", "three", "", "", "", "four" };
                const expected = if (above) expected_above else expected_below;
                try std.testing.expectEqual(expected.len, editor.buffer.lineCount());
                for (expected, 0..) |line_text, row| {
                    try std.testing.expectEqualStrings(line_text, editor.buffer.line(row));
                }
                const cursor = Pos{ .row = if (above) 1 else 5 };
                try std.testing.expectEqualDeep(cursor, editor.sel.head);
                try std.testing.expectEqualDeep(cursor, editor.sel.anchor);
                try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
                try std.testing.expectEqual(Mode.insert, editor.mode);
                try std.testing.expectEqualStrings("saved register", editor.register.items);
                try std.testing.expect(editor.buffer.modified);
                break;
            } else |err| {
                if (err != error.OutOfMemory) return err;
                const original_lines = [_][]const u8{ "one", "two", "three", "four" };
                try std.testing.expectEqual(original_lines.len, editor.buffer.lineCount());
                for (original_lines, 0..) |line_text, row| {
                    try std.testing.expectEqualStrings(line_text, editor.buffer.line(row));
                }
                try std.testing.expectEqualDeep(original_sel, editor.sel);
                try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
                try std.testing.expectEqual(Mode.select, editor.mode);
                try std.testing.expectEqualStrings("saved register", editor.register.items);
                try std.testing.expect(!editor.buffer.modified);
            }
        }
    }
}

test "count bigger than 1 with o/O creates several cursors/selections" {
    // TODO: after implementing multiple selections/cursors
    // make sure o/O with count > 1 creates multiple selections/cursors
    // on each line
    return error.SkipZigTest;
}

// ---------------------------------------------------------------------------
// Drawing and scrolling
// ---------------------------------------------------------------------------

/// Reverse-video style used to highlight selected text.
const selection_style: vaxis.Style = .{ .reverse = true };

/// Render the visible buffer, cursor, status bar, and message or command line.
pub fn draw(self: *Editor, win: vaxis.Window) void {
    win.clear();
    if (win.height < 3 or win.width < 8) return;

    const text_height: usize = win.height - 2;

    // Gutter: line numbers, right aligned, plus one space of padding.
    const digits = numDigits(self.buffer.fileLineCount());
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

    // Place the terminal cursor on the selection head.
    if (self.mode == .command or self.mode == .command_extend) {
        win.showCursor(@intCast(@min(self.cmd.items.len + 1, win.width - 1)), win.height - 1);
        win.setCursorShape(.beam);
    } else {
        const head = self.sel.head;
        if (head.row >= self.top and head.row - self.top < text_height and head.col >= self.left) {
            const cx = gutter + head.col - self.left;
            if (cx < win.width) {
                win.showCursor(@intCast(cx), @intCast(head.row - self.top));
            }
        }
        win.setCursorShape(if (self.mode == .insert) .beam else .block);
    }
}

/// Adjust both scroll offsets to keep the cursor within the text viewport.
fn scrollToCursor(self: *Editor, text_width: usize, text_height: usize) void {
    const head = self.sel.head;
    if (head.row < self.top) self.top = head.row;
    if (head.row >= self.top + text_height) self.top = head.row - text_height + 1;
    if (head.col < self.left) self.left = head.col;
    if (head.col >= self.left + text_width) self.left = head.col - text_width + 1;
}

/// Render a buffer row with its gutter and visible selection highlight.
fn drawLine(self: *Editor, win: vaxis.Window, row: usize, y: u16, gutter: usize, digits: usize) void {
    // Line number.
    var num_buf: [32]u8 = undefined;
    const ghost = row >= self.buffer.fileLineCount();
    const num = if (ghost) "~" else std.fmt.bufPrint(&num_buf, "{d}", .{row + 1}) catch unreachable;
    const num_style: vaxis.Style = if (!ghost and row == self.sel.head.row)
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
    const show_sel = !Pos.eql(self.sel.anchor, self.sel.head);
    var col = self.left;
    x = gutter;
    while (col <= l.len and x < win.width) : ({
        col += 1;
        x += 1;
    }) {
        const selected = show_sel and self.sel.contains(.{ .row = row, .col = col });
        if (col == l.len) {
            // The implicit newline: draw a selected blank so line-wise
            // selections are visible past the last character.
            if (selected) {
                win.writeCell(@intCast(x), y, .{
                    .char = .{ .grapheme = " ", .width = 1 },
                    .style = selection_style,
                });
            }
            break;
        }
        win.writeCell(@intCast(x), y, .{
            .char = .{ .grapheme = charGrapheme(l[col]), .width = 1 },
            .style = if (selected) selection_style else .{},
        });
    }
}

/// Render the mode, file name, modification indicator, and cursor position.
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
        self.sel.head.row + 1,
        self.sel.head.col + 1,
    }) catch return;
    if (right_text.len < win.width) {
        writeText(win, @intCast(win.width - right_text.len), y, right_text, bar_style);
    }
}

/// Render the command prompt or current status message on the bottom row.
fn drawMessageLine(self: *Editor, win: vaxis.Window) void {
    const y: u16 = win.height - 1;
    if (self.mode == .command or self.mode == .command_extend) {
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, ":{s}", .{self.cmd.items}) catch return;
        writeText(win, 0, y, text, .{});
    } else {
        writeText(win, 0, y, self.status.items, .{});
    }
}

/// Write byte-oriented text into terminal cells, clipping at the window edge.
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

/// vaxis cells hold a *grapheme* (a string), not a byte. Cells don't own
/// their graphemes, so we index into a static table of all 128 ASCII
/// characters to get a stable one-byte slice.
const ascii_table: [128]u8 = blk: {
    var table: [128]u8 = undefined;
    for (&table, 0..) |*ch, i| ch.* = i;
    break :blk table;
};

/// Return a stable ASCII grapheme slice, or a question mark for a non-ASCII byte.
fn charGrapheme(ch: u8) []const u8 {
    if (ch < 128) return ascii_table[ch .. ch + 1];
    return "?";
}

/// Return the number of decimal digits needed to display `n`.
fn numDigits(n: usize) usize {
    var digits: usize = 1;
    var value = n;
    while (value >= 10) : (value /= 10) digits += 1;
    return digits;
}

// ---------------------------------------------------------------------------
// Test helpers
// ---------------------------------------------------------------------------

/// Send each byte of a test key sequence through the editor key dispatcher.
// TODO: maybe move to a test helpers module?
fn simulateKeySequence(editor: *Editor, sequence: []const u8) !void {
    for (sequence) |key| {
        try editor.handleKey(.{ .codepoint = key });
    }
}

/// Create a normal-mode test editor with text and a collapsed selection at the start.
/// Tests that exercise file I/O must provide an I/O context separately.
fn initTestEditor(text: []const u8) !Editor {
    var editor: Editor = .{
        .alloc = std.testing.allocator,
        .io = undefined,
        .buffer = try .init(std.testing.allocator),
    };
    errdefer editor.deinit();
    _ = try editor.buffer.insertText(.{}, text);
    return editor;
}

/// Compare the complete inclusive selection, including selected newlines.
fn expectSelectedText(editor: *const Editor, expected: []const u8) !void {
    const selected = try editor.buffer.copyRange(editor.sel.min(), editor.sel.max(), editor.alloc);
    defer editor.alloc.free(selected);
    try std.testing.expectEqualStrings(expected, selected);
}
