//! Injectable structured logger.
//!
//! `Context.log` checks `enabled` before formatting and formats into a bounded
//! stack buffer, so a disabled or no-op logger costs one comparison and logging
//! never allocates. Sinks receive the message, the context's bound fields, the
//! call's fields and the context's correlation metadata in one `Record`.

const std = @import("std");
const Io = std.Io;
const TraceContext = @import("trace.zig").TraceContext;

const Logger = @This();

/// `std.log.Level`, so severities match `std.log`.
pub const Level = std.log.Level;

/// Longer messages are truncated and flagged via `Record.truncated`.
pub const max_message_len = 1024;

/// A structured field value. Strings are borrowed.
pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    uint: u64,
    float: f64,
    boolean: bool,

    /// Strings are quoted; numbers and booleans are written plainly.
    pub fn format(v: Value, w: *Io.Writer) Io.Writer.Error!void {
        switch (v) {
            .string => |s| try w.print("\"{s}\"", .{s}),
            .int => |x| try w.print("{d}", .{x}),
            .uint => |x| try w.print("{d}", .{x}),
            .float => |x| try w.print("{d}", .{x}),
            .boolean => |x| try w.writeAll(if (x) "true" else "false"),
        }
    }
};

/// A key/value pair attached to a record. Both parts are borrowed.
pub const Field = struct {
    key: []const u8,
    value: Value,

    /// Constructors, one per `Value` kind.
    pub fn string(key: []const u8, value: []const u8) Field {
        return .{ .key = key, .value = .{ .string = value } };
    }
    pub fn int(key: []const u8, value: i64) Field {
        return .{ .key = key, .value = .{ .int = value } };
    }
    pub fn uint(key: []const u8, value: u64) Field {
        return .{ .key = key, .value = .{ .uint = value } };
    }
    pub fn float(key: []const u8, value: f64) Field {
        return .{ .key = key, .value = .{ .float = value } };
    }
    pub fn boolean(key: []const u8, value: bool) Field {
        return .{ .key = key, .value = .{ .boolean = value } };
    }
};

/// Fields bound to a context with `Context.withLogFields`: a borrowed chain
/// from the innermost list to the outermost, never allocated.
pub const FieldList = struct {
    fields: []const Field,
    /// The enclosing context's list; set by `Context.withLogFields`.
    parent: ?*const FieldList = null,
};

/// Borrowed for the duration of `VTable.write`; sinks must copy what they keep.
pub const Record = struct {
    level: Level,
    message: []const u8,
    /// The context's bound fields, innermost list first; walk `parent` for the rest.
    bound_fields: ?*const FieldList,
    /// The fields passed to this call.
    fields: []const Field,
    request_id: ?u128,
    trace_context: ?TraceContext,
    truncated: bool,

    /// `message bound... fields... request_id=<hex> trace_id=<hex> span_id=<hex>`,
    /// with bound fields from the outermost context inwards.
    pub fn format(r: Record, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(r.message);
        if (r.truncated) try w.writeAll("...");
        try writeBound(r.bound_fields, w);
        try writeFields(r.fields, w);
        if (r.request_id) |id| try w.print(" request_id={x:0>32}", .{id});
        if (r.trace_context) |tc| try w.print(" trace_id={s} span_id={s}", .{
            &std.fmt.bytesToHex(tc.trace_id, .lower),
            &std.fmt.bytesToHex(tc.span_id, .lower),
        });
    }

    fn writeBound(list: ?*const FieldList, w: *Io.Writer) Io.Writer.Error!void {
        const l = list orelse return;
        try writeBound(l.parent, w);
        try writeFields(l.fields, w);
    }

    fn writeFields(fields: []const Field, w: *Io.Writer) Io.Writer.Error!void {
        for (fields) |f| try w.print(" {s}={f}", .{ f.key, f.value });
    }
};

/// Implemented by sinks. The vtable must outlive every `Logger` handle that
/// points to it (normally a `const` with static lifetime); the sink owns `ptr`
/// and its destruction.
///
/// Contract:
/// - Both functions may be called concurrently from any task sharing the
///   context; sinks used that way must be thread-safe.
/// - Logging is infallible for the caller: sinks handle (drop, count, buffer)
///   their own I/O or allocation failures and must not panic or block on
///   cancellation, so observability never changes application control flow.
pub const VTable = struct {
    enabled: *const fn (ptr: ?*anyopaque, level: Level) bool,
    write: *const fn (ptr: ?*anyopaque, record: *const Record) void,
};

ptr: ?*anyopaque,
vtable: *const VTable,

/// Discards everything; `Context.log` skips formatting for it.
pub const noop: Logger = .{ .ptr = null, .vtable = &noop_vtable };

const noop_vtable: VTable = .{
    .enabled = struct {
        fn f(_: ?*anyopaque, _: Level) bool {
            return false;
        }
    }.f,
    .write = struct {
        fn f(_: ?*anyopaque, _: *const Record) void {}
    }.f,
};

/// Bridges into `std.log` under scope `.context`, honouring `std.options`
/// level filtering and the application's `logFn`.
pub const std_log: Logger = .{ .ptr = null, .vtable = &std_log_vtable };

const std_log_vtable: VTable = .{
    .enabled = struct {
        fn f(_: ?*anyopaque, level: Level) bool {
            return switch (level) {
                inline else => |l| std.log.logEnabled(l, .context),
            };
        }
    }.f,
    .write = struct {
        fn f(_: ?*anyopaque, record: *const Record) void {
            const scoped = std.log.scoped(.context);
            switch (record.level) {
                .err => scoped.err("{f}", .{record.*}),
                .warn => scoped.warn("{f}", .{record.*}),
                .info => scoped.info("{f}", .{record.*}),
                .debug => scoped.debug("{f}", .{record.*}),
            }
        }
    }.f,
};

/// Whether a record at `level` would be written. Free for `noop`.
pub fn enabled(l: Logger, level: Level) bool {
    if (l.vtable == &noop_vtable) return false;
    return l.vtable.enabled(l.ptr, level);
}

/// Writes a built record. Prefer `Context.log`, which checks `enabled` first.
pub fn write(l: Logger, record: *const Record) void {
    l.vtable.write(l.ptr, record);
}

test "record format includes fields and correlation metadata" {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const outer: FieldList = .{ .fields = &.{.string("user", "ada")} };
    const inner: FieldList = .{ .fields = &.{.uint("shard", 2)}, .parent = &outer };
    const record: Record = .{
        .level = .info,
        .message = "done",
        .bound_fields = &inner,
        .fields = &.{ .int("n", -3), .boolean("ok", true) },
        .request_id = 0xabc,
        .trace_context = .{ .trace_id = @splat(0x11), .span_id = @splat(0x22) },
        .truncated = false,
    };
    try w.print("{f}", .{record});
    try std.testing.expectEqualStrings(
        "done user=\"ada\" shard=2 n=-3 ok=true request_id=00000000000000000000000000000abc" ++
            " trace_id=11111111111111111111111111111111 span_id=2222222222222222",
        w.buffered(),
    );
}

test "std_log adapter follows std.log level filtering" {
    try std.testing.expectEqual(std.log.logEnabled(.debug, .context), std_log.enabled(.debug));
    try std.testing.expectEqual(std.log.logEnabled(.err, .context), std_log.enabled(.err));
    // Below the test runner's threshold, so this exercises the bridge without output.
    std_log.write(&.{
        .level = .debug,
        .message = "bridge",
        .bound_fields = null,
        .fields = &.{.uint("n", 1)},
        .request_id = null,
        .trace_context = null,
        .truncated = false,
    });
}
