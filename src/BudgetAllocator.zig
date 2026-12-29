//! Caps the live bytes obtained through a child allocator. Thread-safe when
//! the child is. Use it to give a scope a memory budget:
//!
//! ```
//! var budget: BudgetAllocator = .init(ctx.allocator, 64 * 1024);
//! var arena: std.heap.ArenaAllocator = .init(budget.allocator());
//! defer arena.deinit();
//! const child = ctx.withTempAllocator(arena.allocator());
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const BudgetAllocator = @This();

child: Allocator,
limit: usize,
used: std.atomic.Value(usize) = .init(0),

/// `limit` is the maximum number of live bytes.
pub fn init(child: Allocator, limit: usize) BudgetAllocator {
    return .{ .child = child, .limit = limit };
}

/// The returned allocator borrows `self`, which must outlive it.
pub fn allocator(self: *BudgetAllocator) Allocator {
    return .{ .ptr = self, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };
}

/// Live bytes currently charged against the budget.
pub fn bytesUsed(self: *const BudgetAllocator) usize {
    return self.used.load(.monotonic);
}

fn reserve(self: *BudgetAllocator, n: usize) bool {
    var current = self.used.load(.monotonic);
    while (true) {
        if (n > self.limit - current) return false;
        current = self.used.cmpxchgWeak(current, current + n, .monotonic, .monotonic) orelse return true;
    }
}

fn release(self: *BudgetAllocator, n: usize) void {
    _ = self.used.fetchSub(n, .monotonic);
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
    if (!self.reserve(len)) return null;
    return self.child.rawAlloc(len, alignment, ret_addr) orelse {
        self.release(len);
        return null;
    };
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
    const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
    if (new_len > memory.len) {
        const grow = new_len - memory.len;
        if (!self.reserve(grow)) return false;
        if (self.child.rawResize(memory, alignment, new_len, ret_addr)) return true;
        self.release(grow);
        return false;
    }
    if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
    self.release(memory.len - new_len);
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
    if (new_len > memory.len) {
        const grow = new_len - memory.len;
        if (!self.reserve(grow)) return null;
        return self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse {
            self.release(grow);
            return null;
        };
    }
    const result = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
    self.release(memory.len - new_len);
    return result;
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
    const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
    self.child.rawFree(memory, alignment, ret_addr);
    self.release(memory.len);
}

const testing = std.testing;

test "allocations beyond the budget fail and freeing restores headroom" {
    var budget: BudgetAllocator = .init(testing.allocator, 100);
    const a = budget.allocator();
    const first = try a.alloc(u8, 60);
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 41));
    try testing.expectEqual(@as(usize, 60), budget.bytesUsed());
    a.free(first);
    try testing.expectEqual(@as(usize, 0), budget.bytesUsed());
    const second = try a.alloc(u8, 100);
    a.free(second);
}

test "growth is charged and shrinking is refunded" {
    var budget: BudgetAllocator = .init(testing.allocator, 64);
    const a = budget.allocator();
    var buf = try a.alloc(u8, 16);
    try testing.expectError(error.OutOfMemory, a.realloc(buf, 65));
    try testing.expectEqual(@as(usize, 16), budget.bytesUsed());
    buf = try a.realloc(buf, 64);
    try testing.expectEqual(@as(usize, 64), budget.bytesUsed());
    buf = try a.realloc(buf, 8);
    try testing.expectEqual(@as(usize, 8), budget.bytesUsed());
    a.free(buf);
    try testing.expectEqual(@as(usize, 0), budget.bytesUsed());
}

test "arena over a budget surfaces OutOfMemory and releases everything on deinit" {
    var budget: BudgetAllocator = .init(testing.allocator, 4096);
    {
        var arena: std.heap.ArenaAllocator = .init(budget.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        _ = try a.alloc(u8, 1024);
        try testing.expectError(error.OutOfMemory, a.alloc(u8, 8192));
    }
    try testing.expectEqual(@as(usize, 0), budget.bytesUsed());
}
