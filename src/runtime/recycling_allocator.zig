//! Reuses what is freed of an allocator that does not take memory back, such
//! as an arena. A compilation gives its memory back in one go at the end, but
//! what it frees on the way must not add up: a loop may load a module, or
//! copy a list, any number of times.
//!
//! A block has the size of its class, so that the length given with `free`
//! tells where it belongs. One thread at a time uses it.

const std = @import("std");

pub const RecyclingAllocator = struct {
    child: std.mem.Allocator,
    free_blocks: [class_count]?*Block = @splat(null),

    const Block = struct { next: ?*Block };
    const Alignment = std.mem.Alignment;

    const block_alignment: Alignment = .@"16";
    /// Up to `fine_limit` a class is a multiple of 16 bytes; above, there are
    /// four between a power of two and the next.
    const fine_limit = 1 << fine_power;
    const fine_power = 10;
    const fine_count = fine_limit / 16;
    const class_count = fine_count + 4 * (@bitSizeOf(usize) - fine_power);

    pub fn init(child: std.mem.Allocator) RecyclingAllocator {
        return .{ .child = child };
    }

    pub fn allocator(self: *RecyclingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    const Class = struct { index: usize, size: usize };

    /// Null for what is not reused: a block of a rare alignment, or one too
    /// large to exist.
    fn classOf(len: usize, alignment: Alignment) ?Class {
        if (alignment.compare(.gt, block_alignment) or len > std.math.maxInt(usize) / 4) return null;
        if (len <= fine_limit) {
            const n = @max(1, (len + 15) / 16);
            return .{ .index = n - 1, .size = n * 16 };
        }
        const power: usize = std.math.log2_int(usize, len - 1);
        const quarter = @as(usize, 1) << @intCast(power - 2);
        const n = (len - 1 - (@as(usize, 1) << @intCast(power))) / quarter;
        return .{
            .index = fine_count + 4 * (power - fine_power) + n,
            .size = (@as(usize, 1) << @intCast(power)) + (n + 1) * quarter,
        };
    }

    fn sameClass(a: usize, b: usize, alignment: Alignment) bool {
        const x = classOf(a, alignment) orelse return a == b;
        const y = classOf(b, alignment) orelse return false;
        return x.index == y.index;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *RecyclingAllocator = @ptrCast(@alignCast(ctx));
        const class = classOf(len, alignment) orelse return self.child.rawAlloc(len, alignment, ret_addr);
        if (self.free_blocks[class.index]) |block| {
            self.free_blocks[class.index] = block.next;
            return @ptrCast(block);
        }
        return self.child.rawAlloc(class.size, block_alignment, ret_addr);
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) bool {
        return sameClass(memory.len, new_len, alignment);
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) ?[*]u8 {
        return if (sameClass(memory.len, new_len, alignment)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *RecyclingAllocator = @ptrCast(@alignCast(ctx));
        const class = classOf(memory.len, alignment) orelse return self.child.rawFree(memory, alignment, ret_addr);
        const block: *Block = @ptrCast(@alignCast(memory.ptr));
        block.next = self.free_blocks[class.index];
        self.free_blocks[class.index] = block;
    }
};

test "recycling allocator: classes are in order and hold their lengths" {
    var last: RecyclingAllocator.Class = RecyclingAllocator.classOf(0, .@"1").?;
    try std.testing.expectEqual(@as(usize, 0), last.index);
    for (1..70_000) |len| {
        const class = RecyclingAllocator.classOf(len, .@"1").?;
        try std.testing.expect(class.size >= len and class.size % 16 == 0);
        try std.testing.expect(class.size <= @max(16, len + len / 4 + 16));
        if (class.index == last.index) {
            try std.testing.expectEqual(last.size, class.size);
        } else {
            try std.testing.expectEqual(last.index + 1, class.index);
            try std.testing.expectEqual(last.size + 1, len);
        }
        last = class;
    }
    try std.testing.expect(RecyclingAllocator.classOf(std.math.maxInt(usize) / 4, .@"1").?.index < RecyclingAllocator.class_count);
    try std.testing.expect(RecyclingAllocator.classOf(std.math.maxInt(usize), .@"1") == null);
}

test "recycling allocator: what is freed is used again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var recycling: RecyclingAllocator = .init(arena.allocator());
    const a = recycling.allocator();
    try std.heap.testAllocator(a);
    try std.heap.testAllocatorAligned(a);
    const first = try a.alloc(u64, 1000);
    a.free(first);
    const held = arena.queryCapacity();
    for (0..1000) |i| {
        const again = try a.alloc(u64, 1000 - i % 20);
        try std.testing.expectEqual(first.ptr, again.ptr);
        a.free(again);
    }
    try std.testing.expectEqual(held, arena.queryCapacity());
}
