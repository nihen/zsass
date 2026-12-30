const std = @import("std");
const resource_budget = @import("../runtime/resource_budget.zig");

const ast_flat = @import("../frontend/ast_flat.zig");
const deprecation_mod = @import("../runtime/deprecation.zig");
const error_format = @import("../runtime/error_format.zig");
const data = @import("data.zig");
const ast_text = @import("ast_text.zig");
const import_child_ast = @import("import_child_ast.zig");
const import_css = @import("import_css.zig");
const import_scan = @import("import_scan.zig");
const import_preamble = @import("import_preamble.zig");
const module_resolver_state = @import("module_resolver_state.zig");
const path_resolution = @import("path_resolution.zig");
const module_loader = @import("module_loader.zig");
const batch_reuse = @import("../runtime/batch_reuse.zig");

const ExtraIndex = ast_flat.ExtraIndex;
const Span = data.Span;
const StmtIndex = data.StmtIndex;
const ResolveError = data.ResolveError;
const UseBinding = data.UseBinding;

const readChildList = ast_text.readChildList;
const loadImportChildAst = import_child_ast.loadImportChildAst;
const isBareImportLookupUrl = import_css.isBareImportLookupUrl;
const adjustModuleStyleImportPreamble = import_preamble.adjustModuleStyleImportPreamble;
const appendImportOrigin = module_resolver_state.appendImportOrigin;
const resolveImportModulePathWithPolicy = path_resolution.resolveImportModulePathWithPolicy;
const spanStartLineColOneBased = data.spanStartLineColOneBased;

/// Inline expansion of Sass file `@import` to parent ctx.
/// `url_span` is the span of the URL token within the parent source (used
/// for the parent line of dart-style error stack traces).
pub fn resolveImportedFile(ctx: anytype, url_text: []const u8, span: Span, url_span: Span, comptime deps: anytype) ResolveError!StmtIndex {
    // The URL's query and fragment name no part of the file.
    const url = url_text[0 .. std.mem.indexOfAny(u8, url_text, "?#") orelse url_text.len];
    const loader = try deps.requireModuleLoader(ctx);

    // An empty URL resolves to the importing file itself.
    if (url.len == 0 and ctx.module_path.len != 0 and !std.mem.eql(u8, ctx.module_path, "<stdin>")) {
        error_format.recordErrorSpan(url_span.start, url_span.end, 0);
        error_format.setContextMessage("This file is already being loaded.");
        return error.SassError;
    }
    const module_path = try deps.requireModuleBasePath(ctx);
    var effective_lp = loader.load_paths;
    var filtered_lp: ?[]const []const u8 = null;
    defer if (filtered_lp) |buf| ctx.a.free(buf);
    if (ctx.visiting_imports.items.len > 0 and isBareImportLookupUrl(url)) {
        const importer_path = ctx.visiting_imports.items[ctx.visiting_imports.items.len - 1];
        const importer_dir = std.fs.path.dirname(importer_path) orelse ".";
        var keep_count: usize = 0;
        for (effective_lp) |lp| {
            if (!std.mem.eql(u8, lp, importer_dir)) keep_count += 1;
        }
        if (keep_count != effective_lp.len) {
            const buf = try ctx.a.alloc([]const u8, keep_count);
            var wi: usize = 0;
            for (effective_lp) |lp| {
                if (std.mem.eql(u8, lp, importer_dir)) continue;
                buf[wi] = lp;
                wi += 1;
            }
            filtered_lp = buf;
            effective_lp = buf;
        }
    }
    const pkg_enabled = if (ctx.loader) |l| l.pkg_importer_enabled else false;
    const access = if (ctx.loader) |l| resource_budget.ResourceBudget.fileAccess(l.budget) else null;
    const resolved_path = (resolveImportModulePathWithPolicy(ctx.a, module_path, url, effective_lp, true, .{ .pkg_importer_enabled = pkg_enabled, .file_access = access }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileImportDenied => return error.FileImportDenied,
    }) orelse {
        if (error_format.verboseErrorsEnabled()) {
            deps.resolverStderrPrint("zsass resolver: @import file not found url={s} from={s}\n", .{ url, ctx.module_path });
        }
        // An ambiguous URL has said which files it could mean.
        if (error_format.currentContextMessage() == null) error_format.setContextMessage("Can't find stylesheet to import.");
        error_format.recordErrorSpan(url_span.start, url_span.end, 0);
        return error.SassError;
    };
    defer ctx.a.free(resolved_path);
    error_format.setTopFrameSpan(url_span.start, url_span.end);
    try module_loader.warnCwdLoad(loader, module_path, url, "@import");

    for (ctx.visiting_imports.items) |p| {
        if (std.mem.eql(u8, p, resolved_path)) {
            if (error_format.verboseErrorsEnabled()) {
                deps.resolverStderrPrint("zsass resolver: @import circular url={s}\n", .{url});
            }
            error_format.setContextMessage("This file is already being loaded.");
            return error.SassError;
        }
    }
    if (std.mem.eql(u8, ctx.module_path, resolved_path)) {
        error_format.setContextMessage("This file is already being loaded.");
        return error.SassError;
    }

    error_format.setTopFrameSpan(url_span.start, url_span.end);
    var child_loaded = loadImportChildAst(
        ctx.a,
        ctx.pool,
        if (ctx.loader) |ld| ld.source_cache else null,
        if (ctx.loader) |ld| ld.ast_cache else null,
        resolved_path,
        shownPath(resolved_path),
        if (ctx.loader) |ld| ld.budget else null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IoFailure => {
            if (error_format.verboseErrorsEnabled()) {
                deps.resolverStderrPrint("zsass resolver: @import file read failed url={s}\n", .{url});
            }
            return error.SassError;
        },
        error.SyntaxError => return error.SassError,
        else => |e| return e,
    };
    defer child_loaded.deinit(ctx.a);
    // A file imported with shared records may configure a module itself.
    if (ctx.loader) |ld| {
        if (ld.config_unsafe) |flag| {
            if (batch_reuse.sourceMayConfigureModule(child_loaded.source)) {
                flag.* = true;
                return error.UsermoduleIoFailure;
            }
        }
    }

    const outer_import_config = ctx.import_config;
    ctx.import_config = .empty;
    defer {
        ctx.import_config.deinit(ctx.a);
        ctx.import_config = outer_import_config;
    }
    // Only `@forward` passes it on.
    if (std.mem.indexOf(u8, child_loaded.source, "@forward") != null) ctx.import_config = try deps.captureImportConfig(ctx);

    const child_ast_ptr = child_loaded.astPtr();

    const saved_content_block_depth = ctx.file_content_block_depth;
    ctx.file_content_block_depth = ctx.content_block_depth;
    defer ctx.file_content_block_depth = saved_content_block_depth;
    const block_statements_before = ctx.block_statements.items.len;
    defer ctx.block_statements.shrinkRetainingCapacity(block_statements_before);
    if (block_statements_before != 0) ctx.block_statements.items[block_statements_before - 1].at = span.start;

    const saved_ast = ctx.ast;
    const saved_path = ctx.module_path;
    const saved_file_source = ctx.file_source;
    const saved_sub_source_delta = ctx.sub_source_delta;
    const saved_module_directive_locked = ctx.module_directive_locked;
    try ctx.visiting_imports.append(ctx.a, saved_path);
    defer _ = ctx.visiting_imports.pop();
    if (ctx.loader) |ld| ld.import_depth += 1;
    defer if (ctx.loader) |ld| {
        ld.import_depth -= 1;
    };

    const use_map_snapshot = try deps.snapshotStringMap(UseBinding, ctx.a, &ctx.prog.use_map);
    defer ctx.a.free(use_map_snapshot);

    ctx.ast = child_ast_ptr;
    const saved_misplaced_rules = ctx.misplaced_rules;
    ctx.misplaced_rules = null;
    ctx.module_path = resolved_path;
    ctx.file_source = child_ast_ptr.source;
    ctx.sub_source_delta = 0;
    ctx.module_directive_locked = false;
    // Error-trace frame for the inlined file: without this, spans recorded
    // while resolving the child would be projected onto the parent frame's
    // source (bogus location in the root file). Mirror the @use route
    // (resolveParsedModule) with label="@import", and pin the parent frame
    // to the import URL token span (dart points the parent trace line at
    // the quote start, not the statement head).
    error_format.setTopFrameSpan(url_span.start, url_span.end);
    error_format.pushFrame(shownPath(resolved_path), child_ast_ptr.source, "@import");
    defer error_format.popFrame();
    // The warnings given while it is read come when the compile reaches
    // the import; before an error, they come first.
    var deferred_warnings = std.Io.Writer.Allocating.init(ctx.a);
    defer deferred_warnings.deinit();
    const outer_capture = error_format.stderr_capture;
    error_format.stderr_capture = &deferred_warnings;
    var capturing = true;
    defer if (capturing) {
        error_format.stderr_capture = outer_capture;
        error_format.stderrPrint("{s}", .{deferred_warnings.written()});
    };
    defer {
        ctx.ast = saved_ast;
        if (ctx.misplaced_rules) |rules| ctx.a.free(rules);
        ctx.misplaced_rules = saved_misplaced_rules;
        ctx.module_path = saved_path;
        ctx.file_source = saved_file_source;
        ctx.sub_source_delta = saved_sub_source_delta;
        ctx.module_directive_locked = saved_module_directive_locked;
        // OOM during scope unwind cannot propagate from within a `defer`.
        // Log and continue: subsequent compiles will rebuild the map.
        deps.restoreStringMap(UseBinding, ctx.a, &ctx.prog.use_map, use_map_snapshot) catch |err| {
            std.log.warn("restoreStringMap (use_map) failed during defer: {s}", .{@errorName(err)});
        };
    }
    // After the restore is registered: a fatal warning leaves the parent's
    // context as it was.
    try deps.warnOnParse(ctx);

    const parent_import_origin = if (ctx.origin_stack.items.len > 0)
        ctx.origin_stack.items[ctx.origin_stack.items.len - 1]
    else
        .invalid;
    const loader_import_origin_idx = try appendImportOrigin(loader, resolved_path, parent_import_origin, url_span.start);
    var warning_lines: std.ArrayList(u32) = .empty;
    try warning_lines.append(loader.records_alloc, 0);
    for (0..child_loaded.source.len) |i| {
        if (error_format.endsLineAt(child_loaded.source, i)) try warning_lines.append(loader.records_alloc, @intCast(i + 1));
    }
    loader.import_origins_ptr.items[@backingInt(loader_import_origin_idx)].line_starts = try warning_lines.toOwnedSlice(loader.records_alloc);
    try ctx.origin_stack.append(ctx.a, loader_import_origin_idx);
    defer _ = ctx.origin_stack.pop();

    const root_node = child_ast_ptr.getNode(child_ast_ptr.root);
    if (root_node.tag != .stylesheet_root) unreachable;
    const child_extra_off: ExtraIndex = root_node.payload;
    const child_raw_full = readChildList(child_ast_ptr, child_extra_off);
    if (ctx.nested_stmt_depth > 0) {
        if (import_scan.firstBareImportedTopLevelDeclaration(child_ast_ptr, child_raw_full)) |decl| {
            // The indented syntax reads it otherwise.
            if (child_ast_ptr.is_indented_syntax or std.mem.endsWith(u8, resolved_path, ".sass")) return error.SassError;
            // Read as a selector missing its block, where its `;` is.
            var end: u32 = decl.span_end;
            const src = child_loaded.source;
            while (end > decl.span_start and end <= src.len and std.ascii.isWhitespace(src[end - 1])) end -= 1;
            if (end > decl.span_start and end <= src.len and src[end - 1] == ';') end -= 1;
            error_format.setContextMessage("expected \"{\".");
            error_format.recordErrorSpan(end, end + 1, 0);
            return error.SassError;
        }
    }

    const child_raw: []const u32 = child_raw_full;
    const child_first_module_directive: ?usize = blk_first_md: {
        for (child_raw_full, 0..) |u, i| {
            const tag = child_ast_ptr.getNode(@fromBackingInt(@intCast(u))).tag;
            if (tag == .stmt_use or tag == .stmt_forward) break :blk_first_md i;
        }
        break :blk_first_md null;
    };
    const loader_records_before: u32 = blk_loader_count: {
        if (child_first_module_directive == null) break :blk_loader_count 0;
        const ld = ctx.loader orelse break :blk_loader_count 0;
        break :blk_loader_count @intCast(ld.records_ptr.items.len);
    };
    const import_is_top_level = ctx.scopes.items.len == 0 and ctx.nested_stmt_depth == 0;
    const import_forward_before = ctx.forward_rules.items.len;
    if (import_is_top_level) {
        try ctx.pushInlineImportStarLayer(ctx.a);
    }
    var expanded_top: std.ArrayListUnmanaged(StmtIndex) = .empty;
    defer expanded_top.deinit(ctx.a);
    // The first statement writes the warnings, once they are all known.
    const warnings_slot: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    try expanded_top.append(ctx.a, warnings_slot);
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .noop,
        .payload = 0,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    for (child_raw) |u| {
        const tag = child_ast_ptr.getNode(@fromBackingInt(@intCast(u))).tag;
        if (tag == .stmt_forward) break;
        if (tag != .stmt_variable_decl) continue;
        try deps.holdImportConfig(ctx, span, &expanded_top);
        break;
    }
    try deps.predeclareTopLevelCallables(ctx, child_raw);
    const saved_root_scopes = ctx.file_root_scopes;
    const saved_root_nested = ctx.file_root_nested_depth;
    const saved_forward_start = ctx.file_forward_start;
    ctx.file_forward_start = ctx.forward_rules.items.len;
    ctx.file_root_scopes = ctx.scopes.items.len;
    ctx.file_root_nested_depth = ctx.nested_stmt_depth;
    const saved_global_scopes = ctx.import_global_scopes;
    // A file that a file imports is as part of it.
    if (import_is_top_level) {
        ctx.import_global_scopes = null;
    } else if (child_first_module_directive != null) {
        ctx.import_global_scopes = ctx.scopes.items.len;
    } else if (saved_global_scopes != ctx.scopes.items.len) {
        ctx.import_global_scopes = null;
    }
    defer {
        ctx.import_global_scopes = saved_global_scopes;
        ctx.file_root_scopes = saved_root_scopes;
        ctx.file_forward_start = saved_forward_start;
        ctx.file_root_nested_depth = saved_root_nested;
    }
    if (ctx.scopes.items.len > 0) {
        try ctx.declareVariablesOfImport(child_ast_ptr, child_raw);
        try ctx.declareVariablesOfCallables(child_raw);
    }
    deps.resolveRootStmtSequence(ctx, child_raw, &expanded_top) catch |err| {
        if (error_format.verboseErrorsEnabled()) {
            deps.resolverStderrPrint("zsass resolver: inline @import resolve failed path={s} err={}\n", .{ resolved_path, err });
        }
        return err;
    };
    if (import_is_top_level) {
        ctx.popInlineImportStarLayer(ctx.a);
    }
    capturing = false;
    error_format.stderr_capture = outer_capture;
    if (deferred_warnings.written().len != 0) {
        const text_id = try ctx.pool.intern(deferred_warnings.written());
        ctx.prog.stmts.items[warnings_slot].kind = .stderr_text;
        ctx.prog.stmts.items[warnings_slot].payload = @backingInt(text_id);
    } else {
        _ = expanded_top.orderedRemove(0);
    }
    var fi: usize = import_forward_before;
    while (fi < ctx.forward_rules.items.len) : (fi += 1) {
        try deps.mergeForwardRuleIntoImportScope(ctx, ctx.forward_rules.items[fi], span, &expanded_top);
    }
    if (import_is_top_level and ctx.forward_rules.items.len != import_forward_before) {
        try deps.keepFlowAssignedGlobals(ctx, saved_ast, span, &expanded_top);
    }

    if (child_first_module_directive != null) {
        const loader_records_after: u32 = if (ctx.loader) |ld| @intCast(ld.records_ptr.items.len) else 0;
        try adjustModuleStyleImportPreamble(
            ctx.a,
            ctx.prog,
            &expanded_top,
            loader_records_after > loader_records_before,
        );
    }

    if (expanded_top.items.len > 0) {
        try ctx.pending_extra_top.appendSlice(ctx.a, expanded_top.items);
    }

    return try deps.appendNoop(ctx, span);
}

fn sourceLineCol(source: []const u8, offset: u32) struct { line: u32, col: u32 } {
    const end = @min(@as(usize, offset), source.len);
    const line_start = error_format.lineStartBefore(source, end);
    return .{ .line = @intCast(error_format.lineNumberAt(source, line_start)), .col = @intCast(end - line_start + 1) };
}

/// A path as traces show it: relative to the working directory without a
/// leading "./", as Sass writes it.
fn shownPath(path: []const u8) []const u8 {
    var shown = path;
    while (std.mem.startsWith(u8, shown, "./")) shown = shown[2..];
    return shown;
}
