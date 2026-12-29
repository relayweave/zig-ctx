//! Explicit execution context: a small, copyable, non-owning bundle of the
//! allocators, `std.Io`, cancellation, deadline, logger, tracer, request
//! identity and propagated trace metadata that a unit of work needs.
//!
//! A `Context` borrows everything it refers to. Derivation (`with*`) returns a
//! modified copy and never allocates; a derived context must not outlive the
//! resources it borrows, and must not free memory owned by its parent's
//! allocators. Temporary memory belongs to the scope that created the
//! temporary allocator (typically an arena), which frees it when the scope ends.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const CancellationToken = @import("CancellationToken.zig");
const Deadline = @import("Deadline.zig");
const Logger = @import("Logger.zig");
const trace = @import("trace.zig");
const Baggage = @import("Baggage.zig");

const Context = @This();

/// `error.Canceled`: the current `std.Io` task was canceled (Future/Group cancel).
/// `error.ContextCanceled`: the context's `CancellationToken` was canceled.
/// `error.DeadlineExceeded`: the context's deadline has passed.
pub const Error = Io.Cancelable || CancellationToken.Error || Deadline.Error;

/// For allocations that outlive the current call; the caller owns the result.
allocator: Allocator,
/// For temporary allocations; freed in bulk by the scope that owns it.
temp_allocator: Allocator,
io: Io,
cancellation: ?*CancellationToken = null,
deadline: ?Deadline = null,
logger: Logger = .noop,
/// Fields attached to every record logged through this context.
log_fields: ?*const Logger.FieldList = null,
tracer: trace.Tracer = .noop,
request_id: ?u128 = null,
trace_context: ?trace.TraceContext = null,
/// W3C `tracestate`, propagated unchanged alongside `trace_context`.
trace_state: ?trace.TraceState = null,
/// W3C baggage, propagated unchanged.
baggage: ?Baggage = null,

/// One cooperative check of native task cancellation, the cancellation token and
/// the deadline. Blocking operations should additionally pass `timeout()` and
/// run inside a `Scope` so they are interrupted rather than polled.
pub fn checkpoint(ctx: Context) Error!void {
    try ctx.io.checkCancel();
    if (ctx.cancellation) |token| try token.check();
    if (ctx.deadline) |d| try d.check(ctx.io);
}

/// Replaces the allocator used for results that outlive the call.
pub fn withAllocator(ctx: Context, allocator: Allocator) Context {
    var c = ctx;
    c.allocator = allocator;
    return c;
}

/// Replaces the temporary allocator. Its owner frees the temporary memory when
/// the derived context's scope ends.
pub fn withTempAllocator(ctx: Context, temp_allocator: Allocator) Context {
    var c = ctx;
    c.temp_allocator = temp_allocator;
    return c;
}

/// `token` must be the current token or one of its descendants, so cancelling
/// the parent still reaches the derived context.
pub fn withCancellation(ctx: Context, token: *CancellationToken) Context {
    if (builtin.optimize.runtimeSafety()) assert(token.isDescendantOf(ctx.cancellation));
    var c = ctx;
    c.cancellation = token;
    return c;
}

/// Keeps the earlier of `deadline` and the current deadline: a child can only
/// shorten its parent's deadline.
pub fn withDeadline(ctx: Context, deadline: Deadline) Context {
    var c = ctx;
    c.deadline = if (ctx.deadline) |current| current.earliest(deadline) else deadline;
    return c;
}

/// Shorthand for `withDeadline(.fromNow(ctx.io, duration))`.
pub fn withTimeout(ctx: Context, duration: Io.Duration) Context {
    return ctx.withDeadline(.fromNow(ctx.io, duration));
}

/// For work that must still run after `ctx` is canceled or past its deadline
/// (rollback, flushing, releasing a lease): drops the cancellation token and
/// the deadline, keeps everything else. This is the one way to escape the
/// parent's deadline, so bound the work again, e.g.
/// `ctx.detached().withTimeout(cleanup_budget)`. Native task cancellation
/// still applies; block it for the cleanup with
/// `ctx.io.swapCancelProtection(.blocked)`.
pub fn detached(ctx: Context) Context {
    var c = ctx;
    c.cancellation = null;
    c.deadline = null;
    return c;
}

/// Replaces the logger. Its sink must outlive every context holding it.
pub fn withLogger(ctx: Context, logger: Logger) Context {
    var c = ctx;
    c.logger = logger;
    return c;
}

/// Attaches `list.fields` to every record logged through the derived context,
/// after the parent's bound fields. Links `list` to the parent's chain in
/// place (no allocation), so `list` must outlive the derived context and be
/// bound under one parent only.
pub fn withLogFields(ctx: Context, list: *Logger.FieldList) Context {
    assert(list.parent == null or list.parent == ctx.log_fields);
    list.parent = ctx.log_fields;
    var c = ctx;
    c.log_fields = list;
    return c;
}

/// Replaces the tracer. Its backend must outlive every context holding it.
pub fn withTracer(ctx: Context, tracer: trace.Tracer) Context {
    var c = ctx;
    c.tracer = tracer;
    return c;
}

/// Sets the request identity attached to log records.
pub fn withRequestId(ctx: Context, request_id: u128) Context {
    var c = ctx;
    c.request_id = request_id;
    return c;
}

/// Sets the current trace/span identity, e.g. parsed from an incoming
/// `traceparent` header with `TraceContext.parse`.
pub fn withTraceContext(ctx: Context, trace_context: trace.TraceContext) Context {
    var c = ctx;
    c.trace_context = trace_context;
    return c;
}

/// Sets the `tracestate` to propagate, e.g. parsed from an incoming header
/// with `TraceState.parse`. Borrowed.
pub fn withTraceState(ctx: Context, trace_state: trace.TraceState) Context {
    var c = ctx;
    c.trace_state = trace_state;
    return c;
}

/// Sets the baggage to propagate, e.g. parsed from an incoming header with
/// `Baggage.parse`. Borrowed.
pub fn withBaggage(ctx: Context, baggage: Baggage) Context {
    var c = ctx;
    c.baggage = baggage;
    return c;
}

/// Why `checkpoint` fails, with the detail its error cannot carry: the token's
/// cause (`CancellationToken.cancelWithCause`), else `error.DeadlineExceeded`
/// once the deadline has passed, else null. Native task cancellation shows up
/// only through `checkpoint`, because querying it consumes the request.
pub fn cause(ctx: Context) ?anyerror {
    if (ctx.cancellation) |token| if (token.cause()) |c| return c;
    if (ctx.deadline) |d| if (d.expired(ctx.io)) return error.DeadlineExceeded;
    return null;
}

/// The deadline as an `Io.Timeout`, for blocking `std.Io` operations
/// (`Event.waitTimeout`, `Condition.waitTimeout`, `operateTimeout`, `net` options).
pub fn timeout(ctx: Context) Io.Timeout {
    return if (ctx.deadline) |d| d.timeout() else .none;
}

/// Sleeps for `duration`, waking early with an error on token cancellation,
/// native task cancellation, or the deadline. Reports the deadline whenever it
/// has passed on return, including when it coincides with the wake time.
pub fn sleep(ctx: Context, duration: Io.Duration) Error!void {
    try ctx.checkpoint();
    const wake_at: Deadline = .fromNow(ctx.io, duration);
    const until = if (ctx.deadline) |d| d.earliest(wake_at) else wake_at;
    if (ctx.cancellation) |token| {
        token.wait(ctx.io, until) catch |err| switch (err) {
            error.Timeout => {},
            error.ContextCanceled, error.Canceled => |e| return e,
        };
    } else {
        try until.timestamp().wait(ctx.io);
    }
    try ctx.checkpoint();
}

/// Formats into a bounded stack buffer only when the logger accepts `level`,
/// then hands the sink the message, `fields` and the context's correlation ids.
pub fn log(
    ctx: Context,
    level: Logger.Level,
    comptime format: []const u8,
    args: anytype,
    fields: []const Logger.Field,
) void {
    if (!ctx.logger.enabled(level)) return;
    // Out of line so the disabled path does not reserve the message buffer.
    @call(.never_inline, writeLog, .{ &ctx, level, format, args, fields });
}

fn writeLog(
    ctx: *const Context,
    level: Logger.Level,
    comptime format: []const u8,
    args: anytype,
    fields: []const Logger.Field,
) void {
    var buf: [Logger.max_message_len]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const truncated = if (w.print(format, args)) |_| false else |_| true;
    ctx.logger.write(&.{
        .level = level,
        .message = w.buffered(),
        .bound_fields = ctx.log_fields,
        .fields = fields,
        .request_id = ctx.request_id,
        .trace_context = ctx.trace_context,
        .truncated = truncated,
    });
}

/// Starts a span under the current trace context. Returns the child context
/// carrying the new span's identity (unchanged when the tracer does not record)
/// and the span, which the caller must `end`.
pub fn startSpan(ctx: Context, name: []const u8) struct { Context, trace.Span } {
    const span = ctx.tracer.start(ctx.trace_context, name);
    var c = ctx;
    if (span.context) |tc| c.trace_context = tc;
    return .{ c, span };
}

const testing = std.testing;
const test_backends = @import("testing.zig");

fn testContext() Context {
    return .{ .allocator = testing.allocator, .temp_allocator = testing.allocator, .io = testing.io };
}

fn virtualContext(clock: *test_backends.VirtualClock) Context {
    return .{ .allocator = testing.allocator, .temp_allocator = testing.allocator, .io = clock.io() };
}

fn cancelToken(token: *CancellationToken, io: Io) void {
    token.cancel(io);
}

test "derivation returns modified copies and leaves the parent untouched" {
    const parent = testContext();
    const child = parent.withRequestId(42).withTempAllocator(testing.failing_allocator).withTimeout(.fromSeconds(5));
    try testing.expectEqual(null, parent.request_id);
    try testing.expectEqual(null, parent.deadline);
    try testing.expectEqual(@as(?u128, 42), child.request_id);
    try testing.expect(child.deadline != null);
    try testing.expectEqual(testing.allocator.ptr, child.allocator.ptr);
}

test "a child cannot extend its parent's deadline" {
    var clock: test_backends.VirtualClock = undefined;
    clock.init(testing.allocator, .{});
    defer clock.deinit();
    const parent = virtualContext(&clock).withTimeout(.fromSeconds(1));
    const extended = parent.withTimeout(.fromSeconds(3600));
    try testing.expectEqual(parent.deadline, extended.deadline);

    const shortened = parent.withTimeout(.fromMilliseconds(10));
    try testing.expect(shortened.deadline.?.instant.compare(.lt, parent.deadline.?.instant));
    clock.advance(.fromMilliseconds(10));
    try testing.expectError(error.DeadlineExceeded, shortened.checkpoint());
    try parent.checkpoint();
    clock.advance(.fromMilliseconds(990));
    try testing.expectError(error.DeadlineExceeded, parent.checkpoint());
}

test "checkpoint reports token cancellation through derived contexts" {
    const io = testing.io;
    var root: CancellationToken = .{};
    const ctx = testContext().withCancellation(&root);
    var child_token: CancellationToken = undefined;
    child_token.init(io, &root);
    defer child_token.deinit(io);
    const child = ctx.withCancellation(&child_token);

    child_token.cancel(io);
    try testing.expectError(error.ContextCanceled, child.checkpoint());
    try ctx.checkpoint();
    root.cancel(io);
    try testing.expectError(error.ContextCanceled, ctx.checkpoint());
}

test "timeout exposes the deadline to blocking std.Io calls" {
    const io = testing.io;
    try testing.expectEqual(Io.Timeout.none, testContext().timeout());
    const ctx = testContext().withTimeout(.zero);
    var never: Io.Event = .unset;
    try testing.expectError(error.Timeout, never.waitTimeout(io, ctx.timeout()));
}

test "sleep stops at the deadline" {
    var clock: test_backends.VirtualClock = undefined;
    clock.init(testing.allocator, .{});
    defer clock.deinit();
    const expired = virtualContext(&clock).withTimeout(.zero);
    try testing.expectError(error.DeadlineExceeded, expired.sleep(.fromSeconds(3600)));
    try testing.expectEqual(Io.Timestamp.zero, clock.instant());

    var root: CancellationToken = .{};
    for ([_]Context{ virtualContext(&clock), virtualContext(&clock).withCancellation(&root) }) |base| {
        const start = clock.instant();
        try testing.expectError(error.DeadlineExceeded, base.withTimeout(.fromMilliseconds(5)).sleep(.fromSeconds(3600)));
        try testing.expectEqual(start.addDuration(.fromMilliseconds(5)), clock.instant());
    }

    // Waking exactly at the deadline still reports it, like `checkpoint` would.
    for ([_]Context{ virtualContext(&clock), virtualContext(&clock).withCancellation(&root) }) |base| {
        try testing.expectError(error.DeadlineExceeded, base.withTimeout(.fromMilliseconds(5)).sleep(.fromMilliseconds(5)));
    }
}

test "sleep completes when nothing interrupts it" {
    var clock: test_backends.VirtualClock = undefined;
    clock.init(testing.allocator, .{});
    defer clock.deinit();
    var root: CancellationToken = .{};
    try virtualContext(&clock).withCancellation(&root).withTimeout(.fromSeconds(3600)).sleep(.fromMilliseconds(1));
    try testing.expectEqual(Io.Timestamp.fromNanoseconds(std.time.ns_per_ms), clock.instant());
    try virtualContext(&clock).sleep(.fromMilliseconds(1));
    try testing.expectEqual(Io.Timestamp.fromNanoseconds(2 * std.time.ns_per_ms), clock.instant());
}

test "sleep wakes when the token is canceled by another task" {
    const io = testing.io;
    var root: CancellationToken = .{};
    const ctx = testContext().withCancellation(&root);
    var canceler = try io.concurrent(cancelToken, .{ &root, io });
    defer canceler.await(io);
    try testing.expectError(error.ContextCanceled, ctx.sleep(.fromSeconds(3600)));
}

const Halt = error{Shutdown};

test "cause reports the token's cause, then the deadline" {
    var clock: test_backends.VirtualClock = undefined;
    clock.init(testing.allocator, .{});
    defer clock.deinit();
    const io = clock.io();
    var root: CancellationToken = .{};
    const ctx = virtualContext(&clock).withCancellation(&root).withTimeout(.fromSeconds(1));
    try testing.expectEqual(null, ctx.cause());
    clock.advance(.fromSeconds(1));
    try testing.expectEqual(@as(?anyerror, error.DeadlineExceeded), ctx.cause());
    root.cancelWithCause(io, Halt.Shutdown);
    try testing.expectEqual(@as(?anyerror, Halt.Shutdown), ctx.cause());
    try testing.expectError(error.ContextCanceled, ctx.checkpoint());
}

test "detached drops cancellation and deadline but keeps the rest" {
    var clock: test_backends.VirtualClock = undefined;
    clock.init(testing.allocator, .{});
    defer clock.deinit();
    var root: CancellationToken = .{};
    var rec: test_backends.RecordingLogger = .{};
    const ctx = virtualContext(&clock).withCancellation(&root).withTimeout(.fromSeconds(1)).withLogger(rec.logger()).withRequestId(9);
    root.cancel(clock.io());
    clock.advance(.fromSeconds(2));

    const cleanup = ctx.detached().withTimeout(.fromSeconds(5));
    try cleanup.checkpoint();
    try testing.expectEqual(null, cleanup.cause());
    cleanup.log(.info, "rolled back", .{}, &.{});
    try testing.expectEqual(@as(?u128, 9), rec.request_id);
    clock.advance(.fromSeconds(5));
    try testing.expectError(error.DeadlineExceeded, cleanup.checkpoint());
    // The original context is untouched.
    try testing.expectError(error.ContextCanceled, ctx.checkpoint());
}

/// Temporary allocator for temporaries, `allocator` for the caller-owned result.
fn shout(ctx: Context, name: []const u8) Allocator.Error![]u8 {
    const upper = try ctx.temp_allocator.alloc(u8, name.len);
    for (upper, name) |*u, c| u.* = std.ascii.toUpper(c);
    return ctx.allocator.print("hello {s}", .{upper});
}

fn nestedTempScenario(gpa: Allocator, io: Io) !void {
    var outer_arena: std.heap.ArenaAllocator = .init(gpa);
    defer outer_arena.deinit();
    const root: Context = .{ .allocator = gpa, .temp_allocator = outer_arena.allocator(), .io = io };
    const kept = try root.temp_allocator.dupe(u8, "outer");

    const result = blk: {
        var inner_arena: std.heap.ArenaAllocator = .init(root.temp_allocator);
        defer inner_arena.deinit();
        break :blk try shout(root.withTempAllocator(inner_arena.allocator()), "ada");
    };
    defer gpa.free(result);

    try testing.expectEqualStrings("hello ADA", result);
    // Ending the inner scope did not disturb the parent's temporary memory.
    try testing.expectEqualStrings("outer", kept);
}

test "nested temporary allocator scopes clean up at every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, nestedTempScenario, .{testing.io});
}

const Tripwire = struct {
    hit: *bool,
    pub fn format(t: Tripwire, w: *Io.Writer) Io.Writer.Error!void {
        _ = w;
        t.hit.* = true;
    }
};

test "no-op observability skips formatting and allocates nothing" {
    const ctx: Context = .{
        .allocator = testing.failing_allocator,
        .temp_allocator = testing.failing_allocator,
        .io = testing.io,
    };
    var hit = false;
    ctx.log(.err, "{f}", .{Tripwire{ .hit = &hit }}, &.{.int("n", 1)});
    try testing.expect(!hit);
    const child, const span = ctx.startSpan("op");
    span.end(.ok);
    try testing.expectEqual(null, child.trace_context);
}

test "logger receives message, fields and correlation ids; filters by level" {
    var rec: test_backends.RecordingLogger = .{ .min_level = .info };
    const tc = try trace.TraceContext.parse("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
    const ctx = testContext().withLogger(rec.logger()).withRequestId(7).withTraceContext(tc);

    ctx.log(.debug, "ignored {d}", .{1}, &.{});
    try testing.expectEqual(@as(usize, 0), rec.count);

    ctx.log(.info, "user {s} logged in", .{"ada"}, &.{ .string("method", "sso"), .uint("attempt", 2) });
    try testing.expectEqual(@as(usize, 1), rec.count);
    try testing.expectEqualStrings("user ada logged in", rec.message());
    try testing.expectEqual(@as(usize, 2), rec.field_count);
    try testing.expectEqual(@as(?u128, 7), rec.request_id);
    try testing.expectEqual(@as(?trace.TraceContext, tc), rec.trace_context);
    try testing.expect(!rec.truncated);

    const long: [Logger.max_message_len + 10]u8 = @splat('x');
    ctx.log(.warn, "{s}", .{&long}, &.{});
    try testing.expect(rec.truncated);
    try testing.expectEqual(Logger.max_message_len, rec.message().len);
}

test "bound log fields chain outer to inner and leave the parent's intact" {
    var rec: test_backends.RecordingLogger = .{};
    const base = testContext().withLogger(rec.logger());
    var request: Logger.FieldList = .{ .fields = &.{ .string("user", "ada"), .uint("tenant", 3) } };
    const outer = base.withLogFields(&request);
    var job: Logger.FieldList = .{ .fields = &.{.string("job", "sync")} };
    const inner = outer.withLogFields(&job);

    inner.log(.info, "step", .{}, &.{.int("n", 1)});
    try testing.expectEqualStrings("step user=\"ada\" tenant=3 job=\"sync\" n=1", rec.formatted());
    outer.log(.info, "done", .{}, &.{});
    try testing.expectEqualStrings("done user=\"ada\" tenant=3", rec.formatted());
    base.log(.info, "plain", .{}, &.{});
    try testing.expectEqualStrings("plain", rec.formatted());
}

test "startSpan derives a child trace context and leaves the parent's intact" {
    var rec: test_backends.RecordingTracer = .{};
    const incoming = try trace.TraceContext.parse("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
    const ctx = testContext().withTracer(rec.tracer()).withTraceContext(incoming);

    const child, const span = ctx.startSpan("db.query");
    try testing.expectEqual(incoming.trace_id, child.trace_context.?.trace_id);
    try testing.expect(!std.mem.eql(u8, &incoming.span_id, &child.trace_context.?.span_id));
    try testing.expectEqual(@as(?trace.TraceContext, incoming), ctx.trace_context);
    span.end(.err);
    try testing.expectEqual(@as(usize, 1), rec.ended);
    try testing.expectEqual(child.trace_context, rec.last_ended);
    try testing.expectEqual(trace.Span.Status.err, rec.last_status);
}

test "no-op tracer still propagates the incoming trace context" {
    const incoming = try trace.TraceContext.parse("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
    const child, const span = testContext().withTraceContext(incoming).startSpan("op");
    defer span.end(.ok);
    try testing.expectEqual(@as(?trace.TraceContext, incoming), child.trace_context);
}

test "tracestate and baggage propagate through derived contexts and spans" {
    var rec: test_backends.RecordingTracer = .{};
    const state = try trace.TraceState.parse("congo=t61rcWkgMzE,rojo=00f067aa0ba902b7");
    const baggage = try Baggage.parse("userId=alice,isProduction=false");
    const ctx = testContext().withTracer(rec.tracer()).withTraceState(state).withBaggage(baggage);
    const child, const span = ctx.withTimeout(.fromSeconds(1)).startSpan("op");
    defer span.end(.ok);
    try testing.expectEqualStrings("00f067aa0ba902b7", child.trace_state.?.get("rojo").?);
    try testing.expectEqualStrings("alice", child.baggage.?.get("userId").?);
}
