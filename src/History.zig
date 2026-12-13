//! History: owned undo and redo transaction stacks for the editor.
//! A transaction becomes History-owned only after a successful commit. This module
//! currently manages lifetime and new-edit branching; recording and replay remain
//! Editor policy.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const std = @import("std");
const Transaction = @import("Transaction.zig");

const History = @This();

/// Committed transactions eligible for undo, ordered from oldest to newest.
/// The newest transaction is at the end of the list.
undo_stack: std.ArrayList(Transaction) = .empty,
/// Undone transactions eligible for redo, ordered from oldest to newest.
/// The newest transaction is at the end of the list.
redo_stack: std.ArrayList(Transaction) = .empty,

/// Deinitialize every owned transaction while retaining outer-list capacity.
fn clearStack(stack: *std.ArrayList(Transaction), alloc: std.mem.Allocator) void {
    for (stack.items) |*transaction| transaction.deinit(alloc);
    stack.clearRetainingCapacity();
}

/// Discard all undo and redo history while retaining stack capacity for reuse.
pub fn clear(self: *History, alloc: std.mem.Allocator) void {
    clearStack(&self.undo_stack, alloc);
    clearStack(&self.redo_stack, alloc);
}

/// Discard all transactions and free both outer-list allocations.
/// The History value is invalid afterward.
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

/// Reserve one unused undo-stack slot before a transaction-producing mutation.
///
/// This changes capacity only: it does not take ownership, clear redo history, or
/// otherwise change stack contents. On error, the caller still owns its future
/// transaction and both stacks remain unchanged.
pub fn prepareCommit(self: *History, alloc: std.mem.Allocator) !void {
    try self.undo_stack.ensureUnusedCapacity(alloc, 1);
}

/// Commit a transaction after prepareCommit has reserved its undo-stack slot.
///
/// This is infallible and performs no allocations. It discards redo history, then
/// takes ownership of transaction by appending it as the newest undo step. The
/// caller must not deinitialize or otherwise use transaction afterward.
pub fn commitPrepared(self: *History, alloc: std.mem.Allocator, transaction: Transaction) void {
    clearStack(&self.redo_stack, alloc);
    self.undo_stack.appendAssumeCapacity(transaction);
}

/// Add a completed transaction as the newest undo step and discard redo history.
///
/// On success, History takes ownership of transaction and the caller must not
/// deinitialize or otherwise use that value. On error, neither stack changes and
/// the caller retains ownership. Capacity is reserved before redo is discarded so
/// allocation failure cannot lose redo history.
pub fn commit(self: *History, alloc: std.mem.Allocator, transaction: Transaction) !void {
    try self.prepareCommit(alloc);
    self.commitPrepared(alloc, transaction);
}

test "History.commitPrepared clears redo without allocating" {
    var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing_alloc_state.allocator();
    var history: History = .{};
    defer history.deinit(alloc);

    try history.redo_stack.ensureTotalCapacity(alloc, 1);
    history.redo_stack.appendAssumeCapacity(try initTestTransaction(alloc));
    const transaction = try initTestTransaction(alloc);
    try history.prepareCommit(alloc);

    const alloc_index = failing_alloc_state.alloc_index;
    failing_alloc_state.fail_index = alloc_index;
    history.commitPrepared(alloc, transaction);

    try std.testing.expectEqual(alloc_index, failing_alloc_state.alloc_index);
    try std.testing.expectEqual(@as(usize, 1), history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), history.redo_stack.items.len);
}

test "History.commit appends an undo transaction and clears redo" {
    const alloc = std.testing.allocator;
    var history: History = .{};
    defer history.deinit(alloc);

    try history.undo_stack.ensureTotalCapacity(alloc, 1);
    try history.redo_stack.ensureTotalCapacity(alloc, 1);
    history.undo_stack.appendAssumeCapacity(try initTestTransaction(alloc));
    history.redo_stack.appendAssumeCapacity(try initTestTransaction(alloc));

    var transaction = try initTestTransaction(alloc);
    var committed = false;
    errdefer if (!committed) transaction.deinit(alloc);

    try history.commit(alloc, transaction);
    committed = true;

    try std.testing.expectEqual(@as(usize, 2), history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), history.redo_stack.items.len);
}

test "History.commit preserves stacks and caller ownership when reserving undo capacity fails" {
    var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing_alloc_state.allocator();
    var history: History = .{};
    defer history.deinit(alloc);

    // Give redo something owned, so the test can prove commit did not clear it.
    try history.redo_stack.ensureTotalCapacity(alloc, 1);
    history.redo_stack.appendAssumeCapacity(try initTestTransaction(alloc));

    // The candidate remains caller-owned unless commit succeeds.
    var transaction = try initTestTransaction(alloc);
    var committed = false;
    defer if (!committed) transaction.deinit(alloc);

    // Fail commit's very next allocation: undo-stack capacity reservation.
    failing_alloc_state.fail_index = failing_alloc_state.alloc_index;

    const result = history.commit(alloc, transaction);
    if (result) |_| {
        // Avoid double-free if the unexpected success transferred ownership.
        committed = true;
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
    }

    try std.testing.expectEqual(@as(usize, 0), history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), history.redo_stack.items.len);
}

pub fn prepareUndo(self: *History, alloc: std.mem.Allocator) !void {
    if (self.undo_stack.items.len == 0) return;
    try self.redo_stack.ensureUnusedCapacity(alloc, 1);
}

pub fn prepareRedo(self: *History, alloc: std.mem.Allocator) !void {
    if (self.redo_stack.items.len == 0) return;
    try self.undo_stack.ensureUnusedCapacity(alloc, 1);
}

pub fn newestUndo(self: *const History) ?*const Transaction {
    if (self.undo_stack.items.len == 0) {
        return null;
    }
    return &self.undo_stack.items[self.undo_stack.items.len - 1];
}

pub fn newestRedo(self: *const History) ?*const Transaction {
    if (self.redo_stack.items.len == 0) {
        return null;
    }
    return &self.redo_stack.items[self.redo_stack.items.len - 1];
}

pub fn moveUndoToRedoPrepared(self: *History) void {
    std.debug.assert(self.undo_stack.items.len > 0);
    const transaction = self.undo_stack.pop().?;
    self.redo_stack.appendAssumeCapacity(transaction);
}

pub fn moveRedoToUndoPrepared(self: *History) void {
    std.debug.assert(self.redo_stack.items.len > 0);
    const transaction = self.redo_stack.pop().?;
    self.undo_stack.appendAssumeCapacity(transaction);
}

test "History moves newest undo transaction to redo after preparation" {
    const alloc = std.testing.allocator;
    var history: History = .{};
    defer history.deinit(alloc);

    try history.undo_stack.ensureTotalCapacity(alloc, 2);
    const transaction1 = try initTestTransaction(alloc);
    var transaction2 = try initTestTransaction(alloc);
    transaction2.after.mode = .insert;
    history.undo_stack.appendAssumeCapacity(transaction1);
    history.undo_stack.appendAssumeCapacity(transaction2);

    try history.prepareUndo(alloc);
    history.moveUndoToRedoPrepared();

    try std.testing.expectEqual(@as(usize, 1), history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), history.redo_stack.items.len);

    try std.testing.expectEqualDeep(transaction1, history.undo_stack.items[0]);
    try std.testing.expectEqualDeep(transaction2, history.redo_stack.items[0]);
}

test "History moves newest redo transaction to undo after preparation" {
    const alloc = std.testing.allocator;
    var history: History = .{};
    defer history.deinit(alloc);

    try history.redo_stack.ensureTotalCapacity(alloc, 2);
    const transaction1 = try initTestTransaction(alloc);
    var transaction2 = try initTestTransaction(alloc);
    transaction2.after.mode = .insert;
    history.redo_stack.appendAssumeCapacity(transaction1);
    history.redo_stack.appendAssumeCapacity(transaction2);

    try history.prepareRedo(alloc);
    history.moveRedoToUndoPrepared();

    try std.testing.expectEqual(@as(usize, 1), history.redo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), history.undo_stack.items.len);

    try std.testing.expectEqualDeep(transaction1, history.redo_stack.items[0]);
    try std.testing.expectEqualDeep(transaction2, history.undo_stack.items[0]);
}

test "History.prepareUndo preserves stacks when reserving redo capacity fails" {
    var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing_alloc_state.allocator();
    var history: History = .{};
    defer history.deinit(alloc);

    try history.undo_stack.ensureTotalCapacity(alloc, 2);
    const transaction1 = try initTestTransaction(alloc);
    var transaction2 = try initTestTransaction(alloc);
    transaction2.after.mode = .insert;
    history.undo_stack.appendAssumeCapacity(transaction1);
    history.undo_stack.appendAssumeCapacity(transaction2);

    const alloc_index = failing_alloc_state.alloc_index;
    failing_alloc_state.fail_index = alloc_index;

    const result = history.prepareUndo(alloc);
    if (result) |_| {
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
    }

    try std.testing.expectEqual(@as(usize, 2), history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), history.redo_stack.items.len);
    try std.testing.expectEqualDeep(transaction1, history.undo_stack.items[0]);
    try std.testing.expectEqualDeep(transaction2, history.undo_stack.items[1]);
}

test "History.prepareRedo preserves stacks when reserving undo capacity fails" {
    var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing_alloc_state.allocator();
    var history: History = .{};
    defer history.deinit(alloc);

    try history.redo_stack.ensureTotalCapacity(alloc, 2);
    const transaction1 = try initTestTransaction(alloc);
    var transaction2 = try initTestTransaction(alloc);
    transaction2.after.mode = .insert;
    history.redo_stack.appendAssumeCapacity(transaction1);
    history.redo_stack.appendAssumeCapacity(transaction2);

    const alloc_index = failing_alloc_state.alloc_index;
    failing_alloc_state.fail_index = alloc_index;

    const result = history.prepareRedo(alloc);
    if (result) |_| {
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
    }

    try std.testing.expectEqual(@as(usize, 2), history.redo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), history.undo_stack.items.len);
    try std.testing.expectEqualDeep(transaction1, history.redo_stack.items[0]);
    try std.testing.expectEqualDeep(transaction2, history.redo_stack.items[1]);
}

test "History prepared undo-to-redo transfers do not allocate" {
    var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing_alloc_state.allocator();
    var history: History = .{};
    defer history.deinit(alloc);

    try history.undo_stack.ensureTotalCapacity(alloc, 2);
    const transaction1 = try initTestTransaction(alloc);
    var transaction2 = try initTestTransaction(alloc);
    transaction2.after.mode = .insert;
    history.undo_stack.appendAssumeCapacity(transaction1);
    history.undo_stack.appendAssumeCapacity(transaction2);

    try history.prepareUndo(alloc);

    const alloc_index = failing_alloc_state.alloc_index;
    failing_alloc_state.fail_index = alloc_index;

    history.moveUndoToRedoPrepared();

    try std.testing.expectEqual(alloc_index, failing_alloc_state.alloc_index);

    try std.testing.expectEqual(@as(usize, 1), history.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), history.redo_stack.items.len);

    try std.testing.expectEqualDeep(transaction1, history.undo_stack.items[0]);
    try std.testing.expectEqualDeep(transaction2, history.redo_stack.items[0]);
}

test "History prepared redo-to-undo transfers do not allocate" {
    var failing_alloc_state = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing_alloc_state.allocator();
    var history: History = .{};
    defer history.deinit(alloc);

    try history.redo_stack.ensureTotalCapacity(alloc, 2);
    const transaction1 = try initTestTransaction(alloc);
    var transaction2 = try initTestTransaction(alloc);
    transaction2.after.mode = .insert;
    history.redo_stack.appendAssumeCapacity(transaction1);
    history.redo_stack.appendAssumeCapacity(transaction2);

    try history.prepareRedo(alloc);

    const alloc_index = failing_alloc_state.alloc_index;
    failing_alloc_state.fail_index = alloc_index;

    history.moveRedoToUndoPrepared();

    try std.testing.expectEqual(alloc_index, failing_alloc_state.alloc_index);

    try std.testing.expectEqual(@as(usize, 1), history.redo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), history.undo_stack.items.len);

    try std.testing.expectEqualDeep(transaction1, history.redo_stack.items[0]);
    try std.testing.expectEqualDeep(transaction2, history.undo_stack.items[0]);
}
