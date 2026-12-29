//! Structured concurrency bound to a `Context`.
//!
//! A `Scope` runs tasks on an `Io.Group` under a child cancellation token and
//! always joins them before `wait` or `deinit` returns, so resources borrowed by
//! the tasks may be freed afterwards. Cancellation of the scope or any ancestor
//! token, the context's deadline, or the first task failure interrupts the
//! remaining tasks through native `std.Io` cancellation: tasks blocked in I/O
//! receive `error.Canceled` instead of waiting for their next checkpoint.
//!
//! `init`, `wait` and `deinit` belong to the owning task. `spawn` may also be
//! called by the scope's own tasks; `cancel` may be called from anywhere.

const std = @import("std");
const Io = std.Io;
const Context = @import("Context.zig");
const CancellationToken = @import("CancellationToken.zig");

/// Tasks return `TaskError!void` (error.Canceled is always allowed). The first
/// task error cancels the scope, becomes its token's cause (visible to the
/// other tasks through `Context.cause`) and is what `wait` returns.
pub fn Scope(comptime TaskError: type) type {
    return struct {
        const Self = @This();

        /// The first task failure, or why the scope was interrupted.
        pub const WaitError = TaskError || Context.Error;
        /// `spawn` needs a unit of concurrency from the `Io` implementation.
        pub const SpawnError = Io.ConcurrentError;

        token: CancellationToken,
        group: Io.Group,
        ctx: Context,
        pending: std.atomic.Value(u32),
        outcome: std.atomic.Value(Outcome),
        /// Valid once `outcome` is `.failed` and the group has been joined.
        failure: TaskError,

        const Outcome = enum(u8) { running, failed, interrupted };

        /// `self` must not move until `deinit`.
        pub fn init(self: *Self, parent: Context) void {
            self.* = .{
                .token = undefined,
                .group = .init,
                .ctx = parent,
                .pending = .init(0),
                .outcome = .init(.running),
                .failure = undefined,
            };
            self.token.init(parent.io, parent.cancellation);
            self.ctx = parent.withCancellation(&self.token);
        }

        /// The context tasks should receive: the parent's, with the scope's token.
        pub fn context(self: *const Self) Context {
            return self.ctx;
        }

        /// Runs `function(args...)` concurrently. Requires an `Io` with
        /// concurrency; `error.ConcurrencyUnavailable` otherwise.
        pub fn spawn(self: *Self, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) SpawnError!void {
            const Args = @TypeOf(args);
            const Task = struct {
                fn run(scope: *Self, task_args: Args) Io.Cancelable!void {
                    defer scope.finishTask();
                    const result: (TaskError || Io.Cancelable)!void = @call(.auto, function, task_args);
                    result catch |err| {
                        if (err == error.Canceled) return error.Canceled;
                        // Comptime-known: with no task errors the cast is never analyzed.
                        if (TaskError == error{}) unreachable else scope.fail(@errorCast(err));
                    };
                }
            };
            _ = self.pending.fetchAdd(1, .monotonic);
            self.group.concurrent(self.ctx.io, Task.run, .{ self, args }) catch |err| {
                self.finishTask();
                return err;
            };
        }

        /// Requests cancellation of every task. Thread-safe and idempotent; the
        /// owner's `wait` performs the interruption and join.
        pub fn cancel(self: *Self) void {
            self.token.cancel(self.ctx.io);
        }

        /// Blocks until every task finished, interrupting them on cancellation,
        /// deadline or the first task failure. Returns that failure first, then
        /// the interruption reason.
        pub fn wait(self: *Self) WaitError!void {
            const io = self.ctx.io;
            const io_timeout = self.ctx.timeout();
            const interrupt: ?Context.Error = while (true) {
                // Load the futex word before inspecting state so completion,
                // cancellation or failure in between changes it and wakes us.
                const observed = self.token.state.load(.acquire);
                if (self.pending.load(.acquire) == 0) break null;
                self.token.check() catch |err| break err;
                if (self.ctx.deadline) |d| d.check(io) catch |err| break err;
                io.futexWaitTimeout(u32, &self.token.state.raw, observed, io_timeout) catch |err| break err;
            };
            if (interrupt) |reason| {
                _ = self.outcome.cmpxchgStrong(.running, .interrupted, .acq_rel, .monotonic);
                self.group.cancel(io);
                // The owner's own cancellation was consumed here; keep propagating it.
                if (reason == error.Canceled) return error.Canceled;
                if (self.outcome.load(.acquire) == .failed) return self.failure;
                return reason;
            }
            try self.group.await(io);
            if (self.outcome.load(.acquire) == .failed) return self.failure;
        }

        /// Cancels and joins any tasks still running, then unlinks the token.
        pub fn deinit(self: *Self) void {
            const io = self.ctx.io;
            _ = self.outcome.cmpxchgStrong(.running, .interrupted, .acq_rel, .monotonic);
            self.group.cancel(io);
            self.token.deinit(io);
            self.* = undefined;
        }

        fn fail(self: *Self, err: TaskError) void {
            if (self.outcome.cmpxchgStrong(.running, .failed, .acq_rel, .monotonic) != null) return;
            self.failure = err;
            self.token.cancelWithCause(self.ctx.io, err);
        }

        fn finishTask(self: *Self) void {
            if (self.pending.fetchSub(1, .acq_rel) == 1) self.token.wake(self.ctx.io);
        }
    };
}

const testing = std.testing;
const test_backends = @import("testing.zig");

const TestError = Context.Error || Io.ConcurrentError || error{Boom};

fn testContext() Context {
    return .{ .allocator = testing.allocator, .temp_allocator = testing.allocator, .io = testing.io };
}

fn increment(counter: *std.atomic.Value(u32)) void {
    _ = counter.fetchAdd(1, .monotonic);
}

fn failWith(err: TestError) TestError!void {
    return err;
}

/// Parks until native cancellation interrupts it, then records that it exited.
fn blockUntilInterrupted(ctx: Context, exited: *std.atomic.Value(u32)) Io.Cancelable!void {
    defer _ = exited.fetchAdd(1, .release);
    var never: Io.Event = .unset;
    try never.wait(ctx.io);
    unreachable;
}

/// Like `blockUntilInterrupted`, recording the context's cause on interruption.
fn recordCauseOnInterrupt(ctx: Context, cause: *?anyerror) Io.Cancelable!void {
    var never: Io.Event = .unset;
    never.wait(ctx.io) catch |err| {
        cause.* = ctx.cause();
        return err;
    };
    unreachable;
}

fn spinOnCheckpoint(ctx: Context) Context.Error!void {
    while (true) {
        try ctx.checkpoint();
        std.atomic.spinLoopHint();
    }
}

fn cancelScope(scope: *Scope(TestError)) void {
    scope.cancel();
}

fn cancelToken(token: *CancellationToken, io: Io) void {
    token.cancel(io);
}

test "wait joins all concurrent tasks" {
    var scope: Scope(error{}) = undefined;
    scope.init(testContext());
    defer scope.deinit();
    var counter: std.atomic.Value(u32) = .init(0);
    for (0..8) |_| try scope.spawn(increment, .{&counter});
    try scope.wait();
    try testing.expectEqual(@as(u32, 8), counter.load(.monotonic));
}

test "Scope(error{}) accepts tasks that can only be canceled" {
    var exited: std.atomic.Value(u32) = .init(0);
    {
        var scope: Scope(error{}) = undefined;
        scope.init(testContext());
        defer scope.deinit();
        try scope.spawn(blockUntilInterrupted, .{ scope.context(), &exited });
    }
    try testing.expectEqual(@as(u32, 1), exited.load(.acquire));
}

test "first task failure is returned and interrupts siblings blocked in I/O" {
    var scope: Scope(TestError) = undefined;
    scope.init(testContext());
    defer scope.deinit();
    var exited: std.atomic.Value(u32) = .init(0);
    try scope.spawn(blockUntilInterrupted, .{ scope.context(), &exited });
    try scope.spawn(blockUntilInterrupted, .{ scope.context(), &exited });
    try scope.spawn(failWith, .{error.Boom});
    try testing.expectError(error.Boom, scope.wait());
    try testing.expectEqual(@as(u32, 2), exited.load(.acquire));
}

test "siblings see the first task failure as the cancellation cause" {
    var scope: Scope(TestError) = undefined;
    scope.init(testContext());
    defer scope.deinit();
    var cause: ?anyerror = null;
    try scope.spawn(recordCauseOnInterrupt, .{ scope.context(), &cause });
    try scope.spawn(failWith, .{error.Boom});
    try testing.expectError(error.Boom, scope.wait());
    try testing.expectEqual(@as(?anyerror, error.Boom), cause);
}

test "deadline interrupts tasks blocked in I/O" {
    var clock: test_backends.VirtualClock = undefined;
    clock.init(testing.allocator, .{});
    defer clock.deinit();
    const base: Context = .{ .allocator = testing.allocator, .temp_allocator = testing.allocator, .io = clock.io() };
    for ([_]Io.Duration{ .zero, .fromMilliseconds(5) }) |budget| {
        const start = clock.instant();
        var scope: Scope(TestError) = undefined;
        scope.init(base.withTimeout(budget));
        defer scope.deinit();
        var exited: std.atomic.Value(u32) = .init(0);
        try scope.spawn(blockUntilInterrupted, .{ scope.context(), &exited });
        try testing.expectError(error.DeadlineExceeded, scope.wait());
        try testing.expectEqual(@as(u32, 1), exited.load(.acquire));
        // The owner slept exactly until the deadline, never past it.
        try testing.expectEqual(start.addDuration(budget), clock.instant());
    }
}

test "ancestor token canceled by another task interrupts the scope" {
    const io = testing.io;
    var root: CancellationToken = .{};
    var scope: Scope(TestError) = undefined;
    scope.init(testContext().withCancellation(&root));
    defer scope.deinit();
    var exited: std.atomic.Value(u32) = .init(0);
    try scope.spawn(blockUntilInterrupted, .{ scope.context(), &exited });

    var canceler = try io.concurrent(cancelToken, .{ &root, io });
    defer canceler.await(io);
    try testing.expectError(error.ContextCanceled, scope.wait());
    try testing.expectEqual(@as(u32, 1), exited.load(.acquire));
    try testing.expect(!root.isDescendantOf(&scope.token));
}

test "cancel races with tasks spinning on checkpoint" {
    var scope: Scope(TestError) = undefined;
    scope.init(testContext());
    defer scope.deinit();
    for (0..4) |_| try scope.spawn(spinOnCheckpoint, .{scope.context()});
    try scope.spawn(cancelScope, .{&scope});
    try testing.expectError(error.ContextCanceled, scope.wait());
}

test "deinit without wait cancels and joins before returning" {
    var exited: std.atomic.Value(u32) = .init(0);
    {
        var scope: Scope(TestError) = undefined;
        scope.init(testContext());
        defer scope.deinit();
        try scope.spawn(blockUntilInterrupted, .{ scope.context(), &exited });
        try scope.spawn(blockUntilInterrupted, .{ scope.context(), &exited });
    }
    try testing.expectEqual(@as(u32, 2), exited.load(.acquire));
}

fn innerFails(ctx: Context, exited: *std.atomic.Value(u32)) TestError!void {
    var inner: Scope(TestError) = undefined;
    inner.init(ctx);
    defer inner.deinit();
    try inner.spawn(blockUntilInterrupted, .{ inner.context(), exited });
    try inner.spawn(failWith, .{error.Boom});
    return inner.wait();
}

fn innerBlocks(ctx: Context, exited: *std.atomic.Value(u32)) TestError!void {
    var inner: Scope(TestError) = undefined;
    inner.init(ctx);
    defer inner.deinit();
    try inner.spawn(blockUntilInterrupted, .{ inner.context(), exited });
    return inner.wait();
}

test "nested scopes: failures propagate outward" {
    var outer: Scope(TestError) = undefined;
    outer.init(testContext());
    defer outer.deinit();
    var exited: std.atomic.Value(u32) = .init(0);
    try outer.spawn(blockUntilInterrupted, .{ outer.context(), &exited });
    try outer.spawn(innerFails, .{ outer.context(), &exited });
    try testing.expectError(error.Boom, outer.wait());
    try testing.expectEqual(@as(u32, 2), exited.load(.acquire));
}

test "nested scopes: cancellation propagates inward" {
    var outer: Scope(TestError) = undefined;
    outer.init(testContext());
    defer outer.deinit();
    var exited: std.atomic.Value(u32) = .init(0);
    try outer.spawn(innerBlocks, .{ outer.context(), &exited });
    try outer.spawn(innerBlocks, .{ outer.context(), &exited });
    try outer.spawn(cancelScope, .{&outer});
    try testing.expectError(error.ContextCanceled, outer.wait());
    try testing.expectEqual(@as(u32, 2), exited.load(.acquire));
}
