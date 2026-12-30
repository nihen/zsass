const std = @import("std");
const error_format = @import("../runtime/error_format.zig");
const deprecation_mod = @import("../runtime/deprecation.zig");

const perf = @import("../runtime/perf.zig");
const lexer_mod = @import("../frontend/lexer.zig");
const parser_mod = @import("../frontend/parser.zig");
const ast_flat = @import("../frontend/ast_flat.zig");
const data = @import("data.zig");
const module_resolver_state = @import("module_resolver_state.zig");
const path_resolution = @import("path_resolution.zig");
const resource_budget = @import("../runtime/resource_budget.zig");
const batch_reuse = @import("../runtime/batch_reuse.zig");

const ModuleResolver = data.ModuleResolver;
const ResolveError = data.ResolveError;
const ModuleRecord = data.ModuleRecord;

const isVisiting = module_resolver_state.isVisiting;
const loadModuleSource = path_resolution.loadModuleSource;
const resolveUserModulePath = path_resolution.resolveUserModulePath;

fn maxSyntaxDepth(self: *const ModuleResolver) u32 {
    return if (self.budget) |b| b.limits.max_syntax_depth else resource_budget.default_max_syntax_depth;
}

fn checkSourceBytes(self: *const ModuleResolver, len: usize) ResolveError!void {
    if (self.budget) |b| try b.checkSourceBytes(len);
}

/// Report a failed child parse as `fallback` unless a limit caused it.
fn parseFailure(err: anyerror, fallback: ResolveError) ResolveError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (resource_budget.isLimitError(err)) return @errorCast(err);
    return fallback;
}

pub const ResolveParsedModuleFn = *const fn (*ModuleResolver, *const ast_flat.Ast, []const u8) ResolveError!u32;

fn resolveParsedWithPendingInitialConfig(
    self: *ModuleResolver,
    ast: *const ast_flat.Ast,
    resolved: []const u8,
    resolve_parsed: ResolveParsedModuleFn,
) ResolveError!u32 {
    const saved_active_config = self.active_initial_config_entries;
    const active_config = self.pending_next_config_entries;
    self.pending_next_config_entries = &.{};
    self.active_initial_config_entries = active_config;
    defer self.active_initial_config_entries = saved_active_config;

    return resolve_parsed(self, ast, resolved);
}

pub fn resolveEntryAst(self: *ModuleResolver, ast: *const ast_flat.Ast, entry_path: []const u8, resolve_parsed: ResolveParsedModuleFn) ResolveError!u32 {
    const canonical = std.fs.path.resolve(self.alloc, &.{entry_path}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer self.alloc.free(canonical);
    return resolve_parsed(self, ast, canonical);
}

/// A module that configures another, or uses Sass `@import`, changes what
/// modules loaded after it see, and one loaded from an imported file may be
/// configured by the importer's variables. Records shared across entries
/// cannot replay that, so stop and let the caller compile the entry without
/// them.
pub fn refuseSharedRecordsIfConfiguring(self: *ModuleResolver, source: []const u8) ResolveError!void {
    const flag = self.config_unsafe orelse return;
    const configurable = batch_reuse.moduleMayTakeConfiguration(source);
    if (configurable) {
        if (self.shared_configurable) |shared| shared.* = true;
    }
    if (!batch_reuse.sourceMayReachUnknownConfiguration(source) and
        !(self.import_depth != 0 and configurable)) return;
    flag.* = true;
    return error.UsermoduleIoFailure;
}

/// Standard input has no URL of its own, so a file it loads relative to it
/// is found in the working directory, which Sass warns is deprecated.
pub fn warnCwdLoad(self: *ModuleResolver, from_path: []const u8, url: []const u8, label: []const u8) ResolveError!void {
    if (!std.mem.eql(u8, from_path, "<stdin>")) return;
    const opts = self.deprecation_opts orelse return;
    const is_import = std.mem.eql(u8, label, "@import");
    // Files the compilation may not read are not looked for.
    const probe_opts: @import("module.zig").ResolveOptions = .{ .file_access = resource_budget.ResourceBudget.fileAccess(self.budget) };
    const in_cwd = (if (is_import)
        path_resolution.resolveImportModulePathWithPolicy(self.alloc, from_path, url, &.{}, true, probe_opts)
    else
        resolveUserModulePath(self.alloc, from_path, url, &.{}, probe_opts)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    } orelse return;
    defer self.alloc.free(in_cwd);
    const key = try std.mem.concat(self.meta, u8, &.{ if (is_import) "i" else "u", in_cwd });
    const seen = try self.cwd_warned.getOrPut(self.meta, key);
    if (seen.found_existing) return;
    const st = &error_format.error_state;
    if (st.error_stack_len == 0) return;
    const top = st.error_stack[st.error_stack_len - 1];
    if (!top.has_span) return;
    const start = lineColOf(top.source, top.span_start);
    const end = lineColOf(top.source, top.span_end);
    error_format.pushFrame(top.path, top.source, label);
    error_format.setTopFrameSpan(top.span_start, top.span_end);
    deprecation_mod.emitDeprecationSpan(opts, .fs_importer_cwd, "Using the current working directory as an implicit load path is deprecated. Either add it as an explicit load path or importer, or load this stylesheet from a different URL.", top.path, start.line, start.col, end.line, end.col) catch {
        // The error is reported inside the load, as Sass reports it.
        error_format.recordErrorSpan(top.span_start, top.span_end, 0);
        return error.SassError;
    };
    error_format.popFrame();
}

fn lineColOf(source: []const u8, offset: u32) struct { line: u32, col: u32 } {
    var line: u32 = 1;
    var line_start: usize = 0;
    const end = @min(@as(usize, offset), source.len);
    for (0..end) |i| {
        if (error_format.endsLineAt(source, i)) {
            line += 1;
            line_start = i + 1;
        }
    }
    return .{ .line = line, .col = @intCast(end - line_start + 1) };
}

/// Warns of what another entry was warned of as it resolved the module at
/// `path`.
pub fn repeatWarnings(self: *ModuleResolver, path: []const u8, label: []const u8, deprecations: []const deprecation_mod.RecordedDeprecation) ResolveError!void {
    const opts = self.deprecation_opts orelse return;
    if (deprecations.len == 0) return;
    error_format.pushFrame(path, "", label);
    defer error_format.popFrame();
    for (deprecations) |d| {
        deprecation_mod.emitDeprecationSpan(opts, d.kind, d.msg, d.path, d.line, d.col, d.end_line, d.end_col) catch return error.SassError;
    }
}

fn recordTakesConfiguration(record: *const ModuleRecord) bool {
    const ex = &record.exports;
    return ex.default_vars.count() != 0 or ex.private_default_vars.count() != 0 or ex.ambiguous_default_vars.count() != 0;
}

pub fn resolveUserModule(self: *ModuleResolver, from_path: []const u8, url: []const u8, resolve_parsed: ResolveParsedModuleFn) ResolveError!u32 {
    if (url.len == 0) return error.UsermodulePathEmpty;
    const t_path = perf.timeBegin();
    const resolved_raw = resolveUserModulePath(self.alloc, from_path, url, self.load_paths, .{
        .pkg_importer_enabled = self.pkg_importer_enabled,
        .file_access = resource_budget.ResourceBudget.fileAccess(self.budget),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileImportDenied => return error.FileImportDenied,
    } orelse return error.UsermoduleNotFound;
    defer self.alloc.free(resolved_raw);
    const resolved = std.fs.path.resolve(self.alloc, &.{resolved_raw}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer self.alloc.free(resolved);
    perf.timeEnd(.resolve_path_lookup_ns, t_path);
    const label = self.load_label;
    if (self.id_by_path_ptr.get(resolved) == null) try warnCwdLoad(self, from_path, url, label);
    if (self.id_by_path_ptr.get(resolved)) |id| {
        perf.note(.resolve_record_hit);
        // A record another entry left may be of a module, or reach one
        // through `@forward` or `@use`, that this import can configure. An
        // entry is recorded without that check, so its own exports count.
        if (self.config_unsafe != null and self.import_depth != 0 and id < self.entry_records_baseline and
            ((if (self.shared_configurable) |shared| shared.* else false) or recordTakesConfiguration(&self.records_ptr.items[id])))
        {
            self.config_unsafe.?.* = true;
            return error.UsermoduleIoFailure;
        }
        const deprecations = self.records_ptr.items[id].deprecations;
        if (id < self.entry_records_baseline) {
            try repeatWarnings(self, resolved, label, deprecations);
        } else if (deprecation_mod.activeRecorder()) |recorder| {
            recorder.recordAgain(deprecations);
        }
        return id;
    }
    perf.note(.resolve_record_miss);
    if (isVisiting(self, resolved)) return error.UsermoduleCircular;

    // When ast_cache hit: borrow parsed AST and go straight to resolve (lex/parse skip).
    // Ast_cache side dupes parse_source into arena, so the source passed here is
    // It is enough to survive until the function return.
    if (self.ast_cache) |ac| {
        var source_for_cache = loadModuleSource(self.alloc, self.source_cache, resolved) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.UsermoduleIoFailure,
        };
        defer source_for_cache.deinit(self.alloc);
        try checkSourceBytes(self, source_for_cache.source.len);
        try refuseSharedRecordsIfConfiguring(self, source_for_cache.source);
        error_format.pushFrame(resolved, source_for_cache.source, label);
        const entry = ac.getOrParse(resolved, source_for_cache.source, maxSyntaxDepth(self)) catch |err| {
            error_format.popFrame();
            return switch (err) {
                error.SyntaxError => error.UsermoduleLexFailure,
                else => parseFailure(err, error.UsermoduleParseFailure),
            };
        };
        error_format.popFrame();
        if (entry.ast.getNode(entry.ast.root).tag != .stylesheet_root) return error.UsermoduleRootMismatch;
        return resolveParsedWithPendingInitialConfig(self, &entry.ast, resolved, resolve_parsed);
    }

    var loaded = loadModuleSource(self.alloc, self.source_cache, resolved) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UsermoduleIoFailure,
    };
    defer loaded.deinit(self.alloc);
    const source = loaded.source;
    try checkSourceBytes(self, source.len);
    try refuseSharedRecordsIfConfiguring(self, source);

    var scratch = std.heap.ArenaAllocator.init(self.alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const is_indented_syntax = std.mem.endsWith(u8, resolved, ".sass");
    const is_plain_css_source = std.mem.endsWith(u8, resolved, ".css");
    var lexer = if (is_plain_css_source)
        lexer_mod.Lexer.initPlainCss(sa, source)
    else
        lexer_mod.Lexer.init(sa, source);
    lexer.source_name = resolved;
    lexer.is_indented_syntax = is_indented_syntax;
    defer lexer.deinit();
    const tokens = lexer.tokenize() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => {
            lexer.printLastErrorDiagnostic("UsermoduleLexFailure");
            lexer.noteLastErrorMessage();
            return error.UsermoduleLexFailure;
        },
    };
    var parser = parser_mod.Parser.init(sa, self.pool, tokens, source);
    parser.is_indented_syntax = is_indented_syntax;
    parser.is_plain_css = is_plain_css_source;
    parser.no_interpolation = !lexer.saw_interpolation;
    parser.max_syntax_depth = maxSyntaxDepth(self);
    defer parser.deinit();
    // A syntax error is shown in the loaded file, under the frame of the
    // rule that loaded it.
    error_format.pushFrame(resolved, source, label);
    var ast = parser.parse() catch |err| {
        error_format.popFrame();
        return parseFailure(err, error.UsermoduleParseFailure);
    };
    error_format.popFrame();
    ast.is_indented_syntax = is_indented_syntax;
    defer ast.deinit();
    if (ast.getNode(ast.root).tag != .stylesheet_root) return error.UsermoduleRootMismatch;

    return resolveParsedWithPendingInitialConfig(self, &ast, resolved, resolve_parsed);
}
