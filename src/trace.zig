//! Trace identity, an injectable tracer interface and W3C Trace Context
//! (`traceparent`, `tracestate`) propagation. Exporters live outside this
//! package: implement `Tracer.VTable` to bridge into OpenTelemetry or any
//! other backend.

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

/// W3C `tracestate` header value: vendor-specific entries propagated
/// alongside `traceparent`. Validated by `parse`, then borrowed unchanged.
pub const TraceState = struct {
    /// The validated header value, borrowed from the caller.
    value: []const u8,

    /// W3C limit on non-empty list members.
    pub const max_members = 32;

    /// Any malformed `tracestate` value.
    pub const ParseError = error{InvalidTracestate};

    /// Validates a `tracestate` header value: at most `max_members` unique
    /// `key=value` members separated by commas, with optional whitespace and
    /// empty members. W3C lets a receiver discard an invalid `tracestate`
    /// while keeping `traceparent`.
    pub fn parse(text: []const u8) ParseError!TraceState {
        var keys: [max_members][]const u8 = undefined;
        var count: usize = 0;
        var it = members(text);
        while (it.next()) |member| {
            const eq = std.mem.indexOfScalar(u8, member, '=') orelse return error.InvalidTracestate;
            const key = member[0..eq];
            if (!validKey(key) or !validValue(member[eq + 1 ..])) return error.InvalidTracestate;
            if (count == max_members) return error.InvalidTracestate;
            for (keys[0..count]) |k| if (std.mem.eql(u8, k, key)) return error.InvalidTracestate;
            keys[count] = key;
            count += 1;
        }
        return .{ .value = text };
    }

    /// The value of `key`'s entry, if present.
    pub fn get(ts: TraceState, key: []const u8) ?[]const u8 {
        var it = members(ts.value);
        while (it.next()) |member| {
            const eq = std.mem.indexOfScalar(u8, member, '=').?;
            if (std.mem.eql(u8, member[0..eq], key)) return member[eq + 1 ..];
        }
        return null;
    }

    /// Writes the header value unchanged.
    pub fn format(ts: TraceState, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(ts.value);
    }

    /// Non-empty members with surrounding whitespace removed.
    const MemberIterator = struct {
        inner: std.mem.SplitIterator(u8, .scalar),

        fn next(it: *MemberIterator) ?[]const u8 {
            while (it.inner.next()) |raw| {
                const member = std.mem.trim(u8, raw, " \t");
                if (member.len != 0) return member;
            }
            return null;
        }
    };

    fn members(text: []const u8) MemberIterator {
        return .{ .inner = std.mem.splitScalar(u8, text, ',') };
    }

    /// `simple-key` or `tenant-id@system-id`.
    fn validKey(key: []const u8) bool {
        if (std.mem.indexOfScalar(u8, key, '@')) |at| {
            const tenant = key[0..at];
            const system = key[at + 1 ..];
            return tenant.len >= 1 and tenant.len <= 241 and
                (std.ascii.isLower(tenant[0]) or std.ascii.isDigit(tenant[0])) and allKeyChars(tenant[1..]) and
                system.len >= 1 and system.len <= 14 and std.ascii.isLower(system[0]) and allKeyChars(system[1..]);
        }
        return key.len >= 1 and key.len <= 256 and std.ascii.isLower(key[0]) and allKeyChars(key[1..]);
    }

    fn allKeyChars(text: []const u8) bool {
        for (text) |c| switch (c) {
            'a'...'z', '0'...'9', '_', '-', '*', '/' => {},
            else => return false,
        };
        return true;
    }

    /// 1 to 256 printable ASCII characters other than `,` and `=`, not ending
    /// in a space.
    fn validValue(value: []const u8) bool {
        if (value.len == 0 or value.len > 256 or value[value.len - 1] == ' ') return false;
        for (value) |c| switch (c) {
            ' '...'+', '-'...'<', '>'...'~' => {},
            else => return false,
        };
        return true;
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

test "tracestate validates members and looks up entries" {
    const ts = try TraceState.parse("rojo=00f067aa0ba902b7 , ,congo=t61rcWkgMzE,acme@sys=a b");
    try testing.expectEqualStrings("00f067aa0ba902b7", ts.get("rojo").?);
    try testing.expectEqualStrings("t61rcWkgMzE", ts.get("congo").?);
    try testing.expectEqualStrings("a b", ts.get("acme@sys").?);
    try testing.expectEqual(null, ts.get("missing"));
    _ = try TraceState.parse("");

    // `max_members` distinct members parse; one more is rejected.
    var buf: [(TraceState.max_members + 1) * 6]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    for (0..TraceState.max_members + 1) |i| try w.print("k{d}=1,", .{i});
    const list = w.buffered();
    const at_limit = std.mem.lastIndexOfScalar(u8, list[0 .. list.len - 1], ',').?;
    _ = try TraceState.parse(list[0..at_limit]);
    try testing.expectError(error.InvalidTracestate, TraceState.parse(list));

    const bad = [_][]const u8{
        "Rojo=1", // uppercase key
        "rojo", // no value
        "rojo=", // empty value
        "rojo=a=b", // '=' in value
        "rojo=1,rojo=2", // duplicate key
        "1abc=x", // simple key must start with a letter
        "t@1sys=x", // system id must start with a letter
        "t@sys@x=y", // second '@'
    };
    for (bad) |text| try testing.expectError(error.InvalidTracestate, TraceState.parse(text));
}
