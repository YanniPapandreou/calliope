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

/// A row and byte-column position in the buffer.
const Pos = @import("Pos.zig");

const Mode = @import("Mode.zig").Mode;
const Selection = @import("Selection.zig");
const EditResult = @import("EditResult.zig");
const EditorSnapshot = @import("EditorSnapshot.zig");
const EditorView = @import("EditorView.zig");
const AutoPair = @import("AutoPair.zig");
const Motions = @import("Motions.zig");
const CommandParser = @import("CommandParser.zig");
const EditRecord = @import("EditRecord.zig");
const Transaction = @import("Transaction.zig");
const History = @import("History.zig");

/// The editor state and operations defined by this module.
const Editor = @This();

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
/// Owns undo and redo transactions.
history: History = .{},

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
    self.history.deinit(self.alloc);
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
        self.moveTo(Motions.posLeft(&self.buffer, self.sel.head, count), false);
    } else if (key.matchesAny(&.{ 'l', vaxis.Key.right }, .{})) {
        const count = try self.parseCount();
        self.moveTo(Motions.posRight(&self.buffer, self.sel.head, count), false);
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
    // History
    else if (key.matches('u', .{})) {
        try self.undo();
    } else if (key.matches('U', .{})) {
        try self.redo();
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
        self.trimSelection();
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
        self.moveTo(.{ .row = self.sel.head.row, .col = Motions.firstNonBlank(&self.buffer, self.sel.head.row) }, false);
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
        self.moveTo(Motions.posLeft(&self.buffer, self.sel.head, count), true);
    } else if (key.matchesAny(&.{ 'l', vaxis.Key.right }, .{})) {
        const count = try self.parseCount();
        self.moveTo(Motions.posRight(&self.buffer, self.sel.head, count), true);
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
        self.trimSelection();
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
        self.moveTo(.{ .row = self.sel.head.row, .col = Motions.firstNonBlank(&self.buffer, self.sel.head.row) }, true);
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

test "_ invokes selection trim" {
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
}

test "trimSelection clears status and updates goal column" {
    var editor = try initTestEditor("  hello  ");
    defer editor.deinit();
    editor.sel = .{
        .anchor = .{ .col = 0 },
        .head = .{ .col = 8 },
    };
    editor.goal_col = 8;
    try editor.status.appendSlice(editor.alloc, "status");

    editor.trimSelection();

    try std.testing.expectEqualDeep(Pos{ .col = 2 }, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .col = 6 }, editor.sel.head);
    try std.testing.expectEqual(@as(usize, 6), editor.goal_col);
    try std.testing.expectEqual(@as(usize, 0), editor.status.items.len);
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
            vaxis.Key.left => self.moveTo(Motions.posLeft(&self.buffer, self.sel.head, 1), false),
            vaxis.Key.right => self.moveTo(Motions.posRight(&self.buffer, self.sel.head, 1), false),
            vaxis.Key.up => self.moveVertical(-1, false),
            vaxis.Key.down => self.moveVertical(1, false),
            else => unreachable,
        }
    } else if (key.text) |text| {
        try self.insertTypedText(text);
    }
}

/// Delete the previous character or an empty matching pair, updating the selection.
fn backspace(self: *Editor) !void {
    const head = self.sel.head;
    const prev = self.buffer.posBackward(head) orelse return;
    const end = AutoPair.backspaceEnd(&self.buffer, prev, head);
    const after_deleted = self.buffer.posForwardOrEnd(end);

    // Stage History and exact half-open deletion before mutating.
    const before = self.captureSnapshot();
    try self.history.prepareCommit(self.alloc);

    var transaction: Transaction = .{
        .before = before,
        .after = before,
    };
    errdefer transaction.deinit(self.alloc);

    try transaction.edit_records.ensureUnusedCapacity(self.alloc, 1);
    var record = try EditRecord.init(
        self.alloc,
        &self.buffer,
        prev,
        after_deleted,
        "",
    );
    errdefer record.deinit(self.alloc);

    // Apply the edit and selection policy.
    const edit_result = try self.applyEdit(prev, after_deleted, "");

    record.inserted_end = edit_result.inserted_end;
    transaction.edit_records.appendAssumeCapacity(record);

    self.sel.anchor = edit_result.mapPos(self.sel.anchor);
    self.sel.head = prev;
    self.goal_col = prev.col;

    // Publish the completed transaction. This cannot allocate.
    transaction.after = self.captureSnapshot();
    self.history.commitPrepared(self.alloc, transaction);
}

test "backspace records a pair deletion undo transaction" {
    var editor = try initTestEditor("a()b");
    defer editor.deinit();
    editor.mode = .insert;
    editor.sel = .{ .anchor = .{ .col = 2 }, .head = .{ .col = 2 } };
    editor.goal_col = 2;
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.backspace();

    try std.testing.expectEqualStrings("ab", editor.buffer.line(0));
    try std.testing.expectEqualDeep(
        Selection{ .anchor = .{ .col = 1 }, .head = .{ .col = 1 } },
        editor.sel,
    );
    try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
    try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
    try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, record.start);
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, record.inserted_end);
    try std.testing.expectEqualStrings("()", record.removed);
    try std.testing.expectEqualStrings("", record.inserted);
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
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
            if (err != error.OutOfMemory) return err;
        }
    }
}

/// Insert typed text, adding a matching closer when allowed by the surrounding text.
fn insertTypedText(self: *Editor, text: []const u8) !void {
    // Inspect the original neighbors before inserting the opening character.
    const closing = AutoPair.autoPairClosing(&self.buffer, self.sel.head, text);

    if (closing) |byte| {
        const to_insert = [2]u8{ text[0], byte };
        const start = self.sel.head;

        // Stage History and exact edit data before mutating the document.
        const before = self.captureSnapshot();
        try self.history.prepareCommit(self.alloc);
        var transaction: Transaction = .{
            .before = before,
            .after = before,
        };
        errdefer transaction.deinit(self.alloc);
        try transaction.edit_records.ensureUnusedCapacity(self.alloc, 1);
        var record = try EditRecord.init(
            self.alloc,
            &self.buffer,
            start,
            start,
            &to_insert,
        );
        errdefer record.deinit(self.alloc);

        // Derive the pair-specific cursor policy from the original selection.
        const collapsed = Pos.eql(self.sel.anchor, self.sel.head);
        const desired_cursor = Pos{ .row = start.row, .col = start.col + 1 };

        // Apply the atomic text edit, then transfer its record without allocating.
        const edit_result = try self.applyEdit(start, start, &to_insert);
        record.inserted_end = edit_result.inserted_end;
        transaction.edit_records.appendAssumeCapacity(record);

        // Apply command-specific cursor policy before capturing the final snapshot.
        self.sel.anchor = edit_result.mapPos(self.sel.anchor);
        self.sel.head = desired_cursor;
        if (collapsed) {
            self.sel.anchor = desired_cursor;
        }
        self.goal_col = desired_cursor.col;

        // Publish the completed transaction. This cannot allocate.
        transaction.after = self.captureSnapshot();
        self.history.commitPrepared(self.alloc, transaction);
    } else {
        try self.insertBytes(text);
    }
}

test "insertTypedText records an auto-pair as one undo transaction" {
    var editor = try initTestEditor(" abc");
    defer editor.deinit();
    editor.mode = .insert;
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.insertTypedText("(");

    try std.testing.expectEqualStrings("() abc", editor.buffer.line(0));
    try std.testing.expectEqualDeep(
        Selection{ .anchor = .{ .col = 1 }, .head = .{ .col = 1 } },
        editor.sel,
    );
    try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
    try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
    try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{}, record.start);
    try std.testing.expectEqualDeep(Pos{}, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 2 }, record.inserted_end);
    try std.testing.expectEqualStrings("", record.removed);
    try std.testing.expectEqualStrings("()", record.inserted);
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
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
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
        self.gotoFileStart(extend);
    } else if (key.matches('e', .{})) {
        self.gotoFileEnd(extend);
    } else if (key.matches('h', .{})) {
        self.gotoLineStart(extend);
    } else if (key.matches('l', .{})) {
        self.gotoLineEnd(extend);
    } else if (key.matches('s', .{})) {
        self.gotoFirstNonBlank(extend);
    }
}

/// Move to the beginning of the document, extending the selection when requested.
fn gotoFileStart(self: *Editor, extend: bool) void {
    self.moveTo(.{}, extend);
}

/// Move to the first non-trailing line of the document, extending when requested.
fn gotoFileEnd(self: *Editor, extend: bool) void {
    self.moveTo(Motions.posFileEnd(&self.buffer), extend);
}

/// Move to the beginning of the current line, extending when requested.
fn gotoLineStart(self: *Editor, extend: bool) void {
    self.moveTo(.{ .row = self.sel.head.row, .col = 0 }, extend);
}

/// Move to the end of the current line, extending when requested.
fn gotoLineEnd(self: *Editor, extend: bool) void {
    self.moveTo(.{ .row = self.sel.head.row, .col = self.buffer.lineLen(self.sel.head.row) }, extend);
}

/// Move to the first non-blank byte of the current line, extending when requested.
fn gotoFirstNonBlank(self: *Editor, extend: bool) void {
    self.moveTo(.{ .row = self.sel.head.row, .col = Motions.firstNonBlank(&self.buffer, self.sel.head.row) }, extend);
}

test "goto commands move to semantic targets" {
    var editor = try initTestEditor("  alpha\nbeta");
    defer editor.deinit();

    editor.gotoFileStart(false);
    try std.testing.expectEqualDeep(Pos{ .row = 0, .col = 0 }, editor.sel.head);
    try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);

    editor.gotoFileEnd(false);
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 0 }, editor.sel.head);
    try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);

    editor.gotoLineEnd(false);
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 4 }, editor.sel.head);
    try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);

    editor.gotoLineStart(false);
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 0 }, editor.sel.head);
    try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);

    editor.moveTo(.{ .row = 0, .col = 0 }, false);
    editor.gotoFirstNonBlank(false);
    try std.testing.expectEqualDeep(Pos{ .row = 0, .col = 2 }, editor.sel.head);
    try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);

    editor.sel = .{
        .anchor = .{ .row = 0, .col = 1 },
        .head = .{ .row = 1, .col = 0 },
    };
    editor.gotoLineEnd(true);
    try std.testing.expectEqualDeep(Pos{ .row = 0, .col = 1 }, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .row = 1, .col = 4 }, editor.sel.head);
    try std.testing.expectEqual(@as(usize, 4), editor.goal_col);
}

test "ge keybinding moves to file end" {
    var editor = try initTestEditor("alpha\nbeta");
    defer editor.deinit();
    editor.buffer.modified = false;

    try editor.handleKey(.{ .codepoint = 'g' });
    try editor.handleKey(.{ .codepoint = 'e' });

    const expected: Pos = .{ .row = 1 };
    try std.testing.expectEqual(Mode.normal, editor.mode);
    try std.testing.expectEqualDeep(expected, editor.sel.head);
    try std.testing.expectEqualDeep(expected, editor.sel.anchor);
    try std.testing.expect(!editor.buffer.modified);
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
    const command = CommandParser.parse(self.cmd.items);

    switch (command) {
        .quit => {
            if (self.buffer.modified) {
                try self.setStatus("unsaved changes (use :q! to discard)", .{});
            } else {
                self.should_quit = true;
            }
        },
        .force_quit => {
            self.should_quit = true;
        },
        .write => |maybe_path| _ = try self.saveCommand(maybe_path),
        .write_quit => |maybe_path| {
            if (try self.saveCommand(maybe_path)) {
                self.should_quit = true;
            }
        },
        .goto_line_num => |line_num| {
            const goto_line = if (line_num < self.buffer.lineCount())
                line_num - 1
            else
                self.buffer.lineCount() - 2;
            self.moveTo(.{ .row = goto_line, .col = 0 }, extend);
        },
        .unknown => {
            try self.setStatus("unknown command: {s}", .{self.cmd.items});
        },
    }
}

/// Save the buffer, optionally setting its path first; report whether saving occurred.
fn saveCommand(self: *Editor, maybe_path: ?[]const u8) !bool {
    if (maybe_path) |path| {
        try self.buffer.setPath(path);
    }
    const written = self.buffer.save(self.io) catch |err| switch (err) {
        error.NoFileName => {
            try self.setStatus("no file name (use :w <path>)", .{});
            return false;
        },
        else => return err,
    };
    try self.setStatus("\"{s}\" {d} bytes written", .{ self.buffer.path.?, written });
    return true;
}

test ":wq without a filename does not quit" {
    var editor: Editor = .{
        .alloc = std.testing.allocator,
        .io = undefined,
        .buffer = try .init(std.testing.allocator),
    };
    defer editor.deinit();
    try editor.cmd.appendSlice(std.testing.allocator, "wq");
    try editor.runCommand(false);
    try std.testing.expectEqualStrings("no file name (use :w <path>)", editor.status.items);
    try std.testing.expect(!editor.should_quit);
}

test ":w! reports an unknown command" {
    var editor: Editor = .{
        .alloc = std.testing.allocator,
        .io = undefined,
        .buffer = try .init(std.testing.allocator),
    };
    defer editor.deinit();
    try editor.cmd.appendSlice(std.testing.allocator, "w!");
    try editor.runCommand(false);
    try std.testing.expectEqualStrings("unknown command: w!", editor.status.items);
    try std.testing.expect(!editor.should_quit);
}

test ":2 moves to the second line" {
    var editor = try initTestEditor("line one\nline two\nline three");
    defer editor.deinit();
    try std.testing.expectEqualDeep(@as(Selection, .{}), editor.sel);
    try editor.cmd.appendSlice(std.testing.allocator, "2");
    try editor.runCommand(false);
    const expected_sel: Selection = .{ .anchor = .{ .row = 1 }, .head = .{ .row = 1 } };
    try std.testing.expectEqualDeep(expected_sel, editor.sel);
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

        if (has_replaceable_bytes) {
            // Stage History and exact half-open deletion before replacement.
            const before = self.captureSnapshot();
            try self.history.prepareCommit(self.alloc);

            var transaction: Transaction = .{
                .before = before,
                .after = before,
            };
            errdefer transaction.deinit(self.alloc);

            try transaction.edit_records.ensureUnusedCapacity(self.alloc, 1);
            var record = try EditRecord.init(
                self.alloc,
                &self.buffer,
                start,
                end,
                text,
            );
            errdefer record.deinit(self.alloc);
            const edit_result = try self.applyEdit(start, end, text);
            record.inserted_end = edit_result.inserted_end;
            transaction.edit_records.appendAssumeCapacity(record);
            self.mode = .normal;
            // Publish the completed transaction. This cannot allocate.
            transaction.after = self.captureSnapshot();
            self.history.commitPrepared(self.alloc, transaction);
        } else {
            self.mode = .normal;
        }
    }
}

test "replaceKey records a replacement undo transaction" {
    var editor = try initTestEditor("abcd");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 2 } };
    editor.mode = .replace;
    editor.goal_col = 1;
    try editor.register.appendSlice(editor.alloc, "saved");
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.replaceKey(.{ .codepoint = '!' });
    try std.testing.expectEqualStrings("a!!d", editor.buffer.line(0));
    try std.testing.expectEqualDeep(Selection{ .anchor = .{ .col = 1 }, .head = .{ .col = 2 } }, editor.sel);
    try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
    try std.testing.expectEqual(Mode.normal, editor.mode);
    try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqualStrings("saved", editor.register.items);

    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, record.start);
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 3 }, record.inserted_end);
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
        try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
        try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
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
        try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
        try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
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
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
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

/// Move by a signed row offset while retaining the desired column.
fn moveVertical(self: *Editor, delta: isize, extend: bool) void {
    const goal = self.goal_col;
    self.moveTo(Motions.posVertical(&self.buffer, self.sel.head, delta, goal), extend);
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

// ---------------------------------------------------------------------------
// Word motions
// ---------------------------------------------------------------------------

/// `w/W`: select toward the next short/long word start, stopping at newline boundaries.
fn wordForwardOnce(self: *Editor, extend: bool, kind: Motions.WordKind) void {
    self.status.clearRetainingCapacity();
    if (Motions.selWordForward(&self.buffer, self.sel, extend, kind)) |sel| {
        self.sel = sel;
        self.goal_col = sel.head.col;
    }
}

/// Repeat `w/W` for the chosen word kind; `extend` retains the existing anchor.
fn wordForward(self: *Editor, extend: bool, count: usize, kind: Motions.WordKind) void {
    std.debug.assert(count > 0);
    for (0..count) |_| self.wordForwardOnce(extend, kind);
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
fn wordEndOnce(self: *Editor, extend: bool, kind: Motions.WordKind) void {
    self.status.clearRetainingCapacity();
    if (Motions.selWordEnd(&self.buffer, self.sel, extend, kind)) |sel| {
        self.sel = sel;
        self.goal_col = sel.head.col;
    }
}

/// Repeat `e/E` for the chosen word kind; `extend` retains the existing anchor.
fn wordEnd(self: *Editor, extend: bool, count: usize, kind: Motions.WordKind) void {
    std.debug.assert(count > 0);
    for (0..count) |_| self.wordEndOnce(extend, kind);
}

test "wordEndOnce updates goal column" {
    var editor = try initTestEditor("pub const");
    defer editor.deinit();
    // Deliberately set goal col to a different value
    editor.goal_col = 99;

    editor.wordEndOnce(false, .short);
    try expectSelectedText(&editor, "pub");
    try std.testing.expectEqual(2, editor.sel.head.col);
    try std.testing.expectEqual(2, editor.goal_col);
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
fn wordBackwardOnce(self: *Editor, extend: bool, kind: Motions.WordKind) void {
    self.status.clearRetainingCapacity();
    if (Motions.selWordBackward(&self.buffer, self.sel, extend, kind)) |sel| {
        self.sel = sel;
        self.goal_col = sel.head.col;
    }
}

/// Repeat `b/B` for the chosen word kind; `extend` retains the existing anchor.
fn wordBackward(self: *Editor, extend: bool, count: usize, kind: Motions.WordKind) void {
    std.debug.assert(count > 0);
    for (0..count) |_| self.wordBackwardOnce(extend, kind);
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

/// Trim whitespace from the selection and update editor cursor state.
fn trimSelection(self: *Editor) void {
    self.status.clearRetainingCapacity();
    self.sel.trim(&self.buffer);
    self.goal_col = self.sel.head.col;
}

// ---------------------------------------------------------------------------
// Line selections
// ---------------------------------------------------------------------------

/// `x`: select the whole current line; press again to extend downwards.
fn selectLineOnce(self: *Editor) void {
    self.status.clearRetainingCapacity();
    self.sel = Motions.selLineOnce(&self.buffer, self.sel);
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
    self.sel = Motions.selExtendToLineBounds(&self.buffer, self.sel);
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
    try std.testing.expectEqual(Mode.normal, editor.mode);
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
    try std.testing.expectEqual(Mode.select, editor.mode);
}

/// `Alt-x`: Shrink selection to line bounds.
fn shrinkToLineBounds(self: *Editor) void {
    self.status.clearRetainingCapacity();
    self.sel = Motions.selShrinkToLineBounds(&self.buffer, self.sel);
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

// ---------------------------------------------------------------------------
// Text changes and selection remapping
// ---------------------------------------------------------------------------

/// Copy selection, preferred column, and mode without modifying the editor.
fn captureSnapshot(self: *const Editor) EditorSnapshot {
    return .{
        .sel = self.sel,
        .goal_col = self.goal_col,
        .mode = self.mode,
    };
}

/// Restore only the captured fields, without allocation, clamping, or text edits.
/// The caller must first ensure the document matches this snapshot's positions
/// (for history replay, restore text before restoring its matching snapshot).
fn restoreSnapshot(self: *Editor, snapshot: EditorSnapshot) void {
    self.sel = snapshot.sel;
    self.goal_col = snapshot.goal_col;
    self.mode = snapshot.mode;
}

test "EditorSnapshot can record and restore Editor state" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    const orig_sel: Selection = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    const orig_goal_col: usize = 1;
    const orig_mode: Mode = .select;
    editor.sel = orig_sel;
    editor.goal_col = orig_goal_col;
    editor.mode = orig_mode;

    const snapshot = editor.captureSnapshot();

    editor.sel = .{ .anchor = .{ .col = 2 }, .head = .{ .col = 3 } };
    editor.goal_col = 2;
    editor.mode = .normal;

    editor.restoreSnapshot(snapshot);
    try std.testing.expectEqualDeep(orig_sel, editor.sel);
    try std.testing.expectEqual(orig_goal_col, editor.goal_col);
    try std.testing.expectEqual(orig_mode, editor.mode);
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

fn stageUndo(self: *const Editor, transaction: *const Transaction) !Buffer {
    var staged = try self.buffer.cloneText();
    errdefer staged.deinit();

    var index = transaction.edit_records.items.len;
    while (index > 0) {
        index -= 1;
        const record = transaction.edit_records.items[index];

        _ = try staged.replaceRange(
            record.start,
            record.inserted_end,
            record.removed,
        );
    }

    return staged;
}

fn stageRedo(self: *const Editor, transaction: *const Transaction) !Buffer {
    var staged = try self.buffer.cloneText();
    errdefer staged.deinit();

    for (transaction.edit_records.items) |record| {
        _ = try staged.replaceRange(
            record.start,
            record.old_end,
            record.inserted,
        );
    }

    return staged;
}

fn undo(self: *Editor) !void {
    const transaction = self.history.newestUndo() orelse return;
    try self.history.prepareUndo(self.alloc);

    var staged = try self.stageUndo(transaction);
    defer staged.deinit();

    const before = transaction.before;

    self.buffer.swapText(&staged);
    self.restoreSnapshot(before);
    self.history.moveUndoToRedoPrepared();
}

fn redo(self: *Editor) !void {
    const transaction = self.history.newestRedo() orelse return;
    try self.history.prepareRedo(self.alloc);

    var staged = try self.stageRedo(transaction);
    defer staged.deinit();

    const after = transaction.after;

    self.buffer.swapText(&staged);
    self.restoreSnapshot(after);
    self.history.moveRedoToUndoPrepared();
}

test "undo reverses a recorded insertion" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.mode = .insert;
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.insertBytes("!");
    try std.testing.expectEqualStrings("!hello", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);

    try editor.undo();

    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);
}

test "u undoes the newest edit" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.buffer.modified = false;

    try editor.insertBytes("!");
    try editor.handleKey(.{ .codepoint = 'u' });

    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expectEqual(Mode.normal, editor.mode);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);
}

test "redo reapplies a recorded insertion" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.mode = .insert;
    editor.buffer.modified = false;

    try editor.insertBytes("!");
    const after = editor.captureSnapshot();
    try editor.undo();
    try editor.redo();

    try std.testing.expectEqualStrings("!hello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "U reapplies the newest undone edit" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.buffer.modified = false;

    try editor.insertBytes("!");
    try editor.handleKey(.{ .codepoint = 'u' });
    try editor.handleKey(.{ .codepoint = 'U' });

    try std.testing.expectEqualStrings("!hello", editor.buffer.line(0));
    try std.testing.expectEqual(Mode.normal, editor.mode);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo and redo auto-pair insertion" {
    var editor = try initTestEditor("");
    defer editor.deinit();
    editor.mode = .insert;
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.insertTypedText("(");
    try std.testing.expectEqualStrings("()", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
    try std.testing.expect(editor.buffer.modified);

    const after = editor.captureSnapshot();
    try editor.undo();

    try std.testing.expectEqualStrings("", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(!editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.redo();

    try std.testing.expectEqualStrings("()", editor.buffer.line(0));
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo and redo pair backspace deletion" {
    var editor = try initTestEditor("()");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 1 } };
    editor.mode = .insert;
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.backspace();
    try std.testing.expectEqualStrings("", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
    try std.testing.expect(editor.buffer.modified);

    const after = editor.captureSnapshot();
    try editor.undo();

    try std.testing.expectEqualStrings("()", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(!editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.redo();

    try std.testing.expectEqualStrings("", editor.buffer.line(0));
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo and redo selection deletion preserves snapshots" {
    var editor = try initTestEditor("Hello world!");
    defer editor.deinit();
    editor.mode = .select;
    editor.sel = .{ .anchor = .{ .col = 10 }, .head = .{ .col = 6 } };
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.deleteSelection(false);
    try std.testing.expectEqualStrings("Hello !", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
    try std.testing.expect(editor.buffer.modified);

    const after = editor.captureSnapshot();
    try editor.undo();

    try std.testing.expectEqualStrings("Hello world!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(!editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.redo();

    try std.testing.expectEqualStrings("Hello !", editor.buffer.line(0));
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo and redo normal-mode paste" {
    var editor = try initTestEditor("Hello !");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .col = 5 }, .head = .{ .col = 5 } };
    editor.buffer.modified = false;
    editor.mode = .normal;
    try editor.register.appendSlice(std.testing.allocator, "world");
    const before = editor.captureSnapshot();

    try editor.paste(.after, 1);
    try std.testing.expectEqualStrings("Hello world!", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
    try std.testing.expect(editor.buffer.modified);

    const after = editor.captureSnapshot();
    try editor.undo();

    try std.testing.expectEqualStrings("Hello !", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(!editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.redo();

    try std.testing.expectEqualStrings("Hello world!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo and redo select-mode paste" {
    var editor = try initTestEditor("Hello !");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .col = 5 }, .head = .{ .col = 0 } };
    editor.buffer.modified = false;
    editor.mode = .select;
    try editor.register.appendSlice(std.testing.allocator, "world");
    const before = editor.captureSnapshot();

    try editor.paste(.after, 1);
    try std.testing.expectEqualStrings("Hello world!", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
    try std.testing.expect(editor.buffer.modified);

    const after = editor.captureSnapshot();
    try editor.undo();

    try std.testing.expectEqualStrings("Hello !", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(!editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.redo();

    try std.testing.expectEqualStrings("Hello world!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo and redo counted line opening" {
    var editor = try initTestEditor("Hello there!");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 1 } };
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.openBelow(3);
    try std.testing.expectEqual(@as(usize, 4), editor.buffer.lineCount());
    try std.testing.expectEqualStrings("Hello there!", editor.buffer.line(0));
    for (1..4) |i| {
        try std.testing.expectEqualStrings("", editor.buffer.line(i));
    }
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
    try std.testing.expect(editor.buffer.modified);

    const after = editor.captureSnapshot();
    try editor.undo();

    try std.testing.expectEqual(@as(usize, 1), editor.buffer.lineCount());
    try std.testing.expectEqualStrings("Hello there!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(!editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.redo();

    try std.testing.expectEqual(@as(usize, 4), editor.buffer.lineCount());
    try std.testing.expectEqualStrings("Hello there!", editor.buffer.line(0));
    for (1..4) |i| {
        try std.testing.expectEqualStrings("", editor.buffer.line(i));
    }
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo and redo counted line opening above" {
    var editor = try initTestEditor("Hello there!");
    defer editor.deinit();
    editor.mode = .select;
    editor.sel = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 1 } };
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.openAbove(3);
    try std.testing.expectEqual(@as(usize, 4), editor.buffer.lineCount());
    for (0..3) |i| {
        try std.testing.expectEqualStrings("", editor.buffer.line(i));
    }
    try std.testing.expectEqualStrings("Hello there!", editor.buffer.line(3));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const after = editor.captureSnapshot();
    try editor.undo();

    try std.testing.expectEqual(@as(usize, 1), editor.buffer.lineCount());
    try std.testing.expectEqualStrings("Hello there!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.redo();

    try std.testing.expectEqual(@as(usize, 4), editor.buffer.lineCount());
    for (0..3) |i| {
        try std.testing.expectEqualStrings("", editor.buffer.line(i));
    }
    try std.testing.expectEqualStrings("Hello there!", editor.buffer.line(3));
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo and redo replace-key replacement" {
    var editor = try initTestEditor("Hello world...");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .col = 11 }, .head = .{ .col = 13 } };
    editor.mode = .replace;
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.replaceKey(.{ .codepoint = '!' });
    try std.testing.expectEqualStrings("Hello world!!!", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
    try std.testing.expect(editor.buffer.modified);

    const after = editor.captureSnapshot();
    try editor.undo();

    try std.testing.expectEqualStrings("Hello world...", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(!editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.redo();

    try std.testing.expectEqualStrings("Hello world!!!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    // TODO: uncomment this after part 9 is done
    // try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo and redo register replacement" {
    var editor = try initTestEditor("Hello from the best editor, VScode!");
    defer editor.deinit();
    editor.mode = .select;
    editor.sel = .{ .anchor = .{ .col = 33 }, .head = .{ .col = 28 } };
    editor.goal_col = 28;
    editor.buffer.modified = false;
    try editor.register.appendSlice(editor.alloc, "Calliope");
    const before = editor.captureSnapshot();

    try editor.replaceSelectionWithRegister();
    try std.testing.expectEqualStrings("Hello from the best editor, Calliope!", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const after = editor.captureSnapshot();
    try editor.undo();

    try std.testing.expectEqualStrings("Hello from the best editor, VScode!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(before, editor.captureSnapshot());
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.redo();

    try std.testing.expectEqualStrings("Hello from the best editor, Calliope!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(after, editor.captureSnapshot());
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "undo preserves document snapshot and history on every staging allocation failure" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = failing_alloc_state.allocator();
        var editor: Editor = .{
            .alloc = alloc,
            .io = undefined,
            .buffer = try .init(alloc),
            .mode = .insert,
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "hello");
        editor.buffer.modified = false;
        try editor.insertBytes("!");
        const after = editor.captureSnapshot();
        const modified = editor.buffer.modified;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (editor.undo()) |_| {
            try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqualStrings("!hello", editor.buffer.line(0));
            try std.testing.expectEqualDeep(after, editor.captureSnapshot());
            try std.testing.expectEqual(modified, editor.buffer.modified);
            try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
        }
    }
}

test "redo preserves document snapshot and history on every staging allocation failure" {
    var offset: usize = 0;
    while (true) : (offset += 1) {
        var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const alloc = failing_alloc_state.allocator();
        var editor: Editor = .{
            .alloc = alloc,
            .io = undefined,
            .buffer = try .init(alloc),
            .mode = .insert,
        };
        defer editor.deinit();
        _ = try editor.buffer.insertText(.{}, "hello");
        editor.buffer.modified = false;
        try editor.insertBytes("!");
        try editor.undo();
        const before = editor.captureSnapshot();
        const modified = editor.buffer.modified;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (editor.redo()) |_| {
            try std.testing.expectEqualStrings("!hello", editor.buffer.line(0));
            try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
            try std.testing.expectEqualDeep(before, editor.captureSnapshot());
            try std.testing.expectEqual(modified, editor.buffer.modified);
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);
        }
    }
}

test "new edit after undo clears redo history" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.buffer.modified = false;

    try editor.insertBytes("A");
    try editor.undo();
    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.insertBytes("B");

    try std.testing.expectEqualStrings("Bhello", editor.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "no-op commands preserve redo history" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.buffer.modified = false;

    try editor.insertBytes("!");
    try editor.undo();
    const snapshot = editor.captureSnapshot();

    try editor.insertBytes("");
    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(snapshot, editor.captureSnapshot());
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);

    try editor.paste(.after, 1);
    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(snapshot, editor.captureSnapshot());
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);
}

test "empty insert and empty register paste create no undo transaction" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.buffer.modified = false;
    const snapshot = editor.captureSnapshot();

    try editor.insertBytes("");
    try editor.paste(.after, 1);

    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(snapshot, editor.captureSnapshot());
    try std.testing.expect(!editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "failed edit preserves redo history" {
    var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing_alloc_state.allocator();
    var editor: Editor = .{
        .alloc = alloc,
        .io = undefined,
        .buffer = try .init(alloc),
    };
    defer editor.deinit();
    _ = try editor.buffer.insertText(.{}, "hello");
    editor.buffer.modified = false;
    try editor.insertBytes("!");
    try editor.undo();
    const snapshot = editor.captureSnapshot();
    const modified = editor.buffer.modified;

    failing_alloc_state.fail_index = failing_alloc_state.alloc_index;
    try std.testing.expectError(error.OutOfMemory, editor.insertBytes("?"));

    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(snapshot, editor.captureSnapshot());
    try std.testing.expectEqual(modified, editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), editor.history.redo_stack.items.len);
}

/// Insert text at the head and shift selection endpoints to preserve selected text.
fn insertBytes(self: *Editor, text: []const u8) !void {
    const start = self.sel.head;

    if (text.len == 0) return;

    // Put the new transaction/recording path here for non-empty text.
    const before = self.captureSnapshot();

    try self.history.prepareCommit(self.alloc);

    var transaction: Transaction = .{
        .before = before,
        .after = before,
    };
    errdefer transaction.deinit(self.alloc);

    try transaction.edit_records.ensureUnusedCapacity(self.alloc, 1);

    var record = try EditRecord.init(
        self.alloc,
        &self.buffer,
        start,
        start,
        text,
    );
    errdefer record.deinit(self.alloc);

    const edit_result = try self.applyEdit(start, start, text);
    const end = edit_result.inserted_end;

    self.sel.anchor = edit_result.mapPos(self.sel.anchor);
    self.sel.head = end;
    self.goal_col = end.col;

    record.inserted_end = end;
    transaction.edit_records.appendAssumeCapacity(record);

    transaction.after = self.captureSnapshot();
    self.history.commitPrepared(self.alloc, transaction);
}

test "insertBytes records an undo transaction" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.mode = .insert;
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.insertBytes("!");

    try std.testing.expectEqualStrings("!hello", editor.buffer.line(0));
    try std.testing.expectEqualDeep(Selection{ .anchor = .{ .col = 1 }, .head = .{ .col = 1 } }, editor.sel);
    try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
    try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
    try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{}, record.start);
    try std.testing.expectEqualDeep(Pos{}, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, record.inserted_end);
    try std.testing.expectEqualStrings("", record.removed);
    try std.testing.expectEqualStrings("!", record.inserted);
}

test "insertBytes does not record an empty insertion" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.mode = .insert;
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.insertBytes("");

    try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
    try std.testing.expect(!editor.buffer.modified);
    try std.testing.expectEqualDeep(before.sel, editor.sel);
    try std.testing.expectEqual(before.goal_col, editor.goal_col);
    try std.testing.expectEqual(before.mode, editor.mode);
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
}

test "insertBytes preserves editor state when editing fails" {
    const mode: Mode = .insert;
    const sel: Selection = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    const goal_col: usize = 1;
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
        editor.mode = mode;
        editor.sel = sel;
        editor.goal_col = goal_col;
        editor.buffer.modified = false;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (editor.insertBytes("XY")) |_| {
            try std.testing.expectEqualStrings("hXYello", editor.buffer.line(0));
            try std.testing.expectEqualDeep(Selection{ .anchor = .{ .col = 5 }, .head = .{ .col = 3 } }, editor.sel);
            try std.testing.expectEqual(mode, editor.mode);
            try std.testing.expectEqual(@as(usize, 3), editor.goal_col);
            try std.testing.expect(editor.buffer.modified);
            try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(1, editor.buffer.lineCount());
            try std.testing.expectEqualStrings("hello", editor.buffer.line(0));
            try std.testing.expectEqualDeep(sel, editor.sel);
            try std.testing.expectEqual(mode, editor.mode);
            try std.testing.expectEqual(goal_col, editor.goal_col);
            try std.testing.expect(!editor.buffer.modified);
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
        }
    }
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

    // Stage History and exact half-open selection range before mutating.
    const before = self.captureSnapshot();
    try self.history.prepareCommit(self.alloc);

    var transaction: Transaction = .{
        .before = before,
        .after = before,
    };
    errdefer transaction.deinit(self.alloc);

    try transaction.edit_records.ensureUnusedCapacity(self.alloc, 1);
    var record = try EditRecord.init(
        self.alloc,
        &self.buffer,
        start,
        end,
        "",
    );
    errdefer record.deinit(self.alloc);

    // Apply the edit.
    const edit_result = try self.applyEdit(start, end, "");
    if (yank_first) {
        std.mem.swap(std.ArrayList(u8), &self.register, &temp_register);
    }

    record.inserted_end = edit_result.inserted_end;
    transaction.edit_records.appendAssumeCapacity(record);

    self.moveTo(start, false);

    // Publish the completed transaction. This cannot allocate.
    transaction.after = self.captureSnapshot();
    self.history.commitPrepared(self.alloc, transaction);
}

test "deleteSelection records a deletion undo transaction" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.mode = .select;
    editor.sel = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    editor.goal_col = 1;
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.deleteSelection(true);

    try std.testing.expectEqualStrings("ho", editor.buffer.line(0));
    try std.testing.expectEqualDeep(
        Selection{ .anchor = .{ .col = 1 }, .head = .{ .col = 1 } },
        editor.sel,
    );
    try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
    try std.testing.expectEqual(Mode.select, editor.mode);
    try std.testing.expectEqualStrings("ell", editor.register.items);
    try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
    try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, record.start);
    try std.testing.expectEqualDeep(Pos{ .col = 4 }, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 1 }, record.inserted_end);
    try std.testing.expectEqualStrings("ell", record.removed);
    try std.testing.expectEqualStrings("", record.inserted);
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
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
            if (err != error.OutOfMemory) return err;
        }
    }
}

/// Yank and delete the inclusive selection, collapse to its start, and enter insert mode.
/// On failure, preserves text, register, selection, goal column, and mode.
fn changeSelection(self: *Editor) !void {
    try self.deleteSelection(true);
    self.enterInsert();

    // Amend the committed deletion snapshot to include `c`'s final insert-mode state.
    std.debug.assert(self.history.undo_stack.items.len > 0);
    const transaction = &self.history.undo_stack.items[
        self.history.undo_stack.items.len - 1
    ];
    transaction.after = self.captureSnapshot();
}

test "changeSelection records insert-mode after snapshot" {
    var editor = try initTestEditor("hello");
    defer editor.deinit();
    editor.mode = .select;
    editor.sel = .{ .anchor = .{ .col = 3 }, .head = .{ .col = 1 } };
    editor.goal_col = 1;
    editor.buffer.modified = false;

    try editor.changeSelection();

    const expected_sel: Selection = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 1 } };
    try std.testing.expectEqualStrings("ho", editor.buffer.line(0));
    try std.testing.expectEqual(Mode.insert, editor.mode);
    try std.testing.expectEqualDeep(expected_sel, editor.sel);
    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqual(Mode.insert, transaction.after.mode);
    try std.testing.expectEqualDeep(expected_sel, transaction.after.sel);
    try std.testing.expectEqual(@as(usize, 1), transaction.after.goal_col);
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

    // Stage History and exact half-open deletion before insertion.
    const before = self.captureSnapshot();
    try self.history.prepareCommit(self.alloc);

    var transaction: Transaction = .{
        .before = before,
        .after = before,
    };
    errdefer transaction.deinit(self.alloc);

    try transaction.edit_records.ensureUnusedCapacity(self.alloc, 1);
    var record = try EditRecord.init(
        self.alloc,
        &self.buffer,
        target,
        target,
        to_insert.items,
    );
    errdefer record.deinit(self.alloc);

    const edit_result = try self.applyEdit(target, target, to_insert.items);
    if (self.mode == .select) {
        self.sel.anchor = edit_result.mapPos(self.sel.anchor);
        self.sel.head = edit_result.mapPos(self.sel.head);
    } else if (self.mode == .normal) {
        self.sel.anchor = target;
        self.sel.head = Motions.posLeft(&self.buffer, edit_result.inserted_end, 1);
    } else {
        unreachable;
    }
    self.goal_col = self.sel.head.col;

    record.inserted_end = edit_result.inserted_end;
    transaction.edit_records.appendAssumeCapacity(record);

    // Publish the completed transaction. This cannot allocate.
    transaction.after = self.captureSnapshot();
    self.history.commitPrepared(self.alloc, transaction);
}

test "paste records an insertion undo transaction" {
    for ([_]Where{ .before, .after }) |where| {
        var editor = try initTestEditor("hello");
        defer editor.deinit();
        try editor.register.appendSlice(std.testing.allocator, "XY");
        editor.sel = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 3 } };
        editor.goal_col = 1;
        editor.buffer.modified = false;
        const before = editor.captureSnapshot();

        try editor.paste(where, 1);
        try std.testing.expectEqualStrings(if (where == .before) "hXYello" else "hellXYo", editor.buffer.line(0));
        const expected_sel: Selection = if (where == .before) .{
            .anchor = .{ .col = 1 },
            .head = .{ .col = 2 },
        } else .{
            .anchor = .{ .col = 4 },
            .head = .{ .col = 5 },
        };
        try std.testing.expectEqualDeep(expected_sel, editor.sel);
        try std.testing.expectEqual(expected_sel.head.col, editor.goal_col);
        try std.testing.expect(editor.buffer.modified);
        try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
        try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

        const transaction = &editor.history.undo_stack.items[0];
        try std.testing.expectEqualDeep(before, transaction.before);
        try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
        try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

        const record = &transaction.edit_records.items[0];
        try std.testing.expectEqualDeep(expected_sel.anchor, record.start);
        try std.testing.expectEqualDeep(expected_sel.anchor, record.old_end);
        try std.testing.expectEqualDeep(editor.buffer.posForwardOrEnd(expected_sel.head), record.inserted_end);
        try std.testing.expectEqualStrings("", record.removed);
        try std.testing.expectEqualStrings("XY", record.inserted);
    }
}

test "paste with count > 1 records a single insertion undo transaction" {
    for ([_]Where{ .before, .after }) |where| {
        var editor = try initTestEditor("hello");
        defer editor.deinit();
        try editor.register.appendSlice(std.testing.allocator, "XY");
        editor.sel = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 3 } };
        editor.goal_col = 1;
        editor.buffer.modified = false;
        const before = editor.captureSnapshot();

        try editor.paste(where, 2);
        try std.testing.expectEqualStrings(if (where == .before) "hXYXYello" else "hellXYXYo", editor.buffer.line(0));
        const expected_sel: Selection = if (where == .before) .{
            .anchor = .{ .col = 1 },
            .head = .{ .col = 4 },
        } else .{
            .anchor = .{ .col = 4 },
            .head = .{ .col = 7 },
        };
        try std.testing.expectEqualDeep(expected_sel, editor.sel);
        try std.testing.expectEqual(expected_sel.head.col, editor.goal_col);
        try std.testing.expect(editor.buffer.modified);
        try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
        try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

        const transaction = &editor.history.undo_stack.items[0];
        try std.testing.expectEqualDeep(before, transaction.before);
        try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
        try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

        const record = &transaction.edit_records.items[0];
        try std.testing.expectEqualDeep(expected_sel.anchor, record.start);
        try std.testing.expectEqualDeep(expected_sel.anchor, record.old_end);
        try std.testing.expectEqualDeep(editor.buffer.posForwardOrEnd(expected_sel.head), record.inserted_end);
        try std.testing.expectEqualStrings("", record.removed);
        try std.testing.expectEqualStrings("XYXY", record.inserted);
    }
}

test "paste in select mode records its final selection snapshot" {
    for ([_]Where{ .before, .after }) |where| {
        var editor = try initTestEditor("hello");
        defer editor.deinit();
        try editor.register.appendSlice(std.testing.allocator, "XY");
        editor.sel = .{ .anchor = .{ .col = 1 }, .head = .{ .col = 3 } };
        editor.goal_col = 1;
        editor.mode = .select;
        editor.buffer.modified = false;
        const before = editor.captureSnapshot();

        try editor.paste(where, 1);
        try std.testing.expectEqualStrings(if (where == .before) "hXYello" else "hellXYo", editor.buffer.line(0));
        const expected_sel: Selection = if (where == .before) .{
            .anchor = .{ .col = 3 },
            .head = .{ .col = 5 },
        } else .{
            .anchor = .{ .col = 1 },
            .head = .{ .col = 3 },
        };
        try std.testing.expectEqualDeep(expected_sel, editor.sel);
        try std.testing.expectEqual(expected_sel.head.col, editor.goal_col);
        try std.testing.expect(editor.buffer.modified);
        try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
        try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

        const transaction = &editor.history.undo_stack.items[0];
        try std.testing.expectEqualDeep(before, transaction.before);
        try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
        try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

        const record = &transaction.edit_records.items[0];
        try std.testing.expectEqualDeep(Pos{ .col = if (where == .before) 1 else 4 }, record.start);
        try std.testing.expectEqualDeep(Pos{ .col = if (where == .before) 1 else 4 }, record.old_end);
        try std.testing.expectEqualDeep(Pos{ .col = if (where == .before) 3 else 6 }, record.inserted_end);
        try std.testing.expectEqualStrings("", record.removed);
        try std.testing.expectEqualStrings("XY", record.inserted);
    }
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
                    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
                    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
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

    // Stage History and exact half-open deletion before replacement.
    const before = self.captureSnapshot();
    try self.history.prepareCommit(self.alloc);

    var transaction: Transaction = .{
        .before = before,
        .after = before,
    };
    errdefer transaction.deinit(self.alloc);

    try transaction.edit_records.ensureUnusedCapacity(self.alloc, 1);
    var record = try EditRecord.init(
        self.alloc,
        &self.buffer,
        start,
        end,
        self.register.items,
    );
    errdefer record.deinit(self.alloc);

    const pos = (try self.applyEdit(start, end, self.register.items)).inserted_end;
    self.sel.anchor = start;
    self.sel.head = self.buffer.posBackwardOrEnd(pos);
    self.mode = .normal;
    if (reversed) std.mem.swap(Pos, &self.sel.anchor, &self.sel.head);
    self.goal_col = self.sel.head.col;

    record.inserted_end = pos;
    transaction.edit_records.appendAssumeCapacity(record);

    // Publish the completed transaction. This cannot allocate.
    transaction.after = self.captureSnapshot();
    self.history.commitPrepared(self.alloc, transaction);
}

test "replaceSelectionWithRegister records one replacement undo transaction" {
    var editor = try initTestEditor("Hello from the best editor, VScode!");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .col = 33 }, .head = .{ .col = 28 } };
    editor.buffer.modified = false;
    try editor.register.appendSlice(editor.alloc, "Calliope");
    editor.goal_col = 28;
    const before = editor.captureSnapshot();

    try editor.replaceSelectionWithRegister();

    try std.testing.expectEqual(1, editor.buffer.lineCount());
    try std.testing.expectEqualStrings("Hello from the best editor, Calliope!", editor.buffer.line(0));
    try std.testing.expectEqualDeep(Pos{ .col = 35 }, editor.sel.anchor);
    try std.testing.expectEqualDeep(Pos{ .col = 28 }, editor.sel.head);
    try std.testing.expectEqual(28, editor.goal_col);
    try std.testing.expectEqual(Mode.normal, editor.mode);
    try std.testing.expect(editor.buffer.modified);
    try std.testing.expectEqualStrings("Calliope", editor.register.items);

    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{ .col = 28 }, record.start);
    try std.testing.expectEqualDeep(Pos{ .col = 34 }, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .col = 36 }, record.inserted_end);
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
    try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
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
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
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

    // Stage History and exact half-open range before insertion.
    const before = self.captureSnapshot();
    try self.history.prepareCommit(self.alloc);

    var transaction: Transaction = .{
        .before = before,
        .after = before,
    };
    errdefer transaction.deinit(self.alloc);

    try transaction.edit_records.ensureUnusedCapacity(self.alloc, 1);
    var record = try EditRecord.init(
        self.alloc,
        &self.buffer,
        start,
        start,
        newlines,
    );
    errdefer record.deinit(self.alloc);

    const pos = (try self.applyEdit(start, start, newlines)).inserted_end;
    self.moveTo(pos, false);
    self.enterInsert();

    record.inserted_end = pos;
    transaction.edit_records.appendAssumeCapacity(record);

    // Publish the completed transaction. This cannot allocate.
    transaction.after = self.captureSnapshot();
    self.history.commitPrepared(self.alloc, transaction);
}

test "openBelow records one counted opening undo transaction" {
    var editor = try initTestEditor("Hello from Calliope!\nThis is the best editor ever!\nYes it really is!\nAgree?");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .row = 1, .col = 8 }, .head = .{ .row = 2, .col = 9 } };
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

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

    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
    try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, record.start);
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .row = 3 }, record.inserted_end);
}

test "openBelow with count > 1 records one counted opening undo transaction" {
    var editor = try initTestEditor("Hello from Calliope!\nThis is the best editor ever!\nYes it really is!\nAgree?");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .row = 1, .col = 8 }, .head = .{ .row = 2, .col = 9 } };
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.openBelow(2);

    const expected_lines = [_][]const u8{
        "Hello from Calliope!",
        "This is the best editor ever!",
        "Yes it really is!",
        "",
        "",
        "Agree?",
    };
    try std.testing.expectEqual(expected_lines.len, editor.buffer.lineCount());
    for (expected_lines, 0..) |expected, row| {
        try std.testing.expectEqualStrings(expected, editor.buffer.line(row));
    }
    try std.testing.expectEqualDeep(Pos{ .row = 4 }, editor.sel.head);
    try std.testing.expectEqualDeep(editor.sel.head, editor.sel.anchor);
    try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
    try std.testing.expectEqual(Mode.insert, editor.mode);
    try std.testing.expect(editor.buffer.modified);

    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
    try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, record.start);
    try std.testing.expectEqualDeep(Pos{ .row = 2, .col = 17 }, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .row = 4 }, record.inserted_end);
}

test "openBelow preserves editor state at every allocation failure" {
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
        _ = try editor.buffer.insertText(.{}, "one\ntwo");
        const selection: Selection = .{
            .anchor = .{ .row = 1, .col = 1 },
            .head = .{ .row = 1, .col = 1 },
        };
        editor.sel = selection;
        editor.mode = .select;
        editor.goal_col = 1;
        editor.buffer.modified = false;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (editor.openBelow(2)) |_| {
            try std.testing.expectEqual(@as(usize, 4), editor.buffer.lineCount());
            try std.testing.expectEqualStrings("one", editor.buffer.line(0));
            try std.testing.expectEqualStrings("two", editor.buffer.line(1));
            try std.testing.expectEqualStrings("", editor.buffer.line(2));
            try std.testing.expectEqualStrings("", editor.buffer.line(3));
            try std.testing.expectEqualDeep(Pos{ .row = 3 }, editor.sel.anchor);
            try std.testing.expectEqualDeep(editor.sel.anchor, editor.sel.head);
            try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
            try std.testing.expectEqual(Mode.insert, editor.mode);
            try std.testing.expect(editor.buffer.modified);
            try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(@as(usize, 2), editor.buffer.lineCount());
            try std.testing.expectEqualStrings("one", editor.buffer.line(0));
            try std.testing.expectEqualStrings("two", editor.buffer.line(1));
            try std.testing.expectEqualDeep(selection, editor.sel);
            try std.testing.expectEqual(Mode.select, editor.mode);
            try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
            try std.testing.expect(!editor.buffer.modified);
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
        }
    }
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

    // Stage History and exact half-open range before insertion.
    const before = self.captureSnapshot();

    var transaction: Transaction = .{
        .before = before,
        .after = before,
    };
    errdefer transaction.deinit(self.alloc);

    try transaction.edit_records.ensureUnusedCapacity(self.alloc, 1);
    var record = try EditRecord.init(
        self.alloc,
        &self.buffer,
        start,
        start,
        newlines,
    );
    errdefer record.deinit(self.alloc);

    try self.history.prepareCommit(self.alloc);
    const pos = (try self.applyEdit(start, start, newlines)).inserted_end;
    self.moveTo(.{ .row = pos.row - count }, false);
    self.enterInsert();

    record.inserted_end = pos;
    transaction.edit_records.appendAssumeCapacity(record);

    // Publish the completed transaction. This cannot allocate.
    transaction.after = self.captureSnapshot();
    self.history.commitPrepared(self.alloc, transaction);
}

test "openAbove records one counted opening undo transaction" {
    var editor = try initTestEditor("Hello from Calliope!\nThis is the best editor ever!\nYes it really is!\nAgree?");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .row = 1, .col = 8 }, .head = .{ .row = 2, .col = 9 } };
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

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

    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
    try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{ .row = 1 }, record.start);
    try std.testing.expectEqualDeep(Pos{ .row = 1 }, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .row = 2 }, record.inserted_end);
}

test "openAbove with count > 1 records one counted opening undo transaction" {
    var editor = try initTestEditor("Hello from Calliope!\nThis is the best editor ever!\nYes it really is!\nAgree?");
    defer editor.deinit();
    editor.sel = .{ .anchor = .{ .row = 1, .col = 8 }, .head = .{ .row = 2, .col = 9 } };
    editor.buffer.modified = false;
    const before = editor.captureSnapshot();

    try editor.openAbove(2);

    const expected_lines = [_][]const u8{
        "Hello from Calliope!",
        "",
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

    try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);

    const transaction = &editor.history.undo_stack.items[0];
    try std.testing.expectEqualDeep(before, transaction.before);
    try std.testing.expectEqualDeep(editor.captureSnapshot(), transaction.after);
    try std.testing.expectEqual(@as(usize, 1), transaction.edit_records.items.len);

    const record = &transaction.edit_records.items[0];
    try std.testing.expectEqualDeep(Pos{ .row = 1 }, record.start);
    try std.testing.expectEqualDeep(Pos{ .row = 1 }, record.old_end);
    try std.testing.expectEqualDeep(Pos{ .row = 3 }, record.inserted_end);
}

test "openAbove preserves editor state at every allocation failure" {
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
        _ = try editor.buffer.insertText(.{}, "one\ntwo");
        const selection: Selection = .{
            .anchor = .{ .row = 1, .col = 1 },
            .head = .{ .row = 1, .col = 1 },
        };
        editor.sel = selection;
        editor.mode = .select;
        editor.goal_col = 1;
        editor.buffer.modified = false;

        failing_alloc_state.fail_index = failing_alloc_state.alloc_index + offset;

        if (editor.openAbove(2)) |_| {
            try std.testing.expectEqual(@as(usize, 4), editor.buffer.lineCount());
            try std.testing.expectEqualStrings("one", editor.buffer.line(0));
            try std.testing.expectEqualStrings("", editor.buffer.line(1));
            try std.testing.expectEqualStrings("", editor.buffer.line(2));
            try std.testing.expectEqualStrings("two", editor.buffer.line(3));
            try std.testing.expectEqualDeep(Pos{ .row = 1 }, editor.sel.anchor);
            try std.testing.expectEqualDeep(editor.sel.anchor, editor.sel.head);
            try std.testing.expectEqual(@as(usize, 0), editor.goal_col);
            try std.testing.expectEqual(Mode.insert, editor.mode);
            try std.testing.expect(editor.buffer.modified);
            try std.testing.expectEqual(@as(usize, 1), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
            break;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            try std.testing.expectEqual(@as(usize, 2), editor.buffer.lineCount());
            try std.testing.expectEqualStrings("one", editor.buffer.line(0));
            try std.testing.expectEqualStrings("two", editor.buffer.line(1));
            try std.testing.expectEqualDeep(selection, editor.sel);
            try std.testing.expectEqual(Mode.select, editor.mode);
            try std.testing.expectEqual(@as(usize, 1), editor.goal_col);
            try std.testing.expect(!editor.buffer.modified);
            try std.testing.expectEqual(@as(usize, 0), editor.history.undo_stack.items.len);
            try std.testing.expectEqual(@as(usize, 0), editor.history.redo_stack.items.len);
        }
    }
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

/// Delegate rendering to EditorView, which adjusts scroll offsets to keep the
/// cursor visible and draws the document, status, messages, and terminal cursor.
pub fn draw(self: *Editor, win: vaxis.Window) void {
    EditorView.draw(self, win);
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
