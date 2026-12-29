//! Trace identity, an injectable tracer interface and W3C Trace Context
//! (`traceparent`) propagation. Exporters live outside this package: implement
//! `Tracer.VTable` to bridge into OpenTelemetry or any other backend.

const std = @import("std");
const Io = std.Io;

/// W3C Trace Context identity of the current span.
pub const TraceContext = struct {
    trace_id: [16]u8,
    span_id: [8]u8,
    trace_flags: u8 = 0,

    /// `trace-flags` bit 0: the caller may have recorded this trace.
    pub const sampled_flag: u8 = 0x01;
    /// `trace-flags` bit 1 (Trace Context Level 2): the trace id is random.
    pub const random_flag: u8 = 0x02;
    /// Flags this implementation understands. Others are zeroed on output, as
    /// W3C requires for undefined flags.
    pub const known_flags: u8 = sampled_flag | random_flag;
    /// Length of a version-00 `traceparent` header value.
    pub const traceparent_len = 55;

    /// Any malformed or invalid `traceparent` value.
    pub const ParseError = error{InvalidTraceparent};

    /// W3C: all-zero trace or span ids are invalid.
    pub fn isValid(tc: TraceContext) bool {
        return !std.mem.allEqual(u8, &tc.trace_id, 0) and !std.mem.allEqual(u8, &tc.span_id, 0);
    }

    /// Whether the sampled flag is set.
    pub fn sampled(tc: TraceContext) bool {
        return tc.trace_flags & sampled_flag != 0;
    }

    /// Parses a `traceparent` header value. Accepts future versions as long as
    /// the version-00 prefix is well formed, per the W3C forward-compatibility rules.
    pub fn parse(text: []const u8) ParseError!TraceContext {
        if (text.len < traceparent_len) return error.InvalidTraceparent;
        const version = try hexBytes(1, text[0..2]);
        if (version[0] == 0xff) return error.InvalidTraceparent;
        if (version[0] == 0 and text.len != traceparent_len) return error.InvalidTraceparent;
        if (text.len > traceparent_len and text[traceparent_len] != '-') return error.InvalidTraceparent;
        if (text[2] != '-' or text[35] != '-' or text[52] != '-') return error.InvalidTraceparent;
        const tc: TraceContext = .{
            .trace_id = try hexBytes(16, text[3..35]),
            .span_id = try hexBytes(8, text[36..52]),
            .trace_flags = (try hexBytes(1, text[53..55]))[0],
        };
        if (!tc.isValid()) return error.InvalidTraceparent;
        return tc;
    }

    /// Writes the version-00 `traceparent` header value, with unknown flags
    /// cleared.
    pub fn format(tc: TraceContext, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("00-{s}-{s}-{s}", .{
            &std.fmt.bytesToHex(tc.trace_id, .lower),
            &std.fmt.bytesToHex(tc.span_id, .lower),
            &std.fmt.bytesToHex([1]u8{tc.trace_flags & known_flags}, .lower),
        });
    }

    fn hexBytes(comptime n: usize, text: *const [n * 2]u8) ParseError![n]u8 {
        var out: [n]u8 = undefined;
        for (&out, 0..) |*byte, i| byte.* = (try nibble(text[2 * i]) << 4) | try nibble(text[2 * i + 1]);
        return out;
    }

    /// Lowercase only, as required by W3C Trace Context.
    fn nibble(c: u8) ParseError!u8 {
        return switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            else => error.InvalidTraceparent,
        };
    }
};

/// A started span; call `end` exactly once.
pub const Span = struct {
    tracer: Tracer,
    /// Null when the tracer did not record this span (e.g. the no-op tracer).
    context: ?TraceContext,

    /// OpenTelemetry status codes.
    pub const Status = enum { unset, ok, err };

    /// Reports completion to the tracer. No-op for unrecorded spans.
    pub fn end(span: Span, status: Status) void {
        const tc = span.context orelse return;
        span.tracer.vtable.end(span.tracer.ptr, tc, status);
    }
};

/// Injectable tracer handle: opaque backend state plus a static function
/// table, following the `std.mem.Allocator` pattern.
pub const Tracer = struct {
    ptr: ?*anyopaque,
    vtable: *const VTable,

    /// Implemented by tracers/exporters. The vtable must outlive every handle
    /// pointing to it (normally static); the backend owns `ptr`. Functions may
    /// be called concurrently and must be thread-safe in that case. Tracing is
    /// infallible for the caller: on internal failure `start` returns null (the
    /// span is not recorded, the incoming trace context still propagates) and
    /// `end` drops the span.
    pub const VTable = struct {
        /// Starts a span under `parent` (a new trace when null) and returns its
        /// identity, or null to not record it. `name` is borrowed for the call.
        start: *const fn (ptr: ?*anyopaque, parent: ?TraceContext, name: []const u8) ?TraceContext,
        end: *const fn (ptr: ?*anyopaque, span: TraceContext, status: Span.Status) void,
    };

    /// Records nothing. Incoming trace contexts still propagate through
    /// `Context.startSpan`.
    pub const noop: Tracer = .{ .ptr = null, .vtable = &.{
        .start = struct {
            fn f(_: ?*anyopaque, _: ?TraceContext, _: []const u8) ?TraceContext {
                return null;
            }
        }.f,
        .end = struct {
            fn f(_: ?*anyopaque, _: TraceContext, _: Span.Status) void {}
        }.f,
    } };

    /// Starts a span under `parent`. Prefer `Context.startSpan`, which also
    /// derives the child context.
    pub fn start(t: Tracer, parent: ?TraceContext, name: []const u8) Span {
        return .{ .tracer = t, .context = t.vtable.start(t.ptr, parent, name) };
    }
};

const testing = std.testing;

test "traceparent round-trips" {
    const text = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    const tc = try TraceContext.parse(text);
    try testing.expect(tc.sampled());
    try testing.expectEqual(@as(u8, 0x4b), tc.trace_id[0]);
    try testing.expectEqual(@as(u8, 0xb7), tc.span_id[7]);
    var buf: [TraceContext.traceparent_len]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try w.print("{f}", .{tc});
    try testing.expectEqualStrings(text, w.buffered());
}

test "traceparent accepts well-formed future versions and emits only known flags" {
    const tc = try TraceContext.parse("cc-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-83-extra");
    try testing.expect(tc.sampled());
    var buf: [TraceContext.traceparent_len]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try w.print("{f}", .{tc});
    try testing.expectEqualStrings("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-03", w.buffered());
}

test "traceparent rejects malformed input" {
    const bad = [_][]const u8{
        "",
        "00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01", // uppercase
        "00-00000000000000000000000000000000-00f067aa0ba902b7-01", // zero trace id
        "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01", // zero span id
        "ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01", // forbidden version
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01-", // v00 must be exact
        "00_4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01", // separator
        "cc-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01x", // future version, bad suffix
        "00-4bf92f3577b34da6a3ce929d0e0e473g-00f067aa0ba902b7-01", // non-hex
    };
    for (bad) |text| try testing.expectError(error.InvalidTraceparent, TraceContext.parse(text));
}

test "no-op tracer records nothing" {
    const span = Tracer.noop.start(null, "op");
    try testing.expectEqual(null, span.context);
    span.end(.ok);
}
