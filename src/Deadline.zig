//! Absolute deadline on the monotonic `Io.Clock.awake` clock.
//!
//! The instant is stored without a clock tag, so deadlines from different
//! clocks cannot be mixed: foreign timestamps are converted once, on entry.

const std = @import("std");
const Io = std.Io;

const Deadline = @This();

/// The clock every deadline is measured on.
pub const clock: Io.Clock = .awake;

/// The deadline has passed.
pub const Error = error{DeadlineExceeded};

/// Nanoseconds on `clock`.
instant: Io.Timestamp,

/// Converts a relative timeout into an absolute deadline. Saturates instead of
/// overflowing, so `Io.Duration.max` means "practically never".
pub fn fromNow(io: Io, duration: Io.Duration) Deadline {
    return .{ .instant = .{ .nanoseconds = clock.now(io).nanoseconds +| duration.nanoseconds } };
}

/// Converts a timestamp on any clock to a deadline on `clock`.
pub fn fromTimestamp(io: Io, timestamp_: Io.Clock.Timestamp) Deadline {
    return .{ .instant = timestamp_.toClock(io, clock).raw };
}

/// The earlier of two deadlines.
pub fn earliest(a: Deadline, b: Deadline) Deadline {
    return if (a.instant.compare(.lte, b.instant)) a else b;
}

/// True once `clock` has reached the deadline.
pub fn expired(d: Deadline, io: Io) bool {
    return clock.now(io).compare(.gte, d.instant);
}

/// Time left until the deadline, clamped at zero. Saturates so deadlines built
/// from extreme negative durations cannot overflow.
pub fn remaining(d: Deadline, io: Io) Io.Duration {
    return .{ .nanoseconds = @max(0, d.instant.nanoseconds -| clock.now(io).nanoseconds) };
}

/// Returns `error.DeadlineExceeded` once `expired` is true.
pub fn check(d: Deadline, io: Io) Error!void {
    if (d.expired(io)) return error.DeadlineExceeded;
}

/// The deadline tagged with `clock`.
pub fn timestamp(d: Deadline) Io.Clock.Timestamp {
    return d.instant.withClock(clock);
}

/// For passing to blocking `std.Io` operations that accept `Io.Timeout`.
pub fn timeout(d: Deadline) Io.Timeout {
    return .{ .deadline = d.timestamp() };
}

const testing = std.testing;

test "non-positive timeouts are already expired" {
    const io = testing.io;
    try testing.expectError(error.DeadlineExceeded, Deadline.fromNow(io, .zero).check(io));
    const past = Deadline.fromNow(io, .fromSeconds(-1));
    try testing.expect(past.expired(io));
    try testing.expectEqual(Io.Duration.zero, past.remaining(io));
}

test "future deadline is pending until its instant" {
    var virtual: @import("testing.zig").VirtualClock = undefined;
    virtual.init(testing.allocator, .{});
    defer virtual.deinit();
    const io = virtual.io();
    const d = Deadline.fromNow(io, .fromSeconds(10));
    try d.check(io);
    try testing.expectEqual(Io.Duration.fromSeconds(10), d.remaining(io));
    virtual.advance(.fromNanoseconds(10 * std.time.ns_per_s - 1));
    try d.check(io);
    virtual.advance(.fromNanoseconds(1));
    try testing.expectError(error.DeadlineExceeded, d.check(io));
}

test "earliest picks the earlier instant regardless of order" {
    const io = testing.io;
    const soon = Deadline.fromNow(io, .fromSeconds(1));
    const later = Deadline.fromNow(io, .fromSeconds(60));
    try testing.expectEqual(soon, soon.earliest(later));
    try testing.expectEqual(soon, later.earliest(soon));
}

test "foreign clocks are converted instead of tripping the same-clock assert" {
    const io = testing.io;
    const future: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(3600), .clock = .real });
    try testing.expect(!Deadline.fromTimestamp(io, future).expired(io));
    const past: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(-3600), .clock = .real });
    try testing.expect(Deadline.fromTimestamp(io, past).expired(io));
}

test "maximum duration saturates" {
    const io = testing.io;
    const d = Deadline.fromNow(io, .max);
    try testing.expect(!d.expired(io));
    try testing.expectEqual(std.math.maxInt(i96), d.instant.nanoseconds);
}

test "remaining saturates for deadlines from extreme negative durations" {
    var virtual: @import("testing.zig").VirtualClock = undefined;
    virtual.init(testing.allocator, .{});
    defer virtual.deinit();
    const io = virtual.io();
    virtual.advance(.fromNanoseconds(1));
    const d = Deadline.fromNow(io, .fromNanoseconds(std.math.minInt(i96)));
    virtual.advance(.fromNanoseconds(1));
    try testing.expectEqual(Io.Duration.zero, d.remaining(io));
}
