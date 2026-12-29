//! Handling one request: a deadline, concurrent subtasks joined before
//! returning, request-scoped temporary memory and structured logging.

const std = @import("std");
const zig_ctx = @import("zig_ctx");
const Context = zig_ctx.Context;
const Scope = zig_ctx.Scope(Context.Error);

pub const Error = Scope.WaitError || Scope.SpawnError || std.mem.Allocator.Error;

/// A subtask. Real work would pass `ctx.timeout()` to its blocking I/O.
fn fetch(ctx: Context, id: u32, total: *std.atomic.Value(u64)) Context.Error!void {
    try ctx.checkpoint();
    _ = total.fetchAdd(id, .monotonic);
}

pub fn handleRequest(parent: Context, request_id: u128) Error!u64 {
    // Request-scoped temporary memory, released in one go when the request ends.
    var arena: std.heap.ArenaAllocator = .init(parent.allocator);
    defer arena.deinit();
    const ctx = parent
        .withRequestId(request_id)
        .withTempAllocator(arena.allocator())
        .withTimeout(.fromSeconds(2));

    const ids = try ctx.temp_allocator.alloc(u32, 4);
    for (ids, 0..) |*id, i| id.* = @intCast(i * 10);

    var total: std.atomic.Value(u64) = .init(0);
    var scope: Scope = undefined;
    scope.init(ctx);
    // Cancels and joins the tasks on every path, including early returns.
    defer scope.deinit();
    for (ids) |id| try scope.spawn(fetch, .{ scope.context(), id, &total });
    try scope.wait();

    const sum = total.load(.monotonic);
    // Formatted only if the logger accepts `.info`; logging never allocates.
    ctx.log(.info, "request done: {d} units", .{sum}, &.{.uint("tasks", ids.len)});
    return sum;
}

test handleRequest {
    var logger: zig_ctx.testing.RecordingLogger = .{};
    const ctx: Context = .{
        .allocator = std.testing.allocator,
        .temp_allocator = std.testing.allocator,
        .io = std.testing.io,
        .logger = logger.logger(),
    };
    try std.testing.expectEqual(@as(u64, 60), try handleRequest(ctx, 42));
    try std.testing.expectEqualStrings("request done: 60 units", logger.message());
    try std.testing.expectEqual(@as(?u128, 42), logger.request_id);
}
