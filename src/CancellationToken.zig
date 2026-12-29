//! Cooperative, thread-safe cancellation signal forming a parent/child tree.
//!
//! Cancelling a token cancels all of its descendants and never affects its
//! ancestors. A child links itself into its parent in place (no allocation), so
//! a linked token must not move, and children must be deinitialized before
//! their parent. A root token needs no `init`: `var root: CancellationToken = .{};`.
//!
//! The holder of a `*CancellationToken` may cancel it. Code that only received a
//! `Context` should derive its own child token instead of cancelling the
//! context's token.

const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const Deadline = @import("Deadline.zig");

const CancellationToken = @This();

/// The token or an ancestor was canceled. Distinct from `error.Canceled`,
/// which reports native `std.Io` task cancellation.
pub const Error = error{ContextCanceled};
/// Errors of `wait`.
pub const WaitError = Error || Io.Timeout.Error || Io.Cancelable;

/// Futex word. Bit 0: canceled. Bits 1..31: wake epoch bumped by `wake`.
state: std.atomic.Value(u32) = .init(0),
/// Immutable after `init`.
parent: ?*CancellationToken = null,
/// Implementation detail: child registry used to wake descendants' waiters.
tree: Tree = .{},

/// Like Go's `cancelCtx`, children are registered under the parent's mutex.
/// The lock is taken only by `init`, `deinit` and `cancel`; `isCanceled`,
/// `check` and `Context.checkpoint` are lock-free.
const Tree = struct {
    /// Guards `first_child` and the children's sibling links.
    mutex: Io.Mutex = .init,
    first_child: ?*CancellationToken = null,
    prev_sibling: ?*CancellationToken = null,
    next_sibling: ?*CancellationToken = null,
};

const canceled_bit: u32 = 1;
const epoch_step: u32 = 2;

/// Initializes `self` in place as a child of `parent` (or as a root when null).
pub fn init(self: *CancellationToken, io: Io, parent: ?*CancellationToken) void {
    self.* = .{ .parent = parent };
    const p = parent orelse return;
    p.tree.mutex.lockUncancelable(io);
    defer p.tree.mutex.unlock(io);
    self.tree.next_sibling = p.tree.first_child;
    if (p.tree.first_child) |first| first.tree.prev_sibling = self;
    p.tree.first_child = self;
    // Under the parent's lock: either the parent's `cancel` already set its bit
    // (seen here) or it will propagate to `self` once it takes the lock.
    if (p.isCanceled()) self.state.raw = canceled_bit;
}

/// Unlinks `self` from its parent. All children must already be deinitialized.
pub fn deinit(self: *CancellationToken, io: Io) void {
    self.tree.mutex.lockUncancelable(io);
    assert(self.tree.first_child == null);
    self.tree.mutex.unlock(io);
    if (self.parent) |p| {
        p.tree.mutex.lockUncancelable(io);
        defer p.tree.mutex.unlock(io);
        const links = &self.tree;
        if (links.prev_sibling) |prev| prev.tree.next_sibling = links.next_sibling else p.tree.first_child = links.next_sibling;
        if (links.next_sibling) |next| next.tree.prev_sibling = links.prev_sibling;
    }
    self.* = undefined;
}

/// Cancels `self` and all descendants, waking their waiters. Idempotent.
pub fn cancel(self: *CancellationToken, io: Io) void {
    if (self.state.fetchOr(canceled_bit, .acq_rel) & canceled_bit != 0) return;
    io.futexWake(u32, &self.state.raw, std.math.maxInt(u32));
    self.tree.mutex.lockUncancelable(io);
    defer self.tree.mutex.unlock(io);
    var it = self.tree.first_child;
    while (it) |child| : (it = child.tree.next_sibling) child.cancel(io);
}

/// True once `self` or any ancestor has been canceled. Checks the whole chain so
/// the answer never lags behind an ancestor's `cancel` that is still propagating.
pub fn isCanceled(self: *const CancellationToken) bool {
    var it: ?*const CancellationToken = self;
    while (it) |token| : (it = token.parent) {
        if (token.state.load(.acquire) & canceled_bit != 0) return true;
    }
    return false;
}

/// Returns `error.ContextCanceled` once `isCanceled` is true.
pub fn check(self: *const CancellationToken) Error!void {
    if (self.isCanceled()) return error.ContextCanceled;
}

/// Blocks until `self` is canceled (`error.ContextCanceled`), `deadline` passes
/// (`error.Timeout`), or the calling task is canceled (`error.Canceled`).
pub fn wait(self: *const CancellationToken, io: Io, deadline: ?Deadline) WaitError!void {
    const io_timeout: Io.Timeout = if (deadline) |d| d.timeout() else .none;
    while (true) {
        // Load before checking so a concurrent cancel or wake changes the word
        // and the futex wait returns instead of missing the wakeup.
        const observed = self.state.load(.acquire);
        try self.check();
        if (deadline) |d| if (d.expired(io)) return error.Timeout;
        try io.futexWaitTimeout(u32, &self.state.raw, observed, io_timeout);
    }
}

/// Wakes current waiters on `self` without canceling, so they re-check
/// conditions they own (used by `Scope` to report task completion).
pub fn wake(self: *CancellationToken, io: Io) void {
    _ = self.state.fetchAdd(epoch_step, .release);
    io.futexWake(u32, &self.state.raw, std.math.maxInt(u32));
}

/// True when `ancestor` is null, `self`, or an ancestor of `self`.
pub fn isDescendantOf(self: *const CancellationToken, ancestor: ?*const CancellationToken) bool {
    const target = ancestor orelse return true;
    var it: ?*const CancellationToken = self;
    while (it) |token| : (it = token.parent) {
        if (token == target) return true;
    }
    return false;
}

const testing = std.testing;

test "cancel is idempotent and observed by check" {
    const io = testing.io;
    var token: CancellationToken = .{};
    try token.check();
    token.cancel(io);
    token.cancel(io);
    try testing.expectError(error.ContextCanceled, token.check());
}

test "children inherit cancellation; cancelling a child leaves the parent alone" {
    const io = testing.io;
    var parent: CancellationToken = .{};
    var child: CancellationToken = undefined;
    child.init(io, &parent);
    defer child.deinit(io);
    var grandchild: CancellationToken = undefined;
    grandchild.init(io, &child);
    defer grandchild.deinit(io);

    var sibling: CancellationToken = undefined;
    sibling.init(io, &parent);
    sibling.cancel(io);
    try testing.expect(!parent.isCanceled());
    try testing.expect(!child.isCanceled());
    sibling.deinit(io);

    parent.cancel(io);
    try testing.expect(child.isCanceled());
    try testing.expect(grandchild.isCanceled());
    // Propagated into the child's own word too, so its futex waiters wake.
    try testing.expect(grandchild.state.load(.acquire) & canceled_bit != 0);
}

test "child created under a canceled parent starts canceled" {
    const io = testing.io;
    var parent: CancellationToken = .{};
    parent.cancel(io);
    var child: CancellationToken = undefined;
    child.init(io, &parent);
    defer child.deinit(io);
    try testing.expect(child.state.load(.acquire) & canceled_bit != 0);
}

test "deinit unlinks from any sibling position" {
    const io = testing.io;
    var parent: CancellationToken = .{};
    var children: [3]CancellationToken = undefined;
    for (&children) |*c| c.init(io, &parent);
    children[1].deinit(io);
    parent.cancel(io);
    try testing.expect(children[0].state.load(.acquire) & canceled_bit != 0);
    try testing.expect(children[2].state.load(.acquire) & canceled_bit != 0);
    children[0].deinit(io);
    children[2].deinit(io);
    try testing.expectEqual(null, parent.tree.first_child);
}

test "wait returns Timeout once the deadline passes" {
    const io = testing.io;
    var token: CancellationToken = .{};
    try testing.expectError(error.Timeout, token.wait(io, .fromNow(io, .zero)));
}

fn cancelFrom(token: *CancellationToken, io: Io) void {
    token.cancel(io);
}

test "wait wakes when an ancestor is canceled by another task" {
    const io = testing.io;
    var root: CancellationToken = .{};
    var child: CancellationToken = undefined;
    child.init(io, &root);
    defer child.deinit(io);

    var canceler = try io.concurrent(cancelFrom, .{ &root, io });
    defer canceler.await(io);
    try testing.expectError(error.ContextCanceled, child.wait(io, null));
}

fn churnChildren(parent: *CancellationToken, io: Io) Io.Cancelable!void {
    for (0..2_000) |_| {
        var child: CancellationToken = undefined;
        child.init(io, parent);
        child.deinit(io);
    }
    // Linked before or after the parent's cancel: either way the wait must end.
    var last: CancellationToken = undefined;
    last.init(io, parent);
    defer last.deinit(io);
    last.wait(io, null) catch |err| switch (err) {
        error.ContextCanceled => {},
        error.Timeout => unreachable, // no deadline
        error.Canceled => |e| return e,
    };
}

test "concurrent child link/unlink races with parent cancel without lost wakeups" {
    const io = testing.io;
    var parent: CancellationToken = .{};
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..4) |_| try group.concurrent(io, churnChildren, .{ &parent, io });
    parent.cancel(io);
    try group.await(io);
    try testing.expectEqual(null, parent.tree.first_child);
}
