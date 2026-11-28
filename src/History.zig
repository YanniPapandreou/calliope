//! History: owned undo and redo transaction stacks for the editor.
//! This module manages transaction lifetime only; recording and replay remain Editor
//! policy.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const std = @import("std");
const Transaction = @import("Transaction.zig");

const History = @This();

undo_stack: std.ArrayList(Transaction) = .empty,
redo_stack: std.ArrayList(Transaction) = .empty,

fn clearStack(stack: *std.ArrayList(Transaction), alloc: std.mem.Allocator) void {
    for (stack.items) |*transaction| transaction.deinit(alloc);
    stack.clearRetainingCapacity();
}

/// Free every transaction while retaining stack capacity for reuse.
pub fn clear(self: *History, alloc: std.mem.Allocator) void {
    clearStack(&self.undo_stack, alloc);
    clearStack(&self.redo_stack, alloc);
}

/// Free all transactions and both stack allocations.
pub fn deinit(self: *History, alloc: std.mem.Allocator) void {
    self.clear(alloc);
    self.undo_stack.deinit(alloc);
    self.redo_stack.deinit(alloc);
    self.* = undefined;
}

fn initTestTransaction(alloc: std.mem.Allocator) !Transaction {
    var transaction: Transaction = .{
        .before = .{
            .sel = .{},
            .goal_col = 0,
            .mode = .normal,
        },
        .after = .{
            .sel = .{},
            .goal_col = 0,
            .mode = .normal,
        },
    };
    errdefer transaction.deinit(alloc);

    // Gives the transaction an allocation that History must eventually free.
    try transaction.edit_records.ensureTotalCapacity(alloc, 1);
    return transaction;
}

test "History.deinit releases transactions from both stacks" {
    const alloc = std.testing.allocator;
    var history: History = .{};
    errdefer history.deinit(alloc);

    try history.undo_stack.ensureTotalCapacity(alloc, 1);
    try history.redo_stack.ensureTotalCapacity(alloc, 1);
    history.undo_stack.appendAssumeCapacity(try initTestTransaction(alloc));
    history.redo_stack.appendAssumeCapacity(try initTestTransaction(alloc));

    history.deinit(alloc);
}

test "History.clear releases transactions and leaves stacks reusable" {
    const alloc = std.testing.allocator;
    var history: History = .{};
    defer history.deinit(alloc);

    try history.undo_stack.ensureTotalCapacity(alloc, 1);
    try history.redo_stack.ensureTotalCapacity(alloc, 1);
    history.undo_stack.appendAssumeCapacity(try initTestTransaction(alloc));
    history.redo_stack.appendAssumeCapacity(try initTestTransaction(alloc));

    history.clear(alloc);
    try std.testing.expectEqual(@as(usize, 0), history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), history.redo_stack.items.len);

    // Reuse capacity after clear without another outer-list allocation.
    history.undo_stack.appendAssumeCapacity(try initTestTransaction(alloc));
    try std.testing.expectEqual(@as(usize, 1), history.undo_stack.items.len);
}
