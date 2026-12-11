//! An arena for one thread.
//!
//! `std.heap.ArenaAllocator` may be shared between threads, so every
//! allocation it serves is an atomic update or two. An arena that a single
//! worker owns needs none of that: this one moves a pointer.
//!
//! Memory is only given back by `reset` and `deinit`, except that the newest
//! allocation can be grown, shrunk or freed in place.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const BumpArena = struct {
    child: Allocator,
    /// The chunks in the order they were filled; `current` is the last one,
    /// which is being filled.
    first: ?*Chunk = null,
    current: ?*Chunk = null,
    /// Where the next allocation starts, and where `current` ends.
    next: usize = 0,
    end: usize = 0,

    const Chunk = struct {
        next: ?*Chunk,
        /// Bytes of the whole chunk, this header included.
        len: usize,

        fn bytes(chunk: *Chunk) []align(@alignOf(Chunk)) u8 {
            return @as([*]align(@alignOf(Chunk)) u8, @ptrCast(chunk))[0..chunk.len];
        }

        fn dataStart(chunk: *Chunk) usize {
            return @intFromPtr(chunk) + @sizeOf(Chunk);
        }

        fn dataEnd(chunk: *Chunk) usize {
            return @intFromPtr(chunk) + chunk.len;
        }
    };

    const min_chunk_len = 4096;

    pub fn init(child: Allocator) BumpArena {
        return .{ .child = child };
    }

    pub fn deinit(arena: *BumpArena) void {
        arena.freeChunksFrom(arena.first);
        arena.* = .{ .child = arena.child };
    }

    pub fn allocator(arena: *BumpArena) Allocator {
        return .{ .ptr = arena, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Bytes the chunks can hold.
    pub fn queryCapacity(arena: *const BumpArena) usize {
        var total: usize = 0;
        var it = arena.first;
        while (it) |chunk| : (it = chunk.next) total += chunk.len - @sizeOf(Chunk);
        return total;
    }

    /// Forget every allocation and keep the memory for the next ones. Several
    /// chunks are replaced by one that holds as much as all of them, so that
    /// after the largest use no chunk is asked for again.
    pub fn reset(arena: *BumpArena) void {
        const first = arena.first orelse return;
        if (first.next != null) {
            const total = arena.queryCapacity();
            arena.freeChunksFrom(first);
            arena.first = null;
            arena.current = null;
            arena.next = 0;
            arena.end = 0;
            // Without it the arena starts empty, as a new one does.
            const chunk = arena.createChunk(total) orelse return;
            arena.first = chunk;
        }
        arena.enter(arena.first.?);
    }

    fn freeChunksFrom(arena: *BumpArena, start: ?*Chunk) void {
        var it = start;
        while (it) |chunk| {
            it = chunk.next;
            arena.child.rawFree(chunk.bytes(), .of(Chunk), @returnAddress());
        }
    }

    fn createChunk(arena: *BumpArena, data_len: usize) ?*Chunk {
        const len = std.math.add(usize, data_len, @sizeOf(Chunk)) catch return null;
        const ptr = arena.child.rawAlloc(len, .of(Chunk), @returnAddress()) orelse return null;
        const chunk: *Chunk = @ptrCast(@alignCast(ptr));
        chunk.* = .{ .next = null, .len = len };
        return chunk;
    }

    fn enter(arena: *BumpArena, chunk: *Chunk) void {
        arena.current = chunk;
        arena.next = chunk.dataStart();
        arena.end = chunk.dataEnd();
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const arena: *BumpArena = @ptrCast(@alignCast(ctx));
        const start = alignment.forward(arena.next);
        if (start <= arena.end and len <= arena.end - start) {
            arena.next = start + len;
            return @ptrFromInt(start);
        }
        return arena.allocSlow(len, alignment);
    }

    /// A new chunk after the current one, which is the last. Each is half
    /// again as large as all the chunks so far, so their number stays small.
    fn allocSlow(arena: *BumpArena, len: usize, alignment: Alignment) ?[*]u8 {
        @branchHint(.cold);
        const padded = std.math.add(usize, len, alignment.toByteUnits()) catch return null;
        const wanted = @max(padded, min_chunk_len, arena.queryCapacity() / 2);
        const chunk = arena.createChunk(wanted) orelse arena.createChunk(padded) orelse return null;
        if (arena.current) |current| current.next = chunk else arena.first = chunk;
        arena.enter(chunk);
        const start = alignment.forward(arena.next);
        arena.next = start + len;
        return @ptrFromInt(start);
    }

    fn isNewest(arena: *const BumpArena, memory: []u8) bool {
        return @intFromPtr(memory.ptr) + memory.len == arena.next;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        _ = alignment;
        _ = ret_addr;
        const arena: *BumpArena = @ptrCast(@alignCast(ctx));
        if (!arena.isNewest(memory)) return new_len <= memory.len;
        const start = @intFromPtr(memory.ptr);
        if (new_len > arena.end - start) return false;
        arena.next = start + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const arena: *BumpArena = @ptrCast(@alignCast(ctx));
        if (arena.isNewest(memory)) arena.next = @intFromPtr(memory.ptr);
    }
};

test "allocations are aligned, apart, and survive growth of the arena" {
    var arena = BumpArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var slices: [200][]u64 = undefined;
    for (&slices, 0..) |*slice, i| {
        _ = try a.alloc(u8, 1 + i % 7);
        slice.* = try a.alloc(u64, 1 + i * 37);
        @memset(slice.*, i);
    }
    for (slices, 0..) |slice, i| {
        try std.testing.expect(@intFromPtr(slice.ptr) % @alignOf(u64) == 0);
        for (slice) |v| try std.testing.expectEqual(@as(u64, i), v);
    }
}

test "the newest allocation grows, shrinks and is freed in place" {
    var arena = BumpArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const first = try a.alloc(u8, 16);
    var list = try a.alloc(u8, 16);
    try std.testing.expect(a.resize(list, 64));
    list.len = 64;
    try std.testing.expect(!a.resize(first, 32));
    try std.testing.expect(a.resize(first, 8));
    try std.testing.expect(a.resize(list, 4));
    list.len = 4;
    a.free(list);
    const again = try a.alloc(u8, 4);
    try std.testing.expectEqual(list.ptr, again.ptr);
    // Larger than what is left of the chunk.
    try std.testing.expect(!a.resize(again, 1 << 30));
}

test "an array list grows through the arena" {
    var arena = BumpArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var list: std.ArrayList(u32) = .empty;
    var other: std.ArrayList(u32) = .empty;
    for (0..100_000) |i| {
        try list.append(a, @intCast(i));
        if (i % 3 == 0) try other.append(a, @intCast(i));
    }
    for (list.items, 0..) |v, i| try std.testing.expectEqual(@as(u32, @intCast(i)), v);
    for (other.items, 0..) |v, i| try std.testing.expectEqual(@as(u32, @intCast(i * 3)), v);
}

test "reset keeps the memory and asks for no more when the same work repeats" {
    var counting = CountingAllocator{ .child = std.testing.allocator };
    var arena = BumpArena.init(counting.allocator());
    defer arena.deinit();
    const a = arena.allocator();

    for (0..4) |round| {
        const before = counting.allocs;
        for (0..300) |i| _ = try a.alloc(u64, 1 + i * 11);
        // The first round fills several chunks and the second one finds
        // them joined; from then on the arena has what it needs.
        if (round >= 2) try std.testing.expectEqual(before, counting.allocs);
        arena.reset();
    }
    try std.testing.expect(arena.queryCapacity() > 0);
}

test "an allocation too large for the chunk that was kept gets its own" {
    var arena = BumpArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    _ = try a.alloc(u8, 100);
    arena.reset();
    const large = try a.alloc(u8, 4 * BumpArena.min_chunk_len);
    @memset(large, 0xaa);
    const small = try a.alloc(u8, 100);
    @memset(small, 0x55);
    try std.testing.expectEqual(@as(u8, 0xaa), large[large.len - 1]);
}

const CountingAllocator = struct {
    child: Allocator,
    allocs: usize = 0,

    fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = countedAlloc, .resize = countedResize, .remap = countedRemap, .free = countedFree } };
    }

    fn countedAlloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn countedResize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn countedRemap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn countedFree(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};
