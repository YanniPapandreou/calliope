//! Terminal rendering for the editor: text, selection highlights, line numbers,
//! status/messages, and cursor placement. Drawing adjusts the editor's scroll
//! offsets to keep the cursor visible; document and selection state are read-only.
//! Text rendering currently treats each byte as one cell and displays non-ASCII
//! bytes as question marks.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const std = @import("std");
const vaxis = @import("vaxis");
const Editor = @import("Editor.zig");
const Pos = @import("Pos.zig");

/// Reverse-video style used to highlight selected text.
const selection_style: vaxis.Style = .{ .reverse = true };

/// Render the visible buffer, cursor, status bar, and message or command line.
pub fn draw(editor: *Editor, win: vaxis.Window) void {
    win.clear();
    if (win.height < 3 or win.width < 8) return;

    const text_height: usize = win.height - 2;

    // Gutter: line numbers, right aligned, plus one space of padding.
    const digits = numDigits(editor.buffer.fileLineCount());
    const gutter: usize = digits + 2;
    const text_width: usize = win.width - gutter;

    scrollToCursor(editor, text_width, text_height);

    var screen_row: usize = 0;
    while (screen_row < text_height) : (screen_row += 1) {
        const row = editor.top + screen_row;
        if (row >= editor.buffer.lineCount()) break;
        drawLine(editor, win, row, @intCast(screen_row), gutter, digits);
    }

    drawStatusLine(editor, win);
    drawMessageLine(editor, win);

    // Place the terminal cursor on the selection head.
    if (editor.mode == .command or editor.mode == .command_extend) {
        win.showCursor(@intCast(@min(editor.cmd.items.len + 1, win.width - 1)), win.height - 1);
        win.setCursorShape(.beam);
    } else {
        const head = editor.sel.head;
        if (head.row >= editor.top and head.row - editor.top < text_height and head.col >= editor.left) {
            const cx = gutter + head.col - editor.left;
            if (cx < win.width) {
                win.showCursor(@intCast(cx), @intCast(head.row - editor.top));
            }
        }
        win.setCursorShape(if (editor.mode == .insert) .beam else .block);
    }
}

/// Adjust both scroll offsets to keep the cursor within the text viewport.
fn scrollToCursor(editor: *Editor, text_width: usize, text_height: usize) void {
    const head = editor.sel.head;
    if (head.row < editor.top) editor.top = head.row;
    if (head.row >= editor.top + text_height) editor.top = head.row - text_height + 1;
    if (head.col < editor.left) editor.left = head.col;
    if (head.col >= editor.left + text_width) editor.left = head.col - text_width + 1;
}

/// Render a buffer row with its gutter and visible selection highlight.
fn drawLine(editor: *const Editor, win: vaxis.Window, row: usize, y: u16, gutter: usize, digits: usize) void {
    // Line number.
    var num_buf: [32]u8 = undefined;
    const ghost = row >= editor.buffer.fileLineCount();
    const num = if (ghost) "~" else std.fmt.bufPrint(&num_buf, "{d}", .{row + 1}) catch unreachable;
    const num_style: vaxis.Style = if (!ghost and row == editor.sel.head.row)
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
    const l = editor.buffer.line(row);
    const show_sel = !Pos.eql(editor.sel.anchor, editor.sel.head);
    var col = editor.left;
    x = gutter;
    while (col <= l.len and x < win.width) : ({
        col += 1;
        x += 1;
    }) {
        const selected = show_sel and editor.sel.contains(.{ .row = row, .col = col });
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
fn drawStatusLine(editor: *const Editor, win: vaxis.Window) void {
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
        editor.mode.label(),
        editor.buffer.path orelse "[scratch]",
        if (editor.buffer.modified) " [+]" else "",
    }) catch return;
    writeText(win, 0, y, left_text, bar_style);

    var rbuf: [64]u8 = undefined;
    const right_text = std.fmt.bufPrint(&rbuf, "{d}:{d} ", .{
        editor.sel.head.row + 1,
        editor.sel.head.col + 1,
    }) catch return;
    if (right_text.len < win.width) {
        writeText(win, @intCast(win.width - right_text.len), y, right_text, bar_style);
    }
}

/// Render the command prompt or current status message on the bottom row.
fn drawMessageLine(editor: *const Editor, win: vaxis.Window) void {
    const y: u16 = win.height - 1;
    if (editor.mode == .command or editor.mode == .command_extend) {
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, ":{s}", .{editor.cmd.items}) catch return;
        writeText(win, 0, y, text, .{});
    } else {
        writeText(win, 0, y, editor.status.items, .{});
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
