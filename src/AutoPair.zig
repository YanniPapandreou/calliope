//! Read-only rules for inserting matching ASCII pairs and deleting empty pairs.
//! Decisions inspect the original buffer and explicit byte positions, without
//! allocating, editing text, or changing editor state. Commands perform the edits
//! and choose cursor/selection behavior separately.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const std = @import("std");
const Buffer = @import("Buffer.zig");
const Pos = @import("Pos.zig");

/// Supported bracket and symmetric quote pairs, shared by insertion and backspace.
const auto_pairs = [_]struct { open: u8, close: u8 }{
    .{ .open = '(', .close = ')' },
    .{ .open = '{', .close = '}' },
    .{ .open = '[', .close = ']' },
    .{ .open = '\'', .close = '\'' },
    .{ .open = '"', .close = '"' },
    .{ .open = '`', .close = '`' },
};

/// Return the matching closer for a supported single-byte opener at insert_at.
/// An ASCII alphanumeric byte after the insertion point suppresses all pairing;
/// for symmetric quotes, an alphanumeric byte immediately before it does too.
/// Other input, including multi-byte text, returns null. The caller supplies a
/// valid insertion boundary in the original, unmodified buffer, including EOF.
pub fn autoPairClosing(buffer: *const Buffer, insert_at: Pos, text: []const u8) ?u8 {
    if (text.len != 1) return null;
    for (auto_pairs) |pair| {
        if (text[0] != pair.open) continue;
        if (buffer.byteAt(insert_at)) |next| {
            if (std.ascii.isAlphanumeric(next)) return null;
        }
        // Symmetric pairs (quotes) should not add a closer after a word.
        if (pair.open == pair.close) {
            if (buffer.posBackward(insert_at)) |prev_pos| {
                if (buffer.byteAt(prev_pos)) |prev| {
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
/// The caller supplies a valid head and its immediate predecessor prev. Matching
/// examines existing bytes, regardless of whether auto-pair insertion created them.
/// Convert the result to an exclusive endpoint before using a half-open edit API.
pub fn backspaceEnd(buffer: *const Buffer, prev: Pos, head: Pos) Pos {
    const previous_byte = buffer.byteAt(prev) orelse return prev;
    const current_byte = buffer.byteAt(head) orelse return prev;

    for (auto_pairs) |pair| {
        if (pair.open == previous_byte and pair.close == current_byte) {
            return head;
        }
    }
    return prev;
}
