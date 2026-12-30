//!Per-worker persistent state for cross-entry resolve/compile artifact reuse.
//!
//!In a multi-entry CLI run, all entries often `@use` the same vendor modules.
//!This corresponds to the increase in wall time, which is mainly caused by re-running fresh resolve+compile.
//!Design details: `.plans/ideal/20260502-cross-entry-resolve-reuse-design.md`
//!
//!Option C adopted: bundle.modules is a sparse array containing all persistent records.
//!However, modules that are not reachable from root are specified by reachable_mask in VM prologue.
//!Skip. byte code/records continues to use global module_id (no renumber required).

const std = @import("std");

const intern_pool_mod = @import("../runtime/intern_pool.zig");
const value_mod = @import("../runtime/value.zig");
const origin_mod = @import("../runtime/origin.zig");
const source_cache_mod = @import("source_cache.zig");
const ast_cache_mod = @import("ast_cache.zig");
const resolver_mod = @import("resolver.zig");
const compiler_mod = @import("../ir/compiler.zig");
const preamble_checkpoint_mod = @import("preamble_checkpoint.zig");
const batch_reuse = @import("../runtime/batch_reuse.zig");
const deprecation_mod = @import("../runtime/deprecation.zig");
const error_format = @import("../runtime/error_format.zig");

pub const PersistentResolverState = struct {
    pub const PreambleStore = preamble_checkpoint_mod.PreambleCheckpointStore;

    /// Long-lived allocator (typically c_allocator). backing of records_arena.
    alloc: std.mem.Allocator,
    /// Shared InternPool (one per worker; cross-worker sharing is not allowed).
    pool: *intern_pool_mod.InternPool,
    /// Shared source byte cache (reserved by driver in per-worker pool).
    source_cache: *source_cache_mod.SharedSourceCache,
    /// Shared parsed AST cache (per-worker).
    ast_cache: *ast_cache_mod.ParsedAstCache,

    /// records array / id_by_path map / related key string / alloc in ModuleExports /
    /// All import_origins / static_eval list copies are allocated from this arena. worker thread
    /// It is retained for the lifetime of , and is released all at once on deinit.
    records_arena: std.heap.ArenaAllocator,
    /// Resolve results that are append-only accumulated in cross-entry. module_id is in records.items
    /// 0-base index. Persistent across entries.
    records: std.ArrayListUnmanaged(resolver_mod.ModuleRecord) = .empty,
    /// module_id in canonical path  ->  records. appended in parallel with records.
    id_by_path: std.StringHashMapUnmanaged(u32) = .empty,
    /// The list literal pool referenced by the resolved expression in records. list handle in byte code is
    /// append-only is required across entries to reference this index. Share with records.
    /// Individual fields are accessed using helper on resolver.zig side (StaticEvalListStore type is
    /// resolver.zig is private, so here it has ArrayList directly).
    static_eval_lists: std.ArrayListUnmanaged([]const value_mod.Value) = .empty,
    /// import_origins is also shared because it is referenced by OriginId from the byte code of records.
    /// Source_path of CssOrigin is also allocated in records_arena.
    import_origins: std.ArrayListUnmanaged(origin_mod.CssOrigin) = .empty,
    /// Since the color literal of ResolvedExpr in records holds the pool index, ColorPool is also
    /// If not shared, color index will be invalidated across entries (panic: p32 OOB).
    /// ColorPool itself uses its own allocator instead of records_arena (pool internal implementation).
    color_pool: value_mod.ColorPool = .empty,
    /// Static-eval Value sidecar pool shared storage (P4 c3 retry A.2). All modules
    /// Pointed to by ResolvedProgram.value_*_pool. append-only across entry.
    /// alloc backend is self.alloc (long-lived) and freed with deinit.
    shared_value_pools: resolver_mod.SharedValuePoolStorage = .{},

    /// Step 6: Cross-entry reuse of compile chunks. ResolvedProgram of records[i] is
    /// Since it is immutable, the results (ModuleChunks) once compiled can be used in other entries.
    /// Sorted with the same index as records (sparse: null = not compiled / no compile required).
    /// slice (code / const_pool / etc.) inside chunks allocs from compile_arena.
    compiled_chunks: std.ArrayListUnmanaged(?compiler_mod.ModuleChunks) = .empty,
    /// Long-lived arena (alloc backed) for internal data of ModuleChunks in compiled_chunks.
    compile_arena: std.heap.ArenaAllocator,

    /// Import-preamble checkpoint store for the worker's non-persistent
    /// entries. Checkpoints carry the boundary prefixes of every per-entry
    /// sidecar store (value/color pools, static-eval lists, import origins),
    /// so forks seed their own empty stores and all handles stay valid.
    preamble_checkpoints: preamble_checkpoint_mod.PreambleCheckpointStore,

    /// Set once an entry reached a module that configures another; from
    /// then on this worker compiles entries without shared records.
    config_unsafe: bool = false,
    /// See `PersistentResolveContext.entry_unsafe`.
    entry_unsafe: bool = false,
    /// See `PersistentResolveContext.shared_configurable`.
    shared_configurable: bool = false,

    pub fn init(
        alloc: std.mem.Allocator,
        pool: *intern_pool_mod.InternPool,
        source_cache: *source_cache_mod.SharedSourceCache,
        ast_cache: *ast_cache_mod.ParsedAstCache,
    ) PersistentResolverState {
        return .{
            .alloc = alloc,
            .pool = pool,
            .source_cache = source_cache,
            .ast_cache = ast_cache,
            .records_arena = std.heap.ArenaAllocator.init(alloc),
            .compile_arena = std.heap.ArenaAllocator.init(alloc),
            .preamble_checkpoints = preamble_checkpoint_mod.PreambleCheckpointStore.init(alloc),
        };
    }

    pub fn resolveContext(self: *PersistentResolverState) resolver_mod.PersistentResolveContext {
        return .{
            .alloc = self.alloc,
            .records_arena = &self.records_arena,
            .records = &self.records,
            .id_by_path = &self.id_by_path,
            .static_eval_lists = &self.static_eval_lists,
            .import_origins = &self.import_origins,
            .shared_value_pools = &self.shared_value_pools,
            .config_unsafe = &self.config_unsafe,
            .entry_unsafe = &self.entry_unsafe,
            .shared_configurable = &self.shared_configurable,
        };
    }

    /// The shared-records context for an entry with this source, or null when
    /// the entry must compile without them. An entry that configures a module
    /// compiles without them; a module or an imported file that may make the
    /// shared records wrong stops the resolver when it loads.
    pub fn contextFor(self: *PersistentResolverState, source: []const u8) ?compiler_mod.PersistentCompileContext {
        if (self.config_unsafe or batch_reuse.sourceMayConfigureModule(source)) return null;
        return self.compileContext();
    }

    pub fn compileContext(self: *PersistentResolverState) compiler_mod.PersistentCompileContext {
        return .{
            .resolve_ctx = self.resolveContext(),
            .color_pool = &self.color_pool,
            .alloc = self.alloc,
            .compiled_chunks = &self.compiled_chunks,
            .compile_arena = self.compile_arena.allocator(),
        };
    }

    pub fn deinit(self: *PersistentResolverState) void {
        //ResolvedProgram has its own arena, so separate deinit is required.
        //(ResolvedProgram uses external memory that is not freed by records_arena.deinit().
        //(Because it is managed by its own arena).
        for (self.records.items) |*r| {
            r.prog.deinit();
        }
        //exports / records / id_by_path / static_eval_lists / import_origins is
        //Since it is allocated from records_arena, no need for individual deinit.
        self.records_arena.deinit();
        //The data in compiled_chunks is allocated from compile_arena, so it is released all at once.
        self.compile_arena.deinit();
        //ColorPool is ArrayListUnmanaged and uses external alloc, so deinit it individually.
        self.color_pool.deinit(self.alloc);
        self.compiled_chunks.deinit(self.alloc);
        //shared_value_pools is a group of ArrayListUnmanaged with self.alloc as backend.
        self.shared_value_pools.deinit(self.alloc);
        self.preamble_checkpoints.deinit();
    }
};

test "persistent resolver: an entry adds colors to a pool of its own" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var pool = try intern_pool_mod.InternPool.init(a);
    var source_cache = source_cache_mod.SharedSourceCache.init(alloc);
    defer source_cache.deinit();
    var ast_cache = ast_cache_mod.ParsedAstCache.init(alloc, &pool);
    defer ast_cache.deinit();
    var state = PersistentResolverState.init(alloc, &pool, &source_cache, &ast_cache);
    defer state.deinit();
    var result = try compiler_mod.parseResolveCompileWithPoolPhaseTimerCachesAndPersistent(a, "a {b: #abcdef; c: #123456}", "/tmp/in.scss", &.{}, null, &pool, &source_cache, &ast_cache, state.compileContext(), null, null, null);
    defer {
        result.color_pool.deinit(a);
        result.resolved.deinit();
        result.program.deinit();
    }
    try std.testing.expect(state.color_pool.items.len > 0);
    try std.testing.expect(result.color_pool.items.ptr != state.color_pool.items.ptr);
}

test "persistent resolver: each entry is warned of the modules it loads" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var td = std.testing.tmpDir(.{});
    defer td.cleanup();
    try td.dir.writeFile(std.testing.io, .{ .sub_path = "_inner.scss", .data = "$x: 1 !default !default;\n" });
    try td.dir.writeFile(std.testing.io, .{ .sub_path = "_outer.scss", .data = "@use \"inner\";\n" });
    // The first entry loads `inner` before `outer`, which alone the second
    // loads; the third is a file the others loaded.
    const sources = [_][]const u8{ "@use \"inner\";\n@use \"outer\";\n", "@use \"outer\";\n", "$x: 1 !default !default;\n" };
    const root = try a.print(".zig-cache/tmp/{s}", .{td.sub_path[0..]});
    const entry_path = try a.print("{s}/in.scss", .{root});

    var pool = try intern_pool_mod.InternPool.init(a);
    var source_cache = source_cache_mod.SharedSourceCache.init(alloc);
    defer source_cache.deinit();
    var ast_cache = ast_cache_mod.ParsedAstCache.init(alloc, &pool);
    defer ast_cache.deinit();
    var state = PersistentResolverState.init(alloc, &pool, &source_cache, &ast_cache);
    defer state.deinit();
    for (sources, 0..) |source, entry| {
        var report: std.Io.Writer.Allocating = .init(alloc);
        defer report.deinit();
        const saved_capture = error_format.stderr_capture;
        error_format.stderr_capture = &report;
        defer error_format.stderr_capture = saved_capture;
        var opts: deprecation_mod.DeprecationOpts = .{};
        // Another path for each entry, which is recorded too.
        const path = if (entry == 2) try a.print("{s}/_inner.scss", .{root}) else try a.print("{s}{d}", .{ entry_path, entry });
        var result = try compiler_mod.parseResolveCompileWithPoolPhaseTimerCachesAndPersistent(a, source, path, &.{root}, null, &pool, &source_cache, &ast_cache, state.compileContext(), &opts, null, null);
        defer {
            result.color_pool.deinit(a);
            result.resolved.deinit();
            result.program.deinit();
        }
        try std.testing.expectEqual(1, std.mem.count(u8, report.written(), "[duplicate-var-flags]"));
    }
}

test "persistent resolver: a configuration warns as its call would when it runs" {
    // Verified with the official CLI.
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var td = std.testing.tmpDir(.{});
    defer td.cleanup();
    try td.dir.writeFile(std.testing.io, .{ .sub_path = "_m.scss", .data = "$f: null !default;\n" });
    const root = try a.print(".zig-cache/tmp/{s}", .{td.sub_path[0..]});
    const path = try a.print("{s}/in.scss", .{root});
    for ([_][]const u8{ "invert(50%)", "red(#abc)" }, [_][]const []const u8{ &.{}, &.{ "Global built-in functions", "red() is deprecated." } }) |value, messages| {
        var pool = try intern_pool_mod.InternPool.init(a);
        var recorder: deprecation_mod.DeprecationRecorder = .{ .alloc = a };
        const prev = deprecation_mod.swapActiveRecorder(&recorder);
        defer _ = deprecation_mod.swapActiveRecorder(prev);
        var opts: deprecation_mod.DeprecationOpts = .{ .quiet = true };
        var result = try compiler_mod.parseResolveCompileWithPoolPhaseTimerCachesAndPersistent(a, try a.print("@use \"m\" with ($f: {s});\n", .{value}), path, &.{root}, null, &pool, null, null, null, &opts, null, null);
        defer {
            result.color_pool.deinit(a);
            result.resolved.deinit();
            result.program.deinit();
        }
        try std.testing.expectEqual(messages.len, recorder.items.items.len);
        for (messages, recorder.items.items) |message, item| try std.testing.expect(std.mem.startsWith(u8, item.msg, message));
    }
}
