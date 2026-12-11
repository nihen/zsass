//! Per-compilation resource limits and the counters charged against them.
//!
//! One `ResourceBudget` covers a whole compilation: the entry stylesheet,
//! every module it loads, `meta.load-css()` children, and output. Callers
//! pass a pointer to it explicitly; there is no global or thread-local copy,
//! so a child module or VM cannot start from fresh counters.

const std = @import("std");
const file_access_mod = @import("../resolve/file_access.zig");

pub const default_max_source_bytes: usize = 128 * 1024 * 1024;
pub const default_max_syntax_depth: u32 = 1024;
pub const default_max_vm_steps: u64 = 500_000_000;
pub const default_max_selector_candidates: usize = 200_000;
pub const default_max_ir_nodes: usize = 5_000_000;
pub const default_max_output_bytes: usize = 128 * 1024 * 1024;
pub const default_stack_bytes: usize = 4 * 1024 * 1024;
pub const default_max_memory_bytes: usize = 2 * 1024 * 1024 * 1024;

/// Caller-tunable limits. The defaults are finite so that compiling
/// untrusted input fails with a diagnostic instead of exhausting the
/// process; `unlimited()` restores the unbounded behavior for trusted input.
pub const CompileLimits = struct {
    /// Bytes of a single stylesheet source (the entry or a loaded module).
    max_source_bytes: usize = default_max_source_bytes,
    /// Nesting of syntax: blocks, parentheses, brackets, interpolation,
    /// unary operators, and chains of binary operators.
    max_syntax_depth: u32 = default_max_syntax_depth,
    /// VM instructions executed by the whole compilation.
    max_vm_steps: u64 = default_max_vm_steps,
    /// Selectors held at once while extending: the extenders every live
    /// `@extend` engine has registered, plus the candidates of the selector
    /// being extended, intermediates included. Each selector counts once per
    /// compound and combinator.
    max_selector_candidates: usize = default_max_selector_candidates,
    /// Rule, declaration, and other output nodes the VM emits.
    max_ir_nodes: usize = default_max_ir_nodes,
    /// Bytes of generated CSS.
    max_output_bytes: usize = default_max_output_bytes,
    /// Bytes the compilation holds at once through the allocator it was
    /// given. Caches shared by `compileFiles` entries are not counted.
    max_memory_bytes: usize = default_max_memory_bytes,
    /// Native stack the compiler may use below the frame that calls it,
    /// for recursion over values and selectors built at run time. The
    /// calling thread needs this much stack and some more to spare; lower
    /// it, and `max_syntax_depth`, on a thread with a small stack.
    stack_bytes: usize = default_stack_bytes,

    /// No limit on work or output. Recursion stays bound to `stack_bytes`
    /// of native stack, so very deep input still fails instead of crashing.
    pub fn unlimited() CompileLimits {
        return .{
            .max_source_bytes = std.math.maxInt(usize),
            .max_syntax_depth = std.math.maxInt(u32),
            .max_vm_steps = std.math.maxInt(u64),
            .max_selector_candidates = std.math.maxInt(usize),
            .max_ir_nodes = std.math.maxInt(usize),
            .max_output_bytes = std.math.maxInt(usize),
            .max_memory_bytes = std.math.maxInt(usize),
            .stack_bytes = default_stack_bytes,
        };
    }
};

/// Returns true when the caller wants compilation to stop.
pub const CancellationCheck = *const fn (ctx: ?*anyopaque) bool;

pub const LimitError = error{
    SourceSizeLimit,
    SyntaxNestingLimit,
    /// Values or selectors nested deeper than the native stack allows.
    NestingLimit,
    ExecutionLimit,
    SelectorExpansionLimit,
    IrNodeLimit,
    OutputSizeLimit,
    MemoryLimit,
    CompilationCancelled,
    /// The file import policy refused every candidate for a URL.
    FileImportDenied,
};

/// True for an error that a resource limit, cancellation, or the file import
/// policy raised. Code that
/// converts errors into a generic failure must pass these through unchanged.
pub fn isLimitError(err: anyerror) bool {
    return switch (err) {
        error.SourceSizeLimit,
        error.SyntaxNestingLimit,
        error.NestingLimit,
        error.ExecutionLimit,
        error.SelectorExpansionLimit,
        error.IrNodeLimit,
        error.OutputSizeLimit,
        error.MemoryLimit,
        error.CompilationCancelled,
        error.FileImportDenied,
        => true,
        else => false,
    };
}

pub const source_size_message = "Source size limit exceeded.";
pub const syntax_nesting_message = "Syntax nesting limit exceeded.";
pub const nesting_message = "Nesting limit exceeded.";
pub const execution_message = "Execution step limit exceeded.";
pub const selector_expansion_message = "Selector expansion limit exceeded.";
pub const ir_node_message = "Generated output node limit exceeded.";
pub const output_size_message = "Output size limit exceeded.";
pub const memory_message = "Memory limit exceeded.";
pub const cancelled_message = "Compilation cancelled.";
pub const file_import_denied_message = "This file is not allowed to be loaded.";

/// User-facing message for a limit error, or null for any other error.
pub fn limitMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.SourceSizeLimit => source_size_message,
        error.SyntaxNestingLimit => syntax_nesting_message,
        error.NestingLimit => nesting_message,
        error.ExecutionLimit => execution_message,
        error.SelectorExpansionLimit => selector_expansion_message,
        error.IrNodeLimit => ir_node_message,
        error.OutputSizeLimit => output_size_message,
        error.MemoryLimit => memory_message,
        error.CompilationCancelled => cancelled_message,
        error.FileImportDenied => file_import_denied_message,
        else => null,
    };
}

/// Stable diagnostic code for a limit error, or null for any other error.
pub fn limitCode(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.SourceSizeLimit => "ZSASS_LIMIT_SOURCE_BYTES",
        error.SyntaxNestingLimit => "ZSASS_LIMIT_SYNTAX_DEPTH",
        error.NestingLimit => "ZSASS_LIMIT_NESTING_DEPTH",
        error.ExecutionLimit => "ZSASS_LIMIT_VM_STEPS",
        error.SelectorExpansionLimit => "ZSASS_LIMIT_SELECTOR_CANDIDATES",
        error.IrNodeLimit => "ZSASS_LIMIT_IR_NODES",
        error.OutputSizeLimit => "ZSASS_LIMIT_OUTPUT_BYTES",
        error.MemoryLimit => "ZSASS_LIMIT_MEMORY_BYTES",
        error.CompilationCancelled => "ZSASS_CANCELLED",
        error.FileImportDenied => "ZSASS_IMPORT_DENIED",
        else => null,
    };
}

/// Instructions between two calls of the cancellation callback.
pub const cancellation_interval: u64 = 1024;

pub const ResourceBudget = struct {
    limits: CompileLimits = .{},
    cancellation_check: ?CancellationCheck = null,
    cancellation_ctx: ?*anyopaque = null,
    /// The stylesheets the compilation may read; null leaves them open.
    file_access: ?*const file_access_mod.FileAccess = null,

    vm_steps: u64 = 0,
    selector_candidates: usize = 0,
    ir_nodes: usize = 0,
    output_bytes: usize = 0,
    /// Bytes held through every `LimitedAllocator` of this compilation.
    memory_used: usize = 0,
    memory_peak: usize = 0,
    /// Steps left before `chargeVmStep` next takes its slow path. Kept here
    /// so that the hot path is a single compare and decrement.
    vm_fuel: u64 = 0,
    /// The first limit that failed. An entry point reports it even when code
    /// between the failure and the entry point replaced the error.
    exceeded: ?LimitError = null,

    pub fn init(limits: CompileLimits, cancellation_check: ?CancellationCheck, cancellation_ctx: ?*anyopaque) ResourceBudget {
        var b: ResourceBudget = .{
            .limits = limits,
            .cancellation_check = cancellation_check,
            .cancellation_ctx = cancellation_ctx,
        };
        b.vm_fuel = b.nextFuel();
        return b;
    }

    fn noteExceeded(self: *ResourceBudget, err: LimitError) void {
        if (self.exceeded == null) self.exceeded = err;
    }

    fn fail(self: *ResourceBudget, err: LimitError) LimitError {
        if (self.exceeded == null) self.exceeded = err;
        return err;
    }

    /// The error to report for `err`: the recorded limit when one failed.
    pub fn mapError(self: *const ResourceBudget, err: anyerror) anyerror {
        if (isLimitError(err)) return err;
        if (self.exceeded) |e| return e;
        return err;
    }

    pub fn checkSourceBytes(self: *ResourceBudget, len: usize) LimitError!void {
        if (len > self.limits.max_source_bytes) return self.fail(error.SourceSizeLimit);
    }

    pub fn checkCancelled(self: *ResourceBudget) LimitError!void {
        if (self.cancellation_check) |check| {
            if (check(self.cancellation_ctx)) return self.fail(error.CompilationCancelled);
        }
    }

    /// Charge one VM instruction. The common case only decrements `vm_fuel`;
    /// the slow path settles the count, checks the limit, and polls
    /// cancellation, so the limit is exact and the callback runs at most once
    /// per `cancellation_interval` instructions.
    pub inline fn chargeVmStep(self: *ResourceBudget) LimitError!void {
        if (self.vm_fuel != 0) {
            self.vm_fuel -= 1;
            return;
        }
        return self.refuelVm();
    }

    /// Charge work that costs about one instruction per unit, such as
    /// comparing two values, done inside a single instruction.
    pub fn chargeVmSteps(self: *ResourceBudget, n: u64) LimitError!void {
        var left = n;
        while (left > 0) {
            if (self.vm_fuel >= left) {
                self.vm_fuel -= left;
                return;
            }
            left -= self.vm_fuel;
            self.vm_fuel = 0;
            // Consumes one step of a new slice.
            try self.refuelVm();
            left -= 1;
        }
    }

    fn refuelVm(self: *ResourceBudget) LimitError!void {
        @branchHint(.cold);
        // `vm_steps` counts instructions already granted by earlier fuel.
        if (self.vm_steps >= self.limits.max_vm_steps) return self.fail(error.ExecutionLimit);
        try self.checkCancelled();
        // This call consumes one step of the new slice.
        self.vm_fuel = self.nextFuel() - 1;
    }

    /// Grant the next slice of steps and account for it in `vm_steps`.
    fn nextFuel(self: *ResourceBudget) u64 {
        const remaining = self.limits.max_vm_steps -| self.vm_steps;
        const slice = @min(remaining, cancellation_interval);
        self.vm_steps += slice;
        return slice;
    }

    pub fn fileAccess(budget: ?*const ResourceBudget) ?*const file_access_mod.FileAccess {
        const b = budget orelse return null;
        return b.file_access;
    }

    /// Instructions executed so far.
    pub fn vmStepsUsed(self: *const ResourceBudget) u64 {
        return self.vm_steps - self.vm_fuel;
    }

    /// Give back selector candidates whose selectors are freed again.
    pub fn releaseSelectorCandidates(self: *ResourceBudget, n: usize) void {
        self.selector_candidates -|= n;
    }

    pub fn chargeSelectorCandidates(self: *ResourceBudget, n: usize) LimitError!void {
        try self.ensureSelectorCandidates(n);
        try self.chargeVmSteps(n);
        self.selector_candidates += n;
    }

    /// Fail when `n` more candidates would not fit, without charging them.
    pub fn ensureSelectorCandidates(self: *ResourceBudget, n: usize) LimitError!void {
        const total = std.math.add(usize, self.selector_candidates, n) catch return self.fail(error.SelectorExpansionLimit);
        if (total > self.limits.max_selector_candidates) return self.fail(error.SelectorExpansionLimit);
    }

    pub fn chargeIrNodes(self: *ResourceBudget, n: usize) LimitError!void {
        const total = std.math.add(usize, self.ir_nodes, n) catch return self.fail(error.IrNodeLimit);
        if (total > self.limits.max_ir_nodes) return self.fail(error.IrNodeLimit);
        self.ir_nodes = total;
    }

    pub fn chargeOutputBytes(self: *ResourceBudget, n: usize) LimitError!void {
        const total = std.math.add(usize, self.output_bytes, n) catch return self.fail(error.OutputSizeLimit);
        if (total > self.limits.max_output_bytes) return self.fail(error.OutputSizeLimit);
        self.output_bytes = total;
    }
};

/// Allocator that refuses an allocation once the budget's memory limit would
/// be exceeded, and records the refusal in the budget. One compilation uses
/// it from one thread at a time.
pub const LimitedAllocator = struct {
    budget: *ResourceBudget,
    child: std.mem.Allocator,
    /// Count what is freed or shrunk as still held. Use it when `child` is an
    /// arena, which keeps freed memory until it is reset.
    monotonic: bool = false,

    pub fn init(budget: *ResourceBudget, child: std.mem.Allocator) LimitedAllocator {
        return .{ .budget = budget, .child = child };
    }

    /// For a `child` that does not give freed memory back, such as an arena.
    pub fn initOverArena(budget: *ResourceBudget, child: std.mem.Allocator) LimitedAllocator {
        return .{ .budget = budget, .child = child, .monotonic = true };
    }

    fn release(self: *LimitedAllocator, n: usize) void {
        if (!self.monotonic) self.budget.memory_used -|= n;
    }

    pub fn allocator(self: *LimitedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn reserve(self: *LimitedAllocator, n: usize) bool {
        const b = self.budget;
        const total = std.math.add(usize, b.memory_used, n) catch {
            self.budget.noteExceeded(error.MemoryLimit);
            return false;
        };
        if (total > self.budget.limits.max_memory_bytes) {
            self.budget.noteExceeded(error.MemoryLimit);
            return false;
        }
        b.memory_used = total;
        if (total > b.memory_peak) b.memory_peak = total;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (!self.reserve(len)) return null;
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse {
            self.budget.memory_used -|= len;
            return null;
        };
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.reserve(new_len - memory.len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) {
            if (new_len > memory.len) self.budget.memory_used -|= new_len - memory.len;
            return false;
        }
        if (new_len < memory.len) self.release(memory.len - new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.reserve(new_len - memory.len)) return null;
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse {
            if (new_len > memory.len) self.budget.memory_used -|= new_len - memory.len;
            return null;
        };
        if (new_len < memory.len) self.release(memory.len - new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        self.release(memory.len);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Thread-safe allocator for state that several compilations share, such as
/// the caches of `compileFiles`. It refuses an allocation that would take
/// what it holds past `limit` and remembers that it did.
pub const SharedLimitedAllocator = struct {
    child: std.mem.Allocator,
    limit: usize,
    used: std.atomic.Value(usize) = .init(0),
    exceeded: std.atomic.Value(bool) = .init(false),

    pub fn init(child: std.mem.Allocator, limit: usize) SharedLimitedAllocator {
        return .{ .child = child, .limit = limit };
    }

    pub fn allocator(self: *SharedLimitedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// The error to report for `err`: `error.MemoryLimit` when the shared
    /// state ran out of its allowance.
    pub fn mapError(self: *const SharedLimitedAllocator, err: anyerror) anyerror {
        if (err == error.OutOfMemory and self.exceeded.load(.acquire)) return error.MemoryLimit;
        return err;
    }

    fn reserve(self: *SharedLimitedAllocator, n: usize) bool {
        if (self.tryReserve(n)) return true;
        self.exceeded.store(true, .release);
        return false;
    }

    /// `reserve` that does not count a refusal as exceeding the limit.
    fn tryReserve(self: *SharedLimitedAllocator, n: usize) bool {
        var cur = self.used.load(.monotonic);
        while (true) {
            const total = std.math.add(usize, cur, n) catch return false;
            if (total > self.limit) return false;
            cur = self.used.cmpxchgWeak(cur, total, .monotonic, .monotonic) orelse return true;
        }
    }

    fn release(self: *SharedLimitedAllocator, n: usize) void {
        _ = self.used.fetchSub(n, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SharedLimitedAllocator = @ptrCast(@alignCast(ctx));
        if (!self.reserve(len)) return null;
        return self.child.rawAlloc(len, alignment, ret_addr) orelse {
            self.release(len);
            return null;
        };
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SharedLimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.reserve(new_len - memory.len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) {
            if (new_len > memory.len) self.release(new_len - memory.len);
            return false;
        }
        if (new_len < memory.len) self.release(memory.len - new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *SharedLimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.reserve(new_len - memory.len)) return null;
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse {
            if (new_len > memory.len) self.release(new_len - memory.len);
            return null;
        };
        if (new_len < memory.len) self.release(memory.len - new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SharedLimitedAllocator = @ptrCast(@alignCast(ctx));
        self.release(memory.len);
        self.child.rawFree(memory, alignment, ret_addr);
    }

    /// A view of `shared` for one thread. It takes the allowance from
    /// `shared` in chunks, so the threads do not contend on its counter
    /// for every allocation. Call `deinit` to give back what it holds.
    pub const Local = struct {
        shared: *SharedLimitedAllocator,
        credit: usize = 0,
        chunk: usize,

        pub fn init(shared: *SharedLimitedAllocator) Local {
            return .{ .shared = shared, .chunk = @min(256 * 1024, shared.limit / 64) };
        }

        pub fn deinit(self: *Local) void {
            self.shared.release(self.credit);
            self.credit = 0;
        }

        pub fn allocator(self: *Local) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = localAlloc, .resize = localResize, .remap = localRemap, .free = localFree } };
        }

        fn take(self: *Local, n: usize) bool {
            if (n <= self.credit) {
                self.credit -= n;
                return true;
            }
            const want = std.math.add(usize, n - self.credit, self.chunk) catch n - self.credit;
            // Asking for a chunk more than is needed is no refusal.
            if (self.shared.tryReserve(want)) {
                // `credit` can exceed `chunk` after a `give`, so `want - n`
                // alone may be negative.
                self.credit = want - (n - self.credit);
                return true;
            }
            // Near the limit: take no more than is needed.
            if (!self.shared.reserve(n - self.credit)) return false;
            self.credit = 0;
            return true;
        }

        fn give(self: *Local, n: usize) void {
            self.credit += n;
            if (self.credit > 2 * self.chunk) {
                self.shared.release(self.credit - self.chunk);
                self.credit = self.chunk;
            }
        }

        fn localAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *Local = @ptrCast(@alignCast(ctx));
            if (!self.take(len)) return null;
            return self.shared.child.rawAlloc(len, alignment, ret_addr) orelse {
                self.give(len);
                return null;
            };
        }

        fn localResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *Local = @ptrCast(@alignCast(ctx));
            if (new_len > memory.len and !self.take(new_len - memory.len)) return false;
            if (!self.shared.child.rawResize(memory, alignment, new_len, ret_addr)) {
                if (new_len > memory.len) self.give(new_len - memory.len);
                return false;
            }
            if (new_len < memory.len) self.give(memory.len - new_len);
            return true;
        }

        fn localRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *Local = @ptrCast(@alignCast(ctx));
            if (new_len > memory.len and !self.take(new_len - memory.len)) return null;
            const ptr = self.shared.child.rawRemap(memory, alignment, new_len, ret_addr) orelse {
                if (new_len > memory.len) self.give(new_len - memory.len);
                return null;
            };
            if (new_len < memory.len) self.give(memory.len - new_len);
            return ptr;
        }

        fn localFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *Local = @ptrCast(@alignCast(ctx));
            self.give(memory.len);
            self.shared.child.rawFree(memory, alignment, ret_addr);
        }
    };
};

/// Forwards bytes to `child` and fails with `error.WriteFailed` once the
/// budget's output limit would be exceeded; `limit_hit` tells the caller
/// that the failure came from the limit rather than from `child`.
pub const LimitedWriter = struct {
    budget: *ResourceBudget,
    child: *std.Io.Writer,
    limit_hit: bool = false,
    interface: std.Io.Writer,

    pub fn init(budget: *ResourceBudget, child: *std.Io.Writer, buffer: []u8) LimitedWriter {
        return .{
            .budget = budget,
            .child = child,
            .interface = .{
                .vtable = &.{ .drain = drain, .flush = flush },
                .buffer = buffer,
            },
        };
    }

    fn forward(self: *LimitedWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        self.budget.chargeOutputBytes(bytes.len) catch {
            self.limit_hit = true;
            return error.WriteFailed;
        };
        try self.child.writeAll(bytes);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *LimitedWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.forward(w.buffered());
        w.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.forward(bytes);
            written += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.forward(pattern);
            written += pattern.len;
        }
        return written;
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *LimitedWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.forward(w.buffered());
        w.end = 0;
        try self.child.flush();
    }

    /// Map a write failure to the limit error when the limit caused it.
    pub fn mapError(self: *const LimitedWriter, err: anyerror) anyerror {
        if (self.limit_hit) return error.OutputSizeLimit;
        return err;
    }
};

test "vm steps stop exactly at the limit" {
    var b = ResourceBudget.init(.{ .max_vm_steps = 2500 }, null, null);
    var n: u64 = 0;
    while (true) {
        b.chargeVmStep() catch |err| {
            try std.testing.expectEqual(error.ExecutionLimit, err);
            break;
        };
        n += 1;
    }
    try std.testing.expectEqual(@as(u64, 2500), n);
    try std.testing.expectEqual(@as(u64, 2500), b.vmStepsUsed());
}

test "vm steps with a zero limit fail on the first instruction" {
    var b = ResourceBudget.init(.{ .max_vm_steps = 0 }, null, null);
    try std.testing.expectError(error.ExecutionLimit, b.chargeVmStep());
}

test "unlimited vm steps do not overflow the counter" {
    var b = ResourceBudget.init(CompileLimits.unlimited(), null, null);
    for (0..5000) |_| try b.chargeVmStep();
    try std.testing.expectEqual(@as(u64, 5000), b.vmStepsUsed());
}

test "cancellation is polled between fuel slices" {
    const Ctx = struct {
        calls: usize = 0,
        cancel_after: usize,
        fn check(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            return self.calls > self.cancel_after;
        }
    };
    var ctx: Ctx = .{ .cancel_after = 2 };
    var b = ResourceBudget.init(.{}, Ctx.check, &ctx);
    var n: u64 = 0;
    while (true) {
        b.chargeVmStep() catch |err| {
            try std.testing.expectEqual(error.CompilationCancelled, err);
            break;
        };
        n += 1;
    }
    try std.testing.expectEqual(@as(u64, 3 * cancellation_interval), n);
}

test "counters reject the charge that crosses the limit" {
    var b = ResourceBudget.init(.{ .max_selector_candidates = 10, .max_ir_nodes = 3, .max_output_bytes = 4 }, null, null);
    try b.chargeSelectorCandidates(10);
    try std.testing.expectError(error.SelectorExpansionLimit, b.chargeSelectorCandidates(1));
    try std.testing.expectError(error.SelectorExpansionLimit, b.ensureSelectorCandidates(std.math.maxInt(usize)));
    try b.chargeIrNodes(3);
    try std.testing.expectError(error.IrNodeLimit, b.chargeIrNodes(1));
    try b.chargeOutputBytes(4);
    try std.testing.expectError(error.OutputSizeLimit, b.chargeOutputBytes(1));
}

test "limited writer stops at the output limit" {
    var b = ResourceBudget.init(.{ .max_output_bytes = 8 }, null, null);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var buf: [4]u8 = undefined;
    var lw = LimitedWriter.init(&b, &out.writer, &buf);
    try lw.interface.writeAll("12345678");
    try lw.interface.flush();
    try std.testing.expectEqualStrings("12345678", out.written());
    try lw.interface.writeAll("9");
    try std.testing.expectError(error.WriteFailed, lw.interface.flush());
    try std.testing.expectEqual(@as(?LimitError, error.OutputSizeLimit), b.exceeded);
    try std.testing.expect(lw.limit_hit);
    try std.testing.expectEqual(error.OutputSizeLimit, lw.mapError(error.WriteFailed));
}

test "limited allocator refuses what would exceed the limit" {
    var b = ResourceBudget.init(.{ .max_memory_bytes = 1024 }, null, null);
    var la = LimitedAllocator.init(&b, std.testing.allocator);
    const a = la.allocator();
    const first = try a.alloc(u8, 1000);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 100));
    try std.testing.expectEqual(@as(?LimitError, error.MemoryLimit), b.exceeded);
    a.free(first);
    const again = try a.alloc(u8, 1000);
    a.free(again);
    try std.testing.expectEqual(@as(usize, 0), b.memory_used);
    try std.testing.expectEqual(error.MemoryLimit, b.mapError(error.OutOfMemory));
}

test "limited allocator over an arena keeps counting what the arena keeps" {
    var b = ResourceBudget.init(.{ .max_memory_bytes = 1024 }, null, null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var la = LimitedAllocator.initOverArena(&b, arena.allocator());
    const a = la.allocator();
    const first = try a.alloc(u8, 600);
    a.free(first);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 600));
    try std.testing.expectEqual(@as(?LimitError, error.MemoryLimit), b.exceeded);
}

test "shared limited allocator refuses past its limit" {
    var sla = SharedLimitedAllocator.init(std.testing.allocator, 1024);
    const a = sla.allocator();
    const first = try a.alloc(u8, 1000);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 100));
    try std.testing.expectEqual(error.MemoryLimit, sla.mapError(error.OutOfMemory));
    a.free(first);
    try std.testing.expectEqual(@as(usize, 0), sla.used.load(.monotonic));
}

test "bulk vm steps stop at the limit like single ones" {
    var b = ResourceBudget.init(.{ .max_vm_steps = 2500 }, null, null);
    try b.chargeVmSteps(2000);
    try b.chargeVmSteps(500);
    try std.testing.expectEqual(@as(u64, 2500), b.vmStepsUsed());
    try std.testing.expectError(error.ExecutionLimit, b.chargeVmSteps(1));
}

test "released selector candidates still consume cumulative execution fuel" {
    var b = ResourceBudget.init(.{ .max_vm_steps = 100, .max_selector_candidates = 20 }, null, null);
    for (0..10) |_| {
        try b.chargeSelectorCandidates(10);
        b.releaseSelectorCandidates(10);
    }
    try std.testing.expectError(error.ExecutionLimit, b.chargeSelectorCandidates(1));
}

test "SharedLimitedAllocator.Local keeps the shared limit" {
    var sla = SharedLimitedAllocator.init(std.testing.allocator, 64 * 1024);
    var local = SharedLimitedAllocator.Local.init(&sla);
    const a = local.allocator();
    const first = try a.alloc(u8, 60 * 1024);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 8 * 1024));
    try std.testing.expect(sla.mapError(error.OutOfMemory) == error.MemoryLimit);
    a.free(first);
    const again = try a.alloc(u8, 60 * 1024);
    a.free(again);
    local.deinit();
    try std.testing.expectEqual(@as(usize, 0), sla.used.load(.monotonic));
}

test "SharedLimitedAllocator.Local takes more after holding more than a chunk" {
    var sla = SharedLimitedAllocator.init(std.testing.allocator, 64 * 1024);
    var local = SharedLimitedAllocator.Local.init(&sla);
    const a = local.allocator();
    // The chunk is 1 KiB here; freeing leaves more credit than that.
    const small = try a.alloc(u8, 100);
    a.free(small);
    const large = try a.alloc(u8, 2000);
    a.free(large);
    local.deinit();
    try std.testing.expectEqual(@as(usize, 0), sla.used.load(.monotonic));
}

test "SharedLimitedAllocator.Local near the limit takes what it needs without marking it exceeded" {
    var sla = SharedLimitedAllocator.init(std.testing.allocator, 64 * 1024);
    var local = SharedLimitedAllocator.Local.init(&sla);
    const a = local.allocator();
    // Leaves less than a chunk more than the next allocation needs.
    const first = try a.alloc(u8, 62 * 1024);
    const second = try a.alloc(u8, 2 * 1024);
    try std.testing.expect(!sla.exceeded.load(.monotonic));
    a.free(second);
    a.free(first);
    local.deinit();
}
