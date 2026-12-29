//! Deterministic test support: recording `Logger`/`Tracer` backends and a
//! virtual-time, seeded-random `std.Io`.
//!
//! The recorders keep their observations in fixed-size fields (no allocation)
//! and are not thread-safe: inject each instance into one task at a time.

const std = @import("std");
const Io = std.Io;
const Logger = @import("Logger.zig");
const trace = @import("trace.zig");

/// A real `Io.Threaded` runtime whose clocks read virtual time and whose
/// randomness is seeded, so deadline, timeout and jitter behaviour can be
/// tested without waiting on wall-clock time.
///
/// Virtual time only moves forward, through `advance` or a timed wait:
/// - Every `Io.Clock` reads the same virtual instant, starting at zero.
/// - A timed wait (`Io.sleep`, `futexWaitTimeout`, `Event.waitTimeout`,
///   `operateTimeout`, `std.Io.net` `*Timeout` calls, ...) never blocks. Unless
///   its futex word changed or its operation is already ready, virtual time
///   jumps to the wait's deadline and the wait returns as timed out. This
///   models an otherwise idle system, so a test must not depend on another task
///   waking a timed wait before its deadline.
/// - Untimed waits, wakes, tasks, groups and cancellation use the real runtime.
/// - `Io.random` and `Io.randomSecure` return a SplitMix64 stream from
///   `Options.seed`: the same calls in the same order yield the same bytes.
///   Never use this `Io` where real secrets are generated.
///
/// Must not move after `init`, because `io()` points into it.
pub const VirtualClock = struct {
    threaded: Io.Threaded,
    now_ns: std.atomic.Value(i64),
    rng_state: std.atomic.Value(u64),

    pub const Options = struct {
        /// Seeds `Io.random` and `Io.randomSecure`.
        seed: u64 = 0,
    };

    /// `Threaded`'s vtable never depends on the instance, so it is computed once
    /// at compile time; only the time hooks are replaced.
    const base_vtable: *const Io.VTable = Io.Threaded.io(undefined).vtable;
    const vtable: Io.VTable = blk: {
        var v = base_vtable.*;
        v.now = now;
        v.sleep = sleep;
        v.futexWait = futexWait;
        v.batchAwaitConcurrent = batchAwaitConcurrent;
        v.random = random;
        v.randomSecure = randomSecure;
        break :blk v;
    };

    /// `gpa` backs the thread pool, as in `Io.Threaded.init`.
    pub fn init(self: *VirtualClock, gpa: std.mem.Allocator, options: Options) void {
        self.* = .{ .threaded = .init(gpa, .{}), .now_ns = .init(0), .rng_state = .init(options.seed) };
    }

    /// All tasks started through `io()` must have finished.
    pub fn deinit(self: *VirtualClock) void {
        self.threaded.deinit();
        self.* = undefined;
    }

    /// The virtual-time `Io`. Valid until `deinit`.
    pub fn io(self: *VirtualClock) Io {
        return .{ .userdata = &self.threaded, .vtable = &vtable };
    }

    /// Moves virtual time forward. Timed waits never block, so nothing needs waking.
    pub fn advance(self: *VirtualClock, duration: Io.Duration) void {
        std.debug.assert(duration.nanoseconds >= 0);
        _ = self.now_ns.fetchAdd(@intCast(duration.nanoseconds), .acq_rel);
    }

    /// The current virtual instant, shared by every clock.
    pub fn instant(self: *const VirtualClock) Io.Timestamp {
        return .fromNanoseconds(self.now_ns.load(.acquire));
    }

    fn fromUserdata(userdata: ?*anyopaque) *VirtualClock {
        const threaded: *Io.Threaded = @ptrCast(@alignCast(userdata.?));
        return @fieldParentPtr("threaded", threaded);
    }

    /// Moves virtual time to `timeout`'s deadline, never backwards.
    fn advanceTo(self: *VirtualClock, timeout: Io.Timeout) void {
        const target: i96 = switch (timeout) {
            .none => unreachable,
            .duration => |d| self.now_ns.load(.acquire) +| d.raw.nanoseconds,
            .deadline => |d| d.raw.nanoseconds,
        };
        _ = self.now_ns.fetchMax(@intCast(std.math.clamp(target, 0, std.math.maxInt(i64))), .acq_rel);
    }

    fn now(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
        _ = clock;
        return fromUserdata(userdata).instant();
    }

    fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        if (timeout == .none) return base_vtable.sleep(userdata, timeout);
        try base_vtable.checkCancel(userdata);
        fromUserdata(userdata).advanceTo(timeout);
    }

    fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
        if (timeout == .none) return base_vtable.futexWait(userdata, ptr, expected, timeout);
        try base_vtable.checkCancel(userdata);
        if (@atomicLoad(u32, ptr, .acquire) != expected) return;
        fromUserdata(userdata).advanceTo(timeout);
    }

    /// Backs `operateTimeout` and the `std.Io.net` `*Timeout` calls: polls the
    /// operations once, and on timeout jumps virtual time to the deadline.
    fn batchAwaitConcurrent(userdata: ?*anyopaque, batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
        if (timeout == .none) return base_vtable.batchAwaitConcurrent(userdata, batch, timeout);
        const poll: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };
        base_vtable.batchAwaitConcurrent(userdata, batch, poll) catch |err| switch (err) {
            error.Timeout => {
                fromUserdata(userdata).advanceTo(timeout);
                return error.Timeout;
            },
            else => |e| return e,
        };
    }

    const golden_gamma: u64 = 0x9e3779b97f4a7c15;

    /// SplitMix64 over an atomic counter, so concurrent callers never share
    /// an output word.
    fn fill(self: *VirtualClock, buffer: []u8) void {
        var rest = buffer;
        while (rest.len > 0) {
            var z = self.rng_state.fetchAdd(golden_gamma, .monotonic) +% golden_gamma;
            z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
            z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
            z ^= z >> 31;
            const bytes = std.mem.toBytes(std.mem.nativeToLittle(u64, z));
            const n = @min(bytes.len, rest.len);
            @memcpy(rest[0..n], bytes[0..n]);
            rest = rest[n..];
        }
    }

    fn random(userdata: ?*anyopaque, buffer: []u8) void {
        fromUserdata(userdata).fill(buffer);
    }

    fn randomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
        try base_vtable.checkCancel(userdata);
        fromUserdata(userdata).fill(buffer);
    }
};

/// Records the number of accepted records and a copy of the last one.
pub const RecordingLogger = struct {
    min_level: Logger.Level = .debug,
    count: usize = 0,
    level: ?Logger.Level = null,
    message_buf: [Logger.max_message_len]u8 = undefined,
    message_len: usize = 0,
    field_count: usize = 0,
    truncated: bool = false,
    request_id: ?u128 = null,
    trace_context: ?trace.TraceContext = null,
    formatted_buf: [2 * Logger.max_message_len]u8 = undefined,
    formatted_len: usize = 0,

    const vtable: Logger.VTable = .{ .enabled = enabled, .write = write };

    /// A handle borrowing `self`.
    pub fn logger(self: *RecordingLogger) Logger {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// The last accepted message.
    pub fn message(self: *const RecordingLogger) []const u8 {
        return self.message_buf[0..self.message_len];
    }

    /// The last accepted record as formatted by `Logger.Record.format`,
    /// truncated to the buffer.
    pub fn formatted(self: *const RecordingLogger) []const u8 {
        return self.formatted_buf[0..self.formatted_len];
    }

    fn enabled(ptr: ?*anyopaque, level: Logger.Level) bool {
        const self: *RecordingLogger = @ptrCast(@alignCast(ptr.?));
        // `std.log.Level` orders from most (`err`) to least (`debug`) severe.
        return @backingInt(level) <= @backingInt(self.min_level);
    }

    fn write(ptr: ?*anyopaque, record: *const Logger.Record) void {
        const self: *RecordingLogger = @ptrCast(@alignCast(ptr.?));
        self.count += 1;
        self.level = record.level;
        @memcpy(self.message_buf[0..record.message.len], record.message);
        self.message_len = record.message.len;
        self.field_count = record.fields.len;
        self.truncated = record.truncated;
        self.request_id = record.request_id;
        self.trace_context = record.trace_context;
        var w: Io.Writer = .fixed(&self.formatted_buf);
        w.print("{f}", .{record.*}) catch {};
        self.formatted_len = w.buffered().len;
    }
};

/// Issues sequential, deterministic span ids (and trace ids for new traces).
pub const RecordingTracer = struct {
    next_id: u64 = 1,
    started: usize = 0,
    ended: usize = 0,
    last_ended: ?trace.TraceContext = null,
    last_status: trace.Span.Status = .unset,

    const vtable: trace.Tracer.VTable = .{ .start = start, .end = end };

    /// A handle borrowing `self`.
    pub fn tracer(self: *RecordingTracer) trace.Tracer {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn start(ptr: ?*anyopaque, parent: ?trace.TraceContext, name: []const u8) ?trace.TraceContext {
        _ = name;
        const self: *RecordingTracer = @ptrCast(@alignCast(ptr.?));
        const id = self.next_id;
        self.next_id += 1;
        self.started += 1;
        return .{
            .trace_id = if (parent) |p| p.trace_id else std.mem.toBytes(std.mem.nativeToBig(u128, id)),
            .span_id = std.mem.toBytes(std.mem.nativeToBig(u64, id)),
            .trace_flags = if (parent) |p| p.trace_flags else trace.TraceContext.sampled_flag,
        };
    }

    fn end(ptr: ?*anyopaque, span: trace.TraceContext, status: trace.Span.Status) void {
        const self: *RecordingTracer = @ptrCast(@alignCast(ptr.?));
        self.ended += 1;
        self.last_ended = span;
        self.last_status = status;
    }
};

test "virtual clock moves only through advance and timed waits" {
    var clock: VirtualClock = undefined;
    clock.init(std.testing.allocator, .{});
    defer clock.deinit();
    const io = clock.io();

    try std.testing.expectEqual(Io.Timestamp.zero, Io.Clock.awake.now(io));
    clock.advance(.fromSeconds(2));
    try std.testing.expectEqual(Io.Timestamp.fromNanoseconds(2 * std.time.ns_per_s), Io.Clock.real.now(io));

    try io.sleep(.fromSeconds(3), .awake);
    try std.testing.expectEqual(Io.Timestamp.fromNanoseconds(5 * std.time.ns_per_s), clock.instant());

    // A deadline in the past never moves time backwards.
    try Io.Clock.Timestamp.wait(.{ .raw = .zero, .clock = .awake }, io);
    try std.testing.expectEqual(Io.Timestamp.fromNanoseconds(5 * std.time.ns_per_s), clock.instant());

    var event: Io.Event = .unset;
    try std.testing.expectError(error.Timeout, event.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }));
    try std.testing.expectEqual(Io.Timestamp.fromNanoseconds(6 * std.time.ns_per_s), clock.instant());
}

test "virtual clock does not advance when the futex word already changed" {
    var clock: VirtualClock = undefined;
    clock.init(std.testing.allocator, .{});
    defer clock.deinit();
    const io = clock.io();
    const word: u32 = 1;
    try io.futexWaitTimeout(u32, &word, 0, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try std.testing.expectEqual(Io.Timestamp.zero, clock.instant());
}

test "virtual clock covers timed I/O operations" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var clock: VirtualClock = undefined;
    clock.init(std.testing.allocator, .{});
    defer clock.deinit();
    const io = clock.io();

    const fds = try Io.Threaded.pipe2(.{});
    const read_end: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_end: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer read_end.close(io);
    defer write_end.close(io);

    var buf: [8]u8 = undefined;
    const read_into = [_][]u8{&buf};
    const read: Io.Operation = .{ .file_read_streaming = .{ .file = read_end, .data = &read_into } };
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } };

    // Nothing to read: times out instantly at the virtual deadline.
    try std.testing.expectError(error.Timeout, io.operateTimeout(read, timeout));
    try std.testing.expectEqual(Io.Timestamp.fromNanoseconds(std.time.ns_per_s), clock.instant());

    // Ready operations complete without moving time.
    const payload = [_][]const u8{"x"};
    _ = try (try io.operate(.{ .file_write_streaming = .{ .file = write_end, .data = &payload } })).file_write_streaming;
    const n = try (try io.operateTimeout(read, timeout)).file_read_streaming;
    try std.testing.expectEqualStrings("x", buf[0..n]);
    try std.testing.expectEqual(Io.Timestamp.fromNanoseconds(std.time.ns_per_s), clock.instant());
}

test "virtual clock randomness is reproducible from the seed" {
    var draws: [3][13]u8 = undefined;
    for (&draws, [_]u64{ 7, 7, 8 }) |*out, seed| {
        var clock: VirtualClock = undefined;
        clock.init(std.testing.allocator, .{ .seed = seed });
        defer clock.deinit();
        const io = clock.io();
        io.random(out[0..5]);
        try io.randomSecure(out[5..]);
    }
    try std.testing.expectEqualSlices(u8, &draws[0], &draws[1]);
    try std.testing.expect(!std.mem.eql(u8, &draws[0], &draws[2]));
}
