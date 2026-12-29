//! zig-ctx: explicit execution context for Zig.
//!
//! Go-style cancellation, deadlines and request metadata combined with
//! caller-chosen allocators, temporary memory and injectable logging/tracing.
//! No globals and no hidden allocations: everything is passed in `Context`.

const std = @import("std");
const trace = @import("trace.zig");

/// Copyable bundle of allocators, `std.Io`, cancellation, deadline and observability.
pub const Context = @import("Context.zig");
/// Cooperative parent/child cancellation signal.
pub const CancellationToken = @import("CancellationToken.zig");
/// Absolute deadline on the monotonic clock.
pub const Deadline = @import("Deadline.zig");
/// Structured concurrency: tasks joined before return, interrupted on cancel,
/// deadline or first failure.
pub const Scope = @import("scope.zig").Scope;
/// Injectable structured logger interface.
pub const Logger = @import("Logger.zig");
/// Injectable tracer interface.
pub const Tracer = trace.Tracer;
/// A started span.
pub const Span = trace.Span;
/// W3C Trace Context identity with `traceparent` parsing and formatting.
pub const TraceContext = trace.TraceContext;
/// W3C `tracestate`, validated and propagated unchanged.
pub const TraceState = trace.TraceState;
/// W3C baggage, validated and propagated unchanged.
pub const Baggage = @import("Baggage.zig");
/// Allocator wrapper enforcing a cap on live bytes.
pub const BudgetAllocator = @import("BudgetAllocator.zig");
/// Deterministic test support: recording `Logger`/`Tracer` backends and a
/// virtual-time, seeded-random `std.Io`.
pub const testing = @import("testing.zig");

test {
    std.testing.refAllDecls(@This());
}
