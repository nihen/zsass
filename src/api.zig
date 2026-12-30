//!zsass embedding API: compile Sass source held in memory and receive CSS.
//!driver.zig is the CLI (file input and output). This API writes no files,
//!but it reads the stylesheets that `@use`, `@forward`, `@import`, and
//!`meta.load-css()` load, as Sass does.
//!
//!Design intent:
//!- Consolidated spec_runner into a single fn so that it can be called in the same way as `compile` in legacy `src/compiler.zig`
//!- Also serves as a scaffold for future public embedding APIs (via `pub usingnamespace`)
//!
//!Relative resolution of @import starts from `file_path`. If `file_path` is empty, @import is an absolute path
//!or URL format only (relative paths will fail).

const std = @import("std");
const builtin = @import("builtin");
const compiler_mod = @import("ir/compiler.zig");
const rule_ir_mod = @import("ir/rule_ir.zig");
const source_map_mod = @import("ir/source_map.zig");
const vm_mod = @import("runtime/vm.zig");
const zsass_io = @import("runtime/io.zig");
const perf_mod = @import("runtime/perf.zig");
const embed_batch_mod = @import("runtime/embed_batch.zig");
const RecyclingAllocator = @import("runtime/recycling_allocator.zig").RecyclingAllocator;
const resource_budget = @import("runtime/resource_budget.zig");
const stack_guard = @import("runtime/stack_guard.zig");
const file_access_mod = @import("resolve/file_access.zig");
const deprecation_mod = @import("runtime/deprecation.zig");
const value_origin_resolver = @import("resolve/resolver.zig");

/// Which stylesheets `@use`, `@forward`, `@import`, and `meta.load-css()`
/// may read. See `CompileOptions.file_import_policy`.
pub const FileImportPolicy = file_access_mod.FileImportPolicy;

/// Limits on the work and output of one compilation. See `CompileOptions.limits`.
pub const CompileLimits = resource_budget.CompileLimits;
/// Callback polled during compilation; see `CompileOptions.cancellation_check`.
pub const CancellationCheck = resource_budget.CancellationCheck;
/// True for the errors a limit in `CompileLimits` or cancellation returns.
pub const isLimitError = resource_budget.isLimitError;

comptime {
    //export symbol (`zsass_builtin_meta_dispatch`) of runtime/vm_meta.zig
    //import anchor to ensure linking to all build targets.
    _ = @import("runtime/vm_meta.zig");
}

/// Re-export the runtime I/O facility (`io`, `realPathAlloc`) so examples and
/// embedders can share the same threaded `std.Io` instance the compiler uses.
pub const io_facility = zsass_io;

/// CSS output style. Mirrors the CLI `--style` flag.
pub const OutputStyle = rule_ir_mod.OutputStyle;

/// Severity level associated with a `Diagnostic` reported through
/// `CompileOptions.diagnostic_sink`. `err` corresponds to compilation
/// failure (the same condition the API also surfaces via the returned
/// `anyerror`); `warning` covers `@warn` / lexer-level warnings;
/// `deprecation` is official Sass CLI-style deprecation notices.
pub const DiagnosticLevel = enum { warning, deprecation, err };

/// Structured per-event payload delivered to a `DiagnosticSink`. All
/// slices are valid for the duration of the callback only -- if the
/// caller needs them to outlive the call, it must `dupe` them.
pub const Diagnostic = struct {
    level: DiagnosticLevel,
    /// Human-readable English message (the same string the legacy fd
    /// sink would have written).
    message: []const u8,
    /// Stable identifier suitable for routing / suppression. May be
    /// `null` for events that do not yet have a code assigned.
    code: ?[]const u8 = null,
    /// Source location of the offending construct. Both 1-based.
    file: ?[]const u8 = null,
    line: ?u32 = null,
    column: ?u32 = null,
    end_line: ?u32 = null,
    end_column: ?u32 = null,
};

/// Receives a `Diagnostic` for every warning / deprecation / error the
/// compile pipeline raises. The optional `ctx` is forwarded verbatim
/// from `CompileOptions.diagnostic_ctx` so embedders can attach state
/// without going through globals.
pub const DiagnosticSink = *const fn (diag: *const Diagnostic, ctx: ?*anyopaque) void;

/// Per-call options shared by the in-memory compile entry points.
pub const CompileOptions = struct {
    /// `.expanded` (default, official Sass CLI `expanded`) or `.compressed`.
    output_style: OutputStyle = .expanded,
    /// Suppress `@warn` / `@debug` output (mirrors the CLI `--quiet`).
    quiet: bool = false,
    /// Optional callback invoked for every diagnostic the pipeline
    /// raises (warnings, deprecations, errors). When non-null this runs
    /// alongside -- not instead of -- the legacy fd sink configured via
    /// `setCompileErrorSinkFd`. Use `null` to opt out.
    diagnostic_sink: ?DiagnosticSink = null,
    /// Opaque pointer threaded back into every `diagnostic_sink` call.
    diagnostic_ctx: ?*anyopaque = null,
    /// Bounds on the compilation as a whole, including every module it
    /// loads. Exceeding one returns a limit error such as
    /// `error.ExecutionLimit`; `CompileLimits.unlimited()` removes them.
    limits: CompileLimits = .{},
    /// Polled during compilation; returning true stops it with
    /// `error.CompilationCancelled`. A wall-clock timeout belongs here.
    cancellation_check: ?CancellationCheck = null,
    /// Opaque pointer passed to `cancellation_check`.
    cancellation_ctx: ?*anyopaque = null,
    /// Which files the stylesheet may load. `file_path` and `load_paths`
    /// only decide where URLs are looked up; they do not confine them, so
    /// `.unrestricted` (the default, as in Sass) lets a stylesheet read any
    /// Sass or CSS file the process can. Use `.disabled` or `.roots` for
    /// input you do not trust; a refused URL fails with
    /// `error.FileImportDenied`.
    file_import_policy: FileImportPolicy = .unrestricted,

    /// Options for a stylesheet you do not trust: the default resource
    /// limits, and file imports confined to `import_roots`, or disabled when
    /// it is empty. Built-in `sass:` modules stay available. Set the other
    /// fields on the result as needed.
    pub fn forUntrustedInput(import_roots: []const []const u8) CompileOptions {
        return .{
            .limits = .{},
            .file_import_policy = if (import_roots.len == 0) .disabled else .{ .roots = import_roots },
        };
    }
};

threadlocal var diagnostic_sink_tls: ?DiagnosticSink = null;
threadlocal var diagnostic_ctx_tls: ?*anyopaque = null;

/// Read the current thread-local diagnostic sink / context. Called from
/// the runtime when it needs to deliver a `Diagnostic` outside the API
/// helpers (e.g. inside `vm.zig` warning paths).
pub fn currentDiagnosticSink() ?DiagnosticSink {
    return diagnostic_sink_tls;
}
pub fn currentDiagnosticCtx() ?*anyopaque {
    return diagnostic_ctx_tls;
}

/// Snapshot of the thread-local sink/ctx pair returned by
/// `pushDiagnosticSink`. Pass it back to `restoreDiagnosticSink` so
/// callers above us see the same values they configured.
pub const DiagnosticSinkSnapshot = struct {
    sink: ?DiagnosticSink,
    ctx: ?*anyopaque,
};

/// Push the sink/ctx pair from `opts` onto the thread-local slots,
/// returning the previous values. Pair with `restoreDiagnosticSink`
/// using `defer` to keep the slot unchanged for callers above us.
pub fn pushDiagnosticSink(opts: CompileOptions) DiagnosticSinkSnapshot {
    const prev: DiagnosticSinkSnapshot = .{ .sink = diagnostic_sink_tls, .ctx = diagnostic_ctx_tls };
    diagnostic_sink_tls = opts.diagnostic_sink;
    diagnostic_ctx_tls = opts.diagnostic_ctx;
    return prev;
}

pub fn restoreDiagnosticSink(prev: DiagnosticSinkSnapshot) void {
    diagnostic_sink_tls = prev.sink;
    diagnostic_ctx_tls = prev.ctx;
}

/// Convenience helper for runtime layers that have already constructed
/// a `Diagnostic`. Returns silently if no sink is registered.
pub fn deliverDiagnostic(diag: *const Diagnostic) void {
    if (diagnostic_sink_tls) |sink| sink(diag, diagnostic_ctx_tls);
}

const error_format_mod = @import("runtime/error_format.zig");

/// Used by the public compile entry points: when the pipeline returns
/// an error, fan out a final `level = .err` diagnostic carrying the
/// caller-facing English message. Warnings / deprecations are delivered
/// by the runtime as they happen; this helper bridges the legacy
/// `anyerror` exit to the structured `DiagnosticSink`.
fn reportFinalErrorDiagnostic(err: anyerror, file_path: []const u8, opts: CompileOptions) void {
    const sink = opts.diagnostic_sink orelse return;
    const diag = Diagnostic{
        .level = .err,
        .message = error_format_mod.errorToUserMessageWithContext(err),
        .code = resource_budget.limitCode(err),
        .file = if (file_path.len > 0) file_path else null,
    };
    sink(&diag, opts.diagnostic_ctx);
}

/// Re-exports for the file-batch embedding API (see `embed_batch.zig`).
pub const CompileFileResult = embed_batch_mod.CompileFileResult;
pub const CompileFilesOptions = embed_batch_mod.CompileFilesOptions;
pub const compileFiles = embed_batch_mod.compileFiles;

/// Emit aggregated `perf` counters to stderr. Compiles to nothing unless
/// the build was configured with `-Dprofile=true`.
pub fn dumpProfile() void {
    if (comptime !perf_mod.enabled) return;
    var stderr_file = std.Io.File.stderr();
    var buf: [4096]u8 = undefined;
    var w = stderr_file.writer(zsass_io.io, buf[0..]);
    perf_mod.dumpAll(&w.interface) catch return;
    w.interface.flush() catch return;
}

/// Thread-local fd copied onto each `VM` at compile time (spec_runner fork child sets this to a pipe).
threadlocal var compile_error_sink_fd_tls: ?i32 = null;

/// Set TAGD sink for subsequent `compileSourceToCss*` calls on this thread (use `null` to disable).
pub fn setCompileErrorSinkFd(fd: ?i32) void {
    compile_error_sink_fd_tls = fd;
}

/// Current TAGD sink fd for this thread (used by driver when constructing a VM outside the API helpers).
pub fn compileErrorSinkFd() ?i32 {
    return compile_error_sink_fd_tls;
}

/// Result of `compileSourceToCssWithSourceMap`. Both slices are `alloc`-owned;
/// caller must `deinit(alloc)` to free them.
pub const CompileCssWithSourceMapResult = struct {
    /// Expanded CSS output.
    css: []u8,
    /// Source Map v3 JSON (UTF-8).
    source_map_json: []u8,

    pub fn deinit(self: *CompileCssWithSourceMapResult, allocator: std.mem.Allocator) void {
        allocator.free(self.css);
        allocator.free(self.source_map_json);
    }
};

/// SCSS source  ->  expanded CSS. The return value comes from `alloc` and caller `alloc.free`.
/// The compile itself runs in an arena on top of `alloc`, which is returned
/// when the call ends; only the result is copied out. An `alloc` that cannot
/// give memory back, such as another arena, keeps both until it is reset.
/// The error set returned is a union of parser / resolver / compiler / VM / writer.
/// If you need to grep them individually, use a separate wrapper.
///
/// `load_paths` is the user module resolution of `@use` / `@forward` / bare relative `@import`,
/// It is scanned in order when it is not found relative to dir of `file_path`. HRX included SCSS/sass-spec
/// Assuming a use where the embedder passes multiple roots such as `tmp_path` / `hrx_dir` / `base_path`. If empty
/// base_dir relative only (compatible with existing behavior).
pub fn compileSourceToCss(
    alloc: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    load_paths: []const []const u8,
    opts: CompileOptions,
) anyerror![]u8 {
    // The compiler keeps what it allocates for the whole compile and gives
    // it back in one go, as the CLI does; what it frees is used again. Values made along the way, such
    // as the lists built-in functions return, have no other owner.
    // A guess an earlier compile on this thread left explains nothing here.
    error_format_mod.setFallbackMessage(null);
    error_format_mod.clearSecondarySpan();
    var budget = resource_budget.ResourceBudget.init(opts.limits, opts.cancellation_check, opts.cancellation_ctx);
    var limited_alloc = resource_budget.LimitedAllocator.init(&budget, alloc);
    var arena = std.heap.ArenaAllocator.init(limited_alloc.allocator());
    defer arena.deinit();
    var recycling: RecyclingAllocator = .init(arena.allocator());
    var file_access = file_access_mod.FileAccess.init(arena.allocator(), opts.file_import_policy) catch |caught| {
        const err = budget.mapError(caught);
        reportFinalErrorDiagnostic(err, file_path, opts);
        return err;
    };
    budget.file_access = &file_access;
    const guard = stack_guard.begin(opts.limits.stack_bytes, opts.limits.max_syntax_depth, &budget);
    defer guard.end();
    // Declared after the arena so it runs first: the message may point into
    // memory the compile allocated. It also covers the copy below.
    const css = compileSourceToCssInArena(recycling.allocator(), source, file_path, load_paths, opts, &budget) catch |caught| {
        const err = budget.mapError(stack_guard.mapError(caught));
        reportFinalErrorDiagnostic(err, file_path, opts);
        return err;
    };
    return alloc.dupe(u8, css) catch |err| {
        reportFinalErrorDiagnostic(err, file_path, opts);
        return err;
    };
}

fn compileSourceToCssInArena(
    alloc: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    load_paths: []const []const u8,
    opts: CompileOptions,
    budget: *resource_budget.ResourceBudget,
) anyerror![]u8 {
    error_format_mod.clearContextMessage();
    const prev_diag = pushDiagnosticSink(opts);
    defer restoreDiagnosticSink(prev_diag);
    const saved_read_sources = deprecation_mod.read_sources_for_warnings;
    deprecation_mod.read_sources_for_warnings = false;
    defer deprecation_mod.read_sources_for_warnings = saved_read_sources;
    var r = try compiler_mod.parseResolveCompileWithPathAndBudget(alloc, source, file_path, load_paths, budget);
    try budget.checkCancelled();
    defer r.pool.deinit(alloc);
    defer r.color_pool.deinit(alloc);
    defer r.resolved.deinit();
    defer r.program.deinit();

    var rule_ir = rule_ir_mod.RuleIR.init();
    rule_ir.budget = budget;
    defer rule_ir.deinit(alloc);

    var vm = try vm_mod.VM.init(alloc, &r.pool, &r.color_pool, &rule_ir, &r.program);
    vm.error_sink_fd = compile_error_sink_fd_tls;
    vm.budget = budget;
    vm.deprecation_opts.quiet = opts.quiet or builtin.is_test;
    // Warnings show the source given here, never a file read again.
    vm.diag_entry_source = source;
    vm.diag_read_files = false;
    defer vm.deinit();

    try vm_mod.VM.runTop(&vm);

    const source_locations = try vm_mod.sourceMapLocationsAlloc(alloc, &r.program);
    defer alloc.free(source_locations);

    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();
    try budget.checkCancelled();
    var limit_buf: [4096]u8 = undefined;
    var limited = resource_budget.LimitedWriter.init(budget, &aw.writer, limit_buf[0..]);
    try rule_ir.writeToWithSourceMap(&limited.interface, &r.pool, null, source_locations, opts.output_style, .{});
    try limited.interface.flush();
    if (stack_guard.tripped()) return error.NestingLimit;
    // A limit an inner layer recovered from still fails the compilation.
    if (budget.exceeded) |e| return e;
    return try aw.toOwnedSlice();
}

/// Same as `compileSourceToCss`, but also emits a Source Map v3 JSON side-by-side.
/// Returned struct owns both `css` and `source_map_json` slices; caller must
/// call `.deinit(alloc)` on the result.
pub fn compileSourceToCssWithSourceMap(
    alloc: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    load_paths: []const []const u8,
    /// When non-null, `sources` paths in the map use the same rules as the CLI (posix-relative to this file's directory).
    source_map_output_css_path: ?[]const u8,
    opts: CompileOptions,
) anyerror!CompileCssWithSourceMapResult {
    // A guess an earlier compile on this thread left explains nothing here.
    error_format_mod.setFallbackMessage(null);
    error_format_mod.clearSecondarySpan();
    var budget = resource_budget.ResourceBudget.init(opts.limits, opts.cancellation_check, opts.cancellation_ctx);
    var limited_alloc = resource_budget.LimitedAllocator.init(&budget, alloc);
    var arena = std.heap.ArenaAllocator.init(limited_alloc.allocator());
    defer arena.deinit();
    var recycling: RecyclingAllocator = .init(arena.allocator());
    var file_access = file_access_mod.FileAccess.init(arena.allocator(), opts.file_import_policy) catch |caught| {
        const err = budget.mapError(caught);
        reportFinalErrorDiagnostic(err, file_path, opts);
        return err;
    };
    budget.file_access = &file_access;
    const guard = stack_guard.begin(opts.limits.stack_bytes, opts.limits.max_syntax_depth, &budget);
    defer guard.end();
    const result = compileSourceToCssWithSourceMapInArena(recycling.allocator(), source, file_path, load_paths, source_map_output_css_path, opts, &budget) catch |caught| {
        const err = budget.mapError(stack_guard.mapError(caught));
        reportFinalErrorDiagnostic(err, file_path, opts);
        return err;
    };
    const css = alloc.dupe(u8, result.css) catch |err| {
        reportFinalErrorDiagnostic(err, file_path, opts);
        return err;
    };
    errdefer alloc.free(css);
    const source_map_json = alloc.dupe(u8, result.source_map_json) catch |err| {
        reportFinalErrorDiagnostic(err, file_path, opts);
        return err;
    };
    return .{ .css = css, .source_map_json = source_map_json };
}

fn compileSourceToCssWithSourceMapInArena(
    alloc: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    load_paths: []const []const u8,
    source_map_output_css_path: ?[]const u8,
    opts: CompileOptions,
    budget: *resource_budget.ResourceBudget,
) anyerror!CompileCssWithSourceMapResult {
    error_format_mod.clearContextMessage();
    const prev_diag = pushDiagnosticSink(opts);
    defer restoreDiagnosticSink(prev_diag);
    const saved_read_sources = deprecation_mod.read_sources_for_warnings;
    deprecation_mod.read_sources_for_warnings = false;
    defer deprecation_mod.read_sources_for_warnings = saved_read_sources;
    // A source map points each value at where it comes from.
    const saved_note_value_origins = value_origin_resolver.note_value_origins;
    value_origin_resolver.note_value_origins = true;
    var r = r: {
        defer value_origin_resolver.note_value_origins = saved_note_value_origins;
        break :r try compiler_mod.parseResolveCompileWithPathAndBudget(alloc, source, file_path, load_paths, budget);
    };
    try budget.checkCancelled();
    defer r.pool.deinit(alloc);
    defer r.color_pool.deinit(alloc);
    defer r.resolved.deinit();
    defer r.program.deinit();

    var rule_ir = rule_ir_mod.RuleIR.init();
    rule_ir.budget = budget;
    defer rule_ir.deinit(alloc);

    var vm = try vm_mod.VM.init(alloc, &r.pool, &r.color_pool, &rule_ir, &r.program);
    vm.error_sink_fd = compile_error_sink_fd_tls;
    vm.budget = budget;
    vm.deprecation_opts.quiet = opts.quiet or builtin.is_test;
    // Warnings show the source given here, never a file read again.
    vm.diag_entry_source = source;
    vm.diag_read_files = false;
    vm.track_value_origins = true;
    defer vm.deinit();

    try vm_mod.VM.runTop(&vm);

    const source_locations = try vm_mod.sourceMapLocationsAlloc(alloc, &r.program);
    defer alloc.free(source_locations);

    var sm = source_map_mod.SourceMap.init(alloc);
    defer sm.deinit();
    if (source_map_output_css_path) |css_out| try sm.setFile(css_out);

    var sm_out_dir: ?[]const u8 = null;
    defer if (sm_out_dir) |d| alloc.free(d);
    if (source_map_output_css_path) |css_out| {
        const dir_raw = std.fs.path.dirname(css_out) orelse ".";
        sm_out_dir = zsass_io.realPathAlloc(std.Io.Dir.cwd(), dir_raw, alloc) catch null;
    }

    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();
    try budget.checkCancelled();
    var limit_buf: [4096]u8 = undefined;
    var limited = resource_budget.LimitedWriter.init(budget, &aw.writer, limit_buf[0..]);
    try rule_ir.writeToWithSourceMap(&limited.interface, &r.pool, &sm, source_locations, opts.output_style, .{
        .source_map_output_dir_abs = sm_out_dir,
    });
    try limited.interface.flush();
    if (stack_guard.tripped()) return error.NestingLimit;
    // A limit an inner layer recovered from still fails the compilation.
    if (budget.exceeded) |e| return e;
    const css = try aw.toOwnedSlice();
    errdefer alloc.free(css);

    const source_map_json = try sm.toJsonAlloc(alloc);
    return .{
        .css = css,
        .source_map_json = source_map_json,
    };
}

fn expectCompileErrorOneOf(
    allocator: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    allowed: []const anyerror,
) !void {
    _ = compileSourceToCss(allocator, source, file_path, &.{}, .{}) catch |err| {
        for (allowed) |want| {
            if (err == want) return;
        }
        return err;
    };
    return error.TestUnexpectedResult;
}

test "api: compile trivial literal rule" {
    const alloc = std.testing.allocator;
    const src = ".a { color: red; }\n";
    const css = try compileSourceToCss(alloc, src, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(".a {\n  color: red;\n}\n", css);
}

test "api: compile arithmetic" {
    const alloc = std.testing.allocator;
    const src = "$w: 10px;\n.a { width: $w * 2; }\n";
    const css = try compileSourceToCss(alloc, src, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(".a {\n  width: 20px;\n}\n", css);
}

test "api: compile clears stale context message before final diagnostic" {
    const alloc = std.testing.allocator;

    const type_error_src = "@use \"sass:map\"; a { b: map.get(1, 2) }";
    _ = compileSourceToCss(alloc, type_error_src, "", &.{}, .{}) catch {};

    const Capture = struct {
        messages: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            self.messages.deinit(allocator);
        }

        fn sink(diag: *const Diagnostic, ctx: ?*anyopaque) void {
            if (diag.level != .err) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.messages.appendSlice(alloc, diag.message) catch {};
            self.messages.append(alloc, '\n') catch {};
        }
    };

    var capture = Capture{};
    defer capture.deinit(alloc);

    const unknown_function_src = "@use \"sass:map\"; a { b: map.map-get((c: d), c) }";
    _ = compileSourceToCss(alloc, unknown_function_src, "", &.{}, .{
        .diagnostic_sink = Capture.sink,
        .diagnostic_ctx = &capture,
    }) catch {};

    try std.testing.expect(std.mem.indexOf(u8, capture.messages.items, "Undefined function.") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture.messages.items, "$map: 1 is not a map.") == null);
}

test "api: plain css import condition preserves raw condition text" {
    const alloc = std.testing.allocator;
    const src = "@import \"a\" b(c);\n";
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings("@import \"a\" b(c);\n", css);
}

test "api: css special function strips silent comment indentation to one space" {
    const alloc = std.testing.allocator;
    const src =
        \\a {
        \\  b: element(//
        \\    c);
        \\}
    ;
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  b: element( c);
        \\}
        \\
    , css);
}

test "api: interpolation body ignores comment text that looks like nested interpolation" {
    const alloc = std.testing.allocator;
    const src =
        \\a  {
        \\  content: "#{ a /*#{"}*/ }";
        \\}
    ;
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  content: "a";
        \\}
        \\
    , css);
}

test "api: plain css selector accepts escaped ampersand literal" {
    const alloc = std.testing.allocator;
    const src =
        \\.\[\.component-button\:hover_\&\]\:u-opacity-100 { opacity: 1; }
    ;
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.\[\.component-button\:hover_\&\]\:u-opacity-100 {
        \\  opacity: 1;
        \\}
        \\
    , css);
}

test "api: compile with source map" {
    // The `sources` JSON entry is asserted with a POSIX-style path
    // (`/tmp/in.scss`), but on Windows the source-map writer normalises
    // the entry path through `realpath`, which substitutes the working
    // drive prefix and switches to backslash separators. Source-map
    // emission itself works on Windows; the expectation on this test
    // is just POSIX-shaped, so skip rather than weakening the assertion.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const src = ".a { color: red; }\n";
    var out = try compileSourceToCssWithSourceMap(alloc, src, "/tmp/in.scss", &.{}, null, .{});
    defer out.deinit(alloc);

    try std.testing.expectEqualStrings(".a {\n  color: red;\n}\n", out.css);
    try std.testing.expect(std.mem.find(u8, out.source_map_json, "\"version\":3") != null);
    try std.testing.expect(std.mem.find(u8, out.source_map_json, "\"sources\":[\"/tmp/in.scss\"]") != null);
}

test "api: invalid @supports prelude errors" {
    const alloc = std.testing.allocator;
    const src = "@supports {@a}\n";
    // A @supports with no condition does not parse.
    try std.testing.expectError(error.HardSyntaxError, compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{}));
}

test "api: invalid @supports negation errors" {
    const alloc = std.testing.allocator;
    const src = "@supports not {@a}\n";
    try expectCompileErrorOneOf(alloc, src, "/tmp/in.scss", &.{ error.SassError, error.HardSyntaxError });
}

test "api: supports evaluates declaration operands" {
    const alloc = std.testing.allocator;
    const src =
        \\$x: 1;
        \\@supports (a: 1 + $x) { @d; }
    ;
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\@supports (a: 2) {
        \\  @d;
        \\}
        \\
    , css);
}

test "api: supports evaluates declaration arithmetic without variables" {
    const alloc = std.testing.allocator;
    const src = "@supports (a: 1 + 1) { @d; }\n";
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\@supports (a: 2) {
        \\  @d;
        \\}
        \\
    , css);
}

test "api: supports preserves calc while substituting variables" {
    const alloc = std.testing.allocator;
    const src =
        \\$x: 2;
        \\@supports (a: calc(1 + $x)) { @d; }
    ;
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\@supports (a: calc(1 + 2)) {
        \\  @d;
        \\}
        \\
    , css);
}

test "api: supports evaluates interpolated calc operands" {
    const alloc = std.testing.allocator;
    const src = "@supports (a: #{calc(1 + 2)}) { @d; }\n";
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\@supports (a: 3) {
        \\  @d;
        \\}
        \\
    , css);
}

test "api: supports unwraps redundant declaration parens" {
    const alloc = std.testing.allocator;
    const src = "@supports ((((a: b)))) { @c; }\n";
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\@supports (a: b) {
        \\  @c;
        \\}
        \\
    , css);
}

test "api: supports interpolation preserves declaration parens" {
    const alloc = std.testing.allocator;
    const src = "@supports (#{\"(a: b)\"}) { @c; }\n";
    const css = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\@supports ((a: b)) {
        \\  @c;
        \\}
        \\
    , css);
}

test "api: a @supports declaration name may be a space-separated list" {
    const alloc = std.testing.allocator;
    // Verified with the official CLI: the name is a Sass expression.
    const src = "@supports (a b: c) { @c; }\n";
    const out = try compileSourceToCss(alloc, src, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("@supports (a b: c) {\n  @c;\n}\n", out);
}

test "api: invalid @supports declaration punctuation errors" {
    const alloc = std.testing.allocator;
    const src = "@supports (a !:$) { @c; }\n";
    try expectCompileErrorOneOf(alloc, src, "/tmp/in.scss", &.{ error.SassError, error.HardSyntaxError });
}

test "api: invalid @supports empty custom property value errors" {
    const alloc = std.testing.allocator;
    const src = "@supports (--a:) { @c; }\n";
    try expectCompileErrorOneOf(alloc, src, "/tmp/in.scss", &.{ error.SassError, error.HardSyntaxError });
}

test "api: supports rejects leaked indented continuations in sass" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        \\@supports
        \\  (a: b)
        \\    c
        \\      d: e
        ,
        \\@supports #{"(a: b)"} 
        \\  and (c: d)
        \\    @d
        ,
        \\@supports #{"(a: b)"} and
        \\  (c: d)
        \\    @d
        ,
        \\@supports #{"(a: b)"} and (c: d) 
        \\  and (e: f)
        \\    @d
        ,
        \\@supports (a)
        \\ and (b)
        \\    c
        \\      d: e
        ,
        \\@supports (a) and
        \\  (b)
        \\    c
        \\      d: e
        ,
        \\@supports not
        \\ (a) 
        \\    b
        \\      c: d
        ,
    };

    for (cases) |src| {
        try expectCompileErrorOneOf(alloc, src, "/tmp/input.sass", &.{
            error.SassError,
            error.SyntaxError,
        });
    }
}

test "api: indented control-flow header does not consume child leading combinator" {
    const alloc = std.testing.allocator;
    const src =
        \\@mixin m
        \\  @for $i from 1 through 1
        \\    > .x
        \\      a: b
        \\.a
        \\  @include m
        \\
    ;
    const css = try compileSourceToCss(alloc, src, "/tmp/in.sass", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\.a > .x {
        \\  a: b;
        \\}
        \\
    , css);
}

test "api: mixin import url interpolation errors for undeclared caller local variable" {
    const alloc = std.testing.allocator;
    const src =
        \\@use "sass:string";
        \\@mixin import-google-fonts() {
        \\  @import url("http://fonts.googleapis.com/css?family=#{$family}");
        \\}
        \\foo {
        \\  $family: string.unquote("Droid+Sans");
        \\  @include import-google-fonts();
        \\}
    ;
    try std.testing.expectError(error.SassError, compileSourceToCss(alloc, src, "/tmp/input.scss", &.{}, .{}));
}

fn writeApiTmpFileAll(tmp_dir: *std.testing.TmpDir, rel_path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(rel_path)) |parent| {
        try tmp_dir.dir.createDirPath(zsass_io.io, parent);
    }
    const file = try tmp_dir.dir.createFile(zsass_io.io, rel_path, .{ .truncate = true });
    defer file.close(zsass_io.io);
    var fb: [4096]u8 = undefined;
    var fw = file.writerStreaming(zsass_io.io, &fb);
    try fw.interface.writeAll(bytes);
    try fw.flush();
}

test "api: import-forwarded callables override prior local hyphen aliases" {
    const alloc = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeApiTmpFileAll(&tmp_dir, "_upstream.scss",
        \\@mixin foo_bar { .from { mixin: upstream; } }
        \\@function foo_bar() { @return upstream; }
    );
    try writeApiTmpFileAll(&tmp_dir, "_bridge.scss",
        \\@forward "upstream";
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);

    const src =
        \\@mixin foo-bar { .from { mixin: local; } }
        \\@function foo-bar() { @return local; }
        \\@import "bridge";
        \\.x {
        \\  @include foo_bar;
        \\  y: foo_bar();
        \\}
    ;
    const css = try compileSourceToCss(alloc, src, entry_path, &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\.x .from {
        \\  mixin: upstream;
        \\}
        \\.x {
        \\  y: upstream;
        \\}
        \\
    , css);
}

test "api: callable body can still read a global declared after the mixin" {
    const alloc = std.testing.allocator;
    const src =
        \\@mixin apply-gap() {
        \\  width: $theme-gap;
        \\}
        \\$theme-gap: 11px;
        \\.a {
        \\  @include apply-gap();
        \\}
    ;
    const css = try compileSourceToCss(alloc, src, "/tmp/input.scss", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\.a {
        \\  width: 11px;
        \\}
        \\
    , css);
}

test "api: content block sees preceding global assignment in caller module" {
    const alloc = std.testing.allocator;
    const src =
        \\$x: null;
        \\@mixin outer($v) {
        \\  $x: $v !global;
        \\  @content;
        \\}
        \\@mixin inner($v: 2) {
        \\  @include outer($v) {
        \\    a { b: $x * 0.5; }
        \\  }
        \\}
        \\@include inner(4);
    ;
    const css = try compileSourceToCss(alloc, src, "/tmp/input.scss", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\a {
        \\  b: 2;
        \\}
        \\
    , css);
}

test "api: missing namespace inside executed callable body errors at runtime" {
    const alloc = std.testing.allocator;
    const src =
        \\@mixin use-missing-namespace() {
        \\  a: list.join((a), (b));
        \\}
        \\.x {
        \\  @include use-missing-namespace();
        \\}
    ;
    try std.testing.expectError(error.SassError, compileSourceToCss(alloc, src, "/tmp/input.scss", &.{}, .{}));
}

test "api: @page declarations are valid inside @media" {
    const alloc = std.testing.allocator;
    const src = "@media print { @page { margin: 0.5cm; } }\n";
    const css = try compileSourceToCss(alloc, src, "/tmp/input.scss", &.{}, .{});
    defer alloc.free(css);

    try std.testing.expectEqualStrings(
        \\@media print {
        \\  @page {
        \\    margin: 0.5cm;
        \\  }
        \\}
        \\
    , css);
}

test "api: a forwarded !default configuration yields to the using module" {
    const alloc = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeApiTmpFileAll(&tmp_dir, "_lib.scss",
        \\$a: 1 !default;
        \\$b: 1 !default;
        \\@if $a == 1 { x { y: one; } } @else if $a == 2 { x { y: two; } } @else { x { y: other; } }
        \\@if $b == 1 { v { y: one; } } @else { v { y: other; } }
        \\z { a: $a; b: $b; }
    );
    try writeApiTmpFileAll(&tmp_dir, "_inner.scss",
        \\@forward "lib" with ($a: 1 !default);
    );
    try writeApiTmpFileAll(&tmp_dir, "_outer.scss",
        \\@forward "inner" with ($a: 7 !default);
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);

    // The using module overrides the forwarded default and configures a
    // variable the `@forward` does not mention.
    const overridden = try compileSourceToCss(alloc, "@use \"inner\" with ($a: 2, $b: 3);\n", entry_path, &.{}, .{});
    defer alloc.free(overridden);
    try std.testing.expectEqualStrings(
        \\x {
        \\  y: two;
        \\}
        \\
        \\v {
        \\  y: other;
        \\}
        \\
        \\z {
        \\  a: 2;
        \\  b: 3;
        \\}
        \\
    , overridden);

    // `null` leaves a default in place, from the using module and from an
    // outer `@forward`.
    try writeApiTmpFileAll(&tmp_dir, "_outer_null.scss",
        \\@forward "inner" with ($a: null !default);
    );
    inline for (.{ "@use \"inner\" with ($a: null);\n", "@use \"outer_null\";\n" }) |entry| {
        const with_null = try compileSourceToCss(alloc, entry, entry_path, &.{}, .{});
        defer alloc.free(with_null);
        try std.testing.expectEqualStrings(
            \\x {
            \\  y: one;
            \\}
            \\
            \\v {
            \\  y: one;
            \\}
            \\
            \\z {
            \\  a: 1;
            \\  b: 1;
            \\}
            \\
        , with_null);
    }

    // The outer `!default` takes precedence over the inner one.
    const chained = try compileSourceToCss(alloc, "@use \"outer\";\n", entry_path, &.{}, .{});
    defer alloc.free(chained);
    try std.testing.expectEqualStrings(
        \\x {
        \\  y: other;
        \\}
        \\
        \\v {
        \\  y: one;
        \\}
        \\
        \\z {
        \\  a: 7;
        \\  b: 1;
        \\}
        \\
    , chained);
}

test "api: string functions and equality use the text of a string as is" {
    const alloc = std.testing.allocator;
    const src =
        \\@use "sass:string";
        \\@use "sass:map";
        \\a {
        \\  length: string.length("\\61") string.length(a\.b);
        \\  upper: string.to-upper-case("\\61") string.to-upper-case(a\.b);
        \\  index: string.index("a\\b", "b");
        \\  slice: string.slice("\\61 b", 2);
        \\  equal: ("\\61" == "a") ("\61" == a);
        \\  key: map.get(("\\61": 1), "a") == null;
        \\  quote: string.quote(string.unquote("\\61"));
        \\  name: foo#{string.length("\\61")}(1);
        \\}
    ;
    const css = try compileSourceToCss(alloc, src, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  length: 3 4;
        \\  upper: "\\61" A\.B;
        \\  index: 3;
        \\  slice: "61 b";
        \\  equal: false true;
        \\  key: true;
        \\  quote: "\\61";
        \\  name: foo3(1);
        \\}
        \\
    , css);
}

test "api: a private-use character in a quoted string" {
    const alloc = std.testing.allocator;
    const src =
        \\@use "sass:string";
        \\$icon: \f00c;
        \\a {
        \\  spaced: "\f00c Done" "\f00c  x" "x\f00c y";
        \\  joined: "\f00c" + "Done";
        \\  interpolated: "#{$icon}" "#{$icon}Done";
        \\  appended: "" + $icon;
        \\  quoted: string.quote($icon);
        \\}
        \\@mixin m($i: \f00c, $s: "#{$i}Done") { b { default: $s string.length($s); } }
        \\@include m;
    ;
    const css = try compileSourceToCss(alloc, src, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  spaced: "\f00c Done" "\f00c  x" "x\f00cy";
        \\  joined: "\f00c Done";
        \\  interpolated: "\f00c" "\f00c Done";
        \\  appended: "\f00c";
        \\  quoted: "\f00c";
        \\}
        \\
        \\b {
        \\  default: "\f00c Done" 5;
        \\}
        \\
    , css);
}

test "api: identifier hyphens in math functions and decimals in url()" {
    const alloc = std.testing.allocator;
    const src =
        \\$v: var(--x);
        \\a {
        \\  ident: min(a-b) clamp(a-b, c-d, e-f) min(a\2d b);
        \\  spaced: min(a-b - c-d) min(a -b);
        \\  number: max(0px, (48px - $v) / 2);
        \\  url: url(a/.5.png) .5s;
        \\}
    ;
    const css = try compileSourceToCss(alloc, src, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  ident: min(a-b) clamp(a-b, c-d, e-f) min(a-b);
        \\  spaced: min(a-b - c-d) min(a -b);
        \\  number: max(0px, (48px - var(--x)) / 2);
        \\  url: url(a/.5.png) 0.5s;
        \\}
        \\
    , css);
}

test "api: rules go on in an @media after meta.load-css() drops one" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try writeApiTmpFileAll(&tmp_dir, "_m.scss", "@media print { @media screen { @for $i from 1 through 20 { .x#{$i} { a: b } } } }\n");
    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);
    const css = try compileSourceToCss(alloc, "@use \"sass:meta\";\n@include meta.load-css(\"m\");\n@media screen { r { a: b; @media (c) { d: e } f: g } }\n", entry_path, &.{}, .{});
    defer alloc.free(css);
    // Verified with the official CLI.
    try std.testing.expectEqualStrings("@media screen {\n  r {\n    a: b;\n    f: g;\n  }\n}\n@media screen and (c) {\n  r {\n    d: e;\n  }\n}\n", css);
}

test "api: meta.load-css() nested in a style rule or an at-rule" {
    const alloc = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeApiTmpFileAll(&tmp_dir, "_lib.scss",
        \\/* note */
        \\a { b: c; d { e: f; } }
        \\@keyframes z { from { g: h; } }
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);

    // Inside a style rule: no blank lines between the loaded rules, a
    // comment gets a rule of its own, and keyframe selectors stay as written.
    const in_rule = try compileSourceToCss(alloc,
        \\@use "sass:meta";
        \\.w { @include meta.load-css("lib"); }
        \\q { r: s; }
    , entry_path, &.{}, .{});
    defer alloc.free(in_rule);
    try std.testing.expectEqualStrings(
        \\.w {
        \\  /* note */
        \\}
        \\.w a {
        \\  b: c;
        \\}
        \\.w a d {
        \\  e: f;
        \\}
        \\@keyframes z {
        \\  from {
        \\    g: h;
        \\  }
        \\}
        \\
        \\q {
        \\  r: s;
        \\}
        \\
    , in_rule);

    const in_media = try compileSourceToCss(alloc,
        \\@use "sass:meta";
        \\@media screen { @include meta.load-css("lib"); }
    , entry_path, &.{}, .{});
    defer alloc.free(in_media);
    try std.testing.expectEqualStrings(
        \\@media screen {
        \\  /* note */
        \\  a {
        \\    b: c;
        \\  }
        \\  a d {
        \\    e: f;
        \\  }
        \\  @keyframes z {
        \\    from {
        \\      g: h;
        \\    }
        \\  }
        \\}
        \\
    , in_media);

    // At the top level every loaded rule is a top-level statement.
    const at_top = try compileSourceToCss(alloc,
        \\@use "sass:meta";
        \\@include meta.load-css("lib");
    , entry_path, &.{}, .{});
    defer alloc.free(at_top);
    try std.testing.expectEqualStrings(
        \\/* note */
        \\a {
        \\  b: c;
        \\}
        \\
        \\a d {
        \\  e: f;
        \\}
        \\
        \\@keyframes z {
        \\  from {
        \\    g: h;
        \\  }
        \\}
        \\
    , at_top);
}

test "api: escapes in selectors have one canonical spelling" {
    const alloc = std.testing.allocator;
    const src =
        \\.\61 b, #\61, \61, a:\68over, a:not(.\62) { x: y; }
        \\.\31 0, .sm\:w-1\/2, .a\2c b, .g\[1fr\2c 2fr\] { x: y; }
        \\[\61=b], [a="\62"], [a=\62], [a="\31 b"], a[href^="http\3a //"], [a="b\"c"] { x: y; }
        \\.\61 { x: y; }
        \\.c { @extend .a; }
    ;
    const css = try compileSourceToCss(alloc, src, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.ab, #a, a, a:hover, a:not(.b) {
        \\  x: y;
        \\}
        \\
        \\.\31 0, .sm\:w-1\/2, .a\,b, .g\[1fr\,2fr\] {
        \\  x: y;
        \\}
        \\
        \\[a=b], [a=b], [a=b], [a="1b"], a[href^="http://"], [a='b"c'] {
        \\  x: y;
        \\}
        \\
        \\.a, .c {
        \\  x: y;
        \\}
        \\
    , css);
}

test "api: an escape next to an interpolation in a function name" {
    const alloc = std.testing.allocator;
    const src =
        \\$x: 1;
        \\a {
        \\  literal: a\62#{1}(2) \31#{1}(2) a\.#{1}(2);
        \\  variable: a\62#{$x}(2) #{$x}\62 c(2);
        \\  operands: min(var(--a) var(--b)) min(1px + 1px + var(--c));
        \\}
    ;
    const css = try compileSourceToCss(alloc, src, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  literal: ab1(2) \31 1(2) a\.1(2);
        \\  variable: ab1(2) 1bc(2);
        \\  operands: min(var(--a) var(--b)) min(2px + var(--c));
        \\}
        \\
    , css);
}

test "api: a forwarded module is not configured through names the @forward hides" {
    const alloc = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeApiTmpFileAll(&tmp_dir, "_lib.scss",
        \\$a: 0 !default;
        \\$b: 0 !default;
        \\@if $a == 1 { x { a: one; } } @else { x { a: other; } }
        \\@if $b == 0 { x { b: zero; } } @else { x { b: other; } }
    );
    try writeApiTmpFileAll(&tmp_dir, "_hidden.scss",
        \\@forward "lib" hide $b with ($a: 1 !default);
        \\$b: 0 !default;
        \\z { b: $b; }
    );
    try writeApiTmpFileAll(&tmp_dir, "_prefixed.scss",
        \\@forward "lib" as p-*;
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);

    // `$b` configures the forwarding module's own variable, not the hidden
    // one of the forwarded module.
    const hidden = try compileSourceToCss(alloc, "@use \"hidden\" with ($b: 3);\n", entry_path, &.{}, .{});
    defer alloc.free(hidden);
    try std.testing.expectEqualStrings(
        \\x {
        \\  a: one;
        \\}
        \\
        \\x {
        \\  b: zero;
        \\}
        \\
        \\z {
        \\  b: 3;
        \\}
        \\
    , hidden);

    // Without `with`, a prefixed name still reaches the forwarded module.
    const prefixed = try compileSourceToCss(alloc, "@use \"prefixed\" with ($p-a: 1);\n", entry_path, &.{}, .{});
    defer alloc.free(prefixed);
    try std.testing.expectEqualStrings(
        \\x {
        \\  a: one;
        \\}
        \\
        \\x {
        \\  b: zero;
        \\}
        \\
    , prefixed);
}

test "api: meta.load-css() keeps @at-root and at-rule comments in place" {
    const alloc = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeApiTmpFileAll(&tmp_dir, "_root.scss",
        \\@at-root (without: media) { a { b: c; } }
    );
    try writeApiTmpFileAll(&tmp_dir, "_notes.scss",
        \\/* one */
        \\/* two */
        \\@font-face { /* face */ font-family: x; }
        \\@media print { /* print */ a { b: c; } }
        \\@notkeyframes k { a { b: c; } }
        \\@-webkit-keyframes k { from { b: c; } }
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);

    // `@at-root` cannot leave the block the module was loaded into.
    const in_media = try compileSourceToCss(alloc,
        \\@use "sass:meta";
        \\@media print { @include meta.load-css("root"); }
    , entry_path, &.{}, .{});
    defer alloc.free(in_media);
    try std.testing.expectEqualStrings(
        \\@media print {
        \\  a {
        \\    b: c;
        \\  }
        \\}
        \\
    , in_media);

    const in_rule = try compileSourceToCss(alloc,
        \\@use "sass:meta";
        \\.w { @include meta.load-css("notes"); }
    , entry_path, &.{}, .{});
    defer alloc.free(in_rule);
    try std.testing.expectEqualStrings(
        \\.w {
        \\  /* one */
        \\  /* two */
        \\}
        \\@font-face { /* face */
        \\  font-family: x;
        \\}
        \\@media print {
        \\  .w {
        \\    /* print */
        \\  }
        \\  .w a {
        \\    b: c;
        \\  }
        \\}
        \\@notkeyframes k {
        \\  .w a {
        \\    b: c;
        \\  }
        \\}
        \\@-webkit-keyframes k {
        \\  from {
        \\    b: c;
        \\  }
        \\}
        \\
    , in_rule);
}

test "api: a lone escaped hyphen stays escaped in a selector" {
    const alloc = std.testing.allocator;
    const css = try compileSourceToCss(alloc, ".\\-, .\\-a, .\\- .b, .\\-1 { x: y; }\n", "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(".\\2d , .-a, .\\2d  .b, .-\\31  {\n  x: y;\n}\n", css);
}

test "api: the space that ends a hex escape is kept apart from what follows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source =
        \\@use "sass:selector";
        \\.\31  .b, .\31 .c, .\31  > .d, .\31 /* x */ .e { x: y; }
        \\.\32  { & + & { x: y; } }
        \\.f { @extend .\31 ; }
        \\a {
        \\  b: \31  x;
        \\  --c: \31  x;
        \\  d: selector.append(".\\-", "a");
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{});
    try std.testing.expectEqualStrings(
        \\.\31  .b, .f .b, .\31 .c, .c.f, .\31  > .d, .f > .d, .\31  .e, .f .e {
        \\  x: y;
        \\}
        \\
        \\.\32  + .\32  {
        \\  x: y;
        \\}
        \\
        \\a {
        \\  b: \31  x;
        \\  --c: \31  x;
        \\  d: .-a;
        \\}
        \\
    , css);

    const compressed = try compileSourceToCss(alloc, ".\\31  .b, .\\31  + .c, .\\31  { x: y; }\n", "", &.{}, .{ .output_style = .compressed });
    try std.testing.expectEqualStrings(".\\31  .b,.\\31 +.c,.\\31 {x:y}\n", compressed);
}

test "api: compressed output keeps selector pseudo-class arguments and custom property lines apart" {
    const alloc = std.testing.allocator;
    const source =
        \\:is(.a, .b):not(.c, [d="e, f"]) :lang(en, fr) { g: h(i, j); }
        \\k { --l: m
        \\  n; }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .output_style = .compressed });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(":is(.a,.b):not(.c,[d=\"e, f\"]) :lang(en, fr){g:h(i, j)}k{--l: m n}\n", css);
}

test "api: compressed output reads strings and parentheses when it looks for a statement" {
    const alloc = std.testing.allocator;
    const source =
        \\@supports selector([x=";"]:is(.a, .b)) { a { x: y; } }
        \\[x=";"]:is(.a, .b) { --c: "d;e" f
        \\  g; }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .output_style = .compressed });
    defer alloc.free(css);
    try std.testing.expectEqualStrings("@supports selector([x=\";\"]:is(.a, .b)){a{x:y}}[x=\";\"]:is(.a,.b){--c: \"d;e\" f g}\n", css);
}

test "api: compressed output follows the official CLI" {
    const cases = [_]struct { source: []const u8, css: []const u8 }{
        // A `/*!` comment stays, without the indentation of its block.
        .{
            .source =
            \\/*! a
            \\ * b */
            \\.x { b: c; /*! d */ }
            \\/* gone */
            \\@media screen { /*! e */ .y { f: g; } }
            \\
            ,
            .css = "/*! a\n * b */.x{b:c;/*! d */}@media screen{/*! e */.y{f:g}}\n",
        },
        // Only a media query list is shortened among at-rule preludes.
        .{
            .source =
            \\@import "b.css" screen and (min-width: 10px);
            \\@layer a, b;
            \\@media (width >= 64rem) and (height < 3px), print { a { b: c; } }
            \\@supports (a: b) or (c: d) { a { b: c; } }
            \\@container sidebar (min-width: 400px) and (max-width: 700px) { a { b: c; } }
            \\a:nth-of-type(10n + 1) > b { c: d; }
            \\@font-face { font-family: x; }
            \\
            ,
            .css = "@import\"b.css\"screen and (min-width: 10px);@layer a, b;@media(width >= 64rem)and (height < 3px),print{a{b:c}}@supports(a: b) or (c: d){a{b:c}}@container sidebar (min-width: 400px) and (max-width: 700px){a{b:c}}a:nth-of-type(10n + 1)>b{c:d}@font-face{font-family:x}\n",
        },
        // A value that is one interpolation stays as written in front of
        // nested properties and after a name made by interpolation.
        .{
            .source =
            \\$color: white;
            \\$v: calc(0.5px + 1%);
            \\a {
            \\  b: #{$color} { c: 1px; }
            \\  #{"d"}: #{$v};
            \\}
            \\
            ,
            .css = "a{b:white;b-c:1px;d:calc(0.5px + 1%)}\n",
        },
        // A value that is one interpolation stays as written whatever it
        // holds, and a brace in a comment does not end the interpolation.
        .{
            .source =
            \\$v: 1px, 2px;
            \\a {
            \\  b: #{$v};
            \\  c: #{white};
            \\  d: #{/* } */ 0.5em};
            \\  e: #{url(http://a/b), white};
            \\  f: (#{"0.5em"});
            \\}
            \\
            ,
            .css = "a{b:1px, 2px;c:white;d:0.5em;e:url(http://a/b), white;f:0.5em}\n",
        },
        // The space that ends an escape stays in an import URL.
        .{
            .source = "@import url(a\\ );\n@import url(  b.css  );\n",
            .css = "@import\"a\\ \";@import\"b.css\"\n",
        },
        // Comments on one line, and a comment in a custom property whose
        // name came from interpolation.
        .{
            .source =
            \\@use "sass:string";
            \\@function s($v) { @return string.unquote("#{$v}"); }
            \\x {
            \\  /*! c */ /*! d */
            \\  y: s(0.5rem);
            \\}
            \\a { #{"--x"}: #{"a/*keep*/b"}; }
            \\
            ,
            .css = "x{/*! c *//*! d */y:0.5rem}a{--x:a/*keep*/b}\n",
        },
        // A color is written in the shorter of its forms, whichever it had.
        .{
            .source =
            \\@use "sass:color";
            \\a {
            \\  b: hsl(40, 70%, 30%);
            \\  c: rgb(15%, 15%, 15%);
            \\  d: color.adjust(#abc, $lightness: -7%);
            \\  e: rgba(204, 204, 204, 0.5);
            \\  f: rgba(255, 255, 255, 0.2);
            \\  g: hsl(0, 0%, 100%);
            \\  h: hsla(24, 20%, 50%, 0.08);
            \\  i: 1px solid white;
            \\}
            \\
            ,
            .css = "a{b:rgb(51%,37%,9%);c:hsl(0,0%,15%);d:hsl(210,25%,66.3333333333%);e:hsla(0,0%,80%,.5);f:rgba(255,255,255,.2);g:#fff;h:rgba(60%,48%,40%,.08);i:1px solid #fff}\n",
        },
        // The arguments of a function stay as they are, except in a
        // calculation.
        .{
            .source =
            \\$w: white;
            \\a {
            \\  b: linear-gradient(to right, $w, transparent 0.5%);
            \\  c: translate3d(calc(var(--x) * -2), 0, 0.5px);
            \\  d: calc(0.375em - var(--w, 0.5em) * 2);
            \\  e: clamp(0.5px, 0.5vw + 1px, 2px);
            \\  f: rgb(var(--x), 0.1);
            \\  g: max(0.5px, 0.25px, var(--x));
            \\}
            \\
            ,
            .css = "a{b:linear-gradient(to right, white, transparent 0.5%);c:translate3d(calc(var(--x) * -2), 0, 0.5px);d:calc(.375em - var(--w, 0.5em)*2);e:clamp(.5px,.5vw + 1px,2px);f:rgb(var(--x), 0.1);g:max(.5px,.25px,var(--x))}\n",
        },
        // A value that is a string stays as it is, and a custom property
        // whose name comes from an interpolation is an ordinary declaration.
        .{
            .source =
            \\@use "sass:string";
            \\@function s($v) { @return string.unquote("#{$v}"); }
            \\@mixin v($name, $value) { #{"--" + $name}: #{$value}; }
            \\a {
            \\  b: s(0.875rem);
            \\  d: url(#{"x"}) 0.5em;
            \\  @include v(e, var(--f));
            \\  @include v(g, 0.5em transparent);
            \\  --h: 0.5em;
            \\  #{"--i"}: 0.5em, white;
            \\}
            \\
            ,
            .css = "a{b:0.875rem;d:url(x) .5em;--e:var(--f);--g:0.5em transparent;--h: 0.5em;--i:.5em,#fff}\n",
        },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const css = try compileSourceToCss(arena.allocator(), case.source, "", &.{}, .{ .output_style = .compressed });
        try std.testing.expectEqualStrings(case.css, css);
    }
}

test "api: compressed output keeps the empty block of an at-rule other than @media and @supports" {
    // Verified with the official CLI.
    const cases = [_]struct { source: []const u8, css: []const u8 }{
        .{ .source = "@font-face {}\n", .css = "@font-face{}\n" },
        .{ .source = "@keyframes k {}\n", .css = "@keyframes k{}\n" },
        .{ .source = "@media m {@font-face {}}\n", .css = "@media m{@font-face{}}\n" },
        .{ .source = "@foo {/* x */}\n", .css = "@foo{}\n" },
        .{ .source = "@MEDIA m {}\n", .css = "@MEDIA m{}\n" },
        .{ .source = "@media m {}\n", .css = "" },
        .{ .source = "@supports (a: b) {}\n", .css = "" },
        .{ .source = "@media m {@font-face {@at-root (with: media) {x {y: z}}}}\n", .css = "@media m{@font-face{}x{y:z}}\n" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const css = try compileSourceToCss(arena.allocator(), case.source, "", &.{}, .{ .output_style = .compressed });
        try std.testing.expectEqualStrings(case.css, css);
    }
}

test "api: compressed output writes a token the way its value says" {
    const cases = [_]struct { source: []const u8, path: []const u8 = "", css: []const u8 }{
        // A number that was rounded to be written loses its zero after a
        // minus sign too; one with ten decimals as they are keeps it. A
        // string in a list is written as it is, and a color in its
        // shortest form, worked out before its channels are rounded.
        .{
            .source =
            \\@use "sass:color";
            \\@function shadow($n) {
            \\  $val: 0px 0px transparent;
            \\  @for $i from 1 through $n {
            \\    $val: #{$val}, #{$i * 0.5}px #aaa;
            \\  }
            \\  @return $val;
            \\}
            \\a {
            \\  b: (0.3 - 0.375) * 1em 0.0333333333em -0.5em;
            \\  c: (0.3 - 0.375) * 1em;
            \\  d: 0.5 + rem 0.5rem;
            \\  e: shadow(2);
            \\  f: 1px solid color.mix(#6f42c1, white, 20.3%);
            \\  g: color.adjust(#26a69a, $lightness: 54.5%);
            \\  h: center / 0.4rem 0.5rem, 0.5 / 0.4, 0.5em/1foo-bar;
            \\  i: 0.5rem (0.5 + rem), -0.075em (0.3 - 0.375) * 1em;
            \\}
            \\
            ,
            .css = "a{b:-.075em 0.0333333333em -0.5em;c:-.075em;d:0.5rem .5rem;e:0px 0px transparent, 0.5px #aaa,1px #aaa;f:1px solid rgb(88.5364705882%,84.9541176471%,95.0643137255%);g:hsl(174.375,62.7450980392%,94.5%);h:center/0.4rem .5rem,.5/.4,.5em/1foo-bar;i:.5rem 0.5rem,-0.075em -.075em}\n",
        },
        // In a calculation kept in a variable, a number an interpolation
        // put there keeps its zero and one written beside it does not. A
        // string that reads as a comment is text.
        .{
            .source =
            \\$a: 0.375rem;
            \\$w: var(--w);
            \\@function add($x, $y) {
            \\  @return calc(#{$x} + #{$y});
            \\}
            \\$t: calc(
            \\  #{$a} - 1px -
            \\    #{$w} * 0.25
            \\);
            \\a {
            \\  b: add($a, $w);
            \\  c: add($a, 0.5px) 0.5em;
            \\  d: $t 0.75rem;
            \\  e: calc(#{$w} * 0.75);
            \\  e2: calc(#{"var(--x)"} * 0.5) calc(0.1234567891px + #{0.5});
            \\  f: var(--x, "/") #{"/* rtl:"} var(--y) #{"*/"};
            \\  g: #{"/* x */"};
            \\  #{"--h"}: #{0.5em} 0.5em, 0.5em;
            \\}
            \\
            ,
            .css = "a{b:calc(0.375rem + var(--w));c:calc(0.375rem + 0.5px) .5em;d:calc(0.375rem - 1px - var(--w)*.25) .75rem;e:calc(var(--w)*.75);e2:calc(var(--x)*.5) calc(0.1234567891px + 0.5);f:var(--x, \"/\") /* rtl: var(--y) */;g:/* x */;--h:0.5em .5em,.5em}\n",
        },
        // A string and the arguments of a function that is not a
        // calculation are left alone inside one. An item in brackets is
        // told apart from a string that reads the same.
        .{
            .source =
            \\$c: calc(#{"var(--w)"} * 0.5 + var(--x, "\\0.5", 0.5px));
            \\a {
            \\  b: $c;
            \\  c: [0.5 0.3] unquote("0.5"), 0.5em/1\26, [0.5/2];
            \\}
            \\
            ,
            .css = "a{b:calc(var(--w)*.5 + var(--x, \"\\\\0.5\", 0.5px));c:[.5 .3] 0.5,.5em/1\\&,[.5/2]}\n",
        },
        // A comment kept as text is copied whole, a color is told apart
        // from a string that reads the same, and the spaces of a string
        // inside a calculation do not hide it from its override.
        .{
            .source =
            \\$c: calc(#{0.5px} + var(--x, "a  b") * 0.25);
            \\a {
            \\  b: #{"/* ( */"};
            \\  c: 0.5em rgba(0, 0, 0, 0.5) unquote("rgba(0, 0, 0, 0.5)");
            \\  c2: white unquote("white") transparent unquote("transparent");
            \\  d: $c;
            \\}
            \\
            ,
            .css = "a{b:/* ( */;c:.5em rgba(0,0,0,.5) rgba(0, 0, 0, 0.5);c2:#fff white rgba(0,0,0,0) transparent;d:calc(0.5px + var(--x, \"a  b\")*.25)}\n",
        },
        // A string given to a calculation function is written as it is,
        // and so is what an interpolation put into a calculation written
        // in the declaration itself, whatever parentheses and spaces the
        // declaration ends up with.
        .{
            .source =
            \\$a: 0.375rem;
            \\$s: #{0.875}rem;
            \\@mixin c($w) {
            \\  left: calc(50% - (#{$w} * 0.5));
            \\}
            \\a {
            \\  b: clamp(13px, $s, 22px) min($s, 0.5px);
            \\  c: calc(#{$a}*2 + 0.5px);
            \\  d: calc(0.5px + #{$a}) 0.5em;
            \\  e: clamp(0.5px, 0.5vw + 1px, 2px);
            \\  @include c(1em);
            \\}
            \\
            ,
            .css = "a{b:clamp(13px,0.875rem,22px) min(0.875rem,.5px);c:calc(0.375rem*2 + .5px);d:calc(.5px + 0.375rem) .5em;e:clamp(.5px,.5vw + 1px,2px);left:calc(50% - 1em*.5)}\n",
        },
        // In plain CSS a hex color with an alpha channel is a color, an
        // `rgba()` of the stylesheet is not, and a number with ten
        // decimals keeps its zero.
        .{
            .source =
            \\a {
            \\  b: #00000040 #abcd;
            \\  c: 0.1428571429em 0.142857142em;
            \\  d: rgba(0, 0, 0, 0.25) white;
            \\}
            \\
            ,
            .path = "plain.css",
            .css = "a{b:rgba(0,0,0,.2509803922) rgba(170,187,204,.8666666667);c:0.1428571429em .142857142em;d:rgba(0, 0, 0, 0.25) white}\n",
        },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        const css = try compileSourceToCss(alloc, case.source, case.path, &.{}, .{ .output_style = .compressed });
        defer alloc.free(css);
        try std.testing.expectEqualStrings(case.css, css);
        // Expanded output never shows what is passed along for it.
        const expanded = try compileSourceToCss(alloc, case.source, case.path, &.{}, .{});
        defer alloc.free(expanded);
        try std.testing.expect(std.mem.indexOfAny(u8, expanded, &.{ 0x01, 0x02, 0x03, 0x04 }) == null);
    }
}

test "api: compressed output keeps a comment that is text" {
    const alloc = std.testing.allocator;
    const source =
        \\a {
        \\  --b: c
        \\    /*d*/e;
        \\  f: "g /* h */ i" /* j */ k;
        \\  --o: p /*{};("*/ white, q;
        \\  --r: url(s;t) /* {u}
        \\    v */ w\/*x;
        \\  --y: z\;
        \\    1 /*{*/ + 2;
        \\}
        \\l { m: url(#{"n;o"}) 0.5em; }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .output_style = .compressed });
    defer alloc.free(css);
    try std.testing.expectEqualStrings("a{--b: c /*d*/e;f:\"g /* h */ i\" k;--o: p /*{};(\"*/ white, q;--r: url(s;t) /* {u} v */ w\\/*x;--y: z\\; 1 /*{*/ + 2}l{m:url(n;o) .5em}\n", css);
}

test "api: compressed output leaves string contents alone and resets after an empty rule" {
    const alloc = std.testing.allocator;
    const source =
        \\a { b: "c {" "d ;}" ";}"; }
        \\e { /* f */ }
        \\:is(.g, .h) { i: j; }
        \\k { l: m\; }
        \\n { o: url(p;}) }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .output_style = .compressed });
    defer alloc.free(css);
    try std.testing.expectEqualStrings("a{b:\"c {\" \"d ;}\" \";}\"}:is(.g,.h){i:j}k{l:m\\;}n{o:url(p;})}\n", css);
}

test "api: a hex escape gets its space only where a selector name ends" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source =
        \\@use "sass:selector";
        \\:lang(\31), :not(.\31 ), :is(:lang(\32), .\33 ) { x: selector.append(".a\\20 "); }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{});
    try std.testing.expectEqualStrings(":lang(\\31), :not(.\\31 ), :is(:lang(\\32), .\\33 ) {\n  x: .a\\ ;\n}\n", css);
}

test "api: selector.nest returns a selector list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source =
        \\@use "sass:selector";
        \\@use "sass:meta";
        \\a { b: meta.type-of(selector.nest(".c", ".d")); e: meta.inspect(selector.nest(".c", ".d")); }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{});
    try std.testing.expectEqualStrings("a {\n  b: list;\n  e: (.c .d,);\n}\n", css);
}

test "api: compressed output drops an empty rule without its enclosing block" {
    const alloc = std.testing.allocator;
    const src =
        \\@media print { .w { /* x */ } .w a { b: c; } }
        \\@media print { a { b: c; } d { } }
        \\e { f: g; h { } }
        \\[style*="display: none;"] { /* x */ }
        \\[data-x="a{b"] { }
        \\.i\;j { }
        \\k { l: url(a;b); n: o; }
        \\@supports (content: "a;b") { .w { /* x */ } }
    ;
    const css = try compileSourceToCss(alloc, src, "", &.{}, .{ .output_style = .compressed });
    defer alloc.free(css);
    try std.testing.expectEqualStrings("@media print{.w a{b:c}}@media print{a{b:c}}e{f:g}k{l:url(a;b);n:o}\n", css);
}

test "api: numbers written with a slash follow the parentheses the official CLI sees" {
    const alloc = std.testing.allocator;
    // Inside parentheses `1/2` is a division; a call and brackets pass
    // that on. The second item of a space-separated list ends it for the
    // rest of the parentheses, and the list is read again from its first
    // item when that item was simple.
    const source =
        \\a {
        \\  b: foo(1/2/x) (foo(1/2/x)) (foo(1/2/x) b);
        \\  c: (a 1/2/x) (1/2/x a) (1/2/x a 1/2/y);
        \\  d: (1/2/x foo(1/2/y)) (1+2 foo(1/2/y));
        \\  e: (a (1/2/x)) (a (b 1/2/x)) ((a 1/2/x) 1/2/y);
        \\  f: [1/2/x] ([1/2/x]) (a [1/2/x]);
        \\  g: (a b, 1/2/x) (1/2/x, 1/2/y);
        \\  h: (nth(1/2/x 1, 1) b) (if(true, 1/2/x, 0) b);
        \\  i: (1/2/x, foo(1/2/y) b) (1/x foo(1/2/y));
        \\  j: (a), 1/2/x;
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  b: foo(1/2/x) foo(0.5/x) foo(1/2/x) b;
        \\  c: a 1/2/x 0.5/x a 0.5/x a 1/2/y;
        \\  d: 0.5/x foo(0.5/y) 3 foo(0.5/y);
        \\  e: a 0.5/x a b 1/2/x a 1/2/x 1/2/y;
        \\  f: [1/2/x] [0.5/x] a [1/2/x];
        \\  g: a b, 1/2/x 0.5/x, 0.5/y;
        \\  h: 0.5/x b 1/2/x b;
        \\  i: 0.5/x, foo(1/2/y) b 1/x foo(1/2/y);
        \\  j: a, 1/2/x;
        \\}
        \\
    , css);
}

test "api: nested lists in parentheses are followed once each" {
    const alloc = std.testing.allocator;
    // Every level is read again when its second item comes; what is
    // nested in it is not followed anew each time.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try source.appendSlice(alloc, "a {b: ");
    try source.appendNTimes(alloc, '(', 40);
    try source.appendSlice(alloc, "foo(1/2/x)");
    for (0..40) |_| try source.appendSlice(alloc, " b)");
    try source.appendSlice(alloc, "}\n");
    const css = try compileSourceToCss(alloc, source.items, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expect(std.mem.startsWith(u8, css, "a {\n  b: foo(1/2/x) b b"));
}

test "api: numbers written with a slash stay that text in front of something else" {
    const alloc = std.testing.allocator;
    // Outside parentheses `1/2` is still `1/2` when what it is divided by
    // is not a number. In parentheses, on the right of an operator, and
    // through a variable it is 0.5.
    const source =
        \\@use "sass:map";
        \\@function f() {
        \\  @return 1/2/x;
        \\}
        \\@mixin m($a) {
        \\  m: $a;
        \\}
        \\$v: 1/2;
        \\a {
        \\  b: 1 / 2 / auto;
        \\  c: 1/2/3/x 1px/2px/"y", -1/2/x;
        \\  d: 1.0/2.50/x 6/3/x/2/4;
        \\  e: (1/2/x) (1/2)/x $v/x;
        \\  f: (1/2/x, 1/2/y) foo((1/2/x));
        \\  g: f() [1/2/x] 1/2/x + y;
        \\  h: map.get((k: 1/2/x), k) y + 1/2/x;
        \\  i: 1/2/3 1/2 + x "0.5/x" == 1/2/x;
        \\  @include m(1/2/x);
        \\}
        \\@if 1/2/x == "1/2/x" {
        \\  j {
        \\    k: l;
        \\  }
        \\}
        \\@if 1/2/"x" == '1/2/"x"' {
        \\  m {
        \\    n: 1/2/"x";
        \\  }
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  b: 1/2/auto;
        \\  c: 1/2/3/x 1px/2px/"y", -1/2/x;
        \\  d: 1/2.5/x 6/3/x/2/4;
        \\  e: 0.5/x 0.5/x 0.5/x;
        \\  f: 0.5/x, 0.5/y foo(0.5/x);
        \\  g: 1/2/x [1/2/x] 1/2/xy;
        \\  h: 0.5/x y0.5/x;
        \\  i: 1/2/3 0.5x true;
        \\  m: 1/2/x;
        \\}
        \\
        \\j {
        \\  k: l;
        \\}
        \\
        \\m {
        \\  n: 1/2/"x";
        \\}
        \\
    , css);
}

test "api: lists made by built-in functions are freed" {
    // `std.testing.allocator` reports what is still allocated at the end.
    const alloc = std.testing.allocator;
    const source =
        \\@use "sass:list";
        \\@use "sass:map";
        \\@use "sass:selector";
        \\@use "sass:string";
        \\@use "sass:color";
        \\$m: map.merge((a: 1), (b: 2));
        \\a {
        \\  b: list.append(1 2, 3);
        \\  c: list.join(1 2, 3 4);
        \\  d: list.zip(1 2, 3 4);
        \\  e: map.keys($m);
        \\  f: map.values(map.remove($m, a));
        \\  g: selector.nest(".a", ".b");
        \\  h: selector.parse(".a .b, .c");
        \\  i: string.split("a b", " ");
        \\  j: list.set-nth(1 2 3, 2, 4);
        \\  k: list.slash(1, 2);
        \\  l: color.to-space(#abc, hsl);
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expect(std.mem.indexOf(u8, css, "b: 1 2 3;") != null);

    var mapped = try compileSourceToCssWithSourceMap(alloc, source, "", &.{}, null, .{});
    defer mapped.deinit(alloc);
    try std.testing.expectEqualStrings(css, mapped.css);
}

test "api: a failed copy of the result is reported as an error diagnostic" {
    const Counter = struct {
        fn sink(diag: *const Diagnostic, ctx: ?*anyopaque) void {
            const errors: *usize = @ptrCast(@alignCast(ctx.?));
            if (diag.level == .err) errors.* += 1;
        }
    };
    const source = "a { b: c; }\n";

    // The copy handed back to the caller is the last allocation of a
    // compile, so failing that one leaves the compile itself intact.
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const css = try compileSourceToCss(counting.allocator(), source, "", &.{}, .{});
    counting.allocator().free(css);
    const map_start = counting.alloc_index;
    const mapped = try compileSourceToCssWithSourceMap(counting.allocator(), source, "", &.{}, null, .{});
    const map_allocs = counting.alloc_index - map_start;
    counting.allocator().free(mapped.css);
    counting.allocator().free(mapped.source_map_json);

    var errors: usize = 0;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = map_start - 1 });
    try std.testing.expectError(error.OutOfMemory, compileSourceToCss(failing.allocator(), source, "", &.{}, .{
        .diagnostic_sink = Counter.sink,
        .diagnostic_ctx = &errors,
    }));
    try std.testing.expectEqual(@as(usize, 1), errors);

    // The CSS copy and the source map copy are the last two allocations.
    for ([_]usize{ map_allocs - 2, map_allocs - 1 }) |fail_index| {
        errors = 0;
        var failing_map = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, compileSourceToCssWithSourceMap(failing_map.allocator(), source, "", &.{}, null, .{
            .diagnostic_sink = Counter.sink,
            .diagnostic_ctx = &errors,
        }));
        try std.testing.expectEqual(@as(usize, 1), errors);
    }
}

test "api: @extend covers every combination of a repeated target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source =
        \\@use "sass:selector";
        \\.a + .a { x: y; }
        \\.b .c .b { x: y; }
        \\%p > %p { x: y; }
        \\.f { @extend .a; }
        \\.g { @extend .b; }
        \\.h { @extend .c; }
        \\.i, .j { @extend %p; }
        \\k {
        \\  l: selector.extend(".m .m", ".m", ".n .o");
        \\  p: selector.replace(".m .m", ".m", ".n");
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{});
    try std.testing.expectEqualStrings(
        \\.a + .a, .f + .a, .a + .f, .f + .f {
        \\  x: y;
        \\}
        \\
        \\.b .c .b, .b .h .b, .g .c .b, .g .h .b, .b .c .g, .b .h .g, .g .c .g, .g .h .g {
        \\  x: y;
        \\}
        \\
        \\.i > .i, .j > .i, .i > .j, .j > .j {
        \\  x: y;
        \\}
        \\
        \\k {
        \\  l: .m .m, .n .o .m, .m .n .o, .n .m .o, .n .o .o;
        \\  p: .n .n;
        \\}
        \\
    , css);
}

test "api: a repeated @extend target leaves out covered extenders and keeps sibling combinators" {
    const alloc = std.testing.allocator;
    const source =
        \\.a .a { x: y; }
        \\.b .b { x: y; }
        \\.c .c { x: y; }
        \\.q .f, .f { @extend .a; }
        \\.g + .h { @extend .b; }
        \\.i, #j.i { @extend .c; }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.a .a, .f .a, .a .f, .f .f {
        \\  x: y;
        \\}
        \\
        \\.b .b, .g + .h .b, .b .g + .h, .g + .h .g + .h {
        \\  x: y;
        \\}
        \\
        \\.c .c, .i .c, #j.i .c, .c .i, .i .i, #j.i .i, .c #j.i, .i #j.i {
        \\  x: y;
        \\}
        \\
    , css);
}

test "api: a repeated @extend target leaves out results another result covers" {
    const alloc = std.testing.allocator;
    const source =
        \\.a .a { x: y; }
        \\.f:hover, .g .f { @extend .a; }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{});
    defer alloc.free(css);
    // `.g .f .f:hover` and `.g .f:hover .f` are covered by `.g .f .f`.
    try std.testing.expectEqualStrings(
        \\.a .a, .f:hover .a, .g .f .a, .a .f:hover, .f:hover .f:hover, .a .g .f, .g .a .f, .f:hover .g .f, .g .f .f {
        \\  x: y;
        \\}
        \\
    , css);
}

test "api: a covered @extend result is judged by the extensions applied to it" {
    const alloc = std.testing.allocator;
    // `#q` comes with a later rule, so it does not keep `.g .f .f:hover`.
    const source =
        \\.a .a { x: y; }
        \\.f:hover, .g .f { @extend .a; }
        \\#q { @extend .a; }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.a .a, #q .a, .a #q, #q #q, .f:hover .a, .f:hover #q, .g .f .a, .g .f #q, .a .f:hover, #q .f:hover, .f:hover .f:hover, .a .g .f, #q .g .f, .g .a .f, .g #q .f, .f:hover .g .f, .g .f .f {
        \\  x: y;
        \\}
        \\
    , css);
}

test "api: covered @extend results are left out after each extension" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { source: []const u8, selectors: usize, covered_kept: bool }{
        // One extension, 109 results: too many to compare.
        .{
            .source =
            \\.a .a { x: y; }
            \\.f:hover, .g .f, .h1, .h2, .h3, .h4, .h5, .h6, .h7 { @extend .a; }
            \\
            ,
            .selectors = 109,
            .covered_kept = true,
        },
        // The first extension makes 9 results and loses two of them.
        .{
            .source =
            \\.a .a { x: y; }
            \\.f:hover, .g .f { @extend .a; }
            \\.h1, .h2, .h3, .h4, .h5, .h6, .h7 { @extend .a; }
            \\
            ,
            .selectors = 107,
            .covered_kept = false,
        },
        // The second extension brings the list to 109 results.
        .{
            .source =
            \\.a .a { x: y; }
            \\.h1, .h2, .h3, .h4, .h5, .h6, .h7 { @extend .a; }
            \\.f:hover, .g .f { @extend .a; }
            \\
            ,
            .selectors = 109,
            .covered_kept = true,
        },
    };
    for (cases) |case| {
        const css = try compileSourceToCss(alloc, case.source, "", &.{}, .{});
        defer alloc.free(css);
        const prelude = css[0 .. std.mem.indexOf(u8, css, " {") orelse return error.TestUnexpectedResult];
        try std.testing.expectEqual(case.selectors, std.mem.count(u8, prelude, ", ") + 1);
        try std.testing.expectEqual(case.covered_kept, std.mem.indexOf(u8, prelude, ", .g .f .f:hover,") != null);
    }
}

test "api: a covered @extend result stays where covering is not a plain match" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { source: []const u8, kept: []const u8 }{
        // A child combinator.
        .{ .source = ".a .a { x: y; }\n.k .f > a, .f { @extend .a; }\n", .kept = ", .k .f > a .f > a," },
        // `*` leaves no trace in what it is unified with.
        .{ .source = ".a.b .a.b { x: y; }\n.f:hover, #x *.f:hover { @extend .a; }\n", .kept = ", #x .b.f:hover .b.f:hover," },
        .{ .source = "div.a div.a { x: y; }\n.f:hover, #x *|div.f:hover { @extend .a; }\n", .kept = ", #x div.f:hover div.f:hover," },
        // Unifying with `.a.f` and `.a.g` makes compounds that cover others.
        .{ .source = ".a.f .a.g { x: y; }\n.f .g { @extend .a; }\n", .kept = ", .f .f.g .a.g," },
        // The ancestor `.f` of one extender is what another one ends with.
        .{ .source = ".a .a .a { x: y; }\n.f :hover, .f, .g.h, .f.k { @extend .a; }\n", .kept = ", .a .a .f :hover," },
        // The ancestors `.g` and `.f.g.k` of two extenders cover each other.
        .{ .source = ".a .a { x: y; }\n.f.g.k .h, .g .h, .x .h { @extend .a; }\n", .kept = ", .x .h .f.g.k .h," },
        // With three places not every combination is made.
        .{ .source = ".a .a .a { x: y; }\nspan, .k :hover, .d span { @extend .a; }\n", .kept = ", .d .k :hover span .a," },
        // `:where()` adds no specificity.
        .{ .source = ".a .a { x: y; }\n.f:hover, .g :where(.f) { @extend .a; }\n", .kept = ", .g :where(.f) .f:hover," },
    };
    for (cases) |case| {
        const css = try compileSourceToCss(alloc, case.source, "", &.{}, .{});
        defer alloc.free(css);
        try std.testing.expect(std.mem.indexOf(u8, css, case.kept) != null);
    }
}

test "api: an ancestor the extender's last compound matches is not shared" {
    const alloc = std.testing.allocator;
    const css = try compileSourceToCss(alloc, ".a .a { x: y; }\ndiv .f + div { @extend .a; }\n", "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expect(std.mem.indexOf(u8, css, ", div .f + div .f + div") == null);
}

test "api: an extender's ancestors are not shared past a sibling combinator" {
    const alloc = std.testing.allocator;
    const css = try compileSourceToCss(alloc, ".p + .a .a { x: y; }\n.x .f + .g ~ .h { @extend .a; }\n", "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expect(std.mem.indexOf(u8, css, ".x .f .g ~ .p + .h .f + .g ~ .h") == null);
}

test "api: an extender's ancestors are shared only when it is the sole extender" {
    const alloc = std.testing.allocator;
    const css = try compileSourceToCss(alloc, ".a .a { x: y; }\n.g { @extend .a; }\n.x .f + .g { @extend .a; }\n", "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expect(std.mem.indexOf(u8, css, ".x .f + .g .f + .g") == null);
}

test "api: an extender with ancestors and a sibling joins a repeated @extend target" {
    const alloc = std.testing.allocator;
    const source =
        \\.x .p .a .a { x: y; }
        \\.x .f + .g { @extend .a; }
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{});
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.x .p .a .a, .x .p .f + .g .a, .x .p .a .f + .g, .x .p .f + .g .f + .g {
        \\  x: y;
        \\}
        \\
    , css);
}

test "api: a signed number right after a word is added to it" {
    const alloc = std.testing.allocator;
    // `x+1` is `x` plus 1, not one word. A unicode range stays as it is.
    const source =
        \\$v: 2;
        \\a {
        \\  b: x+1 x+1px 2 x+0.4rem;
        \\  c: x+y+1 a, b+1;
        \\  d: n+1 2n+1 -n+1;
        \\  e: x-1 x+$v $v+1 1+x;
        \\  f: U+26 u+1F;
        \\  g: x+1 !important;
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  b: x1 x1px 2 x0.4rem;
        \\  c: xy1 a, b1;
        \\  d: n1 3n -n1;
        \\  e: x-1 x2 3 1x;
        \\  f: U+26 u+1F;
        \\  g: x1 !important;
        \\}
        \\
    , css);
}

test "api: a selector nests :is() more than 32 levels deep" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // The official CLI writes the selector as it is, at any depth.
    var src: std.ArrayList(u8) = .empty;
    for (0..40) |_| try src.appendSlice(alloc, ":is(");
    try src.append(alloc, 'a');
    for (0..40) |_| try src.append(alloc, ')');
    const selector = try alloc.dupe(u8, src.items);
    try src.appendSlice(alloc, "{x:y}");
    const css = try compileSourceToCss(alloc, src.items, "", &.{}, .{});
    try std.testing.expectEqualStrings(try std.mem.concat(alloc, u8, &.{ selector, " {\n  x: y;\n}\n" }), css);
}

test "api: a target repeated in ten compounds is extended in every combination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source =
        \\.p0 .a .p1 .a .p2 .a .p3 .a .p4 .a .p5 .a .p6 .a .p7 .a .p8 .a .p9 .a { x: y; }
        \\.x .f { @extend .a; }
        \\
    ;
    // Weaving 2047 selectors of twenty compounds each takes more than the
    // default selector budget.
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .limits = .{ .max_selector_candidates = 1_000_000 } });
    // The official CLI writes the original and 2046 more: every way of
    // taking `.x .f` for some of the ten, woven. A list this long is not
    // trimmed.
    const selector_list = css[0..std.mem.indexOfScalar(u8, css, '{').?];
    try std.testing.expectEqual(@as(usize, 2047), std.mem.count(u8, selector_list, ", ") + 1);
    try std.testing.expect(std.mem.startsWith(u8, selector_list, ".p0 .a .p1 .a .p2 .a .p3 .a .p4 .a .p5 .a .p6 .a .p7 .a .p8 .a .p9 .a, .p0 .x .f .p1 .a "));
}

test "api: @extend is not applied again to what it produced" {
    const alloc = std.testing.allocator;
    // `.c + .g` extends `.c`. In `.a .c + .g` the `.c` is the extender's
    // own, also once another extension has changed the selector.
    const source =
        \\.a .c {x: 1}
        \\.c + .g {@extend .c}
        \\.q {@extend .a}
        \\.d:hover {y: 2}
        \\.y.d > .h {@extend .d}
        \\.z {@extend .h}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.a .c, .q .c, .a .c + .g, .q .c + .g {
        \\  x: 1;
        \\}
        \\
        \\.d:hover, .y.d > .h:hover, .y.d > .z:hover {
        \\  y: 2;
        \\}
        \\
    , css);
}

test "api: is-superselector follows the official CLI on :not(), :is(), and the universal selector" {
    const alloc = std.testing.allocator;
    const source =
        \\@use "sass:selector";
        \\@function s($a, $b) {
        \\  @return selector.is-superselector($a, $b);
        \\}
        \\a {
        \\  not: s(":not(.c)", ".d .e") s(":not(.c)", "b:not(.c)") s(":not(.c.d)", ":not(.c)") s(":not(.c, .d)", ":not(.c)") s(":not(.c, .d)", ":not(.c):not(.d)") s(":not(a)", "b") s(":not(.c)", ":not(.c)::before");
        \\  is: s(":is(.c)", ":any(.c)") s(":is(.c, .d)", ":any(.c, .d)") s(":is(.c, .d)", ".e:is(.c, .d)") s(".c", ":is(.c, .d)") s(".c", ":is(.c.d, .c.e)") s(".d", ":is(.c .d)") s("a", ":is(a.c)");
        \\  nth: s(".c", ":nth-child(2n of .c.d)") s(".c", ":nth-child(2n of .c, .d)");
        \\  universal: s("*", ".c") s("*.c", ".c") s("*.c", "a.c") s("*.c", ".c.d") s("*:is(.c)", ".c") s("*:hover", ":hover");
        \\  namespace: s(":not(*|a)", "a") s(":not(ns|*)", "ns|a") s(":not(#i)", "#j");
        \\}
        \\.a .a {
        \\  x: y;
        \\}
        \\.c, :is(.c, .d) {
        \\  @extend .a;
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\a {
        \\  not: false true true false true true false;
        \\  is: true false true false true true true;
        \\  nth: true false;
        \\  universal: true false true true true false;
        \\  namespace: true false true;
        \\}
        \\
        \\.a .a, :is(.c, .d) .a, .a :is(.c, .d), :is(.c, .d) :is(.c, .d) {
        \\  x: y;
        \\}
        \\
    , css);
}

test "api: @extend leaves out a result its original covers" {
    const alloc = std.testing.allocator;
    // An extender that has the target itself only adds to the compound.
    // The result is left out when the original is at least as specific
    // as the extender; `selector.replace()` has no original to keep.
    const source =
        \\@use "sass:selector";
        \\:focus.c {x: 1}
        \\b.c {@extend .c}
        \\.e {y: 2}
        \\b.e {@extend .e}
        \\:focus.f {z: 3}
        \\.g .h .f {@extend .f}
        \\.i .f {@extend .f}
        \\.j:where(#x) {w: 4}
        \\.k.j {@extend .j}
        \\.l .m {v: 5}
        \\.n .m {@extend .m}
        \\:focus.o {u: 6}
        \\.o:nth-child(2n of .p) {@extend .o}
        \\.q:before {t: 7}
        \\.r .q {@extend .q}
        \\a {r: selector.replace("foo.bar", "foo", "foo[baz]")}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\:focus.c {
        \\  x: 1;
        \\}
        \\
        \\.e, b.e {
        \\  y: 2;
        \\}
        \\
        \\:focus.f, .g .h .f:focus {
        \\  z: 3;
        \\}
        \\
        \\.j:where(#x), .k.j:where(#x) {
        \\  w: 4;
        \\}
        \\
        \\.l .m {
        \\  v: 5;
        \\}
        \\
        \\:focus.o, .o:focus:nth-child(2n of .p) {
        \\  u: 6;
        \\}
        \\
        \\.q:before, .r .q:before {
        \\  t: 7;
        \\}
        \\
        \\a {
        \\  r: foo.bar[baz];
        \\}
        \\
    , css);
}

test "api: @extend follows the specification's model as the official CLI applies it" {
    const alloc = std.testing.allocator;
    // In order: a rule before its `@extend`s, a rule after them, an
    // extender that is extended, parents woven by their combinators, a
    // result kept for its extender's specificity, a target repeated in an
    // extender, selectors that differ only in how they are written, an
    // extender as written beside one that covers it, and the line a
    // repeated selector is written on. Then the superselector test front
    // to back, a pseudo-element with something after it, and an extender
    // that ends with a combinator.
    const source =
        \\@use "sass:selector";
        \\.a1.b1 {x: 0}
        \\.x1 {@extend .a1}
        \\.y1 {@extend .b1}
        \\.x2 {@extend .a2}
        \\.y2 {@extend .b2}
        \\.a2.b2 {x: 1}
        \\.f3 {x: 2}
        \\.d3 {@extend .f3}
        \\.d3.g3 {@extend .d3}
        \\.a4 > .d4 {x: 3}
        \\.i4 ~ .k4 + .x4 {@extend .d4}
        \\.x5.y5.z5 {@extend .a5}
        \\.a5.k5, .x5.k5 {x: 4}
        \\.c6 .c6 .c6 {@extend .c6}
        \\.h6 {@extend .c6}
        \\.z6.c6 {x: 5}
        \\.x7 {@extend .a7}
        \\.a7, .b7.c7, .c7.b7 {x: 6}
        \\:is(.z8, .y8) {@extend .a8}
        \\.z8 {@extend .a8}
        \\.a8 {x: 7}
        \\.btn9,
        \\.btn9-floating,
        \\.btn9-large {x: 8}
        \\.btn9-large {@extend .btn9}
        \\t {
        \\  a: selector.is-superselector(".a .x", ".a.e + .a.b .x");
        \\  b: selector.is-superselector("::foo", "::foo.baz");
        \\  c: selector.extend(".c.x .d", ".c", ".e >");
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.a1.b1, .a1.y1, .b1.x1, .x1.y1 {
        \\  x: 0;
        \\}
        \\
        \\.a2.b2, .b2.x2, .a2.y2, .x2.y2 {
        \\  x: 1;
        \\}
        \\
        \\.f3, .d3, .d3.g3 {
        \\  x: 2;
        \\}
        \\
        \\.a4 > .d4, .a4 > .i4 ~ .k4 + .x4 {
        \\  x: 3;
        \\}
        \\
        \\.a5.k5, .k5.x5.y5.z5, .x5.k5 {
        \\  x: 4;
        \\}
        \\
        \\.z6.c6, .c6 .c6 .z6.c6, .z6.h6, .h6 .c6 .z6.c6, .c6 .h6 .z6.c6, .h6 .h6 .z6.c6, .c6 .c6 .z6.h6, .h6 .c6 .z6.h6, .c6 .h6 .z6.h6 {
        \\  x: 5;
        \\}
        \\
        \\.a7, .x7, .b7.c7, .c7.b7 {
        \\  x: 6;
        \\}
        \\
        \\.a8, :is(.z8, .y8), .z8 {
        \\  x: 7;
        \\}
        \\
        \\.btn9,
        \\.btn9-large,
        \\.btn9-floating {
        \\  x: 8;
        \\}
        \\
        \\t {
        \\  a: false;
        \\  b: true;
        \\  c: .c.x .d, .x.e > .d;
        \\}
        \\
    , css);
}

test "api: @extend keeps where a selector came from, and when its rule was entered" {
    const alloc = std.testing.allocator;
    // An extender whose `:not()` gains a selector stays beside the changed
    // one; parents shared with the extender keep the extender's
    // specificity; a rule set aside by `@at-root` still counts the
    // `@extend`s from when it was entered. Then `selector.extend()` and
    // `selector.replace()` with two extendees that begin alike.
    const source =
        \\@use "sass:selector";
        \\:not(.a1) {@extend .b1}
        \\.c1 {@extend .a1}
        \\.b1 {x: 0}
        \\.a2.b2 .x2.t2, .x2 {x: 1}
        \\.a2.b2 * {@extend .t2}
        \\.a3.b3 {
        \\  @at-root {
        \\    .x3 {@extend .a3}
        \\    .y3 {@extend .b3}
        \\  }
        \\  x: 2;
        \\}
        \\t {
        \\  a: selector.extend(".a.c", ".a.b, .a.c", ".x");
        \\  b: selector.replace(".a.c", ".a.b, .a.c", ".x");
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.b1, :not(.a1), :not(.a1):not(.c1) {
        \\  x: 0;
        \\}
        \\
        \\.a2.b2 .x2.t2, .a2.b2 .x2, .x2 {
        \\  x: 1;
        \\}
        \\
        \\.a3.b3, .a3.y3, .b3.x3, .x3.y3 {
        \\  x: 2;
        \\}
        \\
        \\t {
        \\  a: .a.c, .x;
        \\  b: .x;
        \\}
        \\
    , css);
}

test "api: @extend keeps the results of an extender extended by itself" {
    const alloc = std.testing.allocator;
    // The results of a compound followed by `>` are not trimmed among
    // themselves, and what comes of a written extender is not trimmed
    // where it stands alone.
    const source =
        \\.d1 {x: 0}
        \\.f1.c1 > .k1 {@extend .d1}
        \\.d1 .m1.f1 {@extend .f1}
        \\.c2 .t2 {x: 1}
        \\.c2 + .q2 {@extend %p2 !optional}
        \\.a2.c2 ~ .k2 .i2 {@extend .c2}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.d1, .f1.c1 > .k1, .f1.c1 > .k1 .c1.m1.f1 > .k1, .f1.c1 > .k1 .c1.m1.f1 > .k1 .c1.m1.f1 > .k1 {
        \\  x: 0;
        \\}
        \\
        \\.c2 .t2, .a2.c2 ~ .k2 .i2 .t2, .a2.c2 ~ .k2 .a2.i2 ~ .k2 .i2 .t2 {
        \\  x: 1;
        \\}
        \\
    , css);
}

test "api: an @extend finds its target where the extension holds it" {
    const alloc = std.testing.allocator;
    // `:is(.a)` is extended by `.y` before `.x` looks for it, so `.x` does
    // not find it.
    const missing =
        \\.x {@extend :is(.a)}
        \\.y {@extend .a}
        \\:is(.a) {x: y}
        \\
    ;
    try std.testing.expectError(error.SassError, compileSourceToCss(alloc, missing, "", &.{}, .{ .quiet = true }));

    // Written again as optional in the same rule, it is still mandatory.
    const repeated =
        \\.x {@extend :is(.a) !optional; @extend :is(.a)}
        \\.y {@extend .a}
        \\:is(.a) {x: y}
        \\
    ;
    try std.testing.expectError(error.SassError, compileSourceToCss(alloc, repeated, "", &.{}, .{ .quiet = true }));

    // A selector with two combinators in a row is left alone, but a
    // target in it, in a pseudo-class argument too, is found.
    const left_alone =
        \\.x {@extend .a}
        \\:is(.a) > > .b {x: y}
        \\
    ;
    const css = try compileSourceToCss(alloc, left_alone, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings("", css);
}

test "api: selector functions take their extendees one after the other" {
    const alloc = std.testing.allocator;
    // Also: the rule of an `@extend` holds its own target, and a selector
    // written twice is dropped only next to its repeat.
    const source =
        \\@use "sass:selector";
        \\.f .g {@extend .f}
        \\.a.c, .a.c {x: 0}
        \\.z {@extend .a}
        \\a {
        \\  r1: selector.replace(".a.b.c", ".a.b, .a.c", ".x");
        \\  r2: selector.replace(".c", ".c", ".x, .c");
        \\  r3: selector.replace(".c, .c.b", ".a, .b", ".x, .c .y .c");
        \\  r4: selector.replace(".a.b, .c", ".a", ".c");
        \\  r5: selector.replace(".a, .a", ".a", ".x, .z");
        \\  r6: selector.replace(".c.a", ".c, .c", ".y.c > .x + .c");
        \\  r7: selector.replace(".d > .b.c > .a.d", ".a", ".q, .a ~ .x > .q");
        \\  e1: selector.extend(".a.b", ".c.b, .a.b", ".x + .x.a");
        \\  e2: selector.extend(".c, .a, .c", ".a", ".x");
        \\  e3: selector.extend(".c, .c, .a", ".a", ".x");
        \\  e4: selector.extend(".d > .b > .a", ".a", ".y ~ .b > .a.z");
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.a.c, .c.z, .a.c {
        \\  x: 0;
        \\}
        \\
        \\a {
        \\  r1: .c.x;
        \\  r2: .x, .c;
        \\  r3: .c, .c.x;
        \\  r4: .b.c, .c;
        \\  r5: .x, .z, .x;
        \\  r6: .y.c > .x + .y.c > .x + .a.c;
        \\  r7: .d > .b.c > .d.q;
        \\  e1: .a.b, .x + .a.x;
        \\  e2: .c, .a, .x, .c;
        \\  e3: .c, .a, .x;
        \\  e4: .d > .b > .a, .d > .y ~ .b > .a.z;
        \\}
        \\
    , css);
}

test "api: @extend across modules keeps repeats and credits every @extend" {
    const alloc = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeApiTmpFileAll(&tmp_dir, "_repeats.scss",
        \\.a.c, .a.c {x: 0}
        \\.c, .a, .c {x: 1}
    );
    try writeApiTmpFileAll(&tmp_dir, "_target.scss",
        \\.t {x: y}
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);

    const repeats = try compileSourceToCss(alloc,
        \\@use "repeats";
        \\.z {@extend .a}
    , entry_path, &.{}, .{ .quiet = true });
    defer alloc.free(repeats);
    try std.testing.expectEqualStrings(
        \\.a.c, .c.z, .a.c {
        \\  x: 0;
        \\}
        \\
        \\.c, .a, .z, .c {
        \\  x: 1;
        \\}
        \\
    , repeats);

    // Two `@extend`s whose extenders end up the same both found `.t`,
    // also through the extender that a later `@extend` makes of it.
    const credited = try compileSourceToCss(alloc,
        \\@use "target";
        \\.b {@extend .a}
        \\.x:is(.a) {@extend .t}
        \\.x:is(.a, .b) {@extend .t}
        \\.c {@extend .a}
    , entry_path, &.{}, .{ .quiet = true });
    defer alloc.free(credited);
    try std.testing.expectEqualStrings(
        \\.t, .x:is(.a, .c, .b) {
        \\  x: y;
        \\}
        \\
    , credited);

    // The same when the extender made later is the one written first.
    const credited_back = try compileSourceToCss(alloc,
        \\@use "target";
        \\.x:is(.a, .b) {@extend .t}
        \\.x:is(.a) {@extend .t}
        \\.b {@extend .a}
    , entry_path, &.{}, .{ .quiet = true });
    defer alloc.free(credited_back);
    try std.testing.expectEqualStrings(
        \\.t, .x:is(.a, .b) {
        \\  x: y;
        \\}
        \\
    , credited_back);
}

test "api: a selector with an escaped space is extended like any other" {
    const alloc = std.testing.allocator;
    const css = try compileSourceToCss(alloc,
        \\.a.foo\ bar {x: y}
        \\.x {@extend .a}
        \\
    , "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.a.foo\ bar, .foo\ bar.x {
        \\  x: y;
        \\}
        \\
    , css);
}

test "api: selector.unify() unifies and weaves as @extend does" {
    const alloc = std.testing.allocator;
    // `:host` by itself, what follows a pseudo-element, a `*` that is not
    // first, a root on one side or both, and repeats in the result.
    const source =
        \\@use "sass:selector";
        \\.c:host(.x):is(.r) {x: 2}
        \\.d:is(.q) {@extend .c}
        \\.m:hover {x: 7}
        \\.n::after:hover {@extend .m}
        \\a {
        \\  h1: selector.unify(":host(.x)", ":is(.q)");
        \\  h2: selector.unify(":host(.x):is(.r)", ":is(.q)");
        \\  h3: selector.unify(".a:host", ".b");
        \\  h4: selector.unify(":host", "a.b");
        \\  h5: selector.unify(":host:hover", ":focus");
        \\  e1: selector.unify(":hover", "::after:hover");
        \\  e2: selector.unify("::after:hover", ":hover");
        \\  e3: selector.unify(":hover", "::after.a");
        \\  e4: selector.unify(".a*:focus", ":before:host-context(.y):is(.a)");
        \\  t1: selector.unify("#j*", "a");
        \\  r1: selector.unify(":root ~ .x .a", ".y .b");
        \\  r2: selector.unify(":root ~ .x .a", ":root .y .b");
        \\  r3: selector.unify(":root .x .a", ":scope .y .b");
        \\  r4: selector.unify(":root ~ .a", ".y .b");
        \\  r5: selector.unify(":root ~ .x .a", ".x .b");
        \\  l1: selector.unify(":scope, .p", "[x], [x]");
        \\  c1: selector.unify(".a > > .b", ".c");
        \\  c2: selector.unify("::before::marker .a", "::before::marker .b");
        \\  c3: selector.unify(".a >", ".c");
        \\  c4: selector.unify(".a >", ".c ~");
        \\  c5: selector.unify(".x .a >", ".y .c");
        \\}
        \\
    ;
    const css = try compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(
        \\.c:host(.x):is(.r), .d:host(.x):is(.r):is(.q) {
        \\  x: 2;
        \\}
        \\
        \\.m:hover, .n:hover::after:hover {
        \\  x: 7;
        \\}
        \\
        \\a {
        \\  h1: :is(.q):host(.x);
        \\  h2: :host(.x):is(.r):is(.q);
        \\  h3: .a.b:host;
        \\  h4: a.b:host;
        \\  h5: :host:hover:focus;
        \\  e1: :hover::after:hover;
        \\  e2: ::after:hover;
        \\  e3: .a:hover::after;
        \\  e4: .a*:focus:before:is(.a):host-context(.y);
        \\  t1: a#j*;
        \\  r1: :root ~ .x :root ~ .y .a.b, :root ~ .y :root ~ .x .a.b;
        \\  r2: :root ~ .x :root .y .a.b, :root .y :root ~ .x .a.b;
        \\  r3: :root:scope .x .y .a.b, :root:scope .y .x .a.b;
        \\  r4: .y :root ~ .a.b;
        \\  r5: :root ~ .x .a.b;
        \\  l1: [x]:scope, [x]:scope, .p[x], .p[x];
        \\  c2: ::before::marker .a.b;
        \\  c3: .a.c >;
        \\  c5: .x .y .a.c >, .y .x .a.c >;
        \\}
        \\
    , css);
}

test "api: color functions report color-functions only where a replacement is asked for" {
    const alloc = std.testing.allocator;
    const Case = struct { source: []const u8, reported: bool };
    const cases = [_]Case{
        .{ .source = "@use \"sass:color\";\na {b: color.mix(red, blue, 50%)}\n", .reported = false },
        .{ .source = "@use \"sass:color\";\na {b: color.complement(red)}\n", .reported = false },
        .{ .source = "@use \"sass:color\";\na {b: color.invert(red)}\n", .reported = false },
        .{ .source = "@use \"sass:color\";\na {b: color.grayscale(red)}\n", .reported = false },
        .{ .source = "@use \"sass:color\";\na {b: color.ie-hex-str(red)}\n", .reported = false },
        .{ .source = "a {b: mix(red, blue, 50%)}\n", .reported = false },
        .{ .source = "a {b: complement(red)}\n", .reported = false },
        .{ .source = "a {b: invert(red)}\n", .reported = false },
        .{ .source = "a {b: grayscale(red)}\n", .reported = false },
        .{ .source = "a {b: ie-hex-str(red)}\n", .reported = false },
        .{ .source = "a {b: lighten(red, 10%)}\n", .reported = true },
        .{ .source = "a {b: darken(red, 10%)}\n", .reported = true },
        .{ .source = "a {b: saturate(red, 10%)}\n", .reported = true },
        .{ .source = "a {b: desaturate(red, 10%)}\n", .reported = true },
        .{ .source = "a {b: adjust-hue(red, 10deg)}\n", .reported = true },
        .{ .source = "a {b: opacify(rgba(red, 0.5), 0.1)}\n", .reported = true },
        .{ .source = "a {b: fade-out(red, 0.1)}\n", .reported = true },
    };
    for (cases) |case| {
        var recorder: deprecation_mod.DeprecationRecorder = .{ .alloc = alloc };
        defer recorder.deinit();
        {
            const prev = deprecation_mod.swapActiveRecorder(&recorder);
            defer _ = deprecation_mod.swapActiveRecorder(prev);
            const css = try compileSourceToCss(alloc, case.source, "", &.{}, .{ .quiet = true });
            alloc.free(css);
        }
        var reported = false;
        for (recorder.items.items) |item| {
            if (item.kind == .color_functions) reported = true;
        }
        std.testing.expectEqual(case.reported, reported) catch |err| {
            std.debug.print("source: {s}", .{case.source});
            return err;
        };
    }
}

/// For an error whose message comes from its kind and not from a note.
fn expectCompileFails(source: []const u8, file_path: []const u8) !void {
    const alloc = std.testing.allocator;
    if (compileSourceToCss(alloc, source, file_path, &.{}, .{})) |css| {
        alloc.free(css);
        return error.TestUnexpectedResult;
    } else |_| {}
}

fn expectCompileErrorMessage(source: []const u8, file_path: []const u8, want: []const u8) !void {
    const alloc = std.testing.allocator;
    if (compileSourceToCss(alloc, source, file_path, &.{}, .{})) |css| {
        alloc.free(css);
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectEqualStrings(want, error_format_mod.currentContextMessage() orelse "");
}

test "api: a @supports group needs an operator before another condition" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@supports ((a) and (b): c) {a {b: c}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@supports ((a) b) {a {b: c}}\n", "/tmp/in.scss", "Expected \"and\".");
    try expectCompileErrorMessage("@supports ((a): b) {c}\n", "/tmp/in.scss", "expected \")\".");
}

test "api: progid needs a name of letters and dots before its parenthesis" {
    try expectCompileErrorMessage("a {b: progid:foo.bar}\n", "/tmp/in.scss", "expected \"(\".");
    try expectCompileErrorMessage("a {b: progid:a.#{b}(c)}\n", "/tmp/in.scss", "expected \"(\".");
    const alloc = std.testing.allocator;
    const out = try compileSourceToCss(alloc, "a {b: progid:a.B(c=1)}\n", "/tmp/in.scss", &.{}, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("a {\n  b: progid:a.B(c=1);\n}\n", out);
}

fn expectCompilesTo(source: []const u8, want: []const u8) !void {
    const alloc = std.testing.allocator;
    const out = try compileSourceToCss(alloc, source, "/tmp/in.scss", &.{}, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings(want, out);
}

test "api: @supports keywords are read in any case and need no space by a group" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports NOT (a: b) {@c}\n", "@supports not (a: b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports Not fn(x) {@c}\n", "@supports not fn(x) {\n  @c;\n}\n");
    try expectCompilesTo("@supports ((a) AND (b)) {@c}\n", "@supports (a) and (b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports ((a: b) OR (c: d)) AND (NOT (e: f)) {@c}\n", "@supports ((a: b) or (c: d)) and (not (e: f)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b)AND(c: d) {@c}\n", "@supports (a: b) and (c: d) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b) and(c: d) {@c}\n", "@supports (a: b) and (c: d) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b) aNd #{\"(c: d)\"} {@c}\n", "@supports (a: b) and (c: d) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a) and#{\"(b)\"} {@c}\n", "@supports (a) and (b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports NOT #{\"(a: b)\"} {@c}\n", "@supports not (a: b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports NOT(NOT(a: b)) {@c}\n", "@supports not (not (a: b)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b)AND((c: d)OR(e: f)) {@c}\n", "@supports (a: b) and ((c: d) or (e: f)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b) /* c */ AND (c: d) {@c}\n", "@supports (a: b) and (c: d) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b)/*x*/AND/*y*/(c: d) {@c}\n", "@supports (a: b) and (c: d) {\n  @c;\n}\n");
    try expectCompilesTo("@supports NOT/**/(a: b) {@c}\n", "@supports not (a: b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports #{\"(a)\"}/**/AND(b) {@c}\n", "@supports (a) and (b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports NOT//c\n(a: b) {@c}\n", "@supports not (a: b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b // (\n)AND(c: d) {@c}\n", "@supports (a: b) and (c: d) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: #{1 /* #{ */ + 1})AND(b) {@c}\n", "@supports (a: 2) and (b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports url(foo)AND(a) {@c}\n", "@supports url(foo) and (a) {\n  @c;\n}\n");
    try expectCompilesTo("@supports ((a: b) AND url(x)AND(c: d)) {@c}\n", "@supports (a: b) and url(x) and (c: d) {\n  @c;\n}\n");
    // A group that starts with a function is left as written.
    try expectCompilesTo("@supports (url(x) AND (a)) and (b) {@c}\n", "@supports (url(x) AND (a)) and (b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (fn(x)AND(a)) {@c}\n", "@supports (fn(x)AND(a)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports url(foo(a)AND(b)) {@c}\n", "@supports url(foo(a)AND(b)) {\n  @c;\n}\n");
    // A URL's interpolation may hold what looks like the URL's end.
    try expectCompilesTo("@supports url(#{\"})AND(foo)\"}) {@c}\n", "@supports url(})AND(foo)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports url(#{1 /* })AND(foo) */ + 1}) {@c}\n", "@supports url(2) {\n  @c;\n}\n");
    // A word that is no keyword of the condition is left as written.
    try expectCompilesTo("@supports (AND: c) {@c}\n", "@supports (AND: c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports fn((a) AND (b)) {@c}\n", "@supports fn((a) AND (b)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports Selector(a) {@c}\n", "@supports Selector(a) {\n  @c;\n}\n");
    try expectCompileErrorMessage("@supports (a: b) OR NOT (c: d) {@c}\n", "/tmp/in.scss", "\"not\" is not a valid identifier here.");
    try expectCompileErrorMessage("@supports (a) ANDY (b) {@c}\n", "/tmp/in.scss", "Expected \"and\".");
}

test "api: an unquoted URL in a condition is raw text" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (a: url(//x)) {@c}\n", "@supports (a: url(//x)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: url(http://x/y)) AND (b: c) {@c}\n", "@supports (a: url(http://x/y)) and (b: c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: url(//x#{1 + 1})) {@c}\n", "@supports (a: url(//x2)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: URL( //x )) {@c}\n", "@supports (a: url(//x)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: Url(x) FOO) {@c}\n", "@supports (a: url(x) FOO) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: URL(a b)) {@c}\n", "@supports (a: URL(a b)) {\n  @c;\n}\n");
    try expectCompilesTo("@media (a: url(//x)) and (b: url(http://y)) {@c}\n", "@media (a: url(//x)) and (b: url(http://y)) {\n  @c;\n}\n");
    try expectCompilesTo("@media (a: url(http:y)) {@c}\n", "@media (a: url(http:y)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (background: url(a\\ )) {@c}\n", "@supports (background: url(a\\ )) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: foo(URL( x ))) {@c}\n", "@supports (a: foo(url(x))) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (--a: URL( x )) {@c}\n", "@supports (--a: URL( x )) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (/*c*/--a: URL( x )) {@c}\n", "@supports (--a: URL( x )) {\n  @c;\n}\n");
    // The space that ends a hexadecimal escape does not end the URL.
    std.testing.allocator.free(try compileSourceToCss(std.testing.allocator, "@supports (a: url(a\\20 b//x)) {@c}\n", "/tmp/in.scss", &.{}, .{}));
    try expectCompilesTo("@import \"x.css\" supports(a: URL( x ));\n", "@import \"x.css\" supports(a: url(x));\n");
    // A comment after the URL is still a comment.
    try expectCompilesTo("@supports (a: url(//x)) // c\n{@c}\n", "@supports (a: url(//x)) {\n  @c;\n}\n");
}

fn expectPlainCssCompilesTo(source: []const u8, want: []const u8) !void {
    const alloc = std.testing.allocator;
    const out = try compileSourceToCss(alloc, source, "/tmp/in.css", &.{}, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings(want, out);
}

test "api: a URL() call with arguments keeps its name and is evaluated" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: 1; a {b: URL($x); c: URL(\"x\"); d: URL( \"x\" ); e: Url(x); f: URL(a b); g: URL(a,b)}\n", "a {\n  b: URL(1);\n  c: URL(\"x\");\n  d: URL(\"x\");\n  e: url(x);\n  f: URL(a b);\n  g: url(a,b);\n}\n");
    try expectCompilesTo("$x: 1; a {b: URL($x b); c: URL($x + 1); d: URL(a $x); e: URL(#{$x})}\n", "a {\n  b: URL(1 b);\n  c: URL(2);\n  d: URL(a 1);\n  e: url(1);\n}\n");
    try expectCompilesTo("a {c: url(a b /*c*/ d); d: url(a 1+2); e: url(\"a\"  b); f: url(a  b); g: url(a (b c))}\n", "a {\n  c: url(a b d);\n  d: url(a 3);\n  e: url(\"a\" b);\n  f: url(a b);\n  g: url(a b c);\n}\n");
    try expectCompilesTo("a {c: URL(a b// c\n)}\n", "a {\n  c: URL(a b);\n}\n");
    try expectCompilesTo("$x: 1; @supports (a: URL($x)) and (b: URL(\"x\")) and (c: URL( \"x\" )) {@c}\n", "@supports (a: URL(1)) and (b: URL(\"x\")) and (c: URL(\"x\")) {\n  @c;\n}\n");
    try expectCompilesTo("$x: 1; @media (a: URL($x)) and (b: URL(\"x\")) {@c}\n", "@media (a: url(1)) and (b: URL(\"x\")) {\n  @c;\n}\n");
    try expectCompilesTo("$x: 1; @media (a: Url($x) b) and (URL($x): 1) and (c: URL(a b)) {@c}\n", "@media (a: url(1) b) and (url(1): 1) and (c: URL(a b)) {\n  @c;\n}\n");
}

test "api: a comment in a function of a condition is removed" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (a: foo(a/*c*/b, /*d*/ e)) {@c}\n", "@supports (a: foo(a b, e)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: foo(b // c\n, d)) {@c}\n", "@supports (a: foo(b, d)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: url(a b// c\n)) {@c}\n", "@supports (a: url(a b)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: url(a b/*c*/d)) {@c}\n", "@supports (a: url(a b d)) {\n  @c;\n}\n");
    try expectCompilesTo("@media (a: url(a b// c\n)) {@c}\n", "@media (a: url(a b)) {\n  @c;\n}\n");
    try expectCompilesTo("@media (a: url(a b/*c*/d)) {@c}\n", "@media (a: url(a b d)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(a/*c*/b) {@c}\n", "@supports foo(a/*c*/b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports url(//x\n) {@c}\n", "@supports url(\n) {\n  @c;\n}\n");
}

test "api: the escapes of an unquoted URL are written in one way" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (a: url(a\\20 b)) and (b: url(\\41 x)) and (c: url(a\\62)) {@c}\n", "@supports (a: url(a\\ b)) and (b: url(Ax)) and (c: url(ab)) {\n  @c;\n}\n");
    try expectCompilesTo("@import url( a\\20 b.css );\n", "@import url(a\\ b.css);\n");
}

test "api: an @import URL is written lower-case and a quoted one as it is" {
    // Verified with the official CLI.
    try expectCompilesTo("@import URL(foo.css);\n@import URL( bar.css ) screen;\n@import Url(\"x.css\");\n@import URL(  \"c.css\"  );\n", "@import url(foo.css);\n@import url(bar.css) screen;\n@import url(\"x.css\");\n@import url(\"c.css\");\n");
    try expectCompilesTo("$x: 1;\n@import \"c#{$x}.css\";\n@import \"d#{$x}.css\" screen;\n@import url(e#{$x}.css );\n@import url(\"f#{$x}.css\");\n", "@import \"c#{$x}.css\";\n@import \"d#{$x}.css\" screen;\n@import url(e1.css);\n@import url(\"f1.css\");\n");
}

test "api: an unquoted URL in plain CSS is written lower-case" {
    // Verified with the official CLI.
    try expectPlainCssCompilesTo("a {b: URL(x) URL( y ) .5; c: URL(\"x\"); --d: URL( x ); e: \"URL( x )\" Url(a b); f: url(a\\20 b) URL(a\\62)}\n", "a {\n  b: url(x) url(y) 0.5;\n  c: URL(\"x\");\n  --d: URL( x );\n  e: \"URL( x )\" Url(a b);\n  f: url(a\\ b) url(ab);\n}\n");
    try expectPlainCssCompilesTo("@import URL( bar.css ) screen;\n@media (a: URL( x )) {b {c: d}}\n@supports (a: URL( x )) {b {c: d}}\n", "@import url(bar.css) screen;\n@media (a: url(x)) {\n  b {\n    c: d;\n  }\n}\n@supports (a: url(x)) {\n  b {\n    c: d;\n  }\n}\n");
}

test "api: a URL after an @supports condition in the indented syntax is raw text" {
    // Verified with the official CLI.
    const alloc = std.testing.allocator;
    const out = try compileSourceToCss(alloc, "@supports (a: b)\n  c\n    d: url(//x)\n    e: url(http://y)\n", "/tmp/in.sass", &.{}, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("@supports (a: b) {\n  c {\n    d: url(//x);\n    e: url(http://y);\n  }\n}\n", out);
    try expectCompilesTo("@supports (a: b) {c {d: url(//x)}}\n", "@supports (a: b) {\n  c {\n    d: url(//x);\n  }\n}\n");
}

test "api: a function that is a condition in a group keeps its comments" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports ((display: grid) and selector(a/**/b)) {@c}\n", "@supports (display: grid) and selector(a/**/b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports ((a: foo(b/**/c)) and (d: url(//x))) or selector(a/**/b) {@c}\n", "@supports ((a: foo(b c)) and (d: url(//x))) or selector(a/**/b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (not foo(a/*c*/b)) {@c}\n", "@supports not foo(a/*c*/b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: foo(url(//x))) {@c}\n", "@supports (a: foo(url(//x))) {\n  @c;\n}\n");
    // A function that is a declaration's name is evaluated as a value is.
    try expectCompilesTo("@supports (foo(url(//x)): c) {@c}\n", "@supports (foo(url(//x)): c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (foo(a/**/b): c) {@c}\n", "@supports (foo(a b): c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (url(//x): c) {@c}\n", "@supports (url(//x): c) {\n  @c;\n}\n");
    try expectCompileErrorMessage("@supports (url(//x)) {@c}\n", "/tmp/in.scss", "expected \")\".");
    // A `}` in a string of an interpolation does not end it.
    try expectCompilesTo("a {x: url(#{\"} \"}1+2)}\n", "a {\n  x: url(} 1+2);\n}\n");
}

test "api: a URL in an @supports declaration is raw text next to keywords and comments" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports not(url(//x): c) {@c}\n", "@supports not (url(//x): c) {\n  @c;\n}\n");
    try expectCompilesTo("a {b: url(@supports) url(//x)}\n", "a {\n  b: url(@supports) url(//x);\n}\n");
    try expectCompilesTo("@supports (/**/foo(url(//x)): c) {@c}\n", "@supports (foo(url(//x)): c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (url(//x)/**/: c) {@c}\n", "@supports (url(//x): c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (foo(a/*;*/b url(//x)): c) {@c}\n", "@supports (foo(a b url(//x)): c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b)AND(url(//x): c) {@c}\n", "@supports (a: b) and (url(//x): c) {\n  @c;\n}\n");
    try expectCompileErrorMessage("@supports not(url(//x)) {@c}\n", "/tmp/in.scss", "expected \")\".");
}

test "api: a parenthesis in url() makes it a call, and a declaration name may hold an interpolation" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports foo(a:b url(//x)) {@c}\n", "@supports foo(a:b url(//x)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (foo(#{1} url(//x)): c) {@c}\n", "@supports (foo(1 url(//x)): c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (url(http://x;y): c) {@c}\n", "@supports (url(http://x;y): c) {\n  @c;\n}\n");
    try expectCompilesTo("a {b: URL((1+2) c)}\n", "a {\n  b: URL(3 c);\n}\n");
    try expectCompilesTo("a {b: url((1+2))}\n", "a {\n  b: url(3);\n}\n");
    try expectCompilesTo("@supports (a: b) and foo(c:d url(//x)) {@c}\n", "@supports (a: b) and foo(c:d url(//x)) {\n  @c;\n}\n");
    try expectCompilesTo("a {b: url(var(--x)); c: url(var(--x) y); d: URL(var(--x)); e: url(foo(1+2)); f: url(a(b)); g: url(calc(1px + 2px)); h: url(image-set(a b))}\n", "a {\n  b: url(var(--x));\n  c: url(var(--x) y);\n  d: URL(var(--x));\n  e: url(foo(3));\n  f: url(a(b));\n  g: url(3px);\n  h: url(image-set(a b));\n}\n");
    try expectCompilesTo("$x: 1; a {b: url(fn($x)); c: url(a#{$x}(b)); d: url(#{$x}(1+2)); e: url((a)); f: url( (1+2) ); g: url(a\\(b)}\n", "a {\n  b: url(fn(1));\n  c: url(a1(b));\n  d: url(1(3));\n  e: url(a);\n  f: url(3);\n  g: url(a\\(b);\n}\n");
    try expectCompilesTo("@use \"sass:math\"; a {b: url(math.div(4, 2)); c: url(if(true, a, b)); d: url(unquote(\"x\"))}\n", "a {\n  b: url(2);\n  c: url(a);\n  d: url(x);\n}\n");
}

test "api: a @supports declaration is evaluated as an expression" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (a: (b/**/c)) {@c}\n", "@supports (a: b c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: url((1+2))) {@c}\n", "@supports (a: url(3)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: (b) AND (c)) {@c}\n", "@supports (a: b AND c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: (1 + 2) b) and (c: (d, e)) {@c}\n", "@supports (a: 3 b) and (c: d, e) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: foo((1+2))) and (b: (c)) {@c}\n", "@supports (a: foo(3)) and (b: c) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: 1/2) and (a: 1 /2) and (a: 1px/2px b) {@c}\n", "@supports (a: 1/2) and (a: 1/2) and (a: 1px/2px b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: #FFF) and (a: 1.50px) and (a: b,c) and (a: true) {@c}\n", "@supports (a: #FFF) and (a: 1.5px) and (a: b, c) and (a: true) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: -b) and (a: +b) and (a: b !important) and (a: U+0025-00FF) {@c}\n", "@supports (a: -b) and (a: +b) and (a: b !important) and (a: U+0025-00FF) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: /b) and (a:/b/c) and ( /a: b) {@c}\n", "@supports (a: /b) and (a: /b/c) and (/a: b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: rotate(1deg)) and (a: var(--b, c)) and (a: foo(1 + 1)) {@c}\n", "@supports (a: rotate(1deg)) and (a: var(--b, c)) and (a: foo(2)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: 1 + 1px) and (a: 2 * 3) and (a: [b c]) {@c}\n", "@supports (a: 2px) and (a: 6) and (a: [b c]) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: URL(x!y)) and (a: URL(%41)) and (a: URL()) and (a: URL(a b)) {@c}\n", "@supports (a: url(x!y)) and (a: url(%41)) and (a: url()) and (a: URL(a b)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (/*c*/--a: URL( x )) {@c}\n", "@supports (--a: URL( x )) {\n  @c;\n}\n");
    try expectCompileErrorMessage("@supports (a: ()) {@c}\n", "/tmp/in.scss", "() isn't a valid CSS value.");
    try expectCompileErrorMessage("@supports (a: (b: c)) {@c}\n", "/tmp/in.scss", "(b: c) isn't a valid CSS value.");
    try expectCompileErrorMessage("@supports (a: 1px + 1em) {@c}\n", "/tmp/in.scss", "1px and 1em have incompatible units.");
}

test "api: a string in a @supports declaration keeps its quotes" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: \"b\";\n@supports (a: $x) and (a: \"b\") and (a: \"b\" c) and (a: \"b\" + \"c\") and (a: $x d) {@c}\n", "@supports (a: \"b\") and (a: \"b\") and (a: \"b\" c) and (a: \"bc\") and (a: \"b\" d) {\n  @c;\n}\n");
    try expectCompilesTo("$x: \"b\";\n@supports (\"a\": b) and ($x: c) and (a: 1 + 1 \"q\") and (a: (b \"c\")) {@c}\n", "@supports (\"a\": b) and (\"b\": c) and (a: 2 \"q\") and (a: b \"c\") {\n  @c;\n}\n");
    try expectCompilesTo("@supports (d: \"\\(\" x\\() {@c}\n", "@supports (d: \"(\" x\\() {\n  @c;\n}\n");
}

test "api: a @supports name or value that is null is written as nothing" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (a: null) {@c}\n", "@supports (a: ) {\n  @c;\n}\n");
    try expectCompilesTo("$n: null;\n@supports (a: $n) and ($n: b) {@c}\n", "@supports (a: ) and (: b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: #{null}) {@c}\n", "@supports (a: ) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: &) {@c}\n", "@supports (a: ) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (#{\"\"}: b) and (a: #{\"\"}) {@c}\n", "@supports (: b) and (a: ) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b) {@supports (c: null) {@d}}\n", "@supports (a: b) {\n  @supports (c: ) {\n    @d;\n  }\n}\n");
    try expectCompileErrorMessage("@supports (a:) {@c}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("@supports (a: ) {@c}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("@supports (a: /**/) {@c}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("@supports (: b) {@c}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("@supports ( : ) {@c}\n", "/tmp/in.scss", "Expected identifier.");
}

test "api: an escaped parenthesis in a @supports condition is no parenthesis" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (d: url(\\(x)) {@c}\n", "@supports (d: url(\\(x)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (d: f\\(g) {@c}\n", "@supports (d: f\\(g) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (d: \\)) {@c}\n", "@supports (d: \\)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (d\\(: e) {@c}\n", "@supports (d\\(: e) {\n  @c;\n}\n");
    try expectCompilesTo("@supports f\\((x) {@c}\n", "@supports f\\((x) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (d: url(\\)x)) and (e: f\\(g) {@c}\n", "@supports (d: url(\\)x)) and (e: f\\(g) {\n  @c;\n}\n");
    try expectCompilesTo("@supports not f\\((x) {@c}\n", "@supports not f\\((x) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a) and (not f\\)(x)) {@c}\n", "@supports (a) and (not f\\)(x)) {\n  @c;\n}\n");
}

test "api: an escape in a @supports condition outside a declaration stays as written" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports f\\62(x) {@c}\n", "@supports f\\62(x) {\n  @c;\n}\n");
    try expectCompilesTo("@supports f\\62(x) and (a: b) {@c}\n", "@supports f\\62(x) and (a: b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports f\\62(x) and (a\\62: b) {@c}\n", "@supports f\\62(x) and (ab: b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports f\\62(x) and (not (a\\62: b)) {@c}\n", "@supports f\\62(x) and (not (ab: b)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b) and f\\62(c\\62) {@c}\n", "@supports (a: b) and f\\62(c\\62) {\n  @c;\n}\n");
    try expectCompilesTo("@supports not f\\62(c\\62) {@c}\n", "@supports not f\\62(c\\62) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a\\62) and (\\62(c) or (d\\62)) {@c}\n", "@supports (a\\62) and (\\62(c) or (d\\62)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports f\\62(#{1}) {@c}\n", "@supports f\\62(1) {\n  @c;\n}\n");
    try expectCompilesTo("@supports ((d\\62)) {@c}\n", "@supports (d\\62) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a) and ((c) or (d\\62)) {@c}\n", "@supports (a) and ((c) or (d\\62)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: foo\\62(x)) and (b\\62: c\\62) {@c}\n", "@supports (a: foob(x)) and (bb: cb) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a\\20 b: c\\20 d) {@c}\n", "@supports (a\\ b: c\\ d) {\n  @c;\n}\n");
}

test "api: a run of whitespace in the text of an at-rule is one character" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: 1;\n@a   b   c;\n@a#{$x}   b   c;\n@a   b#{$x}   c  \t d;\n", "@a b c;\n@a1 b c;\n@a b1 c d;\n");
    try expectCompilesTo("$x: 1;\n@a b\n\n   c#{$x};\n@a b //x\n   c#{$x};\n@a b /* x */   c#{$x};\n", "@a b\n   c1;\n@a b \n   c1;\n@a b /* x */ c1;\n");
    try expectCompilesTo("$x: 1;\n@a (b   c)   foo(d   e) #{$x};\n@a b   c {d: e}\n@a b   #{$x} {d: e}\n", "@a (b c) foo(d e) 1;\n@a b c {\n  d: e;\n}\n@a b 1 {\n  d: e;\n}\n");
    try expectCompilesTo("$x: 1;\n@a#{$x}   \"b   c\"   d;\n@a b \t#{$x}\t c;\n@a   #{$x};\n@a #{$x}   ;\n", "@a1 \"b   c\" d;\n@a b\t1 c;\n@a 1;\n@a 1;\n");
    try expectCompilesTo("@keyframes   a   b {from {c: d}}\n@layer a,   b;\n@page   :first   x {c: d}\n", "@keyframes a b {\n  from {\n    c: d;\n  }\n}\n@layer a, b;\n@page :first x {\n  c: d;\n}\n");
    try expectCompilesTo("@container   a   (b:   c) {d {e: f}}\n@scope   (a)   to   (b) {c {d: e}}\n", "@container a (b: c) {\n  d {\n    e: f;\n  }\n}\n@scope (a) to (b) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@a \"b   c\"   'd   e';\n@a [b   c] {c: d}\n@a b\\   c;\n@a b,   c  ,  d;\n@a b   /* x   y */   c;\n@a b:   c;\n", "@a \"b   c\" 'd   e';\n@a [b c] {\n  c: d;\n}\n@a b\\  c;\n@a b, c , d;\n@a b /* x   y */ c;\n@a b: c;\n");
    try expectCompilesTo("@a b\x0c\x0cc;\n@a b\r\n  c;\n", "@a b\nc;\n@a b\n  c;\n");
}

test "api: an unquoted url() in the text of an at-rule has no whitespace at its ends" {
    // Verified with the official CLI.
    try expectCompilesTo("@a url(  b  ) URL( c ) d url( \"e\" ) url(f\\ ) x-url( g );\n", "@a url(b) URL( c ) d url( \"e\" ) url(f\\ ) x-url( g );\n");
    try expectCompilesTo("@a url( b#{1} ) {c: d}\n@keyframes url( b ) {from {c: d}}\n", "@a url(b1) {\n  c: d;\n}\n@keyframes url(b) {\n  from {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@namespace   a   url(  b  );\n@a url(  b   c  )   d;\n", "@namespace a url(b);\n@a url( b c ) d;\n");
}

test "api: whitespace in a @supports condition is one character, and a silent comment leaves none" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports foo(a//y\n) {@c}\n@supports foo(a  //y\n) {@c}\n@supports foo(a,//y\n  b) {@c}\n", "@supports foo(a\n) {\n  @c;\n}\n@supports foo(a \n) {\n  @c;\n}\n@supports foo(a,\n  b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(a //y\n  //z\n  b) {@c}\n@supports foo(a/**/  //y\n) {@c}\n@supports (a) and foo(a//y\n) {@c}\n", "@supports foo(a \n  \n  b) {\n  @c;\n}\n@supports foo(a/**/ \n) {\n  @c;\n}\n@supports (a) and foo(a\n) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(a\t//y\n) {@c}\n@supports foo(a \t//y\n) {@c}\n@supports foo(a\t //y\n) {@c}\n", "@supports foo(a\t\n) {\n  @c;\n}\n@supports foo(a\t\n) {\n  @c;\n}\n@supports foo(a \n) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(a  b   c) {@c}\n@supports foo(a \t b) {@c}\n@supports foo(a  /**/  b) {@c}\n", "@supports foo(a b c) {\n  @c;\n}\n@supports foo(a b) {\n  @c;\n}\n@supports foo(a /**/ b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(a  \n  b) {@c}\n@supports foo(a\n\n\n  b \n c\n\td) {@c}\n@supports foo(  a  ) {@c}\n", "@supports foo(a\n  b) {\n  @c;\n}\n@supports foo(a\n  b\n c\n\td) {\n  @c;\n}\n@supports foo( a ) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(\"a  b\"  c) {@c}\n@supports foo(a\r\n  b) {@c}\n@supports foo(a\x0c\x0cb) {@c}\n", "@supports foo(\"a  b\" c) {\n  @c;\n}\n@supports foo(a\n  b) {\n  @c;\n}\n@supports foo(a\nb) {\n  @c;\n}\n");
    try expectCompilesTo("$x: 1;\n@supports foo(a  #{$x}  b) {@c}\n@supports (a  b) and (c:  d   e) {@c}\n@supports (a  #{$x}) {@c}\n", "@supports foo(a 1 b) {\n  @c;\n}\n@supports (a b) and (c: d e) {\n  @c;\n}\n@supports (a 1) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(a /x//y\n) {@c}\n@supports foo(a/**/b//c\n) {@c}\n", "@supports foo(a /x\n) {\n  @c;\n}\n@supports foo(a/**/b\n) {\n  @c;\n}\n");
}

test "api: url( followed by URL characters is a URL in every expression" {
    // Verified with the official CLI.
    try expectCompilesTo("$v: url(a+b) url(1+2) url(a=b) url(x!y) url(a*2) url(a<b) url(a>b) url(a|b~c) url(a@b) url(a[b]) url(a{b) url(a#b) url(a&b) url(%41) url(a;b) url(a?b) url(a^b) url(a`b) url( a+b );\nc {d: $v; e: #{url(1+2)} (url(1+2)); f: url(1 + 2)}\n", "c {\n  d: url(a+b) url(1+2) url(a=b) url(x!y) url(a*2) url(a<b) url(a>b) url(a|b~c) url(a@b) url(a[b]) url(a{b) url(a#b) url(a&b) url(%41) url(a;b) url(a?b) url(a^b) url(a`b) url(a+b);\n  e: url(1+2) url(1+2);\n  f: url(3);\n}\n");
    try expectCompilesTo("@media (a: url(1+2)) and (b: url(x!y)) {b {c: d}}\n", "@media (a: url(1+2)) and (b: url(x!y)) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("a {b: #{url(x!y)}}\n@media (a: url(x!y)) {b {c: d}}\n", "a {\n  b: url(x!y);\n}\n\n@media (a: url(x!y)) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("a {b: url(a\\ ); c: url(a\\ b\\ ); d: foo(a\\ ); e: a\\ ; f: url( a\\  )}\n$x: url(a\\ );\ng {h: $x}\n", "a {\n  b: url(a\\ );\n  c: url(a\\ b\\ );\n  d: foo(a\\ );\n  e: a\\ ;\n  f: url(a\\ );\n}\n\ng {\n  h: url(a\\ );\n}\n");
}

test "api: a value that follows only whitespace may start with a unary operator" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: #{/c}; d: #{ /c /d}; e: #{/ c}}\n", "a {\n  b: /c;\n  d: /c/d;\n  e: /c;\n}\n");
    try expectCompilesTo("a {b: #{ -c}; d: #{ +c}; e: #{/**/ - c}; f: #{ -1 + 2}; g: #{ not c}}\n", "a {\n  b: -c;\n  d: +c;\n  e: -c;\n  f: 1;\n  g: false;\n}\n");
    try expectCompilesTo("@media (a: /b) {c {d: e}}\n", "@media (a: /b) {\n  c {\n    d: e;\n  }\n}\n");
}

test "api: an unquoted url() with interpolation is text, and a comment after a quoted URL is removed" {
    // Verified with the official CLI.
    try expectCompilesTo("a {x: url(#{1 + 2}a//x)}\n", "a {\n  x: url(3a//x);\n}\n");
    try expectCompilesTo("a {x: url(//x#{1 + 2})}\n", "a {\n  x: url(//x3);\n}\n");
    try expectCompilesTo("a {x: url(#{1 /* } */ + 2}a//x)}\n", "a {\n  x: url(3a//x);\n}\n");
    try expectCompilesTo("a {x: url( a#{1 + 2} ); y: url(a #{1 + 2}); z: url(#{1 + 2} b)}\n", "a {\n  x: url(a3);\n  y: url(a 3);\n  z: url(3 b);\n}\n");
    try expectCompilesTo("$u: url(//x#{1 + 2});\na {x: $u}\n", "a {\n  x: url(//x3);\n}\n");
    try expectCompilesTo("a {x: URL(//x#{1 + 2}) Url(#{\"a b\"}//c)}\n", "a {\n  x: url(//x3) url(a b//c);\n}\n");
    try expectCompilesTo("a {x: url(\"a\"//x\n); y: url(\"a\" //x\n b); z: URL(\"a\"/*c*/)}\n", "a {\n  x: url(\"a\");\n  y: url(\"a\" b);\n  z: URL(\"a\");\n}\n");
    try expectCompilesTo("a {x: url(\"#{1 + 2}\"//x\n)}\n", "a {\n  x: url(\"3\");\n}\n");
    try expectCompilesTo("a {x: url(\"a\"/**/); y: url( \"a\" /* c */ ); z: url(\"a\")}\n@import url(\"a.css\"/*c*/);\n", "@import url(\"a.css\");\na {\n  x: url(\"a\");\n  y: url(\"a\");\n  z: url(\"a\");\n}\n");
}

test "api: a calculation in a @supports declaration is written as it is" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (width: abs(-1px)) {@c}\n", "@supports (width: abs(-1px)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: hypot(3, 4)) and (a: sign(-1)) and (a: mod(5, 3)) and (a: sin(0)) {@c}\n", "@supports (a: hypot(3, 4)) and (a: sign(-1)) and (a: mod(5, 3)) and (a: sin(0)) {\n  @c;\n}\n");
    try expectCompilesTo("$x: -1px;\n@supports (a: abs($x)) and (a: calc($x + 1px)) {@c}\n", "@supports (a: abs(-1px)) and (a: calc(-1px + 1px)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: abs(1 + 2)) and (a: foo(abs(-1))) and (a: ABS(-1px)) {@c}\n", "@supports (a: abs(1 + 2)) and (a: foo(abs(-1))) and (a: ABS(-1px)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: calc(1px + 2px)) and (a: min(1px, 2px)) and (a: calc(1 + 2) b) {@c}\n", "@supports (a: calc(1px + 2px)) and (a: min(1px, 2px)) and (a: calc(1 + 2) b) {\n  @c;\n}\n");
}

test "api: a parenthesis in the arguments of a @supports function or in a comment is no group" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports foo((a: ())) {@c}\n", "@supports foo((a: ())) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a) /* (b: ()) */ and (c) {@d}\n", "@supports (a) and (c) {\n  @d;\n}\n");
    try expectCompilesTo("@supports foo((a: 1 + 1)) and (b: 1 + 1) {@c}\n", "@supports foo((a: 1 + 1)) and (b: 2) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a) and foo(\\((b: ())) {@c}\n", "@supports (a) and foo(\\((b: ())) {\n  @c;\n}\n");
    try expectCompilesTo("@supports f\\62 (x) {@c}\n@supports not f\\62 (x) {@c}\n@supports (a) and (not f\\62 (x)) {@c}\n", "@supports f\\62 (x) {\n  @c;\n}\n@supports not f\\62 (x) {\n  @c;\n}\n@supports (a) and (not f\\62 (x)) {\n  @c;\n}\n");
}

test "api: an interpolation in a @supports declaration is one part of its expression" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: \"y\";\n@supports (a: \"b\" + \"#{$x}\") {@c}\n@supports (a: (1 + 2) #{$x}) {@c}\n", "@supports (a: \"by\") {\n  @c;\n}\n@supports (a: 3 y) {\n  @c;\n}\n");
    try expectCompilesTo("$x: \"y\";\n@supports (a: #{$x}) and (#{$x}: b) and (a#{$x}: b#{$x}c) {@c}\n", "@supports (a: y) and (y: b) and (ay: byc) {\n  @c;\n}\n");
    try expectCompilesTo("$x: \"y\";\n@supports (a: #{$x} + 1) and (a: -#{$x}) and (a: #{1}px) and (a: foo(#{$x}, 1 + 1)) {@c}\n", "@supports (a: y1) and (a: -y) and (a: 1px) and (a: foo(y, 2)) {\n  @c;\n}\n");
    try expectCompilesTo("$x: \"y\";\n@supports (a: \"#{$x}z\") and (a: url(#{$x})) {@c}\n", "@supports (a: \"yz\") and (a: url(y)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: calc(#{1px} + 2px)) {@c}\n", "@supports (a: calc(1px + 2px)) {\n  @c;\n}\n");
}

test "api: an escape in a @supports name is read whole, and a group may hold an escaped parenthesis" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (f\\((a: b)) {@c}\n@supports ((f\\((x))) {@c}\n", "@supports (f\\((a: b)) {\n  @c;\n}\n@supports (f\\((x)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports f\\62 (x) and (a: b) {@c}\n", "@supports f\\62 (x) and (a: b) {\n  @c;\n}\n");
    try expectCompilesTo("@a url(  a/*b*/c  );\n@a url(  #{/*c*/1}  );\n", "@a url(a/*b*/c);\n@a url(1);\n");
    try expectCompileErrorMessage("a { b: url(a\\\n); }\n", "/tmp/in.scss", "Expected escape sequence.");
    try expectCompileErrorMessage("$u: url(a\\\x0c); a { b: $u; }\n", "/tmp/in.scss", "Expected escape sequence.");
}

test "api: a Sass function named as a calculation is called in a @supports declaration" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:math\";\n@supports (width: math.abs(-1px)) and (a: abs(-1px)) {@c}\n", "@supports (width: 1px) and (a: abs(-1px)) {\n  @c;\n}\n");
    try expectCompilesTo("@function abs($x) {@return 42px}\n@supports (width: abs(-1px)) {@c}\n", "@supports (width: 42px) {\n  @c;\n}\n");
    try expectCompilesTo("@use \"sass:math\" as *;\n@supports (width: abs(-1px)) and (a: sqrt(4)) and (a: calc(1px + 1px)) {@c}\n", "@supports (width: 1px) and (a: 2) and (a: calc(1px + 1px)) {\n  @c;\n}\n");
}

test "api: a comment or an interpolation in a @supports declaration holds no calculation and no parenthesis" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (a: 1 + 2 /* abs() */) {@c}\n", "@supports (a: 3) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: (1 + 2) #{abs(-1)}) {@c}\n", "@supports (a: 3 1) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b /* ) */) {@c}\n", "@supports (a: b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(/* ( */ a) and (b: 1 + 2) {@c}\n", "@supports foo(/* ( */ a) and (b: 3) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: \"abs(\" + 1) and (b: 1 + 2 // abs()\n) {@c}\n", "@supports (a: \"abs(1\") and (b: 3) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b // )\n) {@c}\n@supports foo(a // (\n) and (b: 1 + 2) {@c}\n", "@supports (a: b) {\n  @c;\n}\n@supports foo(a \n) and (b: 3) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: url(//x)) and (b: 1 + 2) {@c}\n", "@supports (a: url(//x)) and (b: 3) {\n  @c;\n}\n");
}

test "api: the escapes of an unquoted url() are written in one way" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: #{url(\\41 x!y)}}\n", "a {\n  b: url(Ax!y);\n}\n");
    try expectCompilesTo("a {b: url(//x\\41 y#{1 + 2})}\n", "a {\n  b: url(//xAy3);\n}\n");
    try expectCompilesTo("c {d: url(\\62#{1}); e: url(#{1}\\62 x\\(); f: url(\\62 #{1})}\n", "c {\n  d: url(b1);\n  e: url(1bx\\();\n  f: url(b1);\n}\n");
    try expectCompilesTo("@a url( a\\41 b );\n@a url(#{1}\\62 x\\() url(\\62 #{1}) url(\\62  ) url( \\62 c );\n", "@a url(aAb);\n@a url(1bx\\() url(b1) url(b) url(bc);\n");
    try expectCompilesTo("@a url(a\\41 b) x\\41 y url(\\62) URL(\\62) url(a\\ ) url(\\(x) url(\"\\62\") f\\62;\n", "@a url(aAb) x\\41 y url(b) URL(\\62) url(a\\ ) url(\\(x) url(\"\\62\") f\\62;\n");
}

test "api: a url() in a @supports condition is written in one way only in the arguments of a function" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports url( \\62 ) {@c}\n@supports not url( \\62 ) {@c}\n@supports (url( \\62 )) {@c}\n", "@supports url( \\62 ) {\n  @c;\n}\n@supports not url( \\62 ) {\n  @c;\n}\n@supports (url( \\62 )) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: b) and url( \\62#{1} ) {@c}\n@supports (url( \\62 ) b) {@c}\n", "@supports (a: b) and url( \\621 ) {\n  @c;\n}\n@supports (url( \\62 ) b) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(url( \\62 )) {@c}\n@supports foo(bar(url( \\62 )) url( c )) {@c}\n@supports selector(url( \\62 )) {@c}\n", "@supports foo(url(b)) {\n  @c;\n}\n@supports foo(bar(url(b)) url(c)) {\n  @c;\n}\n@supports selector(url(b)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: url( \\62 )) {@c}\n", "@supports (a: url(b)) {\n  @c;\n}\n");
    try expectCompilesTo("@a (url( \\62 )) #{1}url( \\62 ) x#{1}url( c );\n", "@a (url(b)) 1url( \\62 ) x1url( c );\n");
    try expectCompilesTo("@import url(\\62 #{1});\n", "@import url(b1);\n");
}

test "api: a comment in a @supports condition holds no colon, and a URL holds no comment" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (a: url(//x) calc(1px + 1px)) {@c}\n", "@supports (a: url(//x) calc(1px + 1px)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (/* ( */ a: 1 + 2) {@c}\n@supports (a /* ) */: 1 + 2) {@c}\n", "@supports (a: 3) {\n  @c;\n}\n@supports (a: 3) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (/* : */ a) and (b /* : */) {@c}\n", "@supports (a) and (b /* : */) {\n  @c;\n}\n");
    try expectCompilesTo("@supports foo(/* (a:   b) */) {@c}\n", "@supports foo(/* (a:   b) */) {\n  @c;\n}\n");
    try expectCompileErrorMessage("a {b: url(\\41 x\\\n)}\n", "/tmp/in.scss", "Expected escape sequence.");
}

test "api: an escape in a URL names no variable and in a @supports name hides no colon" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports f\\62 (url( \\62 )) {@c}\n@supports f\\((url( \\62 )) {@c}\n", "@supports f\\62 (url(b)) {\n  @c;\n}\n@supports f\\((url(b)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: url(#{\"/\"}*)) {@c}\n", "@supports (a: url(/*)) {\n  @c;\n}\n");
    try expectCompilesTo("a {b: url(\\24 x#{1});}\n", "a {\n  b: url(\\$x1);\n}\n");
    try expectCompilesTo("@import url(\\24 x#{1});\n", "@import url(\\$x1);\n");
    try expectCompilesTo("@supports (d\\(: 1 + 2) {@c}\n@supports (d\\): 1 + 2) {@c}\n", "@supports (d\\(: 3) {\n  @c;\n}\n@supports (d\\): 3) {\n  @c;\n}\n");
}

test "api: the text of a special function and of import conditions has one character for a run of whitespace" {
    // Verified with the official CLI.
    try expectCompilesTo("@a x { a { b: element(a   b); } }\na { b: element(a   b); }\n@supports (a) { a { b: element(a   b) url( c ); } }\n", "@a x {\n  a {\n    b: element(a b);\n  }\n}\na {\n  b: element(a b);\n}\n\n@supports (a) {\n  a {\n    b: element(a b) url(c);\n  }\n}\n");
    try expectCompilesTo("@supports (a:b) { x { y: -webkit-calc(url( \\62 )); } }\n", "@supports (a: b) {\n  x {\n    y: -webkit-calc(url(b));\n  }\n}\n");
    try expectCompilesTo("@a b { @import url( \\62 )   screen   and   (c: d); }\n", "@a b {\n  @import url(b) screen and (c: d);\n}\n");
    try expectCompilesTo("@import url( \\62 )   screen   and   (c: d);\n@import url(a)   supports(a:   b)   foo(c   d);\n", "@import url(b) screen and (c: d);\n@import url(a) supports(a: b) foo(c d);\n");
}

test "api: an escaped dollar sign or parenthesis in at-rule text is text" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (url(/*)*/)) {@c}\n", "@supports (url(/*)*/)) {\n  @c;\n}\n");
    try expectCompilesTo("@a url(\\24 x#{1});\n", "@a url(\\$x1);\n");
    try expectCompilesTo("$x: 7;\n@a url(\\24 x#{1}) \\$x#{1};\n", "@a url(\\$x1) \\$x1;\n");
    try expectCompilesTo("@supports a#{b}(url( \\62 )) {@c}\n", "@supports ab(url(b)) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a\\(b) and (c\\)) {@c}\n@supports (a\\(b: 1 + 2) and (c\\): d) {@c}\n", "@supports (a\\(b) and (c\\)) {\n  @c;\n}\n@supports (a\\(b: 3) and (c\\): d) {\n  @c;\n}\n");
}

test "api: a @supports function name may end with an interpolation" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports f#{1}((a: ())) {@c}\n@supports #{f}((a: ())) and (b: 1 + 1) {@c}\n", "@supports f1((a: ())) {\n  @c;\n}\n@supports f((a: ())) and (b: 2) {\n  @c;\n}\n");
    try expectCompilesTo("@supports #{\"(a)\"} and (b: 1 + 1) {@c}\n", "@supports (a) and (b: 2) {\n  @c;\n}\n");
    try expectCompilesTo("@supports (a: #{(1 + 1)} (2 + 2)) {@c}\n@supports (a: 1 + 1) and (#{\"x\" + (1)}) {@c}\n", "@supports (a: 2 4) {\n  @c;\n}\n@supports (a: 2) and (x1) {\n  @c;\n}\n");
    try expectCompilesTo("@supports #{url(a{b)} and (b: 1 + 1) {@c}\n", "@supports url(a{b) and (b: 2) {\n  @c;\n}\n");
}

test "api: a percent sign with no value before or after it is a value of its own" {
    // Verified with the official CLI.
    try expectCompilesTo("a {a: %b; b: a%; c: %1px; d: foo(%b); e: %%; f: (%b); g: %b, c; h: #{%b}; i: %#{b}}\n", "a {\n  a: % b;\n  b: a %;\n  c: % 1px;\n  d: foo(% b);\n  e: % %;\n  f: % b;\n  g: % b, c;\n  h: % b;\n  i: % b;\n}\n");
    try expectCompilesTo("a {a: %-b; b: [%b]; c: %b !important; d: foo(a, %b); e: %b + 1; f: %b c d; g: (a, %b)}\n", "a {\n  a: % -b;\n  b: [% b];\n  c: % b !important;\n  d: foo(a, % b);\n  e: % b1;\n  f: % b c d;\n  g: a, % b;\n}\n");
    try expectCompilesTo("a {a: c %; b: c(d %); c: (% b) %; d: a b %; e: a, b %; f: a %, b; g: 1 % , 2}\n", "a {\n  a: c %;\n  b: c(d %);\n  c: % b %;\n  d: a b %;\n  e: a, b %;\n  f: a %, b;\n  g: 1 %, 2;\n}\n");
    try expectCompilesTo("$x: 1;\na {a: 5 % 3; b: 10% b; c: 1%b; d: %$x; e: %\"b\"; f: %(b); g: 1px %2; h: $x % 2; i: -%; j: %/b}\n", "a {\n  a: 2;\n  b: 10% b;\n  c: 1% b;\n  d: % 1;\n  e: % \"b\";\n  f: % b;\n  g: 1px;\n  h: 1;\n  i: -%;\n  j: %/b;\n}\n");
    try expectCompilesTo("@use \"sass:list\";\n$y: %b;\na {l: list.length($y); n: list.nth($y, 1)}\n", "a {\n  l: 2;\n  n: %;\n}\n");
    try expectCompileErrorMessage("a {b: c, %b}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: [a, %b]}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: %b, %c}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: a %b c}\n", "/tmp/in.scss", "Undefined operation \"a % b\".");
    try expectCompileErrorMessage("a {b: a % %}\n", "/tmp/in.scss", "Undefined operation \"a % %\".");
    try expectCompileErrorMessage("a {b: %%%}\n", "/tmp/in.scss", "Undefined operation \"% % %\".");
    try expectCompileErrorMessage("a {b: %b %c}\n", "/tmp/in.scss", "Undefined operation \"b % c\".");
}

test "api: the name and the value of a media feature are expressions" {
    // Verified with the official CLI.
    try expectCompilesTo("@media (a: null b) {c {d: e}}\n@media (b: null) {c {d: e}}\n@media (a: #{null}) {c {d: e}}\n", "@media (a: b) {\n  c {\n    d: e;\n  }\n}\n@media (b: ) {\n  c {\n    d: e;\n  }\n}\n@media (a: ) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@media (a: %b) {c {d: e}}\n@media (a: (b c)) {c {d: e}}\n@media (a: 1.0px) and (b: 2.50em) {c {d: e}}\n", "@media (a: % b) {\n  c {\n    d: e;\n  }\n}\n@media (a: b c) {\n  c {\n    d: e;\n  }\n}\n@media (a: 1px) and (b: 2.5em) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@media (a: not b) {c {d: e}}\n@media (a: b and c) {c {d: e}}\n@media (a: 1e2) {c {d: e}}\n", "@media (a: false) {\n  c {\n    d: e;\n  }\n}\n@media (a: c) {\n  c {\n    d: e;\n  }\n}\n@media (a: 100) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@media (null: b) {c {d: e}}\n@media (\"a\": b) {c {d: e}}\n@media (a: &) {c {d: e}}\n", "@media (: b) {\n  c {\n    d: e;\n  }\n}\n@media (a: b) {\n  c {\n    d: e;\n  }\n}\n@media (a: ) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@media (a: \"b\" c) {c {d: e}}\n@media (a: \"\") {c {d: e}}\n@media (a: #{\"\"}) {c {d: e}}\n", "@media (a: b c) {\n  c {\n    d: e;\n  }\n}\n@media (a: ) {\n  c {\n    d: e;\n  }\n}\n@media (a: ) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("$n: null;\n@media (a: #{$n}) {c {d: e}}\n@media (a: $n) {c {d: e}}\n@media screen and (a: #{null} ) and (b: c) {c {d: e}}\n", "@media (a: ) {\n  c {\n    d: e;\n  }\n}\n@media (a: ) {\n  c {\n    d: e;\n  }\n}\n@media screen and (a: ) and (b: c) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@media (a: 16/9) {c {d: e}}\n@media (min-aspect-ratio: 16 / 9) {c {d: e}}\n@media (a: 1/2) {c {d: e}}\n", "@media (a: 16/9) {\n  c {\n    d: e;\n  }\n}\n@media (min-aspect-ratio: 16/9) {\n  c {\n    d: e;\n  }\n}\n@media (a: 1/2) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@media (a: #FFF) and (a: RED) and (A: B) and (width >= 600PX) {c {d: e}}\n", "@media (a: #FFF) and (a: RED) and (A: B) and (width >= 600PX) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompileErrorMessage("@media (a: ()) {c {d: e}}\n", "/tmp/in.scss", "() isn't a valid CSS value.");
    try expectCompileErrorMessage("@media (a: (b: c)) {c {d: e}}\n", "/tmp/in.scss", "(b: c) isn't a valid CSS value.");
}

test "api: !important is a value that operators take" {
    // Verified with the official CLI.
    try expectCompilesTo("a {a: 1 + !important; b: a +!important; c: (a b) + !important; d: !important + a; e: -!important; f: + !important}\n", "a {\n  a: 1!important;\n  b: a!important;\n  c: a b!important;\n  d: !importanta;\n  e: -!important;\n  f: +!important;\n}\n");
    try expectCompilesTo("a {a: 1 - !important; b: a / !important; c: /!important; d: not !important; e: !important == !important; f: (1/!important) c}\n", "a {\n  a: 1-!important;\n  b: a/!important;\n  c: /!important;\n  d: false;\n  e: true;\n  f: 1/!important c;\n}\n");
    try expectCompilesTo("a {a: a !important b; b: !important !important; c: a!important; d: a ! important; e: a !IMPORTANT; f: [!important]}\n", "a {\n  a: a !important b;\n  b: !important !important;\n  c: a !important;\n  d: a !important;\n  e: a !important;\n  f: [!important];\n}\n");
    try expectCompilesTo("$x: a !important;\n$y: -!important;\na {b: $x; c: $y; d: foo(!important); e: #{a !important}}\n", "a {\n  b: a !important;\n  c: -!important;\n  d: foo(!important);\n  e: a !important;\n}\n");
    try expectCompileErrorMessage("a {b: 1 * !important}\n", "/tmp/in.scss", "Undefined operation \"1 * !important\".");
    try expectCompileErrorMessage("a {b: a % !important}\n", "/tmp/in.scss", "Undefined operation \"a % !important\".");
    try expectCompileErrorMessage("a {b: (a: !important)}\n", "/tmp/in.scss", "(a: !important) isn't a valid CSS value.");
}

test "api: a string in a list keeps its quotes when an operator joins the list" {
    // Verified with the official CLI.
    try expectCompilesTo("a {a: (\"x y\", c) + d; b: d + (\"x y\", c); c: (\"x y\" c) + d; d: -(\"x y\", c); e: +(\"x\", c); f: /(\"x\", c)}\n", "a {\n  a: \"x y\", cd;\n  b: d\"x y\", c;\n  c: \"x y\" cd;\n  d: -\"x y\", c;\n  e: +\"x\", c;\n  f: /\"x\", c;\n}\n");
    try expectCompilesTo("a {a: \"q\" + (\"x y\", c); b: (\"x y\", c) + \"q\"; c: (\"x y\",) + d; d: [\"x\", y] + d; e: 1 + (\"x\", c); f: (\"x\", c) + (d, \"e\")}\n", "a {\n  a: 'q\"x y\", c';\n  b: '\"x y\", cq';\n  c: \"x y\"d;\n  d: [\"x\", y]d;\n  e: 1\"x\", c;\n  f: \"x\", cd, \"e\";\n}\n");
    try expectCompilesTo("$f: \"Helvetica Neue\", sans-serif;\na {b: $f +!important; c: (\"x\" (\"y\" z)) + d}\n", "a {\n  b: \"Helvetica Neue\", sans-serif!important;\n  c: \"x\" \"y\" zd;\n}\n");
}

test "api: a declaration value that is no expression is an error" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: foo(a=b); c: alpha(opacity=50); d: progid:foo(a=b); e: expression(a ? b : c); f: a \\ b}\n", "a {\n  b: foo(a=b);\n  c: alpha(opacity=50);\n  d: progid:foo(a=b);\n  e: expression(a ? b : c);\n  f: a \\ b;\n}\n");
    try expectCompilesTo("a {b: #{/c}; d: #{ /c /d}; e: #{/ c}}\n", "a {\n  b: /c;\n  d: /c/d;\n  e: /c;\n}\n");
    try expectCompileErrorMessage("a {b: url(data:image/png;base64, AAAA)}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: url(a b:c)}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: foo(a:b c)}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: url(a@b c)}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: foo(a:b)}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: a:b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a : b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: foo(a;b)}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: foo(a{b})}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: a @ b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a ? b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a ~ b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a | b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a ^ b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a = b}\n", "/tmp/in.scss", "expected \"=\".");
    try expectCompileErrorMessage("a {b: a=b}\n", "/tmp/in.scss", "expected \"=\".");
    try expectCompileErrorMessage("a {b: a) b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: [a}\n", "/tmp/in.scss", "expected \"]\".");
    try expectCompileErrorMessage("a {b: [a, }\n", "/tmp/in.scss", "expected \"]\".");
    try expectCompileErrorMessage("a {b: [a,, b]}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: a..b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a::b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a || b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: <a>}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: foo(a ? b)}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: (a: b}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: (a: b c: d)}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a {b: a,, b}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: a b:c d}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: 1 2 @}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: foo(a,,b)}\n", "/tmp/in.scss", "expected \")\".");
}

test "api: a flag that is not !important ends the value or is an error" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: a !default !global;\n$y: a !important !default;\na {b: $x; c: $y}\n", "a {\n  b: a;\n  c: a !important;\n}\n");
    try expectCompileErrorMessage("a {b: a !b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a !}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a !default}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a !important !b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a !important!b}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: a !1}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: !b}\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("a {b: !default}\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("a {b: ! default}\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("a {b: a ! default}\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("a {b: a ! b}\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("a {b: a !imx}\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("a {b: !importantx}\n", "/tmp/in.scss", "Expected \"important\"");
    try expectCompileErrorMessage("a {b: a !important-x}\n", "/tmp/in.scss", "Expected \"important\"");
    try expectCompileErrorMessage("a {b: a + !b}\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("a {b: [!b]}\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("a {b: (!b)}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("$x: a !b;\n", "/tmp/in.scss", "Invalid flag name.");
    try expectCompileErrorMessage("$x: !b;\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("$x: !default;\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("$x: a ! b;\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("$x: a ! default;\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("$x: a !imx;\n", "/tmp/in.scss", "Expected \"important\".");
    try expectCompileErrorMessage("$x: a !1;\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("$x: a + !b;\n", "/tmp/in.scss", "Expected \"important\".");
}

test "api: what a value lacks is reported with the words of the official CLI" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: }\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: //c}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: //c\n}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: e +\n}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: [\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: 1.}\n", "/tmp/in.scss", "Expected digit.");
    try expectCompileErrorMessage("a {b: .}\n", "/tmp/in.scss", "Expected digit.");
    try expectCompileErrorMessage("a {b: $}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("a {b: a.$}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("a {b: a /* d\n", "/tmp/in.scss", "expected more input.");
    try expectCompileErrorMessage("@return 1;\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompileErrorMessage("a {@return 1}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompileErrorMessage("@debug 1 +\n", "/tmp/in.scss", "Expected expression.");
}

test "api: a variable flag after a percent sign ends the value" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: a % !default;\n$y: a% !global;\n$z: % !default;\na {b: $x; c: $y; d: $z}\n", "a {\n  b: a %;\n  c: a %;\n  d: %;\n}\n");
    try expectCompileErrorMessage("$x: a % !important;\n", "/tmp/in.scss", "Undefined operation \"a % !important\".");
}

test "api: strings in a list that is a media feature value are unquoted" {
    // Verified with the official CLI.
    try expectCompilesTo("@media (a: (\"x\", \"y\")) {b {c: d}}\n@media (a: \"x\" \"y\") {b {c: d}}\n@media (a: (\"x\" \"y\", \"z\")) {b {c: d}}\n", "@media (a: x, y) {\n  b {\n    c: d;\n  }\n}\n@media (a: x y) {\n  b {\n    c: d;\n  }\n}\n@media (a: x y, z) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@media (a: [\"x\", \"y\"]) {b {c: d}}\n@media (a: \"x\", \"y\") {b {c: d}}\n@media (\"a\" \"b\": c) {b {c: d}}\n", "@media (a: [x, y]) {\n  b {\n    c: d;\n  }\n}\n@media (a: x, y) {\n  b {\n    c: d;\n  }\n}\n@media (a b: c) {\n  b {\n    c: d;\n  }\n}\n");
}

test "api: a bracketed list is interpolated with its brackets" {
    // Verified with the official CLI.
    try expectCompilesTo("$l: [b c];\na {b: #{[b c]}; c: \"#{[b, c]}\"; d: #{$l}; e: \"#{$l}\"; f: #{[]}; g: #{[[a] b]}; h: #{([a], [b])}; j: #{[a,]}}\n", "a {\n  b: [b c];\n  c: \"[b, c]\";\n  d: [b c];\n  e: \"[b c]\";\n  f: [];\n  g: [[a] b];\n  h: [a], [b];\n  j: [a];\n}\n");
    try expectCompilesTo("a {k: #{[null]}; l: #{[a, null]}; n: #{[(a, b) c]}; p: \"x#{[a]}y\"; q: #{[a], b}; r: #{[\"a\", b]}; s: #{(\"a\", [b \"c\"])}}\n", "a {\n  k: [];\n  l: [a];\n  n: [a, b c];\n  p: \"x[a]y\";\n  q: [a], b;\n  r: [a, b];\n  s: a, [b c];\n}\n");
    try expectCompilesTo("@x #{[b c]} {y: z}\n@supports (a: #{[b c]}) {y {z: w}}\n.a#{[b]} {c: d}\n@media (a: #{[b c]}) {y {z: w}}\n", "@x [b c] {\n  y: z;\n}\n@supports (a: [b c]) {\n  y {\n    z: w;\n  }\n}\n.a[b] {\n  c: d;\n}\n\n@media (a: [b c]) {\n  y {\n    z: w;\n  }\n}\n");
}

test "api: every part of a media feature and every group of conditions is evaluated" {
    // Verified with the official CLI.
    try expectCompilesTo("@media (a: \"b:\") {b {c: d}}\n@media (a: \":\") {b {c: d}}\n@media (a: \"b:c\") {b {c: d}}\n@media (a: \"/* x */\") {b {c: d}}\n", "@media (a: b:) {\n  b {\n    c: d;\n  }\n}\n@media (a: :) {\n  b {\n    c: d;\n  }\n}\n@media (a: b:c) {\n  b {\n    c: d;\n  }\n}\n@media (a: /* x */) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@media (a: #{\":\"}) {b {c: d}}\n@media (#{\"a:\"}) {b {c: d}}\n@media (#{\"a: \"}) {b {c: d}}\n", "@media (a: :) {\n  b {\n    c: d;\n  }\n}\n@media (a:) {\n  b {\n    c: d;\n  }\n}\n@media (a: ) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@media (a: [null b]) {b {c: d}}\n@media (a: [b, \"c\"]) {b {c: d}}\n@media (a: []) {b {c: d}}\n@media (a: [b] [c]) and (b: ([c])) {b {c: d}}\n", "@media (a: [b]) {\n  b {\n    c: d;\n  }\n}\n@media (a: [b, c]) {\n  b {\n    c: d;\n  }\n}\n@media (a: []) {\n  b {\n    c: d;\n  }\n}\n@media (a: [b] [c]) and (b: [c]) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("$x: y;\n@media (a: (1 + 2) #{$x}) {b {c: d}}\n@media (a: #{1} + 2) {b {c: d}}\n@media (a: b #{c} null) {b {c: d}}\n", "@media (a: 3 y) {\n  b {\n    c: d;\n  }\n}\n@media (a: 12) {\n  b {\n    c: d;\n  }\n}\n@media (a: b c) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@media ((a: null b) and (c: 1.0px)) {b {c: d}}\n@media screen and ((a: 1.0) or (b: 2.0)) {b {c: d}}\n@media (not (a: 1.0)) {b {c: d}}\n@media (((a: 1.0))) {b {c: d}}\n", "@media ((a: b) and (c: 1px)) {\n  b {\n    c: d;\n  }\n}\n@media screen and ((a: 1) or (b: 2)) {\n  b {\n    c: d;\n  }\n}\n@media not (a: 1) {\n  b {\n    c: d;\n  }\n}\n@media (((a: 1))) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@media (a: b) and (width > 1.0px) {b {c: d}}\n@media (1.0px < width <= 2.0px) {b {c: d}}\n@media (width >= 1 + 2) {b {c: d}}\n", "@media (a: b) and (width > 1px) {\n  b {\n    c: d;\n  }\n}\n@media (1px < width <= 2px) {\n  b {\n    c: d;\n  }\n}\n@media (width >= 3) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@media (a: b)and (c: d) {b {c: d}}\n@media /* x */ (a: b) /* y */ {b {c: d}}\n@media (a /* x */ : b) {b {c: d}}\n", "@media (a: b) and (c: d) {\n  b {\n    c: d;\n  }\n}\n@media (a: b) {\n  b {\n    c: d;\n  }\n}\n@media (a: b) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompileErrorMessage("@media (a: \"x)y\") {b {c: d}}\n", "/tmp/in.scss", "expected no more input.");
    try expectCompileErrorMessage("@media #{\"a)\"} {b {c: d}}\n", "/tmp/in.scss", "expected no more input.");
}

test "api: @return in a CSS function is refused before its value is read" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@function --f() { @return; }\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompileErrorMessage("@function --f() { @return 1; }\n", "/tmp/in.scss", "This at-rule is not allowed here.");
}

test "api: what a function gives a media feature is not read again as source" {
    // Verified with the official CLI.
    try expectCompilesTo("@function f() { @return \"b:c\"; }\n@function g() { @return \"/* x */\"; }\n@function h() { @return \"AND\"; }\n@function i() { @return \"b:\"; }\n@media (a: f()) {b {c: d}}\n@media (a: g()) {b {c: d}}\n@media (a: h()) {b {c: d}}\n@media (a: i()) {b {c: d}}\n", "@media (a: b:c) {\n  b {\n    c: d;\n  }\n}\n@media (a: /* x */) {\n  b {\n    c: d;\n  }\n}\n@media (a: AND) {\n  b {\n    c: d;\n  }\n}\n@media (a: b:) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@use \"sass:string\";\n@media (a: string.unquote(\"b:c\")) {b {c: d}}\n@media (a: min(1px, 2px)) and (b: c) {b {c: d}}\n@media (a: foo(1.0)) {b {c: d}}\n", "@media (a: b:c) {\n  b {\n    c: d;\n  }\n}\n@media (a: 1px) and (b: c) {\n  b {\n    c: d;\n  }\n}\n@media (a: foo(1)) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("a {@media (a: &) {b {c: d}}}\n", "@media (a: a) {\n  a b {\n    c: d;\n  }\n}\n");
}

test "api: quotes a media feature value writes stay and comments of the source go" {
    // Verified with the official CLI.
    try expectCompilesTo("@media (a: '\"b\"') {c {d: e}}\n@media (a: \"'b'\") {c {d: e}}\n@media (a: '\"b\" c') {c {d: e}}\n@media (a: #{'\"b\"'}) {c {d: e}}\n", "@media (a: \"b\") {\n  c {\n    d: e;\n  }\n}\n@media (a: 'b') {\n  c {\n    d: e;\n  }\n}\n@media (a: \"b\" c) {\n  c {\n    d: e;\n  }\n}\n@media (a: \"b\") {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@media (a: b /*)*/) {c {d: e}}\n@media (a /*)*/ : b) {c {d: e}}\n@media (a: \"b\") /* c */ {x {y: z}}\n@media (a: \"b\") /* c */ and (c: d) {x {y: z}}\n", "@media (a: b) {\n  c {\n    d: e;\n  }\n}\n@media (a: b) {\n  c {\n    d: e;\n  }\n}\n@media (a: b) {\n  x {\n    y: z;\n  }\n}\n@media (a: b) and (c: d) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media (a: #{b}) /* c */ {x {y: z}}\n@media screen /* c */ and (a: \"b\") {x {y: z}}\n@media #{a} /* c */ and (b: c) {c {d: e}}\n@media (a: \"/* x */\") /* y */ {c {d: e}}\n", "@media (a: b) {\n  x {\n    y: z;\n  }\n}\n@media screen and (a: b) {\n  x {\n    y: z;\n  }\n}\n@media a and (b: c) {\n  c {\n    d: e;\n  }\n}\n@media (a: /* x */) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@media screen/**/and (a: b) {c {d: e}}\n@media (a: b/**/c) {c {d: e}}\n@media (a: 1/**/+ 2) {c {d: e}}\n@media ((a: b)/**/and (c: d)) {c {d: e}}\n", "@media screen and (a: b) {\n  c {\n    d: e;\n  }\n}\n@media (a: b c) {\n  c {\n    d: e;\n  }\n}\n@media (a: 3) {\n  c {\n    d: e;\n  }\n}\n@media ((a: b) and (c: d)) {\n  c {\n    d: e;\n  }\n}\n");
}

test "api: a range in a group of media conditions is evaluated" {
    // Verified with the official CLI.
    try expectCompilesTo("@media ((width >= 1 + 2) and (height > 2.0px)) {c {d: e}}\n@media (not (width >= 1.0px)) {c {d: e}}\n@media (width >= (1 + 2)) {c {d: e}}\n", "@media ((width >= 3) and (height > 2px)) {\n  c {\n    d: e;\n  }\n}\n@media not (width >= 1px) {\n  c {\n    d: e;\n  }\n}\n@media (width >= 3) {\n  c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@media ((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((a: 1.0)))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))) {c {d: e}}\n", "@media ((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((((a: 1)))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))) {\n  c {\n    d: e;\n  }\n}\n");
}

test "api: a media condition that is no feature is an expression" {
    // Verified with the official CLI.
    try expectCompilesTo("@media (\"a\") and (b: c) {x {y: z}}\n@media (1 + 2) {x {y: z}}\n@media (a and b) {x {y: z}}\n@media (1.0) {x {y: z}}\n@media (\"a\" \"b\") and (\"c\") {x {y: z}}\n", "@media (a) and (b: c) {\n  x {\n    y: z;\n  }\n}\n@media (3) {\n  x {\n    y: z;\n  }\n}\n@media (b) {\n  x {\n    y: z;\n  }\n}\n@media (1) {\n  x {\n    y: z;\n  }\n}\n@media (a b) and (c) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media (a or b) {x {y: z}}\n@media ((a)) {x {y: z}}\n@media ((\"a\") and (\"b\")) {x {y: z}}\n@media ((1 + 2) and (b)) {x {y: z}}\n@media (RED) {x {y: z}}\n@media (#FFF) {x {y: z}}\n", "@media (a) {\n  x {\n    y: z;\n  }\n}\n@media ((a)) {\n  x {\n    y: z;\n  }\n}\n@media ((a) and (b)) {\n  x {\n    y: z;\n  }\n}\n@media ((3) and (b)) {\n  x {\n    y: z;\n  }\n}\n@media (RED) {\n  x {\n    y: z;\n  }\n}\n@media (#FFF) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media (a == b) {x {y: z}}\n@media (a != b) {x {y: z}}\n@media (a >= b == c) {x {y: z}}\n@media (a = b) {x {y: z}}\n@media (1 <= 2 < 3) {x {y: z}}\n", "@media (false) {\n  x {\n    y: z;\n  }\n}\n@media (true) {\n  x {\n    y: z;\n  }\n}\n@media (a >= false) {\n  x {\n    y: z;\n  }\n}\n@media (a = b) {\n  x {\n    y: z;\n  }\n}\n@media (1 <= 2 < 3) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media (nota) {x {y: z}}\n@media (not-a) {x {y: z}}\n@media (NOT (a)) {x {y: z}}\n@media (a !important) {x {y: z}}\n", "@media (nota) {\n  x {\n    y: z;\n  }\n}\n@media (not-a) {\n  x {\n    y: z;\n  }\n}\n@media not (a) {\n  x {\n    y: z;\n  }\n}\n@media (a !important) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media (a: b // /*\n c /**/) {x {y: z}}\n@media (a: b // )\n c) {x {y: z}}\n@media (a: b // \"\n c) {x {y: z}}\n@media (a: url(//x)) {x {y: z}}\n", "@media (a: b c) {\n  x {\n    y: z;\n  }\n}\n@media (a: b c) {\n  x {\n    y: z;\n  }\n}\n@media (a: b c) {\n  x {\n    y: z;\n  }\n}\n@media (a: url(//x)) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompileErrorMessage("@media () {x {y: z}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("@media screen and ( ) {x {y: z}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("@media (not a) {x {y: z}}\n", "/tmp/in.scss", "expected media condition in parentheses.");
    try expectCompileErrorMessage("@media (not) {x {y: z}}\n", "/tmp/in.scss", "Expected whitespace.");
    try expectCompileErrorMessage("@media (not(a)) {x {y: z}}\n", "/tmp/in.scss", "Expected whitespace.");
}

test "api: a group of media conditions is checked as the official CLI checks it" {
    // Verified with the official CLI.
    try expectCompilesTo("@media (not\x0c(a)) {x {y: z}}\n@media ((a) AND (b) and (c)) {x {y: z}}\n@media ((a) or (b) or (c)) {x {y: z}}\n@media (not #{\"(a)\"}) {x {y: z}}\n", "@media not (a) {\n  x {\n    y: z;\n  }\n}\n@media ((a) and (b) and (c)) {\n  x {\n    y: z;\n  }\n}\n@media ((a) or (b) or (c)) {\n  x {\n    y: z;\n  }\n}\n@media not (a) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompileErrorMessage("@media ((a) != b) {x {y: z}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media ((a) and b) {x {y: z}}\n", "/tmp/in.scss", "expected media condition in parentheses.");
    try expectCompileErrorMessage("@media ((a) b) {x {y: z}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media ((a) or (b) and (c)) {x {y: z}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media ((a) and) {x {y: z}}\n", "/tmp/in.scss", "Expected whitespace.");
    try expectCompileErrorMessage("@media (null) {x {y: z}}\n", "/tmp/in.scss", "Expected token.");
    try expectCompileErrorMessage("$n: null;\n@media screen and ($n) {x {y: z}}\n", "/tmp/in.scss", "Expected token.");
}

test "api: parentheses in a string that a media feature value keeps are text" {
    // Verified with the official CLI.
    try expectCompilesTo("@media (a: '\"x)y\"') {b {c: d}}\n@media (a: '\"x ()\"') {b {c: d}}\n@media (a: \"x ()\") {b {c: d}}\n@media (a: \"'x)y'\") and (b: '\")\"') {b {c: d}}\n", "@media (a: \"x)y\") {\n  b {\n    c: d;\n  }\n}\n@media (a: \"x ()\") {\n  b {\n    c: d;\n  }\n}\n@media (a: x ()) {\n  b {\n    c: d;\n  }\n}\n@media (a: 'x)y') and (b: \")\") {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@media ((null)) {x {y: z}}\n@media (not (null)) {x {y: z}}\n@media ((a) and (null)) {x {y: z}}\n@media (a: \"and ()\") {x {y: z}}\n", "@media (()) {\n  x {\n    y: z;\n  }\n}\n@media not () {\n  x {\n    y: z;\n  }\n}\n@media ((a) and ()) {\n  x {\n    y: z;\n  }\n}\n@media (a: and ()) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompileErrorMessage("@media (a) or (null) {x {y: z}}\n", "/tmp/in.scss", "Expected token.");
    try expectCompileErrorMessage("@media (a: b), (null) {x {y: z}}\n", "/tmp/in.scss", "Expected token.");
}

test "api: strings and comments that a media feature value writes are skipped as text" {
    // Verified with the official CLI.
    try expectCompilesTo("@media (a: \"/*(*/\") and (b) {x {y: z}}\n@media (not (a: '\"x)y\"')) {x {y: z}}\n@media (a: '\"x) and(y\"') {x {y: z}}\n@media (a: \"/* ' */\") {x {y: z}}\n", "@media (a: /*(*/) and (b) {\n  x {\n    y: z;\n  }\n}\n@media not (a: \"x)y\") {\n  x {\n    y: z;\n  }\n}\n@media (a: \"x) and(y\") {\n  x {\n    y: z;\n  }\n}\n@media (a: /* ' */) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompileErrorMessage("@media (a: \"/*(*/\") and (null) {x {y: z}}\n", "/tmp/in.scss", "Expected token.");
    try expectCompileErrorMessage("@media (a: '\"'), (null) {x {y: z}}\n", "/tmp/in.scss", "Expected \".");
    try expectCompileErrorMessage("@media (a: \"'\") {x {y: z}}\n", "/tmp/in.scss", "Expected '.");
    try expectCompileErrorMessage("@media (a: \"x /* y\") {x {y: z}}\n", "/tmp/in.scss", "expected more input.");
}

test "api: the first thing that makes an evaluated media query no query is reported" {
    // Verified with the official CLI.
    try expectCompilesTo("@media (a: 'url(foo/*bar)') {x {y: z}}\n@media (a: url(#{\"x/*y\"})) {b {c: d}}\n@media (a: \"\\\\(\") {b {c: d}}\n", "@media (a: url(foo/*bar)) {\n  x {\n    y: z;\n  }\n}\n@media (a: url(x/*y)) {\n  b {\n    c: d;\n  }\n}\n@media (a: \\() {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompileErrorMessage("@media (null), (a: \"'\") {b {c: d}}\n", "/tmp/in.scss", "Expected token.");
    try expectCompileErrorMessage("@media (null) and (a: \"/*\") {b {c: d}}\n", "/tmp/in.scss", "Expected token.");
    try expectCompileErrorMessage("@media (a: \"( ()\") {b {c: d}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media (a: \"((x)\") {b {c: d}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media (a: url(#{\"a'b\"})) {b {c: d}}\n", "/tmp/in.scss", "Expected '.");
}

test "api: what an expression leaves unread in an interpolation or a rule header is an error" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: \"#{a ? b}\"}\n", "/tmp/in.scss", "expected \"}\".");
    try expectCompileErrorMessage("a {b: #{a b:c}}\n", "/tmp/in.scss", "expected \"}\".");
    try expectCompileErrorMessage(".a#{b ? c} {d: e}\n", "/tmp/in.scss", "expected \"}\".");
    try expectCompileErrorMessage("@each $i in a ? b {}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@each $i in a b:c {x {y: $i}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@if a ? b {x {y: z}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@if a:b {x {y: z}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@while false ? b {x {y: z}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@for $i from 1 ? 2 through 3 {x {y: z}}\n", "/tmp/in.scss", "Expected \"to\" or \"through\".");
    try expectCompileErrorMessage("@for $i from 1 through 3 ? 4 {x {y: z}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@debug a:b;\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("@warn a ? b;\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("@error a ? b;\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("@function f() {@return a ? b;}\na {b: f()}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("@media (a ? b) {x {y: z}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media (a: b) and (c: d e:f) {x {y: z}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media (a: b /* c */ ? d) {x {y: z}}\n", "/tmp/in.scss", "expected \")\".");
}

test "api: a variable in calc() is to exist, however calc is written" {
    // Verified with the official CLI.
    try expectCompilesTo("$v: 2px;\na {b: calc($v); c: -webkit-calc($v + 1px); d: CALC(1px + $v); e: Calc(1px + 2px); f: -webkit-calc($u); g: -MOZ-CALC(1px + $u)}\n", "a {\n  b: 2px;\n  c: -webkit-calc($v + 1px);\n  d: 3px;\n  e: 3px;\n  f: -webkit-calc($u);\n  g: -moz-calc(1px + $u);\n}\n");
    try expectCompileFails("a {b: calc($u)}\n", "/tmp/in.scss");
    try expectCompileFails("a {b: calc(1px + $u) c}\n", "/tmp/in.scss");
    try expectCompileFails("$x: calc($u);\n", "/tmp/in.scss");
    try expectCompileFails("a {b: CALC($u)}\n", "/tmp/in.scss");
    try expectCompileFails("a {b: calc(1px + m.$u)}\n", "/tmp/in.scss");
}

test "api: a variable in a media feature is to exist" {
    // Verified with the official CLI.
    try expectCompileFails("@media (a: 1 + $u) {x {y: z}}\n", "/tmp/in.scss");
    try expectCompileFails("@media screen and (a: f($u)) {x {y: z}}\n", "/tmp/in.scss");
    try expectCompileFails("@media ($x) {x {y: z}}\n", "/tmp/in.scss");
}

test "api: the flag of @extend is read as the official CLI reads it" {
    // Verified with the official CLI.
    try expectCompilesTo("a {@extend .a !optional;}\nb {@extend .a !OPTIONAL}\nc {@extend .a!optional; d: e}\nf {@extend .a !optional /* c */ ;}\n", "c {\n  d: e;\n}\n");
    try expectCompileErrorMessage("a {@extend .a !foo;}\n", "/tmp/in.scss", "Expected \"optional\".");
    try expectCompileErrorMessage("a {@extend .a ! optional;}\n", "/tmp/in.scss", "Expected \"optional\".");
    try expectCompileErrorMessage("a {@extend .a !optional b;}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {@extend !optional;}\n", "/tmp/in.scss", "expected selector.");
    try expectCompileErrorMessage("a {@extend .a !optionalx;}\n", "/tmp/in.scss", "Expected \"optional\"");
    try expectCompileErrorMessage("a {@extend .a !;}\n", "/tmp/in.scss", "Expected \"optional\".");
}

test "api: what the header of @else if or @each leaves unread is an error" {
    // Verified with the official CLI.
    try expectCompilesTo("@if false {} @else if false {} @else {a {b: c}}\n@each $k, $v in (a: b) {x {#{$k}: $v}}\n", "a {\n  b: c;\n}\n\nx {\n  a: b;\n}\n");
    try expectCompileErrorMessage("@if false {} @else if a ? b {x {y: z}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@if false {} @elseif a ? b {x {y: z}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@each $i in a ? b;\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@each $i in a b;\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@if false {} @else if true;\n", "/tmp/in.scss", "expected \"{\".");
}

test "api: what an interpolation in text leaves unread is an error" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: foo#{a ? b}}\n", "/tmp/in.scss", "expected \"}\".");
    try expectCompileErrorMessage("a {b#{c ? d}: e}\n", "/tmp/in.scss", "expected \"}\".");
    try expectCompileErrorMessage("a {b: foo#{a b:c}bar}\n", "/tmp/in.scss", "expected \"}\".");
    try expectCompileErrorMessage("a {b: f#{a} g#{b ? c}}\n", "/tmp/in.scss", "expected \"}\".");
}

test "api: an error after a media feature keeps its own message" {
    // Verified with the official CLI: the second rule reports its variable.
    const alloc = std.testing.allocator;
    const source = "@media (a: if(sass(true): 1; else: 3)) {x {y: z}}\na {b: $u}\n";
    if (compileSourceToCss(alloc, source, "/tmp/in.scss", &.{}, .{})) |css| {
        alloc.free(css);
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expect(!std.mem.eql(u8, error_format_mod.currentContextMessage() orelse "", "expected \")\"."));
}

test "api: the arguments of an ordinary function inside a calculation are ordinary expressions" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc(foo(a=b)); c: CALC(foo(a=b)); d: calc(1px + foo(a=b, c=d)); e: calc(foo(bar(a=b)))}\n", "a {\n  b: calc(foo(a=b));\n  c: calc(foo(a=b));\n  d: calc(1px + foo(a=b, c=d));\n  e: calc(foo(bar(a=b)));\n}\n");
    try expectCompilesTo("a {b: calc(foo(a + b)); c: calc(foo(a - b)); d: min(1px, foo(a + b)); e: calc(foo(\"x\" + y)); f: calc(1px + foo(2 * 3))}\n", "a {\n  b: calc(foo(ab));\n  c: calc(foo(a-b));\n  d: min(1px, foo(ab));\n  e: calc(foo(\"xy\"));\n  f: calc(1px + foo(6));\n}\n");
    try expectCompilesTo("@function f() {@return a + b}\na {c: calc(f()); d: calc(1px + f())}\n", "a {\n  c: calc(ab);\n  d: calc(1px + ab);\n}\n");
    try expectCompilesTo("a {b: calc(1px + 1%); c: calc(1px + (2% + 3px)); d: min(1px + 1%, 2px); e: calc(var(--x) + 1px)}\n", "a {\n  b: calc(1px + 1%);\n  c: calc(1px + 2% + 3px);\n  d: min(1px + 1%, 2px);\n  e: calc(var(--x) + 1px);\n}\n");
    try expectCompileErrorMessage("@function f() {@return 1px + 1%}\na {c: calc(f())}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("a {b: calc(foo(1px + 1%))}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("a {b: calc(1px + foo(100% - 10px))}\n", "/tmp/in.scss", "100% and 10px have incompatible units.");
}

fn expectCompileErrorStart(source: []const u8, want_start: u32) !void {
    // The innermost span is kept, so one left by another compile would stay.
    error_format_mod.clearErrorContext();
    try expectCompileFails(source, "/tmp/in.scss");
    const recorded = error_format_mod.error_state.last_error_ctx;
    try std.testing.expect(recorded.has_value);
    try std.testing.expectEqual(want_start, recorded.span_start);
}

test "api: an error in an interpolation inside another is placed in the source" {
    // Verified with the official CLI (1:13, 1:15, 1:18).
    try expectCompileErrorStart("a {b: f#{g#{$u}}}\n", 12);
    try expectCompileErrorStart("a {b: \"x#{\"y#{$u}\"}\"}\n", 14);
    try expectCompileErrorStart("a {b: f#{g#{h#{1 ? 2}}}}\n", 17);
}

test "api: arithmetic keeps the context of the call it is written in" {
    // Verified with the official CLI.
    const fns = "@function px() {@return 1px}\n@function pct() {@return 1%}\n@function f($v) {@return $v}\n";
    try expectCompilesTo(fns ++ "a {b: min(px() + pct(), 2px); c: calc(foo(min(px() + pct(), 2px))); d: clamp(px(), px() - pct(), 2px)}\n", "a {\n  b: min(1px + 1%, 2px);\n  c: calc(foo(min(1px + 1%, 2px)));\n  d: clamp(1px, 1px - 1%, 2px);\n}\n");
    try expectCompileErrorMessage(fns ++ "$a: 1px;\n$b: 1%;\na {x: calc(f($a + $b))}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage(fns ++ "a {x: calc(foo(px() + pct()))}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@use \"sass:math\";\n" ++ fns ++ "a {x: math.min(px() + pct(), 2px)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    // min(), max(), round(), and abs() whose arguments are no calculation
    // are the Sass functions.
    try expectCompileErrorMessage(fns ++ "a {x: min(px() + pct(), 2px % 3px)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage(fns ++ "a {x: min(px() + pct(), \"x\")}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage(fns ++ "a {x: round(px() + pct(), 2px % 3px)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage(fns ++ "$l: 2px;\na {x: min(px() + pct(), $l...)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    // So is one whose name is interpolated, or that a module brought in.
    try expectCompileErrorMessage(fns ++ "a {x: #{min}(px() + pct())}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@use \"sass:math\" as *;\n" ++ fns ++ "a {x: min(px() + pct(), 2px)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompilesTo("@function g($x) {@return $x}\na {b: #{min}(g(a) + g(b))}\n", "a {\n  b: min(ab);\n}\n");
    try expectCompileErrorMessage(fns ++ "a {x: min(px() + pct(), (2px,)...)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("a {x: min(1px + 1%, (2px,)...)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("a {x: max((1px + 1%, 2px)...)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
}

test "api: arithmetic in the arguments of a module function inside a calculation is ordinary" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:list\";\na {b: calc(list.nth(a + b, 1))}\n", "a {\n  b: calc(ab);\n}\n");
    try expectCompilesTo("@use \"sass:math\";\na {b: calc(math.abs(1 + 1) * 1px)}\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo(".field {b: tan(var(--o-angle) / 2); c: calc(tan(var(--o-angle) / 2)); d: calc(var(--r) * tan(45deg))}\n", ".field {\n  b: tan(var(--o-angle) / 2);\n  c: tan(var(--o-angle) / 2);\n  d: calc(var(--r) * 1);\n}\n");
    try expectCompilesTo("@function px() {@return 1px}\n@function pct() {@return 1%}\na {b: min(px() + pct(), 2px); c: calc(px() + pct())}\n", "a {\n  b: min(1px + 1%, 2px);\n  c: calc(1px + 1%);\n}\n");
    try expectCompileErrorMessage("@function px() {@return 1px}\n@function pct() {@return 1%}\na {b: min(2px % 3px, px() + pct())}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@use \"sass:list\";\n@function px() {@return 1px}\n@function pct() {@return 1%}\na {b: calc(list.nth(px() + pct(), 1))}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
}

test "api: CALC() is checked as calc() is" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: CALC(1 + 2); c: Calc(1px + 1%); d: cAlc(1px*2)}\n", "a {\n  b: 3;\n  c: calc(1px + 1%);\n  d: 2px;\n}\n");
    try expectCompileErrorMessage("a {b: CALC(5 % 2)}\n", "/tmp/in.scss", "This operation can't be used in a calculation.");
    try expectCompileErrorMessage("a {b: CALC(1 == 2)}\n", "/tmp/in.scss", "This operation can't be used in a calculation.");
    try expectCompileErrorMessage("a {b: CALC(1, 2)}\n", "/tmp/in.scss", "Only 1 argument allowed, but 2 were passed.");
    try expectCompileErrorMessage("a {b: CALC()}\n", "/tmp/in.scss", "Missing argument.");
    try expectCompileErrorMessage("a {b: CALC(\"a\")}\n", "/tmp/in.scss", "This expression can't be used in a calculation.");
}

test "api: a function is looked up by its name as written, CALC() or not" {
    // Verified with the official CLI.
    try expectCompilesTo("@function CALC($x) {@return 42px}\na {b: CALC(1px)}\n", "a {\n  b: 42px;\n}\n");
    try expectCompilesTo("@function calc($x) {@return 42px}\na {b: CALC(1px)}\n", "a {\n  b: 1px;\n}\n");
    try expectCompilesTo("@function CALC($x) {@return 42px}\na {b: calc(1px)}\n", "a {\n  b: 1px;\n}\n");
    try expectCompilesTo("@function calc($x) {@return 42px}\na {b: calc(1px)}\n", "a {\n  b: 42px;\n}\n");
    try expectCompilesTo("@function Calc($x) {@return 42px}\na {b: CALC(1px)}\n", "a {\n  b: 1px;\n}\n");
    try expectCompilesTo("@function CALC($x) {@return 42px}\na {b: CALC(5 % 2)}\n", "a {\n  b: 42px;\n}\n");
}

test "api: a calculation function is one in any case of its name" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: MAX(1px, var(--x) + 1px)}\n", "a {\n  b: max(1px, var(--x) + 1px);\n}\n");
    try expectCompilesTo("a {b: CLAMP(1px, 2px, 100% - 1px)}\n", "a {\n  b: clamp(1px, 2px, 100% - 1px);\n}\n");
    try expectCompilesTo("a {b: Min(2px, 1px + 1%); c: ABS(-1px - 1%); d: SQRT(1px + 1%); e: Hypot(1px + 1%)}\n", "a {\n  b: min(2px, 1px + 1%);\n  c: abs(-1px - 1%);\n  d: sqrt(1px + 1%);\n  e: hypot(1px + 1%);\n}\n");
    try expectCompilesTo("a {b: Clamp(1px + 1%, 2px, 3px); c: Max(1px, 2px); d: Calc-Size(auto, size)}\n", "a {\n  b: clamp(1px + 1%, 2px, 3px);\n  c: 2px;\n  d: calc-size(auto, size);\n}\n");
    try expectCompilesTo("@function MIN($a...) {@return x}\na {b: MIN(1px, 2px)}\n", "a {\n  b: x;\n}\n");
    try expectCompilesTo("@function min($a...) {@return x}\na {b: MIN(1px, 2px)}\n", "a {\n  b: 1px;\n}\n");
    try expectCompilesTo("@function MIN($a...) {@return x}\na {b: min(1px, 2px)}\n", "a {\n  b: 1px;\n}\n");
    try expectCompilesTo("@function Clamp($a...) {@return x}\na {b: Clamp(1px, 2px, 3px)}\n", "a {\n  b: x;\n}\n");
    try expectCompilesTo("$a: 1px;\na {b: MIN($a, 2px)}\n", "a {\n  b: 1px;\n}\n");
}

test "api: a function named like a calculation is no calculation inside one" {
    // Verified with the official CLI.
    try expectCompilesTo("@function min($a...) {@return 1px}\na {b: clamp(1px, min(1px), 3px)}\n", "a {\n  b: 1px;\n}\n");
    try expectCompilesTo("a {b: clamp(1px, Min(1px, 2%), 3px); c: calc(MAX(1px, 2%) + 1px)}\n", "a {\n  b: clamp(1px, min(1px, 2%), 3px);\n  c: calc(max(1px, 2%) + 1px);\n}\n");
    try expectCompilesTo("a {b: POW(var(--x)); c: CLAMP(var(--x), 1px + 1%); d: ATAN2(var(--x)); e: Mod(var(--x))}\n", "a {\n  b: pow(var(--x));\n  c: clamp(var(--x), 1px + 1%);\n  d: atan2(var(--x));\n  e: mod(var(--x));\n}\n");
    try expectCompilesTo("a {b: Pow(#{\"var(--x)\"}); c: MOD(a); d: CLAMP(a, b)}\n", "a {\n  b: pow(var(--x));\n  c: mod(a);\n  d: clamp(a, b);\n}\n");
    try expectCompileErrorMessage("@function Min($a...) {@return red}\na {b: clamp(1px, Min(1px), 3px)}\n", "/tmp/in.scss", "Value red can't be used in a calculation.");
    try expectCompileErrorMessage("@function MIN($a...) {@return \"x\"}\na {b: calc(MIN(1px, 2px))}\n", "/tmp/in.scss", "Value \"x\" can't be used in a calculation.");
    try expectCompileErrorMessage("@function Sqrt($a) {@return (1px 2px)}\na {b: calc(Sqrt(4) + 1px)}\n", "/tmp/in.scss", "Value (1px 2px) can't be used in a calculation.");
    try expectCompileErrorMessage("@function MIN($a...) {@return red}\na {b: calc(MIN(1px, 2px) + 1px)}\n", "/tmp/in.scss", "Value red can't be used in a calculation.");
    try expectCompileErrorMessage("@function min($a...) {@return red}\na {b: clamp(1px, min(1px), 3px)}\n", "/tmp/in.scss", "Value red can't be used in a calculation.");
    try expectCompileErrorMessage("@function Min($a...) {@return 1px}\na {b: clamp(Min(1px, 2px))}\n", "/tmp/in.scss", "3 arguments required, but only 1 was passed.");
    try expectCompileErrorMessage("a {b: calc(1px MAX(1px, 2%))}\n", "/tmp/in.scss", "Missing math operator.");
}

test "api: arithmetic on a function named like a calculation calls the function" {
    // Verified with the official CLI.
    try expectCompilesTo("@function min($a...) {@return 42px}\na {b: MAX(min(1px) + 1px, 3px); c: max(min(1px) + 1px, 3px)}\n", "a {\n  b: 43px;\n  c: 43px;\n}\n");
    try expectCompilesTo("@function min($a...) {@return 42px}\na {b: CLAMP(0px, min(1px) / 2, 100px); c: calc(min(1px) * 2)}\n", "a {\n  b: 21px;\n  c: 84px;\n}\n");
    try expectCompilesTo("@function max($a...) {@return 42px}\n@function clamp($a...) {@return 42px}\na {b: calc(max(1px) - 2px); c: calc(clamp(1px) - 2px)}\n", "a {\n  b: 40px;\n  c: 40px;\n}\n");
    try expectCompilesTo("a {b: max(min(1px, 2%) + 1px, 3px); c: calc(min(1px, 2%) / 2)}\n", "a {\n  b: max(min(1px, 2%) + 1px, 3px);\n  c: calc(min(1px, 2%) / 2);\n}\n");
}

test "api: arithmetic on a calculation inside a calculation resolves its arguments" {
    // Verified with the official CLI.
    try expectCompilesTo("$a: 1px;\na {b: calc(min($a, 2px) + 1px)}\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo("$a: 1%;\na {b: calc(min($a, 2px) + 1px)}\n", "a {\n  b: calc(min(1%, 2px) + 1px);\n}\n");
    try expectCompilesTo("a {b: calc(min(1px, 2%) + 1px); c: calc(max(1px, 2%) / 2); d: calc(clamp(1px, 2%, 3px) * 2)}\n", "a {\n  b: calc(min(1px, 2%) + 1px);\n  c: calc(max(1px, 2%) / 2);\n  d: calc(clamp(1px, 2%, 3px) * 2);\n}\n");
    try expectCompilesTo("a {b: calc(calc(1px + 2%) * 2); c: calc(1px - min(1px, 2%)); d: calc(1px - calc(1px + 2%))}\n", "a {\n  b: calc((1px + 2%) * 2);\n  c: calc(1px - min(1px, 2%));\n  d: calc(1px - (1px + 2%));\n}\n");
    try expectCompilesTo("a {b: calc(100% - max(var(--a), 2px)); c: calc(min(var(--a), 2px) * -1)}\n", "a {\n  b: calc(100% - max(var(--a), 2px));\n  c: calc(min(var(--a), 2px) * -1);\n}\n");
    try expectCompilesTo("a {b: min(max(1px, 2%) + 1px, 3px); c: calc((min(1px, 2%) + 1px) * 2); d: calc(1px + min(#{1px}, 2%))}\n", "a {\n  b: min(max(1px, 2%) + 1px, 3px);\n  c: calc((min(1px, 2%) + 1px) * 2);\n  d: calc(1px + min(1px, 2%));\n}\n");
    try expectCompileFails("a {b: calc(min($u, 2px) + 1px)}\n", "/tmp/in.scss");
}

test "api: a calculation beside a slash is one in any case of its name" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: CALC(1)/2; c: calc(1)/2; d: 1/CALC(2); e: Calc(1px + 1%)/2}\n", "a {\n  b: 1/2;\n  c: 1/2;\n  d: 1/2;\n  e: calc(1px + 1%)/2;\n}\n");
    try expectCompilesTo("@function CALC($a) {@return 3}\na {b: CALC(1)/2}\n", "a {\n  b: 1.5;\n}\n");
}

test "api: a slash beside calc() divides inside a calculation and once the value is a number" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: min(calc(2px) / 2, 3px); c: max(CALC(4px) / 2, 1px); d: calc(1px + min(calc(4px) / 2, 3px))}\n", "a {\n  b: 1px;\n  c: 2px;\n  d: 3px;\n}\n");
    try expectCompilesTo("$g: 20px;\na {b: max(calc($g * 2) / 2, 4px); c: calc(var(--x) + CALC(4px) / 2)}\n", "a {\n  b: 20px;\n  c: calc(var(--x) + 2px);\n}\n");
    try expectCompilesTo("a {b: (calc(1))/2; c: (CALC(1))/2; d: (calc(1)/2); e: calc(1)/2/3; f: 1/calc(2)/3}\n", "a {\n  b: 0.5;\n  c: 0.5;\n  d: 0.5;\n  e: 1/2/3;\n  f: 1/2/3;\n}\n");
    try expectCompilesTo("a {b: calc(1px + 1%)/2; c: calc(1)/calc(2); d: calc(var(--x))/2}\n", "a {\n  b: calc(1px + 1%)/2;\n  c: 1/2;\n  d: calc(var(--x))/2;\n}\n");
}

test "api: a clamp() with a product the browser works out is kept" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: clamp(1rem, 2vw * var(--s), 3rem); c: clamp(1rem, var(--a) / 2, 3rem)}\n", "a {\n  b: clamp(1rem, 2vw * var(--s), 3rem);\n  c: clamp(1rem, var(--a) / 2, 3rem);\n}\n");
    try expectCompilesTo("a {b: clamp(1rem, (100vw - 2rem) * 0.1, 3rem); c: clamp(1px * var(--a), 2px, 3px); d: clamp(1px, 2px, 3px / var(--a))}\n", "a {\n  b: clamp(1rem, (100vw - 2rem) * 0.1, 3rem);\n  c: clamp(1px * var(--a), 2px, 3px);\n  d: clamp(1px, 2px, 3px / var(--a));\n}\n");
    try expectCompilesTo("a {b: calc(clamp(1rem, var(--a) * 2, 3rem) * -1); c: calc(100% - clamp(1rem, var(--a) / 2, 3rem))}\n", "a {\n  b: calc(clamp(1rem, var(--a) * 2, 3rem) * -1);\n  c: calc(100% - clamp(1rem, var(--a) / 2, 3rem));\n}\n");
    try expectCompilesTo("a {b: calc(100% - clamp(1rem, (100vw - 2rem) * 0.1, 3rem)); c: clamp(1px, 2px * 2, 3px)}\n", "a {\n  b: calc(100% - clamp(1rem, (100vw - 2rem) * 0.1, 3rem));\n  c: 3px;\n}\n");
}

test "api: a sum in a calculation takes no unitless number beside a unit" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc(min(1px, 2px) * 2); c: calc(1 + 1); d: calc(1px + 1 * 1px); e: calc(var(--x) + 1)}\n", "a {\n  b: 2px;\n  c: 2;\n  d: 2px;\n  e: calc(var(--x) + 1);\n}\n");
    try expectCompilesTo("a {b: 1px + 1}\n@function g($x) {@return $x + 1}\nc {d: calc(g(1px)); e: clamp(g(1px), 2px, 3px)}\n", "a {\n  b: 2px;\n}\n\nc {\n  d: 2px;\n  e: 2px;\n}\n");
    try expectCompilesTo("$a: 1px;\na {b: calc(#{$a + 1})}\n", "a {\n  b: calc(2px);\n}\n");
    try expectCompileErrorMessage("a {b: calc(min(2px, 3px) + 2)}\n", "/tmp/in.scss", "2px and 2 are incompatible.");
    try expectCompileErrorMessage("a {b: calc(min(1px, 2px) - 1)}\n", "/tmp/in.scss", "1px and 1 are incompatible.");
    try expectCompileErrorMessage("a {b: calc(min(1, 2) + 1px)}\n", "/tmp/in.scss", "1 and 1px are incompatible.");
    try expectCompileErrorMessage("@function f() {@return 1px}\na {b: calc(f() + 1)}\n", "/tmp/in.scss", "1px and 1 are incompatible.");
    try expectCompileErrorMessage("@function f() {@return 1px}\na {b: clamp(f() + 1, 2px, 3px)}\n", "/tmp/in.scss", "1px and 1 are incompatible.");
    try expectCompileErrorMessage("a {b: calc(min(1px, 2px) + 1s)}\n", "/tmp/in.scss", "1px and 1s are incompatible.");
    try expectCompileErrorMessage("a {b: min(clamp(1px, 1 + 1px, 3px), 2px)}\n", "/tmp/in.scss", "1 and 1px are incompatible.");
    try expectCompileErrorMessage("a {b: sqrt(1 + 1px)}\n", "/tmp/in.scss", "1 and 1px are incompatible.");
}

test "api: a written slash before a call divides when the call gives a number" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: 1/2/foo(); c: 1/2/var(--x); d: 1/2/rgb(1,2,3); e: 1/2/red; f: 1/2/url(a)}\n", "a {\n  b: 1/2/foo();\n  c: 1/2/var(--x);\n  d: 1/2/rgb(1, 2, 3);\n  e: 1/2/red;\n  f: 1/2/url(a);\n}\n");
    try expectCompilesTo("$a: 1;\na {b: $a/red; c: 1/rgb(1,2,3)}\n", "a {\n  b: 1/red;\n  c: 1/rgb(1, 2, 3);\n}\n");
    try expectCompilesTo("a {font: 12px/1.5/var(--x); b: 1/2/max(1px, 2%)}\n", "a {\n  font: 12px/1.5/var(--x);\n  b: 1/2/max(1px, 2%);\n}\n");
    try expectCompileErrorMessage("$a: red;\na {b: $a/1}\n", "/tmp/in.scss", "Undefined operation \"red / 1\".");
    try expectCompileErrorMessage("$a: red;\na {b: $a/blue}\n", "/tmp/in.scss", "Undefined operation \"red / blue\".");
}

test "api: a clamp() kept for its product still checks its numbers" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: clamp(1px, var(--a) * 2, 1s)}\n", "/tmp/in.scss", "1px and 1s are incompatible.");
    try expectCompileErrorMessage("a {b: clamp(1px, var(--a) * 2, 1)}\n", "/tmp/in.scss", "1px and 1 are incompatible.");
    try expectCompileErrorMessage("a {b: clamp(1px*1px, var(--a) * 2, 3px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: clamp(1s, 2px * var(--a), 3px)}\n", "/tmp/in.scss", "1s and 3px are incompatible.");
}

test "api: a written slash run keeps what is no number and the calculations after it" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc(1)/2/sqrt(4); c: 1/2/sqrt(4); d: 1/2/clamp(1,2,3); e: 1/2/sin(0); f: 1/2/SQRT(4)}\n", "a {\n  b: 1/2/2;\n  c: 1/2/2;\n  d: 1/2/2;\n  e: 1/2/0;\n  f: 1/2/2;\n}\n");
    try expectCompilesTo("@function f() {@return 1 2}\na {b: calc(1)/2/f(); c: 1/2/f(); d: 1/2/(a b)}\n", "a {\n  b: 1/2/1 2;\n  c: 1/2/1 2;\n  d: 1/2/a b;\n}\n");
    try expectCompilesTo("a {grid-area: 1/calc(var(--c) + 1)/var(--r); b: calc(var(--x))/2/foo(); c: calc(100% - 1px)/2/var(--y); d: calc(var(--x))/2/3}\n", "a {\n  grid-area: 1/calc(var(--c) + 1)/var(--r);\n  b: calc(var(--x))/2/foo();\n  c: calc(100% - 1px)/2/var(--y);\n  d: calc(var(--x))/2/3;\n}\n");
    try expectCompilesTo("a {b: 1/2/calc(2); c: 1/min(1, 2); d: min(1, 2)/2}\n", "a {\n  b: 1/2/2;\n  c: 1;\n  d: 0.5;\n}\n");
}

test "api: a calculation in a written slash run stays in it for what follows" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: 1/2/sqrt(4)/foo(); c: calc(1)/2/sqrt(4)/foo(); d: 1/2/sqrt(4)/var(--x); e: 1/2/sqrt(4)/3/foo()}\n", "a {\n  b: 1/2/2/foo();\n  c: 1/2/2/foo();\n  d: 1/2/2/var(--x);\n  e: 1/2/2/3/foo();\n}\n");
    try expectCompilesTo("a {grid-area: 1/2/clamp(1, 2, 3)/foo(); b: 1/2/sqrt(var(--x))/foo()}\n", "a {\n  grid-area: 1/2/2/foo();\n  b: 1/2/sqrt(var(--x))/foo();\n}\n");
    try expectCompilesTo("a {b: calc(1)/sqrt(4); c: sqrt(4)/calc(2); d: calc(1)/clamp(1,2,3); e: clamp(1,2,3)/calc(2); f: calc(1)/sqrt(4)/foo()}\n", "a {\n  b: 1/2;\n  c: 2/2;\n  d: 1/2;\n  e: 2/2;\n  f: 1/2/foo();\n}\n");
    try expectCompilesTo("a {b: calc(1)/abs(-2); c: calc(1)/min(1, 2); d: (calc(1))/2}\n", "a {\n  b: 0.5;\n  c: 1;\n  d: 0.5;\n}\n");
    try expectCompilesTo("$x: 1px;\na {b: calc(#{\"1px\"})/2/foo(); c: calc(#{$x})/2/var(--x); d: 1/2/3/foo(); e: 1px/2em/foo()}\n", "a {\n  b: calc(1px)/2/foo();\n  c: calc(1px)/2/var(--x);\n  d: 1/2/3/foo();\n  e: 1px/2em/foo();\n}\n");
    try expectCompilesTo("@use \"sass:list\";\n$v: list.slash(a, b);\na {b: $v/c}\n", "a {\n  b: a / b/c;\n}\n");
}

test "api: a strict sum is checked in arguments and parameter defaults too" {
    // Verified with the official CLI.
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(1px + 1%));\n", "a {\n  b: calc(1px + 1%);\n}\n");
    try expectCompilesTo("@function f($a: 1px, $x: $a + 1) {@return $x}\na {b: f()}\n", "a {\n  b: 2px;\n}\n");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}}\n@include m(calc(min(2px, 3px) + 2));\n", "/tmp/in.scss", "2px and 2 are incompatible.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}}\n@include m(clamp(1px + 1, 2px, 3px));\n", "/tmp/in.scss", "1px and 1 are incompatible.");
    try expectCompileErrorMessage("$v: calc(min(2px, 3px) + 2);\na {b: $v}\n", "/tmp/in.scss", "2px and 2 are incompatible.");
    try expectCompileErrorMessage("@function f($x: CALC(1px + 1)) {@return $x}\na {b: f()}\n", "/tmp/in.scss", "1px and 1 are incompatible.");
    try expectCompileErrorMessage("@function f($x: clamp(1px + 1, 2px, 3px)) {@return $x}\na {b: f()}\n", "/tmp/in.scss", "1px and 1 are incompatible.");
}

test "api: a module is configured with a sum written in a calculation" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try writeApiTmpFileAll(&tmp_dir, "_lib.scss",
        \\$v: 0 !default;
        \\a { b: $v; }
    );
    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);

    // Verified with the official CLI.
    inline for (.{
        .{ "@use \"lib\" with ($v: calc(1px + 2px));\n", "a {\n  b: 3px;\n}\n" },
        .{ "@use \"lib\" with ($v: clamp(1px, 1px + 2px, 5px));\n", "a {\n  b: 3px;\n}\n" },
        .{ "@use \"lib\" with ($v: calc(1px + 1%));\n", "a {\n  b: calc(1px + 1%);\n}\n" },
        .{ "@use \"lib\" with ($v: calc(min(1px, 2%) + 1px));\n", "a {\n  b: calc(min(1px, 2%) + 1px);\n}\n" },
        .{ "@use \"lib\" with ($v: calc(1px - (2px + 1%)));\n", "a {\n  b: calc(1px - (2px + 1%));\n}\n" },
        .{ "@use \"lib\" with ($v: calc(1px - min(1px, 2% + 1px)));\n", "a {\n  b: calc(1px - min(1px, 2% + 1px));\n}\n" },
        .{ "@use \"lib\" with ($v: calc(var(--a) - (var(--b) - 1px)));\n", "a {\n  b: calc(var(--a) - (var(--b) - 1px));\n}\n" },
    }) |case| {
        const css = try compileSourceToCss(alloc, case[0], entry_path, &.{}, .{});
        defer alloc.free(css);
        try std.testing.expectEqualStrings(case[1], css);
    }
    try std.testing.expectError(error.SassError, compileSourceToCss(alloc, "@use \"lib\" with ($v: calc(1px + 2));\n", entry_path, &.{}, .{}));
    try std.testing.expectEqualStrings("1px and 2 are incompatible.", error_format_mod.currentContextMessage() orelse "");
}

test "api: a calculation sum in an argument keeps its operator when an operand is no number" {
    // Verified with the official CLI.
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(min(1px, 2%) + 1px));\n", "a {\n  b: calc(min(1px, 2%) + 1px);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(max(1px, 2%) - 1px));\n", "a {\n  b: calc(max(1px, 2%) - 1px);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(1px + var(--x)));\n", "a {\n  b: calc(1px + var(--x));\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(1px - (2px + 1%)));\n", "a {\n  b: calc(1px - (2px + 1%));\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(1px - min(1px, 2% + 1px)));\n", "a {\n  b: calc(1px - min(1px, 2% + 1px));\n}\n");
    try expectCompilesTo("@function f($x) {@return $x}\na {b: f(calc(min(1px, 2%) + 1px))}\n", "a {\n  b: calc(min(1px, 2%) + 1px);\n}\n");
}

test "api: a calculation in an argument keeps the parentheses its operators need" {
    // Verified with the official CLI.
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc((foo(\"x\") + 1px) * 2));\n", "a {\n  b: calc((foo(\"x\") + 1px) * 2);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(foo(\"x\"));\n", "a {\n  b: foo(\"x\");\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(1px + foo(a, \"b c\", 1px + 2px)));\n", "a {\n  b: calc(1px + foo(a, \"b c\", 3px));\n}\n");
    try expectCompilesTo("@use \"sass:string\";\n@mixin m($v) {a {b: $v}}\n@include m(calc(1px - string.unquote(\"a - b\")));\n", "a {\n  b: calc(1px - a - b);\n}\n");
    try expectCompilesTo("@use \"sass:string\";\n@mixin m($v) {a {b: $v}}\n@include m(calc(1px - string.unquote(\"(a) - b\")));\n", "a {\n  b: calc(1px - (a) - b);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(var(--a) - 6px / 3));\n", "a {\n  b: calc(var(--a) - 2px);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(6px / 3 + var(--a)));\n", "a {\n  b: calc(2px + var(--a));\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc((attr(data-width px) + 1px) * 2));\n", "a {\n  b: calc((attr(data-width px) + 1px) * 2);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(2 * (attr(data-width px) - 1px)));\n", "a {\n  b: calc(2 * (attr(data-width px) - 1px));\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc((var(--a) + 1px) / 2));\n", "a {\n  b: calc((var(--a) + 1px) / 2);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(2px / (var(--a) * 2)));\n", "a {\n  b: calc(2px / (var(--a) * 2));\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(2px * (var(--a) / 2)));\n", "a {\n  b: calc(2px * var(--a) / 2);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(1px - (var(--a) - (var(--b) + 1px))));\n", "a {\n  b: calc(1px - (var(--a) - (var(--b) + 1px)));\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc((var(--a) + 1px) * (var(--b) - 1px)));\n", "a {\n  b: calc((var(--a) + 1px) * (var(--b) - 1px));\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc((1px + 1%) * 2));\n", "a {\n  b: calc((1px + 1%) * 2);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}}\n@include m(calc(1px - #{\"a + b\"}));\n", "a {\n  b: calc(1px - a + b);\n}\n");
}

test "api: a parameter default is any expression" {
    // Verified with the official CLI.
    try expectCompilesTo("@function f($a: 1px, $x: ($a + 1px) * 2) {@return $x}\na {b: f() f(3px) f(3px, 9px)}\n", "a {\n  b: 4px 8px 9px;\n}\n");
    try expectCompilesTo("@function f($a: 1px, $x: -$a + 1px * 2 - 3px) {@return $x}\na {b: f()}\n", "a {\n  b: -2px;\n}\n");
    try expectCompilesTo("@function f($a: 1px, $x: calc($a + 1px)) {@return $x}\na {b: f()}\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo("@function f($x: calc(4px / 2)) {@return $x}\na {b: f()}\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo("@function f($x: calc(min(1px, 2%) + 1px)) {@return $x}\na {b: f()}\n", "a {\n  b: calc(min(1px, 2%) + 1px);\n}\n");
    try expectCompilesTo("@function f($x: CALC(1px / 1px)) {@return $x}\na {b: f()}\n", "a {\n  b: 1;\n}\n");
    try expectCompilesTo("@function f($a: 1px, $x: min($a + 1px, 2px)) {@return $x}\na {b: f()}\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo("@mixin m($a: 1px, $x: calc($a + 1px)) {a {b: $x}}\n@include m;\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo("@function f($a: 1px, $x: ($a + 1px) * 2) {@return $x}\na {b: f($x: null)}\n", "");
    try expectCompilesTo("@function f($a: 1px, $x: ($a + 1px) * 2, $y: $x) {@return $y}\na {b: f() f($y: 5)}\n", "a {\n  b: 4px 5;\n}\n");
    try expectCompilesTo("@function f($a, $x: ($a + 1px) * 2, $y...) {@return $x $y}\na {b: f(1px); c: f(1px, 2px, 3px, 4px)}\n", "a {\n  b: 4px;\n  c: 2px 3px, 4px;\n}\n");
    try expectCompilesTo("@function g($v) {@return $v * 2}\n@function f($a: 1px, $x: g($a + 1px) + 1px) {@return $x}\na {b: f()}\n", "a {\n  b: 5px;\n}\n");
    try expectCompilesTo("@mixin m($a: 1px, $x: ($a + 1px) * 2) {@content($x)}\na {@include m using ($v) {e: $v}}\n", "a {\n  e: 4px;\n}\n");
    try expectCompilesTo("@mixin m {@content(1px)}\na {@include m using ($v, $w: ($v + 1px) * 2) {e: $w}}\n", "a {\n  e: 4px;\n}\n");
    try expectCompilesTo("$g: 3px;\n@function f($x: ($g + 1px) * 2) {@return $x}\na {b: f()}\n", "a {\n  b: 8px;\n}\n");
    try expectCompilesTo("@use \"sass:meta\";\n@function f($a: 1px, $x: ($a + 1px) * 2) {@return $x}\na {b: meta.call(meta.get-function(\"f\"))}\n", "a {\n  b: 4px;\n}\n");
    try expectCompilesTo("@use \"sass:meta\";\n@mixin m($a: 1px, $x: ($a + 1px) * 2) {b: $x}\na {@include meta.apply(meta.get-mixin(\"m\"))}\n", "a {\n  b: 4px;\n}\n");
    try expectCompilesTo("@function f($a: 1px, $x: (($a + 1px) * 2, 3)) {@return $x}\na {b: f()}\n", "a {\n  b: 4px, 3;\n}\n");
    try expectCompilesTo("@function f($a: 1px, $x: \"#{($a + 1px) * 2}!\") {@return $x}\na {b: f()}\n", "a {\n  b: \"4px!\";\n}\n");
    try expectCompilesTo("@function f($a: 1px, $x: ($a + 1px) * 2) {$a: 5px; @return $x}\na {b: f()}\n", "a {\n  b: 4px;\n}\n");
    try expectCompilesTo("@mixin m($a: 1px, $x: ($a + 1px) * 2, $args...) {b: $x $args}\na {@include m($x: 7px, $a: 2px)}\n", "a {\n  b: 7px;\n}\n");
    try expectCompilesTo("@mixin m($a: 1px, $x: ($a + 1px) * 2) {b: $x}\na {@include m((a: 3px)...)}\n", "a {\n  b: 8px;\n}\n");
    try expectCompilesTo("@mixin m($args...) {@include n($args...)}\n@mixin n($a: 1px, $x: ($a + 1px) * 2) {b: $x}\na {@include m; @include m(2px); @include m(2px, 3px)}\n", "a {\n  b: 4px;\n  b: 6px;\n  b: 3px;\n}\n");
    try expectCompilesTo("@function f($x: (1px + 1s) * 2) {@return 1}\na {b: f(2)}\n", "a {\n  b: 1;\n}\n");
    try expectCompileErrorMessage("@function f($x: (1px + 1s) * 2) {@return 1}\na {b: f()}\n", "/tmp/in.scss", "1px and 1s have incompatible units.");
}

test "api: a default the callee evaluates reports what is undefined or missing" {
    // Verified with the official CLI.
    try expectCompileFails("@function f($a: 1px, $x: ($a + 1) * 2 + $nope) {@return $x}\na {b: f()}\n", "/tmp/in.scss");
    try expectCompilesTo("@function f($a: 1px, $x: ($a + 1) * 2 + $nope) {@return $x}\na {b: f(1px, 2px)}\n", "a {\n  b: 2px;\n}\n");
    try expectCompileErrorMessage("@function f($a, $x: ($a + 1px) * 2, $y) {@return $y}\na {b: f(1px)}\n", "/tmp/in.scss", "Missing argument $y.");
    try expectCompileErrorMessage("@function f($a, $x: ($a + 1px) * 2) {@return $x}\na {b: f()}\n", "/tmp/in.scss", "Missing argument $a.");
}

test "api: defaults are evaluated in order and see what the ones before did" {
    // Verified with the official CLI.
    try expectCompilesTo("$g: 0;\n@function tick() {$g: $g + 1 !global; @return $g}\n@function f($a: tick(), $b: (1 + 2) * 3, $c: tick(), $d: $g) {@return $a $c $d}\na {x: f($b: 0); y: $g}\n", "a {\n  x: 1 2 2;\n  y: 2;\n}\n");
    try expectCompilesTo("$g: 0;\n@function tick() {$g: $g + 1 !global; @return $g}\n@function f($a: tick(), $c: tick(), $d: $g) {@return $a $c $d $g}\na {x: f(); y: $g}\n", "a {\n  x: 1 2 2 2;\n  y: 2;\n}\n");
    try expectCompilesTo("@function f($x: (1px + 1px) * 2, $y: (1 2/3)) {@return $y 1}\na {d: f(1px)}\n", "a {\n  d: 1 2/3 1;\n}\n");
    try expectCompilesTo("@function f($x: (1px + 1px) * 2, $y: a/b) {@return $y 1}\na {d: f(1px)}\n", "a {\n  d: a/b 1;\n}\n");
}

test "api: a slash default after a default the callee evaluates is its quotient" {
    // Verified with the official CLI (which also warns about the slash).
    try expectCompilesTo("@function f($b: (1/2, 3/4)) {@return $b}\na {x: f()}\n", "a {\n  x: 0.5, 0.75;\n}\n");
    try expectCompilesTo("@function f($b: (1/2, (3/4 1/5))) {@return $b}\na {x: f()}\n", "a {\n  x: 0.5, 3/4 1/5;\n}\n");
    try expectCompilesTo("@function f($b: ((1/2, 3/4), 5/6)) {@return $b}\na {x: f()}\n", "a {\n  x: 0.5, 0.75, 0.8333333333;\n}\n");
    try expectCompilesTo("@function f($b: 1/2 3/4) {@return $b}\na {x: f()}\n", "a {\n  x: 1/2 3/4;\n}\n");
    try expectCompilesTo("@function f($b: [1/2, 3/4]) {@return $b}\na {x: f()}\n", "a {\n  x: [1/2, 3/4];\n}\n");
    try expectCompilesTo("@function f($b: (a/b, 1/2)) {@return $b}\na {x: f()}\n", "a {\n  x: a/b, 0.5;\n}\n");
    try expectCompilesTo("@function f($a: (1 + 2) * 3, $b: 1/2) {@return $b 0}\na {x: f(0)}\n", "a {\n  x: 0.5 0;\n}\n");
    try expectCompilesTo("@function f($x: (1px + 1px) * 2, $y: 3px/2px) {@return $y 1}\na {d: f(1px)}\n", "a {\n  d: 1.5 1;\n}\n");
}

test "api: a function called anywhere in a default is seen by the defaults after it" {
    // Verified with the official CLI.
    const tick = "$g: 0;\n@function tick() {$g: $g + 1 !global; @return $g}\n";
    try expectCompilesTo(tick ++ "@function f($a: if(true, tick(), 0), $d: $g) {@return $a $d $g}\na {x: f()}\n", "a {\n  x: 1 1 1;\n}\n");
    try expectCompilesTo(tick ++ "@function f($a: abs(tick()), $d: $g) {@return $a $d $g}\na {x: f()}\n", "a {\n  x: 1 1 1;\n}\n");
    try expectCompilesTo(tick ++ "@function f($a: \"#{tick()}\", $d: $g) {@return $a $d $g}\na {x: f()}\n", "a {\n  x: \"1\" 1 1;\n}\n");
    try expectCompilesTo(tick ++ "@mixin m($a: tick() + 1, $d: $g) {x: $a $d $g}\na {@include m}\n", "a {\n  x: 2 1 1;\n}\n");
    try expectCompilesTo("@function f($a: 2px, $x: $a * 2) {@return $x}\na {b: f() f(3px) f($x: 1)}\n", "a {\n  b: 4px 6px 1;\n}\n");
    try expectCompilesTo("@function f($y: 1, $x: (& + 1)) {@return $x}\na {b: f()}\n", "a {\n  b: a1;\n}\n");
}

test "api: a default is not yet inside the mixin and a unary operator divides a slash value" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@mixin m($a: content-exists()) {x: $a}\na {@include m}\n", "/tmp/in.scss", "content-exists() may only be called within a mixin.");
    try expectCompileErrorMessage("@mixin m($a: if(content-exists(), 1, 2)) {x: $a; @content}\na {@include m {y: z}}\n", "/tmp/in.scss", "content-exists() may only be called within a mixin.");
    try expectCompileErrorMessage("@mixin m($a: (1 + 2) * 3, $b: content-exists()) {x: $b; @content}\na {@include m(0) {y: yes}}\n", "/tmp/in.scss", "content-exists() may only be called within a mixin.");
    try expectCompilesTo("@mixin m($a: 1 + 1) {x: content-exists(); @content}\na {@include m {y: z}}\n", "a {\n  x: true;\n  y: z;\n}\n");
    try expectCompilesTo("@mixin m($a: content-exists()) {x: $a}\na {@include m(1)}\n", "a {\n  x: 1;\n}\n");
    try expectCompilesTo("$a: 1/2;\n@function f($x: -$a) {@return $x}\na {x: f()}\n", "a {\n  x: -0.5;\n}\n");
    try expectCompilesTo("$a: 1/2;\na {x: -$a; y: +$a}\n", "a {\n  x: -0.5;\n  y: 0.5;\n}\n");
    try expectCompilesTo("a {$a: 3px/2px; x: -$a}\n", "a {\n  x: -1.5;\n}\n");
    try expectCompilesTo("a {$a: 1/2; x: -$a/2; y: -$a + 1}\n", "a {\n  x: -0.25;\n  y: 0.5;\n}\n");
    try expectCompilesTo("a {$a: a/b; x: -$a}\n", "a {\n  x: -a/b;\n}\n");
    try expectCompilesTo("$v: 1/2;\n@function f($x: /$v) {@return $x}\na {x: f()}\n", "a {\n  x: /0.5;\n}\n");
    try expectCompilesTo("$v: 1/2;\na {x: /$v}\n", "a {\n  x: /0.5;\n}\n");
    // The text of a string is not read as a number.
    try expectCompilesTo("@use \"sass:string\";\na {$u: string.unquote(\"calc(2)\"); x: /$u}\n", "a {\n  x: /calc(2);\n}\n");
    try expectCompilesTo("@use \"sass:string\";\na {$u: string.unquote(\"1/2\"); x: /$u; y: -$u; z: +$u}\n", "a {\n  x: /1/2;\n  y: -1/2;\n  z: +1/2;\n}\n");
    try expectCompilesTo("@use \"sass:string\";\na {$u: string.unquote(\"2\"); x: /$u; y: -$u; z: +$u}\n", "a {\n  x: /2;\n  y: -2;\n  z: +2;\n}\n");
}

test "api: a calculation constant is a number only where a calculation writes it" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: min(pi, 2); c: max(pi, e); d: min(infinity, 2); e: min(pi * 1px, 2px)}\n", "a {\n  b: 2;\n  c: 3.1415926536;\n  d: 2;\n  e: 2px;\n}\n");
    try expectCompilesTo("a {b: min(Pi, 2); c: max(E, 1); d: min(INFINITY, 1); e: min(-infinity, 2)}\n", "a {\n  b: 2;\n  c: 2.7182818285;\n  d: 1;\n  e: calc(-infinity);\n}\n");
    try expectCompilesTo("a {b: min(pi * 2, 7); c: min(pi + 1, 7); d: max(2 * e, 1); e: min(1, 2, pi, e)}\n", "a {\n  b: 6.2831853072;\n  c: 4.1415926536;\n  d: 5.4365636569;\n  e: 1;\n}\n");
    try expectCompilesTo("a {b: min(-pi, 2); c: min(-NaN, 2); d: abs(-pi); e: abs(-1 * pi); f: sign(-pi)}\n", "a {\n  b: min(-pi, 2);\n  c: min(-NaN, 2);\n  d: abs(-pi);\n  e: 3.1415926536;\n  f: sign(-pi);\n}\n");
    try expectCompilesTo("$x: pi; a {b: min($x, 2); c: clamp(1, $x, 5)}\n", "a {\n  b: min(pi, 2);\n  c: clamp(1, pi, 5);\n}\n");
    try expectCompilesTo("@function f() {@return pi} a {b: min(f(), 2)}\n", "a {\n  b: min(pi, 2);\n}\n");
    try expectCompilesTo("a {b: min(#{pi}, 2); c: max(#{e}, 2); d: calc(#{pi} * 2)}\n", "a {\n  b: min(pi, 2);\n  c: max(e, 2);\n  d: calc(pi * 2);\n}\n");
    try expectCompilesTo("$x: pi; a {b: calc($x * 2)}\n", "a {\n  b: calc(pi * 2);\n}\n");
    try expectCompilesTo("a {b: mod(-10, infinity); c: rem(10, -infinity); d: sign(NaN)}\n", "a {\n  b: calc(NaN);\n  c: 10;\n  d: calc(NaN);\n}\n");
    try expectCompilesTo("a {b: calc(var(--c) + infinity * 1%); c: calc(var(--c) + 1% * infinity); d: calc(var(--c) + -infinity * 1%)}\n", "a {\n  b: calc(var(--c) + infinity * 1%);\n  c: calc(var(--c) + infinity * 1%);\n  d: calc(var(--c) - infinity * 1%);\n}\n");
    try expectCompilesTo("a {b: calc(var(--c) + -1 * var(--d)); c: calc(var(--c) + -1px)}\n", "a {\n  b: calc(var(--c) + -1 * var(--d));\n  c: calc(var(--c) - 1px);\n}\n");
    try expectCompilesTo("a {b: pi; c: e; d: infinity; e: -infinity; f: NaN}\n", "a {\n  b: pi;\n  c: e;\n  d: infinity;\n  e: -infinity;\n  f: NaN;\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.min(pi, 2)}\n", "/tmp/in.scss", "pi is not a number.");
    try expectCompileErrorMessage("a {b: max(+pi, 1)}\n", "/tmp/in.scss", "+pi is not a number.");
    try expectCompileErrorMessage("$i: \"infinity\"; a {b: mod(10, $i)}\n", "/tmp/in.scss", "Value \"infinity\" can't be used in a calculation.");
    try expectCompileErrorMessage("a {b: calc(var(--c) + infinity * 1px * 1px)}\n", "/tmp/in.scss", "Number calc(infinity * 1px * 1px) isn't compatible with CSS calculations.");
}

test "api: min() and max() name none of their parameters" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: min($a: 1, $b: 2)}\n", "/tmp/in.scss", "At least one argument must be passed.");
    try expectCompileErrorMessage("a {b: max($numbers: 1)}\n", "/tmp/in.scss", "At least one argument must be passed.");
    try expectCompileErrorMessage("a {b: min(1, $b: 2)}\n", "/tmp/in.scss", "No parameter named $b.");
    try expectCompileErrorMessage("a {b: min(1, $b: 2, $c: 3, $d: 4)}\n", "/tmp/in.scss", "No parameters named $b, $c or $d.");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.min($a: 1)}\n", "/tmp/in.scss", "At least one argument must be passed.");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.max(1, $a: 1)}\n", "/tmp/in.scss", "No parameter named $a.");
}

test "api: an error shows a number with all of its digits" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: min(1 / 3 / 1px, 2px)}\n", "/tmp/in.scss", "Number calc(0.3333333333333333 / 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: 1px + (1/3 * 1s)}\n", "/tmp/in.scss", "1px and 0.3333333333333333s have incompatible units.");
    try expectCompileErrorMessage("a {b: 1/3 * 1px + red}\n", "/tmp/in.scss", "Undefined operation \"0.3333333333333333px + red\".");
    try expectCompileErrorMessage("a {b: (1/3 * 1px) < 1s}\n", "/tmp/in.scss", "0.3333333333333333px and 1s have incompatible units.");
    try expectCompileErrorMessage("a {b: min(1/3 * 1px, 1s)}\n", "/tmp/in.scss", "0.3333333333333333px and 1s are incompatible.");
    try expectCompileErrorMessage("@use \"sass:map\"; $a: 1/3; a {b: map.get($a, a)}\n", "/tmp/in.scss", "$map: 0.3333333333333333 is not a map.");
    try expectCompileErrorMessage("$a: 1/3; a {b: darken($a, 1)}\n", "/tmp/in.scss", "$color: 0.3333333333333333 is not a color.");
}

test "api: a unary slash starts an expression wherever a sign does" {
    // Verified with the official CLI.
    try expectCompilesTo("@function h() {@return /2px} a {b: h()}\n", "a {\n  b: /2px;\n}\n");
    try expectCompilesTo("@function h() {@return -/2px} a {b: h()}\n", "a {\n  b: -/2px;\n}\n");
    try expectCompilesTo("@function h() {@return /2px + 1} a {b: h()}\n", "a {\n  b: /2px1;\n}\n");
    try expectCompilesTo("@debug /2px; a {b: c}\n", "a {\n  b: c;\n}\n");
    try expectCompilesTo("@if /2px == /2px {a {b: c}}\n", "a {\n  b: c;\n}\n");
    try expectCompilesTo("@if not /1 {a {b: c}} @else {d {e: f}}\n", "d {\n  e: f;\n}\n");
    try expectCompilesTo("@if false {} @else if /1 {a {b: c}}\n", "a {\n  b: c;\n}\n");
    try expectCompilesTo("a {b: 1 and /2; c: 1 or /2; d: not /2; f: [/2]; g: 1 == /2}\n", "a {\n  b: /2;\n  c: 1;\n  d: false;\n  f: [/2];\n  g: false;\n}\n");
    try expectCompilesTo("a {b: 1 + /2; c: 1 - /2; d: a + /2 + /3; e: [/2, /3]}\n", "a {\n  b: 1/2;\n  c: 1-/2;\n  d: a/2/3;\n  e: [/2, /3];\n}\n");
    try expectCompilesTo("a {b: /1; c: / 1; d: 1 /2; e: a /b}\n", "a {\n  b: /1;\n  c: /1;\n  d: 1/2;\n  e: a/b;\n}\n");
}

test "api: a sign before text or a list that holds a calculation is written before it" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:string\"; $u: string.unquote(\"calc(1px + 2%)\"); a {b: -$u; c: +$u; d: /$u}\n", "a {\n  b: -calc(1px + 2%);\n  c: +calc(1px + 2%);\n  d: /calc(1px + 2%);\n}\n");
    try expectCompilesTo("@use \"sass:string\"; $u: string.unquote(\"min(1px, 2%)\"); a {b: -$u; c: +$u}\n", "a {\n  b: -min(1px, 2%);\n  c: +min(1px, 2%);\n}\n");
    try expectCompilesTo("$a: calc(1px + 2%)/2; a {b: -$a; c: +$a}\n", "a {\n  b: -calc(1px + 2%)/2;\n  c: +calc(1px + 2%)/2;\n}\n");
    try expectCompilesTo("$a: 1/calc(2px + 2%); a {b: -$a}\n", "a {\n  b: -1/calc(2px + 2%);\n}\n");
    try expectCompilesTo("$a: calc(1px + 2%) calc(2px + 2%); a {b: -$a}\n", "a {\n  b: -calc(1px + 2%) calc(2px + 2%);\n}\n");
    try expectCompilesTo("@use \"sass:list\"; $a: list.slash(calc(1px + 2%), 2); a {b: -$a; c: +$a}\n", "a {\n  b: -calc(1px + 2%) / 2;\n  c: +calc(1px + 2%) / 2;\n}\n");
    try expectCompilesTo("@use \"sass:list\"; $l: list.slash(1, 2); a {b: -$l; c: +$l; d: /$l}\n", "a {\n  b: -1 / 2;\n  c: +1 / 2;\n  d: /1 / 2;\n}\n");
    try expectCompilesTo("$a: calc(1px + 2%); a {b: -#{$a}; c: +#{$a}}\n", "a {\n  b: -calc(1px + 2%);\n  c: +calc(1px + 2%);\n}\n");
    try expectCompileErrorMessage("$a: calc(1px + 2%); a {b: -$a}\n", "/tmp/in.scss", "Undefined operation \"-calc(1px + 2%)\".");
    try expectCompileErrorMessage("$a: calc(1px + 2%); a {b: +$a}\n", "/tmp/in.scss", "Undefined operation \"+calc(1px + 2%)\".");
    try expectCompileErrorMessage("$a: min(1px, 2%); a {b: -$a}\n", "/tmp/in.scss", "Undefined operation \"-min(1px, 2%)\".");
    try expectCompileErrorMessage("$a: clamp(1px, 2%, 3px); a {b: +$a}\n", "/tmp/in.scss", "Undefined operation \"+clamp(1px, 2%, 3px)\".");
    try expectCompileErrorMessage("a {b: -(calc(1px + 2%))}\n", "/tmp/in.scss", "Undefined operation \"-calc(1px + 2%)\".");
}

test "api: a written division that is no quotient is its operands around the slash" {
    // Verified with the official CLI.
    try expectCompilesTo("$a: calc(1px + 2%)/2; a {b: $a; c: $a 1; d: #{$a}}\n", "a {\n  b: calc(1px + 2%)/2;\n  c: calc(1px + 2%)/2 1;\n  d: calc(1px + 2%)/2;\n}\n");
    try expectCompilesTo("$a: 1/calc(1px + 2%); a {b: $a}\n", "a {\n  b: 1/calc(1px + 2%);\n}\n");
    try expectCompilesTo("$a: calc(1px + 2%)/calc(2px + 2%); a {b: $a}\n", "a {\n  b: calc(1px + 2%)/calc(2px + 2%);\n}\n");
    try expectCompilesTo("$a: calc(1px + 2%)/2/3; a {b: $a}\n", "a {\n  b: calc(1px + 2%)/2/3;\n}\n");
    try expectCompilesTo("@function f() {@return calc(1px + 2%)/2} a {b: f()}\n", "a {\n  b: calc(1px + 2%)/2;\n}\n");
    try expectCompilesTo("a {b: f(calc(1px + 2%)/2)}\n", "a {\n  b: f(calc(1px + 2%)/2);\n}\n");
    try expectCompilesTo("a {font: 12px/calc(1px + 2%) a; grid-area: calc(1 + var(--x)) / 2}\n", "a {\n  font: 12px/calc(1px + 2%) a;\n  grid-area: calc(1 + var(--x))/2;\n}\n");
    try expectCompilesTo("$a: calc(1px + 2%)/2; a {b: $a + a; c: $a == $a; d: \"#{$a}\"}\n", "a {\n  b: calc(1px + 2%)/2a;\n  c: true;\n  d: \"calc(1px + 2%)/2\";\n}\n");
    try expectCompilesTo("@use \"sass:list\"; $a: list.slash(calc(1px + 2%), 2); a {b: $a; d: #{$a}}\n", "a {\n  b: calc(1px + 2%) / 2;\n  d: calc(1px + 2%) / 2;\n}\n");
}

test "api: a division that is an element of a parenthesized comma list or a map is its quotient" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: (1/2, 3/4)}\n", "a {\n  b: 0.5, 0.75;\n}\n");
    try expectCompilesTo("a {b: (1/2 3/4)}\n", "a {\n  b: 1/2 3/4;\n}\n");
    try expectCompilesTo("$l: (1/2, 3/4); a {b: $l; c: nth($l, 1)}\n", "a {\n  b: 0.5, 0.75;\n  c: 0.5;\n}\n");
    try expectCompilesTo("$m: (a: 1/2); a {b: map-get($m, a)}\n", "a {\n  b: 0.5;\n}\n");
    try expectCompilesTo("a {b: [1/2, 3/4]; c: (1/2,); d: ((1/2), 3/4)}\n", "a {\n  b: [1/2, 3/4];\n  c: 0.5;\n  d: 0.5, 0.75;\n}\n");
    try expectCompilesTo("a {b: (1/2, (3/4 1/5))}\n", "a {\n  b: 0.5, 3/4 1/5;\n}\n");
    try expectCompilesTo("a {b: f((1/2, 3/4)); c: nth((1/2, 3/4), 1)}\n", "a {\n  b: f(0.5, 0.75);\n  c: 0.5;\n}\n");
    try expectCompilesTo("a {b: 1/2, 3/4; c: 1/2 3/4}\n", "a {\n  b: 1/2, 3/4;\n  c: 1/2 3/4;\n}\n");
    try expectCompilesTo("@function f($a) {@return $a} a {b: f(1/2); c: f((1/2, 3/4)); d: f(1/2 3/4)}\n", "a {\n  b: 0.5;\n  c: 0.5, 0.75;\n  d: 1/2 3/4;\n}\n");
    try expectCompilesTo("a {b: (1px/2, 3/4em, a/b)}\n", "a {\n  b: 0.5px, calc(0.75 / 1em), a/b;\n}\n");
    try expectCompilesTo("a {b: (1/2, 3/4) 5; c: 5 (1/2, 3/4)}\n", "a {\n  b: 0.5, 0.75 5;\n  c: 5 0.5, 0.75;\n}\n");
    try expectCompilesTo("@mixin m($a) {b: $a} a {@include m((1/2, 3/4))}\n", "a {\n  b: 0.5, 0.75;\n}\n");
    try expectCompilesTo("@each $i in (1/2, 3/4) {a {b: $i}}\n", "a {\n  b: 0.5;\n}\n\na {\n  b: 0.75;\n}\n");
    try expectCompilesTo("a {b: ((1/2, 3/4)); c: (1/2, 3/4, ); d: (1/2, #{3}/4)}\n", "a {\n  b: 0.5, 0.75;\n  c: 0.5, 0.75;\n  d: 0.5, 3/4;\n}\n");
    try expectCompileErrorMessage("a {b: (a: 1/2)}\n", "/tmp/in.scss", "(a: 0.5) isn't a valid CSS value.");
}

test "api: a slash is a division where the parentheses still hold when it is read" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: (1/2, [a b], 3/4); c: (1/2, f(a b), 3/4); d: (1/2, (a b), 3/4)}\n", "a {\n  b: 0.5, [a b], 3/4;\n  c: 0.5, f(a b), 3/4;\n  d: 0.5, a b, 0.75;\n}\n");
    try expectCompilesTo("a {b: (1/2, #{a b}, 3/4); c: (1/2, a -b, 3/4); d: (1/2, 1 + 2 3, 3/4)}\n", "a {\n  b: 0.5, a b, 3/4;\n  c: 0.5, a -b, 3/4;\n  d: 0.5, 3 3, 3/4;\n}\n");
    try expectCompilesTo("a {b: (a b, 1/2); c: (1/2 3/4, 5/6); d: (3/4, a b, 5/6)}\n", "a {\n  b: a b, 1/2;\n  c: 1/2 3/4, 5/6;\n  d: 0.75, a b, 5/6;\n}\n");
    try expectCompilesTo("a {b: (1/2, [a b], (3/4, 5/6), 7/8); c: (1/2, (3/4 1/5), 6/7)}\n", "a {\n  b: 0.5, [a b], 0.75, 0.8333333333, 7/8;\n  c: 0.5, 3/4 1/5, 0.8571428571;\n}\n");
    try expectCompilesTo("@use 'sass:map'; a {b: map.values((a b: 3/4)); c: map.values((a: 1 2, b: 1/2)); d: map.values((k: 1/2, l: 4/5))}\n", "a {\n  b: 3/4;\n  c: 1 2, 1/2;\n  d: 0.5, 0.8;\n}\n");
    try expectCompilesTo("@use 'sass:map'; a {b: map.values(([a b]: 1/2, l: 4/5)); c: map.values((k: [1 2], l: 4/5))}\n", "a {\n  b: 1/2, 4/5;\n  c: [1 2], 4/5;\n}\n");
    try expectCompilesTo("@function f($a...) {@return $a} a {b: f((a b, 1/2)); c: f(1/2, (3/4, 5/6))}\n", "a {\n  b: a b, 1/2;\n  c: 0.5, 0.75, 0.8333333333;\n}\n");
    try expectCompilesTo("$l: (1/2 3/4, 5/6); a {b: $l}\n", "a {\n  b: 1/2 3/4, 5/6;\n}\n");
    try expectCompilesTo("a {b: (x, [1/2, 3], 3/4); c: (x, [1/2], 3/4); d: (x, f(1/2, 3), 3/4)}\n", "a {\n  b: x, [1/2, 3], 0.75;\n  c: x, [0.5], 0.75;\n  d: x, f(0.5, 3), 0.75;\n}\n");
    try expectCompilesTo("a {b: (x, [1/2/3, 4/5], 6/7); c: (x, [1 + 1/2, 3/4], 6/7); d: (x, [3, 1/2], 5/6)}\n", "a {\n  b: x, [0.1666666667, 4/5], 0.8571428571;\n  c: x, [1.5, 3/4], 0.8571428571;\n  d: x, [3, 1/2], 0.8333333333;\n}\n");
    try expectCompilesTo("a {b: (x, [(1/2), 3/4]); c: (x, [1/2, (3/4)], 5/6); d: (x, [1/2,], 5/6)}\n", "a {\n  b: x, [0.5, 3/4];\n  c: x, [1/2, 0.75], 0.8333333333;\n  d: x, [1/2], 0.8333333333;\n}\n");
    try expectCompilesTo("a {b: (x, f([1/2]), 5/6); c: (x, [[1/2], 3/4]); d: ([1/2, 3], 4/5)}\n", "a {\n  b: x, f([0.5]), 0.8333333333;\n  c: x, [[1/2], 3/4];\n  d: [1/2, 3], 0.8;\n}\n");
    try expectCompilesTo("a {b: (x, [a, 1/2 3/4], 5/6); c: (x, [1/2, 3 4], 5/6); d: (1/2, 3/4, [5/6, 7])}\n", "a {\n  b: x, [a, 1/2 3/4], 0.8333333333;\n  c: x, [1/2, 3 4], 0.8333333333;\n  d: 0.5, 0.75, [5/6, 7];\n}\n");
    try expectCompilesTo("@if 1/2 == 0.5 {a {b: c}}\n", "a {\n  b: c;\n}\n");
    try expectCompilesTo("@if 1/2 != 0.5 {a {b: c}} @else {d {e: f}}\n", "d {\n  e: f;\n}\n");
}

test "api: a calculation constant is a number in parentheses and no number in another function" {
    // Verified with the official CLI.
    try expectCompilesTo("a {x: calc((pi)); y: calc(1 / (e)); z: calc(((pi)))}\n", "a {\n  x: 3.1415926536;\n  y: 0.3678794412;\n  z: 3.1415926536;\n}\n");
    try expectCompilesTo("a {b: calc(min(pi, 2) * (e + 1)); c: max(calc(pi), (pi)); d: clamp((e), pi, (5))}\n", "a {\n  b: 7.4365636569;\n  c: 3.1415926536;\n  d: 3.1415926536;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; a {x: min(meta.type-of(pi), 2)}\n", "a {\n  x: min(string, 2);\n}\n");
    try expectCompilesTo("a {b: max(1, str-length(e))}\n", "a {\n  b: 1;\n}\n");
    try expectCompilesTo("@function f($a) {@return $a} a {b: min(f(pi), 2); c: round(f(pi)); d: min(if(true, pi, 1), 7)}\n", "a {\n  b: min(pi, 2);\n  c: round(pi);\n  d: min(pi, 7);\n}\n");
    try expectCompilesTo("a {b: calc(-NaN); c: calc(-nan * 1px); d: calc(1 + -NaN); e: calc(NaN * -1)}\n", "a {\n  b: calc(-NaN);\n  c: calc(-nan * 1px);\n  d: calc(1 + -NaN);\n  e: calc(NaN);\n}\n");
}

test "api: min() and max() pass over a later NaN and check their numbers before a name" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: min(1, NaN); c: max(1, NaN); d: min(1px, NaN * 1px, 0px); e: min(NaN, 1)}\n", "a {\n  b: 1;\n  c: 1;\n  d: 0px;\n  e: calc(NaN);\n}\n");
    try expectCompilesTo("@use \"sass:math\"; a {b: math.min(1, math.div(0, 0)); c: math.max(math.div(0, 0), 1)}\n", "a {\n  b: 1;\n  c: calc(NaN);\n}\n");
    try expectCompileErrorMessage("a {b: min(\"a\", $b: 2)}\n", "/tmp/in.scss", "\"a\" is not a number.");
    try expectCompileErrorMessage("a {b: min(1px, 1s, $b: 2)}\n", "/tmp/in.scss", "1px and 1s have incompatible units.");
    try expectCompileErrorMessage("a {b: min(1, $foo_bar: 2)}\n", "/tmp/in.scss", "No parameter named $foo-bar.");
    try expectCompileErrorMessage("a {b: min(1, $a: 1, $b: 1, $c: 1, $d: 1, $e: 1, $f: 1, $g: 1, $h: 1, $i: 1, $j: 1)}\n", "/tmp/in.scss", "No parameters named $a, $b, $c, $d, $e, $f, $g, $h, $i or $j.");
    try expectCompileErrorMessage("a {b: min(var(--x), $b: 2)}\n", "/tmp/in.scss", "var(--x) is not a number.");
}

test "api: a sign is written before text that only holds a calculation and refuses what is no CSS value" {
    // Verified with the official CLI.
    try expectCompilesTo("a {x: -(calc(1px + 2%)/2)}\n", "a {\n  x: -calc(1px + 2%)/2;\n}\n");
    try expectCompilesTo("a {x: -#{calc(1px + 2%)}/2}\n", "a {\n  x: -calc(1px + 2%)/2;\n}\n");
    try expectCompilesTo("$v: calc(1px + 2%) a; a {x: -(-$v); y: +(-$v)}\n", "a {\n  x: --calc(1px + 2%) a;\n  y: +-calc(1px + 2%) a;\n}\n");
    try expectCompilesTo("@use \"sass:list\"; $a: list.slash(calc(1px + 2%), 2) 3; a {b: -$a}\n", "a {\n  b: -calc(1px + 2%) / 2 3;\n}\n");
    try expectCompilesTo("@use \"sass:list\"; $a: (list.slash(1, 2), 3); a {b: -$a; c: +$a}\n", "a {\n  b: -1 / 2, 3;\n  c: +1 / 2, 3;\n}\n");
    try expectCompilesTo("a {b: -(a, null); c: -[]; d: -(() ())}\n", "a {\n  b: -a;\n  c: -[];\n  d: -;\n}\n");
    try expectCompileErrorMessage("a {x: -(a: 1/3)}\n", "/tmp/in.scss", "(a: 0.3333333333333333) isn't a valid CSS value.");
    try expectCompileErrorMessage("a {x: -()}\n", "/tmp/in.scss", "() isn't a valid CSS value.");
    try expectCompileErrorMessage("a {x: +((a: 1) b)}\n", "/tmp/in.scss", "(a: 1) isn't a valid CSS value.");
    try expectCompileErrorMessage("a {x: -(calc(1px + 2%))}\n", "/tmp/in.scss", "Undefined operation \"-calc(1px + 2%)\".");
}

test "api: a null at the end of a comma-separated list is passed over" {
    try expectCompilesTo("a {b: (a, null); c: (a, b, null); d: (a, null) c; e: (a, null), c; f: f((a, null)); g: \"#{(a, null)}\"}\n", "a {\n  b: a;\n  c: a, b;\n  d: a c;\n  e: a, c;\n  f: f(a);\n  g: \"a\";\n}\n");
}

test "api: a default reads a variable of the rule its mixin or function is declared in" {
    // Verified with the official CLI.
    try expectCompilesTo("a {$x: 1; @mixin m($y: $x) {e: $y} @include m}\n", "a {\n  e: 1;\n}\n");
    try expectCompilesTo("a {b: c; d {$x: 1; @function f($y: $x) {@return $y} e: f()}}\n", "a {\n  b: c;\n}\na d {\n  e: 1;\n}\n");
    try expectCompilesTo("a {$x: 1; @function f($y: $x + 1) {@return $y} e: f()}\n", "a {\n  e: 2;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m($y: $x) {e: $y} $x: 2; @include m}\n", "a {\n  e: 2;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m($y: $x, $z: $y) {e: $y $z} @include m}\n", "a {\n  e: 1 1;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m($y: $x) {e: $y} b {@include m} c {$x: 3; @include m}}\n", "a b {\n  e: 1;\n}\na c {\n  e: 3;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m($y: $x * 2) {e: $y} @include m; @include m(5)}\n", "a {\n  e: 2;\n  e: 5;\n}\n");
    try expectCompilesTo("a {$x: 1px; @function f($y: calc($x + 1%)) {@return $y} e: f()}\n", "a {\n  e: calc(1px + 1%);\n}\n");
    try expectCompilesTo("$x: 0; a {$x: 1; @mixin m($y: $x) {e: $y} @include m}\n", "a {\n  e: 1;\n}\n");
}

test "api: arithmetic with a variable in clamp(), hypot(), min(), max() and round() is the calculation's" {
    // Verified with the official CLI.
    try expectCompilesTo("$a: 1px; a {b: clamp($a, $a + 1px, 5px)}\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo("$a: 1px; a {b: clamp(0px, $a * 2, 10px); c: clamp(0px, $a - 1px, 10px)}\n", "a {\n  b: 2px;\n  c: 0px;\n}\n");
    try expectCompilesTo("$a: 1px; a {b: clamp(1px, $a + $a, 5px); c: clamp(1px, ($a + 1px), 5px)}\n", "a {\n  b: 2px;\n  c: 2px;\n}\n");
    try expectCompilesTo("$a: 1px; a {b: clamp($a, $a + 1%, 5px); c: clamp($a, var(--x) + $a, 5px)}\n", "a {\n  b: clamp(1px, 1px + 1%, 5px);\n  c: clamp(1px, var(--x) + 1px, 5px);\n}\n");
    try expectCompilesTo("$a: 1px; a {b: clamp(1px, $a + 1em, 5px); c: clamp(1px, 2px - $a, 5px)}\n", "a {\n  b: clamp(1px, 1px + 1em, 5px);\n  c: 1px;\n}\n");
    try expectCompilesTo("$a: 1px; a {b: hypot($a + 2px, 4px); c: mod($a + 4px, 3px)}\n", "a {\n  b: 5px;\n  c: 2px;\n}\n");
    try expectCompilesTo("$a: 1px; a {b: CLAMP($a, $a + 1px, 5px)}\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo("$a: 1px; a {b: min($a + 1, 2px)}\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo("$a: 1; a {b: max($a + 1px, 2px)}\n", "a {\n  b: 2px;\n}\n");
    try expectCompilesTo("$a: 1px; a {b: min($a + 1em + 2, 2px)}\n", "a {\n  b: min(1px + 1em + 2, 2px);\n}\n");
    try expectCompilesTo("$a: 1%; a {b: min($a + 1, 2px)}\n", "a {\n  b: min(2%, 2px);\n}\n");
    try expectCompilesTo("$a: 1px; a {b: round(up, $a + 0.4px, 1px); c: round($a * 1.5); d: round(nearest, $a * 1.5, 1px)}\n", "a {\n  b: 2px;\n  c: 2px;\n  d: 2px;\n}\n");
    try expectCompilesTo("$a: a; a {b: min($a + 1px, 2px)}\n", "a {\n  b: min(a + 1px, 2px);\n}\n");
    try expectCompilesTo("$x: 1; a {b: min(a -b); c: max(a -b, 1); d: round(a -b); e: clamp(a -b, 1, 2); f: abs(a -b); g: min($x -b); h: min(a -b, $x + 1)}\n", "a {\n  b: min(a -b);\n  c: max(a -b, 1);\n  d: round(a -b);\n  e: clamp(a -b, 1, 2);\n  f: abs(a -b);\n  g: min(1 -b);\n  h: min(a -b, 2);\n}\n");
    try expectCompileErrorMessage("$a: 1; a {b: clamp($a + 1, 2px, 3px)}\n", "/tmp/in.scss", "2 and 2px are incompatible.");
    try expectCompileErrorMessage("$a: 1px; a {b: clamp($a + 1, 2px, 3px)}\n", "/tmp/in.scss", "1px and 1 are incompatible.");
    try expectCompileErrorMessage("$a: 1px; a {b: clamp(1px, $a + 1s, 5px)}\n", "/tmp/in.scss", "1px and 1s are incompatible.");
    try expectCompileErrorMessage("$a: 1px; a {b: min($a + 1s, 2px)}\n", "/tmp/in.scss", "1px and 1s are incompatible.");
    try expectCompileErrorMessage("$a: 1px; a {b: min($a + 1, 2s)}\n", "/tmp/in.scss", "2px and 2s are incompatible.");
}

test "api: a Sass function is named in the case it is declared in" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: Lighten(red, 10%); c: LIGHTEN(red, 10%); d: Darken(red, 10%); e: Str-Length(\"ab\")}\n", "a {\n  b: Lighten(red, 10%);\n  c: LIGHTEN(red, 10%);\n  d: Darken(red, 10%);\n  e: Str-Length(\"ab\");\n}\n");
    try expectCompilesTo("a {b: Opacity(red); c: Alpha(red); d: Grayscale(red); e: Saturate(red, 10%); f: Selector-Nest(a, b)}\n", "a {\n  b: Opacity(red);\n  c: Alpha(red);\n  d: Grayscale(red);\n  e: Saturate(red, 10%);\n  f: Selector-Nest(a, b);\n}\n");
    try expectCompilesTo("a {b: ABS(-1); c: Min(1, 2); d: Round(1.5); e: Sqrt(4); f: Clamp(1, 2, 3); g: Calc(1 + 2)}\n", "a {\n  b: 1;\n  c: 1;\n  d: 2;\n  e: 2;\n  f: 2;\n  g: 3;\n}\n");
    try expectCompilesTo("a {b: lighten(red, 10%); c: map_get((a: 1), a)}\n", "a {\n  b: #ff3333;\n  c: 1;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.function-exists(\"Lighten\") meta.function-exists(\"lighten\") meta.function-exists(\"Min\")}\n", "a {\n  b: false true false;\n}\n");
    try expectCompilesTo("a {b: progid(1 + 2); c: Progid(a); d: PROGID(a); e: progid:x(a=1); f: PROGID:X(a)}\n", "a {\n  b: progid(3);\n  c: Progid(a);\n  d: PROGID(a);\n  e: progid:x(a=1);\n  f: progid:X(a);\n}\n");
    try expectCompileErrorMessage("a {b: Map-Get((a: 1), a)}\n", "/tmp/in.scss", "(a: 1) isn't a valid CSS value.");
    try expectCompileErrorMessage("@use \"sass:meta\"; a {b: meta.get-function(\"Abs\")}\n", "/tmp/in.scss", "Function not found: \"Abs\"");
}

test "api: math.clamp() names the arguments whose units do not go together" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:math\"; a {b: math.clamp(1px, 2in, 3cm); c: math.clamp(1, 2, 3); d: math.clamp(1px, 5px, 3px)}\n", "a {\n  b: 3cm;\n  c: 2;\n  d: 3px;\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.clamp(1px, 2%, 3px)}\n", "/tmp/in.scss", "$number: 2% and $min: 1px have incompatible units.");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.clamp(1px, 2px, 3%)}\n", "/tmp/in.scss", "$max: 3% and $min: 1px have incompatible units.");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.clamp(1, 2px, 3)}\n", "/tmp/in.scss", "$number: 2px and $min: 1 have incompatible units (one has units and the other doesn't).");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.clamp(1px, 2px, 3)}\n", "/tmp/in.scss", "$max: 3 and $min: 1px have incompatible units (one has units and the other doesn't).");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.clamp($min: 1px, $max: 3%, $number: 2px)}\n", "/tmp/in.scss", "$max: 3% and $min: 1px have incompatible units.");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.clamp(1px*1px, 2px, 3px)}\n", "/tmp/in.scss", "$number: 2px and $min: calc(1px * 1px) have incompatible units.");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.clamp(1px, 2px, \"c\")}\n", "/tmp/in.scss", "$max: \"c\" is not a number.");
}

test "api: of the calculation functions only abs(), min(), max() and round() are functions to refer to" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.function-exists(\"clamp\") meta.function-exists(\"min\") meta.function-exists(\"calc\") meta.function-exists(\"sqrt\") meta.function-exists(\"round\") meta.function-exists(\"abs\") meta.function-exists(\"hypot\")}\n", "a {\n  b: false true false false true true false;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.call(meta.get-function(\"round\"), 1.5) meta.call(meta.get-function(\"abs\"), -1) meta.call(meta.get-function(\"max\"), 1, 2)}\n", "a {\n  b: 2 1 2;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.inspect(meta.get-function(\"clamp\", $css: true)); c: meta.call(meta.get-function(\"clamp\", $css: true), 1, 2, 3)}\n", "a {\n  b: get-function(\"clamp\");\n  c: clamp(1, 2, 3);\n}\n");
    try expectCompileErrorMessage("@use \"sass:meta\"; a {b: meta.get-function(\"clamp\")}\n", "/tmp/in.scss", "Function not found: \"clamp\"");
    try expectCompileErrorMessage("@use \"sass:meta\"; a {b: meta.get-function(\"sqrt\")}\n", "/tmp/in.scss", "Function not found: \"sqrt\"");
    try expectCompileErrorMessage("@use \"sass:meta\"; a {b: meta.get-function(\"clamp\", $css: true)}\n", "/tmp/in.scss", "get-function(\"clamp\") isn't a valid CSS value.");
    try expectCompileErrorMessage("a {b: foo(get-function(abs))}\n", "/tmp/in.scss", "get-function(\"abs\") isn't a valid CSS value.");
    try expectCompileErrorMessage("a {b: get-function(abs) c}\n", "/tmp/in.scss", "get-function(\"abs\") isn't a valid CSS value.");
    try expectCompileErrorMessage("a {b: get-function(abs) (a: 1)}\n", "/tmp/in.scss", "get-function(\"abs\") isn't a valid CSS value.");
}

test "api: a call of a calculation function beside a slash is an operand as a written number is" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: 1/sqrt(4); c: 1/min(1,2); d: 4/sqrt(4)/2; e: sqrt(4)/2; f: (1/sqrt(4))}\n", "a {\n  b: 1/2;\n  c: 1;\n  d: 4/2/2;\n  e: 2/2;\n  f: 0.5;\n}\n");
    try expectCompilesTo("a {b: 1/abs(-2); c: 1/round(1.5); d: 1/max(2); e: 1/calc(2); f: 1/clamp(1,2,3)}\n", "a {\n  b: 0.5;\n  c: 0.5;\n  d: 0.5;\n  e: 1/2;\n  f: 1/2;\n}\n");
    try expectCompilesTo("a {b: sqrt(4)/sqrt(16); c: min(1,2)/2; d: 1/2/sqrt(4); e: 2/pow(2,2); f: 1/hypot(3,4)}\n", "a {\n  b: 2/4;\n  c: 0.5;\n  d: 1/2/2;\n  e: 2/4;\n  f: 1/5;\n}\n");
    try expectCompilesTo("$x: 1/sqrt(4); a {b: $x; c: 1/sqrt(4) + 0; d: 1/mod(5,3)}\n", "a {\n  b: 0.5;\n  c: 0.5;\n  d: 1/2;\n}\n");
    try expectCompilesTo("a {b: 1/clamp(1px, 2%, 3px); c: 1/sqrt(var(--x)); d: clamp(1px, 2%, 3px)/2; e: 1px/hypot(3px, 4px)}\n", "a {\n  b: 1/clamp(1px, 2%, 3px);\n  c: 1/sqrt(var(--x));\n  d: clamp(1px, 2%, 3px)/2;\n  e: 1px/5px;\n}\n");
    try expectCompilesTo("@function sqrt($x) {@return 9} a {b: 1/sqrt(4)}\n", "a {\n  b: 0.1111111111;\n}\n");
    try expectCompilesTo("a {b: 1/SQRT(4); c: a/sqrt(4); d: 1/sqrt(4) a; e: (1/sqrt(4), 2)}\n", "a {\n  b: 1/2;\n  c: a/2;\n  d: 1/2 a;\n  e: 0.5, 2;\n}\n");
}

test "api: the query of @at-root is evaluated and read when the rule runs" {
    // Verified with the official CLI.
    try expectCompilesTo("$q: media;\n@media a {b {@at-root (with: $q) {x {y: z}}}}\n", "@media a {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("$q: without;\n@media a {b {@at-root (#{$q}: rule) {x {y: z}}}}\n", "@media a {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@mixin m($q) {@at-root (without: $q) {x {y: z}}}\n@media a {b {@include m(media rule)}}\n", "x {\n  y: z;\n}\n");
    try expectCompilesTo("@media a {b {@at-root (with: \"medi\" + a) {x {y: z}}}}\n", "@media a {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {b {@at-root (WITH: MEDIA) {x {y: z}}}}\n", "@media a {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {b {@at-root (#{\"with:media\"}) {x {y: z}}}}\n", "@media a {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {b {@at-root (with: #{\"medi\\\\61\"}) {x {y: z}}}}\n", "@media a {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {b {@at-root (with: #{\"media/**/rule\"}) {x {y: z}}}}\n", "@media a {\n  b x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {b {@at-root (with: &) {x {y: z}}}}\n", "x {\n  y: z;\n}\n");
    try expectCompilesTo("@media a {b {@at-root (with: all rule media) {x {y: z}}}}\n", "@media a {\n  b x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {b {@at-root (without: rule) {x {y: z}}}}\n", "@media a {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {b {@at-root (without: media) {c: d; e {f: g} h: i}}}\n", "b {\n  c: d;\n}\nb e {\n  f: g;\n}\nb {\n  h: i;\n}\n");
    try expectCompilesTo("@mixin m($q) {@at-root (with: $q) {x {@content}}}\n@supports (a: b) {@media a {b {@include m(supports) {c: d}; e: f}}}\n", "@supports (a: b) {\n  @media a {\n    b {\n      e: f;\n    }\n  }\n  x {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@media a {b {@at-root (with: media) {}}}\n", "");
    try expectCompileErrorMessage("@media a {b {@at-root (with: media, rule) {x {y: z}}}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with: 1 + 1) {x {y: z}}}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("@media a {b {@at-root (with: null) {x {y: z}}}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("@media a {b {@at-root (with) {x {y: z}}}}\n", "/tmp/in.scss", "expected \":\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with media) {x {y: z}}}}\n", "/tmp/in.scss", "expected \":\".");
    try expectCompileErrorMessage("@media a {b {@at-root (foo: media) {x {y: z}}}}\n", "/tmp/in.scss", "Expected \"with\" or \"without\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with: rule !important) {x {y: z}}}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with: #{\"media) x\"}) {x {y: z}}}}\n", "/tmp/in.scss", "expected no more input.");
    try expectCompileErrorMessage("@media a {b {@at-root (with: #{\"-\"}) {x {y: z}}}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("@media a {b {@at-root (with: 1) {}}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("@media a {b {@at-root () {x {y: z}}}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("@media a {b {@at-root (with:) {x {y: z}}}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("@media a {b {@at-root (: media) {x {y: z}}}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("@media a {b {@at-root (with: a ? b) {x {y: z}}}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with ? b: a) {x {y: z}}}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with: a: b) {x {y: z}}}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with: media):hover {x {y: z}}}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with: media) ; c: d}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with: a.b) {x {y: z}}}}\n", "/tmp/in.scss", "expected \"(\".");
    try expectCompileErrorMessage("@media a {b {@at-root (without: rule) {c: d}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
}

test "api: @at-root leaves at-rules of any name" {
    // Verified with the official CLI.
    try expectCompilesTo("@foo {b {@at-root (without: foo) {x {y: z}}}}\n", "@foo {}\nb x {\n  y: z;\n}\n");
    try expectCompilesTo("@foo {b {@at-root (with: foo) {x {y: z}}}}\n", "@foo {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@-x-foo {b {@at-root (without: foo) {x {y: z}}}}\n", "@-x-foo {\n  b x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@-x-foo {b {@at-root (without: -x-foo) {x {y: z}}}}\n", "@-x-foo {}\nb x {\n  y: z;\n}\n");
    try expectCompilesTo("@FOO {b {@at-root (without: foo) {x {y: z}}}}\n", "@FOO {}\nb x {\n  y: z;\n}\n");
    try expectCompilesTo("@MEDIA a {b {@at-root (without: media) {x {y: z}}}}\n", "@MEDIA a {}\nb x {\n  y: z;\n}\n");
    try expectCompilesTo("@font-face {@at-root (without: font-face) {x {y: z}}}\n", "@font-face {}\nx {\n  y: z;\n}\n");
    try expectCompilesTo("@supports (a: b) {@media a {b {@at-root (with: supports) {x {y: z}}}}}\n", "@supports (a: b) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@supports (a: b) {@media a {b {@at-root (without: media rule) {x {y: z}}}}}\n", "@supports (a: b) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@layer l {@media a {b {@at-root (without: layer) {x {y: z}}}}}\n", "@layer l {}\n@media a {\n  b x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {@supports (b: c) {d {@at-root (with: supports) {x {y: z}}}}}\n", "@supports (b: c) {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("a {@foo {@at-root (without: foo) {y: z}}}\n", "@foo {}\na {\n  y: z;\n}\n");
    try expectCompilesTo("a {@media b {c: d; @at-root (without: media) {y: z} e: f}}\n", "@media b {\n  a {\n    c: d;\n    e: f;\n  }\n}\na {\n  y: z;\n}\n");
}

test "api: an at-rule left empty stays unless it is @media or @supports" {
    // Verified with the official CLI.
    try expectCompilesTo("@layer l {b {}}\n", "@layer l {}\n");
    try expectCompilesTo("@layer l {b {c {}}}\n", "@layer l {}\n");
    try expectCompilesTo("@container c (min-width: 1px) {b {}}\n", "@container c (min-width: 1px) {}\n");
    try expectCompilesTo("@container c {}\n", "@container c {}\n");
    try expectCompilesTo("@media a {@layer l {b {}}}\n", "@media a {\n  @layer l {}\n}\n");
    try expectCompilesTo("@layer l {@media a {b {}}}\n", "@layer l {}\n");
    try expectCompilesTo("@layer l {@layer m {b {}}}\n", "@layer l {\n  @layer m {}\n}\n");
    try expectCompilesTo("@layer l {@if false {a {b: c}}}\n", "@layer l {}\n");
    try expectCompilesTo("b {@layer l {c {}}}\n", "@layer l {}\n");
    try expectCompilesTo("b {@container c {}}\n", "@container c {}\n");
    try expectCompilesTo("@supports (a: b) {b {}}\n@media a {b {}}\nc {d: e}\n", "c {\n  d: e;\n}\n");
    try expectCompilesTo("@layer a {b {c: d}}\n@layer a {}\ne {f: g}\n", "@layer a {\n  b {\n    c: d;\n  }\n}\n@layer a {}\ne {\n  f: g;\n}\n");
}

test "api: a parse error in an expression of text has its own message" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: f#{c.d}}\n", "/tmp/in.scss", "expected \"(\".");
    try expectCompileErrorMessage("a {b: f#{}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: f#{1 +}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: f#{$}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("a {b: f#{foo(}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media (a: c.d) {x {y: z}}\n", "/tmp/in.scss", "expected \"(\".");
    try expectCompileErrorMessage("@media (a: 1 +) {x {y: z}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b#{1 +}: c}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a#{1 +} {b: c}\n", "/tmp/in.scss", "Expected expression.");
}

test "api: what @at-root keeps in an inner at-rule goes in a copy of it" {
    // Verified with the official CLI.
    try expectCompilesTo("@foo {@bar {@baz {a {@at-root (without: baz) {b {c: d}}}}}}\n", "@foo {\n  @bar {\n    @baz {}\n    a b {\n      c: d;\n    }\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {@baz {a {@at-root (without: bar) {b {c: d}}}}}}\n", "@foo {\n  @bar {\n    @baz {}\n  }\n  @baz {\n    a b {\n      c: d;\n    }\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {@baz {a {@at-root (without: foo) {b {c: d}}}}}}\n", "@foo {\n  @bar {\n    @baz {}\n  }\n}\n@bar {\n  @baz {\n    a b {\n      c: d;\n    }\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {@baz {a {@at-root (without: foo baz) {b {c: d}}}}}}\n", "@foo {\n  @bar {\n    @baz {}\n  }\n}\n@bar {\n  a b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {@baz {a {@at-root (with: bar) {b {c: d}}}}}}\n", "@foo {\n  @bar {\n    @baz {}\n  }\n}\n@bar {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {a {x: y; @at-root (without: foo) {b {c: d}} z: w}}}\n", "@foo {\n  @bar {\n    a {\n      x: y;\n      z: w;\n    }\n  }\n}\n@bar {\n  a b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {p {q: r} a {@at-root (without: foo) {b {c: d}}} s {t: u}}}\n", "@foo {\n  @bar {\n    p {\n      q: r;\n    }\n    s {\n      t: u;\n    }\n  }\n}\n@bar {\n  a b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@supports (a: b) {@media x {a {p: q; @at-root (with: media) {b {c: d}}}}}\n", "@supports (a: b) {\n  @media x {\n    a {\n      p: q;\n    }\n  }\n}\n@media x {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@media x {@supports (a: b) {a {p: q; @at-root (with: supports) {b {c: d}}}}}\n", "@media x {\n  @supports (a: b) {\n    a {\n      p: q;\n    }\n  }\n}\n@supports (a: b) {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@layer l {@media x {a {p: q; @at-root (without: layer) {b {c: d}}}}}\n", "@layer l {\n  @media x {\n    a {\n      p: q;\n    }\n  }\n}\n@media x {\n  a b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo {@at-root (without: foo) {@bar {a {@at-root (without: bar) {b {c: d}}}}}}\n", "@foo {}\n@bar {}\na b {\n  c: d;\n}\n");
    try expectCompilesTo("@foo {@at-root (without: foo) {@bar {a {@at-root (with: bar) {b {c: d}}}}}}\n", "@foo {}\n@bar {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {a {@at-root (without: foo) {b {c: d}} @at-root (without: foo) {e {f: g}}}}}\n", "@foo {\n  @bar {}\n}\n@bar {\n  a b {\n    c: d;\n  }\n}\n@bar {\n  a e {\n    f: g;\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {a {@at-root (without: foo) {b {c: d} e {f: g}}}}}\n", "@foo {\n  @bar {}\n}\n@bar {\n  a b {\n    c: d;\n  }\n  a e {\n    f: g;\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {a {@at-root (without: foo) {c: d; e {f: g} h: i}}}}\n", "@foo {\n  @bar {}\n}\n@bar {\n  a {\n    c: d;\n  }\n  a e {\n    f: g;\n  }\n  a {\n    h: i;\n  }\n}\n");
    try expectCompilesTo("@media x {@foo {a {@at-root (without: media) {b {c: d}}}}}\n", "@media x {\n  @foo {}\n}\n@foo {\n  a b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo {@foo {a {@at-root (without: foo) {b {c: d}}}}}\n", "@foo {\n  @foo {}\n}\na b {\n  c: d;\n}\n");
    try expectCompilesTo("@foo {@bar {b {@at-root (with: bar) {x {y: z}}}}}\n@at-root (without: foo) {}\n", "@foo {\n  @bar {}\n}\n@bar {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {@foo {keep {color: red} b {@at-root (without: media) {x {y: z}}}}}\n", "@media a {\n  @foo {\n    keep {\n      color: red;\n    }\n  }\n}\n@foo {\n  b x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@foo {a {@at-root (without: a b c d e f g h i j k l m n o p q r s t) {b {c: d}}}}\n", "@foo {\n  a b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo {a {@at-root (with: a b c d e f g h i j k l m n o p q r s t) {b {c: d}}}}\n", "@foo {}\nb {\n  c: d;\n}\n");
    try expectCompilesTo("@media a {b {@at-root (with: // )\nmedia) {x {y: z}}}}\n", "@media a {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("@media a {b {@at-root (\"#{\"with:\"}\" + \"media\") {x {y: z}}}}\n", "@media a {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompileErrorMessage("@media a {b {@at-root (with: #{\"media /*\"}) {x {y: z}}}}\n", "/tmp/in.scss", "expected more input.");
    try expectCompileErrorMessage("a {b: #{#{}}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: f#{#{}}}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: \"#{#{}}\"}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {b: #{ }}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a {@at-root ; b: c}\n", "/tmp/in.scss", "expected end of rule.");
    try expectCompileErrorMessage("a {@at-root b; c: d}\n", "/tmp/in.scss", "expected \"{\".");
}

test "api: declarations and comments written in an @at-root go with it" {
    // Verified with the official CLI.
    try expectCompilesTo("@supports (display: grid) {@page {@at-root (without: supports) {size: A4; @top-left {content: \"x\"}}}}\n", "@supports (display: grid) {\n  @page {}\n}\n@page {\n  size: A4;\n  @top-left {\n    content: \"x\";\n  }\n}\n");
    try expectCompilesTo("@supports (display: grid) {@page {margin: 0; @at-root (without: supports) {size: A4} padding: 0}}\n", "@supports (display: grid) {\n  @page {\n    margin: 0;\n    padding: 0;\n  }\n}\n@page {\n  size: A4;\n}\n");
    try expectCompilesTo("@foo {@bar {@at-root (without: foo) {x: y}}}\n", "@foo {\n  @bar {}\n}\n@bar {\n  x: y;\n}\n");
    try expectCompilesTo("@foo {@bar {@at-root (without: foo) {x: y; b {c: d} z: w}}}\n", "@foo {\n  @bar {}\n}\n@bar {\n  x: y;\n  b {\n    c: d;\n  }\n  z: w;\n}\n");
    try expectCompilesTo("@foo {@bar {@baz {@at-root (without: foo) {x: y}}}}\n", "@foo {\n  @bar {\n    @baz {}\n  }\n}\n@bar {\n  @baz {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {@baz {@at-root (without: bar) {x: y}}}}\n", "@foo {\n  @bar {\n    @baz {}\n  }\n  @baz {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("a {@foo {@bar {@at-root (without: bar) {x: y}}}}\n", "@foo {\n  @bar {}\n  a {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@foo {a {@bar {@at-root (without: bar) {x: y}}}}\n", "@foo {\n  @bar {}\n  a {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@foo {@font-face {@at-root (without: foo) {x: y}}}\n", "@foo {\n  @font-face {}\n}\n@font-face {\n  x: y;\n}\n");
    try expectCompilesTo("@foo {@bar {@at-root (without: foo) {/* c */\n x: y}}}\n", "@foo {\n  @bar {}\n}\n@bar { /* c */\n  x: y;\n}\n");
    try expectCompilesTo("@foo {@bar {@at-root (without: bar) {@baz {x: y}}}}\n", "@foo {\n  @bar {}\n  @baz {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("a {@at-root (without: zzz) {x: y}}\n", "a {\n  x: y;\n}\n");
    try expectCompilesTo("@foo {@at-root (without: zzz) {x: y}}\n", "@foo {\n  x: y;\n}\n");
    try expectCompileErrorMessage("@foo {@bar {@at-root (without: bar) {x: y}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo {@at-root (without: foo) {x: y}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo {@bar {@baz {@at-root (without: baz) {x: y}}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@media x {@foo {@at-root (without: foo) {y: z}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo {@bar {@at-root (with: foo) {x: y}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo {a {@at-root (without: rule) {x: y}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("a {@foo {@at-root (without: rule) {x: y}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@mixin m {x: y}\n@foo {@bar {@at-root (without: bar) {@include m}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo {@bar {@at-root (without: bar) {b {c: d} x: y}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo {@bar {@at-root (without: bar) {--x: y}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
}

test "api: an @at-root inside another shares the copy the outer one made" {
    // Verified with the official CLI.
    try expectCompilesTo("@foo {@layer {@at-root (without: foo) {#a {color: red} @at-root (with: layer) {a {color: blue}}}}}\n", "@foo {\n  @layer {}\n}\n@layer {\n  #a {\n    color: red;\n  }\n  a {\n    color: blue;\n  }\n}\n");
    try expectCompilesTo("@foo {@layer {@at-root (without: foo) {#a {color: red} @at-root (without: zzz) {a {color: blue}}}}}\n", "@foo {\n  @layer {}\n}\n@layer {\n  #a {\n    color: red;\n  }\n  a {\n    color: blue;\n  }\n}\n");
    try expectCompilesTo("@foo {@layer {@at-root (without: foo) {#a {color: red} @at-root {a {color: blue}}}}}\n", "@foo {\n  @layer {}\n}\n@layer {\n  #a {\n    color: red;\n  }\n  a {\n    color: blue;\n  }\n}\n");
    try expectCompilesTo("@A {@P {@at-root (without: zzz) {b {x: y} @at-root (without: A) {c {x: y}} d {x: y} @at-root (without: A) {e {x: y}}}}}\n", "@A {\n  @P {\n    b {\n      x: y;\n    }\n    d {\n      x: y;\n    }\n  }\n}\n@P {\n  c {\n    x: y;\n  }\n}\n@P {\n  e {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@A {@P {@at-root (without: A) {b {x: y} @at-root (without: A) {c {x: y}} d {x: y}}}}\n", "@A {\n  @P {}\n}\n@P {\n  b {\n    x: y;\n  }\n  c {\n    x: y;\n  }\n  d {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@A {@P {@at-root (without: A) {b {x: y} @at-root (without: P) {c {x: y}} d {x: y}}}}\n", "@A {\n  @P {}\n}\n@P {\n  b {\n    x: y;\n  }\n}\nc {\n  x: y;\n}\n\n@P {\n  d {\n    x: y;\n  }\n}\n");
}

test "api: an at-rule that something was put after goes on in a copy" {
    // Verified with the official CLI.
    try expectCompilesTo("@media x {p {q: r} a {@at-root (without: media) {b {c: d}}} f {g: h}}\n", "@media x {\n  p {\n    q: r;\n  }\n}\na b {\n  c: d;\n}\n@media x {\n  f {\n    g: h;\n  }\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}}} f {g: h}}\n", "a b {\n  c: d;\n}\n@media x {\n  f {\n    g: h;\n  }\n}\n");
    try expectCompilesTo("@foo {a {@at-root (without: foo) {b {c: d}}} f {g: h}}\n", "@foo {}\na b {\n  c: d;\n}\n@foo {\n  f {\n    g: h;\n  }\n}\n");
    try expectCompilesTo("@foo {p {q: r} a {@at-root (without: foo) {b {c: d}}} f {g: h}}\n", "@foo {\n  p {\n    q: r;\n  }\n}\na b {\n  c: d;\n}\n@foo {\n  f {\n    g: h;\n  }\n}\n");
    try expectCompilesTo("@layer l {a {@at-root (without: layer) {b {c: d}}} f {g: h}}\n", "@layer l {}\na b {\n  c: d;\n}\n@layer l {\n  f {\n    g: h;\n  }\n}\n");
    try expectCompilesTo("@media x {@at-root (without: media) {b {c: d}} f {g: h}}\n", "b {\n  c: d;\n}\n\n@media x {\n  f {\n    g: h;\n  }\n}\n");
    try expectCompilesTo("@foo {@media y {a {@at-root (without: media) {b {c: d}}} f {g: h}}}\n", "@foo {\n  a b {\n    c: d;\n  }\n  @media y {\n    f {\n      g: h;\n    }\n  }\n}\n");
    try expectCompilesTo("@media y {@foo {a {@at-root (without: foo) {b {c: d}}} f {g: h}}}\n", "@media y {\n  @foo {}\n  a b {\n    c: d;\n  }\n  @foo {\n    f {\n      g: h;\n    }\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {a {@at-root (without: foo) {b {c: d}}} f {g: h}}}\n", "@foo {\n  @bar {\n    f {\n      g: h;\n    }\n  }\n}\n@bar {\n  a b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {a {@at-root (without: bar) {b {c: d}}} f {g: h}}}\n", "@foo {\n  @bar {}\n  a b {\n    c: d;\n  }\n  @bar {\n    f {\n      g: h;\n    }\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {a {@at-root (without: foo) {b {c: d}}}} f {g: h}}\n", "@foo {\n  @bar {}\n}\n@bar {\n  a b {\n    c: d;\n  }\n}\n@foo {\n  f {\n    g: h;\n  }\n}\n");
    try expectCompilesTo("@foo {@bar {a {@at-root (without: foo) {b {c: d}}} f {g: h}} k {l: m}}\n", "@foo {\n  @bar {\n    f {\n      g: h;\n    }\n  }\n}\n@bar {\n  a b {\n    c: d;\n  }\n}\n@foo {\n  k {\n    l: m;\n  }\n}\n");
    try expectCompilesTo("@A {@G {@P {@at-root (without: G) {b {c: d}} f {g: h}}}}\n", "@A {\n  @G {\n    @P {\n      f {\n        g: h;\n      }\n    }\n  }\n  @P {\n    b {\n      c: d;\n    }\n  }\n}\n");
    try expectCompilesTo("@A {@G {@P {@at-root (without: A) {b {c: d}} f {g: h}}}}\n", "@A {\n  @G {\n    @P {\n      f {\n        g: h;\n      }\n    }\n  }\n}\n@G {\n  @P {\n    b {\n      c: d;\n    }\n  }\n}\n");
    try expectCompilesTo("@page {@at-root (without: page) {b {c: d}} size: A4}\n", "@page {}\nb {\n  c: d;\n}\n\n@page {\n  size: A4;\n}\n");
    try expectCompilesTo("@foo {@bar {z: w; @at-root (without: foo) {x: y} v: u}}\n", "@foo {\n  @bar {\n    z: w;\n    v: u;\n  }\n}\n@bar {\n  x: y;\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}}} @foo;}\n", "a b {\n  c: d;\n}\n@media x {\n  @foo;\n}\n");
    try expectCompilesTo("@foo {a {@at-root (without: foo) {b {c: d}}} @at-root (without: foo) {k {c: d}} f {g: h}}\n", "@foo {}\na b {\n  c: d;\n}\nk {\n  c: d;\n}\n\n@foo {\n  f {\n    g: h;\n  }\n}\n");
}

test "api: a style rule stays where it was entered" {
    // Verified with the official CLI.
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}} g: h}}\n", "@media x {\n  a {\n    g: h;\n  }\n}\na b {\n  c: d;\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}} k {l: m}}}\n", "a b {\n  c: d;\n}\n@media x {\n  a k {\n    l: m;\n  }\n}\n");
    try expectCompilesTo("@media x {a {g: h; @at-root (without: media) {b {c: d}} i: j; k {l: m}}}\n", "@media x {\n  a {\n    g: h;\n    i: j;\n  }\n}\na b {\n  c: d;\n}\n@media x {\n  a k {\n    l: m;\n  }\n}\n");
    try expectCompilesTo("@media x {a {g: h; @at-root (without: media) {b {c: d}} k {l: m} n: o}}\n", "@media x {\n  a {\n    g: h;\n    n: o;\n  }\n}\na b {\n  c: d;\n}\n@media x {\n  a k {\n    l: m;\n  }\n}\n");
    try expectCompilesTo("@media x {a {g: h; @at-root (without: media) {b {c: d}} k {l: m; @at-root (without: media) {z {y: x}} p: q} n: o}}\n", "@media x {\n  a {\n    g: h;\n    n: o;\n  }\n}\na b {\n  c: d;\n}\n@media x {\n  a k {\n    l: m;\n    p: q;\n  }\n}\na k z {\n  y: x;\n}\n");
    try expectCompilesTo("a {@media x {g: h; @at-root (without: media) {b {c: d}} i: j}}\n", "@media x {\n  a {\n    g: h;\n    i: j;\n  }\n}\na b {\n  c: d;\n}\n");
    try expectCompilesTo("a {@media x {g: h; @at-root (without: media) {b {c: d}} k {i: j}}}\n", "@media x {\n  a {\n    g: h;\n  }\n}\na b {\n  c: d;\n}\n@media x {\n  a k {\n    i: j;\n  }\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}}} f {@at-root (without: media) {k {c: d}} g: h}}\n", "a b {\n  c: d;\n}\n@media x {\n  f {\n    g: h;\n  }\n}\nf k {\n  c: d;\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}}} f {@at-root (without: media) {k {c: d}} l {g: h}}}\n", "a b {\n  c: d;\n}\nf k {\n  c: d;\n}\n@media x {\n  f l {\n    g: h;\n  }\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}}} f {l {@at-root (without: media) {k {c: d}} g: h}}}\n", "a b {\n  c: d;\n}\n@media x {\n  f l {\n    g: h;\n  }\n}\nf l k {\n  c: d;\n}\n");
    try expectCompilesTo("@foo {a {@at-root (without: foo) {b {c: d}}} f {@at-root (without: foo) {k {c: d}} g: h}}\n", "@foo {}\na b {\n  c: d;\n}\n@foo {\n  f {\n    g: h;\n  }\n}\nf k {\n  c: d;\n}\n");
    try expectCompilesTo("@foo {a {@at-root (without: foo) {b {c: d}}} f {}}\n", "@foo {}\na b {\n  c: d;\n}\n@foo {}\n");
    try expectCompilesTo("@foo {a {@at-root (without: foo) {b {c: d}}} @bar {@at-root (without: foo) {k {c: d}} g {h: i}}}\n", "@foo {}\na b {\n  c: d;\n}\n@foo {\n  @bar {\n    g {\n      h: i;\n    }\n  }\n}\n@bar {\n  k {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo {a {@at-root (without: foo) {b {c: d}} @at-root (without: foo) {k {c: d}}}}\n", "@foo {}\na b {\n  c: d;\n}\na k {\n  c: d;\n}\n");
    try expectCompilesTo("@media x {a {b: c; @at-root (with: media) {k {c: d}} e: f}}\n", "@media x {\n  a {\n    b: c;\n  }\n  k {\n    c: d;\n  }\n  a {\n    e: f;\n  }\n}\n");
}

test "api: a blank line follows what left an at-rule only where its style rule ends" {
    // Verified with the official CLI.
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}}}} e {f: g}\n", "a b {\n  c: d;\n}\ne {\n  f: g;\n}\n");
    try expectCompilesTo("@foo {a {@at-root (without: foo) {b {c: d}}}} e {f: g} h {i: j}\n", "@foo {}\na b {\n  c: d;\n}\ne {\n  f: g;\n}\n\nh {\n  i: j;\n}\n");
    try expectCompilesTo("z {y: x} @media x {a {@at-root (without: media) {b {c: d}}}} e {f: g}\n", "z {\n  y: x;\n}\n\na b {\n  c: d;\n}\ne {\n  f: g;\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d} k {l: m}}}} e {f: g}\n", "a b {\n  c: d;\n}\na k {\n  l: m;\n}\ne {\n  f: g;\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {@media y {b {c: d}}}}} e {f: g}\n", "@media y {\n  a b {\n    c: d;\n  }\n}\ne {\n  f: g;\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}}}} @media y {e {f: g}}\n", "a b {\n  c: d;\n}\n@media y {\n  e {\n    f: g;\n  }\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: media) {b {c: d}}}} @foo;\n", "a b {\n  c: d;\n}\n@foo;\n");
    try expectCompilesTo("@media x {a {k {@at-root (without: media) {b {c: d}}}}} e {f: g}\n", "a k b {\n  c: d;\n}\ne {\n  f: g;\n}\n");
    try expectCompilesTo("@mixin m {@at-root (without: media) {b {c: d}}}\n@media x {a {@include m}} e {f: g}\n", "a b {\n  c: d;\n}\ne {\n  f: g;\n}\n");
    try expectCompilesTo("@media x {@at-root (without: media) {b {c: d}}} e {f: g}\n", "b {\n  c: d;\n}\n\ne {\n  f: g;\n}\n");
    try expectCompilesTo("@media x {@at-root (without: media) {b {c: d}} f {g: h}} e {f: g}\n", "b {\n  c: d;\n}\n\n@media x {\n  f {\n    g: h;\n  }\n}\ne {\n  f: g;\n}\n");
    try expectCompilesTo("@media x {a {@at-root (without: all) {b {c: d}}}} e {f: g}\n", "b {\n  c: d;\n}\n\ne {\n  f: g;\n}\n");
    try expectCompilesTo("a {@media x {@at-root (without: media) {b {c: d}}}} e {f: g}\n", "a b {\n  c: d;\n}\n\ne {\n  f: g;\n}\n");
    try expectCompilesTo("a {@media x {@at-root (without: media) {b {c: d}} k {i: j}}} e {f: g}\n", "a b {\n  c: d;\n}\n@media x {\n  a k {\n    i: j;\n  }\n}\n\ne {\n  f: g;\n}\n");
    try expectCompilesTo("a {@media x {@at-root (without: media) {b {c: d}}} e: f}\n", "a b {\n  c: d;\n}\na {\n  e: f;\n}\n");
}

test "api: a style rule stays in an at-rule written inside an outer @at-root" {
    // Verified with the official CLI.
    try expectCompilesTo("@media screen {@at-root (without: media) {@layer {a {color: red !important; @at-root (without: layer) {b {color: blue}} color: green !important}}}}\n", "@layer {\n  a {\n    color: red !important;\n    color: green !important;\n  }\n}\na b {\n  color: blue;\n}\n");
    try expectCompilesTo("@media x {@at-root (without: media) {@media y {a {c: d; @at-root (without: media) {b {e: f}} g: h}}}}\n", "@media y {\n  a {\n    c: d;\n    g: h;\n  }\n}\na b {\n  e: f;\n}\n");
    try expectCompilesTo("@foo {@at-root (without: foo) {@bar {a {c: d; @at-root (without: bar) {b {e: f}} g: h; k {l: m}}}}}\n", "@foo {}\n@bar {\n  a {\n    c: d;\n    g: h;\n  }\n}\na b {\n  e: f;\n}\n@bar {\n  a k {\n    l: m;\n  }\n}\n");
    try expectCompilesTo("@foo {a {@at-root (without: zzz) {@bar {c: d; @at-root (without: bar) {b {e: f}} g: h}}}}\n", "@foo {\n  @bar {\n    a {\n      c: d;\n      g: h;\n    }\n  }\n  a b {\n    e: f;\n  }\n}\n");
}

test "api: a negative number on the right of a kept sum gives its sign to the operator" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: min(var(--a) + -1px, 1px); c: min(var(--a) - -1px, 1px); d: calc(var(--a) - -1px); e: calc(var(--a) + -1px); f: calc(var(--a) - -infinity)}\n", "a {\n  b: min(var(--a) - 1px, 1px);\n  c: min(var(--a) + 1px, 1px);\n  d: calc(var(--a) + 1px);\n  e: calc(var(--a) - 1px);\n  f: calc(var(--a) + infinity);\n}\n");
    try expectCompilesTo("a {b: calc(1px - -1%); c: calc(var(--a) + -1 * var(--b)); d: calc(var(--a) - -1px * 2); e: calc(var(--a) - (-1px)); f: calc(var(--a) + -0px)}\n", "a {\n  b: calc(1px + 1%);\n  c: calc(var(--a) + -1 * var(--b));\n  d: calc(var(--a) + 2px);\n  e: calc(var(--a) + 1px);\n  f: calc(var(--a) + -0px);\n}\n");
    try expectCompilesTo("a {b: calc(var(--a) - -0); c: calc(var(--a) + -1px + -2px); d: calc(-1px + var(--a)); e: calc(var(--a) * -1); f: clamp(1px, var(--a) + -2px, 3px)}\n", "a {\n  b: calc(var(--a) - -0);\n  c: calc(var(--a) - 1px - 2px);\n  d: calc(-1px + var(--a));\n  e: calc(var(--a) * -1);\n  f: clamp(1px, var(--a) - 2px, 3px);\n}\n");
    try expectCompilesTo("a {b: max(1%, 1px + -2%); c: calc(var(--a) + -.5e3px); d: max(1%, 1px - -2%); e: calc(1% - -2px - -3em); f: min(1px + -2% + -3em, 1px)}\n", "a {\n  b: max(1%, 1px - 2%);\n  c: calc(var(--a) - 500px);\n  d: max(1%, 1px + 2%);\n  e: calc(1% + 2px + 3em);\n  f: min(1px - 2% - 3em, 1px);\n}\n");
    try expectCompilesTo("$n: -1px; $z: -0px; a {b: calc(var(--a) + $n); c: calc(var(--a) - $n); d: min(var(--a) - $n, 1px); e: calc(var(--a) + $z); f: calc(var(--a) - $z)}\n", "a {\n  b: calc(var(--a) - 1px);\n  c: calc(var(--a) + 1px);\n  d: min(var(--a) + 1px, 1px);\n  e: calc(var(--a) + -0px);\n  f: calc(var(--a) - -0px);\n}\n");
    try expectCompilesTo("a {b: calc(var(--a) - (1px + -2%)); c: calc(var(--a) + (1px - -2%)); d: calc(var(--a) - -1px - -2px); e: calc(-1px - var(--a)); f: calc(var(--a) / -2 - -1)}\n", "a {\n  b: calc(var(--a) - (1px - 2%));\n  c: calc(var(--a) + 1px + 2%);\n  d: calc(var(--a) + 1px + 2px);\n  e: calc(-1px - var(--a));\n  f: calc(var(--a) / -2 + 1);\n}\n");
    try expectCompilesTo("a {b: calc(1px + -2% * 3); c: calc(1px - -2% / 4); d: calc(1px + (-2%)); f: calc(1px + -1 * 2%)}\n", "a {\n  b: calc(1px - 6%);\n  c: calc(1px + 0.5%);\n  d: calc(1px - 2%);\n  f: calc(1px - 2%);\n}\n");
}

test "api: a degenerate number in a kept sum is written without calc()" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: min(var(--a) + NaN, 2px); c: max(var(--a) + infinity, 2px); d: min(var(--a) + NaN * 1px, 2px); e: round(var(--a) + -infinity); f: hypot(var(--a) + NaN)}\n", "a {\n  b: min(var(--a) + NaN, 2px);\n  c: max(var(--a) + infinity, 2px);\n  d: min(var(--a) + NaN * 1px, 2px);\n  e: round(var(--a) - infinity);\n  f: hypot(var(--a) + NaN);\n}\n");
    try expectCompilesTo("a {b: min(NaN + var(--a), 2px); c: min(var(--a) - -infinity, 1); d: clamp(1px, var(--a) + infinity * 1px, 2px); e: min(-infinity + var(--a), 1); f: min(var(--a) + -infinity * 1px, 1px)}\n", "a {\n  b: min(NaN + var(--a), 2px);\n  c: min(var(--a) + infinity, 1);\n  d: clamp(1px, var(--a) + infinity * 1px, 2px);\n  e: min(-infinity + var(--a), 1);\n  f: min(var(--a) - infinity * 1px, 1px);\n}\n");
}

test "api: text in a calculation keeps the parentheses it is written in" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc((x)); c: calc((var(--a))); d: min((x), 1); e: min((var(--a)), 1); f: calc((#{a}))}\n", "a {\n  b: calc((x));\n  c: calc((var(--a)));\n  d: min((x), 1);\n  e: min((var(--a)), 1);\n  f: calc((a));\n}\n");
    try expectCompilesTo("$x: pi; $y: 1px; $z: var(--q); a {b: calc(($x)); c: calc(($y)); d: calc(($z)); e: min(($x), 1); f: clamp(1px, ($z), 2px)}\n", "a {\n  b: calc((pi));\n  c: 1px;\n  d: calc((var(--q)));\n  e: min((pi), 1);\n  f: clamp(1px, (var(--q)), 2px);\n}\n");
    try expectCompilesTo("a {b: calc(1 + (x)); c: calc((x) + 1); d: calc((1px + x)); e: calc(((x))); f: calc((x) * (y))}\n", "a {\n  b: calc(1 + (x));\n  c: calc((x) + 1);\n  d: calc(1px + x);\n  e: calc(((x)));\n  f: calc((x) * (y));\n}\n");
    try expectCompilesTo("a {b: calc((env(a))); c: calc((foo(1))); d: calc((calc(x))); e: calc((1px)); f: calc((-x))}\n", "a {\n  b: calc((env(a)));\n  c: calc((foo(1)));\n  d: calc(x);\n  e: 1px;\n  f: calc((-x));\n}\n");
    try expectCompilesTo("$x: x; a {b: calc(1 + ($x)); c: calc(($x) * 2); d: calc((($x))); e: max(($x)); f: calc((#{$x}) + 1)}\n", "a {\n  b: calc(1 + (x));\n  c: calc((x) * 2);\n  d: calc(((x)));\n  e: max((x));\n  f: calc((x) + 1);\n}\n");
    try expectCompilesTo("a {b: sqrt((x)); c: round((x), 1); d: hypot((var(--a))); e: abs((x)); f: sin((var(--a)))}\n", "a {\n  b: sqrt((x));\n  c: round((x), 1);\n  d: hypot((var(--a)));\n  e: abs((x));\n  f: sin((var(--a)));\n}\n");
    try expectCompilesTo("a {b: calc((foo(1))); c: calc(1 + (foo(1))); d: calc((foo(1)) * 2); e: min((foo(1)), 1); f: calc((foo(1px + 2px)))}\n", "a {\n  b: calc((foo(1)));\n  c: calc(1 + (foo(1)));\n  d: calc((foo(1)) * 2);\n  e: min((foo(1)), 1);\n  f: calc((foo(3px)));\n}\n");
    try expectCompilesTo("a {b: calc(((foo(1)))); c: calc((min(var(--a), 1px))); d: calc(1 + (min(var(--a), 1px))); e: calc((sqrt(var(--a))) * 2); f: calc((abs(var(--a))) + 1)}\n", "a {\n  b: calc(((foo(1))));\n  c: min(var(--a), 1px);\n  d: calc(1 + min(var(--a), 1px));\n  e: calc(sqrt(var(--a)) * 2);\n  f: calc(abs(var(--a)) + 1);\n}\n");
    try expectCompilesTo("a {b: calc((clamp(1px, var(--a), 2px)) + 1px); c: calc((calc(var(--a))) * 2); d: calc((calc(var(--a) + 1px)) * 2); e: min((sqrt(var(--a))), 1)}\n", "a {\n  b: calc(clamp(1px, var(--a), 2px) + 1px);\n  c: calc((var(--a)) * 2);\n  d: calc((var(--a) + 1px) * 2);\n  e: min(sqrt(var(--a)), 1);\n}\n");
}

test "api: a slash in parentheses stays a slash once a list nested in its item ends them" {
    // Verified with the official CLI.
    try expectCompilesTo("a {v: (3/4 [a b]); w: (3/4 f(a b)); x: (3/4 [a]); y: (3/4 (a b)); z: (3/4 [a, b])}\n", "a {\n  v: 3/4 [a b];\n  w: 3/4 f(a b);\n  x: 3/4 [a];\n  y: 3/4 a b;\n  z: 3/4 [a, b];\n}\n");
    try expectCompilesTo("a {v: (3/4 [a b] 5/6); w: (1 + 3/4 [a b]); x: (3/4/5 [a b]); y: (3/4 a [b c]); z: (3/4, 1/2 [a b])}\n", "a {\n  v: 3/4 [a b] 5/6;\n  w: 1.75 [a b];\n  x: 0.15 [a b];\n  y: 3/4 a [b c];\n  z: 0.75, 1/2 [a b];\n}\n");
    try expectCompilesTo("a {v: (3/4 \"#{a b}\"); w: (3/4 #{a b}); x: (3/4 -[a b]); y: (3/4 f([a b])); z: ((3/4 [a b]))}\n", "a {\n  v: 3/4 \"a b\";\n  w: 3/4 a b;\n  x: 0.75-[a b];\n  y: 3/4 f([a b]);\n  z: 3/4 [a b];\n}\n");
}

test "api: a declaration in an @at-root needs a style rule or an at-rule written anew around it" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@media x { @at-root (without: media) { c: d; } }\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@media x { @at-root (with: rule) { c: d; } }\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@media x { @at-root (without: all) { --c: d; } }\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@supports (a: b) { @at-root (without: supports) { c: d; } }\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@foo { @at-root (without: foo) { x: y } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompilesTo("@foo { @at-root (with: foo) { x: y } }\n", "@foo {\n  x: y;\n}\n");
    try expectCompilesTo("@foo { @at-root (without: zzz) { x: y } }\n", "@foo {\n  x: y;\n}\n");
    try expectCompilesTo("@foo { @at-root { x: y } }\n", "@foo {\n  x: y;\n}\n");
    try expectCompilesTo("@foo { @bar { a { @at-root (with: bar) { x: y } } } }\n", "@foo {\n  @bar {}\n}\n@bar {\n  x: y;\n}\n");
    try expectCompileErrorMessage("@foo { @bar { a { @at-root (with: foo) { x: y } } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { a { @at-root (with: foo) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { a { @at-root (without: rule) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { a { @at-root (without: all) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@media x { a { @at-root (with: media) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@media x { a { @at-root (without: rule) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@supports (a: b) { a { @at-root (with: supports) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompilesTo("@media x { @foo { a { @at-root (with: foo) { x: y } } } }\n", "@media x {\n  @foo {}\n}\n@foo {\n  x: y;\n}\n");
    try expectCompileErrorMessage("@foo { @media x { a { @at-root (with: foo) { x: y } } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { @media x { a { @at-root (with: media) { x: y } } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { @media x { a { @at-root (with: media foo) { x: y } } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { @at-root (without: foo) { @at-root (without: zzz) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { @at-root (without: zzz) { @at-root (without: foo) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { @at-root (without: foo) { @at-root (with: foo) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompilesTo("@foo { @at-root (without: foo) { @bar { x: y } } }\n", "@foo {}\n@bar {\n  x: y;\n}\n");
    try expectCompilesTo("@foo { @at-root (without: foo) { a { x: y } } }\n", "@foo {}\na {\n  x: y;\n}\n");
    try expectCompileErrorMessage("@foo { a { @at-root (without: rule) { @at-root (with: rule) { x: y } } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { a { @at-root (without: rule) { @at-root (without: zzz) { x: y } } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { a { @at-root (without: all) { @at-root (with: all) { x: y } } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { a { @at-root (without: all) { @at-root (without: zzz) { x: y } } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@foo { a { @at-root (without: all) { @at-root (with: foo) { x: y } } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("a { @at-root (without: rule) { x: y } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("a { @at-root (without: all) { x: y } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("a { @at-root (with: foo) { x: y } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("a { @at-root (without: rule) { @at-root (without: zzz) { x: y } } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@font-face { @at-root (without: font-face) { x: y } }\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompileErrorMessage("@keyframes k { a { @at-root (with: keyframes) { x: y } } }\n", "/tmp/in.scss", "Expected \"to\" or \"from\".");
    try expectCompilesTo("@foo { @bar { a { @at-root (with: bar) { x: y; b { c: d } } } } }\n", "@foo {\n  @bar {}\n}\n@bar {\n  x: y;\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@foo { @bar { a { @at-root (with: bar rule) { x: y } } } }\n", "@foo {\n  @bar {}\n}\n@bar {\n  a {\n    x: y;\n  }\n}\n");
}

test "api: a copy that goes on from an at-rule is put where that at-rule is" {
    // Verified with the official CLI.
    try expectCompilesTo("@media screen { @supports (display: grid) { @at-root (without: supports) { a { color: red } } @at-root (without: all) { a { color: blue } } a { color: green } } }\n", "@media screen {\n  a {\n    color: red;\n  }\n  @supports (display: grid) {\n    a {\n      color: green;\n    }\n  }\n}\na {\n  color: blue;\n}\n");
    try expectCompilesTo("@media screen { @supports (display: grid) { @at-root (without: supports) { a { color: red } } a { color: green } @at-root (without: all) { a { color: blue } } } }\n", "@media screen {\n  a {\n    color: red;\n  }\n  @supports (display: grid) {\n    a {\n      color: green;\n    }\n  }\n}\na {\n  color: blue;\n}\n");
    try expectCompilesTo("@media screen { @supports (display: grid) { @at-root (without: all) { a { color: blue } } a { color: green } } }\n", "@media screen {\n  @supports (display: grid) {\n    a {\n      color: green;\n    }\n  }\n}\na {\n  color: blue;\n}\n");
    try expectCompilesTo("@media screen { @supports (display: grid) { b {c: d} @at-root (without: supports) { a { color: red } } b {e: f} } }\n", "@media screen {\n  @supports (display: grid) {\n    b {\n      c: d;\n    }\n  }\n  a {\n    color: red;\n  }\n  @supports (display: grid) {\n    b {\n      e: f;\n    }\n  }\n}\n");
    try expectCompilesTo("@media screen { @supports (display: grid) { @at-root (without: supports) { a { color: red } } @at-root (without: media) { a { color: blue } } a { color: green } } }\n", "@media screen {\n  a {\n    color: red;\n  }\n  @supports (display: grid) {\n    a {\n      color: green;\n    }\n  }\n}\n@supports (display: grid) {\n  a {\n    color: blue;\n  }\n}\n");
    try expectCompilesTo("@a { @b { @at-root (without: b) { x {y: z} } @at-root (without: a) { x {y: w} } x {y: v} } }\n", "@a {\n  @b {}\n  x {\n    y: z;\n  }\n  @b {\n    x {\n      y: v;\n    }\n  }\n}\n@b {\n  x {\n    y: w;\n  }\n}\n");
    try expectCompilesTo("@a { @b { @c { @at-root (without: c) { x {y: z} } @at-root (without: all) { x {y: w} } x {y: v} } } }\n", "@a {\n  @b {\n    @c {}\n    x {\n      y: z;\n    }\n    @c {\n      x {\n        y: v;\n      }\n    }\n  }\n}\nx {\n  y: w;\n}\n");
}

test "api: a sum in parentheses that a calculation keeps is not added up again" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc(1px + (2px + 1%))}\n", "a {\n  b: calc(1px + 2px + 1%);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}} @include m(calc(1px + (2px + 1%)));\n", "a {\n  b: calc(1px + 2px + 1%);\n}\n");
    try expectCompilesTo("$v: calc(1px + (2px + 1%)); a {b: $v}\n", "a {\n  b: calc(1px + 2px + 1%);\n}\n");
    try expectCompilesTo("a {b: calc(1px + 2px + 1%)}\n", "a {\n  b: calc(3px + 1%);\n}\n");
    try expectCompilesTo("a {b: calc(1px + (2px + 1%) + 3px)}\n", "a {\n  b: calc(1px + 2px + 1% + 3px);\n}\n");
    try expectCompilesTo("a {b: calc(1px + (2px + 1%) - (3px + 2%))}\n", "a {\n  b: calc(1px + 2px + 1% - (3px + 2%));\n}\n");
    try expectCompilesTo("a {b: calc(1% + (1px + 2px))}\n", "a {\n  b: calc(1% + 3px);\n}\n");
    try expectCompilesTo("a {b: calc((1px + 1%) * 2 + 2px)}\n", "a {\n  b: calc((1px + 1%) * 2 + 2px);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}} @include m(min(1px + (2px + 1%), 3px));\n", "a {\n  b: min(1px + 2px + 1%, 3px);\n}\n");
    try expectCompileErrorMessage("a {b: calc(var(--c) + infinity / 1px)}\n", "/tmp/in.scss", "Number calc(infinity / 1px) isn't compatible with CSS calculations.");
}

test "api: an interpolation in a calculation is text its arithmetic takes as it is" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc(1px + 2px + #{3px})}\n", "a {\n  b: calc(3px + 3px);\n}\n");
    try expectCompilesTo("a {b: calc((1px + 2px) * #{3})}\n", "a {\n  b: calc(3px * 3);\n}\n");
    try expectCompilesTo("$v: 2px; a {b: calc($v * 2 - #{$v})}\n", "a {\n  b: calc(4px - 2px);\n}\n");
    try expectCompilesTo("a {b: calc(1px + #{-1px}); c: calc(#{-1px} + 1px); d: calc(1px - #{-1px} * 2)}\n", "a {\n  b: calc(1px + -1px);\n  c: calc(-1px + 1px);\n  d: calc(1px - -1px * 2);\n}\n");
    try expectCompilesTo("a {b: calc(#{\"a + -1px\"} - -1px)}\n", "a {\n  b: calc(a + -1px + 1px);\n}\n");
    try expectCompilesTo("a {b: calc(#{1px}/2)}\n", "a {\n  b: calc(1px / 2);\n}\n");
    try expectCompilesTo("a {b: calc(#{\"1px + 2px\"} * 2)}\n", "a {\n  b: calc(1px + 2px * 2);\n}\n");
    try expectCompilesTo("a {b: calc(2 * #{\"1px + 2px\"})}\n", "a {\n  b: calc(2 * 1px + 2px);\n}\n");
    try expectCompilesTo("a {b: calc(1px - #{\"1px + 2px\"})}\n", "a {\n  b: calc(1px - 1px + 2px);\n}\n");
    try expectCompilesTo("a {b: calc(pi * #{a})}\n", "a {\n  b: calc(3.1415926536 * a);\n}\n");
    try expectCompilesTo("a {b: calc(1px + foo(1 + 2, #{a}))}\n", "a {\n  b: calc(1px + foo(3, a));\n}\n");
    try expectCompilesTo("a {b: calc(var(#{--x}, 1 + 2))}\n", "a {\n  b: calc(var(--x, 3));\n}\n");
    try expectCompilesTo("a {b: calc(1px + #{\"-\"}2px)}\n", "a {\n  b: calc(1px + -2px);\n}\n");
    try expectCompilesTo("a {b: calc(#{a}-1)}\n", "a {\n  b: calc(a-1);\n}\n");
    try expectCompilesTo("a {b: calc(#{a}- #{b})}\n", "a {\n  b: calc(a- b);\n}\n");
    try expectCompilesTo("a {b: calc(1px + #{a}%)}\n", "a {\n  b: calc(1px + a %);\n}\n");
    try expectCompileErrorMessage("a {b: calc(1px + 1s + #{a})}\n", "/tmp/in.scss", "1px and 1s are incompatible.");
    try expectCompileErrorMessage("a {b: calc(#{a}(1px))}\n", "/tmp/in.scss", "This expression can't be used in a calculation.");
    try expectCompileErrorMessage("a {b: calc(#{a} !important)}\n", "/tmp/in.scss", "This expression can't be used in a calculation.");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.type-of(calc(#{1px})); c: meta.type-of(calc(1px + #{a})); d: meta.calc-args(calc(1px + 2px + #{a}))}\n", "a {\n  b: calculation;\n  c: calculation;\n  d: 3px + a;\n}\n");
    try expectCompileErrorMessage("a {b: calc(#{1px} + 2px) + 1px}\n", "/tmp/in.scss", "Undefined operation \"calc(1px + 2px) + 1px\".");
    try expectCompilesTo("@media (min-width: calc(1px + 2px + #{-1px})) {a {b: c}}\n", "@media (min-width: calc(3px + -1px)) {\n  a {\n    b: c;\n  }\n}\n");
}

test "api: a calculation of one interpolation is written by what its text holds" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc((#{c}))}\n", "a {\n  b: calc((c));\n}\n");
    try expectCompilesTo("a {b: calc((#{\"1 + 2\"}))}\n", "a {\n  b: calc((1 + 2));\n}\n");
    try expectCompilesTo("a {b: calc(calc(#{c}))}\n", "a {\n  b: calc(c);\n}\n");
    try expectCompilesTo("a {b: calc(calc(#{\"c \"}))}\n", "a {\n  b: calc((c ));\n}\n");
    try expectCompilesTo("a {b: calc(calc(#{c}) * 2)}\n", "a {\n  b: calc(c * 2);\n}\n");
    try expectCompilesTo("a {b: calc(calc(#{\"c + d\"}) * 2)}\n", "a {\n  b: calc((c + d) * 2);\n}\n");
    try expectCompilesTo("a {b: calc(1px + calc(#{\"c + d\"}))}\n", "a {\n  b: calc(1px + (c + d));\n}\n");
    try expectCompilesTo("a {b: calc(calc(calc(#{\"c + d\"})))}\n", "a {\n  b: calc(((c + d)));\n}\n");
    try expectCompilesTo("a {b: calc(calc(#{\"1px\"}))}\n", "a {\n  b: calc(1px);\n}\n");
    try expectCompilesTo("a {b: calc(calc(#{\"a*b\"}))}\n", "a {\n  b: calc((a*b));\n}\n");
    try expectCompilesTo("a {b: calc(calc(#{\"var(--x)\"}))}\n", "a {\n  b: calc((var(--x)));\n}\n");
    try expectCompilesTo("a {b: min(calc(#{\"c + d\"}), 1px)}\n", "a {\n  b: min((c + d), 1px);\n}\n");
    try expectCompilesTo("a {b: calc(calc(#{c} + 1px))}\n", "a {\n  b: calc(c + 1px);\n}\n");
    try expectCompilesTo("$a: calc(#{1px}); a {b: calc($a * 2); c: calc($a + 1px)}\n", "a {\n  b: calc(1px * 2);\n  c: calc(1px + 1px);\n}\n");
    try expectCompilesTo("$a: calc(#{1px} + 2px); a {b: calc($a * 2); c: min($a, 3px)}\n", "a {\n  b: calc((1px + 2px) * 2);\n  c: min(1px + 2px, 3px);\n}\n");
    try expectCompileErrorMessage("a {b: calc(#{c}) + 1}\n", "/tmp/in.scss", "Undefined operation \"calc(c) + 1\".");
}

test "api: values an interpolation is among are a calculation the browser reads" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc(1 #{\"+ 2\"})}\n", "a {\n  b: calc(1 + 2);\n}\n");
    try expectCompilesTo("a {b: calc(#{a} #{b})}\n", "a {\n  b: calc(a b);\n}\n");
    try expectCompilesTo("a {b: calc(#{a} 1px + 2px)}\n", "a {\n  b: calc(a 3px);\n}\n");
    try expectCompilesTo("a {b: calc(1px + 2px #{a})}\n", "a {\n  b: calc(3px a);\n}\n");
    try expectCompilesTo("a {b: calc(#{a} (1 + 2))}\n", "a {\n  b: calc(a 3);\n}\n");
    try expectCompilesTo("a {b: calc(1px + #{a} b)}\n", "a {\n  b: calc(1px + a b);\n}\n");
    try expectCompilesTo("a {b: min(#{-1px}, 2px); c: min(1px + #{\"-1px\"}, 2px); d: clamp(#{-1px}, 2px, 3px)}\n", "a {\n  b: min(-1px, 2px);\n  c: min(1px + -1px, 2px);\n  d: clamp(-1px, 2px, 3px);\n}\n");
    try expectCompilesTo("$a: 1px; a {b: min(#{$a} + 1px, 2px); c: max(#{$a}, 2px)}\n", "a {\n  b: min(1px + 1px, 2px);\n  c: max(1px, 2px);\n}\n");
    try expectCompilesTo("a {b: abs(#{-1px}); c: sign(#{-1px}); d: round(up, #{1.5px}, 1px)}\n", "a {\n  b: abs(-1px);\n  c: sign(-1px);\n  d: round(up, 1.5px, 1px);\n}\n");
    try expectCompilesTo("a {e: round(#{\"up\"}, 3px, 9px)}\n", "a {\n  e: 9px;\n}\n");
    try expectCompilesTo("a {b: min(#{\"1px, 2px\"})}\n", "a {\n  b: min(1px, 2px);\n}\n");
    try expectCompilesTo("a {b: min(1px #{\"+\"} 2px, 3px)}\n", "a {\n  b: min(1px + 2px, 3px);\n}\n");
    try expectCompilesTo("a {b: max(#{a} 2px, 3px); c: abs(1px #{a})}\n", "a {\n  b: max(a 2px, 3px);\n  c: abs(1px a);\n}\n");
}

test "api: values of min(), max(), round() and abs() set side by side wrong are an error" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: min(1px 2px, 3px)}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompileErrorMessage("a {b: min(1px, 1px+1px)}\n", "/tmp/in.scss", "\"+\" and \"-\" must be surrounded by whitespace in calculations.");
    try expectCompileErrorMessage("a {b: max(1px 2px)}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompileErrorMessage("a {b: round(1px 2px)}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompileErrorMessage("a {b: abs(-1px+1px)}\n", "/tmp/in.scss", "\"+\" and \"-\" must be surrounded by whitespace in calculations.");
    try expectCompileErrorMessage("a {b: min(1px, 2px -1px)}\n", "/tmp/in.scss", "\"+\" and \"-\" must be surrounded by whitespace in calculations.");
    try expectCompileErrorMessage("a {b: min(1px 2px #{a})}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompilesTo("a {b: min(5 % 2, 1)}\n", "a {\n  b: 1;\n}\n");
    try expectCompilesTo("a {b: min(1px+1px % 2, 3px)}\n", "a {\n  b: 2px;\n}\n");
    try expectCompileErrorMessage("$x: 1px; a {b: min($x 2px, 0)}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompileErrorMessage("$x: 1px; a {b: clamp($x 2px, 1px, 2px)}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompileErrorMessage("$x: 1px; a {b: sqrt($x $x)}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompilesTo("$x: a; a {b: min($x 2px, 0)}\n", "a {\n  b: min(a 2px, 0);\n}\n");
    try expectCompileErrorMessage("$l: 1px 2px; a {b: min($l, 3px)}\n", "/tmp/in.scss", "Value (1px 2px) can't be used in a calculation.");
    try expectCompilesTo("@function f() {@return min(1px 2px)} a {b: c}\n", "a {\n  b: c;\n}\n");
}

test "api: a calculation an interpolation gave is text in the calculation that takes it" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: calc(3.5rem + 1px); a {b: calc(100vh - (#{$x}))}\n", "a {\n  b: calc(100vh - (calc(3.5rem + 1px)));\n}\n");
    try expectCompilesTo("a {b: calc(1px + (#{\"min(1px, 1%)\"})); c: calc((#{\"calc(1px)\"}))}\n", "a {\n  b: calc(1px + (min(1px, 1%)));\n  c: calc((calc(1px)));\n}\n");
    try expectCompilesTo("$p: calc((#{a} - 1px) / 2); a {b: calc(1px - #{$p} * 2); c: calc(#{$p} * 2); d: calc(#{$p})}\n", "a {\n  b: calc(1px - calc((a - 1px) / 2) * 2);\n  c: calc(calc((a - 1px) / 2) * 2);\n  d: calc(calc((a - 1px) / 2));\n}\n");
    try expectCompilesTo("$h: 14px; $p: calc((#{$h} - #{16px} - #{-1px} * 2) / 2); a {b: calc(#{$h} - #{$p} * 2)}\n", "a {\n  b: calc(14px - calc((14px - 16px - -1px * 2) / 2) * 2);\n}\n");
    try expectCompilesTo("$x: calc(1px + 1%); a {b: min(#{$x}, 1px); c: min(1px + #{$x}, 2px)}\n", "a {\n  b: min(calc(1px + 1%), 1px);\n  c: min(1px + calc(1px + 1%), 2px);\n}\n");
    try expectCompilesTo("@use \"sass:string\"; $c: calc(1px + #{a}); a {b: \"x #{$c}\"; c: string.length(\"#{$c}\"); d: x-#{$c}; e: string.length(x-#{$c}); f: string.length(#{$c}); h: string.index(\"#{$c}\", \"a\")}\n", "a {\n  b: \"x calc(1px + a)\";\n  c: 13;\n  d: x-calc(1px + a);\n  e: 15;\n  f: 13;\n  h: 2;\n}\n");
    try expectCompilesTo("@use \"sass:string\"; $c: calc(1px + 1%); a {e: string.length(x-#{$c}); g: string.slice(#{$c}, 2); h: string.to-upper-case(#{$c}); i: string.index(#{$c}, \"1\")}\n", "a {\n  e: 16;\n  g: alc(1px + 1%);\n  h: CALC(1PX + 1%);\n  i: 6;\n}\n");
    try expectCompilesTo("$c: calc(1px + #{a}); a {b: $c == calc(1px + #{a}); c: \"#{$c}\" == \"calc(1px + a)\"}\n", "a {\n  b: true;\n  c: true;\n}\n");
    try expectCompileErrorMessage("@error \"x #{calc(1px + #{a})}\";\n", "/tmp/in.scss", "\"x calc(1px + a)\"");
}

test "api: a single equals sign in a function call is an operator that writes both values" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: foo(a=b)}\n", "a {\n  b: foo(a=b);\n}\n");
    try expectCompilesTo("a {b: foo(a = b)}\n", "a {\n  b: foo(a=b);\n}\n");
    try expectCompilesTo("$x: 1; a {b: foo($x=3+1)}\n", "a {\n  b: foo(1=4);\n}\n");
    try expectCompilesTo("a {b: foo(a=b=c)}\n", "a {\n  b: foo(a=b=c);\n}\n");
    try expectCompilesTo("a {b: foo(a=b c)}\n", "a {\n  b: foo(a=b c);\n}\n");
    try expectCompilesTo("a {b: foo(a b=c)}\n", "a {\n  b: foo(a b=c);\n}\n");
    try expectCompilesTo("a {b: foo(1+1=2)}\n", "a {\n  b: foo(2=2);\n}\n");
    try expectCompilesTo("a {b: foo(a==b=c)}\n", "a {\n  b: foo(false=c);\n}\n");
    try expectCompilesTo("a {b: foo(a=b==c)}\n", "a {\n  b: foo(a=false);\n}\n");
    try expectCompilesTo("a {b: foo(a=b or c)}\n", "a {\n  b: foo(a=b);\n}\n");
    try expectCompilesTo("a {b: foo(not a=b)}\n", "a {\n  b: foo(false=b);\n}\n");
    try expectCompilesTo("a {b: foo(\"a\"=b)}\n", "a {\n  b: foo(\"a\"=b);\n}\n");
    try expectCompilesTo("a {b: foo(a=\"b c\")}\n", "a {\n  b: foo(a=\"b c\");\n}\n");
    try expectCompilesTo("a {b: foo(null=1)}\n", "a {\n  b: foo(=1);\n}\n");
    try expectCompilesTo("a {b: foo(a=null)}\n", "a {\n  b: foo(a=);\n}\n");
    try expectCompilesTo("a {b: foo((1, 2)=3)}\n", "a {\n  b: foo(1, 2=3);\n}\n");
    try expectCompilesTo("a {b: foo(1/2=2/4)}\n", "a {\n  b: foo(0.5=0.5);\n}\n");
    try expectCompilesTo("a {b: foo(a=[1,2])}\n", "a {\n  b: foo(a=[1, 2]);\n}\n");
    try expectCompilesTo("a {b: foo(a=b, c=d)}\n", "a {\n  b: foo(a=b, c=d);\n}\n");
    try expectCompilesTo("a {b: foo(a = b...)}\n", "a {\n  b: foo(a=b);\n}\n");
    try expectCompileErrorMessage("a {b: foo(a=(b: c))}\n", "/tmp/in.scss", "(b: c) isn't a valid CSS value.");
    try expectCompileErrorMessage("a {b: foo(a=())}\n", "/tmp/in.scss", "() isn't a valid CSS value.");
    try expectCompileErrorMessage("a {b: foo(a=)}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompilesTo("a {b: alpha(opacity=50)}\n", "a {\n  b: alpha(opacity=50);\n}\n");
    try expectCompilesTo("@use \"sass:string\"; a {b: string.length(foo(a = b)); c: string.quote(foo(a=1))}\n", "a {\n  b: 8;\n  c: \"foo(a=1)\";\n}\n");
    try expectCompilesTo("@function f($x) {@return $x} a {b: f(a=b); c: f(1=2)}\n", "a {\n  b: a=b;\n  c: 1=2;\n}\n");
    try expectCompilesTo("@mixin m($x) {a {b: $x}} @include m(foo(a=b));\n", "a {\n  b: foo(a=b);\n}\n");
    try expectCompilesTo("$a: foo(a=b); a {b: $a}\n", "a {\n  b: foo(a=b);\n}\n");
    try expectCompileErrorMessage("a {b: rgb(a=b)}\n", "/tmp/in.scss", "$channels: Expected red channel to be a number, was a=b.");
    try expectCompileErrorMessage("a {b: calc(a=b)}\n", "/tmp/in.scss", "This operation can't be used in a calculation.");
    try expectCompileErrorMessage("a {b: clamp(a=b, 1, 2)}\n", "/tmp/in.scss", "This operation can't be used in a calculation.");
    try expectCompileErrorMessage("a {b: min(a=b)}\n", "/tmp/in.scss", "a=b is not a number.");
    try expectCompileErrorMessage("a {b: min(1, 2=3)}\n", "/tmp/in.scss", "2=3 is not a number.");
    try expectCompileErrorMessage("a {b: abs(1=2)}\n", "/tmp/in.scss", "$number: 1=2 is not a number.");
    try expectCompileErrorMessage("a {b: round(1=2)}\n", "/tmp/in.scss", "$number: 1=2 is not a number.");
    try expectCompilesTo("@use \"sass:string\"; a {b: min(1, string.unquote(\"2=3\"))}\n", "a {\n  b: min(1, 2=3);\n}\n");
    try expectCompileErrorMessage("a {b: c=d}\n", "/tmp/in.scss", "expected \"=\".");
    try expectCompileErrorMessage("a {b: foo((a=b))}\n", "/tmp/in.scss", "expected \"=\".");
    try expectCompileErrorMessage("a {b: foo([a=b])}\n", "/tmp/in.scss", "expected \"=\".");
    try expectCompileErrorMessage("@mixin m($x) {a {b: $x}} @include m(a=b);\n", "/tmp/in.scss", "expected \"=\".");
    try expectCompileErrorMessage("@mixin m($x) {a {b: $x}} @include m($x: a=b);\n", "/tmp/in.scss", "expected \"=\".");
}

test "api: a rest argument of a plain CSS function is one value written as it is" {
    // Verified with the official CLI.
    try expectCompilesTo("$a: 1px 2px; a {b: foo($a...)}\n", "a {\n  b: foo(1px 2px);\n}\n");
    try expectCompilesTo("$a: 1px, 2px; a {b: foo($a...)}\n", "a {\n  b: foo(1px, 2px);\n}\n");
    try expectCompilesTo("$a: 1px 2px; a {b: foo(0, $a...)}\n", "a {\n  b: foo(0, 1px 2px);\n}\n");
    try expectCompilesTo("$a: (1px 2px), 3px; a {b: foo($a...)}\n", "a {\n  b: foo(1px 2px, 3px);\n}\n");
    try expectCompilesTo("$a: (1, 2), (3, 4); a {b: foo($a...)}\n", "a {\n  b: foo(1, 2, 3, 4);\n}\n");
    try expectCompilesTo("$a: (1, 2) (3, 4); a {b: foo($a...)}\n", "a {\n  b: foo(1, 2 3, 4);\n}\n");
    try expectCompilesTo("$a: [1px, 2px]; a {b: foo($a...)}\n", "a {\n  b: foo([1px, 2px]);\n}\n");
    try expectCompilesTo("$a: 1px; a {b: foo($a...)}\n", "a {\n  b: foo(1px);\n}\n");
    try expectCompilesTo("$a: null; a {b: foo($a...)}\n", "a {\n  b: foo();\n}\n");
    try expectCompilesTo("$a: \"x\" \"y\"; a {b: foo($a...)}\n", "a {\n  b: foo(\"x\" \"y\");\n}\n");
    try expectCompilesTo("$a: 1px/2px; a {b: foo($a...)}\n", "a {\n  b: foo(0.5);\n}\n");
    try expectCompilesTo("$a: 1/2 3; a {b: foo($a...)}\n", "a {\n  b: foo(1/2 3);\n}\n");
    try expectCompilesTo("$a: (1/2, 3); a {b: foo($a...)}\n", "a {\n  b: foo(0.5, 3);\n}\n");
    try expectCompilesTo("@use \"sass:list\"; $a: list.slash(1px, 2px); a {b: foo($a...)}\n", "a {\n  b: foo(1px / 2px);\n}\n");
    try expectCompilesTo("$a: (1,); a {b: foo($a...)}\n", "a {\n  b: foo(1);\n}\n");
    try expectCompilesTo("$a: 1 2; a {b: var($a...)}\n", "a {\n  b: var(1 2);\n}\n");
    try expectCompileErrorMessage("$a: (); a {b: foo($a...)}\n", "/tmp/in.scss", "() isn't a valid CSS value.");
    try expectCompileErrorMessage("$a: (a: 1); a {b: foo($a...)}\n", "/tmp/in.scss", "(a: 1) isn't a valid CSS value.");
    try expectCompileErrorMessage("$a: 1 2; $k: (); a {b: foo($a..., $k...)}\n", "/tmp/in.scss", "Plain CSS functions don't support keyword arguments.");
    try expectCompilesTo("@function f($a...) {@return foo($a...)} a {b: f(1 2); c: f(1, 2); d: f(1 2, 3)}\n", "a {\n  b: foo(1 2);\n  c: foo(1, 2);\n  d: foo(1 2, 3);\n}\n");
}

test "api: min(), max(), round() and abs() not in lower case are plain CSS functions when no calculation" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: ABS(5 % 2)}\n", "a {\n  b: ABS(1);\n}\n");
    try expectCompilesTo("a {b: MAX(1, 2 % 3)}\n", "a {\n  b: MAX(1, 2);\n}\n");
    try expectCompilesTo("a {b: Min(5 % 2, 1)}\n", "a {\n  b: Min(1, 1);\n}\n");
    try expectCompilesTo("a {b: ROUND(5 % 2)}\n", "a {\n  b: ROUND(1);\n}\n");
    try expectCompilesTo("a {b: MIN(1, \"a\")}\n", "a {\n  b: MIN(1, \"a\");\n}\n");
    try expectCompilesTo("a {b: MIN(1 == 1, 2)}\n", "a {\n  b: MIN(true, 2);\n}\n");
    try expectCompilesTo("$a: 1px 2px; a {b: MIN($a...)}\n", "a {\n  b: MIN(1px 2px);\n}\n");
    try expectCompileErrorMessage("a {b: MIN($x: 1)}\n", "/tmp/in.scss", "Plain CSS functions don't support keyword arguments.");
    try expectCompilesTo("a {b: MIN(1px, 2px)}\n", "a {\n  b: 1px;\n}\n");
    try expectCompileErrorMessage("a {b: MIN(1px 2px)}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompileErrorMessage("a {b: MAX(1px, 1px+1px)}\n", "/tmp/in.scss", "\"+\" and \"-\" must be surrounded by whitespace in calculations.");
    try expectCompilesTo("a {b: min(5 % 2, 1)}\n", "a {\n  b: 1;\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\"; @use \"sass:string\"; a {b: math.min(1, string.unquote(\"2\"))}\n", "/tmp/in.scss", "2 is not a number.");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: min(5 % 2, string.unquote(\"2x\"))}\n", "/tmp/in.scss", "2x is not a number.");
}

test "api: a dot right after a name starts a member, which a digit or an interpolated name cannot have" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: a#{b}.4}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: #{a}.4}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: a-.4}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompilesTo("a {b: a\\.4}\n", "a {\n  b: a\\.4;\n}\n");
    try expectCompilesTo("a {b: \"a\".4}\n", "a {\n  b: \"a\" 0.4;\n}\n");
    try expectCompilesTo("a {b: 1.4}\n", "a {\n  b: 1.4;\n}\n");
    try expectCompilesTo("a {b: a(.4)}\n", "a {\n  b: a(0.4);\n}\n");
    try expectCompileErrorMessage("a {b: -a.4}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("a {b: progid.4}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("@media (a.4) {a {b: c}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompilesTo("a {filter: progid:DXImageTransform.Microsoft.gradient(a.4)}\n", "a {\n  filter: progid:DXImageTransform.Microsoft.gradient(a.4);\n}\n");
    try expectCompilesTo("a {--x: a.4}\n", "a {\n  --x: a.4;\n}\n");
    try expectCompileErrorMessage("a {b: #{a.4}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("a {b: #{a}.b}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: a#{b}.c()}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: #{a}.$b}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: #{a}.5}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompilesTo("a {b: #{a} .5}\n", "a {\n  b: a 0.5;\n}\n");
    try expectCompileErrorMessage("a {b: calc(#{a}.5)}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: #{a}...}\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("a {b: foo(#{a}.5)}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: #{1}.5px}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: #{a}1.5}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: a#{b}c.4}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: #{a}b.c}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {width: #{1}.5em}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompilesTo(".a#{b}.c {d: e}\n", ".ab.c {\n  d: e;\n}\n");
    try expectCompilesTo("a {b: url(#{a}.png)}\n", "a {\n  b: url(a.png);\n}\n");
    try expectCompilesTo("a {b: \"#{a}.5\"}\n", "a {\n  b: \"a.5\";\n}\n");
    try expectCompileErrorMessage("a {b: #{a}-.5}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("@media (min-width: #{1}.5px) {a {b: c}}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: #{a}b.5}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompilesTo("a {b: #{a}-1}\n", "a {\n  b: a-1;\n}\n");
    try expectCompilesTo("a {b: #{a}+.5}\n", "a {\n  b: a0.5;\n}\n");
    try expectCompilesTo("a {b: #{a}1}\n", "a {\n  b: a1;\n}\n");
    try expectCompileErrorMessage("a {b: a#{b}-1.5}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: #{a}e.5}\n", "/tmp/in.scss", "Interpolation isn't allowed in namespaces.");
    try expectCompileErrorMessage("a {b: spacing.4}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("a {b: theme(a.4)}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("a {b: calc(1px + theme(spacing.4))}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompilesTo("a {b: url(a.4)}\n", "a {\n  b: url(a.4);\n}\n");
}

test "api: an identifier with a hyphen before a digit is one text in a calculation" {
    // Verified with the official CLI.
    try expectCompilesTo("a {d: calc(x-1)}\n", "a {\n  d: calc(x-1);\n}\n");
    try expectCompilesTo("a {d: calc(pi-1)}\n", "a {\n  d: calc(pi-1);\n}\n");
    try expectCompilesTo("a {d: calc(pix-1)}\n", "a {\n  d: calc(pix-1);\n}\n");
    try expectCompilesTo("a {d: calc(e-1x)}\n", "a {\n  d: calc(e-1x);\n}\n");
    try expectCompilesTo("a {d: min(e-1, 1)}\n", "a {\n  d: min(e-1, 1);\n}\n");
    try expectCompilesTo("a {d: calc(1 + e-1)}\n", "a {\n  d: calc(1 + e-1);\n}\n");
    try expectCompilesTo("a {d: calc(x-1 + 2px)}\n", "a {\n  d: calc(x-1 + 2px);\n}\n");
    try expectCompilesTo("a {d: calc(2 * x-1)}\n", "a {\n  d: calc(2 * x-1);\n}\n");
    try expectCompilesTo("a {d: calc((x-1))}\n", "a {\n  d: calc((x-1));\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; a {d: meta.type-of(calc(x-1))}\n", "a {\n  d: calculation;\n}\n");
    try expectCompilesTo("$a: calc(x-1); a {d: calc($a + 1)}\n", "a {\n  d: calc(x-1 + 1);\n}\n");
    try expectCompilesTo("a {d: calc(1px + x-1 + 2px)}\n", "a {\n  d: calc(1px + x-1 + 2px);\n}\n");
    try expectCompilesTo("a {d: calc(-x-1)}\n", "a {\n  d: calc(-x-1);\n}\n");
    try expectCompilesTo("a {d: calc(--x-1)}\n", "a {\n  d: calc(--x-1);\n}\n");
    try expectCompilesTo("a {d: calc(x-1-2)}\n", "a {\n  d: calc(x-1-2);\n}\n");
    try expectCompilesTo("a {d: calc(1 - x-1)}\n", "a {\n  d: calc(1 - x-1);\n}\n");
    try expectCompilesTo("a {b: calc(pi-1); c: calc(e-1)}\n", "a {\n  b: calc(pi-1);\n  c: calc(e-1);\n}\n");
    try expectCompilesTo("a {d: calc(NaN-1)}\n", "a {\n  d: calc(NaN-1);\n}\n");
    try expectCompilesTo("a {d: calc(infinity-1)}\n", "a {\n  d: calc(infinity-1);\n}\n");
    try expectCompilesTo("a {d: calc(pi - 1)}\n", "a {\n  d: 2.1415926536;\n}\n");
    try expectCompilesTo("a {d: calc(-infinity-1)}\n", "a {\n  d: calc(-infinity-1);\n}\n");
}

test "api: a calculation of one text is written in another by what the text holds" {
    // Verified with the official CLI.
    try expectCompilesTo("$a: calc(x); a {d: calc($a + 1); e: calc($a * 2)}\n", "a {\n  d: calc(x + 1);\n  e: calc(x * 2);\n}\n");
    try expectCompilesTo("$a: calc(var(--x)); a {d: calc($a + 1); e: calc($a * 2)}\n", "a {\n  d: calc((var(--x)) + 1);\n  e: calc((var(--x)) * 2);\n}\n");
    try expectCompilesTo("$a: calc(x_1); a {d: calc($a * 2)}\n", "a {\n  d: calc(x_1 * 2);\n}\n");
    try expectCompilesTo("$a: calc(foo(1)); a {d: calc($a * 2)}\n", "a {\n  d: calc(foo(1) * 2);\n}\n");
    try expectCompilesTo("$a: calc(env(x)); a {d: calc($a * 2)}\n", "a {\n  d: calc(env(x) * 2);\n}\n");
    try expectCompilesTo("$a: calc(1px + 1%); a {d: calc($a * 2)}\n", "a {\n  d: calc((1px + 1%) * 2);\n}\n");
    try expectCompilesTo("$a: calc(x-1); a {d: calc(calc($a) * 2)}\n", "a {\n  d: calc(x-1 * 2);\n}\n");
    try expectCompilesTo("a {d: calc(calc(x-1) * 2); e: calc(calc(x) * 2); f: calc(calc(var(--x)) * 2)}\n", "a {\n  d: calc(x-1 * 2);\n  e: calc(x * 2);\n  f: calc((var(--x)) * 2);\n}\n");
    try expectCompilesTo("$a: calc(foo(1, 2)); a {d: calc($a * 2)}\n", "a {\n  d: calc((foo(1, 2)) * 2);\n}\n");
    try expectCompilesTo("$a: calc(foo(1 2)); a {d: calc($a * 2)}\n", "a {\n  d: calc((foo(1 2)) * 2);\n}\n");
    try expectCompilesTo("$a: calc(foo(1/2)); a {d: calc($a * 2)}\n", "a {\n  d: calc((foo(1/2)) * 2);\n}\n");
    try expectCompilesTo("$a: calc(a b); a {d: calc($a * 2)}\n", "a {\n  d: calc((a b) * 2);\n}\n");
    try expectCompilesTo("$a: calc((x)); a {d: calc($a * 2)}\n", "a {\n  d: calc((x) * 2);\n}\n");
    try expectCompilesTo("$a: calc(env(x) + 1px); a {d: calc($a * 2); e: calc(1px + $a)}\n", "a {\n  d: calc((env(x) + 1px) * 2);\n  e: calc(1px + env(x) + 1px);\n}\n");
    try expectCompilesTo("$a: calc(env(x) * 2); a {d: calc($a * 2); e: calc(1px + $a)}\n", "a {\n  d: calc(env(x) * 2 * 2);\n  e: calc(1px + env(x) * 2);\n}\n");
    try expectCompilesTo("$a: calc(x / 2); a {e: calc(1px + $a); f: calc(1px - $a)}\n", "a {\n  e: calc(1px + x / 2);\n  f: calc(1px - x / 2);\n}\n");
    try expectCompilesTo("$a: calc(-x); a {e: calc(1px + $a)}\n", "a {\n  e: calc(1px + -x);\n}\n");
    try expectCompilesTo("$a: calc(var(--x) * 2); a {e: calc(1px + $a)}\n", "a {\n  e: calc(1px + var(--x) * 2);\n}\n");
    try expectCompilesTo("$a: calc(100%); a {e: calc(1px + $a)}\n", "a {\n  e: calc(1px + 100%);\n}\n");
    try expectCompilesTo("$a: calc(#{x}); a {e: calc(1px + $a)}\n", "a {\n  e: calc(1px + x);\n}\n");
}

test "api: the arguments of a function a calculation does not know are its own" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc(foo(1/2))}\n", "a {\n  b: calc(foo(1/2));\n}\n");
    try expectCompilesTo("a {b: calc(foo(4/2))}\n", "a {\n  b: calc(foo(4/2));\n}\n");
    try expectCompilesTo("a {b: calc(1 + foo(4/2))}\n", "a {\n  b: calc(1 + foo(4/2));\n}\n");
    try expectCompilesTo("a {b: calc(foo(1 2/3))}\n", "a {\n  b: calc(foo(1 2/3));\n}\n");
    try expectCompilesTo("a {b: calc(foo(4/2) + 1)}\n", "a {\n  b: calc(foo(4/2) + 1);\n}\n");
    try expectCompilesTo("a {b: foo(4/2)}\n", "a {\n  b: foo(4/2);\n}\n");
    try expectCompilesTo("a {b: calc(foo(1px/2px))}\n", "a {\n  b: calc(foo(1px/2px));\n}\n");
    try expectCompilesTo("a {b: calc(foo(1 + 2/3))}\n", "a {\n  b: calc(foo(1.6666666667));\n}\n");
    try expectCompilesTo("a {b: calc(foo((4/2)))}\n", "a {\n  b: calc(foo(2));\n}\n");
    try expectCompilesTo("$x: 4; a {b: calc(foo($x/2))}\n", "a {\n  b: calc(foo(2));\n}\n");
    try expectCompilesTo("a {b: calc(foo(bar(4/2)))}\n", "a {\n  b: calc(foo(bar(4/2)));\n}\n");
    try expectCompilesTo("a {b: calc(foo(4/2, 6/3))}\n", "a {\n  b: calc(foo(4/2, 6/3));\n}\n");
    try expectCompilesTo("a {b: calc(foo(4/2/1))}\n", "a {\n  b: calc(foo(4/2/1));\n}\n");
    try expectCompilesTo("a {b: calc(foo(1, 2/3 4))}\n", "a {\n  b: calc(foo(1, 2/3 4));\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}} @include m(calc(foo(1/2)));\n", "a {\n  b: calc(foo(1/2));\n}\n");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(calc(foo(1px + 1%)));\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("a {b: calc(foo(1px + 1%))}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompilesTo("a {b: calc(foo(4*2))}\n", "a {\n  b: calc(foo(8));\n}\n");
    try expectCompilesTo("a {b: calc(1px + foo(4/2 a))}\n", "a {\n  b: calc(1px + foo(4/2 a));\n}\n");
    try expectCompilesTo("a {b: calc(var(--x, 4/2))}\n", "a {\n  b: calc(var(--x, 4/2));\n}\n");
    try expectCompilesTo("a {b: min(foo(4/2), 1)}\n", "a {\n  b: min(foo(4/2), 1);\n}\n");
    try expectCompilesTo("a {b: clamp(1px, foo(4/2), 3px)}\n", "a {\n  b: clamp(1px, foo(4/2), 3px);\n}\n");
    try expectCompileErrorMessage("$v: calc(foo(1px + 1%)); a {b: $v}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@function f($v) {@return $v} a {b: f(calc(foo(1px + 1%)))}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(calc(foo(1px + 1%)));\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(foo(1px + 1%));\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(calc(1px + foo(1px + 1%)));\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(min(foo(1px + 1%), 1px));\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m((calc(foo(1px + 1%)), 1));\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
}

test "api: a sum that cannot be added up is kept only in a calculation" {
    // Verified with the official CLI.
    try expectCompilesTo("@mixin m($v) {a {b: $v}} @include m(foo(1px + 2px));\n", "a {\n  b: foo(3px);\n}\n");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(foo(1px + 1%));\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(1px + 1%);\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(foo(1px + red));\n", "/tmp/in.scss", "Undefined operation \"1px + red\".");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(foo(1 % 0px + 1s));\n", "/tmp/in.scss", "calc(NaN * 1px) and 1s have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(foo(1px + 1%), 1);\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} $x: 1%; @include m(foo(1px + $x));\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@mixin m($v) {a {b: $v}} @include m(1px - 1%);\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompilesTo("@mixin m($v) {a {b: $v}} @include m(calc(1px + 1%));\n", "a {\n  b: calc(1px + 1%);\n}\n");
    try expectCompilesTo("@mixin m($v) {a {b: $v}} @include m(calc(1px - 1%) );\n", "a {\n  b: calc(1px - 1%);\n}\n");
    try expectCompileErrorMessage("@mixin m($v: 1px + 1%) {a {b: $v}} @include m;\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("@function f($v: 1px - 1%) {@return $v} a {b: f()}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
}

test "api: a calculation is no string, whatever its text reads" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@use \"sass:meta\"; @use \"sass:string\"; a {b: meta.calc-args(string.unquote(\"calc(1px + 1%)\"))}\n", "/tmp/in.scss", "$calc: calc(1px + 1%) is not a calculation.");
    try expectCompileErrorMessage("@use \"sass:meta\"; @use \"sass:string\"; a {b: meta.calc-name(string.unquote(\"calc(1px + 1%)\"))}\n", "/tmp/in.scss", "$calc: calc(1px + 1%) is not a calculation.");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.type-of(calc(1px + 1%) == calc(1px + 1%)); c: calc(1px + 1%) == calc(1px + 1%); d: calc(1px + 1%) == \"calc(1px + 1%)\"}\n", "a {\n  b: bool;\n  c: true;\n  d: false;\n}\n");
    try expectCompilesTo("@use \"sass:string\"; a {b: calc(1px + 1%) == string.unquote(\"calc(1px + 1%)\")}\n", "a {\n  b: false;\n}\n");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.index(calc(1px + 1%), \"c\")}\n", "/tmp/in.scss", "$string: calc(1px + 1%) is not a string.");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.length(calc(1px + 1%))}\n", "/tmp/in.scss", "$string: calc(1px + 1%) is not a string.");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.quote(calc(1px + 1%))}\n", "/tmp/in.scss", "$string: calc(1px + 1%) is not a string.");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.to-upper-case(calc(1px + 1%))}\n", "/tmp/in.scss", "$string: calc(1px + 1%) is not a string.");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.unquote(calc(1px + 1%))}\n", "/tmp/in.scss", "$string: calc(1px + 1%) is not a string.");
    try expectCompilesTo("@use \"sass:meta\"; $c: calc(1px + 1%); a {b: meta.calc-name($c); c: meta.calc-args($c)}\n", "a {\n  b: \"calc\";\n  c: 1px + 1%;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; @function f() {@return calc(1px + 1%)} a {b: meta.calc-args(f())}\n", "a {\n  b: 1px + 1%;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; @use \"sass:map\"; $m: (a: calc(1px + 1%)); a {b: meta.calc-args(map.get($m, a))}\n", "a {\n  b: 1px + 1%;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; @use \"sass:list\"; $l: calc(1px + 1%) 2; a {b: meta.calc-args(list.nth($l, 1))}\n", "a {\n  b: 1px + 1%;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; @each $c in (calc(1px + 1%), min(1px, 1%)) {a {b: meta.calc-name($c); c: meta.calc-args($c)}}\n", "a {\n  b: \"calc\";\n  c: 1px + 1%;\n}\n\na {\n  b: \"min\";\n  c: 1px, 1%;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.calc-args(min(1px, 1%)); c: meta.calc-args(clamp(1px, 1%, 2px)); d: meta.calc-args(max(1px, var(--x)))}\n", "a {\n  b: 1px, 1%;\n  c: 1px, 1%, 2px;\n  d: 1px, var(--x);\n}\n");
    try expectCompileErrorMessage("@use \"sass:meta\"; a {b: meta.calc-args(round(up, 1px, 1%)); c: meta.calc-args(abs(1%)); d: meta.calc-args(sqrt(var(--x))); e: meta.calc-args(hypot(1px, 1%))}\n", "/tmp/in.scss", "$calc: 1% is not a calculation.");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.calc-args(calc(var(--x))); c: meta.calc-args(calc(#{a} + 1px)); d: meta.calc-args(calc(1px + #{a}))}\n", "a {\n  b: var(--x);\n  c: a + 1px;\n  d: 1px + a;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.calc-args(sin(var(--x))); c: meta.calc-args(mod(1px, 1%)); d: meta.calc-args(pow(var(--x), 2)); e: meta.calc-args(calc-size(auto, size))}\n", "a {\n  b: var(--x);\n  c: 1px, 1%;\n  d: var(--x), 2;\n  e: auto, size;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; @mixin m($c) {a {b: meta.calc-args($c)}} @include m(calc(1px + 1%));\n", "a {\n  b: 1px + 1%;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; $c: calc(1px + 1%); $d: calc($c * 2); a {b: meta.calc-args($d); c: meta.calc-args(calc($c))}\n", "a {\n  b: (1px + 1%) * 2;\n  c: 1px + 1%;\n}\n");
    try expectCompileErrorMessage("@use \"sass:meta\"; $c: -calc(1px + 1%); a {b: meta.type-of($c)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompilesTo("@use \"sass:meta\"; $c: calc(1px + 1%); a {b: $c == calc(1px + 1%); c: ($c,) == (calc(1px + 1%),); d: index((1, $c), calc(1px + 1%))}\n", "a {\n  b: true;\n  c: true;\n  d: 2;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; @use \"sass:map\"; $m: (calc(1px + 1%): 1); a {b: map.get($m, calc(1px + 1%)); c: map.has-key($m, \"calc(1px + 1%)\")}\n", "a {\n  b: 1;\n  c: false;\n}\n");
    try expectCompileErrorMessage("@use \"sass:string\"; $c: min(1px, 1%); a {b: string.length($c)}\n", "/tmp/in.scss", "$string: min(1px, 1%) is not a string.");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.length(clamp(1px, 1%, 2px)); c: string.length(var(--x))}\n", "/tmp/in.scss", "$string: clamp(1px, 1%, 2px) is not a string.");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.length(calc(var(--x)))}\n", "/tmp/in.scss", "$string: calc(var(--x)) is not a string.");
    try expectCompilesTo("@use \"sass:string\"; a {b: string.length(-webkit-calc(1px + 1%))}\n", "a {\n  b: 22;\n}\n");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.length(calc(#{a}))}\n", "/tmp/in.scss", "$string: calc(a) is not a string.");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.length(MIN(1px, 1%))}\n", "/tmp/in.scss", "$string: min(1px, 1%) is not a string.");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.slice(round(1px, 1%), 1)}\n", "/tmp/in.scss", "$string: round(1px, 1%) is not a string.");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.type-of(calc(1px + 1%)); c: meta.inspect(calc(1px + 1%)); d: meta.type-of(min(var(--x), 1px))}\n", "a {\n  b: calculation;\n  c: calc(1px + 1%);\n  d: calculation;\n}\n");
    try expectCompileErrorMessage("$c: calc(1px + 1%); a {b: $c + 1; c: \"x\" + $c; d: $c + \"x\"}\n", "/tmp/in.scss", "Undefined operation \"calc(1px + 1%) + 1\".");
    try expectCompilesTo("$c: calc(1px + 1%); a {b: \"#{$c}\"; c: x#{$c}; d: $c, $c}\n", "a {\n  b: \"calc(1px + 1%)\";\n  c: xcalc(1px + 1%);\n  d: calc(1px + 1%), calc(1px + 1%);\n}\n");
    try expectCompileErrorMessage("@use \"sass:meta\"; $c: calc(1px + 1%); a {b: meta.calc-args(unquote(\"#{$c}\"))}\n", "/tmp/in.scss", "$calc: calc(1px + 1%) is not a calculation.");
}

test "api: a string in a calculation is written as it is" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:string\"; $s: string.unquote(\"a - b\"); a {b: calc(1px - $s); c: calc(var(--x) - $s)}\n", "a {\n  b: calc(1px - a - b);\n  c: calc(var(--x) - a - b);\n}\n");
    try expectCompilesTo("@use \"sass:string\"; $s: string.unquote(\"a - b\"); a {b: calc($s * 2); c: calc(2 / $s)}\n", "a {\n  b: calc(a - b * 2);\n  c: calc(2 / a - b);\n}\n");
    try expectCompilesTo("@use \"sass:string\"; $c: calc(1% + 1px); a {b: calc(1px - $c); c: calc($c * 2); d: calc(2 / $c)}\n", "a {\n  b: calc(1px - (1% + 1px));\n  c: calc((1% + 1px) * 2);\n  d: calc(2 / (1% + 1px));\n}\n");
    try expectCompilesTo("@use \"sass:string\"; @mixin m($v) {a {b: $v}} @include m(calc(1px - string.unquote(\"a - b\")));\n", "a {\n  b: calc(1px - a - b);\n}\n");
}

test "api: an operation a variable takes part in names its operands when it is undefined" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("$c: calc(1px + 1%); a {b: $c + 1}\n", "/tmp/in.scss", "Undefined operation \"calc(1px + 1%) + 1\".");
    try expectCompileErrorMessage("$c: 1px; a {b: $c + red}\n", "/tmp/in.scss", "Undefined operation \"1px + red\".");
    try expectCompileErrorMessage("$c: 1px; a {b: red + $c}\n", "/tmp/in.scss", "Undefined operation \"red + 1px\".");
    try expectCompileErrorMessage("$c: 1px; a {b: $c * red}\n", "/tmp/in.scss", "Undefined operation \"1px * red\".");
    try expectCompileErrorMessage("$c: 1px; a {b: 1px * $c * red}\n", "/tmp/in.scss", "Undefined operation \"calc(1px * 1px) * red\".");
    try expectCompileErrorMessage("a {$c: 1px; $d: red; b: $c + $d}\n", "/tmp/in.scss", "Undefined operation \"1px + red\".");
    try expectCompileErrorMessage("a {$c: 1px; $d: red; $e: $c - $d; b: $e}\n", "/tmp/in.scss", "Undefined operation \"1px - red\".");
    try expectCompileErrorMessage("a {$c: 1px; $d: red; $e: $c * $d; b: $e}\n", "/tmp/in.scss", "Undefined operation \"1px * red\".");
    try expectCompileErrorMessage("@for $i from 1 through 2 {$i: $i + red}\n", "/tmp/in.scss", "Undefined operation \"1 + red\".");
    try expectCompileErrorMessage("$c: 1px; a {b: $c >= red}\n", "/tmp/in.scss", "Undefined operation \"1px >= red\".");
    try expectCompilesTo("$c: 1px; a {b: $c >= 1}\n", "a {\n  b: true;\n}\n");
    try expectCompileErrorMessage("$c: calc(1px + 1%); a {b: $c * 2}\n", "/tmp/in.scss", "Undefined operation \"calc(1px + 1%) * 2\".");
    try expectCompileErrorMessage("a {$i: 1; $j: red; @if $i < $j {b: c}}\n", "/tmp/in.scss", "Undefined operation \"1 < red\".");
    try expectCompileErrorMessage("a {$i: 1; $j: red; @while $i < $j {$i: $i + 1}}\n", "/tmp/in.scss", "Undefined operation \"1 < red\".");
    try expectCompileErrorMessage("a {$i: 1; $j: red; @if $i > $j {b: c}}\n", "/tmp/in.scss", "Undefined operation \"1 > red\".");
    try expectCompileErrorMessage("a {$i: 1; $j: red; @if $i <= $j {b: c}}\n", "/tmp/in.scss", "Undefined operation \"1 <= red\".");
    try expectCompileErrorMessage("@function f($a, $b) {@if $a >= $b {@return 1} @return 2} a {b: f(1px, red)}\n", "/tmp/in.scss", "Undefined operation \"1px >= red\".");
    try expectCompileErrorMessage("@function f($a) {@return $a - 1} a {b: f(red)}\n", "/tmp/in.scss", "Undefined operation \"red - 1\".");
    try expectCompileErrorMessage("@function f($a) {@return 1 - $a} a {b: f(red)}\n", "/tmp/in.scss", "Undefined operation \"1 - red\".");
    try expectCompilesTo("@function f($a) {@return $a / red} a {b: f(1)}\n", "a {\n  b: 1/red;\n}\n");
    try expectCompileErrorMessage("@function f($a) {@return $a % red} a {b: f(1)}\n", "/tmp/in.scss", "Undefined operation \"1 % red\".");
    try expectCompileErrorMessage("@function f($a) {@return -$a} a {b: f((a: b))}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("@function f($a) {@return $a + 1} a {b: f((a: b))}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("@function f($a) {@return $a < 1} a {b: f(red)}\n", "/tmp/in.scss", "Undefined operation \"red < 1\".");
    try expectCompileErrorMessage("a {$i: 1px; $j: 1s; @if $i < $j {b: c}}\n", "/tmp/in.scss", "1px and 1s have incompatible units.");
    try expectCompileErrorMessage("$c: 1px; a {b: $c >= 1s}\n", "/tmp/in.scss", "1px and 1s have incompatible units.");
    try expectCompileErrorMessage("a {$i: 1px; $j: 1s; $k: $i + $j; b: $k}\n", "/tmp/in.scss", "1px and 1s have incompatible units.");
}

test "api: a message writes a number in full and a division as it was written" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("$a: 1/3; $m: (a: $a); a {b: $m}\n", "/tmp/in.scss", "(a: 0.3333333333333333) isn't a valid CSS value.");
    try expectCompileErrorMessage("$a: 1/3; @error $a;\n", "/tmp/in.scss", "0.3333333333333333");
    try expectCompileErrorMessage("$a: 1/3; a {b: $a * 1px == red; c: $a + red}\n", "/tmp/in.scss", "Undefined operation \"0.3333333333333333 + red\".");
    try expectCompileErrorMessage("$a: 1/3; a {b: -(1: $a)}\n", "/tmp/in.scss", "(1: 0.3333333333333333) isn't a valid CSS value.");
    try expectCompileErrorMessage("$a: 1/3; a {b: if($a, red, blue) + $a + blue}\n", "/tmp/in.scss", "Undefined operation \"red + 0.3333333333333333\".");
    try expectCompileErrorMessage("$a: 1/3; a {b: rgb($a * 1px, 0, 0)}\n", "/tmp/in.scss", "$red: Expected 0.3333333333333333px to have unit \"%\" or no units.");
    try expectCompileErrorMessage("$a: 100000000000000000000 / 3; a {b: $a + red}\n", "/tmp/in.scss", "Undefined operation \"33333333333333330000.0 + red\".");
    try expectCompileErrorMessage("@function f() {@return (a: b)} a {b: 1/2/f()}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("a {b: (x: [1/2, 3], y: 4/5)}\n", "/tmp/in.scss", "(x: [1/2, 3], y: 0.8) isn't a valid CSS value.");
    try expectCompileErrorMessage("a {b: calc(1% + 1 / 3 * 1px * 1px)}\n", "/tmp/in.scss", "Number calc(0.3333333333333333px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: calc(1/3 * 1px + 1s)}\n", "/tmp/in.scss", "0.3333333333333333px and 1s are incompatible.");
    try expectCompileErrorMessage("a {b: calc(1/3 + 1px)}\n", "/tmp/in.scss", "0.3333333333333333 and 1px are incompatible.");
    try expectCompileErrorMessage("$a: 1/3; $b: $a; @error $b;\n", "/tmp/in.scss", "0.3333333333333333");
    try expectCompilesTo("a {$a: 1/3; @warn $a;}\n", "");
    try expectCompileErrorMessage("$a: 1/3 2; @error $a;\n", "/tmp/in.scss", "(1/3 2)");
    try expectCompilesTo("$a: 1/3; a {b: $a}\n", "a {\n  b: 0.3333333333;\n}\n");
    try expectCompilesTo("$a: 1/2; a {font: $a}\n", "a {\n  font: 0.5;\n}\n");
    try expectCompilesTo("$a: 1px/2px; a {font: $a; b: $a * 2}\n", "a {\n  font: 0.5;\n  b: 1;\n}\n");
    try expectCompileErrorMessage("@error 1 2;\n", "/tmp/in.scss", "(1 2)");
    try expectCompileErrorMessage("@error (1 2);\n", "/tmp/in.scss", "(1 2)");
    try expectCompileErrorMessage("$a: 1 2; @error $a;\n", "/tmp/in.scss", "(1 2)");
    try expectCompileErrorMessage("@error 1, 2;\n", "/tmp/in.scss", "(1, 2)");
    try expectCompileErrorMessage("$a: 1/3 2; @error $a;\n", "/tmp/in.scss", "(1/3 2)");
    try expectCompileErrorMessage("@error 1/3 2;\n", "/tmp/in.scss", "(1/3 2)");
    try expectCompileErrorMessage("@error 0.123456789012;\n", "/tmp/in.scss", "0.123456789012");
    try expectCompileErrorMessage("$a: 0.123456789012; @error $a;\n", "/tmp/in.scss", "0.123456789012");
    try expectCompileErrorMessage("@error (a: 0.123456789012);\n", "/tmp/in.scss", "(a: 0.123456789012)");
    try expectCompileErrorMessage("@error [1/3];\n", "/tmp/in.scss", "[1/3]");
    try expectCompileErrorMessage("@error \"a\" 1;\n", "/tmp/in.scss", "(\"a\" 1)");
    try expectCompileErrorMessage("@error 1px/3px;\n", "/tmp/in.scss", "1px/3px");
    try expectCompileErrorMessage("@error [1/3];\n", "/tmp/in.scss", "[1/3]");
    try expectCompileErrorMessage("@error (a: b);\n", "/tmp/in.scss", "(a: b)");
    try expectCompileErrorMessage("@error red;\n", "/tmp/in.scss", "red");
    try expectCompileErrorMessage("@error 1px*1px;\n", "/tmp/in.scss", "calc(1px * 1px)");
    try expectCompileErrorMessage("@error calc(1px + 1%);\n", "/tmp/in.scss", "calc(1px + 1%)");
    try expectCompileErrorMessage("@error true;\n", "/tmp/in.scss", "true");
    try expectCompileErrorMessage("@error get-function(abs);\n", "/tmp/in.scss", "get-function(\"abs\")");
    try expectCompileErrorMessage("@error 1 (2 3);\n", "/tmp/in.scss", "(1 (2 3))");
    try expectCompileErrorMessage("@error 1px/3px 2;\n", "/tmp/in.scss", "(1px/3px 2)");
    try expectCompileErrorMessage("@error #{1 2};\n", "/tmp/in.scss", "1 2");
    try expectCompileErrorMessage("@error 1e30;\n", "/tmp/in.scss", "1000000000000000000000000000000");
    try expectCompileErrorMessage("@error -0.0;\n", "/tmp/in.scss", "-0");
    try expectCompileErrorMessage("$a: 1/3; a {b: rgb($a * 1px, 0, 0)}\n", "/tmp/in.scss", "$red: Expected 0.3333333333333333px to have unit \"%\" or no units.");
    try expectCompileErrorMessage("a {b: rgb(0.123456789012px, 0, 0)}\n", "/tmp/in.scss", "$red: Expected 0.123456789012px to have unit \"%\" or no units.");
    try expectCompileErrorMessage("@function f() {@return (a: b)} a {b: 1/2/f()}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("@function f() {@return (a: b)} a {b: 1/f()}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("@function f() {@return (a: b)} a {b: f()/1}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("@function f() {@return ()} a {b: 1/f()}\n", "/tmp/in.scss", "() isn't a valid CSS value.");
    try expectCompileErrorMessage("@function f() {@return (a: b)} $x: 1/f(); a {b: 1}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("@function f() {@return (a: b)} a {b: x/f()}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("@function f() {@return (a: b)} a {b: (1/f()) 2}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("@use \"sass:meta\"; @function f() {@return (a: b)} a {b: meta.inspect(1/f())}\n", "/tmp/in.scss", "(a: b) isn't a valid CSS value.");
}

test "api: a number with more than one unit is no CSS number in a kept calculation" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: calc(1% + 1 / 3 * 1px * 1px)}\n", "/tmp/in.scss", "Number calc(0.3333333333333333px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: calc(1px*1px + 1%)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompilesTo("a {b: calc(1px*1px)}\n", "a {\n  b: calc(1px * 1px);\n}\n");
    try expectCompilesTo("a {b: calc(1px*1px + 1px*1px)}\n", "a {\n  b: calc(2px * 1px);\n}\n");
    try expectCompileErrorMessage("a {b: calc(1% + 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: calc(1px*1px + 1s)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: calc(var(--x) + 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: calc(1px/1s + 1%)}\n", "/tmp/in.scss", "Number calc(1px / 1s) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: calc((1px*1px) + 1%)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: calc(var(--x) - 1px/1s)}\n", "/tmp/in.scss", "Number calc(1px / 1s) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: calc(1px*1px - var(--x))}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompilesTo("a {b: calc(var(--x) * 1px*1px)}\n", "a {\n  b: calc(var(--x) * 1px * 1px);\n}\n");
    try expectCompileErrorMessage("a {$v: 1px; b: calc(var(--x) + $v*$v)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: min(var(--x), 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: calc(#{x} + 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: min(var(--x), 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompilesTo("a {b: min(1px*1px, 2px*1px)}\n", "a {\n  b: calc(1px * 1px);\n}\n");
    try expectCompileErrorMessage("a {b: max(1%, 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: clamp(var(--x), 1px*1px, 2px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompilesTo("a {b: round(var(--x), 1px*1px)}\n", "a {\n  b: round(var(--x), 1px * 1px);\n}\n");
    try expectCompilesTo("a {b: abs(1px*1px)}\n", "a {\n  b: calc(1px * 1px);\n}\n");
    try expectCompileErrorMessage("a {b: min(var(--x), 1px/1s)}\n", "/tmp/in.scss", "Number calc(1px / 1s) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {$v: 1px*1px; b: min(var(--x), $v)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: mod(var(--x), 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: rem(var(--x), 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: hypot(var(--x), 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {b: atan2(var(--x), 1px*1px)}\n", "/tmp/in.scss", "Number calc(1px * 1px) isn't compatible with CSS calculations.");
    try expectCompilesTo("a {b: pow(var(--x), 1px*1px)}\n", "a {\n  b: pow(var(--x), 1px * 1px);\n}\n");
    try expectCompileErrorMessage("a {b: sqrt(1px*1px)}\n", "/tmp/in.scss", "Expected calc(1px * 1px) to have no units.");
    try expectCompilesTo("a {b: sign(1px*1px)}\n", "a {\n  b: calc(1px * 1px);\n}\n");
    try expectCompileErrorMessage("a {b: sin(1px*1px)}\n", "/tmp/in.scss", "$number: Expected calc(1px * 1px) to have an angle unit (deg, grad, rad, turn).");
    try expectCompilesTo("a {b: round(up, var(--x), 1px*1px)}\n", "a {\n  b: round(up, var(--x), 1px * 1px);\n}\n");
    try expectCompilesTo("a {b: calc-size(auto, 1px*1px)}\n", "a {\n  b: calc-size(auto, 1px * 1px);\n}\n");
    try expectCompilesTo("a {b: calc-size(auto, 1px*1px)}\n", "a {\n  b: calc-size(auto, 1px * 1px);\n}\n");
    try expectCompilesTo("a {b: calc-size(auto, size * 2)}\n", "a {\n  b: calc-size(auto, size * 2);\n}\n");
    try expectCompilesTo("a {b: calc-size(auto, 1px/1s)}\n", "a {\n  b: calc-size(auto, 1px / 1s);\n}\n");
    try expectCompilesTo("a {b: calc-size(auto, 10px)}\n", "a {\n  b: calc-size(auto, 10px);\n}\n");
}

test "api: a number with compound units negated is text" {
    // Verified with the official CLI.
    try expectCompilesTo("$a: 1px*1px; a {b: -$a}\n", "a {\n  b: -calc(1px * 1px);\n}\n");
    try expectCompilesTo("@use \"sass:math\"; $a: 1px*2px; a {b: -$a}\n", "a {\n  b: -calc(2px * 1px);\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\"; $a: math.div(1, 2px); a {b: -$a * 2px}\n", "/tmp/in.scss", "Undefined operation \"-calc(0.5 / 1px) * 2px\".");
    try expectCompilesTo("@use \"sass:math\"; $a: math.div(1, 2px); a {b: -$a}\n", "a {\n  b: -calc(0.5 / 1px);\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\"; $a: math.div(1, 2px); a {b: math.abs(-$a)}\n", "/tmp/in.scss", "$number: -calc(0.5 / 1px) is not a number.");
    try expectCompilesTo("@use \"sass:math\"; @use \"sass:meta\"; $a: math.div(1, 2px); a {b: meta.type-of(-$a); c: -$a + 1}\n", "a {\n  b: string;\n  c: -calc(0.5 / 1px)1;\n}\n");
    try expectCompilesTo("$a: 1px*1px; a {b: +$a}\n", "a {\n  b: calc(1px * 1px);\n}\n");
    try expectCompilesTo("$a: 1px*1px; a {b: -$a + 1px}\n", "a {\n  b: -calc(1px * 1px)1px;\n}\n");
    try expectCompilesTo("@use \"sass:math\"; $a: math.div(1, 2px); a {b: -(-$a)}\n", "a {\n  b: --calc(0.5 / 1px);\n}\n");
    try expectCompilesTo("@use \"sass:math\"; $a: math.div(1, 2px); a {b: -$a == -$a}\n", "a {\n  b: true;\n}\n");
    try expectCompileErrorMessage("$a: 1px*1px; @error -$a;\n", "/tmp/in.scss", "-calc(1px * 1px)");
    try expectCompilesTo("$a: 1px; a {b: -$a}\n", "a {\n  b: -1px;\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: -math.div(1, 2px)}\n", "/tmp/in.scss", "There is no module with namespace \"-math\".");
}

test "api: a function of sass:math called by its namespace takes no string" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@use \"sass:math\"; $x: 0.5; $s: $x + a; a {b: math.unit($s)}\n", "/tmp/in.scss", "$number: 0.5a is not a number.");
    try expectCompileErrorMessage("@use \"sass:math\"; $x: 0.5; $s: $x + a; a {b: math.is-unitless($s)}\n", "/tmp/in.scss", "$number: 0.5a is not a number.");
    try expectCompileErrorMessage("@use \"sass:math\"; $x: 0.5; $s: $x + a; a {b: math.round($s)}\n", "/tmp/in.scss", "$number: 0.5a is not a number.");
    try expectCompileErrorMessage("@use \"sass:math\"; $x: 0.5; $s: $x + a; a {b: math.abs($s)}\n", "/tmp/in.scss", "$number: 0.5a is not a number.");
    try expectCompileErrorMessage("@use \"sass:math\"; $x: 0.5; $s: $x + a; a {b: math.hypot($s)}\n", "/tmp/in.scss", "0.5a is not a number.");
    try expectCompileErrorMessage("@use \"sass:math\"; $x: 0.5; $s: $x + a; a {b: math.compatible($s, 1)}\n", "/tmp/in.scss", "$number1: 0.5a is not a number.");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.unit(math.div(1,3) + a)}\n", "/tmp/in.scss", "$number: 0.3333333333a is not a number.");
}

test "api: a calculation divided is a string" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:meta\"; $a: calc(1px + 2%)/2; a {b: meta.type-of($a); c: length($a); d: $a}\n", "a {\n  b: string;\n  c: 1;\n  d: calc(1px + 2%)/2;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; $a: 2/calc(1px + 2%); a {b: meta.type-of($a); c: length($a); d: $a}\n", "a {\n  b: string;\n  c: 1;\n  d: 2/calc(1px + 2%);\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; $a: calc(1px + 2%)/calc(1px + 2%); a {b: meta.type-of($a); d: $a}\n", "a {\n  b: string;\n  d: calc(1px + 2%)/calc(1px + 2%);\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.type-of(calc(1px + 2%)/2); d: calc(1px + 2%)/2}\n", "a {\n  b: string;\n  d: calc(1px + 2%)/2;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; $a: min(1px, 2%)/2; a {b: meta.type-of($a); d: $a}\n", "a {\n  b: string;\n  d: min(1px, 2%)/2;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; $a: calc(1px + 2%) / 2; a {b: meta.type-of($a); d: $a}\n", "a {\n  b: string;\n  d: calc(1px + 2%)/2;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; $c: calc(1px + 2%); $a: $c/2; a {b: meta.type-of($a); d: $a}\n", "a {\n  b: string;\n  d: calc(1px + 2%)/2;\n}\n");
    try expectCompilesTo("a {b: calc(1)/2; c: calc(1px)/2px}\n", "a {\n  b: 1/2;\n  c: 1px/2px;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; a {b: meta.type-of(calc(1)/2)}\n", "a {\n  b: number;\n}\n");
    try expectCompilesTo("a {font: calc(1px + 2%)/2 x}\n", "a {\n  font: calc(1px + 2%)/2 x;\n}\n");
    try expectCompilesTo("$a: 1/calc(2px + 2%); a {b: -$a}\n", "a {\n  b: -1/calc(2px + 2%);\n}\n");
    try expectCompilesTo("$a: calc(1px + 2%)/2 + 1; a {b: $a}\n", "a {\n  b: calc(1px + 2%)/21;\n}\n");
    try expectCompilesTo("a {b: calc(1px + 1%)/2 + 1}\n", "a {\n  b: calc(1px + 1%)/21;\n}\n");
    try expectCompileErrorMessage("$c: calc(1px + 1%); a {b: $c + 1}\n", "/tmp/in.scss", "Undefined operation \"calc(1px + 1%) + 1\".");
    try expectCompileErrorMessage("a {b: calc(1px + 1%) - 1}\n", "/tmp/in.scss", "Undefined operation \"calc(1px + 1%) - 1\".");
    try expectCompilesTo("@use \"sass:string\"; a {b: string.unquote(\"calc(1px + 1%)\") + 1}\n", "a {\n  b: calc(1px + 1%)1;\n}\n");
    try expectCompilesTo("a {b: #{calc(1px + 1%)} + 1}\n", "a {\n  b: calc(1px + 1%)1;\n}\n");
    try expectCompileErrorMessage("a {b: -calc(1px + 1%)}\n", "/tmp/in.scss", "1px and 1% have incompatible units.");
    try expectCompileErrorMessage("$c: calc(1px + 1%); a {b: -$c}\n", "/tmp/in.scss", "Undefined operation \"-calc(1px + 1%)\".");
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: -string.unquote(\"calc(1px + 1%)\")}\n", "/tmp/in.scss", "There is no module with namespace \"-string\".");
    try expectCompilesTo("a {b: -min(1px, var(--x))}\n", "a {\n  b: -min(1px, var(--x));\n}\n");
    try expectCompilesTo("a {b: -#{calc(1px + 1%)}}\n", "a {\n  b: -calc(1px + 1%);\n}\n");
}

test "api: a calculation keeps the calc() in the arguments of a function it does not know" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: calc(var(--x,))}\n", "a {\n  b: calc(var(--x, ));\n}\n");
    try expectCompilesTo("a {b: calc(var(--x, ))}\n", "a {\n  b: calc(var(--x, ));\n}\n");
    try expectCompilesTo("a {b: calc(var(--x,  ) + 1)}\n", "a {\n  b: calc(var(--x, ) + 1);\n}\n");
    try expectCompilesTo("a {b: calc(var(--x, calc(1px + 1%)))}\n", "a {\n  b: calc(var(--x, calc(1px + 1%)));\n}\n");
    try expectCompilesTo("a {b: var(--x,)}\n", "a {\n  b: var(--x, );\n}\n");
    try expectCompilesTo("a {b: var(--x, )}\n", "a {\n  b: var(--x, );\n}\n");
    try expectCompilesTo("a {b: min(var(--x,), 1px)}\n", "a {\n  b: min(var(--x, ), 1px);\n}\n");
    try expectCompilesTo("a {b: calc(var(--x,1px))}\n", "a {\n  b: calc(var(--x, 1px));\n}\n");
    try expectCompilesTo("a {b: calc(var(--x, 1px + 2px))}\n", "a {\n  b: calc(var(--x, 3px));\n}\n");
    try expectCompilesTo("a {b: calc(var(--x, calc(1px)))}\n", "a {\n  b: calc(var(--x, 1px));\n}\n");
    try expectCompilesTo("a {b: calc(1px + var(--x, calc(2px * 3)))}\n", "a {\n  b: calc(1px + var(--x, 6px));\n}\n");
    try expectCompilesTo("a {b: calc(env(x, ))}\n", "a {\n  b: calc(env(x));\n}\n");
    try expectCompilesTo("a {b: min(var(--x, calc(1px + 1%)), 1px)}\n", "a {\n  b: min(var(--x, calc(1px + 1%)), 1px);\n}\n");
    try expectCompilesTo("a {b: calc(var(--x, calc(1px + var(--y))))}\n", "a {\n  b: calc(var(--x, calc(1px + var(--y))));\n}\n");
    try expectCompilesTo("a {b: calc(var(--x, min(1px, 1%)))}\n", "a {\n  b: calc(var(--x, min(1px, 1%)));\n}\n");
    try expectCompilesTo("a {b: calc(2 * var(--x, calc(1px + 1%)))}\n", "a {\n  b: calc(2 * var(--x, calc(1px + 1%)));\n}\n");
    try expectCompilesTo("a {b: calc(var(--x,) * 2)}\n", "a {\n  b: calc(var(--x, ) * 2);\n}\n");
    try expectCompilesTo("a {$e: null; b: calc(var(--x, $e))}\n", "a {\n  b: calc(var(--x, ));\n}\n");
    try expectCompilesTo("a {b: calc(foo(calc(1px + 1%)))}\n", "a {\n  b: calc(foo(calc(1px + 1%)));\n}\n");
    try expectCompilesTo("a {b: calc(1px + foo(calc(1px + 1%)))}\n", "a {\n  b: calc(1px + foo(calc(1px + 1%)));\n}\n");
    try expectCompilesTo("a {b: calc(var(--x) + calc(1px + 1%))}\n", "a {\n  b: calc(var(--x) + 1px + 1%);\n}\n");
    try expectCompilesTo("a {b: calc(var(--x, calc(1px + 1%)) + 1px)}\n", "a {\n  b: calc(var(--x, calc(1px + 1%)) + 1px);\n}\n");
    try expectCompilesTo("a {b: calc(env(x, calc(1px + 1%)))}\n", "a {\n  b: calc(env(x, calc(1px + 1%)));\n}\n");
    try expectCompilesTo("a {b: clamp(1px, var(--x, calc(1px + 1%)), 2px)}\n", "a {\n  b: clamp(1px, var(--x, calc(1px + 1%)), 2px);\n}\n");
    try expectCompilesTo("a {b: calc(foo(calc(1px + 1%)))}\n", "a {\n  b: calc(foo(calc(1px + 1%)));\n}\n");
    try expectCompilesTo("a {b: calc(foo(calc(1px)))}\n", "a {\n  b: calc(foo(1px));\n}\n");
    try expectCompilesTo("a {b: calc(foo(calc(1px * 2)))}\n", "a {\n  b: calc(foo(2px));\n}\n");
    try expectCompilesTo("a {b: calc(foo(1px, calc(1px + 1%)))}\n", "a {\n  b: calc(foo(1px, calc(1px + 1%)));\n}\n");
    try expectCompilesTo("a {b: foo(calc(1px + 1%))}\n", "a {\n  b: foo(calc(1px + 1%));\n}\n");
    try expectCompilesTo("a {b: calc(foo(min(1px, 1%)))}\n", "a {\n  b: calc(foo(min(1px, 1%)));\n}\n");
}

test "api: a style rule in @font-face nests under the selector around it, and its declarations stay in it" {
    // Verified with the official CLI.
    try expectCompilesTo("a {@font-face {& {y: z}}}\n", "@font-face {\n  a {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {@at-root (with: font-face) {x {y: z}}}}\n", "@font-face {\n  a x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {@at-root (with: rule) {x {y: z}}}}\n", "@font-face {}\na x {\n  y: z;\n}\n");
    try expectCompilesTo("a {@font-face {@at-root (without: font-face) {x {y: z}}}}\n", "@font-face {}\na x {\n  y: z;\n}\n");
    try expectCompilesTo("a {@font-face {@at-root (without: font-face) {y: z}}}\n", "@font-face {}\ny: z;\n");
    try expectCompilesTo("a {@font-face {@at-root x {y: z}}}\n", "@font-face {\n  a x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {font-family: x; @at-root (with: rule) {x {y: z}} src: y}}\n", "@font-face {\n  font-family: x;\n}\na x {\n  y: z;\n}\n@font-face {\n  src: y;\n}\n");
    try expectCompilesTo("a {@font-face {x {y: z}}}\n", "@font-face {\n  a x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("a {b: c; @font-face {@at-root (with: rule) {y: z}}}\n", "a {\n  b: c;\n}\n@font-face {}\ny: z;\n");
    try expectCompilesTo("a {@font-face {font-family: x; b {c: d}}}\n", "@font-face {\n  font-family: x;\n  a b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("@font-face {b {c: d}}\n", "@font-face {\n  b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {&.x {c: d}}}\n", "@font-face {\n  a.x {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {font-family: x}}\n", "@font-face {\n  font-family: x;\n}\n");
    try expectCompilesTo("a, b {@font-face {c {d: e}}}\n", "@font-face {\n  a c, b c {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {@media x {c {d: e}}}}\n", "@font-face {\n  @media x {\n    a c {\n      d: e;\n    }\n  }\n}\n");
    try expectCompilesTo("a {@page {x: y}}\n", "@page {\n  a {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("a {@page :first {x: y; b {c: d}}}\n", "@page :first {\n  a {\n    x: y;\n  }\n  a b {\n    c: d;\n  }\n}\n");
    try expectCompilesTo("a {@property --x {syntax: \"*\"}}\n", "@property --x {\n  a {\n    syntax: \"*\";\n  }\n}\n");
    try expectCompilesTo("a {@counter-style x {system: cyclic}}\n", "@counter-style x {\n  a {\n    system: cyclic;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {@at-root (with: media) {y {z: w}}}}\n", "@font-face {}\ny {\n  z: w;\n}\n");
    try expectCompilesTo("a {@font-face {@at-root y {z: w}}}\n", "@font-face {\n  a y {\n    z: w;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {@at-root {y {z: w}}}}\n", "@font-face {\n  a y {\n    z: w;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {@at-root & y {z: w}}}\n", "@font-face {\n  a y {\n    z: w;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {@at-root {&.y {z: w}}}}\n", "@font-face {\n  a.y {\n    z: w;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {@at-root (without: rule) {y {z: w}}}}\n", "@font-face {\n  a y {\n    z: w;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {@at-root (with: font-face) {y: z}}}\n", "@font-face {\n  y: z;\n}\n");
    try expectCompilesTo("@media x {a {@font-face {@at-root y {z: w}}}}\n", "@media x {\n  @font-face {\n    a y {\n      z: w;\n    }\n  }\n}\n");
    try expectCompilesTo("a {@font-face {b {@at-root y {z: w}}}}\n", "@font-face {\n  y {\n    z: w;\n  }\n}\n");
    try expectCompilesTo("a {@font-face {/* x */ b: c}}\n", "@font-face { /* x */\n  b: c;\n}\n");
    try expectCompilesTo("a {@font-face {b: c; /* x */ d {e: f}}}\n", "@font-face {\n  b: c; /* x */\n  a d {\n    e: f;\n  }\n}\n");
}

test "api: an @at-root query that leaves @keyframes writes its block outside it" {
    // Verified with the official CLI.
    try expectCompilesTo("@keyframes k {@at-root (without: keyframes) {x {y: z}}}\n", "@keyframes k {}\nx {\n  y: z;\n}\n");
    try expectCompilesTo("@keyframes k {from {@at-root (without: all) {x {y: z}}}}\n", "@keyframes k {}\nx {\n  y: z;\n}\n");
    try expectCompilesTo("@keyframes k {from {@at-root (without: keyframes) {x {y: z}}}}\n", "@keyframes k {}\nfrom {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompileErrorMessage("@keyframes k {from {@at-root (without: keyframes) {y: z}}}\n", "/tmp/in.scss", "Declarations may only be used within style rules.");
    try expectCompilesTo("@keyframes k {from {a: b; @at-root (without: keyframes) {x {y: z}}}}\n", "@keyframes k {\n  from {\n    a: b;\n  }\n}\nfrom {\n  x {\n    y: z;\n  }\n}\n");
    try expectCompilesTo("a {@keyframes k {from {@at-root (without: all) {x {y: z}}}}}\n", "@keyframes k {}\nx {\n  y: z;\n}\n");
    try expectCompilesTo("a {@keyframes k {from {@at-root (without: keyframes) {x {y: z}}}}}\n", "@keyframes k {}\nfrom {\n  a x {\n    y: z;\n  }\n}\n");
    try expectCompileErrorMessage("@keyframes k {from {@at-root x {y: z}}}\n", "/tmp/in.scss", "Style rules may not be used within keyframe blocks.");
    try expectCompilesTo("@media m {@keyframes k {from {@at-root (without: keyframes) {x {y: z}}}}}\n", "@media m {\n  @keyframes k {}\n  from {\n    x {\n      y: z;\n    }\n  }\n}\n");
    try expectCompilesTo("@keyframes k {from {@at-root (without: keyframes) {x {y: z} w {v: u}}}}\n", "@keyframes k {}\nfrom {\n  x {\n    y: z;\n  }\n  w {\n    v: u;\n  }\n}\n");
    try expectCompilesTo("@keyframes k {from {@at-root (without: keyframes) {x {y: z; &:hover {a: b}}}}}\n", "@keyframes k {}\nfrom {\n  x {\n    y: z;\n  }\n  x:hover {\n    a: b;\n  }\n}\n");
    try expectCompilesTo("@keyframes k {50% {@at-root (without: keyframes) {x {y: z}}}}\n", "@keyframes k {}\n50% {\n  x {\n    y: z;\n  }\n}\n");
}

test "api: a mixin declared in a style rule reads and sets the variables of that rule" {
    // Verified with the official CLI.
    try expectCompilesTo("a {$x: 1; @mixin m($y: $x) {@content($y)} @include m using ($z) {e: $z}}\n", "a {\n  e: 1;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {@content($x)} @include m using ($z) {e: $z}}\n", "a {\n  e: 1;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {$q: $x; @content($q)} @include m using ($z) {e: $z}}\n", "a {\n  e: 1;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {f: $x; @content(2)} @include m using ($z) {e: $z}}\n", "a {\n  f: 1;\n  e: 2;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {$x: 5; @content} @include m {e: $x}}\n", "a {\n  e: 5;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {@content} @include m {$x: 3} f: $x}\n", "a {\n  f: 3;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {$x: 2 !global; @content} @include m {e: $x}} b {c: $x}\n", "a {\n  e: 1;\n}\n\nb {\n  c: 2;\n}\n");
    try expectCompilesTo("$g: 0; a {$x: 1; @mixin m {@content($x, $g)} @include m using ($p, $q) {e: $p $q}}\n", "a {\n  e: 1 0;\n}\n");
    try expectCompilesTo("a {$x: 1; b {$y: 2; @mixin m {@content($x + $y)} @include m using ($z) {e: $z}}}\n", "a b {\n  e: 3;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {@content($x)} b {$w: 9; @include m using ($z) {e: $z $w}}}\n", "a b {\n  e: 1 9;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {$x: 5; @content} @include m {e: $x}}\n", "a {\n  e: 5;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {$x: 5} @include m; e: $x}\n", "a {\n  e: 5;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {b {$x: 5}} @include m; e: $x}\n", "a {\n  e: 5;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {@if true {$x: 5}} @include m; e: $x}\n", "a {\n  e: 5;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m($x: 2) {$x: 5} @include m; e: $x}\n", "a {\n  e: 1;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {$y: 5} @include m; e: $x}\n", "a {\n  e: 1;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {$x: $x + 1} @include m; @include m; e: $x}\n", "a {\n  e: 3;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {$x: 5} b {@include m; c: $x} e: $x}\n", "a b {\n  c: 5;\n}\na {\n  e: 5;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {$x: 5 !default} @include m; e: $x}\n", "a {\n  e: 1;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin n {$x: 7} @mixin m {@include n} @include m; e: $x}\n", "a {\n  e: 7;\n}\n");
    try expectCompilesTo("a {$x: 1; @mixin m {@each $x in 3 4 {} } @include m; e: $x}\n", "a {\n  e: 1;\n}\n");
}

test "api: a declaration needs a style rule only in @media and @supports" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@media m {x: y}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@media m {@supports (a: b) {x: y}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompilesTo("@media m {@layer l {x: y}}\n", "@media m {\n  @layer l {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@media m {@container c {x: y}}\n", "@media m {\n  @container c {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@media m {@scope (a) {x: y}}\n", "@media m {\n  @scope (a) {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@media m {@foo {x: y}}\n", "@media m {\n  @foo {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@foo {@media n {x: y}}\n", "@foo {\n  @media n {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@layer l {@media n {x: y}}\n", "@layer l {\n  @media n {\n    x: y;\n  }\n}\n");
    try expectCompileErrorMessage("@supports (a: b) {x: y}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompilesTo("@supports (a: b) {@foo {x: y}}\n", "@supports (a: b) {\n  @foo {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@media m {@font-face {@at-root (without: font-face) {@foo {x: y}}}}\n", "@media m {\n  @font-face {}\n  @foo {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@media m {@at-root (without: media) {@foo {x: y}}}\n", "@foo {\n  x: y;\n}\n");
}

test "api: an @media in another at-rule in an @media takes the outer query too" {
    // Verified with the official CLI.
    try expectCompilesTo("@media screen {@supports (a: b) {@media (min-width: 1px) {a {b: c}}}}\n", "@media screen {\n  @supports (a: b) {\n    @media screen and (min-width: 1px) {\n      a {\n        b: c;\n      }\n    }\n  }\n}\n");
    try expectCompilesTo("@media screen {@layer l {@media (min-width: 1px) {a {b: c}}}}\n", "@media screen {\n  @layer l {\n    @media screen and (min-width: 1px) {\n      a {\n        b: c;\n      }\n    }\n  }\n}\n");
    try expectCompilesTo("@media screen {@foo {@media (min-width: 1px) {a {b: c}}}}\n", "@media screen {\n  @foo {\n    @media screen and (min-width: 1px) {\n      a {\n        b: c;\n      }\n    }\n  }\n}\n");
    try expectCompilesTo("@media screen {@foo {a {@media (min-width: 1px) {b: c}}}}\n", "@media screen {\n  @foo {\n    @media screen and (min-width: 1px) {\n      a {\n        b: c;\n      }\n    }\n  }\n}\n");
    try expectCompilesTo("@media m {@foo {@media n {a {b: c}}}}\n", "@media m {\n  @foo {}\n}\n");
    try expectCompilesTo("@media m {@foo {@media n {x: y}}}\n", "@media m {\n  @foo {}\n}\n");
    try expectCompilesTo("@media screen {@foo {@bar {@media (min-width: 1px) {a {b: c}}}}}\n", "@media screen {\n  @foo {\n    @bar {\n      @media screen and (min-width: 1px) {\n        a {\n          b: c;\n        }\n      }\n    }\n  }\n}\n");
    try expectCompilesTo("@media screen {@foo {@media (min-width: 1px) {@media (max-width: 2px) {a {b: c}}}}}\n", "@media screen {\n  @foo {\n    @media screen and (min-width: 1px) and (max-width: 2px) {\n      a {\n        b: c;\n      }\n    }\n  }\n}\n");
    try expectCompilesTo("@media screen {@keyframes k {@media (min-width: 1px) {from {b: c}}}}\n", "@media screen {\n  @keyframes k {\n    @media screen and (min-width: 1px) {\n      from {\n        b: c;\n      }\n    }\n  }\n}\n");
    try expectCompilesTo("@media screen {a {@foo {@media (min-width: 1px) {b: c}}}}\n", "@media screen {\n  @foo {\n    @media screen and (min-width: 1px) {\n      a {\n        b: c;\n      }\n    }\n  }\n}\n");
}

test "api: a calculation keeps parentheses around text and writes one an operation holds in a math function in parentheses" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("$l: a b; a {b: calc(($l))}\n", "/tmp/in.scss", "Value (a b) can't be used in a calculation.");
    try expectCompilesTo("a {b: calc(1 + (foo(x) bar))}\n", "a {\n  b: calc(1 + (foo(x) bar));\n}\n");
    try expectCompileErrorMessage("a {b: calc((1px + 2px) 3px)}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompilesTo("a {b: calc(1px + (var(--a) var(--b)))}\n", "a {\n  b: calc(1px + (var(--a) var(--b)));\n}\n");
    try expectCompileErrorMessage("a {b: calc((1px 2px))}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompileErrorMessage("a {b: calc((1px) (2px))}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompileErrorMessage("a {b: calc((1px 2px) + 1)}\n", "/tmp/in.scss", "Missing math operator.");
    try expectCompilesTo("a {b: calc((1px foo))}\n", "a {\n  b: calc((1px foo));\n}\n");
    try expectCompilesTo("a {b: calc(1px (foo bar))}\n", "a {\n  b: calc(1px (foo bar));\n}\n");
    try expectCompilesTo("a {b: calc(calc(2px + 1%) * 2)}\n", "a {\n  b: calc((2px + 1%) * 2);\n}\n");
    try expectCompilesTo("a {b: calc((foo))}\n", "a {\n  b: calc((foo));\n}\n");
    try expectCompilesTo("a {b: calc((foo 1px))}\n", "a {\n  b: calc((foo 1px));\n}\n");
    try expectCompilesTo("a {b: calc((foo) 3px)}\n", "a {\n  b: calc((foo) 3px);\n}\n");
    try expectCompilesTo("a {b: calc(((foo bar)))}\n", "a {\n  b: calc(((foo bar)));\n}\n");
    try expectCompilesTo("a {b: calc((foo bar))}\n", "a {\n  b: calc((foo bar));\n}\n");
    try expectCompilesTo("a {b: calc((foo-bar))}\n", "a {\n  b: calc((foo-bar));\n}\n");
    try expectCompileErrorMessage("a {b: calc((foo, bar))}\n", "/tmp/in.scss", "This expression can't be used in a calculation.");
    try expectCompilesTo("a {b: calc((foo) (bar))}\n", "a {\n  b: calc((foo) (bar));\n}\n");
    try expectCompilesTo("a {b: calc((foo bar) * 2)}\n", "a {\n  b: calc((foo bar) * 2);\n}\n");
    try expectCompilesTo("a {b: calc((foo(x)))}\n", "a {\n  b: calc((foo(x)));\n}\n");
    try expectCompilesTo("a {b: calc((foo(x) bar))}\n", "a {\n  b: calc((foo(x) bar));\n}\n");
    try expectCompilesTo("a {b: calc((var(--x)))}\n", "a {\n  b: calc((var(--x)));\n}\n");
    try expectCompilesTo("a {b: calc((var(--x) bar))}\n", "a {\n  b: calc((var(--x) bar));\n}\n");
    try expectCompilesTo("a {b: calc((#{x} y))}\n", "a {\n  b: calc((x y));\n}\n");
    try expectCompilesTo("a {b: clamp(1px, 2 * calc(2px + 1%), 3px)}\n", "a {\n  b: clamp(1px, 2 * (2px + 1%), 3px);\n}\n");
    try expectCompilesTo("a {b: clamp(1px, calc(2px + 1%) * 2, 3px)}\n", "a {\n  b: clamp(1px, (2px + 1%) * 2, 3px);\n}\n");
    try expectCompilesTo("a {b: clamp(1px, calc(2px + 1%), 3px)}\n", "a {\n  b: clamp(1px, 2px + 1%, 3px);\n}\n");
    try expectCompilesTo("a {b: max(calc(2px + 1%) * 2, 1px)}\n", "a {\n  b: max((2px + 1%) * 2, 1px);\n}\n");
    try expectCompilesTo("a {b: min(1px, calc(2px + 1%) * 2)}\n", "a {\n  b: min(1px, (2px + 1%) * 2);\n}\n");
    try expectCompilesTo("a {b: min(1px, #{\"calc(1px)\"} * 2)}\n", "a {\n  b: min(1px, calc(1px) * 2);\n}\n");
    try expectCompilesTo("@use \"sass:string\"; a {b: min(1px, string.unquote(\"calc(1px + 1%) * 2\"))}\n", "a {\n  b: min(1px, calc(1px + 1%) * 2);\n}\n");
    try expectCompilesTo("a {b: min(1px, calc(1px + 1%) * 2 + 1px)}\n", "a {\n  b: min(1px, (1px + 1%) * 2 + 1px);\n}\n");
    try expectCompilesTo("a {b: min(var(--a), calc(1px + 1%))}\n", "a {\n  b: min(var(--a), 1px + 1%);\n}\n");
    try expectCompilesTo("$c: calc(1px + 1%); a {b: min(1px, $c * 2, $c)}\n", "a {\n  b: min(1px, (1px + 1%) * 2, 1px + 1%);\n}\n");
}

test "api: a declaration in an @media that cannot hold with the outer one is still an error" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@media m {@media n {x: y}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@media m {@media n {x: y; a {b: c}}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompilesTo("a {@media m {@media n {x: y}}}\n", "");
    try expectCompilesTo("@media m {@media n {a {b: c}}}\n", "");
    try expectCompilesTo("@media m {a {b: c} @media n {a {b: c}} d {e: f}}\n", "@media m {\n  a {\n    b: c;\n  }\n  d {\n    e: f;\n  }\n}\n");
    try expectCompilesTo("@media print {@media screen {a {b: c}}}\n", "");
}

test "api: math.div of non-numbers, legacy color amounts and hsl channel units" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:math\"; a {b: math.div(a, 2)}\n", "a {\n  b: a/2;\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.div(red, 2)}\n", "/tmp/in.scss", "Undefined operation \"red / 2\".");
    try expectCompilesTo("@use \"sass:math\"; a {b: math.div(null, 2)}\n", "a {\n  b: /2;\n}\n");
    try expectCompilesTo("@use \"sass:math\"; a {b: math.div(2, null)}\n", "a {\n  b: 2/;\n}\n");
    try expectCompilesTo("@use \"sass:math\"; a {b: math.div(\"a\", \"b\")}\n", "a {\n  b: \"a\"/\"b\";\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.div(red, blue)}\n", "/tmp/in.scss", "Undefined operation \"red / blue\".");
    try expectCompilesTo("@use \"sass:math\"; a {b: math.div(true, 1)}\n", "a {\n  b: true/1;\n}\n");
    try expectCompileErrorMessage("a {b: lighten(red, 200%)}\n", "/tmp/in.scss", "$amount: Expected 200% to be within 0% and 100%.");
    try expectCompileErrorMessage("a {b: lighten(red, -1px)}\n", "/tmp/in.scss", "$amount: Expected -1px to be within 0px and 100px.");
    try expectCompilesTo("a {b: lighten(red, 10px)}\n", "a {\n  b: #ff3333;\n}\n");
    try expectCompileErrorMessage("a {b: desaturate(red, 101)}\n", "/tmp/in.scss", "$amount: Expected 101 to be within 0 and 100.");
    try expectCompilesTo("a {b: hsl(10, 20, 30)}\n", "a {\n  b: hsl(10, 20%, 30%);\n}\n");
    try expectCompilesTo("a {b: hsl(10, 20px, 30%)}\n", "a {\n  b: hsl(10, 20%, 30%);\n}\n");
    try expectCompilesTo("a {b: hsl(10px, 20%, 30%)}\n", "a {\n  b: hsl(10, 20%, 30%);\n}\n");
    try expectCompilesTo("a {b: hsl(10px*1px, 20%, 30%)}\n", "a {\n  b: hsl(10, 20%, 30%);\n}\n");
    try expectCompilesTo("a {b: hsl(10, 20%*1px, 30%)}\n", "a {\n  b: hsl(10, 20%, 30%);\n}\n");
    try expectCompilesTo("a {b: hsl($hue: 10, $saturation: 20, $lightness: 30%)}\n", "a {\n  b: hsl(10, 20%, 30%);\n}\n");
    try expectCompilesTo("@use \"sass:color\"; a {b: color.adjust(red, $saturation: 10)}\n", "a {\n  b: hsl(0, 110%, 50%);\n}\n");
    try expectCompilesTo("@use \"sass:color\"; a {b: color.adjust(red, $hue: 10%)}\n", "a {\n  b: rgb(100%, 16.6666666667%, 0%);\n}\n");
    try expectCompilesTo("@use \"sass:color\"; a {b: color.change(red, $hue: 10px)}\n", "a {\n  b: rgb(100%, 16.6666666667%, 0%);\n}\n");
    try expectCompilesTo("@use \"sass:color\"; a {b: color.adjust(red, $alpha: 10%)}\n", "a {\n  b: red;\n}\n");
    try expectCompileErrorMessage("@use \"sass:color\"; a {b: color.adjust(lch(50% 10 10), $hue: 10px)}\n", "/tmp/in.scss", "$hue: Expected 10px to have an angle unit (deg, grad, rad, turn).");
    try expectCompilesTo("a {b: adjust-hue(red, 10px)}\n", "a {\n  b: rgb(100%, 16.6666666667%, 0%);\n}\n");
}

test "api: @-moz-document preludes and comments in at-rule preludes" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@media m {@-moz-document x {x: y}}\n", "/tmp/in.scss", "Invalid function name.");
    try expectCompileErrorMessage("@-moz-document foo(x) {a {b: c}}\n", "/tmp/in.scss", "Invalid function name.");
    try expectCompileErrorMessage("@-moz-document \"x\" {a {b: c}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("@-moz-document  {a {b: c}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("@-moz-document url(x) domain(y) {a {b: c}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("@-moz-document url(x), {a {b: c}}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("@-moz-document regexp(x) {a {b: c}}\n", "/tmp/in.scss", "Expected string.");
    try expectCompileErrorMessage("@-moz-document domain(a b) {a {b: c}}\n", "/tmp/in.scss", "Expected string.");
    try expectCompileErrorMessage("@-moz-document url-prefix(\"a\" b) {a {b: c}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@-moz-document u#{r}l(a) {a {b: c}}\n", "/tmp/in.scss", "Invalid function name.");
    try expectCompileErrorMessage("@-moz-document url (x) {a {b: c}}\n", "/tmp/in.scss", "expected \"(\".");
    try expectCompileErrorMessage("@-moz-document #{x}(a) {a {b: c}}\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompilesTo("@-moz-document url-prefix( ) {a {b: c}}\n", "@-moz-document url-prefix() {\n  a {\n    b: c;\n  }\n}\n");
    try expectCompilesTo("@-moz-document url(x)  ,  domain(y) {a {b: c}}\n", "@-moz-document url(x),  domain(y) {\n  a {\n    b: c;\n  }\n}\n");
    try expectCompilesTo("@-moz-document url(x),/* c */domain(y) {a {b: c}}\n", "@-moz-document url(x),/* c */domain(y) {\n  a {\n    b: c;\n  }\n}\n");
    try expectCompilesTo("@-moz-document url(x) /* c */ {a {b: c}}\n", "@-moz-document url(x) {\n  a {\n    b: c;\n  }\n}\n");
    try expectCompilesTo("@-moz-document url-prefix( a ) {a {b: c}}\n", "@-moz-document url-prefix(a) {\n  a {\n    b: c;\n  }\n}\n");
    try expectCompilesTo("@-moz-document url(#{\"a\"} ) {a {b: c}}\n", "@-moz-document url(a) {\n  a {\n    b: c;\n  }\n}\n");
    try expectCompilesTo("@if false {@-moz-document url(x) {a {b: c}}}\n", "");
    try expectCompilesTo("@foo a /* c */ b {@bar c /* d */ {x: y}}\n", "@foo a /* c */ b {\n  @bar c /* d */ {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@layer a /* c */ {a {x: y}}\n", "@layer a /* c */ {\n  a {\n    x: y;\n  }\n}\n");
}

test "api: a function condition whose `//` hides its parenthesis is an error" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@supports url(//x) {@c}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@supports foo(//x) {@c}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@supports url(http://x) {@c}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@supports (a) and url(//x) {@c}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@supports not foo(//x) {@c}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@supports (not url(//x)) {@c}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@supports ((a: b) and url(//x)) {@c}\n", "/tmp/in.scss", "expected \")\".");
}

test "api: @import supports() keywords are read in any case" {
    // Verified with the official CLI.
    try expectCompilesTo("@import \"a.css\" supports(NOT (a: b));\n", "@import \"a.css\" supports(not (a: b));\n");
    try expectCompilesTo("@import \"a.css\" supports((a: b)OR(c: d));\n", "@import \"a.css\" supports((a: b) or (c: d));\n");
    try expectCompilesTo("@import \"a.css\" supports(NOT(a: b)) NOT screen;\n", "@import \"a.css\" supports(not (a: b)) NOT screen;\n");
}

test "api: a media query's not modifier keeps its case" {
    // Verified with the official CLI: `not` before a condition in
    // parentheses and `and` are lower case, the modifier is as written.
    try expectCompilesTo("@media NOT ALL AND (a: b) {@c}\n", "@media NOT ALL and (a: b) {\n  @c;\n}\n");
    try expectCompilesTo("@media Not all {@c}\n", "@media Not all {\n  @c;\n}\n");
    try expectCompilesTo("@media NOT (a: b) {@c}\n", "@media not (a: b) {\n  @c;\n}\n");
}

test "api: an interpolated at-rule name is evaluated with a prelude after it" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: 1; @a#{$x} b {c: d}\n", "@a1 b {\n  c: d;\n}\n");
    try expectCompilesTo("@a#{1 + 1}b c;\n", "@a2b c;\n");
    try expectCompilesTo("@#{2} c {d: e}\n", "@2 c {\n  d: e;\n}\n");
    try expectCompilesTo("$x: 1; a {@b#{$x} c#{$x} {d: e}}\n", "@b1 c1 {\n  a {\n    d: e;\n  }\n}\n");
    try expectCompilesTo("@a#{progid:foo(a)} b {c: d}\n", "@aprogid:foo(a) b {\n  c: d;\n}\n");
    // Where no at-rule is allowed, the name is not evaluated.
    try expectCompileErrorMessage("a {b: {@a#{$x};}}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    // An undefined variable in the name is an error, not text.
    for ([_][]const u8{ "@a#{$x} b {c: d}\n", "@a#{$x};\n" }) |source| {
        if (compileSourceToCss(std.testing.allocator, source, "/tmp/in.scss", &.{}, .{})) |css| {
            std.testing.allocator.free(css);
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "api: progid is read wherever an expression is" {
    // Verified with the official CLI.
    try expectCompilesTo("@function f() {@return progid:foo(a)}\na {b: f()}\n", "a {\n  b: progid:foo(a);\n}\n");
    try expectCompilesTo("@each $i in progid:foo(a) {a {b: $i}}\n", "a {\n  b: progid:foo(a);\n}\n");
    try expectCompilesTo("@if progid:foo(a) {a {b: c}}\n", "a {\n  b: c;\n}\n");
    try expectCompilesTo("a {b: \"x#{progid:foo(a)}\"}\n", "a {\n  b: \"xprogid:foo(a)\";\n}\n");
    try expectCompilesTo("a#{progid:foo(a)} {b: c}\n", "aprogid:foo(a) {\n  b: c;\n}\n");
    try expectCompilesTo("a {#{progid:foo(a)}: c}\n", "a {\n  progid:foo(a): c;\n}\n");
    try expectCompilesTo("@a #{progid:foo(a)} {c: d}\n", "@a progid:foo(a) {\n  c: d;\n}\n");
}

test "api: a selector's interpolation is an expression" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("\"#{)}\"{a: b}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("a#{}{a: b}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompileErrorMessage("[a=\"#{1 +}\"]{a: b}\n", "/tmp/in.scss", "Expected expression.");
    try expectCompilesTo("$x: 1; a#{\"x#{$x + 1}\"} > .c-#{$x * 2} {a: b}\n", "ax2 > .c-2 {\n  a: b;\n}\n");
    // A comment in the interpolation may hold a brace.
    try expectCompilesTo("a#{1 /* } */ + 1} {b: c}\n", "a2 {\n  b: c;\n}\n");
    try expectCompilesTo("a#{1 // }\n + 1} {b: c}\n", "a2 {\n  b: c;\n}\n");
    // A comment in the selector holds no interpolation, and a string no comment.
    try expectCompilesTo("a, // #{)}\nb {c: d}\n", "a,\nb {\n  c: d;\n}\n");
    try expectCompileErrorMessage("[a=\"/*\"] #{)} {c: d}\n", "/tmp/in.scss", "Expected expression.");
    // Nested URLs that do not close are each scanned once, not once per level.
    var unclosed: std.ArrayListUnmanaged(u8) = .empty;
    defer unclosed.deinit(std.testing.allocator);
    try unclosed.appendSlice(std.testing.allocator, "a#{");
    for (0..60) |_| try unclosed.appendSlice(std.testing.allocator, "url(#{");
    try unclosed.appendSlice(std.testing.allocator, "x // ");
    for (0..60) |_| try unclosed.appendSlice(std.testing.allocator, "})");
    try unclosed.appendSlice(std.testing.allocator, "} {b: c}\n");
    if (compileSourceToCss(std.testing.allocator, unclosed.items, "/tmp/in.scss", &.{}, .{})) |css| {
        std.testing.allocator.free(css);
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "api: inconsistent indentation in the indented syntax" {
    try expectCompileErrorMessage("a\n    b: c\n d: e\n", "/tmp/in.sass", "Inconsistent indentation, expected 4 spaces.");
}

test "api: an at-rule name's interpolation is an expression" {
    try expectCompileErrorMessage("@a#{)} {b {c: d}}\n", "/tmp/in.scss", "Expected expression.");
}

test "api: a missing mixin argument comes before its content block" {
    try expectCompileErrorMessage("@mixin m($a) {@content}\na {@include m {b: $a}}\n", "/tmp/in.scss", "Missing argument $a.");
}

test "api: a Sass @import in control flow or a callable fails before anything runs" {
    try expectCompileErrorMessage("@if false {@import \"x\";}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompileErrorMessage("@mixin m {@import \"x\";}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompileErrorMessage("@function f() {@import \"x\"; @return 1;}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompilesTo("@if true {@import \"a.css\";}\n", "@import \"a.css\";\n");
}

test "api: an operation in parentheses in a calculation's space list keeps them" {
    try expectCompilesTo("a {b: calc((foo - 1px) (bar)); c: min((foo * 2) bar, 1px)}\n", "a {\n  b: calc((foo - 1px) (bar));\n  c: min((foo * 2) bar, 1px);\n}\n");
}

test "api: comments on one source line stay on one output line" {
    try expectCompilesTo("@foo; /* c */ /* d */\n", "@foo; /* c */ /* d */\n");
    try expectCompilesTo("@foo {/* c */}\n", "@foo { /* c */ }\n");
    try expectCompilesTo("a {/* c */ /* d */}\n", "a { /* c */ /* d */\n}\n");
    try expectCompilesTo("/* a */ /* b */\n", "/* a */ /* b */\n");
    try expectCompilesTo("@foo {@bar {} /* c */}\n", "@foo {\n  @bar {} /* c */\n}\n");
}

test "api: a declaration in a top-level at-rule is missing its brace at its end" {
    try expectCompileErrorMessage("@media m {x: y; a {b: c}}\n", "/tmp/in.scss", "expected \"{\".");
}

test "api: an interpolated quoted @import URL is loaded by its text" {
    try expectCompileErrorMessage("@import \"#{x}\";\n", "/tmp/in.scss", "This file is already being loaded.");
    try expectCompileErrorMessage("@if false {@import \"#{x}\";}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompilesTo("@import \"a#{1}.css\";\n", "@import \"a#{1}.css\";\n");
}

test "api: an unknown at-rule bubbled out of a style rule follows it without a blank line" {
    try expectCompilesTo("a {c {d: e} @foo {f {g: h}}}\n", "a c {\n  d: e;\n}\n@foo {\n  a f {\n    g: h;\n  }\n}\n");
}

test "api: a comment after a block that holds only a comment stays on its line" {
    try expectCompilesTo("@foo {@bar {/* c */} /* d */}\n", "@foo {\n  @bar { /* c */ } /* d */\n}\n");
}

test "api: an error found before the run comes after what runs before it" {
    try expectCompileErrorMessage("@debug 0;\nc {d: $nope}\n", "/tmp/in.scss", "Undefined variable.");
}

test "api: a selector an interpolation writes that is none points at the interpolation" {
    // Verified with the official CLI (1:6, 1:3).
    try expectCompileErrorStart(".x #{\"a)\"} {b: c}\n", 5);
    try expectCompileErrorStart("#{\"a{\"} {b: c}\n", 2);
    try expectCompileErrorMessage("#{\"a;\"} {b: c}\n", "/tmp/in.scss", "expected selector.");
}

test "api: if() in another case is the CSS if(), whose conditions are checked" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: IF(sass(true): 1; else: 2)}\n", "a {\n  b: 1;\n}\n");
    try expectCompileErrorMessage("a {b: IF(true, 1, 2)}\n", "/tmp/in.scss", "expected \"(\".");
    try expectCompileErrorMessage("a {b: if(foo: 1)}\n", "/tmp/in.scss", "expected \"(\".");
    try expectCompileErrorMessage("a {b: If(1 2)}\n", "/tmp/in.scss", "Expected identifier.");
}

test "api: @-moz-document reads escapes and comments in its functions" {
    // Verified with the official CLI.
    try expectCompilesTo("@-moz-document u\\72l(x) { a { x: y } }\n", "@-moz-document url(x) {\n  a {\n    x: y;\n  }\n}\n");
    try expectCompilesTo("@-moz-document url-prefix(#{1 /* } */}) { a { x: y } }\n", "@-moz-document url-prefix(1) {\n  a {\n    x: y;\n  }\n}\n");
    try expectCompileErrorMessage("@-moz-document \\", "/tmp/in.scss", "Invalid function name.");
    try expectCompileErrorMessage("@-moz-document \\\n", "/tmp/in.scss", "Expected escape sequence.");
}

test "api: a sum of a variable and a constant warns of no calculation" {
    // Verified with the official CLI: a fused sum's constant index is no flag.
    var src: std.ArrayListUnmanaged(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "a {");
    for (0..16) |i| try src.print(std.testing.allocator, "p{d}: {d};", .{ i, i });
    try src.appendSlice(std.testing.allocator, "$x: 1px; y: $x + 1}\n");
    const Counter = struct {
        fn sink(diag: *const Diagnostic, ctx: ?*anyopaque) void {
            const warnings: *usize = @ptrCast(@alignCast(ctx.?));
            if (diag.level != .err) warnings.* += 1;
        }
    };
    var warnings: usize = 0;
    const alloc = std.testing.allocator;
    const out = try compileSourceToCss(alloc, src.items, "/tmp/in.scss", &.{}, .{ .diagnostic_sink = Counter.sink, .diagnostic_ctx = &warnings });
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "y: 2px;") != null);
    try std.testing.expectEqual(@as(usize, 0), warnings);
}

test "api: a parse-time error after a statement that fails as it runs is the one reported" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: $u} @mixin m {@function f() {@return 1}}\n", "/tmp/in.scss", "Mixins may not contain function declarations.");
    try expectCompileErrorMessage("@debug x; @if true {@function f() {@return 1}}\n", "/tmp/in.scss", "Functions may not be declared in control directives.");
}

test "api: a function body holds no style rule and no at-rule that writes CSS" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@function f() {a {b: c}}\n", "/tmp/in.scss", "@function rules may not contain style rules.");
    try expectCompileErrorMessage("@function f() {@content}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompileErrorMessage("@function f() {@if true {@include m}}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
}

test "api: arguments are bound positionally first, and a rest parameter's keywords must be read" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@function f($a, $b) {@return $a} a {b: f($a: 1, 2)}\n", "/tmp/in.scss", "Positional arguments must come before keyword arguments.");
    try expectCompileErrorMessage("@mixin m($a, $b) {} a {@include m($a: 1, 2)}\n", "/tmp/in.scss", "Positional arguments must come before keyword arguments.");
    try expectCompileErrorMessage("@mixin m($a, $b...) {} a {@include m($a: 1, (2 3)...)}\n", "/tmp/in.scss", "Argument $a was passed both by position and by name.");
    try expectCompileErrorMessage("@mixin m($a...) {} a {@include m($x: 1, $y: 2)}\n", "/tmp/in.scss", "No parameters named $x or $y.");
    try expectCompilesTo("@use \"sass:meta\";\n@function f($a...) {$k: meta.keywords($a); @return 1}\na {b: f($x: 1)}\n", "a {\n  b: 1;\n}\n");
}

test "api: a rule where it may not be inside a statement that fails as it runs is reported" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a { b: $u; @if true { @function f() { @return 1 } } }\n", "/tmp/in.scss", "Functions may not be declared in control directives.");
    try expectCompileErrorMessage("@mixin m {b: $u; @mixin n {}}\n", "/tmp/in.scss", "Mixins may not contain mixin declarations.");
}

test "api: @include arguments in brackets or behind a namespace are no rest arguments" {
    // Verified with the official CLI.
    try expectCompilesTo("@mixin m($a) { a { x: $a } }\n@include m($a: [1,2]);\n", "a {\n  x: [1, 2];\n}\n");
    try expectCompilesTo("@use \"sass:math\";\n@mixin m($a, $b) { a { y: $b } }\n@include m(math.$pi, $b: 2);\n", "a {\n  y: 2;\n}\n");
}

test "api: @-moz-document reads line comments in interpolation and rejects escapes past Unicode" {
    // Verified with the official CLI.
    try expectCompilesTo("@-moz-document url-prefix(#{1 // }\n}) { a { x: y } }\n", "@-moz-document url-prefix(1) {\n  a {\n    x: y;\n  }\n}\n");
    try expectCompileErrorMessage("@-moz-document \\200075rl(x) { a { x: y } }\n", "/tmp/in.scss", "Invalid function name.");
}

test "a declaration that also reads as a selector reports why it is not a style rule" {
    try expectCompileErrorMessage("x { a:b) }\n", "/tmp/in.scss", "Unexpected \")\".");
    try expectCompileErrorMessage("x { a:b @c d }\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("x { a:b @c; }\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("x { a; }\n", "/tmp/in.scss", "expected \"{\".");
    try expectCompileErrorMessage("x { a: b) }\n", "/tmp/in.scss", "expected \";\".");
    try expectCompileErrorMessage("#{a})}\n", "/tmp/in.scss", "Unexpected \")\".");
}

test "an @at-root query left open reports what Sass expected" {
    try expectCompileErrorMessage("@media a {b {@at-root (with: a {x {y: z}}}}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("@media a {b {@at-root (with: {x {y: z}}}}\n", "/tmp/in.scss", "Expected expression.");
}

test "built-in results and calculation arguments keep their types" {
    try expectCompilesTo(
        "@use \"sass:string\"; @use \"sass:meta\"; $v: string.unquote(\"calc(1px + 1%)\"); a {b: string.length($v); c: meta.type-of($v)}\n",
        "a {\n  b: 14;\n  c: string;\n}\n",
    );
    try expectCompilesTo(
        "@use \"sass:meta\"; $a: meta.calc-args(min(1px, max(2px, 3%))); a {b: meta.calc-name(nth($a, 2))}\n",
        "a {\n  b: \"max\";\n}\n",
    );
}

test "an argument error shows a written division as written" {
    try expectCompileErrorMessage("@use \"sass:string\"; a {b: string.length([1/2])}\n", "/tmp/in.scss", "$string: [1/2] is not a string.");
}

test "a long unknown keyword name still fails the call" {
    try expectCompileErrorMessage("@use \"sass:selector\"; a {b: selector.nest(\"a\", $xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx: \"b\")}\n", "/tmp/in.scss", "No parameter named $xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.");
}

test "a long calculation sum compiles without hitting the nesting limit" {
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(std.testing.allocator);
    try want.appendSlice(std.testing.allocator, "a {\n  x: calc(1px");
    for (0..3000) |_| try want.appendSlice(std.testing.allocator, " + 1%");
    try want.appendSlice(std.testing.allocator, ");\n}\n");
    try expectCompilesTo("$l: 1px; @for $i from 1 through 3000 { $l: calc($l + 1%); } a { x: $l; }\n", want.items);
}

test "a calculation and a string with its text are different map keys" {
    try expectCompilesTo(
        "@use \"sass:map\"; a {b: map.has-key((min(1px, 1%): x), \"min(1px, 1%)\"); c: map.get(map.merge((min(1px, 1%): 1), (\"min(1px, 1%)\": 2)), min(1px, 1%))}\n",
        "a {\n  b: false;\n  c: 1;\n}\n",
    );
    // A map long enough to find duplicate keys by their bytes.
    try expectCompilesTo(
        "@use \"sass:list\"; a {b: list.length((min(1px, 1%): 1, \"min(1px, 1%)\": 2, k0: 0, k1: 1, k2: 2, k3: 3, k4: 4, k5: 5, k6: 6, k7: 7))}\n",
        "a {\n  b: 10;\n}\n",
    );
}

test "a quoted string divided keeps its escapes" {
    try expectCompilesTo("@function f($a) {@return $a / \"c\"}\na {b: f(\"a\\\\b\")}\n", "a {\n  b: \"a\\\\b\"/\"c\";\n}\n");
    try expectCompilesTo("@use \"sass:math\"; a {b: math.div(\"a\\\"b\", \"c\")}\n", "a {\n  b: 'a\"b'/\"c\";\n}\n");
}

test "a silent comment ends at a carriage return or form feed" {
    try expectCompilesTo("@-moz-document url-prefix() // x\r{a {b: c}}\n", "@-moz-document url-prefix() {\n  a {\n    b: c;\n  }\n}\n");
    try expectCompilesTo("a {@at-root (with: media// x\rrule) {b: c}}\n", "a {\n  b: c;\n}\n");
}

test "an interpolated selector reads silent comments" {
    try expectCompilesTo("#{\"a// x\\\\a  ;\"} {b: c}\n", "a {\n  b: c;\n}\n");
    // A brace in a comment is not where the block starts.
    try expectCompileErrorStart("a/* { */#{\";\"} {b: c}\n", 10);
    try expectCompileErrorStart("a// x {\n#{\";\"} {b: c}\n", 10);
}

test "an interpolated selector reads comments" {
    try expectCompilesTo("#{\"a/*;*/\"} {b: c}\n", "a {\n  b: c;\n}\n");
    try expectCompileErrorMessage("#{\"a/*\"} {b: c}\n", "/tmp/in.scss", "expected more input.");
    // A silent comment holds what follows it on its line.
    try expectCompilesTo("#{\"a// /*\"} {b: c}\n", "a {\n  b: c;\n}\n");
}

fn expectSourceMapMappings(source: []const u8, style: OutputStyle, want: []const u8) !void {
    const alloc = std.testing.allocator;
    var out = try compileSourceToCssWithSourceMap(alloc, source, "t.scss", &.{}, null, .{ .output_style = style });
    defer out.deinit(alloc);
    const key = "\"mappings\":\"";
    const at = (std.mem.indexOf(u8, out.source_map_json, key) orelse return error.TestUnexpectedResult) + key.len;
    const end = std.mem.indexOfScalarPos(u8, out.source_map_json, at, '"') orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(want, out.source_map_json[at..end]);
}

test "a source map points a value at where a variable got it and a reopened rule at the rule" {
    const source =
        \\$a: 1px;
        \\.x {
        \\  w: $a;
        \\  @media print { v: 2; }
        \\}
        \\
    ;
    try expectSourceMapMappings(source, .expanded, "AACA;EACE,GAFE;;AAGF;EAFF;IAEiB");
    try expectSourceMapMappings(source, .compressed, "AACA,GACE,EAFE,IAGF,aAFF,GAEiB");
}

test "a source map maps a comment at its line and counts columns in UTF-16 units" {
    const source = ".a {\n  /* c */\n  b: \"\xc3\xbc\" 1;\n}\n";
    try expectSourceMapMappings(source, .expanded, ";AAAA;AACE;EACA");
    try expectSourceMapMappings(source, .compressed, "CAAA,GAEE");
}

test "a source map follows an argument into a content block of another mixin" {
    const source =
        \\@mixin p {
        \\  &:x {
        \\    @content;
        \\  }
        \\}
        \\@mixin m($c) {
        \\  @include p {
        \\    a: $c;
        \\  }
        \\}
        \\$k: 1px;
        \\.n {
        \\  @include m($k);
        \\}
        \\
    ;
    try expectSourceMapMappings(source, .expanded, "AACE;EAME,GAGA");
    try expectSourceMapMappings(source, .compressed, "AACE,KAME,EAGA");
}

test "a source map points a value set by a global assignment in a mixin there" {
    const source =
        \\$g: null;
        \\@mixin set {
        \\  $g: 2px !global;
        \\}
        \\@include set;
        \\.y {
        \\  w: $g;
        \\  h: (1px + 2px);
        \\}
        \\
    ;
    try expectSourceMapMappings(source, .expanded, "AAKA;EACE,GAJI;EAKJ");
    try expectSourceMapMappings(source, .compressed, "AAKA,GACE,EAJI,IAKJ");
}

/// The deprecation codes a compilation warns of, in order, comma-separated.
fn expectDeprecationCodes(source: []const u8, want: []const u8) !void {
    const alloc = std.testing.allocator;
    var recorder: deprecation_mod.DeprecationRecorder = .{ .alloc = alloc };
    defer recorder.deinit();
    {
        const prev = deprecation_mod.swapActiveRecorder(&recorder);
        defer _ = deprecation_mod.swapActiveRecorder(prev);
        const out = compileSourceToCss(alloc, source, "", &.{}, .{ .quiet = true }) catch "";
        if (out.len > 0) alloc.free(out);
    }
    var codes: std.ArrayListUnmanaged(u8) = .empty;
    defer codes.deinit(alloc);
    for (recorder.items.items) |item| {
        if (codes.items.len > 0) try codes.append(alloc, ',');
        try codes.appendSlice(alloc, item.kind.kindName());
    }
    try std.testing.expectEqualStrings(want, codes.items);
}

test "api: selector syntax errors are reported where the official CLI reports them" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a[ {b: c}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorStart("a[ {b: c}\n", 3);
    try expectCompileErrorMessage("a:not(b {c: d}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompileErrorMessage("a[b {c: d}}\n", "/tmp/in.scss", "unmatched \"}\".");
    try expectCompileErrorMessage("% {b: c}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("$x: \"%1 b\";\nc a#{$x}d e {b: c}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("$x: \"a!b\";\n#{$x} {b: c}\n", "/tmp/in.scss", "expected selector.");
    try expectCompileErrorMessage("$x: \", a\";\n#{$x} {b: c}\n", "/tmp/in.scss", "expected selector.");
    try expectCompileErrorStart("$x: \" \";\n#{$x} {b: c}\n", 15);
    try expectCompileErrorStart("&-x {b: c}\n", 0);
    try expectCompileErrorStart("a, &-x {b: c}\n", 3);
    // A declaration value with a brace is no selector.
    try expectCompileErrorMessage("a {b: foo(a{b})}\n", "/tmp/in.scss", "expected \")\".");
    try expectCompilesTo("a, , b {c: d}\n", "a, b {\n  c: d;\n}\n");
}

test "api: a nested property is a selector where declarations are not allowed" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a: {b: c}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorStart("a: {b: c}\n", 2);
    try expectCompileErrorMessage("@media x { a: {b: c} }\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("--x: {a: b}\n", "/tmp/in.scss", "Expected identifier.");
    try expectCompileErrorMessage("{b: c}\n", "/tmp/in.scss", "expected end of rule.");
    try expectCompileErrorMessage("x { {b: c} }\n", "/tmp/in.scss", "expected end of rule.");
    try expectCompilesTo("@foo { a: {b: c} }\n", "@foo {\n  a-b: c;\n}\n");
    try expectCompilesTo("@mixin m { x { @content; } }\n@include m { a: {b: c} }\n", "x {\n  a-b: c;\n}\n");
    try expectCompilesTo("@function --a() { a: {b: c}; }\n", "@function --a() {\n  a-b: c;\n}\n");
    try expectCompilesTo("@function --a() { result: 1 + 2 }\n", "@function --a() {\n  result: 1 + 2 ;\n}\n");
}

test "api: selectors misusing combinators warn of bogus-combinators" {
    // Verified with the official CLI.
    try expectDeprecationCodes("a b c > {b: c}\n", "bogus-combinators");
    try expectDeprecationCodes("a + + b {b: c}\n", "bogus-combinators");
    try expectDeprecationCodes("> a {b: c}\n", "bogus-combinators");
    try expectDeprecationCodes("x, y { a > {e: f} }\n", "bogus-combinators,bogus-combinators");
    // Not when a style rule comes first, or the declaration is in an
    // at-rule or a later copy of the rule.
    try expectDeprecationCodes("a > { b {c: d} }\n", "");
    try expectDeprecationCodes("a > { b {c: d} e: f; }\n", "");
    try expectDeprecationCodes("a > { @media x { e: f; } }\n", "");
    try expectDeprecationCodes("x { > a {b: c} }\n", "");
}

test "api: selectors misusing combinators warn in functions and as extenders" {
    // Verified with the official CLI.
    const use = "@use \"sass:selector\";\n";
    try expectDeprecationCodes(use ++ "a {b: selector.unify(\"> .a\", \".b +\")}\n", "bogus-combinators,bogus-combinators");
    try expectDeprecationCodes(use ++ "a {b: selector.extend(\".a\", \".a\", \"> .b\")}\n", "bogus-combinators");
    try expectDeprecationCodes(use ++ "a {b: selector.replace(\".a\", \".a\", \".b:is(> .c)\")}\n", "bogus-combinators");
    try expectDeprecationCodes(use ++ "a {b: selector.is-superselector(\"a:has(> b)\", \"> c\")}\n", "bogus-combinators");
    try expectDeprecationCodes(use ++ "a {b: selector.nest(\"> .a\", \".b\"); c: selector.parse(\"> a\")}\n", "");
    try expectDeprecationCodes(".a {b: c}\n.q, > .d, .r + {@extend .a}\n", "bogus-combinators,bogus-combinators");
    // The same text twice is two warnings.
    try expectDeprecationCodes("> a {b: c}\n> a {b: c}\n", "bogus-combinators,bogus-combinators");
    try expectDeprecationCodes("%p, %q {b: c}\n> .d {@extend %p; @extend %q}\n", "bogus-combinators,bogus-combinators");
    try expectDeprecationCodes(":nth-child(2n of > a) {b: c}\n", "bogus-combinators");
    try expectDeprecationCodes(":has(> a), ::cue(> a) {b: c}\n", "");
}

test "api: selectors that misuse combinators extend nothing and are omitted" {
    // Verified with the official CLI.
    try expectCompilesTo(":host(> a), :is(:not(> a)), b {c: d}\n", "b {\n  c: d;\n}\n");
    try expectCompilesTo(".a {b: c}\n.q, .r + {@extend .a}\n", ".a, .q {\n  b: c;\n}\n");
    try expectCompilesTo(".a {b: c}\n.z {@extend .a}\n.k + ~ .l {m: n}\n", ".a, .z {\n  b: c;\n}\n");
    try expectCompilesTo(".a .b {c: d}\n> .e {@extend .b}\n", ".a .b, .a > .e {\n  c: d;\n}\n");
    try expectCompilesTo(".a > .b {c: d}\n> .e {@extend .b}\n", ".a > .b {\n  c: d;\n}\n");
    const use = "@use \"sass:selector\";\n";
    try expectCompilesTo(use ++ "a {b: selector.replace(\".a > .c .b\", \".b\", \"+ .d\")}\n", "a {\n  b: .a > .c + .d;\n}\n");
    try expectCompilesTo(use ++ "a {b: selector.unify(\"> .a\", \".c .b\")}\n", "a {\n  b: .c > .a.b;\n}\n");
    try expectCompileErrorMessage(use ++ "a {b: selector.replace(\".a\", \"> .a\", \".d\")}\n", "/tmp/in.scss", "Can't extend complex selector > .a.");
    try expectCompileErrorMessage(use ++ "a {b: selector.simple-selectors(\"a b\")}\n", "/tmp/in.scss", "$selector: expected selector.");
    try expectCompileErrorMessage(use ++ "a {b: selector.simple-selectors(\"> a\")}\n", "/tmp/in.scss", "$selector: Expected identifier.");
    try expectCompileErrorMessage(use ++ "a {b: selector.simple-selectors(\"&\")}\n", "/tmp/in.scss", "$selector: Parent selectors aren't allowed here.");
}

test "api: !global assignments that make a variable warn of new-global" {
    // Verified with the official CLI.
    try expectDeprecationCodes("$a: 1 !global;\n$a: 2 !global;\n", "new-global");
    try expectDeprecationCodes("a {$b: 1 !global; $b: 2 !global}\n", "new-global");
    try expectDeprecationCodes("$b: null;\na {$b: 1 !global}\n", "");
    try expectDeprecationCodes("@mixin m {$b: 1 !default !global}\n@include m;\n@include m;\n", "new-global");
    try expectDeprecationCodes("@if false {$b: 1}\na {$b: 1 !global}\n", "new-global");
}

test "api: what a rest argument gives a function" {
    // Verified with the official CLI.
    try expectCompilesTo("@function f($a...) {@return $a}\n$l: 1 2;\na {b: f(1, $l..., 9)}\n", "a {\n  b: 1 9 1 2;\n}\n");
    try expectCompilesTo("a {b: rgb(1/2 3 4...)}\n", "a {\n  b: rgb(0.1960784314%, 1.1764705882%, 1.568627451%);\n}\n");
    try expectCompilesTo("@use \"sass:color\";\na {b: color.red(rgb(1 2 3...))}\n", "a {\n  b: 1;\n}\n");
    try expectDeprecationCodes("@use \"sass:list\";\n@function f($a...) {@return list.nth($a, 1)}\na {b: f(1/2)}\n", "slash-div");
    try expectDeprecationCodes("@use \"sass:list\";\na {b: list.join(1/2 3/4...)}\n", "slash-div,slash-div");
    try expectDeprecationCodes("@mixin m($a...) {@content}\n@include m((\"1a\": 1, \"\": 2, a: 3)...);\n", "meta-escape");
}

test "api: names that mean something else in Dart Sass 3.0.0 warn of meta-escape" {
    // Verified with the official CLI.
    const use = "@use \"sass:meta\";\n@use \"sass:string\";\n";
    try expectDeprecationCodes(use ++ "a {b: meta.function-exists(\"1x\")}\n", "meta-escape");
    try expectDeprecationCodes(use ++ "a {b: meta.variable-exists(\"\")}\n", "meta-escape");
    try expectDeprecationCodes(use ++ "a {b: meta.mixin-exists(string.unquote(\"a b\"))}\n", "meta-escape");
    try expectDeprecationCodes(use ++ "a {b: meta.global-variable-exists(\"1\", \"2\")}\n", "meta-escape,meta-escape");
    // The module is looked for first.
    try expectDeprecationCodes(use ++ "a {b: meta.get-function(\"1\", $module: \"2\")}\n", "meta-escape");
    try expectDeprecationCodes(use ++ "a {b: meta.get-mixin(\"1\", \"2\")}\n", "meta-escape,meta-escape");
    try expectDeprecationCodes(use ++ "a {b: meta.function-exists(\"a_b\") meta.function-exists(--a) meta.function-exists(a\\.b)}\n", "");
    try expectDeprecationCodes("@use \"sass:meta\";\n@include meta.load-css(\"sass:math\", $with: (\"-a\": 1))\n", "with-private");
    try expectDeprecationCodes("@use \"sass:meta\";\n@include meta.load-css(\"sass:math\", $with: (\"1a\": 1, \"-a\": 1))\n", "meta-escape");
}

test "api: functions called by reference warn as they do when called by name" {
    // Verified with the official CLI.
    const use = "@use \"sass:meta\";\n";
    try expectDeprecationCodes(use ++ "a {b: meta.call(\"rgb\", 1, 2, 3)}\n", "call-string");
    try expectDeprecationCodes("a {b: call(\"rgb\", 1, 2, 3)}\n", "global-builtin,call-string");
}

test "api: color functions warn of color-opacity, color-module-compat and function-units" {
    // Verified with the official CLI.
    const use = "@use \"sass:color\";\n";
    try expectDeprecationCodes(use ++ "a {b: color.red(red)}\n", "color-functions");
    try expectDeprecationCodes(use ++ "a {b: color.alpha(red)}\n", "color-opacity");
    try expectDeprecationCodes(use ++ "a {b: color.alpha(a=b)}\n", "color-module-compat");
    try expectDeprecationCodes("a {b: alpha(a=b)}\n", "");
    try expectDeprecationCodes(use ++ "a {b: color.invert(0.5)}\n", "color-module-compat");
    try expectDeprecationCodes(use ++ "a {b: color.mix(red, blue, 50)}\n", "function-units");
    try expectCompilesTo(use ++ "a {b: color.invert(red, 50%, hsl)}\n", "a {\n  b: rgb(50%, 100%, 0%);\n}\n");
    try expectCompileErrorMessage(use ++ "a {b: color.change(red, $alpha: 50px)}\n", "/tmp/in.scss", "$alpha: Expected 50px to be within 0px and 1px.");
}

test "api: adjacent compound selectors warn of adjacent-compounds" {
    // Verified with the official CLI.
    try expectDeprecationCodes("[a]b {c: d}\n", "adjacent-compounds");
    try expectDeprecationCodes(".a|b {c: d}\n", "adjacent-compounds");
    try expectDeprecationCodes(":not([a]b) {c: d}\n", "adjacent-compounds");
    try expectDeprecationCodes("x {@extend [a]b !optional;}\n", "adjacent-compounds");
    try expectDeprecationCodes("@use \"sass:selector\";\na {b: selector.parse(\"[a]b\")}\n", "adjacent-compounds");
    try expectDeprecationCodes(".a* {b: c}\n", "");
    try expectDeprecationCodes("[a] b {c: d}\n", "");
}

test "api: module-only functions and sass:math members as the official CLI treats them" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: div(1, 2); c: split(\"a b\", \" \"); d: channel(red, \"red\")}\n", "a {\n  b: div(1, 2);\n  c: split(\"a b\", \" \");\n  d: channel(red, \"red\");\n}\n");
    try expectCompilesTo("a {b: ie_hex_str(red)}\n", "a {\n  b: #FFFF0000;\n}\n");
    try expectCompilesTo("@use \"sass:meta\";\na {b: meta.call(meta.get-function(\"alpha\"), c=d, e=f)}\n", "a {\n  b: alpha(c=d, e=f);\n}\n");
    try expectCompilesTo("@use \"sass:math\" as *;\n@use \"sass:meta\";\n@function f($n) {@return meta.variable-exists($n)}\na {b: f(pi)}\n", "a {\n  b: true;\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\" as *;\n@if true { $pi: 1 !global; }\n", "/tmp/in.scss", "Cannot modify built-in variable.");
    // Only a branch that runs sets it.
    try expectCompilesTo("@use \"sass:math\" as *;\n@use \"sass:meta\";\n@if not meta.global-variable-exists(\"pi\") { $pi: 3 !global; }\na {b: $pi}\n", "a {\n  b: 3.1415926536;\n}\n");
    try expectCompilesTo("@use \"sass:math\" as *;\n@use \"sass:meta\";\n@function f($n) {@return meta.variable-exists($n)}\na {b: f(\"PI\"); c: f(\"max_number\")}\n", "a {\n  b: false;\n  c: true;\n}\n");
    try expectCompilesTo("a {a: math-div(4, 2); b: str-split(\"a b\", \" \"); c: accepts-content(f)}\n", "a {\n  a: math-div(4, 2);\n  b: str-split(\"a b\", \" \");\n  c: accepts-content(f);\n}\n");
}

fn expectFilesCompileTo(files: []const [2][]const u8, entry: []const u8, want: []const u8) !void {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    for (files) |f| try writeApiTmpFileAll(&tmp_dir, f[0], f[1]);
    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);
    const css = try compileSourceToCss(alloc, entry, entry_path, &.{}, .{ .quiet = true });
    defer alloc.free(css);
    try std.testing.expectEqualStrings(want, css);
}

test "api: forwarded built-in modules list and find their members as the official CLI does" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_l.scss", "@forward \"sass:list\" as list-*;\n" }}, "@use \"sass:meta\";\n@use \"l\";\na {b: meta.inspect(map-keys(meta.module-functions(l))); c: meta.inspect(meta.get-function(\"list-slash\", $module: \"l\"))}\n", "a {\n  b: \"list-length\", \"list-nth\", \"list-set-nth\", \"list-join\", \"list-append\", \"list-zip\", \"list-index\", \"list-is-bracketed\", \"list-separator\", \"list-slash\";\n  c: get-function(\"slash\");\n}\n");
    try expectFilesCompileTo(&.{.{ "_m.scss", "@forward \"sass:meta\";\n" }}, "@use \"sass:meta\";\n@use \"m\";\na {b: length(meta.module-functions(m))}\n", "a {\n  b: 20;\n}\n");
    try expectFilesCompileTo(&.{.{ "_x.scss", "@forward \"sass:math\";\n" }}, "@import \"x\";\na {b: math-round(1.5)}\n", "a {\n  b: math-round(1.5);\n}\n");
    try expectFilesCompileTo(&.{.{ "_x.scss", "@use \"sass:math\" as *;\n" }}, "@import \"x\";\na {b: div(1, 2)}\n", "a {\n  b: div(1, 2);\n}\n");
    try expectCompileFails("@use \"sass:list\";\na {b: list.list-separator(a b)}\n", "/tmp/in.scss");
}

test "api: exists checks see only what top-level code has declared so far" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:meta\";\n@if not meta.mixin-exists(\"m\") { a { b: c } }\n@mixin m { x: y }\n", "a {\n  b: c;\n}\n");
    try expectCompilesTo("@use \"sass:meta\";\na {b: meta.function-exists(\"abs\")}\n@function abs($x) { @return $x }\n", "a {\n  b: true;\n}\n");
    try expectFilesCompileTo(&.{.{ "_dep.scss", "@mixin m { x: y }\n@function g() { @return 1 }\n" }}, "@use \"sass:meta\";\n@use \"dep\" as *;\na {b: meta.mixin-exists(\"m\"); c: meta.function-exists(\"g\")}\n@mixin m {}\n@function g() { @return 2 }\n", "a {\n  b: true;\n  c: true;\n}\n");
    try expectCompilesTo("@use \"sass:meta\";\n$x: meta.function-exists(\"f\");\n@function f() { @return 1 }\na {b: $x; c: meta.function-exists(\"f\")}\n", "a {\n  b: false;\n  c: true;\n}\n");
}

test "api: forwarded built-in conflicts fail even when the module shadows the name" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try writeApiTmpFileAll(&tmp_dir, "_cf.scss", "@forward \"sass:list\" show length;\n@forward \"sass:string\" show length;\n@function length($x) { @return 0 }\n");
    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);
    try expectCompileFails("@use \"cf\";\na {b: cf.length(1)}\n", entry_path);
}

test "api: top-level code calls a star-imported member until the local declaration runs" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_dep.scss", "@mixin m { x: y }\n@function g() { @return 1 }\n" }}, "@use \"dep\" as *;\na {@include m; c: g()}\n@mixin m { q: r }\n@function g() { @return 2 }\nb {@include m; c: g()}\n", "a {\n  x: y;\n  c: 1;\n}\n\nb {\n  q: r;\n  c: 2;\n}\n");
}

test "api: a callable sees a top-level declaration further on only once it has run" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_dep.scss", "@mixin m { x: y }\n@function g() { @return 1 }\n" }}, "@use \"dep\" as *;\n@mixin k { @include m; c: g(); .x-#{g()} { y: z } }\na {@include k}\n@mixin m { q: r }\n@function g() { @return 2 }\nb {@include k}\n", "a {\n  x: y;\n  c: 1;\n}\na .x-1 {\n  y: z;\n}\n\nb {\n  q: r;\n  c: 2;\n}\nb .x-2 {\n  y: z;\n}\n");
    try expectCompilesTo("@function k() { @return abs(-3) function-exists(\"f\") }\na {c: k()}\n@function abs($x) { @return 2 }\n@function f() { @return 1 }\nb {c: k()}\n", "a {\n  c: 3 false;\n}\n\nb {\n  c: 2 true;\n}\n");
    try expectCompileFails("@mixin k { @include m }\na {@include k}\n@mixin m { q: r }\n", "/tmp/in.scss");
    // Built-ins, dynamic names, declarations in a style rule, and variables
    // of any name.
    try expectCompilesTo("@use \"sass:math\" as *;\na {x: div(6, 3)}\n@function div($a, $b) { @return 99 }\nb {x: div(6, 3)}\n", "a {\n  x: 2;\n}\n\nb {\n  x: 99;\n}\n");
    try expectCompilesTo("a {x: abs(var(--x))}\n@function abs($x) { @return 99 }\n", "a {\n  x: abs(var(--x));\n}\n");
    try expectCompilesTo("@function k($n) { @return function-exists($n) mixin-exists(\"m\") }\na {c: k(\"f\"); @mixin m {}}\n@function f() { @return 1 }\n@mixin m {}\nb {c: k(\"f\")}\n", "a {\n  c: false false;\n}\n\nb {\n  c: true true;\n}\n");
    try expectCompilesTo("@function h($x: g()) { @return $x }\na {v: h()}\n@function g() { @return 2 }\nb {v: h()}\n", "a {\n  v: g();\n}\n\nb {\n  v: 2;\n}\n");
    try expectFilesCompileTo(&.{.{ "_sg.scss", "@function g() { @return 1 }\n" }}, "@use \"sg\" as *;\n@mixin emit($x) { v: $x }\n@mixin k { @include emit(g()) }\na {@include k}\n@function g() { @return 2 }\n", "a {\n  v: 1;\n}\n");
    try expectCompilesTo("a {v: f()}\n@function f() { @return 2 }\nb {v: f()}\n", "a {\n  v: f();\n}\n\nb {\n  v: 2;\n}\n");
    try expectCompilesTo("a {v: min(1px + 1%, 2px)}\n@function min($args...) { @return 99 }\n", "a {\n  v: min(1px + 1%, 2px);\n}\n");
    try expectCompileFails("a {@include m}\n@mixin m { x: y }\n", "/tmp/in.scss");
    try expectCompilesTo("@if false { a {@include m} }\n@mixin m { x: y }\nb {@include m}\n", "b {\n  x: y;\n}\n");
    try expectFilesCompileTo(&.{.{ "_dep.scss", "@function f() { @return 1 }\n" }}, "@import \"dep\";\n@function k($n) { @return function-exists($n) }\na {v: k(\"f\")}\n@function f() { @return 2 }\n", "a {\n  v: true;\n}\n");
    try expectCompilesTo("$-zsass-declared-function-g: 7;\n@function g() { @return 1 }\na {v: $-zsass-declared-function-g}\n", "a {\n  v: 7;\n}\n");
}

test "api: blank lines and rules around a module run in a nested import" {
    // Verified with the official CLI.
    try expectCompilesTo("p { @at-root { #a { x: y } @media print { b { c: d } } #e { f: g } } }\n", "#a {\n  x: y;\n}\n\n@media print {\n  b {\n    c: d;\n  }\n}\n#e {\n  f: g;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_m1.scss", "@import \"m2\";\n" }, .{ "_m2.scss", "@use \"up\";\n@mixin b { c: d }\n@include b;\n" }, .{ "_up.scss", "// empty\n" } }, ".a { @import \"m1\"; }\n", ".a {\n  c: d;\n}\n");
}

test "api: a module's own function shadows a forwarded built-in one" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_fd.scss", "@forward \"sass:math\";\n@function div($a, $b) { @return 0 }\n" }}, "@use \"sass:meta\";\n@use \"fd\";\na {b: fd.div(1, 2); c: fd.abs(-1); d: length(meta.module-functions(fd))}\n", "a {\n  b: 0;\n  c: 1;\n  d: 24;\n}\n");
}

test "api: a folded global exists call warns in a negated condition" {
    // Verified with the official CLI.
    try expectDeprecationCodes("@if not function-exists(\"abs\") { a { b: c } }\n", "global-builtin");
    try expectDeprecationCodes("a {b: if(sass(function-exists(\"abs\")): 1; else: 2)}\n", "global-builtin");
    // The branch that does not run is not resolved.
    try expectCompilesTo("@if not function-exists(\"abs\") { a { b: $undefined; } }\na {v: ok}\n", "a {\n  v: ok;\n}\n");
}

test "api: extend and keyframe selector errors" {
    // Verified with the official CLI.
    try expectCompileErrorStart("x {@extend a, b c !optional;}\n", 14);
    try expectCompileErrorStart("$t: \"a b\"; x {@extend c, #{$t};}\n", 27);
    try expectCompileErrorMessage("x {@extend a.b:hover;}\n", "/tmp/in.scss", "compound selectors may no longer be extended.\nConsider `@extend a, .b, :hover` instead.\nSee https://sass-lang.com/d/extend-compound for details.\n");
    try expectCompileErrorMessage("@keyframes k { [a] {c: d} }\n", "/tmp/in.scss", "Expected number.");
    try expectCompileErrorMessage("@keyframes k { -a {c: d} }\n", "/tmp/in.scss", "Expected \"to\" or \"from\".");
}

test "api: selector function errors in their argument's text" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@use \"sass:selector\";\na {b: selector.parse(\"a{\")}\n", "/tmp/in.scss", "$selector: expected selector.");
    try expectCompileErrorMessage("@use \"sass:selector\";\na {b: selector.parse(\"a[\")}\n", "/tmp/in.scss", "$selector: Expected identifier.");
    try expectCompileErrorMessage("@use \"sass:selector\";\na {b: selector.parse(\", a\")}\n", "/tmp/in.scss", "$selector: expected selector.");
}

test "api: folded global exists functions and feature-exists still warn" {
    // Verified with the official CLI.
    try expectDeprecationCodes("a {b: function-exists(a)}\n", "global-builtin");
    try expectDeprecationCodes("@mixin m {} a {b: mixin-exists(m)}\n", "global-builtin");
    try expectDeprecationCodes("@if variable-exists(y) {a {b: c}} @else if function-exists(g) {x {y: z}}\n", "global-builtin,global-builtin");
    try expectCompilesTo("@if variable-exists(y) {a {b: c}} @else {d {e: f}}\n", "d {\n  e: f;\n}\n");
    try expectDeprecationCodes("@use \"sass:meta\"; a {b: meta.feature-exists(at-error)}\n", "feature-exists");
    try expectDeprecationCodes("@use \"sass:meta\"; a {b: meta.feature-exists(null)}\n", "feature-exists");
}

test "api: selector and module arguments of the wrong type" {
    // Verified with the official CLI.
    const sel = " is not a valid selector: it must be a string,\na list of strings, or a list of lists of strings.";
    try expectCompileErrorMessage("@use \"sass:selector\"; a {b: selector.append((a: b))}\n", "/tmp/in.scss", "(a: b)" ++ sel);
    try expectCompileErrorMessage("@use \"sass:selector\"; a {b: selector.parse((a: b))}\n", "/tmp/in.scss", "$selector: (a: b)" ++ sel);
    try expectCompileErrorMessage("@use \"sass:selector\"; a {b: selector.simple-selectors((a: b))}\n", "/tmp/in.scss", "$selector: (a: b)" ++ sel);
    try expectCompileErrorMessage("@use \"sass:meta\"; a {b: meta.module-functions(null)}\n", "/tmp/in.scss", "$module: null is neither a string nor a module reference.");
    try expectCompileErrorMessage("@use \"sass:meta\"; a {b: meta.module-variables(null)}\n", "/tmp/in.scss", "$module: null is neither a string nor a module reference.");
    try expectCompilesTo("a {b: alpha(c=d, e=f, g=h)}\n", "a {\n  b: alpha(c=d, e=f, g=h);\n}\n");
}

test "api: argument checks of color, map, math, meta and legacy if functions" {
    // Verified with the official CLI.
    const p = "/tmp/in.scss";
    try expectCompileErrorMessage("a {b: rgba(red)}\n", p, "$channels: Expected red channel to be a number, was red.");
    try expectCompileErrorMessage("a {b: hsl(red)}\n", p, "$channels: Expected hue channel to be a number, was red.");
    try expectCompileErrorMessage("a {b: color(red)}\n", p, "$description: red is not a string.");
    try expectCompileErrorMessage("a {b: 1 - (a: b)}\n", p, "(a: b) isn't a valid CSS value.");
    try expectCompileErrorMessage("@use \"sass:map\"; a {b: map.merge(1, 2, 3)}\n", p, "$map1: 1 is not a map.");
    try expectCompileErrorMessage("@use \"sass:color\"; a {b: color.adjust(red, 1, 2)}\n", p, "Only one positional argument is allowed. All other arguments must be passed by name.");
    try expectCompileErrorMessage("@use \"sass:math\"; a {b: math.clamp(1, 2)}\n", p, "Missing argument $max.");
    try expectCompileErrorMessage("a {b: if(true, 1, 2, 3)}\n", p, "Only 3 arguments allowed, but 4 were passed.");
    try expectCompileErrorMessage("a {b: if(true, 1, 2, $x: 1)}\n", p, "No parameter named $x.");
    try expectCompileErrorMessage("@use \"sass:meta\"; a {b: meta.call()}\n", p, "Missing argument $function.");
    try expectCompileErrorMessage("a {b: grayscale(\"x\")}\n", p, "$color: \"x\" is not a color.");
    try expectCompileErrorMessage("a {b: alpha(1)}\n", p, "$color: 1 is not a color.");
    try expectCompileErrorMessage("@for $i from 1.5 through 3 {a {b: $i}}\n", p, "1.5 is not an int.");
}

test "api: module members are listed in the official CLI's order" {
    // Verified with the official CLI.
    try expectCompilesTo(
        "@use \"sass:meta\"; @use \"sass:list\";\na {b: meta.inspect(meta.module-functions(list))}\n",
        "a {\n  b: (\"length\": get-function(\"length\"), \"nth\": get-function(\"nth\"), \"set-nth\": get-function(\"set-nth\"), \"join\": get-function(\"join\"), \"append\": get-function(\"append\"), \"zip\": get-function(\"zip\"), \"index\": get-function(\"index\"), \"is-bracketed\": get-function(\"is-bracketed\"), \"separator\": get-function(\"separator\"), \"slash\": get-function(\"slash\"));\n}\n",
    );
    try expectCompilesTo(
        "@use \"sass:meta\"; @use \"sass:math\";\na {b: meta.inspect(map-keys(meta.module-variables(math)))}\n",
        "a {\n  b: \"e\", \"pi\", \"epsilon\", \"max-safe-integer\", \"min-safe-integer\", \"max-number\", \"min-number\";\n}\n",
    );
    try expectCompilesTo(
        "@use \"sass:meta\";\na {b: meta.inspect(meta.module-mixins(meta))}\n",
        "a {\n  b: (\"css\": get-mixin(\"css\"), \"load-css\": get-mixin(\"load-css\"), \"apply\": get-mixin(\"apply\"));\n}\n",
    );
}

test "api: a message writes a number within epsilon of an integer as the integer" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("a {b: 1.000000000001px + 1em}\n", "/tmp/in.scss", "1px and 1em have incompatible units.");
    try expectCompilesTo("@use \"sass:meta\";\na {b: meta.inspect(1e-13 1e-11 -0.0)}\n", "a {\n  b: 0 0.00000000001 -0;\n}\n");
}

test "api: sass:math variables through @forward, @use as * and @import" {
    // Verified with the official CLI.
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try writeApiTmpFileAll(&tmp_dir, "_w.scss",
        \\@function cc() {@return 1}
        \\@function bb() {@return 1}
    );
    try writeApiTmpFileAll(&tmp_dir, "_u.scss",
        \\@forward "w";
        \\@forward "sass:math" as m-*;
        \\@function zz() {@return 1}
        \\@function aa() {@return 1}
    );
    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);

    const cases = [_]struct { source: []const u8, want: []const u8 }{
        .{ .source = "@use \"u\"; a {b: u.$m-pi}\n", .want = "a {\n  b: 3.1415926536;\n}\n" },
        .{ .source = "@use \"u\" as *; a {b: $m-e}\n", .want = "a {\n  b: 2.7182818285;\n}\n" },
        .{ .source = "@import \"u\"; a {b: $m-pi}\n", .want = "a {\n  b: 3.1415926536;\n}\n" },
        .{ .source = "@use \"sass:math\" as *; a {b: $pi}\n", .want = "a {\n  b: 3.1415926536;\n}\n" },
        .{ .source = "@use \"sass:math\" as *; $pi: 1 !default; a {b: $pi}\n", .want = "a {\n  b: 3.1415926536;\n}\n" },
        .{ .source = "@use \"sass:meta\"; @use \"u\"; a {b: meta.global-variable-exists(m-pi, u)}\n", .want = "a {\n  b: true;\n}\n" },
        .{
            .source = "@use \"sass:meta\"; @use \"sass:map\"; @use \"u\"; a {b: map.keys(meta.module-functions(u))}\n",
            .want = "a {\n  b: \"cc\", \"bb\", \"m-abs\", \"m-acos\", \"m-asin\", \"m-atan\", \"m-atan2\", \"m-ceil\", \"m-clamp\", \"m-cos\", \"m-compatible\", \"m-floor\", \"m-hypot\", \"m-is-unitless\", \"m-log\", \"m-max\", \"m-min\", \"m-percentage\", \"m-pow\", \"m-random\", \"m-round\", \"m-sin\", \"m-sqrt\", \"m-tan\", \"m-unit\", \"m-div\", \"zz\", \"aa\";\n}\n",
        },
    };
    for (cases) |case| {
        const css = try compileSourceToCss(alloc, case.source, entry_path, &.{}, .{ .quiet = true });
        defer alloc.free(css);
        std.testing.expectEqualStrings(case.want, css) catch |err| {
            std.debug.print("source: {s}", .{case.source});
            return err;
        };
    }
    try expectCompileErrorMessage("@use \"sass:math\" as *; $pi: 1;\n", "/tmp/in.scss", "Cannot modify built-in variable.");
}

test "api: the legacy if() as a function value" {
    // Verified with the official CLI.
    try expectCompilesTo(
        "@use \"sass:meta\"; a {b: meta.call(meta.get-function(if), true, 1, 2); c: meta.call(meta.get-function(if), null, 1, 2); d: meta.inspect(meta.get-function(\"if\")); e: function-exists(if)}\n",
        "a {\n  b: 1;\n  c: 2;\n  d: get-function(\"if\");\n  e: true;\n}\n",
    );
    try expectCompileErrorMessage("@use \"sass:meta\"; a {b: meta.call(meta.get-function(if), true, 1)}\n", "/tmp/in.scss", "Missing argument $if-false.");
}

fn expectFilesCompileError(files: []const [2][]const u8, entry: []const u8, want: []const u8) !void {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    for (files) |f| try writeApiTmpFileAll(&tmp_dir, f[0], f[1]);
    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", alloc);
    defer alloc.free(tmp_path);
    const entry_path = try std.fs.path.join(alloc, &.{ tmp_path, "entry.scss" });
    defer alloc.free(entry_path);
    try expectCompileErrorMessage(entry, entry_path, want);
}

test "api: nested media queries merge as the official CLI does" {
    // Verified with the official CLI.
    try expectCompilesTo("@media all {@media all {a {p: q}}}\n", "@media all {\n  a {\n    p: q;\n  }\n}\n");
    try expectCompilesTo("@media all, print {@media all {a {p: q}}}\n", "@media all, print {\n  a {\n    p: q;\n  }\n}\n");
    try expectCompilesTo("@media not (b) {@media all {a {p: q}}}\n", "@media not (b) {\n  a {\n    p: q;\n  }\n}\n");
    try expectCompilesTo("@media print {@media not (b) {a {p: q}}}\n", "@media print and not (b) {\n  a {\n    p: q;\n  }\n}\n");
    try expectCompilesTo("@media (a) {@media not (b) {a {p: q}}}\n", "@media (a) and (not (b)) {\n  a {\n    p: q;\n  }\n}\n");
}

test "api: extending into a selector pseudo leaves out what is covered" {
    // Verified with the official CLI.
    try expectCompilesTo(":is(.c) {p: q}\n* {@extend .c}\n", ":is(*) {\n  p: q;\n}\n");
    try expectCompilesTo(":not(.c) {p: q}\n* {@extend .c}\n", ":not(*) {\n  p: q;\n}\n");
    try expectCompilesTo(".b.b {p: q}\nd.b {@extend .b}\n", ".b.b {\n  p: q;\n}\n");
    try expectCompilesTo("@use \"sass:selector\";\na {b: inspect(selector.unify(\"#i#j\", \"#j\")); c: selector.unify(\"#j#i e\", \"#j .c\")}\n", "a {\n  b: null;\n  c: #j#i e.c;\n}\n");
}

test "api: sign, round and calculations keep the official form" {
    // Verified with the official CLI.
    try expectCompilesTo("a {b: sign(2%); c: calc(1px + (-3vw + 2em)); d: round(-1px, 4in)}\n", "a {\n  b: sign(2%);\n  c: calc(1px + -3vw + 2em);\n  d: 0px;\n}\n");
    try expectCompilesTo("a {b: sign(1% - 1px); c: sqrt(1% - 1px); d: pow(1% - 1px, 2); e: log(2, 1% - 1px); f: atan2(1px, 1% - 1px); g: calc(sign(1% - 1px) * (1px + 2%)); h: sqrt(#{\"5 % 2\"})}\n", "a {\n  b: sign(1% - 1px);\n  c: sqrt(1% - 1px);\n  d: pow(1% - 1px, 2);\n  e: log(2, 1% - 1px);\n  f: atan2(1px, 1% - 1px);\n  g: calc(sign(1% - 1px) * (1px + 2%));\n  h: sqrt(5 % 2);\n}\n");
}

test "api: a variable belongs to the scope that sets it when it runs" {
    // Verified with the official CLI.
    try expectCompilesTo("@if true {@if false {a {p: $undefined}}}\nb {c: d}\n", "b {\n  c: d;\n}\n");
    try expectCompilesTo("$b: 1;\nr {$b: 42 !default; p: $b}\n@mixin m {$b: 43 !default; q: $b}\ns {@include m}\n", "r {\n  p: 1;\n}\n\ns {\n  q: 1;\n}\n");
    try expectCompilesTo("@if true {$b: 84; $b: 45 !global; a {p: $b}}\nb {p: $b}\n", "a {\n  p: 84;\n}\n\nb {\n  p: 45;\n}\n");
    try expectCompilesTo("@use \"sass:meta\";\n@mixin m {$a: 1 !global}\na {p: meta.variable-exists(\"a\")}\n", "a {\n  p: false;\n}\n");
    try expectCompilesTo("@each $b in 1 2 {@if $b == 2 {a {p: $a}} $a: 9}\n", "a {\n  p: 9;\n}\n");
    try expectCompilesTo("@use \"sass:meta\";\n@each $i in 1 2 {a {p: meta.variable-exists(\"g\")} $g: 9 !global}\n", "a {\n  p: false;\n}\n\na {\n  p: true;\n}\n");
    try expectCompileErrorMessage("@if true {$b0: 2}\n@mixin m {q: $a0}\no {p: $a0}\n", "/tmp/in.scss", "Undefined variable.");
}

test "api: a default assignment uses the value known when it runs" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: true;\n$x: false !default;\n$x: false !default;\n@if $x == true {a {p: x}} @else {a {p: y}}\n", "a {\n  p: x;\n}\n");
    try expectCompilesTo("$x: null;\n$x: 2 !default;\n$x: 3 !default;\n@if $x == 2 {a {p: x}} @else {a {p: $x}}\n", "a {\n  p: x;\n}\n");
    try expectCompilesTo("@mixin m {$z: 5 !global}\n$z: 1;\n@include m;\n$z: 2 !default;\n@if $z == 5 {a {p: x}} @else {a {p: $z}}\n", "a {\n  p: x;\n}\n");
    try expectFilesCompileTo(&.{.{ "_c.scss", "$y: 65;\n$y: 80 !default;\na {p: $y}\n" }}, "@use \"c\" with ($y: 61);\n", "a {\n  p: 61;\n}\n");
    try expectFilesCompileTo(&.{.{ "_n.scss", "$k: 80 !default;\n@if $k == 80 {a {p: x}} @else {a {p: $k}}\n" }}, "@use \"n\" with ($k: null);\n", "a {\n  p: x;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_v.scss", "$r: false !default;\n" }, .{ "_o.scss", "@if $r == true {a {p: x}} @else {a {p: y}}\n" }, .{ "_a.scss", "@import \"v\";\n@import \"o\";\n" } }, "$r: true;\n@import \"a\";\n@import \"a\";\n", "a {\n  p: x;\n}\n\na {\n  p: x;\n}\n");
    try expectFilesCompileError(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "$x: 2;\n" }, .{ "_f.scss", "@forward \"a\";\n@forward \"b\";\n$x: 3;\n" } }, "@use \"f\";\n", "Two forwarded modules both define a variable named $x.");
}

test "api: colors keep channels that are out of range or missing" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:color\";\na {b: color.mix(hsl(241 0% 40%), hsl(60 40% 40%), 50%, hsl)}\n", "a {\n  b: hsl(330.5, 20%, 40%);\n}\n");
    try expectCompilesTo("@use \"sass:color\";\na {b: color.mix(rgb(133 255 55 / 0), color(srgb 0 0.8 0), 100%, lab)}\n", "a {\n  b: rgba(133, 255, 55, 0);\n}\n");
    try expectCompilesTo("@use \"sass:color\";\na {b: color.channel(color.to-space(color(xyz 0.076 0 1), rgb), \"red\"); c: color.channel(color.to-space(color(xyz 1 1 0.535), lab), \"lightness\")}\n", "a {\n  b: -137.5366675127;\n  c: 100.4210099234%;\n}\n");
}

test "api: compressed calculations shorten the numbers of the functions in them" {
    // Verified with the official CLI.
    const alloc = std.testing.allocator;
    const css = try compileSourceToCss(alloc, "a {b: calc(min(1px, 0.5em) + 0.5%); c: calc(min(1px, #{\"0.5em\"}) + 0.5%)}\n", "/tmp/in.scss", &.{}, .{ .output_style = .compressed });
    defer alloc.free(css);
    try std.testing.expectEqualStrings("a{b:calc(min(1px,.5em) + .5%);c:calc(min(1px,0.5em) + .5%)}", std.mem.trimEnd(u8, css, "\n"));
}

test "api: a variable that is set while the module runs is not known in advance" {
    // Verified with the official CLI.
    try expectCompilesTo("@mixin m {$z: 5 !global}\n$z: 1;\n@include m;\n@if $z == 5 {a {p: x}} @else {a {p: y}}\n", "a {\n  p: x;\n}\n");
    try expectCompilesTo("@function f() {$z: 5 !global; @return 1}\n$z: 1;\n$q: f();\n$r: $z;\n@if $r == 5 {a {p: x}} @else {a {p: y}}\n", "a {\n  p: x;\n}\n");
    try expectCompileErrorMessage("@mixin m {}\n$z: 1;\n@include m {$z: 5 !global}\n@if $z == 5 {a {p: x}} @else {a {p: y}}\n", "/tmp/in.scss", "Mixin doesn't accept a content block.");
    try expectCompilesTo("@mixin m {@each $i in 1 2 {@content}}\n$z: 1;\n@include m {@if $z == 4 {a {p: x}} @else {a {p: y}} $z: 4 !global}\n", "a {\n  p: y;\n}\n\na {\n  p: x;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\";\na.$z: 3;\n@if a.$z == 3 {a {p: x}} @else {a {p: y}}\n", "a {\n  p: x;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_c.scss", "@use \"a\";\n@mixin n {a.$z: 5}\n" } }, "@use \"a\";\n@use \"c\";\n@include c.n;\n@if a.$z == 5 {a {p: x}} @else {a {p: y}}\n", "a {\n  p: x;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\" as *;\n@mixin n {q: $z}\n$z: 3;\na {@include n}\n", "a {\n  q: 3;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\" as *;\n@each $i in 1 2 {a {p: $z} $z: 4 !global}\n", "a {\n  p: 1;\n}\n\na {\n  p: 4;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "@use \"c\" with ($y: $z);\n" }, .{ "_c.scss", "$y: 0 !default;\na {p: $y}\n" } }, "@mixin m {$z: 5 !global}\n$z: 1;\n@import \"b\";\n", "a {\n  p: 1;\n}\n");
}

test "api: a flow block sets the global of a name and a rule in it does not" {
    // Verified with the official CLI.
    try expectCompilesTo("@if true {$b: 67 !global; $b: 90; r {$b: 21; q: $b}}\no {p: $b}\n", "r {\n  q: 21;\n}\n\no {\n  p: 90;\n}\n");
    try expectCompilesTo("@each $a in 1 2 {$b: 67 !global; $b: 90 !default; r {$b: 21}}\no {p: $b}\n", "o {\n  p: 67;\n}\n");
    try expectCompilesTo("@each $a in 1 2 {@if $a == 2 {$b: 86} @if $a == 1 {$b: 13 !global}}\no {p: $b}\n", "o {\n  p: 86;\n}\n");
}

test "api: a nested import that forwards ends with the scope it is in" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_m.scss", "$v: 1;\n@mixin show {p: $v}\n" }, .{ "_x.scss", "@forward \"m\";\n" } }, "a {@import \"x\"; b {@import \"x\"; q: r} $v: 9; @include show}\n", "a b {\n  q: r;\n}\na {\n  p: 9;\n}\n");
}

test "api: a later `@forward` gives a variable the module before it declares over" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_c.scss", "@forward \"a\";\n$x: 3;\n" }, .{ "_f.scss", "@forward \"c\";\n@forward \"a\";\n" } }, "@use \"f\";\nr {p: f.$x}\n", "r {\n  p: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_c.scss", "@forward \"a\";\n$x: 3;\n" }, .{ "_f.scss", "@forward \"a\";\n@forward \"c\";\n" } }, "@use \"f\";\nr {p: f.$x}\n", "r {\n  p: 3;\n}\n");
}

test "api: a `with` clause goes to the first `!default` of the name" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {x: $x}\n" }, .{ "_c.scss", "@forward \"a\";\n$x: 3 !default;\nw {x: $x}\n" } }, "@use \"c\" with ($x: 7);\nr {p: c.$x}\n", "q {\n  x: 7;\n}\n\nw {\n  x: 3;\n}\n\nr {\n  p: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {x: $x}\n" }, .{ "_c.scss", "$x: 3 !default;\n@forward \"a\";\nw {x: $x}\n" } }, "@use \"c\" with ($x: 7);\nr {p: c.$x}\n", "q {\n  x: 1;\n}\n\nw {\n  x: 7;\n}\n\nr {\n  p: 7;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {x: $x}\n" }, .{ "_c.scss", "@forward \"a\" as b-*;\n$b-x: 3 !default;\nw {x: $b-x}\n" } }, "@use \"c\" with ($b-x: 7);\nr {p: c.$b-x}\n", "q {\n  x: 7;\n}\n\nw {\n  x: 3;\n}\n\nr {\n  p: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {x: $x}\n" }, .{ "_d.scss", "@forward \"a\";\n" }, .{ "_c.scss", "@forward \"d\";\n$x: 3 !default;\nw {x: $x}\n" } }, "@use \"c\" with ($x: 7);\nr {p: c.$x}\n", "q {\n  x: 7;\n}\n\nw {\n  x: 3;\n}\n\nr {\n  p: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {x: $x}\n" }, .{ "_c.scss", "@forward \"a\";\n$x: 3 !default;\nw {x: $x}\n" } }, "@use \"c\" with ($x: null);\nr {p: c.$x}\n", "q {\n  x: 1;\n}\n\nw {\n  x: 3;\n}\n\nr {\n  p: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {x: $x}\n" }, .{ "_c.scss", "@forward \"a\" with ($x: 2 !default);\n$x: 3 !default;\nw {x: $x}\n" } }, "@use \"c\" with ($x: 7);\nr {p: c.$x}\n", "q {\n  x: 7;\n}\n\nw {\n  x: 3;\n}\n\nr {\n  p: 3;\n}\n");
    try expectFilesCompileTo(&.{.{ "_c.scss", "$y: 1 !default;\n$y: 5;\n$y: 3 !default;\n" }}, "@use \"c\" with ($y: 61);\n@if c.$y == 5 {a {p: x}} @else {a {p: y}}\n", "a {\n  p: x;\n}\n");
}

test "api: a local over a variable of sass:math reads it until it is set" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:math\" as *;\n@mixin m {$pi: 3 !default; q: $pi}\na {p: $pi}\n", "a {\n  p: 3.1415926536;\n}\n");
    try expectCompilesTo("@use \"sass:math\" as *;\n@mixin m {$pi: 3 !default; q: $pi}\na {p: $pi; @include m}\n", "a {\n  p: 3.1415926536;\n  q: 3.1415926536;\n}\n");
    try expectCompilesTo("@use \"sass:math\" as *;\n@each $i in 1 2 {a {p: $pi} $pi: 5}\n", "a {\n  p: 3.1415926536;\n}\n\na {\n  p: 5;\n}\n");
    try expectCompilesTo("@use \"sass:math\" as *;\nz {@each $i in 1 2 {a {p: $pi} $pi: 5;} p: $pi}\n", "z a {\n  p: 3.1415926536;\n}\nz a {\n  p: 5;\n}\nz {\n  p: 3.1415926536;\n}\n");
    try expectCompilesTo("@use \"sass:math\" as *;\nz {$pi: 5 !default; p: $pi; $pi: 7; q: $pi}\n", "z {\n  p: 3.1415926536;\n  q: 7;\n}\n");
    try expectCompilesTo("@use \"sass:math\" as *;\nz {@while $pi < 4 {a {p: $pi} $pi: 5;}}\n", "z a {\n  p: 3.1415926536;\n}\n");
}

test "api: a local over another module's variable reads it until it is set" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\" as *;\n@each $i in 1 2 {b {p: $z} $z: 5; $z: 4 !global}\n", "b {\n  p: 1;\n}\n\nb {\n  p: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\" as *;\n@if true {$z: 4 !global} r {$z: 42 !default; p: $z}\n", "r {\n  p: 4;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\" as *;\n@if true {$z: 4 !global}\nr {$z: 42 !default; p: $z}\n", "r {\n  p: 4;\n}\n");
}

test "api: a call may set a local of the rule its mixin is declared in" {
    // Verified with the official CLI.
    try expectCompilesTo("$x: 5;\nr {$x: 1 !default; @mixin m {$x: 2; q: $x} @include m; p: $x}\ns {p: $x}\n", "r {\n  q: 2;\n  p: 5;\n}\n\ns {\n  p: 5;\n}\n");
    try expectCompilesTo("$x: 5;\nr {$x: 1 !default; @mixin m {@if true {$x: 2} q: $x} @include m; p: $x}\n", "r {\n  q: 5;\n  p: 5;\n}\n");
    try expectCompilesTo("$x: 5;\nr {$x: 1 !default; $x: 3; @mixin m {$x: 2} @include m; p: $x}\n", "r {\n  p: 2;\n}\n");
    try expectCompilesTo("r {$x: 1 !default; @mixin m {$x: 2} @include m; p: $x}\n", "r {\n  p: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_m.scss", "$v: 1;\n" }, .{ "_x.scss", "@forward \"m\";\n" } }, "@mixin s {$v: 2 !default; p: $v}\n@import \"x\";\na {@include s}\n", "a {\n  p: 1;\n}\n");
}

test "api: an assignment to a module's variable is what follows sees" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "$y: 0 !default;\nc {p: $y}\n" }, .{ "_i.scss", "@use \"a\";\n@use \"b\" with ($y: a.$z);\n" } }, "@use \"a\";\na.$z: 3;\n@import \"i\";\n", "c {\n  p: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1 !default;\n" }, .{ "_b.scss", "$y: 0 !default;\nc {p: $y}\n" }, .{ "_i.scss", "@use \"a\";\n@use \"b\" with ($y: a.$z);\n" } }, "@use \"a\" with ($z: 2);\na.$z: 3;\n@import \"i\";\n", "c {\n  p: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_writer.scss", "@use \"a\";\n@mixin change {a.$z: 5}\n" }, .{ "_target.scss", "$y: 0 !default;\na {p: $y}\n" } }, "@use \"a\";\n@use \"writer\";\n@use \"target\" with ($y: a.$z);\n", "a {\n  p: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "c {p: 1}\n" } }, "@use \"a\";\na.$z: 3;\n@use \"b\";\n", "c {\n  p: 1;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\";\n@if true {a.$z: 3}\n@if a.$z == 3 {q {p: x}}\n", "q {\n  p: x;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n$n: null;\n" }}, "@use \"a\";\na.$z: 3 !default;\na.$n: 4 !default;\n@if a.$z == 1 and a.$n == 4 {q {p: x}}\nr {p: a.$z a.$n}\n", "q {\n  p: x;\n}\n\nr {\n  p: 1 4;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\";\n@function f() {@return 9}\na.$z: f();\n@if a.$z == 9 {q {p: x}} @else {q {p: a.$z}}\n", "q {\n  p: x;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 1;\n$y: 2;\n$z: 3;\n@mixin show {p: $x $y $z}\n" }}, "@use \"a\";\n@mixin m {a.$x: 9; @content}\n$later: 0;\n@include m {}\nr {@include a.show}\n", "r {\n  p: 9 2 3;\n}\n");
}

test "api: a module that runs again keeps its variables" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "@use \"a\";\nc {d: a.$x}\n" } }, "@use \"a\";\na.$x: 2;\n@import \"b\";\ne {f: a.$x}\n", "c {\n  d: 2;\n}\n\ne {\n  f: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n@function g() {@return $x}\nz {y: x}\n" }, .{ "_b.scss", "@use \"a\";\nc {d: a.$x a.g()}\n" } }, "@use \"a\";\n@use \"sass:meta\";\na.$x: 2;\n@include meta.load-css(\"b\");\ne {f: a.$x}\n", "z {\n  y: x;\n}\n\nz {\n  y: x;\n}\n\nc {\n  d: 2 2;\n}\n\ne {\n  f: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n@mixin s($v) {$x: $v !global}\n" }, .{ "_b.scss", "@use \"a\";\nc {d: a.$x}\n" } }, "@use \"a\";\n@use \"sass:meta\";\n@include a.s(2);\n@include meta.load-css(\"b\");\ne {f: a.$x}\n", "c {\n  d: 2;\n}\n\ne {\n  f: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "@use \"a\" as *;\nx {p: $z}\n@if $z == 3 {y {p: 1}}\n" } }, "@use \"a\";\n@use \"sass:meta\";\n@mixin load {@include meta.load-css(\"b\")}\na.$z: 3;\n@include load;\n", "x {\n  p: 3;\n}\n\ny {\n  p: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "@use \"a\";\n@if a.$x == 1 {b {p: one}} @else {b {p: other}}\nc {d: a.$x}\n" } }, "@use \"a\";\n@use \"sass:meta\";\na.$x: 2;\n@include meta.load-css(\"b\");\n", "b {\n  p: other;\n}\n\nc {\n  d: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "@use \"a\" as *;\nx {p: $z}\n" } }, "@use \"a\";\n@use \"sass:meta\";\na.$z: 3;\n@include meta.load-css(\"b\");\n", "x {\n  p: 3;\n}\n");
}

test "api: a calculation by its global name folds as it runs" {
    // Verified with the official CLI.
    try expectCompilesTo("@if sign(2%) == 1% {\n  a {p: wrong}\n} @else {\n  b {p: correct}\n}\n", "b {\n  p: correct;\n}\n");
    try expectCompilesTo("@mixin m($x) {p: $x}\na {@include m(sign(2%))}\n", "a {\n  p: sign(2%);\n}\n");
    try expectCompilesTo("@if type-of(abs(-2%)) == number {a {p: q}} @else {b {p: type-of(abs(-2%))}}\n@if type-of(sign(2%)) == number {a {p: q}} @else {b {p: type-of(sign(2%))}}\n", "a {\n  p: q;\n}\n\nb {\n  p: calculation;\n}\n");
}

test "api: an undefined function of a module fails only when it is called" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\";\n@mixin m {b {p: a.foo()}}\nc {d: e}\n", "c {\n  d: e;\n}\n");
    try expectFilesCompileError(&.{.{ "_a.scss", "$z: 1;\n" }}, "@use \"a\";\n@mixin m {b {p: a.foo()}}\n@include m;\n", "Undefined function.");
}

test "api: mixing with none of a color converts the other to its space" {
    // The expected values are what color.to-space() of the official CLI gives.
    // Its color.mix() does not convert here, against the documentation.
    try expectCompilesTo("@use \"sass:color\";\na {\n  a: color.mix(red, hsl(none 20% 30%), 0%, hsl);\n  b: color.mix(red, hsl(20 20% 30%), 0%, hsl);\n  c: color.mix(red, color(srgb 0 0 1), 0%, srgb);\n  d: color.mix(red, oklch(0.5 0.1 20), 0%, srgb);\n  e: color.mix(color(srgb 1 0 0), hsl(none 20% 30%), 0%, srgb);\n  f: color.mix(hsl(0 100% 50%), rgb(none 20 30), 0%, srgb);\n  g: color.mix(lab(50% 1 2), lch(50% 20 none), 0%, oklch);\n  h: color.mix(oklch(0.5 0.1 20), rgb(10 20 30 / 0.4), 0%, oklch);\n  i: color.mix(red, rgb(none 20 30), 0%, oklch);\n  j: color.mix(lch(50% 20 none), lch(40% 0 20), 0%, lab);\n}\n", "a {\n  a: rgb(36%, 24%, 24%);\n  b: rgb(36%, 28%, 24%);\n  c: blue;\n  d: rgb(57.9465229465%, 28.8383848363%, 29.4555260776%);\n  e: color(srgb 0.36 0.24 0.24);\n  f: hsl(200, 100%, 5.8823529412%);\n  g: lab(50% 20 0);\n  h: oklch(18.6989145594% 0.0253359348 249.3231163305deg / 0.4);\n  i: rgb(none 20 30);\n  j: lch(40% 0 20deg);\n}\n");
}

test "api: mixing with none of a color keeps the missing channels of the other" {
    // The language specification: a conversion carries missing channels over,
    // and only color.to-space() makes them zero in a legacy color.
    try expectCompilesTo("@use \"sass:color\";\n$x: color.mix(red, color(srgb none 0 1), 0%, srgb);\n$y: color.mix(hsl(0 100% 50%), lch(50% 20 none), 0%, oklch);\n$z: color.mix(red, color(srgb 0 0 1 / none), 0%, srgb);\na {\n  x: $x color.is-missing($x, \"red\");\n  y: $y color.mix($y, hsl(120 100% 50%), 50%, hsl);\n  z: $z color.mix($z, red, 50%, srgb);\n  w: color.mix(hwb(0 0% 0%), hsl(none 20% 30%), 0%, srgb);\n  g: color.mix(red, gray, 0%, oklch);\n  t: color.to-space(color(srgb none 0 1), rgb);\n}\n", "a {\n  x: rgb(none 0 255) true;\n  y: hsl(none 17.7603229716% 50.4681714084%) hsl(120, 58.8801614858%, 50.2340857042%);\n  z: rgb(0 0 255 / none) rgb(50%, 0%, 50%);\n  w: hwb(none 24% 64%);\n  g: gray;\n  t: blue;\n}\n");
}

test "api: a missing channel counts as zero when the color is converted again" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:color\";\na {\n  a: color.to-space(color.to-space(lch(50% 20 none), oklch), rgb);\n  b: color.to-space(color.to-space(oklch(0.5 0.1 none), lch), xyz);\n  c: color.to-space(color.to-space(color(display-p3 none 0.5 1), srgb), oklch);\n  d: color.to-space(color.mix(lch(50% 20 none), lch(60% 30 none), 50%, oklch), rgb);\n}\n", "a {\n  a: rgb(59.3091715704%, 41.668781389%, 46.8285052791%);\n  b: color(xyz 0.1607939941 0.115572503 0.1281059359);\n  c: oklch(62.5734804727% 0.2195335469 256.7075412864deg);\n  d: rgb(67.5262714081%, 45.1423771695%, 52.0559295182%);\n}\n");
    // Green equals blue, as for the hue 0 of hsl(none 17.76% 50.47%).
    try expectCompilesTo("@use \"sass:color\";\na {b: color.to-space(color.mix(hsl(0 100% 50%), lch(50% 20 none), 0%, oklch), rgb)}\n", "a {\n  b: rgb(59.26518414%, 41.6711586769%, 41.6711586769%);\n}\n");
}

test "api: missing channels in color operations follow the official CLI" {
    try expectCompilesTo("@use \"sass:color\";\na {\n  a: color.adjust(lch(50% 20 none), $lightness: 1%, $space: oklch);\n  b: color.change(lch(none 20 30), $lightness: 1%, $space: lab);\n  c: color.grayscale(color(srgb 0.2 none 0.4));\n  d: color.grayscale(lch(50% 20 30 / none));\n  e: color.to-space(color(srgb 0.2 0.3 0.4 / none), lch);\n  f: color.complement(color(srgb 0.2 0.3 0.4 / none), hsl);\n  g: color.adjust(hsl(none 20% 30%), $red: 1);\n  h: color.grayscale(hwb(none 20% 30%));\n}\n", "a {\n  a: lch(51.1630798216% 20.0112646198 none);\n  b: lch(1% none none);\n  c: color(srgb 0.1557818449 0.1557818449 0.1557818449);\n  d: lch(50.5218739531% 0 none / 0);\n  e: lch(31.3295751464% 18.6257175137 257.371737151deg / 0);\n  f: color(srgb 0.4 0.3 0.2 / 0);\n  g: hsl(0, 20.5194805195%, 30.1960784314%);\n  h: hsl(0, 0%, 45%);\n}\n");
}

test "api: color.invert() with a weight of 0% gives the color itself" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:color\";\n$c: lch(50% 20 30 / none);\na {b: color.is-missing(color.invert($c, 0%, lab), \"alpha\"); c: color.invert($c, 0%, lab)}\n", "a {\n  b: true;\n  c: lch(50% 20 30deg / none);\n}\n");
}

test "api: color.invert() with a weight turns the hue as the official CLI does" {
    try expectCompilesTo("@use \"sass:color\";\na {\n  a: color.invert(red, 30%, lch);\n  b: color.invert(lch(50% 20 200), 70%, lch);\n  c: color.invert(lch(50% 20 7.2451275), 25%, lch);\n  d: color.invert(lch(50% 20 30), 70%, hwb);\n  e: color.invert(lab(50% 1 2), 100%, hsl);\n}\n", "a {\n  a: hsl(58.3307567966, 269.6317265438%, 13.9772869201%);\n  b: lch(50% 20 74deg);\n  c: lch(50% 20 322.2451275deg);\n  d: lch(58.5306993567% 27.6104696441 147.1625318371deg);\n  e: lab(56.7478974599% -0.9359492895 -1.9340798065);\n}\n");
}

test "api: numbers convert and compare with the precision of the official CLI" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:math\";\na {\n  mod: (127cm % 50in) (72px % 0.5pc) (-1.5turn % -1.5grad) (1dpcm % 0.254dpi);\n  div: math.floor(math.div(127cm, 50in) * 1000000000000);\n  min: math.min(50in, 127cm) math.max(72px, 19.05mm) min(1in, 2.54cm);\n  eq: (1 == 1 + 4e-12) (1 == 1 + 6e-12) (1 + 4e-12 == 1 + 6e-12) (96px == 1in + 4e-12in) (1in + 4e-12in == 96px);\n}\n", "a {\n  mod: 0cm 0px 0turn 0dpcm;\n  div: 999999999999;\n  min: 50in 72px 1in;\n  eq: true false false true false;\n}\n");
}

test "api: a hue is missing only where the color is gray" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:color\";\nb {\n  mix: color.mix(lch(50% 0 20), white, 50%, srgb);\n  adjust: color.adjust(oklch(50% 0 30), $lightness: 10%, $space: oklab);\n  powerless: color.is-powerless(lch(50% 0.04 30), \"hue\") color.is-powerless(lch(50% 0 30), \"hue\");\n  invert: color.invert(lch(50% 0.04 30), $space: lab);\n  hsl: color.to-space(color(srgb 0.5 0.5 0.500005), hsl);\n  clip: color.to-gamut(lch(100% 10 30), $space: srgb, $method: clip);\n}\n", "b {\n  mix: lch(75.8647696516% 0 none);\n  adjust: oklch(60% 0 none);\n  powerless: false true;\n  invert: lch(50% 0.04 210deg);\n  hsl: hsl(240, 0.0005000025%, 50.00025%);\n  clip: lch(98.3472596908% 2.8637717473 56.0236893506deg);\n}\n");
}

test "api: nested media queries merge from the outermost in" {
    // Verified with the official CLI.
    try expectCompilesTo("@media screen and (a) {@media not screen {@media not screen and (c) {x {y: 1}}}}\n@media not screen {@media (a) {@media screen {x {y: 2}}}}\n@media all and (b) {@media not print {@media screen {x {y: 3}}}}\n@media screen {@supports (q: r) {@media (a) {@media not screen and (a) {x {y: 4}} z {y: 5}}}}\n@media screen {r {@media (a) {y: 6}}}\nf {y: 7}\n", "@media not screen {\n  @media screen and (a) {\n    x {\n      y: 2;\n    }\n  }\n}\n@media all and (b) {\n  @media screen {\n    x {\n      y: 3;\n    }\n  }\n}\n@media screen {\n  @supports (q: r) {\n    @media screen and (a) {\n      z {\n        y: 5;\n      }\n    }\n  }\n}\n@media screen and (a) {\n  r {\n    y: 6;\n  }\n}\nf {\n  y: 7;\n}\n");
}

test "api: what nested media blocks leave behind stays in source order" {
    // Verified with the official CLI.
    try expectCompilesTo("@media screen {\n  a {b: 1}\n  @media (c) {a {b: 2}}\n  a {b: 3}\n}\n@media screen {a {b: 1; @media (c) {b: 2} d: 3}}\n@media screen {@media (a) {x {p: 1} @media (b) {y {p: 2}} z {p: 3}}}\n", "@media screen {\n  a {\n    b: 1;\n  }\n}\n@media screen and (c) {\n  a {\n    b: 2;\n  }\n}\n@media screen {\n  a {\n    b: 3;\n  }\n}\n@media screen {\n  a {\n    b: 1;\n    d: 3;\n  }\n}\n@media screen and (c) {\n  a {\n    b: 2;\n  }\n}\n@media screen and (a) {\n  x {\n    p: 1;\n  }\n}\n@media screen and (a) and (b) {\n  y {\n    p: 2;\n  }\n}\n@media screen and (a) {\n  z {\n    p: 3;\n  }\n}\n");
}

test "api: a rule around a nested media block goes on before it" {
    // Verified with the official CLI.
    try expectCompilesTo("@media screen {r {a: b; @media (c) {@font-face {x: y}} d: e}}\n@media screen {r {@media (c) {@font-face {x: y}} d: e}}\n@media screen {@at-root (without: supports) {r {a: b; @media (c) {d: e} f: g}}}\n@media screen {r {@media (c) {d: e} /* k */}}\n", "@media screen {\n  r {\n    a: b;\n    d: e;\n  }\n}\n@media screen and (c) {\n  @font-face {\n    x: y;\n  }\n}\n@media screen {\n  r {\n    d: e;\n  }\n}\n@media screen and (c) {\n  @font-face {\n    x: y;\n  }\n}\n@media screen {\n  r {\n    a: b;\n    f: g;\n  }\n}\n@media screen and (c) {\n  r {\n    d: e;\n  }\n}\n@media screen {\n  r { /* k */ }\n}\n@media screen and (c) {\n  r {\n    d: e;\n  }\n}\n");
}

test "api: @at-root in nested media blocks" {
    // Verified with the official CLI.
    try expectCompilesTo("@media print {@media screen {@at-root (without: media) {z {a: b}}}}\n@media print {@media print {c {a: b} @at-root (without: media) {z {a: b}} d {a: b}}}\n", "@media print {\n  c {\n    a: b;\n  }\n}\nz {\n  a: b;\n}\n\n@media print {\n  d {\n    a: b;\n  }\n}\n");
}

test "api: an empty at-rule in nested media blocks is written" {
    // Verified with the official CLI.
    try expectCompilesTo("@media screen { @media (min-width: 1px) { @foo {} } }\n@media screen { @media (min-width: 1px) { @layer x {} } }\n@media screen { @media (min-width: 1px) { @font-face {} } }\n@media screen { @media (min-width: 1px) { @supports (a: b) {} } }\n@media screen { @media (min-width: 1px) { a {} } }\n", "@media screen and (min-width: 1px) {\n  @foo {}\n}\n@media screen and (min-width: 1px) {\n  @layer x {}\n}\n@media screen and (min-width: 1px) {\n  @font-face {}\n}\n");
}

test "api: rules go on in an @media after a large one is written out" {
    // Verified with the official CLI.
    const tail = "@media screen { .a { b: c; @at-root (without: media) { .x { y: z } } d: e } }\n@media screen { @media (min-width: 1px) { .y { e: 1 } } .y { e: 2 } }\n";
    const css_tail = "@media screen {\n  .a {\n    b: c;\n    d: e;\n  }\n}\n.a .x {\n  y: z;\n}\n@media screen and (min-width: 1px) {\n  .y {\n    e: 1;\n  }\n}\n@media screen {\n  .y {\n    e: 2;\n  }\n}\n";
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "@media print { @for $i from 1 through 600 { .r#{$i} { a: b } } }\n");
    for (0..40) |_| try src.appendSlice(std.testing.allocator, tail);
    const css = try compileSourceToCss(std.testing.allocator, src.items, "/tmp/in.scss", &.{}, .{});
    defer std.testing.allocator.free(css);
    try std.testing.expectEqual(40, std.mem.count(u8, css, css_tail));
}

test "api: rules go on in an @media in a large output as in a small one" {
    // Verified with the official CLI.
    const part = "@media x {a {g: h; @at-root (without: media) {b {c: d}} i: j}}\nf {g: 1}\n";
    const css_part = "@media x {\n  a {\n    g: h;\n    i: j;\n  }\n}\na b {\n  c: d;\n}\nf {\n  g: 1;\n}\n";
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    for (0..400) |_| try src.appendSlice(std.testing.allocator, part);
    const css = try compileSourceToCss(std.testing.allocator, src.items, "/tmp/in.scss", &.{}, .{});
    defer std.testing.allocator.free(css);
    try std.testing.expectEqual(400, std.mem.count(u8, css, css_part));
}

test "api: an @media holds more than 64 others" {
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "@media screen {\n");
    for (0..150) |_| try src.appendSlice(std.testing.allocator, "@media (a) {b {c: d}}\n");
    try src.appendSlice(std.testing.allocator, "}\n");
    const css = try compileSourceToCss(std.testing.allocator, src.items, "/tmp/in.scss", &.{}, .{});
    defer std.testing.allocator.free(css);
    try std.testing.expectEqual(150, std.mem.count(u8, css, "c: d;"));
}

test "api: a large output merges nested media queries and runs @at-root as a small one" {
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "$q: \"screen\";\n@mixin m {@media #{$q} {@content}}\n@include m {@include m {x {y: 1}}}\n@media screen {r {@at-root (without: media) {s {y: 1}}}}\n");
    for (0..1500) |_| try src.appendSlice(std.testing.allocator, "f {g: 1}\n");
    const css = try compileSourceToCss(std.testing.allocator, src.items, "/tmp/in.scss", &.{}, .{});
    defer std.testing.allocator.free(css);
    try std.testing.expectStringStartsWith(css, "@media screen {\n  x {\n    y: 1;\n  }\n}\nr s {\n  y: 1;\n}\nf {\n");
}

test "api: a module whose @forward rules conflict fails before what uses it" {
    // Verified with the official CLI.
    try expectFilesCompileError(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "$x: 2;\n" }, .{ "_f.scss", "@forward \"a\";\n@forward \"b\";\n$y: 10;\n" } }, "@use \"f\";\na { p: f.$y; }\n", "Two forwarded modules both define a variable named $x.");
    try expectFilesCompileError(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "$x: 2;\n" }, .{ "_f.scss", "@forward \"a\";\n@forward \"b\";\n$y: 10 !default;\n" } }, "@use \"f\" with ($y: 5);\n", "Two forwarded modules both define a variable named $x.");
    try expectFilesCompileError(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "$x: 2;\n" }, .{ "_f.scss", "@forward \"a\";\n@forward \"b\";\n$y: 10 !default;\n" }, .{ "_g.scss", "@forward \"f\";\n" } }, "@use \"g\" as *;\na {p: $y}\n", "Two forwarded modules both define a variable named $x.");
}

test "api: a file of a batch does not see what another set in a module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try writeApiTmpFileAll(&tmp_dir, "_a.scss", "$x: 1;\n");
    try writeApiTmpFileAll(&tmp_dir, "_b.scss", "@use \"a\";\n@if a.$x == 1 {b {p: one}} @else {b {p: other}}\n");
    // The larger file is compiled first.
    const files = [_][3][]const u8{
        .{ "sets.scss", "@use \"a\" as *;\n$x: 2;\ns {p: $x}\n/* the larger of the files, compiled before the one below it */\n", "s {\n  p: 2;\n}\n\n/* the larger of the files, compiled before the one below it */\n" },
        .{ "reads.scss", "@use \"a\";\n@if a.$x == 1 {r {p: one}} @else {r {p: other}}\n", "r {\n  p: one;\n}\n" },
        .{ "loads.scss", "@use \"a\";\n@import \"b\";\n/* reads the module with its first value, larger than the last */\n", "b {\n  p: one;\n}\n\n/* reads the module with its first value, larger than the last */\n" },
        .{ "late.scss", "@use \"a\";\na.$x: 2;\n@import \"b\";\n", "b {\n  p: other;\n}\n" },
    };
    var paths: [files.len][]const u8 = undefined;
    for (files, &paths) |f, *path| {
        try writeApiTmpFileAll(&tmp_dir, f[0], f[1]);
        path.* = try zsass_io.realPathAlloc(tmp_dir.dir, f[0], alloc);
    }
    const results = try compileFiles(alloc, &paths, .{ .quiet = true, .jobs = 1 });
    for (files, results) |f, r| try std.testing.expectEqualStrings(f[2], r.css orelse return error.TestUnexpectedResult);
}

test "api: a module that runs again writes the same CSS and changes no variable" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n@function g() {@return $x}\n" }, .{ "_b.scss", "@use \"a\";\nq {d: a.g()}\n" }, .{ "_c.scss", "@use \"b\";\n" } }, "@use \"a\";\n@use \"b\";\na.$x: 2;\n@import \"c\";\n", "q {\n  d: 1;\n}\n\nq {\n  d: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n@function g() {@return $x}\n" }, .{ "_b.scss", "@use \"a\";\na.$x: 5;\nq {r: s}\n" }, .{ "_c.scss", "@use \"b\";\n" } }, "@use \"a\";\n@use \"b\";\na.$x: 7;\n@import \"c\";\ne {f: a.g()}\n", "q {\n  r: s;\n}\n\nq {\n  r: s;\n}\n\ne {\n  f: 7;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n@function g() {@return $x}\n" }, .{ "_c.scss", "@use \"a\";\na.$x: 5;\n" }, .{ "_b.scss", "@use \"c\";\n" } }, "@use \"a\";\n@use \"c\";\na.$x: 9;\n@import \"b\";\ne {f: a.g()}\n", "e {\n  f: 9;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n@function g() {@return $x}\n@mixin set($v) {$x: $v !global}\n" }, .{ "_c.scss", "@use \"a\";\n@include a.set(5);\n" }, .{ "_b.scss", "@use \"c\";\n" } }, "@use \"a\";\n@use \"c\";\n@include a.set(9);\n@import \"b\";\ne {f: a.g()}\n", "e {\n  f: 9;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {p: $x}\n" }, .{ "_c.scss", "@use \"a\";\n" } }, "@use \"a\";\na.$x: 3;\n@import \"c\";\ne {f: a.$x}\n", "q {\n  p: 1;\n}\n\nq {\n  p: 1;\n}\n\ne {\n  f: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$m: ();\n@mixin add($k) {$m: map-merge($m, ($k: 1)) !global}\n@function n() {@return length($m)}\n" }, .{ "_c.scss", "@use \"a\";\n@include a.add(c);\nq {n: a.n()}\n" }, .{ "_d.scss", "@use \"c\";\n" } }, "@use \"a\";\n@use \"c\";\n@include a.add(d);\n@import \"d\";\n@import \"d\";\ne {f: a.n()}\n", "q {\n  n: 1;\n}\n\nq {\n  n: 1;\n}\n\nq {\n  n: 1;\n}\n\ne {\n  f: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1;\n" }, .{ "_a.scss", "@use \"b\";\nb.$y: 5;\n" }, .{ "_i.scss", "@use \"a\";\n" } }, "@use \"a\";\n@use \"b\";\nb.$y: 7;\n@import \"i\";\nr {p: b.$y}\n", "r {\n  p: 7;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1;\n" }, .{ "_a.scss", "@use \"b\";\nb.$y: 5;\n" }, .{ "_i.scss", "@use \"a\";\n" } }, "@use \"sass:meta\";\n@use \"a\";\n@use \"b\";\nb.$y: 7;\n@include meta.load-css(\"i\");\nr {p: b.$y}\n", "r {\n  p: 7;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_c.scss", "@use \"a\";\na.$x: 5;\n" } }, "@use \"a\";\na.$x: 3;\n@import \"c\";\ne {f: a.$x}\n", "e {\n  f: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 1;\n" }}, "@use \"a\";\n@use \"sass:meta\";\na.$x: 2;\n@include meta.load-css(\"a\");\nr { p: a.$x }\n", "r {\n  p: 2;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 1;\nq {p: $x}\n@mixin s($v) {$x: $v !global}\n@function g() {@return $x}\n" }}, "@use \"a\";\n@use \"sass:meta\";\n@include a.s(5px);\n@include meta.load-css(\"a\");\nr { p: a.g() }\n", "q {\n  p: 1;\n}\n\nq {\n  p: 1;\n}\n\nr {\n  p: 5px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\n$y: $x + 1 !default;\nq {p: $x $y}\n" }, .{ "_c.scss", "@use \"a\";\nz {p: a.$x}\n" } }, "@use \"a\" with ($x: 5px);\na.$x: 3;\n@import \"c\";\ne {f: a.$x a.$y}\n", "q {\n  p: 5px 6px;\n}\n\nq {\n  p: 5px 6px;\n}\n\nz {\n  p: 3;\n}\n\ne {\n  f: 3 6px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\n$y: $x + 1 !default;\nq {p: $x $y}\n" }, .{ "_c.scss", "@use \"a\";\nz {p: a.$x}\n" } }, "@use \"a\" with ($x: 5px);\n@use \"sass:meta\";\na.$x: 3;\n@include meta.load-css(\"c\");\ne {f: a.$x a.$y}\n", "q {\n  p: 5px 6px;\n}\n\nq {\n  p: 5px 6px;\n}\n\nz {\n  p: 3;\n}\n\ne {\n  f: 3 6px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n@function g() {@return $x}\n" }, .{ "_c.scss", "@use \"a\";\nz {p: a.g()}\n" } }, "@use \"a\";\n@use \"sass:meta\";\n@include meta.load-css(\"c\");\na.$x: 3;\n@include meta.load-css(\"c\");\ne {f: a.g()}\n", "z {\n  p: 1;\n}\n\nz {\n  p: 1;\n}\n\ne {\n  f: 3;\n}\n");
    try expectFilesCompileError(&.{ .{ "_a.scss", "@use \"sass:meta\";\n$f: meta.get-function(\"g\");\n$n: 1;\n@function g() {@return 4}\n@function h() {@return meta.call($f) + $n}\n" }, .{ "_c.scss", "@use \"a\";\nz {p: a.h()}\n" } }, "@use \"a\";\n@use \"sass:meta\";\na.$n: 3;\n@import \"c\";\n@include meta.load-css(\"c\");\ne {f: a.h()}\n", "Function not found: \"g\"");
}

test "api: numbers with units keep their value across meta.load-css()" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "@use \"a\";\nb { p: a.$x + 1 }\n" } }, "@use \"a\";\n@use \"sass:meta\";\n$n: 1em; $m: 2em;\na.$x: 9px;\n@include meta.load-css(\"b\");\nc {d: a.$x}\n", "b {\n  p: 10px;\n}\n\nc {\n  d: 9px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n@mixin s($v) {$x: $v !global}\n" }, .{ "_b.scss", "@use \"a\";\n$t: 1em; $u: 2vw;\n@include a.s(7.5px);\nb { p: a.$x + 1 }\n" } }, "@use \"a\";\n@use \"sass:meta\";\n$n: 1em; $m: 2em;\n@include meta.load-css(\"b\");\nc {d: a.$x + 1}\n", "b {\n  p: 8.5px;\n}\n\nc {\n  d: 8.5px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n@mixin s($v) {$x: $v !global}\n" }, .{ "_b.scss", "@use \"a\";\n@use \"sass:list\";\n$t: 1em; $u: 2vw;\nb { p: list.nth(a.$x, 2) + 1 }\n@include a.s((k: 3px, l: 4vh));\n" } }, "@use \"a\";\n@use \"sass:meta\";\n@use \"sass:map\";\n$n: 1em; $m: 2em;\na.$x: 1px 2pt;\n@include meta.load-css(\"b\");\nc {d: map.get(a.$x, l) + 1}\n", "b {\n  p: 3pt;\n}\n\nc {\n  d: 5vh;\n}\n");
}

test "api: a module's variable that meta.load-css() or a call set is not folded" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "@use \"a\";\na.$z: 5;\n" } }, "@use \"sass:meta\";\n@use \"a\";\n@include meta.load-css(\"b\");\n@if a.$z == 1 {r {p: one}} @else {r {p: five}}\n", "r {\n  p: five;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "@use \"a\";\na.$z: 5;\n" } }, "@use \"sass:meta\";\n@use \"a\";\n@include meta.load-css(\"b\");\n$y: a.$z;\n@if $y == 1 {r {p: one}} @else {r {p: five}}\n", "r {\n  p: five;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "@use \"a\";\na.$z: 5;\n" }, .{ "_m.scss", "@use \"sass:meta\";\n@mixin go($u) {@include meta.load-css($u)}\n" } }, "@use \"a\";\n@use \"m\";\n@include m.go(\"b\");\n@if a.$z == 1 {r {p: one}} @else {r {p: five}}\n", "r {\n  p: five;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1 !default;\n" }}, "@use \"a\" with ($z: 2);\n@function f() {@return 9}\na.$z: f();\n@if a.$z == 2 {q {p: old}} @else {q {p: new}}\n$y: a.$z;\n@if $y == 2 {q {p: old}} @else {q {p: new}}\n", "q {\n  p: new;\n}\n\nq {\n  p: new;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "@use \"a\";\na.$z: 5;\n" } }, "@use \"sass:meta\";\n@use \"a\";\n@mixin load {@include meta.load-css(\"b\")}\n@if a.$z == 1 {r {p: one}} @else {r {p: five}}\n@include load;\n@if a.$z == 1 {r {p: one}} @else {r {p: five}}\n", "r {\n  p: one;\n}\n\nr {\n  p: five;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "@use \"a\";\na.$z: 5;\n" } }, "@use \"sass:meta\";\n@use \"a\";\n@if false {@include meta.load-css(\"b\")}\n@if a.$z == 1 {r {p: one}} @else {r {p: five}}\n", "r {\n  p: one;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1 !default;\n@if $z < 5 {$z: 5}\n" }}, "@use \"a\" with ($z: 2);\n@if a.$z == 5 {r {p: right}} @else {r {p: wrong}}\n", "r {\n  p: right;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$z: 1 !default;\n@function f($x) {@return $x + 1}\n$z: f($z);\n" }}, "@use \"a\" with ($z: 2);\n@if a.$z == 3 {r {p: right}} @else {r {p: wrong}}\n", "r {\n  p: right;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1 !default;\n@function f($x) {@return $x + 1}\n$z: f($z);\n$z: 8;\n" }, .{ "_b.scss", "$q: 0 !default;\ns {q: $q}\n" } }, "@use \"a\" with ($z: 2);\n@use \"b\" with ($q: a.$z);\n@if a.$z == 8 {r {p: right}} @else {r {p: wrong}}\n", "s {\n  q: 8;\n}\n\nr {\n  p: right;\n}\n");
}

test "api: a `with` clause passes a variable that a `@forward` sets for good" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {x: $x}\n" }, .{ "_c.scss", "@forward \"a\" with ($x: 2);\n$x: 3 !default;\nw {x: $x}\n" } }, "@use \"c\" with ($x: 7);\nr {p: c.$x}\n", "q {\n  x: 2;\n}\n\nw {\n  x: 7;\n}\n\nr {\n  p: 7;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {x: $x}\n" }, .{ "_c.scss", "@forward \"a\" as p-* with ($x: 2);\n$p-x: 3 !default;\nw {x: $p-x}\n" } }, "@use \"c\" with ($p-x: 7);\nr {p: c.$p-x}\n", "q {\n  x: 2;\n}\n\nw {\n  x: 7;\n}\n\nr {\n  p: 7;\n}\n");
    try expectFilesCompileError(&.{ .{ "_a.scss", "$x: 1 !default;\n" }, .{ "_c.scss", "@forward \"a\" with ($x: 2);\n" } }, "@use \"c\" with ($x: 7);\n", "This variable was not declared with !default in the @used module.");
    try expectFilesCompileError(&.{ .{ "_a.scss", "$x: 1 !default;\n" }, .{ "_f.scss", "@function f($v) {@return $v}\n" }, .{ "_c.scss", "@use \"f\"; @forward \"a\" with ($x: f.f(2));\n" } }, "@use \"f\"; @use \"c\" with ($x: f.f(7));\n", "This variable was not declared with !default in the @used module.");
    try expectFilesCompileError(&.{ .{ "_a.scss", "$x: 1 !default;\n" }, .{ "_f.scss", "@function f($v) {@return $v}\n" }, .{ "_c.scss", "@forward \"a\" with ($x: 2);\n" } }, "@use \"c\" with ($x: 2);\n", "This variable was not declared with !default in the @used module.");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\nq {x: $x}\n" }, .{ "_c.scss", "@forward \"a\" with ($x: 2);\n" }, .{ "_d.scss", "@forward \"c\";\n$x: 3 !default;\nw {x: $x}\n" } }, "@use \"d\" with ($x: 7);\nr {p: d.$x}\n", "q {\n  x: 2;\n}\n\nw {\n  x: 7;\n}\n\nr {\n  p: 7;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\na { p: $x }\n" }, .{ "_c.scss", "@forward \"a\";\n$x: 3 !default;\n" }, .{ "_d.scss", "@forward \"c\";\n" } }, "@use \"d\" with ($x: 7);\nr { p: d.$x }\n", "a {\n  p: 7;\n}\n\nr {\n  p: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\na { p: $x }\n" }, .{ "_c.scss", "@forward \"a\";\n$x: 3 !default;\n" }, .{ "_d.scss", "@forward \"c\" as q-*;\n" } }, "@use \"d\" with ($q-x: 7);\nr { p: d.$q-x }\n", "a {\n  p: 7;\n}\n\nr {\n  p: 3;\n}\n");
}

test "api: module variables set in a content block" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 1; @mixin m {p: $x; @content; q: $x}" }}, "@use \"a\"; c{@include a.m {a.$x: 5;}} d{s: a.$x}", "c {\n  p: 1;\n  q: 5;\n}\n\nd {\n  s: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 1;" }}, "@use \"a\"; @mixin m {p: a.$x; @content; q: a.$x} c{@include m {a.$x: 5;}} d{s: a.$x}", "c {\n  p: 1;\n  q: 5;\n}\n\nd {\n  s: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 1; @mixin w {$x: 7 !global} @mixin m {p: $x; @content; q: $x; $x: $x + 1 !global}" }}, "@use \"a\"; c{@include a.m {@include a.w;}} d{s: a.$x}", "c {\n  p: 1;\n  q: 7;\n}\n\nd {\n  s: 8;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 0; @mixin m {@each $i in 1 2 3 {@content; p: $x}}" }}, "@use \"a\"; c{@include a.m {a.$x: a.$x + 1;}} d{s: a.$x}", "c {\n  p: 1;\n  p: 2;\n  p: 3;\n}\n\nd {\n  s: 3;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 1; @mixin i {@content; i: $x} @mixin m {@include i {@content; r: $x} q: $x}" }}, "@use \"a\"; c{@include a.m {a.$x: a.$x + 4; s: a.$x}} d{s: a.$x}", "c {\n  s: 5;\n  r: 5;\n  i: 5;\n  q: 5;\n}\n\nd {\n  s: 5;\n}\n");
}

test "api: a `with` clause takes a value known only when it runs" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_f.scss", "@function f() {@return 5}" }, .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" } }, "@use \"f\"; @use \"b\" with ($y: f.f())", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_b.scss", "$y: 1 !default; @each $k, $v in $y {b-#{$k}{v: $v}} $n: length($y); b{y: $n}" }}, "@use \"sass:map\"; $m: (a: 1); $m: map.merge($m, (b: 2)); @use \"b\" with ($y: map.merge($m, (c: 3)))", "b-a {\n  v: 1;\n}\n\nb-b {\n  v: 2;\n}\n\nb-c {\n  v: 3;\n}\n\nb {\n  y: 3;\n}\n");
    try expectFilesCompileTo(&.{.{ "_b.scss", "$y: 1 !default; @if $y {b{t: yes}} @else {b{t: no}}" }}, "$v: true; $w: if($v, false, true); @use \"b\" with ($y: $w)", "b {\n  t: no;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" } }, "@use \"f\"; @use \"b\" with ($y: f.n())", "b {\n  y: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" }, .{ "_c.scss", "@forward \"b\" with ($y: 3 !default)" } }, "@use \"f\"; @use \"c\" with ($y: f.f())", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" }, .{ "_c.scss", "@forward \"b\" with ($y: 3 !default)" } }, "@use \"f\"; @use \"c\" with ($y: f.n())", "b {\n  y: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" }, .{ "_c.scss", "@use \"f\"; @forward \"b\" with ($y: f.f() + 1 !default)" } }, "@use \"f\"; @use \"c\" with ($y: f.n())", "b {\n  y: 6;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" }, .{ "_c.scss", "@forward \"b\" as p-*; $q: 1 !default; c{q: $q}" } }, "@use \"f\"; @use \"c\" with ($p-y: f.f(), $q: f.f() + 1)", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nc {\n  q: 6;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" }, .{ "_c.scss", "$y: 8 !default; @forward \"b\"; c{y: $y}" } }, "@use \"f\"; @use \"c\" with ($y: f.f())", "b {\n  y: 1;\n}\n\nc {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" } }, "@use \"f\"; f.$z: 2; @use \"b\" with ($y: f.$z)", "b {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" }, .{ "_d.scss", "$y: 2; $y: 1 !default; d{y: $y}" } }, "@use \"f\"; @use \"d\" with ($y: f.f())", "d {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" }, .{ "_c.scss", "@use \"f\"; @forward \"b\" as p-* with ($y: f.f())" } }, "@use \"c\"; d{y: c.$p-y}", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nd {\n  y: 5;\n}\n");
}

test "api: `meta.load-css()` runs a module with the values it is configured with" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" } }, "@use \"sass:meta\"; @use \"f\"; @use \"b\" with ($y: f.f()); q{@include meta.load-css(\"b\")}", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nq b {\n  t: yes;\n}\nq b {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" }, .{ "_c.scss", "@use \"f\"; @use \"b\" with ($y: f.f()); c{y: b.$y}" } }, "@use \"sass:meta\"; q{@include meta.load-css(\"c\")} r{@include meta.load-css(\"c\")}", "q b {\n  t: yes;\n}\nq b {\n  y: 5;\n}\nq c {\n  y: 5;\n}\n\nr b {\n  t: yes;\n}\nr b {\n  y: 5;\n}\nr c {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z}" } }, "@use \"sass:meta\"; @use \"b\" with ($y: 5); q{@include meta.load-css(\"b\")}", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nq b {\n  t: yes;\n}\nq b {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }}, "@use \"sass:meta\"; @include meta.load-css(\"b\", $with: (y: 5))", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_c.scss", "@use \"b\" with ($y: 5); c{d: e}" } }, "@use \"sass:meta\"; @use \"c\"; @include meta.load-css(\"c\"); q{@include meta.load-css(\"b\")}", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nc {\n  d: e;\n}\n\nb {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nc {\n  d: e;\n}\n\nq b {\n  t: yes;\n}\nq b {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_c.scss", "@forward \"b\"; c{d: e}" } }, "@use \"sass:meta\"; @include meta.load-css(\"c\", $with: (y: 5))", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nc {\n  d: e;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_c.scss", "$y: 1 !default; $z: if($y == 5, 7, 8) !default; $w: $y + 1; @if $w == 6 {c{t: yes}} c{d: $z $w}" } }, "@use \"sass:meta\"; @include meta.load-css(\"c\", $with: (y: 5))", "c {\n  t: yes;\n}\n\nc {\n  d: 7 6;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_c.scss", "$k: 9 !default; $w: $k + 4; @use \"b\" with ($y: $w); c{d: $w}" } }, "@use \"sass:meta\"; @include meta.load-css(\"c\", $with: (k: 1))", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nc {\n  d: 5;\n}\n");
}

test "api: values of a `with` clause that only the run knows follow the rules of known ones" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_f.scss", "@function f() {@return 5}" }, .{ "_b.scss", "$y: 1 !default; b{y: $y}" }, .{ "_c.scss", "@forward \"b\" with ($y: 2 !default);" }, .{ "_d.scss", "@use \"f\"; @forward \"c\" with ($y: f.f() !default);" } }, "@use \"d\";", "b {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_f.scss", "@function f() {@return null}" }, .{ "_b.scss", "$y: 1 !default; b{y: $y}" }, .{ "_c.scss", "@forward \"b\" with ($y: 2 !default);" }, .{ "_d.scss", "@use \"f\"; @forward \"c\" with ($y: f.f() !default);" } }, "@use \"d\";", "b {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_f.scss", "@function f() {@return 5}" }, .{ "_b.scss", "$y: 1 !default; b{y: $y}" }, .{ "_c.scss", "@forward \"b\" with ($y: 2 !default);" }, .{ "_d.scss", "@use \"f\"; @forward \"c\" with ($y: f.f() !default);" } }, "@use \"d\" with ($y: 7);", "b {\n  y: 7;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_f.scss", "@use \"sass:meta\";\n@function g() {@return 5}\n@function f() {@return meta.get-function(\"g\")}" }, .{ "_b.scss", "@use \"sass:meta\";\n$fn: null !default;\nb {y: if($fn, meta.call($fn), none)}" }, .{ "_x.scss", "@forward \"b\";" } }, "@use \"f\";\n@use \"b\" with ($fn: f.f());\n@import \"x\";", "b {\n  y: 5;\n}\n\nb {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_lib.scss", "$enabled: false !default;\n@if $enabled {\n  .feature { display: block; }\n}" }, .{ "_wrapper.scss", "@forward \"lib\" with ($enabled: false !default);" } }, "@use \"sass:meta\";\n@include meta.load-css(\"wrapper\", $with: (enabled: true));", ".feature {\n  display: block;\n}\n");
}

test "api: an `@import` passes the values its variables have as it starts to modules not loaded yet" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; b{y: $y}" }, .{ "_c.scss", "$y: 7; @forward \"b\";" } }, "@function g() {@return 5}\n$y: g(); @import \"c\"; d{y: $y}", "b {\n  y: 5;\n}\n\nd {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; b{y: $y}" }, .{ "_c.scss", "@forward \"b\";" }, .{ "_d.scss", "@function g() {@return 5}\n$y: g(); @import \"c\";" } }, "@use \"sass:meta\"; @use \"b\" with ($y: 3);\n@include meta.load-css(\"d\");\n@include meta.load-css(\"b\");", "b {\n  y: 3;\n}\n\nb {\n  y: 3;\n}\n\nb {\n  y: 3;\n}\n");
    // The official CLI differs in blank lines here.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 0 !default;\nb {y: $y}" }, .{ "_c.scss", "@forward \"b\";" } }, "@mixin twice {@each $i in 1 2 {@content($i)}}\nq {@include twice using ($i) {$y: $i; @import \"c\";}}", "q b {\n  y: 1;\n}\n\nq b {\n  y: 1;\n}\n");
}

test "api: variables that an `@import` forwards and the assignments after it" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default;" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @import \"c\"; @if true {$y: 3} d{y: $y}", "d {\n  y: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m{b{y:$y}}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @import \"c\"; @if true {$y: 3; e{y:$y}} d{y: $y} @include m; @each $i in 1 2 {$y: $y+$i} d{y: $y} @include m;", "e {\n  y: 3;\n}\n\nd {\n  y: 3;\n}\n\nb {\n  y: 2;\n}\n\nd {\n  y: 6;\n}\n\nb {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m{b{y:$y}}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; r{@import \"c\"; $y: 3; d{y:$y} @include m} e{y:$y}", "r d {\n  y: 3;\n}\nr b {\n  y: 2;\n}\n\ne {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; b0{y:$y} @mixin m{b{y:$y}}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @import \"c\"; $y: 3; @import \"c\"; d{y:$y} @include m;", "b0 {\n  y: 2;\n}\n\nb0 {\n  y: 2;\n}\n\nd {\n  y: 3;\n}\n\nb {\n  y: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; b0{y:$y} @mixin m{b{y:$y}}" }, .{ "_c.scss", "@forward \"b\";" } }, "@import \"c\"; $y: 3; @import \"c\"; d{y:$y} @include m; $y: 4 !default; $y: 5; @include m; d{y:$y}", "b0 {\n  y: 1;\n}\n\nb0 {\n  y: 1;\n}\n\nd {\n  y: 3;\n}\n\nb {\n  y: 3;\n}\n\nb {\n  y: 5;\n}\n\nd {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m{b{y:$y}}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @import \"c\"; @if true {e{y:$y} $y: 3} d{y:$y} @include m;", "e {\n  y: 2;\n}\n\nd {\n  y: 3;\n}\n\nb {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m{b{y:$y}}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @mixin k{f{y:$y}} @import \"c\"; @if true {$y: 3} @include k; d{y:$y} @include m;", "f {\n  y: 3;\n}\n\nd {\n  y: 3;\n}\n\nb {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "@use \"sass:math\";\n$x: 5;" }}, "$x: 2;\n@mixin w {@content; q: $x}\nn {@include w {@import \"a\";}}\nend {x: $x}", "n {\n  q: 5;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m{b{y:$y}} @mixin s{$y: 8 !global}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; r{@import \"c\"; @if true {$y: 3} d{y:$y} @include m} e{y:$y}", "r d {\n  y: 2;\n}\nr b {\n  y: 2;\n}\n\ne {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m{b{y:$y}} @mixin s{$y: 8 !global}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @import \"c\"; @mixin k{f{y:$y}} @include k; @if true {$y: 3} @include k; d{y:$y} @include m;", "f {\n  y: 2;\n}\n\nf {\n  y: 3;\n}\n\nd {\n  y: 3;\n}\n\nb {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m{b{y:$y}} @mixin s{$y: 8 !global}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @import \"c\"; @if true {$y: 3} @if true {$y: $y + 1} d{y:$y} @include m;", "d {\n  y: 4;\n}\n\nb {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m{b{y:$y}} @mixin s{$y: 8 !global}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @import \"c\"; $y: 3; d{y:$y} @include m;", "d {\n  y: 3;\n}\n\nb {\n  y: 3;\n}\n");
}

test "api: imports in a file that `meta.load-css()` loads each write their modules" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_base.scss", ".button { color: red; }" }, .{ "_theme.scss", "@forward \"base\";" }, .{ "_bridge.scss", "@use \"theme\";" }, .{ "_wrapper.scss", ".first { @import \"bridge\"; }\n.second { @import \"bridge\"; }" } }, "@use \"sass:meta\";\n@include meta.load-css(\"wrapper\");", ".first .button {\n  color: red;\n}\n\n.second .button {\n  color: red;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_base.scss", ".b{c:d}" }, .{ "_br.scss", "@use \"base\"; x{y:z}" }, .{ "_w.scss", "@use \"base\"; .f{@import \"br\"} .g{@import \"br\"} h{@extend .b}" } }, "@use \"sass:meta\"; @include meta.load-css(\"w\");", ".b, h {\n  c: d;\n}\n\n.f .b, .f h {\n  c: d;\n}\n\n.f x {\n  y: z;\n}\n\n.g .b, .g h {\n  c: d;\n}\n\n.g x {\n  y: z;\n}\n");
}

test "api: flow control after an `@import` brings back the variable that it hides" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m {b {y: $y}} @mixin s {$y: 8 !global}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @import \"c\"; $y: 3; @if false {$y: 4} @include m; d{y:$y}", "b {\n  y: 3;\n}\n\nd {\n  y: 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m {b {y: $y}} @mixin s {$y: 8 !global}" }, .{ "_c.scss", "@forward \"b\";" } }, "$y: 2; @if true {$y: 3} @import \"c\"; $y: 4; @include m; d{y:$y}", "b {\n  y: 4;\n}\n\nd {\n  y: 4;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m {b {y: $y}} @mixin s {$y: 8 !global}" }, .{ "_c.scss", "@forward \"b\";" } }, "@function no() {@return false} $y: 2; @import \"c\"; @mixin k {k{y: $y}} @include k; $y: 3; @include k; @if no() {$y: 4} @include k; @if not no() {$y: 5} @include k; @include m; d{y:$y}", "k {\n  y: 2;\n}\n\nk {\n  y: 3;\n}\n\nk {\n  y: 3;\n}\n\nk {\n  y: 5;\n}\n\nb {\n  y: 3;\n}\n\nd {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @mixin m{b{y:$y}} @mixin s{$y: 8 !global}" }, .{ "_c.scss", "@forward \"b\";" } }, "@function no(){@return false} @function yes(){@return true} @import \"c\"; @include s; @if no() {$y: 3; e{y:$y}} d{y:$y} @include m;", "d {\n  y: 8;\n}\n\nb {\n  y: 8;\n}\n");
}

test "api: a module that `meta.load-css()` loads configures only what is not loaded yet" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; b {y: $y}" }, .{ "_c.scss", "@use \"b\" with ($y: 5);" }, .{ "_d.scss", "@use \"c\"; @use \"b\"; e {f: g}" } }, "@use \"sass:meta\"; @use \"c\"; @include meta.load-css(\"d\");", "b {\n  y: 5;\n}\n\nb {\n  y: 5;\n}\n\ne {\n  f: g;\n}\n");
    try expectFilesCompileError(&.{ .{ "_b.scss", "$y: 1 !default; b {y: $y}" }, .{ "_c.scss", "@forward \"b\";" }, .{ "_d.scss", "@use \"c\" with ($y: 5);" }, .{ "_e.scss", "@use \"d\"; e{f: g}" } }, "@use \"sass:meta\"; @use \"b\"; @include meta.load-css(\"e\");", "This module was already loaded, so it can't be configured using \"with\".");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; b {y: $y}" }, .{ "_c.scss", "@forward \"b\" with ($y: 5 !default);" } }, "@use \"sass:meta\"; @use \"c\"; @use \"b\"; @include meta.load-css(\"c\");", "b {\n  y: 5;\n}\n\nb {\n  y: 5;\n}\n");
}

test "api: the variables that an `@import` passes to forwarded modules" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z} @function n() {@return null} @mixin s {$z: 7 !global} @function map() {@return (a: 5, b: (c 5))}" }, .{ "_c.scss", "@forward \"b\"" } }, "@function g() {@return 5} $y: g(); @import \"c\"; d{y: $y}", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nd {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z}" }, .{ "_c.scss", "@use \"b\"" } }, "@function g() {@return 5} $y: g(); @import \"c\"; d{y: $y}", "b {\n  y: 1;\n}\n\nd {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z}" }, .{ "_c.scss", "@forward \"b\"" } }, "@function g($x) {@return $x} $y: g(5); @import \"c\"; $y: g(6); @import \"c\"; d{y: $y}", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nb {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nd {\n  y: 6;\n}\n");
    // The official CLI writes no blank line here.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z}" }, .{ "_c.scss", "@forward \"b\"" } }, "@function g($x) {@return $x} q{$y: g(5); @import \"c\"; y: $y}", "q b {\n  t: yes;\n}\n\nq b {\n  y: 5;\n}\n\nq {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z}" }, .{ "_c.scss", "@forward \"b\"" } }, "@function g() {@return null} $y: g(); @import \"c\"; d{y: $y}", "b {\n  y: 1;\n}\n\nd {\n  y: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "$z: 5; @function f() {@return $z}" }, .{ "_c.scss", "@forward \"b\"" } }, "@mixin s {$y: 5 !global} @import \"c\"; d{y: $y}", "b {\n  y: 1;\n}\n\nd {\n  y: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "@function f() {@return 5}" }, .{ "_c.scss", "$y: 7; @forward \"b\"" } }, "$y: 5; @import \"c\"; d{y: $y}", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n\nd {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "@function f() {@return 5}" }, .{ "_c.scss", "$y: 7 !default; @forward \"b\"" } }, "$y: 5; @import \"c\"; d{y: $y}", "b {\n  y: 1;\n}\n\nd {\n  y: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "@function f() {@return 5}" }, .{ "_c.scss", "@forward \"b\"" } }, "@use \"b\"; $y: 5; @import \"c\"; d{y: $y}", "b {\n  y: 1;\n}\n\nb {\n  y: 1;\n}\n\nd {\n  y: 1;\n}\n");
    // The official CLI writes no blank line here.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_f.scss", "@function f() {@return 5}" }, .{ "_c.scss", "@forward \"b\"" } }, "$y: 2; q{$y: 5; @import \"c\"; y: $y} d{y: $y}", "q b {\n  t: yes;\n}\n\nq b {\n  y: 5;\n}\n\nq {\n  y: 5;\n}\n\nd {\n  y: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_b0.scss", "@forward \"b\"" }, .{ "_c.scss", "@forward \"b\" with ($no: 1)" } }, "$v: 1; @import \"c\"; ", "b {\n  y: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_b0.scss", "@forward \"b\"" }, .{ "_c.scss", "@forward \"b\" with ($no: 1 !default)" } }, "$y: 5; @import \"c\"; ", "b {\n  t: yes;\n}\n\nb {\n  y: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_b0.scss", "@forward \"b\"" }, .{ "_c.scss", "@forward \"b\" with ($y: 5 !default)" } }, "$v: 1; @import \"b0\"; @import \"c\"; ", "b {\n  y: 1;\n}\n\nb {\n  y: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_c.scss", "@forward \"e\"" }, .{ "_e.scss", "@forward \"b\" with ($no: 1 !default)" } }, "$v: 1; @import \"c\";", "b {\n  y: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; @if $y == 5 {b{t: yes}} b{y: $y}" }, .{ "_c.scss", "@forward \"b\" as p-* with ($no: 1 !default)" } }, "$p-v: 1; @import \"c\";", "b {\n  y: 1;\n}\n");
}

test "api: the members that an imported file forwards" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default; a{x: $x}" }, .{ "_b.scss", "$x: 3 !default; @forward \"a\";" } }, "@import \"b\"; c{x: $x}", "a {\n  x: 1;\n}\n\nc {\n  x: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default; a{x: $x}" }, .{ "_b.scss", "@forward \"a\"; $x: 3 !default;" } }, "@import \"b\"; c{x: $x}", "a {\n  x: 1;\n}\n\nc {\n  x: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1; a{x: $x}" }, .{ "_b.scss", "$x: 3; @forward \"a\"; b{x: $x}" } }, "@import \"b\"; c{x: $x}", "a {\n  x: 1;\n}\n\nb {\n  x: 3;\n}\n\nc {\n  x: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1; a{x: $x}" }, .{ "_b.scss", "$x: 3; @forward \"a\"; b{x: $x}" } }, "q{@import \"b\"; x: $x}", "q a {\n  x: 1;\n}\nq b {\n  x: 3;\n}\nq {\n  x: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; $z: 1; @function f() {@return b} @mixin m {m: b} b{y: $y}" }, .{ "_c.scss", "@forward \"b\"; c{y: f()}" } }, "@import \"c\"; d{y: f()}", "b {\n  y: 1;\n}\n\nc {\n  y: f();\n}\n\nd {\n  y: b;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; $z: 1; @function f() {@return b} @mixin m {m: b} b{y: $y}" }, .{ "_c.scss", "@forward \"b\"; @function f() {@return c} c{y: f()}" } }, "@import \"c\"; d{y: f()}", "b {\n  y: 1;\n}\n\nc {\n  y: c;\n}\n\nd {\n  y: b;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; $z: 1; @function f() {@return b} @mixin m {m: b} b{y: $y}" }, .{ "_c.scss", "@forward \"b\"; @mixin m {m: c} c{@include m}" } }, "@import \"c\"; d{@include m}", "b {\n  y: 1;\n}\n\nc {\n  m: c;\n}\n\nd {\n  m: b;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; $z: 1; @function f() {@return b} @mixin m {m: b} b{y: $y}" }, .{ "_c.scss", "@forward \"b\"" } }, "@import \"c\"; $y: 3 !default; $w: 3 !default; d{y: $y $w}", "b {\n  y: 1;\n}\n\nd {\n  y: 1 3;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 1 !default; $z: 1; @function f() {@return b} @mixin m {m: b} b{y: $y}" }, .{ "_c.scss", "@forward \"b\"; c{e: variable-exists(y) function-exists(f) mixin-exists(m)}" } }, "@import \"c\"; d{e: variable-exists(y) function-exists(f) mixin-exists(m)}", "b {\n  y: 1;\n}\n\nc {\n  e: false false false;\n}\n\nd {\n  e: true true true;\n}\n");
}

test "api: a nested import of a file that loads modules sets the global variables" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$w: 1" }, .{ "_a.scss", "@use \"sass:math\"; $x: 5 ; a{x: $x}" } }, "$x: 2; n{@import \"a\"; i{x: inspect($x)}} @if variable-exists(x) {end{x: inspect($x)}}", "n a {\n  x: 5;\n}\nn i {\n  x: 5;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$w: 1" }, .{ "_a.scss", "@use \"sass:math\"; $x: 5 !default; a{x: $x}" } }, "$x: 2; n{@import \"a\"; i{x: inspect($x)}} @if variable-exists(x) {end{x: inspect($x)}}", "n a {\n  x: 2;\n}\nn i {\n  x: 2;\n}\n\nend {\n  x: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$w: 1" }, .{ "_a.scss", "@forward \"b\"; $x: 5 ; a{x: $x}" } }, "$x: 2; n{@import \"a\"; i{x: inspect($x)}} @if variable-exists(x) {end{x: inspect($x)}}", "n a {\n  x: 5;\n}\nn i {\n  x: 5;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$w: 1" }, .{ "_a.scss", "@use \"sass:math\"; $x: 5 ; a{x: $x}" } }, "$x: 2; n{$x: 3; @import \"a\"; i{x: inspect($x)}} @if variable-exists(x) {end{x: inspect($x)}}", "n a {\n  x: 5;\n}\nn i {\n  x: 5;\n}\n\nend {\n  x: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$w: 1" }, .{ "_a.scss", "@use \"sass:math\"; $x: 5 !default; a{x: $x}" } }, "$x: null; n{@import \"a\"; i{x: inspect($x)}} @if variable-exists(x) {end{x: inspect($x)}}", "n a {\n  x: 5;\n}\nn i {\n  x: 5;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "@use \"sass:math\"; @if true {$x: 5} a{x: $x}" }}, "$x: 2; n{@import \"a\"; i{x: inspect($x)}} end{x: inspect($x)}", "n a {\n  x: 5;\n}\nn i {\n  x: 5;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_c.scss", "$x: 5" }, .{ "_a.scss", "@use \"sass:math\"; @import \"c\"; a{x: $x}" } }, "$x: 2; n{@import \"a\"; i{x: inspect($x)}} end{x: inspect($x)}", "n a {\n  x: 5;\n}\nn i {\n  x: 5;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_c.scss", "@use \"sass:math\"; $x: 5" }, .{ "_a.scss", "@import \"c\"; a{x: $x}" } }, "$x: 2; n{@import \"a\"; i{x: inspect($x)}} end{x: inspect($x)}", "n a {\n  x: 5;\n}\nn i {\n  x: 5;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_v.scss", "$x: 2" }, .{ "_f.scss", "@forward \"v\"" }, .{ "_a.scss", "@use \"sass:math\"; $x: 5" } }, "@import \"f\"; n{@import \"a\"; i{x: inspect($x)}} end{x: inspect($x)}", "n i {\n  x: 5;\n}\n\nend {\n  x: 2;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "@use \"sass:math\"; $x: $x + 1; a{x: $x}" }}, "$x: 2; n{@import \"a\"; i{x: inspect($x)}}n{@import \"a\"; i{x: inspect($x)}} end{x: inspect($x)}", "n a {\n  x: 3;\n}\nn i {\n  x: 3;\n}\n\nn a {\n  x: 4;\n}\nn i {\n  x: 4;\n}\n\nend {\n  x: 4;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "@use \"sass:math\"; $x: 5;" }}, "$x: 2; n{@import \"a\"; $x: 7; i{x: $x}} end{x: inspect($x)}", "n i {\n  x: 7;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "@use \"sass:math\"; @each $i in 1 2 {$x: $x + $i}" }}, "$x: 2; n{@import \"a\"; i{x: inspect($x)}} end{x: inspect($x)}", "n i {\n  x: 5;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "@use \"sass:math\"; $x: 5;" }}, "$x: 2; @mixin r {r{x: $x}} n{@import \"a\"; @include r} end{x: inspect($x)}", "n r {\n  x: 5;\n}\n\nend {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "@use \"sass:math\"; $x: 5;" }}, "$x: 2; n{@import \"a\"; i{x: inspect($x)}} @if $x == 5 {y{a: b}} $y: $x + 1; y{y: $y}", "n i {\n  x: 5;\n}\n\ny {\n  a: b;\n}\n\ny {\n  y: 6;\n}\n");
}

test "api: a module comes once in what an `@import` writes" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "b{y: z}" }, .{ "_m.scss", "@forward \"b\"; m{q: r}" }, .{ "_a.scss", "@forward \"b\"; @forward \"m\"" } }, "@import \"a\"", "b {\n  y: z;\n}\n\nm {\n  q: r;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 2 !default; b{y: $y}" }, .{ "_m.scss", "@use \"b\" with ($y: 5); m{q: r}" }, .{ "_a.scss", "@forward \"m\"; @forward \"b\"" } }, "@import \"a\"", "b {\n  y: 5;\n}\n\nm {\n  q: r;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 2 !default; b{y: $y}" }, .{ "_m.scss", "@use \"b\"; m{q: r}" }, .{ "_a.scss", "@forward \"m\"; @forward \"b\"" } }, "@import \"a\"", "b {\n  y: 2;\n}\n\nm {\n  q: r;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "$y: 2 !default; b{y: $y}" }, .{ "_m.scss", "@use \"b\"; m{q: r}" }, .{ "_a.scss", "@forward \"m\"; @forward \"b\"" } }, "@import \"a\"; @import \"a\"", "b {\n  y: 2;\n}\n\nm {\n  q: r;\n}\n\nb {\n  y: 2;\n}\n\nm {\n  q: r;\n}\n");
    // The official CLI writes no blank line here.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "b{y: z}" }, .{ "_m.scss", "@use \"b\"; m{q: r}" }, .{ "_x.scss", "@forward \"m\"; @forward \"b\"" }, .{ "_z.scss", "@use \"b\"; z{a: b}" } }, "q{@import \"x\"; @import \"z\"}", "q b {\n  y: z;\n}\n\nq m {\n  q: r;\n}\n\nq b {\n  y: z;\n}\nq z {\n  a: b;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "b{y: z}" }, .{ "_m.scss", "@use \"b\"; m{q: r}" }, .{ "_x.scss", "@forward \"b\"; @forward \"b\"" } }, "@import \"x\"", "b {\n  y: z;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "b{y: z}" }, .{ "_m.scss", "@use \"b\"; m{q: r}" }, .{ "_x.scss", "@use \"b\"; @forward \"b\"; @use \"m\"" } }, "@import \"x\"; @import \"x\"", "b {\n  y: z;\n}\n\nm {\n  q: r;\n}\n\nb {\n  y: z;\n}\n\nm {\n  q: r;\n}\n");
    // The official CLI writes no blank line here.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "b{y: z}" }, .{ "_m.scss", "@use \"b\"; m{q: r}" }, .{ "_x.scss", "@forward \"m\"; @forward \"b\"" } }, "a{b: c; @import \"x\"; d: e}", "a {\n  b: c;\n}\n\na b {\n  y: z;\n}\n\na m {\n  q: r;\n}\na {\n  d: e;\n}\n");
    // The official CLI writes no blank line here.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "b{y: z}" }, .{ "_e.scss", "$q: 1" }, .{ "_p.scss", "@mixin m{m{n: o}} b{y: z}" }, .{ "_u.scss", "@use \"b\"; m{q: r}" } }, "a{b: c; @import \"u\"; d: e}", "a {\n  b: c;\n}\n\na b {\n  y: z;\n}\na m {\n  q: r;\n}\na {\n  d: e;\n}\n");
    // The official CLI writes no blank line here.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "b{y: z}" }, .{ "_e.scss", "$q: 1" }, .{ "_p.scss", "@mixin m{m{n: o}} b{y: z}" }, .{ "_u.scss", "@use \"b\"; m{q: r}" } }, "a{b: c; g{h: i; @import \"u\"; j: k} d: e}", "a {\n  b: c;\n}\na g {\n  h: i;\n}\n\na g b {\n  y: z;\n}\na g m {\n  q: r;\n}\na g {\n  j: k;\n}\na {\n  d: e;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_b.scss", "b{y: z}" }, .{ "_e.scss", "$q: 1" }, .{ "_p.scss", "@mixin m{m{n: o}} b{y: z}" }, .{ "_u.scss", "@use \"b\"; m{q: r}" } }, "@mixin w{@content} a{b: c; @include w{@media z{l: n; @import \"u\"; d: e}}}", "a {\n  b: c;\n}\n@media z {\n  a {\n    l: n;\n  }\n  a b {\n    y: z;\n  }\n  a m {\n    q: r;\n  }\n  a {\n    d: e;\n  }\n}\n");
    // The official CLI writes no blank line here.
    try expectFilesCompileTo(&.{ .{ "_b.scss", "b{y: z}" }, .{ "_e.scss", "$q: 1" }, .{ "_p.scss", "@mixin m{m{n: o}} b{y: z}" }, .{ "_u.scss", "@use \"b\"; m{q: r}" } }, "a{b: c; /* t */ @import \"u\"; /* u */ d: e; g{h: i}}", "a {\n  b: c; /* t */\n}\n\na b {\n  y: z;\n}\na m {\n  q: r;\n}\na {\n  /* u */\n  d: e;\n}\na g {\n  h: i;\n}\n");
}

test "api: an empty at-rule or placeholder rule separates declarations" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{}, "a{b: c; @media screen {} d: e}", "a {\n  b: c;\n}\na {\n  d: e;\n}\n");
    try expectFilesCompileTo(&.{}, "a{b: c; @media screen {%x{y: z}} d: e}", "a {\n  b: c;\n}\na {\n  d: e;\n}\n");
    try expectFilesCompileTo(&.{}, "a{b: c; @supports (x: y) {} d: e}", "a {\n  b: c;\n}\na {\n  d: e;\n}\n");
    try expectFilesCompileTo(&.{}, "a{b: c; &:hover {} d: e} a{b: c; &:hover {$q: 1} d: e} a{b: c; %x {y: z} d: e}", "a {\n  b: c;\n}\na {\n  d: e;\n}\n\na {\n  b: c;\n}\na {\n  d: e;\n}\n\na {\n  b: c;\n}\na {\n  d: e;\n}\n");
    try expectFilesCompileTo(&.{}, "@mixin m {@media screen {@content}} a{b: c; @include m {} d: e; @include m {f: null} g: h}", "a {\n  b: c;\n}\na {\n  d: e;\n}\na {\n  g: h;\n}\n");
    try expectFilesCompileTo(&.{}, "@media print{a{b: c; @media screen {} d: e}} a{@media screen{} d: e; f: g} a{b: c; @media screen{}}", "@media print {\n  a {\n    b: c;\n    d: e;\n  }\n}\na {\n  d: e;\n  f: g;\n}\n\na {\n  b: c;\n}\n");
}

test "api: compressed output writes colors as the official CLI does" {
    // Verified with the official CLI.
    const css = try compileSourceToCss(std.testing.allocator, "@use \"sass:color\"; a {p0: oklch(50% 0.1 20deg); p1: lch(50% 0.5 none / 0.5); p2: lab(none 0.5 -0.5); p3: color(srgb 0.5 0.25 none / 50%); p4: hsl(none 20% 30%); p5: hwb(none 20% 30%); p6: color.to-space(red, lab); p7: color.to-space(rgb(10 200 30 / 0.5), oklab); p8: color.to-space(red, hsl); p9: lab(150% 0 0); p10: color.change(oklch(50% 0.1 20deg), $lightness: 120%); p11: oklch(100% 0.4 0.5turn);}", "entry.scss", &.{}, .{ .quiet = true, .output_style = .compressed });
    defer std.testing.allocator.free(css);
    try std.testing.expectEqualStrings("a{p0:oklch(.5 .1 20);p1:lch(50 .5 none/.5);p2:lab(none .5 -0.5);p3:color(srgb .5 .25 none/.5);p4:hsl(none 20% 30%);p5:hwb(none 20% 30%);p6:lab(54.2905414047 80.8049281704 69.8909647686);p7:oklab(.722823804 -.1909049345 .1429990962/.5);p8:red;p9:lab(100 0 0);p10:color-mix(in oklch,color(xyz 1.8555234315 1.6778955374 1.5435312848)100%,red);p11:oklch(1 .4 180)}\n", css);
}

test "api: a loop's variable that an import then forwards" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_m.scss", "$v: 1;\n" }, .{ "_x.scss", "@forward \"m\";\n" } }, "@each $i in 1 2 {$v: $i !default; b {p: $v}}\n@import \"x\";\n", "b {\n  p: 1;\n}\n\nb {\n  p: 1;\n}\n");
}

test "api: a default that calls an undefined function of a module fails only when used" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 1;\n" }}, "@use \"a\";\n@mixin m($p: a.foo()) {b {p: $p}}\nc {d: e}\n", "c {\n  d: e;\n}\n");
    try expectFilesCompileTo(&.{.{ "_a.scss", "$x: 1;\n" }}, "@use \"a\";\n@function m($p: a.foo()) {@return 1}\nc {d: m(2)}\n", "c {\n  d: 1;\n}\n");
    try expectFilesCompileError(&.{.{ "_a.scss", "$x: 1;\n" }}, "@use \"a\";\n@mixin m($p: a.foo()) {b {p: $p}}\nc {d: e}\n@include m;\n", "Undefined function.");
}

test "api: a list folded for one file of a batch outlives it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var paths: [12][]const u8 = undefined;
    for (&paths, 0..) |*path, i| {
        const name = try alloc.print("f{d}.scss", .{i});
        try writeApiTmpFileAll(&tmp_dir, name, "@use \"sass:list\";\n$l: list.append((a b), c);\n$m: (list.append($l, d), (e f));\na {b: list.length($m) $l}\n");
        path.* = try zsass_io.realPathAlloc(tmp_dir.dir, name, alloc);
    }
    const results = try compileFiles(std.testing.allocator, &paths, .{ .quiet = true, .jobs = 1 });
    defer {
        for (results) |*r| r.deinit(std.testing.allocator);
        std.testing.allocator.free(results);
    }
    for (results) |r| try std.testing.expectEqualStrings("a {\n  b: 2 a b c;\n}\n", r.css orelse return error.TestUnexpectedResult);
}

test "api: a module that runs again takes the values it was configured with" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_o.scss", "$a: 1px !default;\n$b: $a + 1 !default;\nd {e: $a $b}\n" }}, "@use \"sass:meta\";\n$m: meta.load(\"o\", $with: (a: 3px));\n@include meta.css($m);\n", "d {\n  e: 3px 4px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_u.scss", "$a: 1px !default;\nu {a: $a}\n" }, .{ "_o.scss", "@forward \"u\";\n$b: 2pt !default;\nd {e: $b}\n" } }, "@use \"sass:meta\";\n$n: 1em; $k: 7vw;\n$m: meta.load(\"o\", $with: (a: 3px, b: 1px 2em));\n@include meta.css($m);\nx {y: $k}\n@include meta.css($m);\n", "u {\n  a: 3px;\n}\n\nd {\n  e: 1px 2em;\n}\n\nx {\n  y: 7vw;\n}\n\nu {\n  a: 3px;\n}\n\nd {\n  e: 1px 2em;\n}\n");
    try expectFilesCompileTo(&.{.{ "_o.scss", "$a: 1px;\n@mixin s {$a: 9em !global}\n@function g() {@return $a}\nd {e: $a}\n" }}, "@use \"sass:meta\";\n@use \"o\";\n@include o.s;\n$m: meta.load(\"o\");\n@include meta.css($m);\nx {y: o.g()}\n", "d {\n  e: 1px;\n}\n\nd {\n  e: 1px;\n}\n\nx {\n  y: 9em;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_o.scss", "$a: 1px !default;\nd {e: $a}\n" }, .{ "_p.scss", "@use \"o\";\nf {g: o.$a}\n" } }, "@use \"sass:meta\";\n$k: 7vw;\n@include meta.load-css(\"o\", $with: (a: 3em));\n@include meta.load-css(\"p\");\n", "d {\n  e: 3em;\n}\n\nd {\n  e: 3em;\n}\n\nf {\n  g: 3em;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_o.scss", "$a: 1px !default;\nd {e: $a}\n" }, .{ "_p.scss", "@use \"o\";\nf {g: o.$a}\n" }, .{ "_q.scss", "@use \"sass:meta\";\n$r: 5vw;\n@include meta.load-css(\"p\");\n" } }, "@use \"o\" with ($a: (1px 2em));\n@use \"sass:meta\";\n$k: 7vw;\n@include meta.load-css(\"q\");\n", "d {\n  e: 1px 2em;\n}\n\nd {\n  e: 1px 2em;\n}\n\nf {\n  g: 1px 2em;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_o.scss", "$a: 1px !default;\nd {e: $a}\n" }, .{ "_p.scss", "@use \"o\";\nf {g: o.$a}\n" } }, "@use \"sass:meta\";\n@include meta.load-css(\"o\", $with: (a: null));\n@include meta.load-css(\"p\");\n", "d {\n  e: 1px;\n}\n\nd {\n  e: 1px;\n}\n\nf {\n  g: 1px;\n}\n");
}

test "api: a module that runs again more than once, or in a nested meta.load-css(), keeps what others assigned" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "@use \"a\";\na.$x: 5;\n" }, .{ "_c.scss", "@use \"b\";\n@use \"a\";\n@forward \"a\";\nq {p: a.$x}\n" } }, "@use \"sass:meta\";\n@use \"c\";\n@include meta.load-css(\"c\");\n", "q {\n  p: 5;\n}\n\nq {\n  p: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_i.scss", "@use \"a\";\n" }, .{ "_c.scss", "@use \"a\";\na.$x: 5;\n@import \"i\";\nq {p: a.$x}\n" } }, "@use \"sass:meta\";\n@use \"c\";\n@include meta.load-css(\"c\");\n", "q {\n  p: 5;\n}\n\nq {\n  p: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_d.scss", "@use \"a\";\na.$x: 9;\n" }, .{ "_c.scss", "@use \"sass:meta\";\n@use \"a\";\n@include meta.load-css(\"d\");\nq {p: a.$x}\n" } }, "@use \"sass:meta\";\n@use \"c\";\n@include meta.load-css(\"c\");\n", "q {\n  p: 9;\n}\n\nq {\n  p: 9;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1; @function g() {@return $x}\n" }, .{ "_s.scss", "@use \"a\"; a.$x: 5;\n" }, .{ "_f.scss", "@forward \"a\";\n" }, .{ "_c.scss", "@use \"s\"; @use \"f\"; q {p: f.g()}\n" }, .{ "_i.scss", "@use \"c\";\n" } }, "@use \"c\";\n@import \"i\";\n", "q {\n  p: 5;\n}\n\nq {\n  p: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1; @function g() {@return $x} q {s: t}\n" }, .{ "_b.scss", "@use \"a\"; a.$x: 5;\n" }, .{ "_m.scss", "@use \"sass:meta\"; @include meta.load-css(\"b\");\n" } }, "@use \"m\"; @use \"a\"; r {p: a.g()}\n", "q {\n  s: t;\n}\n\nq {\n  s: t;\n}\n\nr {\n  p: 5;\n}\n");
}

test "api: a file that meta.load-css() reads configures a module for good" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_o.scss", "$a: 1px !default; d {e: $a}\n" }, .{ "_m.scss", "@use \"o\" with ($a: 3px);\n" }, .{ "_p.scss", "@use \"o\"; f {g: o.$a}\n" } }, "@use \"sass:meta\";\n@include meta.load-css(\"m\");\n@include meta.load-css(\"p\");\n@include meta.load-css(\"o\");\n", "d {\n  e: 3px;\n}\n\nd {\n  e: 3px;\n}\n\nf {\n  g: 3px;\n}\n\nd {\n  e: 3px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_o.scss", "$a: 1px !default; d {e: $a}\n" }, .{ "_m.scss", "@use \"o\" with ($a: 3px);\n" }, .{ "_p.scss", "@use \"o\"; f {g: o.$a}\n" } }, "@use \"sass:meta\";\n@include meta.load-css(\"m\");\n@import \"p\";\n", "d {\n  e: 3px;\n}\n\nd {\n  e: 3px;\n}\n\nf {\n  g: 3px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_o.scss", "$y: 65; $y: 80px !default; d {e: $y}\n" }, .{ "_p.scss", "@use \"o\";\n" } }, "@use \"o\" with ($y: 61px);\n@use \"sass:meta\";\n@include meta.load-css(\"p\");\n@include meta.load-css(\"o\");\n", "d {\n  e: 61px;\n}\n\nd {\n  e: 61px;\n}\n\nd {\n  e: 61px;\n}\n");
    try expectFilesCompileTo(&.{.{ "_o.scss", "$y: 65; $y: 80px !default; d {e: $y}\n" }}, "@use \"sass:meta\";\n$m: meta.load(\"o\", $with: (y: 61px));\n@include meta.css($m);\n", "d {\n  e: 61px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1px !default;\na { p: $x }\n" }, .{ "_b.scss", "@forward \"a\" with ($x: 2px !default);\n" } }, "@use \"sass:meta\";\n@use \"b\" with ($x: 7px);\n@include meta.load-css(\"b\");\n", "a {\n  p: 7px;\n}\n\na {\n  p: 7px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1px !default;\na { p: $x }\n" }, .{ "_b.scss", "@forward \"a\" with ($x: 2px !default);\n" } }, "@use \"sass:meta\";\n@include meta.load-css(\"b\", $with: (x: null));\n@include meta.load-css(\"b\");\n", "a {\n  p: 2px;\n}\n\na {\n  p: 2px;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_u.scss", "$a: 0 !default; u {a: $a}\n" }, .{ "_o.scss", "@forward \"u\" with ($a: 1px !default);\n" } }, "@use \"sass:meta\";\n$m: meta.load(\"o\", $with: (a: 3px));\n@include meta.css($m);\n", "u {\n  a: 3px;\n}\n");
}

test "api: a `with` clause passes the modules that forward a redeclared variable" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\n" }, .{ "_c.scss", "@forward \"a\" with ($x: 2); $x: 3 !default; c {x: $x}\n" }, .{ "_d.scss", "@forward \"c\";\n" }, .{ "_e.scss", "@forward \"d\"; $x: 5 !default; e {x: $x}\n" } }, "@use \"e\" with ($x: 7);\n", "c {\n  x: 7;\n}\n\ne {\n  x: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\n" }, .{ "_c.scss", "@forward \"a\" with ($x: 2); $x: 3; c {x: $x}\n" }, .{ "_e.scss", "@forward \"c\"; $x: 5 !default; e {x: $x}\n" } }, "@use \"e\" with ($x: 7);\n", "c {\n  x: 3;\n}\n\ne {\n  x: 7;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1 !default;\na { p: $x }\n" }, .{ "_b.scss", "@forward \"a\";\n$x: 3 !default;\n" }, .{ "_c.scss", "@forward \"b\";\n$x: 4 !default;\n" } }, "@use \"c\" with ($x: 7);\nr { p: c.$x }\n", "a {\n  p: 7;\n}\n\nr {\n  p: 4;\n}\n");
}

test "api: variables that meta.load-css() changes, or that change before it, are not folded" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$z: 1;\n" }, .{ "_b.scss", "@use \"a\";\na.$z: 5;\n" } }, "@use \"sass:meta\";\n@use \"a\";\n@include meta.apply(meta.get-mixin(\"load-css\", $module: \"meta\"), \"b\");\n@if a.$z == 1 {r {p: one}} @else {r {p: five}}\n", "r {\n  p: five;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "$q: 0 !default; s {q: $q}\n" }, .{ "_c.scss", "@use \"a\"; a.$x: 5; @use \"b\" with ($q: a.$x);\n" } }, "@use \"sass:meta\";\n@include meta.load-css(\"c\");\n", "s {\n  q: 5;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_c.scss", "@use \"a\"; @if a.$x == 1 {s {p: one}} @else {s {p: other}}\n$y: a.$x; @if $y == 1 {s {p: one}} @else {s {p: other}}\n" } }, "@use \"sass:meta\"; @use \"a\";\na.$x: 7;\n@include meta.load-css(\"c\");\n", "s {\n  p: other;\n}\n\ns {\n  p: other;\n}\n");
}

test "api: a default that calls an undefined built-in function fails only when used" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:math\";\n@mixin m($p: math.foo()) { b { p: $p; } }\nc { d: e; }\n", "c {\n  d: e;\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\";\n@mixin m($p: math.foo()) { b { p: $p; } }\nc { d: e; }\n@include m;\n", "/tmp/in.scss", "Undefined function.");
}

test "api: a mixin or function in a block sees the variables the block sets after it" {
    // Verified with the official CLI.
    try expectCompilesTo("r {@mixin m {p: $a} $a: 24; @include m}\n", "r {\n  p: 24;\n}\n");
    try expectCompilesTo("$a: 1; r {@mixin m {p: $a} @include m; $a: 24; @include m} s {p: $a}\n", "r {\n  p: 1;\n  p: 24;\n}\n\ns {\n  p: 1;\n}\n");
    try expectCompilesTo("$a: 1; r {@function f() {@return $a} p: f(); $a: 24; q: f()}\n", "r {\n  p: 1;\n  q: 24;\n}\n");
    try expectCompilesTo("$a: 1; r {@mixin m {$a: 5; p: $a} $a: 24; @include m; q: $a} s {q: $a}\n", "r {\n  p: 5;\n  q: 5;\n}\n\ns {\n  q: 1;\n}\n");
    try expectCompilesTo("r {@mixin m($b: $a) {p: $b} $a: 24; @include m}\n", "r {\n  p: 24;\n}\n");
    try expectCompilesTo("r {@mixin m {p: $a} $a: 24; s {$a: 3; @include m}}\n", "r s {\n  p: 3;\n}\n");
    try expectCompilesTo("r {@mixin m {p: $a_b} $a-b: 24; @include m}\n", "r {\n  p: 24;\n}\n");
    try expectCompilesTo("$a: null; r {@mixin m {p: $a} $a: 24 !default; @include m; q: $a} s {p: a $a}\n", "r {\n  p: 24;\n  q: 24;\n}\n\ns {\n  p: a;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; r {@mixin m {p: meta.variable-exists(\"a\")} @include m; $a: 24; @include m}\n", "r {\n  p: false;\n  p: true;\n}\n");
    try expectCompilesTo("@media x {@mixin m {p {q: $a}} $a: 24; @include m}\n", "@media x {\n  p {\n    q: 24;\n  }\n}\n");
    try expectCompilesTo("@at-root {@mixin m {p {q: $a}} $a: 24; @include m}\n", "p {\n  q: 24;\n}\n");
    try expectCompileErrorMessage("r {@mixin m {p: $a} @include m; $a: 24}\n", "/tmp/in.scss", "Undefined variable.");
    try expectCompileErrorMessage("r {@mixin m {p: $a} s {$a: 24; @include m}}\n", "/tmp/in.scss", "Undefined variable.");
    try expectCompileErrorMessage("r {@mixin m {p: $a} $a: 24} s {p: $a}\n", "/tmp/in.scss", "Undefined variable.");
}

test "api: a mixin or function in a block sees the variables a file imported there sets after it" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_y.scss", "@mixin m {p: $a} $a: 24;\n" }}, "$a: 1; r {@import \"y\"; @include m; s {@include m}} t {p: $a}\n", "r {\n  p: 24;\n}\nr s {\n  p: 24;\n}\n\nt {\n  p: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_u.scss", "$z: 1;\n" }, .{ "_x.scss", "@use \"u\"; @mixin m {p: $a} $a: 24; @include m;\n" } }, "$a: 1; r {@import \"x\"} s {p: $a}\n", "r {\n  p: 24;\n}\n\ns {\n  p: 24;\n}\n");
}

test "api: a calculation with a unit product that is not one number is an operand" {
    // Verified with the official CLI.
    try expectCompilesTo("a {w: calc(100% - calc(var(--v) * 1px))}\n", "a {\n  w: calc(100% - var(--v) * 1px);\n}\n");
    try expectCompilesTo("a {$x: calc(var(--v) * 1px); w: calc(1px + $x)}\n", "a {\n  w: calc(1px + var(--v) * 1px);\n}\n");
    try expectCompilesTo("a {w: calc(1px - (4em / 1px) * (var(--v) + 1px))}\n", "a {\n  w: calc(1px - 4em / 1px * (var(--v) + 1px));\n}\n");
    try expectCompileErrorMessage("a {w: calc(1% + calc(2px * 1px))}\n", "/tmp/in.scss", "Number calc(2px * 1px) isn't compatible with CSS calculations.");
    try expectCompileErrorMessage("a {w: calc(1px - (4em / 1px))}\n", "/tmp/in.scss", "Number calc(4em / 1px) isn't compatible with CSS calculations.");
}

test "api: a number of a complex unit after `/` in a calculation is in parentheses" {
    // Verified with the official CLI.
    try expectCompilesTo("a {w: calc((1px + 3vw) / (4% / 1in))}\n", "a {\n  w: calc((1px + 3vw) / (4% / 1in));\n}\n");
    try expectCompilesTo("a {w: calc(var(--v) / (4em * 2%))}\n", "a {\n  w: calc(var(--v) / (8em * 1%));\n}\n");
    try expectCompilesTo("a {w: calc((1px + 3vw) * (4em / 2%))}\n", "a {\n  w: calc((1px + 3vw) * 2em / 1%);\n}\n");
}

test "api: nested negated media queries count repeated conditions" {
    // Verified with the official CLI.
    try expectCompilesTo("@media not screen and (a) and (b) {@media not screen and (a) and (a) {a {b: c}}}\n", "@media not screen and (a) and (b) {\n  @media not screen and (a) and (a) {\n    a {\n      b: c;\n    }\n  }\n}\n");
    try expectCompilesTo("@media not screen and (a) and (a) {@media not screen and (a) and (b) {a {b: c}}}\n", "@media not screen and (a) and (b) {\n  a {\n    b: c;\n  }\n}\n");
    try expectCompilesTo("@media not screen and (a) and (a) {@media not screen and (a) {a {b: c}}}\n", "@media not screen and (a) and (a) {\n  a {\n    b: c;\n  }\n}\n");
    try expectCompilesTo("@media not SCREEN {@media not screen and (a) {a {b: c}}}\n", "@media not SCREEN and (a) {\n  a {\n    b: c;\n  }\n}\n");
}

test "api: a module that is not loaded for a conflict takes no configuration" {
    // Verified with the official CLI.
    try expectFilesCompileError(&.{ .{ "_a.scss", "$x: 1;\n" }, .{ "_b.scss", "$x: 2 !default;\n" }, .{ "_c.scss", "@forward \"a\"; @forward \"b\" with ($x: 40);\n" } }, "@use \"c\";\n", "Two forwarded modules both define a variable named $x.");
}

test "api: a call in a mixin or function finds the declaration that ran last" {
    // Verified with the official CLI.
    try expectCompilesTo("@function g() {@return 0} @function f() {@return g()} r {p: f() g()} @function g() {@return 2} s {p: f() g()}\n", "r {\n  p: 0 0;\n}\n\ns {\n  p: 2 2;\n}\n");
    try expectCompilesTo("@mixin g {p: 0} @mixin f {@include g} r {@include f} @mixin g {p: 2} s {@include f}\n", "r {\n  p: 0;\n}\n\ns {\n  p: 2;\n}\n");
    try expectCompilesTo("@mixin c {p: 1} @mixin b {@include c} @mixin a {@include b} r {@include a} @mixin c {p: 2} r {@include a}\n", "r {\n  p: 1;\n}\n\nr {\n  p: 2;\n}\n");
    try expectCompilesTo("@function g() {@return 1} @function f($x: g()) {@return $x} r {p: f()} @function g() {@return 2} r {p: f()}\n", "r {\n  p: 1;\n}\n\nr {\n  p: 2;\n}\n");
    try expectCompilesTo("@function a_b() {@return 1} @function f() {@return a-b()} r {p: f()} @function a-b() {@return 2} r {p: f() a_b()}\n", "r {\n  p: 1;\n}\n\nr {\n  p: 2 2;\n}\n");
    try expectCompilesTo("@mixin k {p: rgba(1, 2, 3, .5) min(1, 2)} r {@include k} @function rgba($a...) {@return x} @function min($a...) {@return m} s {@include k}\n", "r {\n  p: rgba(1, 2, 3, 0.5) 1;\n}\n\ns {\n  p: x m;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; @function f() {@return meta.call(meta.get-function(\"g\"))} @function g() {@return 1} r {p: f()} @function g() {@return 2} r {p: f()}\n", "r {\n  p: 1;\n}\n\nr {\n  p: 2;\n}\n");
    try expectCompilesTo("@mixin b {s {z: 1} w: 3} @mixin a {x: 1; @include b; y: 2} r {@include a} @mixin b {@media x {p: 2}} r {@include a}\n", "r {\n  x: 1;\n}\nr s {\n  z: 1;\n}\nr {\n  w: 3;\n  y: 2;\n}\n\nr {\n  x: 1;\n}\n@media x {\n  r {\n    p: 2;\n  }\n}\nr {\n  y: 2;\n}\n");
}

test "api: a call in a mixin or function finds the declaration of a file imported later" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@function g() {@return 0}\n@function f() {@return g()}\n@mixin mg {p: 0}\n@mixin mf {@include mg}\n" }, .{ "_b.scss", "@function g() {@return 7}\n" } }, "@import \"a\"; r {p: f() g(); @include mf} @import \"b\"; @mixin mg {p: 2} s {p: f() g(); @include mf}\n", "r {\n  p: 0 0;\n  p: 0;\n}\n\ns {\n  p: 7 7;\n  p: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@function g() {@return 0}\n@function f() {@return g()}\n@mixin mg {p: 0}\n@mixin mf {@include mg}\n" }, .{ "_b.scss", "@function g() {@return 7}\n" } }, "r {@function k() {@return g()} @import \"a\"; p: k(); @import \"b\"; p: k()}\n", "r {\n  p: 0;\n  p: 7;\n}\n");
}

test "api: a mixin or function in a block may be called before one that is declared later" {
    // Verified with the official CLI.
    try expectCompilesTo("r {@function f() {@return g()} p: f(); @function g() {@return 1} p: f()}\n", "r {\n  p: g();\n  p: 1;\n}\n");
    try expectCompilesTo("r {@mixin f {@include g} @mixin g {p: 1} @include f}\n", "r {\n  p: 1;\n}\n");
    try expectCompileErrorMessage("r {@mixin f {@include g} @include f; @mixin g {p: 1}}\n", "/tmp/in.scss", "Undefined mixin.");
    try expectCompilesTo("r {@function g() {@return 1} p: g()} @function g() {@return 2} s {p: g()}\n", "r {\n  p: 1;\n}\n\ns {\n  p: 2;\n}\n");
    try expectCompilesTo("@function g() {@return 0} r {@function f() {@return g()} p: f(); @function g() {@return 1} p: f()} s {p: g()}\n", "r {\n  p: 0;\n  p: 1;\n}\n\ns {\n  p: 0;\n}\n");
    try expectCompilesTo("r {@function g() {@return 0} @function f() {@return g()} s {@function g() {@return 1} p: f() g()} @function g() {@return 2} p: f() g()}\n", "r s {\n  p: 0 1;\n}\nr {\n  p: 2 2;\n}\n");
    try expectCompilesTo("r {@mixin k($x: g()) {p: $x} @include k; @function g() {@return 1} @include k}\n", "r {\n  p: g();\n  p: 1;\n}\n");
    try expectCompilesTo("r {@mixin f($x) {@include g; q: $x} $a: 24; @mixin g {p: $a; $a: 5} @include f(3); p: $a}\n", "r {\n  p: 24;\n  q: 3;\n  p: 5;\n}\n");
    try expectCompilesTo("@use \"sass:meta\"; r {@function f() {@return meta.function-exists(\"g\")} p: f(); @function g() {@return 1} p: f()}\n", "r {\n  p: false;\n  p: true;\n}\n");
    try expectCompilesTo("r {@mixin f {@include g {x: y}} @mixin g {p: 1; @content} @include f}\n", "r {\n  p: 1;\n  x: y;\n}\n");
}

test "api: a content block sets the variables of the rule it is in for the mixins there" {
    // Verified with the official CLI.
    try expectCompilesTo("r {$a: 24; @mixin m {@content; p: $a} @include m {$a: 25} p: $a}\n", "r {\n  p: 25;\n  p: 25;\n}\n");
    try expectCompilesTo("r {$a: 24; @mixin m {@each $i in 1 2 {@content; p: $a $i}} @include m {$a: $a + 1} p: $a}\n", "r {\n  p: 25 1;\n  p: 26 2;\n  p: 26;\n}\n");
    try expectCompilesTo("@mixin t {@content} r {$a: 24; @mixin m {@include t {$a: 26; q: $a} p: $a} @include m; p: $a}\n", "r {\n  q: 26;\n  p: 26;\n  p: 26;\n}\n");
    try expectCompilesTo("@mixin t {@content} @mixin m($n) {$a: $n; @include t {$a: $a + 10; @if $n > 0 {@include m($n - 1)}} p: $a} r {@include m(2)}\n", "r {\n  p: 10;\n  p: 11;\n  p: 12;\n}\n");
}

test "api: a content block may not declare a mixin or function" {
    // Verified with the official CLI.
    try expectCompileErrorMessage("@mixin t {@content} @include t {@mixin m {p: 1}}\n", "/tmp/in.scss", "Mixins may not contain mixin declarations.");
    try expectCompileErrorMessage("@mixin t {@content} r {@include t {@if true {@function m() {@return 1}}}}\n", "/tmp/in.scss", "Mixins may not contain function declarations.");
    try expectCompileErrorMessage("@if false {@include t {@function m() {@return 1}}}\n", "/tmp/in.scss", "Mixins may not contain function declarations.");
    try expectCompileErrorMessage("@if true {a {b: c}} @else {@mixin m {p: 1}}\n", "/tmp/in.scss", "Mixins may not be declared in control directives.");
}

test "api: a mixin or function in a block sees the variables a file imported after it sets" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_y.scss", "$a: 24;\n" }}, "$a: 9; r {@mixin k {q: $a} @include k; @import \"y\"; @include k} s {p: $a}\n", "r {\n  q: 9;\n  q: 24;\n}\n\ns {\n  p: 9;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_u.scss", "$z: 1;\n" }, .{ "_x.scss", "@use \"u\"; $a: 24;\n" } }, "$a: 9; r {@mixin k {q: $a} @import \"x\"; @include k; p: $a} s {p: $a}\n", "r {\n  q: 24;\n  p: 24;\n}\n\ns {\n  p: 24;\n}\n");
    try expectFilesCompileTo(&.{.{ "_y.scss", "$a: 24;\n" }}, "@use \"sass:meta\"; r {@function k() {@return meta.variable-exists(\"a\")} p: k(); @import \"y\"; p: k()}\n", "r {\n  p: false;\n  p: true;\n}\n");
}

test "api: a mixin or function that an import forwards replaces the one declared in its scope" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "r {@mixin g {p: 1} @function h() {@return 1} @import \"x\"; @include g; q: h()}\n", "r {\n  p: 2;\n  q: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "r {@mixin g {p: 1} @function h() {@return 1} s {@import \"x\"; @include g; q: h()} q: h()}\n", "r s {\n  p: 1;\n  q: 1;\n}\nr {\n  q: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "@function h() {@return 1} r {@import \"x\"; q: h()} s {q: h()}\n", "r {\n  q: 1;\n}\n\ns {\n  q: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "@function h() {@return 1} @function k() {@return h()} @function f($x: h()) {@return $x} @import \"x\"; r {q: k() h() f()} @function h() {@return 4} s {q: k() h()}\n", "r {\n  q: 2 2 2;\n}\n\ns {\n  q: 4 4;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" }, .{ "_b.scss", "@mixin g {p: 7}\n@function h() {@return 7}\n" }, .{ "_x2.scss", "@forward \"b\";\n" } }, "@mixin k {@include g} @import \"x\"; r {@include k} @import \"x2\"; s {@include k}\n", "r {\n  p: 2;\n}\n\ns {\n  p: 7;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "@use \"sass:meta\"; @function h() {@return 1} @function k($n) {@return meta.call(meta.get-function($n))} @import \"x\"; r {q: k(\"h\")} @function h() {@return 5} s {q: k(\"h\")}\n", "r {\n  q: 2;\n}\n\ns {\n  q: 5;\n}\n");
}

test "api: a default of a mixin or function in a block that fails does so when it is used" {
    // Verified with the official CLI.
    try expectCompilesTo("@use \"sass:math\"; r {@mixin m($p: math.$foo) {p: $p} @include m(1)}\n", "r {\n  p: 1;\n}\n");
    try expectCompileErrorMessage("@use \"sass:math\"; r {@mixin m($p: math.$foo) {p: $p} @include m}\n", "/tmp/in.scss", "Undefined variable.");
    try expectCompilesTo("r {@function m($p: nope.$x) {@return $p} p: m(1)}\n", "r {\n  p: 1;\n}\n");
    try expectCompilesTo("r {@function f($x: $missing, $y: 2) {@return $x $y} p: f(1, 9)}\n", "r {\n  p: 1 9;\n}\n");
}

test "api: a file that a content block imports may declare mixins and functions" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_c.scss", "@mixin c {p: 1}\n$v: 3;\n" }}, "@mixin w {@content} r {@include w {@import \"c\"; @include c; q: $v}}\n", "r {\n  p: 1;\n  q: 3;\n}\n");
}

test "api: a mixin or function that a block imports sees the variables set there after it" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_y.scss", "@mixin m {p: $a}\n" }, .{ "_w.scss", "$a: 25;\n" } }, "$a: 1; r {@import \"y\"; @include m; $a: 24; @include m} s {p: $a}\n", "r {\n  p: 1;\n  p: 24;\n}\n\ns {\n  p: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_y.scss", "@mixin m {p: $a}\n" }, .{ "_w.scss", "$a: 25;\n" } }, "r {@import \"y\"; @import \"w\"; @include m}\n", "r {\n  p: 25;\n}\n");
}

test "api: a lookup in a mixin or function finds a later declaration in every form" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_me.scss", "@forward \"sass:meta\";\n" }}, "@use \"me\"; @function g() {@return 1} @function f() {@return me.call(me.get-function(\"g\"))} @function g() {@return 2} r {p: f()}\n", "r {\n  p: 2;\n}\n");
    try expectCompilesTo("r {@function f() {@return pow(3)} @function pow($x) {@return $x * $x} p: f()}\n", "r {\n  p: 9;\n}\n");
    try expectCompileErrorMessage("@use \"sass:meta\"; @function f() {@return meta.function-exists(\"g\", $typo: null)} @function g() {@return 1} r {p: f()}\n", "/tmp/in.scss", "No parameter named $typo.");
    try expectCompileErrorMessage("@use \"sass:meta\"; @function f() {@return meta.mixin-exists(\"g\", false)} @mixin g {a: b} r {p: f()}\n", "/tmp/in.scss", "$module: false is neither a string nor a module reference.");
}

test "api: the mixins and functions a content block imports see its variables" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_lib.scss", "@mixin m {p: $a}\n@mixin set($v) {$a: $v}\n@function f() {@return g()}\n@function g() {@return 1}\n" }}, "@mixin w {@content} $a: 1; r {@include w {@import \"lib\"; @include m; $a: 24; @include m; q: f()} p: $a}\n", "r {\n  p: 1;\n  p: 24;\n  q: 1;\n  p: 1;\n}\n");
    try expectFilesCompileTo(&.{.{ "_lib.scss", "@mixin m {p: $a}\n@mixin set($v) {$a: $v}\n@function f() {@return g()}\n@function g() {@return 1}\n" }}, "@mixin w {@content} r {$a: 24; @include w {@import \"lib\"; @include m; @include set(3); @include m} p: $a}\n", "r {\n  p: 24;\n  p: 3;\n  p: 3;\n}\n");
    try expectFilesCompileTo(&.{.{ "_lib.scss", "@mixin m {p: $a}\n@mixin set($v) {$a: $v}\n@function f() {@return g()}\n@function g() {@return 1}\n" }}, "@mixin w {@each $i in 1 2 {@content($i)}} r {@include w using ($a) {@import \"lib\"; @include m}}\n", "r {\n  p: 1;\n  p: 2;\n}\n");
}

test "api: a rule stays open around an import that writes nothing" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "r {p: 1; @import \"x\"; q: 2}\n", "r {\n  p: 1;\n  q: 2;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "@mixin w {@content} r {p: 0; @include w {p: 1; @import \"x\"} q: 3}\n", "r {\n  p: 0;\n  p: 1;\n  q: 3;\n}\n");
}

test "api: an import in @at-root leaves the rule around it" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "r {@at-root t {@import \"x\"} q: 2}\n", "r {\n  q: 2;\n}\n");
}

test "api: a nested property may not have an import or a declaration of a mixin" {
    // Verified with the official CLI.
    try expectFilesCompileError(&.{.{ "_w.scss", "$a: 25;\n" }}, "r {p: {a: 1; @import \"w\"}}\n", "This at-rule is not allowed here.");
    try expectCompileErrorMessage("r {p: {@import url(x)}}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompileErrorMessage("r {p: {@at-root {a: b}}}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
    try expectCompileErrorMessage("r {p: {@mixin x {}}}\n", "/tmp/in.scss", "This at-rule is not allowed here.");
}

test "api: a mixin or function that an import forwards is found by name in its block" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "@use \"sass:meta\"; r {@import \"x\"; q: meta.call(meta.get-function(\"h\")) meta.accepts-content(meta.get-mixin(\"g\"))}\n", "r {\n  q: 2 false;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "@use \"sass:meta\"; @function k() {@return meta.accepts-content(meta.get-mixin(\"g\"))} @import \"x\"; r {q: k()}\n", "r {\n  q: false;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {p: 2}\n@function h() {@return 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "r {@function h() {@return 1} @function k() {@return h()} @import \"x\"; @function h() {@return 4} q: k()}\n", "r {\n  q: 4;\n}\n");
}

test "api: a mixin that an import forwards takes a content block if it has a place for it" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {@content}\n@mixin h {p: 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "@mixin k {@include g {p: 1}} @import \"x\"; r {@include k}\n", "r {\n  p: 1;\n}\n");
    try expectFilesCompileTo(&.{ .{ "_a.scss", "@mixin g {@content}\n@mixin h {p: 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "@use \"sass:meta\"; r {@import \"x\"; @include meta.apply(meta.get-mixin(\"g\")) {p: 1}}\n", "r {\n  p: 1;\n}\n");
    try expectFilesCompileError(&.{ .{ "_a.scss", "@mixin g {@content}\n@mixin h {p: 2}\n" }, .{ "_x.scss", "@forward \"a\";\n" } }, "@mixin k {@include h {p: 1}} @import \"x\"; r {@include k}\n", "Mixin doesn't accept a content block.");
}

test "api: a content block in a nested property may have an import" {
    // Verified with the official CLI.
    try expectFilesCompileTo(&.{.{ "_w.scss", "$a: 25;\n" }}, "@mixin m {@content} r {p: {@include m {@import \"w\"; a: $a}}}\n", "r {\n  p-a: 25;\n}\n");
}

test "api: an import in a rule after a long part of the file is put in the rule" {
    // Verified with the official CLI.
    const alloc = std.testing.allocator;
    var src: std.ArrayListUnmanaged(u8) = .empty;
    defer src.deinit(alloc);
    var want: std.ArrayListUnmanaged(u8) = .empty;
    defer want.deinit(alloc);
    try src.appendSlice(alloc, "a {\n");
    try want.appendSlice(alloc, "a {\n");
    for (0..1100) |_| {
        try src.appendSlice(alloc, "  b: c;\n");
        try want.appendSlice(alloc, "  b: c;\n");
    }
    try src.appendSlice(alloc, "}\nr {@import \"x\"}\n");
    try want.appendSlice(alloc, "}\n\n@media print {\n  r s {\n    d: e;\n  }\n}\n");
    try expectFilesCompileTo(&.{ .{ "_m.scss", "@media print {s {d: e}}\n" }, .{ "_x.scss", "@forward \"m\";\n" } }, src.items, want.items);
}

test "api: escapes in a list with a selector that misuses combinators stay" {
    // Verified with the official CLI.
    try expectCompilesTo(".base {x: y}\n.a\\,b, .bad + {@extend .base}\n", ".base, .a\\,b {\n  x: y;\n}\n");
    try expectCompilesTo("@use \"sass:selector\";\na {b: selector.simple-selectors(\".\\\\31 a.b\")}\n", "a {\n  b: .\\31 a, .b;\n}\n");
}

test "api: a selector that ends with a combinator extends what a selector follows" {
    // Verified with the official CLI.
    try expectCompilesTo(".c .d {p: q}\n.z > {@extend .c}\n", ".c .d, .z > .d {\n  p: q;\n}\n");
    try expectCompilesTo(".c > .d {p: q}\n.z > {@extend .c}\n", ".c > .d {\n  p: q;\n}\n");
    try expectCompilesTo("a:is(.c) {p: q}\n.z ~ {@extend .c}\n", "");
    try expectCompilesTo("@use \"sass:selector\";\na {b: selector.replace(\".c > .d\", \".c\", \".z >\")}\n", "a {\n  b: .c > .d;\n}\n");
}

test "api: warnings of references to call() and of imported files" {
    // Verified with the official CLI.
    try expectDeprecationCodes("@use \"sass:meta\";\n@function f() {@return 1}\na {b: meta.call(meta.get-function(\"call\"), meta.get-function(\"f\"))}\n", "global-builtin");

    var td = std.testing.tmpDir(.{});
    defer td.cleanup();
    try td.dir.writeFile(std.testing.io, .{ .sub_path = "_n.scss", .data = "@mixin e {$new_one: 1 !global}\n" });
    const root = try std.testing.allocator.print(".zig-cache/tmp/{s}", .{td.sub_path[0..]});
    defer std.testing.allocator.free(root);
    const path = try std.testing.allocator.print("{s}/in.scss", .{root});
    defer std.testing.allocator.free(path);
    var recorder: deprecation_mod.DeprecationRecorder = .{ .alloc = std.testing.allocator };
    defer recorder.deinit();
    const prev = deprecation_mod.swapActiveRecorder(&recorder);
    defer _ = deprecation_mod.swapActiveRecorder(prev);
    // An embedder is not asked for the source of the imported file.
    const out = try compileSourceToCss(std.testing.allocator, "@import \"n\";\n@include e;\n", path, &.{root}, .{ .quiet = true });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(1, recorder.items.items.len);
    try std.testing.expect(std.mem.endsWith(u8, recorder.items.items[0].msg, "add `$new_one: null` at the stylesheet root."));
}
