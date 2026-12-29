//! W3C Baggage (`baggage` header): application key/value pairs propagated
//! across services. Validated by `parse`, then borrowed unchanged; values stay
//! percent-encoded (decode a copy with `std.Uri.percentDecodeInPlace`).

const std = @import("std");
const Io = std.Io;

const Baggage = @This();

/// The validated header value, borrowed from the caller.
value: []const u8,

/// Longer header values are rejected. W3C requires propagating at least this
/// many bytes.
pub const max_len = 8192;

/// Any malformed `baggage` value.
pub const ParseError = error{InvalidBaggage};

/// One list member, borrowed from the header value.
pub const Member = struct {
    key: []const u8,
    /// Percent-encoded.
    value: []const u8,
    /// The raw `;`-separated properties, empty when there are none.
    properties: []const u8,
};

/// Validates a `baggage` header value: one or more comma-separated
/// `key=value` members with optional `;` properties and optional whitespace,
/// at most `max_len` bytes.
pub fn parse(text: []const u8) ParseError!Baggage {
    if (text.len == 0 or text.len > max_len) return error.InvalidBaggage;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |raw| _ = try parseMember(raw);
    return .{ .value = text };
}

/// Iterates the members in header order.
pub fn iterator(b: Baggage) Iterator {
    return .{ .inner = std.mem.splitScalar(u8, b.value, ',') };
}

/// The percent-encoded value of the first member named `key`, if present.
pub fn get(b: Baggage, key: []const u8) ?[]const u8 {
    var it = b.iterator();
    while (it.next()) |member| if (std.mem.eql(u8, member.key, key)) return member.value;
    return null;
}

/// Writes the header value unchanged.
pub fn format(b: Baggage, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(b.value);
}

pub const Iterator = struct {
    inner: std.mem.SplitIterator(u8, .scalar),

    pub fn next(it: *Iterator) ?Member {
        const raw = it.inner.next() orelse return null;
        // Validated by `parse`.
        return parseMember(raw) catch unreachable;
    }
};

const ows = " \t";

fn parseMember(raw: []const u8) ParseError!Member {
    const semi = std.mem.indexOfScalar(u8, raw, ';');
    const pair = raw[0 .. semi orelse raw.len];
    const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidBaggage;
    const key = std.mem.trim(u8, pair[0..eq], ows);
    const value = std.mem.trim(u8, pair[eq + 1 ..], ows);
    if (!validKey(key) or !validValue(value)) return error.InvalidBaggage;
    const properties = if (semi) |s| raw[s + 1 ..] else "";
    if (semi != null) {
        var props = std.mem.splitScalar(u8, properties, ';');
        while (props.next()) |p| if (!validProperty(p)) return error.InvalidBaggage;
    }
    return .{ .key = key, .value = value, .properties = std.mem.trim(u8, properties, ows) };
}

/// `key` or `key=value`, with optional whitespace.
fn validProperty(raw: []const u8) bool {
    const property = std.mem.trim(u8, raw, ows);
    const eq = std.mem.indexOfScalar(u8, property, '=') orelse return validKey(property);
    return validKey(std.mem.trim(u8, property[0..eq], ows)) and validValue(std.mem.trim(u8, property[eq + 1 ..], ows));
}

/// An RFC 7230 token.
fn validKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
        else => return false,
    };
    return true;
}

/// `baggage-octet`s: printable ASCII except space, `"`, `,`, `;` and `\`.
fn validValue(value: []const u8) bool {
    for (value) |c| switch (c) {
        0x21, 0x23...0x2b, 0x2d...0x3a, 0x3c...0x5b, 0x5d...0x7e => {},
        else => return false,
    };
    return true;
}

const testing = std.testing;

test "parse accepts members, properties and whitespace; get returns encoded values" {
    const b = try parse("userId = alice , serverNode=DF%2028;ttl=60;internal, isProduction=false");
    try testing.expectEqualStrings("alice", b.get("userId").?);
    try testing.expectEqualStrings("DF%2028", b.get("serverNode").?);
    try testing.expectEqualStrings("false", b.get("isProduction").?);
    try testing.expectEqual(null, b.get("missing"));

    var it = b.iterator();
    _ = it.next().?;
    const node = it.next().?;
    try testing.expectEqualStrings("ttl=60;internal", node.properties);
    try testing.expectEqualStrings("", it.next().?.properties);
    try testing.expectEqual(null, it.next());

    var buf: [7]u8 = "DF%2028".*;
    try testing.expectEqualStrings("DF 28", std.Uri.percentDecodeInPlace(&buf));
}

test "parse rejects malformed baggage" {
    const too_long: [max_len + 1]u8 = @splat('a');
    const bad = [_][]const u8{
        "",
        "noequals",
        "=value", // empty key
        "a b=1", // space in key
        "k=\"quoted\"", // '"' in value
        "k=back\\slash",
        "a=1,,b=2", // empty member
        "a=1;", // empty property
        "a=1;p q", // invalid property key
        &too_long,
    };
    for (bad) |text| try testing.expectError(error.InvalidBaggage, parse(text));
}
