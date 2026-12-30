const std = @import("std");
const moz_document = @import("../frontend/moz_document.zig");
const stack_guard = @import("../runtime/stack_guard.zig");
const resource_budget = @import("../runtime/resource_budget.zig");
const perf = @import("../runtime/perf.zig");
const syntax_override_mod = @import("../runtime/syntax_override.zig");
const builtin_mod = @import("../builtin/mod.zig");
const media_prelude = @import("media_prelude.zig");
const lexer_mod = @import("../frontend/lexer.zig");
const parser_mod = @import("../frontend/parser.zig");
const resolver_eval = @import("resolver_eval.zig");
const value_mod = @import("../runtime/value.zig");
const opcode_mod = @import("../ir/opcode.zig");
const color_mod = @import("../color/color.zig");
const ast_flat = @import("../frontend/ast_flat.zig");
const ir_validate = @import("../ir/validate.zig");
const prelude = @import("prelude.zig");
const data_mod = @import("data.zig");
const import_css = @import("import_css.zig");
const path_resolution = @import("path_resolution.zig");
const names = @import("names.zig");
const name_lookup = @import("name_lookup.zig");
const module_directive = @import("module_directive.zig");
const module_stmt = @import("module_stmt.zig");
const module_import_inline = @import("module_import_inline.zig");
const stmt_at_rule = @import("stmt_at_rule.zig");
const stmt_content = @import("stmt_content.zig");
const calc_utils = @import("../runtime/calc_utils.zig");
const units = @import("../runtime/units.zig");
const css_utils = @import("../runtime/css_utils.zig");
const value_format = @import("../runtime/value_format.zig");
const error_format = @import("../runtime/error_format.zig");
const deprecation_mod = @import("../runtime/deprecation.zig");
const meta_escape = @import("../runtime/meta_escape.zig");
const selector_helpers = @import("../selector/selector_helpers.zig");
const source_cache_mod = @import("source_cache.zig");
const ast_cache_mod = @import("ast_cache.zig");
const origin_mod = @import("../runtime/origin.zig");
const containsReferenceCombinator = selector_helpers.containsReferenceCombinator;
const validateSelectorDelimiters = selector_helpers.validateSelectorDelimiters;
const validateSelectorParentheses = selector_helpers.validateSelectorParentheses;
const validatePseudoClassArgs = selector_helpers.validatePseudoClassArgs;
const simplePlaceholderSelectorKey = selector_helpers.simplePlaceholderSelectorKey;
const AstNode = ast_flat.AstNode;
const NodeIndex = ast_flat.NodeIndex;
const ExtraIndex = ast_flat.ExtraIndex;
const AstBinOp = ast_flat.BinOp;
const AstUnaryOp = ast_flat.UnaryOp;
const intern_pool_mod = @import("../runtime/intern_pool.zig");
const InternPool = intern_pool_mod.InternPool;
const InternId = intern_pool_mod.InternId;
const zsass_io = @import("../runtime/io.zig");
const ListSeparator = value_mod.ListSeparator;
const OriginId = origin_mod.OriginId;
const validatePlainCssSelector = ir_validate.validatePlainCssSelector;
const validatePlainCssValue = ir_validate.validatePlainCssValue;
const isEscapedCharacter = css_utils.isEscapedCharacter;

fn resolverStderrPrint(comptime fmt: []const u8, args: anytype) void {
    error_format.diagnostics_written = true;
    var buf: [8192]u8 = undefined;
    var err_file = std.Io.File.stderr();
    var w = err_file.writer(zsass_io.io, buf[0..]);
    w.interface.print(fmt, args) catch return;
    w.interface.flush() catch return;
}

fn validateAtRuleNameInterpolation(input: []const u8) anyerror!void {
    var i: usize = 0;
    while (i + 1 < input.len) : (i += 1) {
        if (input[i] != '#' or input[i + 1] != '{' or isEscapedCharacter(input, i)) continue;

        var depth: u32 = 1;
        var j = i + 2;
        while (j < input.len and depth > 0) {
            if (input[j] == '{') depth += 1;
            if (input[j] == '}') depth -= 1;
            if (depth > 0) j += 1;
        }
        if (depth > 0) return error.SassError;

        const expr = std.mem.trim(u8, input[i + 2 .. j], " \t\n\r");
        if (expr.len > 0 and startsWithUnbalancedAtRuleInterpolationDelimiter(expr)) {
            return error.SassError;
        }
        i = j;
    }
}

fn startsWithUnbalancedAtRuleInterpolationDelimiter(expr: []const u8) bool {
    const first = expr[0];
    if (first != '[' and first != '(') return false;

    var bracket_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < expr.len) : (i += 1) {
        const c = expr[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < expr.len) {
                i += 1;
                continue;
            }
            if (c == in_string and !isEscapedCharacter(expr, i)) in_string = 0;
            continue;
        }
        if ((c == '"' or c == '\'') and !isEscapedCharacter(expr, i)) {
            in_string = c;
            continue;
        }
        switch (c) {
            '[' => bracket_depth += 1,
            ']' => bracket_depth -= 1,
            '(' => paren_depth += 1,
            ')' => paren_depth -= 1,
            else => {},
        }
    }

    return bracket_depth > 0 or paren_depth > 0;
}
const meta_variable_exists_builtin_id: u32 = 127;

pub const SlotId = data_mod.SlotId;
pub const FreshSlots = data_mod.FreshSlots;
pub const MixinId = data_mod.MixinId;
const FunctionId = data_mod.FunctionId;
pub const ExprIndex = data_mod.ExprIndex;
pub const StmtIndex = data_mod.StmtIndex;
pub const call_arg_splat_sentinel = data_mod.call_arg_splat_sentinel;
pub const Span = data_mod.Span;
pub const CallableTarget = data_mod.CallableTarget;
pub const VarTarget = data_mod.VarTarget;
pub const BinOp = data_mod.BinOp;
pub const UnaryOp = data_mod.UnaryOp;
const ExprKind = data_mod.ExprKind;
const LiteralColor = data_mod.LiteralColor;
const PreboundCallableKind = data_mod.PreboundCallableKind;
pub const ResolvedExpr = data_mod.ResolvedExpr;
pub const StmtKind = data_mod.StmtKind;
const ResolvedStmt = data_mod.ResolvedStmt;
const SelectorRuleKind = data_mod.SelectorRuleKind;
const DeclPropKind = data_mod.DeclPropKind;
pub const RuleData = data_mod.RuleData;
const ResolvedContentBlock = data_mod.ResolvedContentBlock;
const FlowLocalFallback = data_mod.FlowLocalFallback;
const CommentData = data_mod.CommentData;
const DeclData = data_mod.DeclData;
const ResolvedMixin = data_mod.ResolvedMixin;
const ResolvedFunction = data_mod.ResolvedFunction;
pub const ResolvedProgram = data_mod.ResolvedProgram;
pub const UseBinding = data_mod.UseBinding;
pub const local_module_id_sentinel = data_mod.local_module_id_sentinel;
pub const apply_mixin_sentinel = data_mod.apply_mixin_sentinel;
pub const load_css_mixin_sentinel = data_mod.load_css_mixin_sentinel;
pub const css_mixin_sentinel = data_mod.css_mixin_sentinel;
pub const ConfigSeed = data_mod.ConfigSeed;
pub const SharedValuePoolStorage = data_mod.SharedValuePoolStorage;
pub const ResolvedBundle = data_mod.ResolvedBundle;
const ModuleResolver = data_mod.ModuleResolver;

fn builtinMixinIdToSentinel(ctx: *Ctx, bid: builtin_mod.Id) ?MixinId {
    // `meta.apply()` may be given `meta.load-css()`.
    if (bid == builtin_mod.meta_apply_mixin_id or bid == builtin_mod.meta_load_css_mixin_id) {
        ctx.prog.loads_css = true;
        if (ctx.loader) |loader| loader.loads_css = true;
    }
    if (bid == builtin_mod.meta_apply_mixin_id) return apply_mixin_sentinel;
    if (bid == builtin_mod.meta_load_css_mixin_id) return load_css_mixin_sentinel;
    if (bid == builtin_mod.meta_css_mixin_id) return css_mixin_sentinel;
    return null;
}

fn appendNumberLiteral(prog: *ResolvedProgram, alloc: std.mem.Allocator, v: f64, unit_id: InternId, span: Span) !ExprIndex {
    const bits: u64 = @bitCast(v);
    const idx: u32 = @intCast(prog.number_pool.items.len);
    try prog.number_pool.append(alloc, .{
        .lo = @truncate(bits),
        .hi = @truncate(bits >> 32),
        .unit_id = unit_id,
    });
    return try appendExpr(prog, alloc, .{
        .kind = .literal_number,
        .payload = idx,
        .span = span,
    });
}

pub const ResolveError = data_mod.ResolveError;

const CrossVarTarget = VarTarget;

const CrossCallableTarget = CallableTarget;

fn MapEntry(comptime V: type) type {
    return struct {
        key: []const u8,
        value: V,
    };
}

// Use-map snapshot is callable default's use-bindings persistence (`@import`'s use_map
//rewind) is still required. In addition to scope push/pop, 9-13 map is replaced with undo log.
fn snapshotStringMap(
    comptime V: type,
    alloc: std.mem.Allocator,
    map: *const std.StringHashMapUnmanaged(V),
) ![]MapEntry(V) {
    const out = try alloc.alloc(MapEntry(V), map.count());
    var i: usize = 0;
    var it = map.iterator();
    while (it.next()) |entry| {
        out[i] = .{
            .key = entry.key_ptr.*,
            .value = entry.value_ptr.*,
        };
        i += 1;
    }
    return out;
}

fn restoreStringMap(
    comptime V: type,
    alloc: std.mem.Allocator,
    map: *std.StringHashMapUnmanaged(V),
    entries: []const MapEntry(V),
) (std.mem.Allocator.Error || error{SnapshotTooLarge})!void {
    map.clearRetainingCapacity();
    const capacity: u32 = std.math.cast(u32, entries.len) orelse
        return error.SnapshotTooLarge;
    try map.ensureTotalCapacity(alloc, capacity);
    for (entries) |entry| {
        try map.put(alloc, entry.key, entry.value);
    }
}

// =============================================================================
// scope undo log infrastructure
// =============================================================================
//
// In the old design, 9 to 13 types of StringHashMap were used during `pushScope` / `pushCallableScope`
// Clone all entries to create a snapshot and replace all with `popScope` (clearRetainingCapacity
//+ ensureTotalCapacity + put loop) to restore. The amount of calculation is scope depth x each map.
// In modules that use a large number of `@use ... as *` imports across many entries,
// nested-scope churn can dominate resolver time while those imports are active.
//
// undo log method: push one layer at scope start (entries start from zero),
// Every time a map mutation occurs within scope, the "state before change (was_present + prev value)"
// Append to log, apply in reverse order at pop and return to original state. The cost is proportional to the number of mutations,
// 0 cost if nothing is touched within scope.
//
// out of 13 maps
//   - 9 map (star_vars / star_mixins / star_functions / star_placeholders /
//     star_builtin_fns / import_star_vars / ambiguous_star_vars / ambiguous_star_mixins
// / ambiguous_star_functions): Revert target for all layers (= UndoMapId.isStarOnly == true)
//   - 4 extra map (prog.mixin_names / prog.function_names / seen_mixin_decls /
// seen_function_decls): callable layer / inline-import-star layer without revert
// propagate (pre-reserved mixin/function name in callable body) in parent layer
//Follows the semantics of leaving outside the scope)
const UndoMapId = enum(u8) {
    star_vars,
    star_mixins,
    star_functions,
    star_placeholders,
    star_builtin_fns,
    star_builtin_vars,
    import_star_vars,
    ambiguous_star_vars,
    ambiguous_star_mixins,
    ambiguous_star_functions,
    prog_mixin_names,
    prog_function_names,
    seen_mixin_decls,
    seen_function_decls,

    fn isStarOnly(self: UndoMapId) bool {
        return switch (self) {
            .prog_mixin_names,
            .prog_function_names,
            .seen_mixin_decls,
            .seen_function_decls,
            => false,
            else => true,
        };
    }
};

const ImportStarVar = struct {
    /// The variable comes from a `!default` declaration: a bare assignment at
    /// the top level makes a variable of its own instead of setting it.
    from_default: bool,
    /// How many scopes the `@import` was in.
    depth: u32,
    /// How many assignments came before the `@import` ended: a variable of
    /// the importing file that one of those set is out of use.
    assigned_before: u32,
    /// The variable of this file that flow control further on sets.
    flow_slot: ?SlotId = null,
    /// The `@import` is in a nested scope and hides a global variable of the
    /// importing file that was in use.
    hides_own: bool = false,
};

const UndoPrev = union {
    var_target: CrossVarTarget,
    callable_target: CrossCallableTarget,
    u32_v: u32,
    import_star_var: ImportStarVar,
    void_v: void,
};

const UndoEntry = struct {
    map_id: UndoMapId,
    /// The previous state. If false, "key does not exist" = remove at pop, if true, "key exists in prev" = put at pop.
    was_present: bool,
    /// Key used for lookup at pop (value at mutation time, caller guarantees arena lifetime).
    key: []const u8,
    /// Meaningful only when was_present == true. The union variant is determined by map_id (untagged).
    prev: UndoPrev,
};

fn UndoMapMeta(comptime map_id: UndoMapId) type {
    const Value = switch (map_id) {
        .star_vars => CrossVarTarget,
        .star_mixins, .star_functions => CrossCallableTarget,
        .star_placeholders, .star_builtin_fns, .star_builtin_vars, .prog_mixin_names, .prog_function_names => u32,
        .import_star_vars => ImportStarVar,
        .ambiguous_star_vars, .ambiguous_star_mixins, .ambiguous_star_functions, .seen_mixin_decls, .seen_function_decls => void,
    };
    return struct {
        const Map = std.StringHashMapUnmanaged(Value);

        inline fn getMap(ctx: *Ctx) *Map {
            return switch (map_id) {
                .prog_mixin_names => &ctx.prog.mixin_names,
                .prog_function_names => &ctx.prog.function_names,
                .star_vars => &ctx.star_vars,
                .star_mixins => &ctx.star_mixins,
                .star_functions => &ctx.star_functions,
                .star_placeholders => &ctx.star_placeholders,
                .star_builtin_fns => &ctx.star_builtin_fns,
                .star_builtin_vars => &ctx.star_builtin_vars,
                .import_star_vars => &ctx.import_star_vars,
                .ambiguous_star_vars => &ctx.ambiguous_star_vars,
                .ambiguous_star_mixins => &ctx.ambiguous_star_mixins,
                .ambiguous_star_functions => &ctx.ambiguous_star_functions,
                .seen_mixin_decls => &ctx.seen_mixin_decls,
                .seen_function_decls => &ctx.seen_function_decls,
            };
        }

        inline fn wrapPrev(val: Value) UndoPrev {
            return switch (map_id) {
                .star_vars => .{ .var_target = val },
                .star_mixins, .star_functions => .{ .callable_target = val },
                .star_placeholders, .star_builtin_fns, .star_builtin_vars, .prog_mixin_names, .prog_function_names => .{ .u32_v = val },
                .import_star_vars => .{ .import_star_var = val },
                .ambiguous_star_vars, .ambiguous_star_mixins, .ambiguous_star_functions, .seen_mixin_decls, .seen_function_decls => .{ .void_v = {} },
            };
        }

        inline fn unwrapPrev(prev: UndoPrev) Value {
            return switch (map_id) {
                .star_vars => prev.var_target,
                .star_mixins, .star_functions => prev.callable_target,
                .star_placeholders, .star_builtin_fns, .star_builtin_vars, .prog_mixin_names, .prog_function_names => prev.u32_v,
                .import_star_vars => prev.import_star_var,
                .ambiguous_star_vars, .ambiguous_star_mixins, .ambiguous_star_functions, .seen_mixin_decls, .seen_function_decls => {},
            };
        }
    };
}

const UndoLayerKind = enum(u8) {
    /// `pushScope`: Revert all 13 map entries in reverse order.
    full_scope,
    /// `pushCallableScope`: 9 star map only revert, 4 extra map propagate to parent layer.
    callable_scope,
    /// inline import-star snapshot in top-level `@import`. 9 star map only revert,
    /// 4 extra map propagate to parent (declare mixin/function remains on importer side).
    inline_import_star,
};

const UndoLayer = struct {
    kind: UndoLayerKind,
    entries: std.ArrayListUnmanaged(UndoEntry) = .empty,
    /// Length of `forward_rules` to save during `pushScope` / `pushCallableScope`.
    /// Not used in inline_import_star layer (caller manages import_forward_before with a separate variable).
    forward_rules_len: usize = 0,
};

const ForwardRuleResolved = data_mod.ForwardRuleResolved;
pub const ModuleRecord = data_mod.ModuleRecord;
pub const PersistentResolveContext = data_mod.PersistentResolveContext;
const StaticEvalListStore = data_mod.StaticEvalListStore;

const PendingCallableDefaultKind = enum(u1) {
    mixin,
    function,
};

const PendingUseBinding = MapEntry(UseBinding);

const PendingCallableDefault = struct {
    kind: PendingCallableDefaultKind,
    callable_id: u32,
    param_index: u32,
    expr_text: []const u8,
    /// Where `expr_text` starts in the module's source.
    expr_offset: u32 = 0,
    use_bindings: []const PendingUseBinding,
    /// How many global callables were declared before the one it is of.
    global_count: u32,
};

const CallableDeclContext = enum(u2) {
    none,
    mixin,
    function,
};

const ScopeFlags = struct {
    is_flow_control: bool = false,
    /// Its variables last through every pass of the loop.
    is_loop: bool = false,
    is_callable_boundary: bool = false,
    /// That of a content block's body.
    is_content_boundary: bool = false,
    /// In the scope of a content block: a mixin or function is declared in it.
    has_callables: bool = false,
    needs_scope_restore: bool = false,
    /// `late_lookups.items.len` where the scope starts.
    late_lookups_start: u32 = 0,
};

/// A function or mixin declared in a scope other than the global one.
const BlockCallable = struct {
    key: data_mod.CallableKey,
    prev: u32,
    id: u32,
    /// `scopes.items.len` where it is declared.
    level: u32,
    /// Set by the declaration for the callables before it that name it.
    slot: ?SlotId,
    /// `late_lookups.items.len` where it is declared.
    late_lookups_end: u32,
};

const BlockStatements = struct {
    ast: *const ast_flat.Ast,
    children: []const u32,
    /// The names of the functions it declares, `_` as `-`.
    functions: *const std.StringHashMapUnmanaged(void),
    /// `scopes.items.len` in the block.
    level: u32,
    /// Where the `@import` being resolved is.
    at: u32 = 0,
};

const calc_arg_marker = "\x01zsass-calc-arg:";
const calc_interp_marker = "\x01zsass-calc-interp:";
const calc_interp_preserve_start = "\x01zsass-calc-preserve:";
const calc_interp_preserve_end = "\x02";
const calc_interp_preserve_slash = "\x03";

const Ctx = struct {
    ast: *const ast_flat.Ast,
    pool: *InternPool,
    prog: *ResolvedProgram,
    a: std.mem.Allocator,
    root_alloc: std.mem.Allocator,
    module_path: []const u8 = "",
    loader: ?*ModuleResolver = null,
    static_eval_store: *StaticEvalListStore,
    color_pool: ?*value_mod.ColorPool = null,

    scopes: std.ArrayListUnmanaged(std.StringHashMapUnmanaged(SlotId)) = .empty,
    scope_flags: std.ArrayListUnmanaged(ScopeFlags) = .empty,
    star_vars: std.StringHashMapUnmanaged(CrossVarTarget) = .empty,
    ambiguous_star_vars: std.StringHashMapUnmanaged(void) = .empty,
    star_mixins: std.StringHashMapUnmanaged(CrossCallableTarget) = .empty,
    ambiguous_star_mixins: std.StringHashMapUnmanaged(void) = .empty,
    star_functions: std.StringHashMapUnmanaged(CrossCallableTarget) = .empty,
    ambiguous_star_functions: std.StringHashMapUnmanaged(void) = .empty,
    /// A @debug or @warn has been resolved: an error found later waits for
    /// the run, so that what they write comes first.
    has_runtime_diagnostics: bool = false,
    /// True once a star-imported mixin key contains both `-` and `_`.
    /// While false, star mixin lookups can skip the rare O(map) identifierEq fallback.
    star_mixins_have_mixed_alias_keys: bool = false,
    /// Same as `star_mixins_have_mixed_alias_keys` for `@use ... as *` function exports.
    star_functions_have_mixed_alias_keys: bool = false,
    /// Every key of `star_functions` with a `_` there has been, spelled with
    /// `-`. Keys are never taken out, so it may hold more.
    star_functions_underscore_keys: std.StringHashMapUnmanaged(void) = .empty,
    /// Set when `star_functions_underscore_keys` could not take a key.
    star_functions_underscore_keys_incomplete: bool = false,
    star_placeholders: std.StringHashMapUnmanaged(u32) = .empty,
    star_builtin_fns: std.StringHashMapUnmanaged(u32) = .empty,
    /// A `sass:math` variable in the global scope -> its index in
    /// `builtin_mod.math_variable_names`.
    star_builtin_vars: std.StringHashMapUnmanaged(u32) = .empty,
    /// The built-in members `@use`d `as *` anywhere in the file, imported
    /// files included, which leave no scope: what run-time lookups such as
    /// `meta.get-function($name)` find.
    runtime_star_builtin_fns: std.StringHashMapUnmanaged(u32) = .empty,
    runtime_star_builtin_vars: std.StringHashMapUnmanaged(u32) = .empty,
    /// Var name exposed from `@forward` via `@import`.
    import_star_vars: std.StringHashMapUnmanaged(ImportStarVar) = .empty,
    forward_rules: std.ArrayListUnmanaged(ForwardRuleResolved) = .empty,
    /// Undo log of map mutation to be undone by Scope push/pop.
    /// Replaced the old `scope_snapshots`(ScopedImportSnapshot) with a log proportional to the number of mutations (P5).
    undo_layers: std.ArrayListUnmanaged(UndoLayer) = .empty,
    next_local_slot: SlotId = 0,
    next_mixin_id: MixinId = 0,
    next_function_id: FunctionId = 0,
    /// True while resolving a mixin/function body (locals continue param slots).
    in_callable: bool = false,
    /// True only during the deferred callable-default resolution pass.
    /// Suppresses cross-module static value materialization of var refs so
    /// ParamDefault can hold a cross_slot entry (evaluated at call time)
    /// rather than a materialized .list/.literal expression that the
    /// compiler's compileParamDefault cannot encode.
    resolving_callable_default: bool = false,
    /// Whether the legacy if() calls of the module's text were warned
    /// about when it was parsed.
    legacy_if_warned_on_parse: bool = false,
    flow_control_depth: u32 = 0,
    callable_decl_context: CallableDeclContext = .none,
    /// `global_slot_base` of the mixin being resolved.
    mixin_global_slot_base: SlotId = 0,
    /// Set once they are asked for: see `misplacedRules`.
    misplaced_rules: ?[]const MisplacedRule = null,
    seen_mixin_decls: std.StringHashMapUnmanaged(void) = .empty,
    seen_function_decls: std.StringHashMapUnmanaged(void) = .empty,
    /// Those of the scopes being resolved, in order.
    block_callables: std.ArrayListUnmanaged(BlockCallable) = .empty,
    /// The blocks, and the files imported there, that have rules an earlier
    /// one of theirs may need to know of.
    block_statements: std.ArrayListUnmanaged(BlockStatements) = .empty,
    multiline_comma_line: MultilineCommaLine = .{},
    /// While a deferred default is resolved: how many global callables were
    /// declared before the one it belongs to.
    callable_default_global_count: ?u32 = null,

    mixin_accepts_content: bool = false,

    /// Visiting stack while resolving Sass file `@import` (anti-circulation). Absolute path.
    visiting_imports: std.ArrayListUnmanaged([]const u8) = .empty,
    /// When `@import` inline expands child top stmts to parent, the caller of resolveStmt
    /// Top_list / Temporarily retain extra data to be included in body_roots.
    pending_extra_top: std.ArrayListUnmanaged(StmtIndex) = .empty,
    /// What the variables that the `@import` of this file saw configure the
    /// modules it forwards with.
    import_config: std.ArrayListUnmanaged(WithConfigEntry) = .empty,
    /// Direct `@use ... with` / `@forward ... with` entries supplied by the
    /// parent while this module is being resolved. These entries must be
    /// visible to this module's own top-level `!default` variables before
    /// nested module directives are resolved.
    initial_config_entries: []const WithConfigEntry = &.{},
    /// Body depth such as `stmt_style_rule` / `stmt_at_rule` / `stmt_at_root`.
    /// top-level `!default` Used for collection judgment.
    nested_stmt_depth: u32 = 0,
    /// `scopes.items.len` and `nested_stmt_depth` at the top level of the
    /// file being resolved, which an @import nested in a rule raises.
    file_root_scopes: usize = 0,
    /// How many scopes are around the statements of a file that is imported
    /// in a nested scope and loads modules: these set the global variables
    /// that exist, as its top level.
    import_global_scopes: ?usize = null,
    /// The first of `forward_rules` in the file being resolved.
    file_forward_start: usize = 0,
    file_root_nested_depth: u32 = 0,
    /// enclosing style-rule depth (common to plain-CSS / Sass).
    style_rule_depth: u32 = 0,
    /// enclosing plain-CSS style-rule depth.
    plain_css_style_rule_depth: u32 = 0,
    /// nested property-namespace depth (`foo: { ... }`).
    property_namespace_depth: u32 = 0,
    /// `property_namespace_depth` around the innermost content block.
    content_property_namespace_depth: u32 = 0,
    /// enclosing `@include` content-block depth.
    content_block_depth: u32 = 0,
    /// `content_block_depth` where the file being resolved is imported.
    file_content_block_depth: u32 = 0,
    /// enclosing at-rules that hold declarations of their own.
    declaration_at_rule_depth: u32 = 0,
    /// function/mixin parameter default expressions that must be resolved after the
    /// full module (including `@import` inline expansion) is known.
    pending_callable_defaults: std.ArrayListUnmanaged(PendingCallableDefault) = .empty,
    /// Namespace bindings captured at callable declaration time while resolving a
    /// deferred parameter default. This keeps `@import`ed callables independent of
    /// the importer's file-scoped `@use` namespace set.
    deferred_callable_default_use_bindings: []const PendingUseBinding = &.{},
    /// selector literal validation result cache (key: InternId).
    literal_selector_syntax_cache: std.AutoHashMapUnmanaged(InternId, bool) = .empty,
    user_function_lookup_cache: std.AutoHashMapUnmanaged(u64, CallableTarget) = .empty,
    user_mixin_lookup_cache: std.AutoHashMapUnmanaged(u64, CallableTarget) = .empty,
    /// `@use` / `@forward` is only allowed at the beginning of top-level.
    /// Maintain the leading rule even after crossing comment/var/import/mixin/function/@charset.
    module_directive_locked: bool = false,
    /// `@supports` / interpolated at-rule / custom CSS `@function --*` etc.
    /// In the context of plain-CSS treatment, make undefined `$var` literal instead of making it a hard error.
    allow_unknown_var_literal: bool = false,
    /// Resolving calc()/calc-size() argument expression while true.
    /// Keep bare identifier as literal_string with marker,
    /// Enable arithmetic preserving on the runtime side.
    calc_arg_mode: bool = false,
    /// Resolving the arguments of a CSS calculation function.
    in_calculation_args: bool = false,
    /// `calculationIssue` reports only values and operations a calculation
    /// does not take, not how its values are set side by side.
    calc_issue_values_only: bool = false,
    /// Inside those of one whose arguments must be a calculation, where a
    /// value that is none fails when it is known.
    in_strict_calculation_args: bool = false,
    /// In the arguments of a calculation that has no Sass function to
    /// fall back to, where `1px + 1` is an error.
    strict_calculation_sums: bool = false,
    /// How far `ast.source` is from the source spans refer to, inside a
    /// sub-parse: a position there plus this is one in the module's source.
    sub_source_delta: i64 = 0,
    /// The AST of the file a sub-expression was parsed from.
    file_ast: ?*const ast_flat.Ast = null,
    /// The source of the file being resolved: the module's, or that of a
    /// file an @import brought in, which the module's line table is not for.
    file_source: []const u8 = "",
    // Cached in the compilation arena, including while an import is inlined.
    warning_source: []const u8 = "",
    warning_line_starts: []const u32 = &.{},
    /// `infinity` / `pi` etc. in CSS math call arguments such as clamp/hypot
    /// Use number-ish identifier for numerical resolution without turning it into a marker.
    calc_arg_allow_numberish_ident_literals: bool = false,
    /// Whether declaration value is being resolved.
    /// Used to determine the declaration context of slash ambiguity (`/`).
    in_declaration_value: bool = false,
    /// How many parentheses enclose the expression being resolved, those
    /// of a function call included and the right side of an operator
    /// counting as one. Inside them `1/2` is a division, as it has been;
    /// the official CLI keeps the text in some of these places too.
    slash_paren_depth: u32 = 0,
    /// While an expression in parentheses, in brackets, or the arguments
    /// of a call is resolved: which of its divisions the official CLI
    /// reads as inside parentheses.
    slash_sim: ?*const SlashSim = null,
    /// The expression being resolved is an operand of an operator, where
    /// a `/` between numbers divides and warns rather than separates.
    slash_operand: bool = false,
    /// The expression being resolved is a value bound to a variable, an
    /// argument, or a return value: numbers with a slash between them
    /// divide there, warning with their values.
    slash_bound: bool = false,
    /// Resolving a branch of the legacy if(), which runs only when it is
    /// taken: a variable nothing declares fails then, not now.
    in_lazy_branch: bool = false,
    /// In an argument of `min()`, `max()`, `round()`, or `abs()` (1 to 4):
    /// see `fallback_calculation` of a binary expression.
    fallback_calculation: u3 = 0,
    /// Declaration value validation in plain-CSS context. custom CSS `@function --*`
    /// Set it to false in the immediate body to maintain CSS text compatibility rules.
    plain_css_validate_values: bool = true,
    origin_stack: std.ArrayListUnmanaged(OriginId) = .empty,

    fn deinitScopes(self: *Ctx, alloc: std.mem.Allocator) void {
        for (self.scopes.items) |*m| {
            m.deinit(alloc);
        }
        self.scopes.deinit(alloc);
        self.scope_flags.deinit(alloc);
        self.star_vars.deinit(alloc);
        self.ambiguous_star_vars.deinit(alloc);
        self.star_mixins.deinit(alloc);
        self.ambiguous_star_mixins.deinit(alloc);
        self.star_functions.deinit(alloc);
        self.star_functions_underscore_keys.deinit(alloc);
        self.ambiguous_star_functions.deinit(alloc);
        self.star_placeholders.deinit(alloc);
        self.star_builtin_fns.deinit(alloc);
        self.runtime_star_builtin_fns.deinit(alloc);
        self.runtime_star_builtin_vars.deinit(alloc);
        self.star_builtin_vars.deinit(alloc);
        self.import_star_vars.deinit(alloc);
        self.forward_rules.deinit(alloc);
        for (self.undo_layers.items) |*layer| {
            layer.entries.deinit(alloc);
        }
        self.undo_layers.deinit(alloc);
        self.seen_mixin_decls.deinit(alloc);
        self.seen_function_decls.deinit(alloc);
        self.block_callables.deinit(alloc);
        self.block_statements.deinit(alloc);
        if (self.misplaced_rules) |rules| alloc.free(rules);
        self.visiting_imports.deinit(alloc);
        self.pending_extra_top.deinit(alloc);
        self.import_config.deinit(alloc);
        self.pending_callable_defaults.deinit(alloc);
        self.literal_selector_syntax_cache.deinit(alloc);
        self.user_function_lookup_cache.deinit(alloc);
        self.user_mixin_lookup_cache.deinit(alloc);
        self.origin_stack.deinit(alloc);
    }

    pub fn currentOrigin(self: *const Ctx) OriginId {
        if (self.origin_stack.items.len == 0) return .invalid;
        return self.origin_stack.items[self.origin_stack.items.len - 1];
    }

    pub fn markScopeRestoreDirty(self: *Ctx) void {
        if (self.scope_flags.items.len == 0) return;
        self.scope_flags.items[self.scope_flags.items.len - 1].needs_scope_restore = true;
    }

    /// Push one scope and also add one undo log layer. layer kind = full_scope.
    pub fn pushScope(self: *Ctx, alloc: std.mem.Allocator) !void {
        try self.undo_layers.append(alloc, .{
            .kind = .full_scope,
            .forward_rules_len = self.forward_rules.items.len,
        });
        errdefer {
            var popped = self.undo_layers.pop().?;
            popped.entries.deinit(alloc);
        }
        try self.scopes.append(alloc, .{});
        errdefer _ = self.scopes.pop();
        try self.scope_flags.append(alloc, .{ .late_lookups_start = @intCast(self.prog.late_lookups.items.len) });
    }

    /// Scope for callable body. 9 star map only revert when pop, 4 extra map (prog.mixin_names
    /// etc.) is propagated to the parent layer to maintain the "pre-order callable name" specification.
    fn pushCallableScope(self: *Ctx, alloc: std.mem.Allocator) !void {
        try self.undo_layers.append(alloc, .{
            .kind = .callable_scope,
            .forward_rules_len = self.forward_rules.items.len,
        });
        errdefer {
            var popped = self.undo_layers.pop().?;
            popped.entries.deinit(alloc);
        }
        try self.scopes.append(alloc, .{});
        errdefer _ = self.scopes.pop();
        try self.scope_flags.append(alloc, .{ .is_callable_boundary = true });
    }

    fn pushTransientExprScope(self: *Ctx, alloc: std.mem.Allocator) !void {
        try self.scopes.append(alloc, .{});
        errdefer _ = self.scopes.pop();
        try self.scope_flags.append(alloc, .{ .late_lookups_start = @intCast(self.prog.late_lookups.items.len) });
    }

    pub fn popScope(self: *Ctx, alloc: std.mem.Allocator) void {
        var m = self.scopes.pop().?;
        self.removeStaticValuesForScope(&m);
        m.deinit(alloc);
        const flags = self.scope_flags.pop().?;
        while (self.block_statements.getLastOrNull()) |last| {
            if (last.level <= self.scopes.items.len) break;
            _ = self.block_statements.pop();
        }
        while (self.block_callables.getLastOrNull()) |last| {
            if (last.level <= self.scopes.items.len) break;
            const entry = self.prog.last_block_callable.getPtr(last.key).?;
            if (last.prev == data_mod.no_prev) {
                _ = self.prog.last_block_callable.remove(last.key);
            } else entry.* = last.prev;
            _ = self.block_callables.pop();
        }
        // Reproduction of old popScope semantics:
        //- needs_scope_restore == false  ->  don't rewind anything (entries discard, forward_rules truncate only)
        //- in_callable or is_callable_boundary  ->  9 star map only revert, 4 extra map propagate to parent
        // (= leave provisional name pre-reserved in callable body in outer)
        //- else  ->  all entries in reverse order revert
        self.popScopeUndoLayer(alloc, flags.needs_scope_restore, self.in_callable or flags.is_callable_boundary);
    }

    fn popTransientExprScope(self: *Ctx, alloc: std.mem.Allocator) void {
        var m = self.scopes.pop().?;
        self.removeStaticValuesForScope(&m);
        m.deinit(alloc);
        _ = self.scope_flags.pop().?;
    }

    fn removeStaticValuesForScope(self: *Ctx, scope: *const std.StringHashMapUnmanaged(SlotId)) void {
        var it = scope.iterator();
        while (it.next()) |entry| {
            const slot = entry.value_ptr.*;
            if (decodeCrossAssignSlot(slot) != null) continue;
            removeStaticSlotValue(self.prog, slot);
        }
    }

    /// Start a top-level inline import-star snapshot of the `@import` route.
    /// Don't touch scope/scope_flags, just add one layer to undo_layers.
    pub fn pushInlineImportStarLayer(self: *Ctx, alloc: std.mem.Allocator) !void {
        try self.undo_layers.append(alloc, .{
            .kind = .inline_import_star,
            // forward_rules is managed independently by the caller (resolveImportInline), so
            // Do not save here (do not truncate when layer.kind == inline_import_star even in popUndoLayer).
            .forward_rules_len = 0,
        });
    }

    pub fn popInlineImportStarLayer(self: *Ctx, alloc: std.mem.Allocator) void {
        std.debug.assert(self.undo_layers.items.len > 0);
        std.debug.assert(self.undo_layers.items[self.undo_layers.items.len - 1].kind == .inline_import_star);
        // inline_import_star means old `restoreImportStarOnly`: 9 revert map in reverse order, 4 leave extra map mutations in outer.
        // In the old code, top_level_star_snapshot was only taken with `import_is_top_level == true` (= scopes.items.len==0),
        // The outer scope to propagate does not exist. Therefore, 4 extra map entries are left in outer with **discard**.
        var layer = self.undo_layers.pop().?;
        defer layer.entries.deinit(alloc);
        var i: usize = layer.entries.items.len;
        while (i > 0) {
            i -= 1;
            const entry = layer.entries.items[i];
            if (entry.map_id.isStarOnly()) {
                self.applyUndoEntry(alloc, entry);
            }
            // 4 extra map entry: discard, mutations remain outside (top-level prog.mixin_names, etc.).
        }
    }

    /// pop for scope-stack. Reproduce the semantics of the old popScope.
    /// - needs_restore == false: forward_rules truncate only, all entries discard (mutation remains as is)
    /// - use_callable_semantics == true: only 9 star map is reverted in reverse order, 4 extra map is propagate to parent layer
    /// (= leave the provisional name pre-reserved in the callable body in the outer scope)
    /// - else (full revert): Revert all entries in reverse order
    fn popScopeUndoLayer(
        self: *Ctx,
        alloc: std.mem.Allocator,
        needs_restore: bool,
        use_callable_semantics: bool,
    ) void {
        std.debug.assert(self.undo_layers.items.len > 0);
        var layer = self.undo_layers.pop().?;
        defer layer.entries.deinit(alloc);
        // forward_rules truncate is always done (old popScope: snap.forward_rules_len restored)
        self.forward_rules.items.len = layer.forward_rules_len;

        if (!needs_restore) {
            // The mutation did not occur within scope, or the change was intended to be ``non-reversible.''
            // Ignore entries (matches old logic: `if (!flags.needs_scope_restore) return;`).
            return;
        }

        const has_parent = self.undo_layers.items.len > 0;
        var i: usize = layer.entries.items.len;
        while (i > 0) {
            i -= 1;
            const entry = layer.entries.items[i];
            const star_only = entry.map_id.isStarOnly();
            const revert_here = if (use_callable_semantics) star_only else true;
            if (revert_here) {
                self.applyUndoEntry(alloc, entry);
            } else if (has_parent) {
                const parent = &self.undo_layers.items[self.undo_layers.items.len - 1];
                parent.entries.append(alloc, entry) catch |err| {
                    std.debug.panic("undo log propagation OOM: {s}", .{@errorName(err)});
                };
            }
            // !revert_here && !has_parent: top-level commit, entry is discarded
            // (With old callable_boundary pop and without outer, 4 extra map mutation remains).
        }
    }

    fn applyUndoEntry(self: *Ctx, alloc: std.mem.Allocator, entry: UndoEntry) void {
        switch (entry.map_id) {
            inline else => |tag| {
                const Meta = UndoMapMeta(tag);
                const map = Meta.getMap(self);
                if (entry.was_present) {
                    map.put(alloc, entry.key, Meta.unwrapPrev(entry.prev)) catch |err|
                        std.debug.panic("undo restore " ++ @tagName(tag) ++ " OOM: {s}", .{@errorName(err)});
                    switch (tag) {
                        .star_mixins => noteStarMixinMapKey(self, entry.key),
                        .star_functions => noteStarFunctionMapKey(self, entry.key),
                        else => {},
                    }
                } else {
                    _ = map.remove(entry.key);
                }
            },
        }
    }

    pub inline fn recordMapMut(self: *Ctx, alloc: std.mem.Allocator, comptime map_id: UndoMapId, key: []const u8) !void {
        if (self.undo_layers.items.len == 0) return;
        const top = &self.undo_layers.items[self.undo_layers.items.len - 1];
        const Meta = UndoMapMeta(map_id);
        const map = Meta.getMap(self);
        if (map.getEntry(key)) |e| {
            try top.entries.append(alloc, .{
                .map_id = map_id,
                .was_present = true,
                .key = e.key_ptr.*,
                .prev = Meta.wrapPrev(e.value_ptr.*),
            });
        } else {
            try top.entries.append(alloc, .{
                .map_id = map_id,
                .was_present = false,
                .key = key,
                .prev = .{ .void_v = {} },
            });
        }
    }

    fn currentScope(self: *Ctx) *std.StringHashMapUnmanaged(SlotId) {
        return &self.scopes.items[self.scopes.items.len - 1];
    }

    fn currentScopeFlags(self: *Ctx) *ScopeFlags {
        return &self.scope_flags.items[self.scope_flags.items.len - 1];
    }

    /// Whether the variable of that name in use is one an `@import` in a
    /// nested scope forwards: no scope inside that one has its own.
    fn nestedImportHasVar(self: *Ctx, name_id: InternId) bool {
        const name = self.pool.get(name_id);
        const depth = (self.lookupImportStarVar(name) orelse return false).depth;
        if (depth == 0 or depth > self.scopes.items.len) return false;
        for (self.scopes.items[depth..]) |*scope| {
            if (lookupSlotInsensitive(scope, name) != null) return false;
        }
        return true;
    }

    fn lookupImportStarVar(self: *const Ctx, name: []const u8) ?ImportStarVar {
        return name_lookup.lookupStringMapIdentifierInsensitive(ImportStarVar, &self.import_star_vars, name);
    }

    fn lookupImportStarVarPtr(self: *Ctx, name: []const u8) ?*ImportStarVar {
        return self.import_star_vars.getPtr(self.importStarVarKey(name) orelse return null);
    }

    fn importStarVarKey(self: *const Ctx, name: []const u8) ?[]const u8 {
        if (self.import_star_vars.getKey(name)) |key| return key;
        var it = self.import_star_vars.keyIterator();
        while (it.next()) |key| if (identifierEq(key.*, name)) return key.*;
        return null;
    }

    /// The global of this file that a bare assignment made after an `@import`
    /// forwarded a `!default` variable of the same name.
    fn ownGlobalOverImport(self: *const Ctx, name: []const u8) ?SlotId {
        const import_var = self.lookupImportStarVar(name) orelse return null;
        if (!import_var.from_default) return null;
        const slot = lookupGlobalSlot(self.prog, name) orelse return null;
        for (self.prog.assign_stmts.items[import_var.assigned_before..]) |assign| if (assign.slot == slot) return slot;
        return null;
    }

    fn importStarVarIsDefault(self: *const Ctx, name: []const u8) bool {
        return if (self.lookupImportStarVar(name)) |found| found.from_default else false;
    }

    fn lookupScopedSlot(self: *Ctx, name_id: InternId) ?SlotId {
        const name = self.pool.get(name_id);
        var i: usize = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (lookupSlotInsensitive(&self.scopes.items[i], name)) |s| return s;
        }
        return null;
    }

    /// The innermost scope that has the name is outside the callable being
    /// resolved, or the content block when that is in none: what is resolved
    /// runs in a frame of its own.
    fn scopedSlotIsOutsideCallable(self: *Ctx, name_id: InternId) bool {
        const name = self.pool.get(name_id);
        var i: usize = self.scopes.items.len;
        var crossed = false;
        while (i > 0) {
            i -= 1;
            if (lookupSlotInsensitive(&self.scopes.items[i], name) != null) return crossed;
            const flags = self.scope_flags.items[i];
            if (flags.is_callable_boundary or (flags.is_content_boundary and !self.in_callable)) crossed = true;
        }
        return false;
    }

    fn nearestPersistentScopeIndex(self: *Ctx) ?usize {
        var i: usize = self.scope_flags.items.len;
        while (i > 0) {
            i -= 1;
            if (!self.scope_flags.items[i].is_flow_control) return i;
        }
        return null;
    }

    /// Top-level flow control sets the global variables that exist, as code
    /// outside it does.
    fn setsGlobalsInFlow(self: *Ctx) bool {
        return self.flow_control_depth > 0 and self.setsExistingGlobals();
    }

    /// Whether the code being resolved is that of a top level, or of flow
    /// control there.
    fn setsExistingGlobals(self: *Ctx) bool {
        if (self.in_callable) return false;
        const nearest = self.nearestPersistentScopeIndex() orelse return true;
        return nearest < self.import_global_scopes orelse return false;
    }

    /// Whether an assignment in a file that is imported in a nested scope
    /// sets the global variable of that name.
    fn importSetsGlobal(self: *Ctx, name_id: InternId) bool {
        if (self.import_global_scopes == null or self.flow_control_depth > 0 or !self.setsExistingGlobals()) return false;
        const name = self.pool.get(name_id);
        if (self.lookupImportStarVar(name) != null) return false;
        const slot = lookupGlobalSlot(self.prog, name) orelse return false;
        if (self.lookupScopedSlot(name_id)) |scoped| {
            // One that is not set yet stands for the variable outside it.
            var current = scoped;
            while (self.prog.local_fallbacks.get(current)) |fallback| {
                if (!fallback.may_be_unset) break;
                current = fallback.outer;
            }
            if (current != slot) return false;
        }
        return hasResolvedAssignToSlot(self.prog, slot);
    }

    /// Whether the global at `slot` is one only code that may not run sets.
    fn globalMayBeUnset(self: *const Ctx, slot: SlotId) bool {
        return std.mem.findScalar(u32, self.prog.unknown_global_slots.items, slot) != null;
    }

    fn lookupStarVar(self: *Ctx, name_id: InternId) ?CrossVarTarget {
        return lookupConfigVarTargetInsensitive(&self.star_vars, self.pool.get(name_id));
    }

    fn lookupStarMixin(self: *Ctx, name: []const u8) ?CrossCallableTarget {
        return lookupStarMixinMapInsensitive(self, name);
    }

    fn lookupStarFunction(self: *Ctx, name: []const u8) ?CrossCallableTarget {
        return lookupStarFunctionMapInsensitive(self, name);
    }

    /// What the module is configured with for the variable `name`.
    fn lookupInitialConfig(self: *const Ctx, name: []const u8) ?WithConfigEntry {
        var default_entry: ?WithConfigEntry = null;
        for (self.initial_config_entries) |entry| {
            if (!identifierEq(entry.name, name)) continue;
            if (!entry.is_default) return entry;
            if (default_entry == null) default_entry = entry;
        }
        return default_entry;
    }

    /// What a module that this file forwards is configured with.
    pub fn forwardedConfig(self: *const Ctx) []const WithConfigEntry {
        return if (self.visiting_imports.items.len != 0) self.import_config.items else self.initial_config_entries;
    }

    /// A `!default` declaration of an imported file takes the value that the
    /// variable `name` would give a module forwarded after it.
    fn takeImportConfig(self: *Ctx, name: []const u8) void {
        for (self.import_config.items, 0..) |entry, i| {
            if (!identifierEq(entry.name, name)) continue;
            _ = self.import_config.swapRemove(i);
            return;
        }
    }

    fn declareGlobal(self: *Ctx, name_id: InternId) !SlotId {
        const name = self.pool.get(name_id);
        if (lookupGlobalSlot(self.prog, name)) |existing| return existing;
        // Reserve past any locals already allocated in the current resolution
        // context so later globals don't alias top-level nested locals or
        // callable locals that coexist with `!global` writes.
        const slot = @max(self.prog.next_global_slot, self.next_local_slot, self.prog.top_level_locals_end);
        self.prog.next_global_slot = slot + 1;
        if (self.next_local_slot < self.prog.next_global_slot) {
            self.next_local_slot = self.prog.next_global_slot;
        }
        self.prog.max_slot = @max(self.prog.max_slot, slot + 1);
        if (hasMixedIdentifierAliasChars(name)) {
            const canon = try name_lookup.canonicalAliasKeyAlloc(self.a, name);
            try self.prog.global_slots_mixed_alias.put(self.a, canon, slot);
        }
        try self.prog.global_slots.put(self.a, name, slot);
        return slot;
    }

    fn markDeclaredGlobal(self: *Ctx, name_id: InternId) !void {
        const name = self.pool.get(name_id);
        const gop = try self.prog.declared_global_names.getOrPut(self.a, name);
        if (!gop.found_existing) gop.key_ptr.* = try self.a.dupe(u8, name);
    }

    /// Whether the code being resolved runs once, before what follows it:
    /// it is in no callable, flow block or content block.
    fn runsOnceInOrder(self: *const Ctx) bool {
        return !self.in_callable and self.flow_control_depth == 0 and self.content_block_depth == 0;
    }

    fn inLoop(self: *const Ctx) bool {
        for (self.scope_flags.items) |flags| {
            if (flags.is_loop) return true;
        }
        return false;
    }

    /// Whether a content block of the file itself is around what is resolved.
    fn inContentBlock(self: *const Ctx) bool {
        return self.content_block_depth > self.file_content_block_depth;
    }

    fn slotIsGlobal(self: *const Ctx, slot: SlotId) bool {
        var it = self.prog.global_slots.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == slot) return true;
        }
        return false;
    }

    /// Whether a block around what is resolved declares a function `name`,
    /// here or further on.
    fn blockDeclaresFunction(self: *Ctx, name: []const u8) ResolveError!bool {
        var key: ?[]const u8 = null;
        defer if (key) |k| self.a.free(k);
        for (self.block_statements.items) |block| {
            if (block.functions.count() == 0) continue;
            if (key == null) key = try name_lookup.canonicalAliasKeyAlloc(self.a, name);
            if (block.functions.contains(key.?)) return true;
        }
        return false;
    }

    fn functionsDeclaredIn(self: *Ctx, children: []const u32) ResolveError!*const std.StringHashMapUnmanaged(void) {
        const functions = try self.a.create(std.StringHashMapUnmanaged(void));
        functions.* = .empty;
        for (children) |child| {
            const n = self.ast.getNode(@fromBackingInt(@intCast(child)));
            if (n.tag != .stmt_function_decl) continue;
            const name = self.pool.get(@fromBackingInt(@intCast(self.ast.getExtraU32(n.payload))));
            try functions.put(self.a, try name_lookup.canonicalAliasKeyAlloc(self.a, name), {});
        }
        return functions;
    }

    /// Declares the variables of a block that a mixin or function in it names
    /// before the statement that sets them: a call after that statement reads
    /// them, one before it what the name stands for outside. `children` are
    /// the statements of the block, or of a file imported there, whose scope
    /// is the current one.
    pub fn declareVariablesOfCallables(self: *Ctx, children: []const u32) ResolveError!void {
        if (self.in_callable) return;
        const first = for (children, 0..) |child, i| {
            switch (self.ast.getNode(@fromBackingInt(@intCast(child))).tag) {
                .stmt_mixin_decl, .stmt_function_decl, .stmt_import => break i,
                else => {},
            }
        } else return;
        const block: BlockStatements = .{ .ast = self.ast, .children = children, .functions = try self.functionsDeclaredIn(children), .level = @intCast(self.scopes.items.len) };
        try self.block_statements.append(self.a, block);
        const first_callable = for (children[first..], first..) |child, i| {
            const tag = self.ast.getNode(@fromBackingInt(@intCast(child))).tag;
            if (tag == .stmt_mixin_decl or tag == .stmt_function_decl) break i;
        } else return;
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        var named: std.StringHashMapUnmanaged(bool) = .empty;
        try collectCallableWords(arena.allocator(), self.ast, children, &named);
        try self.declareNamedVariables(arena.allocator(), &named, block, first_callable);
    }

    /// The same for the mixins and functions of a file that is imported in a
    /// block, whose statements are `children` of `ast`, and the variables
    /// set there after the `@import`.
    pub fn declareVariablesOfImport(self: *Ctx, ast: *const ast_flat.Ast, children: []const u32) ResolveError!void {
        if (self.in_callable) return;
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        var named: std.StringHashMapUnmanaged(bool) = .empty;
        var i = self.block_statements.items.len;
        while (i > 0) {
            i -= 1;
            const block = self.block_statements.items[i];
            if (block.level != self.scopes.items.len) break;
            const after = for (block.children, 0..) |child, index| {
                if (block.ast.getNode(@fromBackingInt(@intCast(child))).span_start > block.at) break index;
            } else continue;
            if (named.count() == 0) {
                try collectCallableWords(arena.allocator(), ast, children, &named);
                if (named.count() == 0) return;
            }
            try self.declareNamedVariables(arena.allocator(), &named, block, after);
        }
    }

    /// Declares the variables in `named` that the statements of `block` set
    /// from the one at `first` on.
    fn declareNamedVariables(self: *Ctx, arena: std.mem.Allocator, named: *const std.StringHashMapUnmanaged(bool), block: BlockStatements, first: usize) ResolveError!void {
        const saved_ast = self.ast;
        self.ast = block.ast;
        defer self.ast = saved_ast;
        var set: std.StringHashMapUnmanaged(void) = .empty;
        for (block.children, 0..) |child, i| {
            const n = self.ast.getNode(@fromBackingInt(@intCast(child)));
            switch (n.tag) {
                .stmt_variable_decl => {
                    const flags = self.ast.getExtraU32(n.payload + 2);
                    if ((flags & 2) != 0) continue;
                    const name_id: InternId = @fromBackingInt(@intCast(self.ast.getExtraU32(n.payload)));
                    const name = self.pool.get(name_id);
                    const key = try name_lookup.canonicalAliasKeyAlloc(arena, name);
                    if ((try set.getOrPut(arena, key)).found_existing) continue;
                    if (i < first or !named.contains(key)) continue;
                    if (lookupSlotInsensitive(self.currentScope(), name) != null or self.importSetsGlobal(name_id)) continue;
                    try self.declareVariableAhead(name_id, (flags & 1) != 0);
                },
                .stmt_import => {
                    // It may set any of them.
                    if (i < first or importStmtIsCssOnly(self, n)) continue;
                    const by_text = named.contains("variable-exists");
                    var it = named.iterator();
                    while (it.next()) |entry| {
                        if (!entry.value_ptr.* and !by_text) continue;
                        const name_id = try self.pool.intern(entry.key_ptr.*);
                        if (lookupSlotInsensitive(self.currentScope(), entry.key_ptr.*) != null) continue;
                        try self.declareVariableAhead(name_id, false);
                    }
                },
                else => {},
            }
        }
    }

    /// Declares a variable that may be read before it is set, as in flow
    /// control.
    fn declareVariableAhead(self: *Ctx, name_id: InternId, is_default: bool) ResolveError!void {
        self.flow_control_depth += 1;
        defer self.flow_control_depth -= 1;
        const target = try localAssignTarget(self, name_id, is_default, true);
        const outer = target.outer orelse return;
        _ = try self.declareLocalOver(name_id, outer, target.assigns_outer);
    }

    /// Declares a local variable that stands for the one at `outer` while it
    /// is not set.
    fn declareLocalOver(self: *Ctx, name_id: InternId, outer: SlotId, assigns_outer: bool) !SlotId {
        // Past every slot of the module: another callable's would share the
        // entry.
        const slot = try self.addLocal(name_id, @max(self.next_local_slot, self.prog.max_slot));
        try self.prog.local_fallbacks.put(self.a, slot, .{
            .outer = outer,
            .assigns_outer = assigns_outer,
            .assigns_global = self.setsGlobalsInFlow(),
        });
        return slot;
    }

    pub fn declareLocal(self: *Ctx, name_id: InternId) !SlotId {
        const name = self.pool.get(name_id);
        if (lookupSlotInsensitive(self.currentScope(), name)) |existing| return existing;
        // Callable bodies may discover a later top-level variable as a global
        // while resolving the body, then continue resolving sibling flow-control
        // scopes.  Local slots must not reuse that global frame slot, otherwise
        // a loop variable can overwrite/clear the global fallback value at run
        // time.
        while (self.slotIsGlobal(self.next_local_slot) or self.prog.local_fallbacks.contains(self.next_local_slot)) {
            self.next_local_slot += 1;
        }
        return self.addLocal(name_id, self.next_local_slot);
    }

    fn addLocal(self: *Ctx, name_id: InternId, slot: SlotId) !SlotId {
        self.next_local_slot = slot + 1;
        self.prog.max_slot = @max(self.prog.max_slot, slot + 1);
        if (!self.in_callable) self.prog.top_level_locals_end = @max(self.prog.top_level_locals_end, slot + 1);
        try self.currentScope().put(self.a, self.pool.get(name_id), slot);
        return slot;
    }
};

fn lookupStaticSlotValue(prog: *const ResolvedProgram, slot: SlotId) ?value_mod.Value {
    for (prog.static_slot_values.items) |entry| {
        if (entry.slot == slot) return entry.value;
    }
    return null;
}

/// Determine whether Slot is a module variable declared with `!default`. with `@use ... with`
/// Used to hold static references to slots that can be overwritten (static branch pruning / inline).
fn slotIsConfigurableDefault(prog: *const ResolvedProgram, slot: SlotId) bool {
    var it = prog.default_vars.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == slot) return true;
    }
    return false;
}

fn setStaticSlotValue(prog: *ResolvedProgram, alloc: std.mem.Allocator, slot: SlotId, value: value_mod.Value) !void {
    for (prog.static_slot_values.items) |*entry| {
        if (entry.slot == slot) {
            entry.value = value;
            return;
        }
    }
    try prog.static_slot_values.append(alloc, .{
        .slot = slot,
        .value = value,
    });
}

fn removeStaticSlotValue(prog: *ResolvedProgram, slot: SlotId) void {
    var i: usize = 0;
    while (i < prog.static_slot_values.items.len) : (i += 1) {
        if (prog.static_slot_values.items[i].slot != slot) continue;
        _ = prog.static_slot_values.swapRemove(i);
        return;
    }
}

/// The variable has a value that is not known, nor is it the one a `with`
/// clause gave.
fn forgetStaticSlotValue(prog: *ResolvedProgram, alloc: std.mem.Allocator, slot: SlotId) !void {
    removeStaticSlotValue(prog, slot);
    if (slotIsConfigurableDefault(prog, slot)) try prog.callable_set_slots.put(alloc, slot, {});
}

/// Keeps what is known of the variable at `slot` in step with an assignment
/// to it that has been resolved, whose value is `value_expr`.
fn noteAssignedValue(ctx: *Ctx, slot: SlotId, value_expr: ExprIndex, is_default: bool) ResolveError!void {
    const cross = decodeCrossAssignSlot(slot) orelse {
        if (is_default) if (lookupStaticSlotValue(ctx.prog, slot)) |existing| {
            if (existing.kind() != .nil) return;
        };
        return updateTopLevelStaticConfigValue(ctx, slot, value_expr);
    };
    const loader = try requireModuleLoader(ctx);
    // What the other module's variable holds is part of its record, and the
    // modules that read it may be recorded with the value it had.
    if (loader.entry_unsafe) |flag| {
        flag.* = true;
        return error.UsermoduleIoFailure;
    }
    std.debug.assert(cross.module_id < loader.records_ptr.items.len);
    if (ctx.runsOnceInOrder() and !loader.runs_later) {
        if (is_default) {
            const existing = lookupModuleStaticOrConfigSeedValue(loader, cross.module_id, cross.slot) orelse return;
            if (existing.kind() != .nil) return;
        }
        return updateTopLevelStaticConfigValue(ctx, slot, value_expr);
    }
    const prog = &loader.records_ptr.items[cross.module_id].prog;
    // A callable, or `meta.load-css()` in one, has not set it unless it is
    // called.
    if (!ctx.in_callable and !loader.runs_later) removeStaticSlotValue(prog, cross.slot);
    try prog.callable_set_slots.put(prog.arena.allocator(), cross.slot, {});
}

fn effectiveConfigSeedValue(loader: *const ModuleResolver, module_id: u32, slot: SlotId) ?value_mod.Value {
    // Set since it was configured, to a value that is not known.
    if (module_id < loader.records_ptr.items.len and
        loader.records_ptr.items[module_id].prog.callable_set_slots.contains(slot)) return null;
    const key = packSeedKey(module_id, slot);
    const acc = loader.config_seed_accum.get(key) orelse return null;
    if (acc.explicit_set and acc.explicit_value.kind() != .nil) return acc.explicit_value;
    if (acc.default_set) return acc.default_value;
    if (acc.explicit_set) return acc.explicit_value;
    return null;
}

fn lookupModuleStaticSlotValue(loader: *const ModuleResolver, module_id: u32, slot: SlotId) ?value_mod.Value {
    if (module_id >= loader.records_ptr.items.len) return null;
    return lookupStaticSlotValue(&loader.records_ptr.items[module_id].prog, slot);
}

fn lookupModuleStaticOrConfigSeedValue(loader: *const ModuleResolver, module_id: u32, slot: SlotId) ?value_mod.Value {
    if (lookupModuleStaticSlotValue(loader, module_id, slot)) |value| return value;
    return effectiveConfigSeedValue(loader, module_id, slot);
}

const ResolverEvalEnv = struct {
    ctx: *Ctx,
    allow_configurable_defaults: bool = false,
    /// Set when the value read a variable a callable sets: the run may have
    /// another one. Without it such a variable has no value.
    used_callable_set: ?*bool = null,
    /// A failed built-in call keeps its message: the evaluation is the
    /// value's, not a guess the run makes again.
    keep_failure_message: bool = false,
    /// Set when the value is evaluated only here (a module configuration):
    /// the deprecations its built-in calls raise are reported, located at
    /// each call. Otherwise the VM evaluates the expression again and
    /// reports them.
    deprecation_opts: ?*deprecation_mod.DeprecationOpts = null,
    /// Set when the value would replace the expression (constant folding):
    /// a call that warns is then not folded, so the VM runs it and warns.
    /// Other static evaluations keep their value; the VM still runs the
    /// expression.
    probe_deprecations: bool = false,
    /// The whole value being evaluated, for the slash-div warning's wording.
    direct_value: ?ExprIndex = null,
    /// Evaluate string literals to their canonical text. Set when the result
    /// is a final value (a module configuration), not compiled again.
    canonical_literals: bool = false,

    pub fn allocator(self: *const ResolverEvalEnv) std.mem.Allocator {
        return self.ctx.a;
    }

    pub fn builtinDeprecations(self: *const ResolverEvalEnv) ?*deprecation_mod.DeprecationOpts {
        return self.deprecation_opts;
    }

    pub fn probeDeprecations(self: *const ResolverEvalEnv) bool {
        return self.probe_deprecations;
    }

    /// The slash-div deprecation for division `expr_idx`, when this value
    /// warns at all (a module configuration).
    pub fn slashDivDeprecation(self: *const ResolverEvalEnv, expr_idx: ExprIndex) resolver_eval.Error!void {
        const opts = self.deprecation_opts orelse return;
        const ctx = self.ctx;
        const span = ctx.prog.exprs.items[expr_idx].span;
        const source = ctx.ast.source;
        const direct = self.direct_value != null and self.direct_value.? == expr_idx;
        const message = deprecation_mod.slashDivMessage(ctx.a, source, span.start, span.end, direct);
        defer if (message) |m| ctx.a.free(m);
        const pos = data_mod.spanStartLineColOneBased(source.len, ctx.prog.line_starts, span.start);
        const end_pos = data_mod.spanStartLineColOneBased(source.len, ctx.prog.line_starts, span.end);
        deprecation_mod.emitDeprecationSpan(
            opts,
            .slash_div,
            message orelse "Using / for division outside of calc() is deprecated and will be removed in Dart Sass 2.0.0.",
            ctx.module_path,
            pos.line,
            pos.col,
            end_pos.line,
            end_pos.col,
        ) catch |err| switch (err) {
            error.FatalDeprecation => {
                error_format.recordErrorSpan(span.start, span.end, 0);
                return error.SassError;
            },
            else => return error.SassError,
        };
    }

    pub fn builtinCallSite(self: *const ResolverEvalEnv, offset: u32, end_offset: u32) ?deprecation_mod.CallSite {
        if (offset == std.math.maxInt(u32) or self.ctx.module_path.len == 0) return null;
        return .{ .path = self.ctx.module_path, .line_starts = self.ctx.prog.line_starts, .offset = offset, .end_offset = end_offset };
    }

    /// Long-lived alloc used when appending to Sidecar Value pool (number / callable / ...).
    /// If you append with per-module arena (`ctx.a`), bundle.deinit will appear after arena.deinit.
    /// Be sure to use ResolvedBundle.shared_value_pools_alloc to free the same memory again and segfault it.
    // Returns an alloc (= `ctx.root_alloc` = caller's allocator) with the same lifetime as ///.
    pub fn poolAlloc(self: *const ResolverEvalEnv) std.mem.Allocator {
        return self.ctx.root_alloc;
    }

    pub fn colorAllocator(self: *const ResolverEvalEnv) std.mem.Allocator {
        return self.ctx.root_alloc;
    }

    pub fn pool(self: *const ResolverEvalEnv) *InternPool {
        return self.ctx.pool;
    }

    pub fn numberPool(self: *const ResolverEvalEnv) *value_mod.NumberPool {
        return self.ctx.prog.value_number_pool;
    }

    pub fn listMetaPool(self: *const ResolverEvalEnv) *value_mod.ListMetaPool {
        return self.ctx.prog.value_list_meta_pool;
    }

    pub fn stringFlagsPool(self: *const ResolverEvalEnv) *value_mod.StringFlagsPool {
        return self.ctx.prog.value_string_flags_pool;
    }

    pub fn callablePayloadPool(self: *const ResolverEvalEnv) *value_mod.CallablePayloadPool {
        return self.ctx.prog.value_callable_payload_pool;
    }

    pub fn colorPool(self: *const ResolverEvalEnv) ?*value_mod.ColorPool {
        return self.ctx.color_pool;
    }

    pub fn lookupVar(self: *const ResolverEvalEnv, slot: SlotId) ?value_mod.Value {
        // The `!default` variable can be overwritten by a subsequent `@use ... with`, so the
        // Static branch pruning with static values is dangerous. Defer resolution until runtime eval.
        if (!self.allow_configurable_defaults and slotIsConfigurableDefault(self.ctx.prog, slot)) return null;
        if (!self.mayUseSlot(self.ctx.prog, slot)) return null;
        return lookupStaticSlotValue(self.ctx.prog, slot);
    }

    /// Whether the value known for `slot` may be used although a callable
    /// can set it.
    fn mayUseSlot(self: *const ResolverEvalEnv, prog: *const ResolvedProgram, slot: SlotId) bool {
        if (!prog.callable_set_slots.contains(slot)) return true;
        const used = self.used_callable_set orelse return false;
        used.* = true;
        return true;
    }

    pub fn lookupCrossVar(self: *const ResolverEvalEnv, module_id: u32, slot: SlotId) ?value_mod.Value {
        if (self.ctx.loader) |loader| {
            if (loader.runs_later or loader.loads_css) {
                const used = self.used_callable_set orelse return null;
                used.* = true;
            }
            if (module_id < loader.records_ptr.items.len) {
                const target_prog = &loader.records_ptr.items[module_id].prog;
                if (!self.mayUseSlot(target_prog, slot)) return null;
                if (lookupStaticSlotValue(target_prog, slot)) |value| return value;
                if (!self.allow_configurable_defaults and slotIsConfigurableDefault(target_prog, slot)) return null;
            }
            return effectiveConfigSeedValue(loader, module_id, slot);
        }
        return null;
    }

    pub fn getStaticList(self: *const ResolverEvalEnv, handle: value_mod.ListHandle) ?[]const value_mod.Value {
        const idx: usize = @intCast(handle);
        if (idx >= self.ctx.static_eval_store.lists.items.len) return null;
        return self.ctx.static_eval_store.lists.items[idx];
    }

    pub fn getStaticListPool(self: *const ResolverEvalEnv) []const []const value_mod.Value {
        return self.ctx.static_eval_store.lists.items;
    }

    pub fn pushStaticList(
        self: *const ResolverEvalEnv,
        items: []const value_mod.Value,
        separator: value_mod.ListSeparator,
        bracketed: bool,
        is_map: bool,
        slash_coercible: bool,
    ) !value_mod.Value {
        // A store shared by the files of a batch outlives their programs;
        // that of one file does not outlive its own.
        const store = self.ctx.static_eval_store;
        const alloc = if (store.owns_lists) self.ctx.prog.arena.allocator() else store.alloc;
        const stored = try alloc.dupe(value_mod.Value, items);
        const handle: value_mod.ListHandle = @intCast(store.lists.items.len);
        try store.lists.append(store.alloc, stored);
        return value_mod.Value.listWithMetaEx(handle, separator, bracketed, is_map, slash_coercible);
    }
};

fn tryStaticEvalValueWithConfigDefaults(ctx: *Ctx, expr: ExprIndex, allow_configurable_defaults: bool) ?value_mod.Value {
    var env: ResolverEvalEnv = .{
        .ctx = ctx,
        .allow_configurable_defaults = allow_configurable_defaults,
        .probe_deprecations = true,
    };
    return resolver_eval.eval(&env, ctx.prog, expr) catch null;
}

fn tryStaticEvalValue(ctx: *Ctx, expr: ExprIndex) ?value_mod.Value {
    return tryStaticEvalValueWithConfigDefaults(ctx, expr, false);
}

fn tryAppendStaticValueExpr(ctx: *Ctx, value: value_mod.Value, span: Span) ResolveError!?ExprIndex {
    switch (value.kind()) {
        .number => return try appendNumberLiteral(ctx.prog, ctx.a, value.asF64(ctx.prog.value_number_pool), value.unitId(ctx.prog.value_number_pool), span),
        .string => {
            const quoted = value.stringQuoted(ctx.prog.value_string_flags_pool.items);
            var id = value.stringIntern();
            const text = ctx.pool.get(id);
            // An unquoted value with a backslash cannot be written back: the
            // compiler would canonicalize its escapes again (`\\61` built by
            // string.unquote() must stay `\\61`, not become `a`).
            if (!quoted and std.mem.findScalar(u8, text, '\\') != null) return null;
            // A calculation is no literal string.
            if (!quoted and value.stringIsCalculation()) return null;
            // The value holds canonical text, and the compiler decodes a
            // quoted literal's escapes again. Write a backslash as `\\\\` so
            // the literal decodes back to this value.
            if (quoted and std.mem.findScalar(u8, text, '\\') != null) {
                const escaped = try std.mem.replaceOwned(u8, ctx.a, text, "\\", "\\\\");
                defer ctx.a.free(escaped);
                id = try ctx.pool.intern(escaped);
            }
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .literal_string,
                .payload = packLiteralStringPayload(
                    id,
                    quoted,
                    value.stringNamedColorLiteral(ctx.prog.value_string_flags_pool.items),
                ),
                .span = span,
            });
        },
        .boolean => return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_bool,
            .payload = if (value.p64Of() != 0) 1 else 0,
            .span = span,
        }),
        .nil => return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_null,
            .payload = 0,
            .span = span,
        }),
        .color => {
            const color_pool = ctx.color_pool orelse return null;
            const entry = value.colorEntry(color_pool).*;
            if (entry.space != .srgb or entry.missing != 0) return null;
            for (entry.channels) |channel| {
                if (!std.math.isFinite(channel) or channel < 0.0 or channel > 1.0) return null;
            }
            const channel_tol: f64 = 5e-6;
            for (entry.channels[0..3]) |channel| {
                const byte = std.math.clamp(channel, 0.0, 1.0) * 255.0;
                if (@abs(byte - @round(byte)) > channel_tol) return null;
            }
            const clamp_unit = struct {
                fn run(v: f64) f64 {
                    return std.math.clamp(v, 0.0, 1.0);
                }
            }.run;
            const clamp_byte = struct {
                fn run(v: f64) u8 {
                    const rounded: f64 = @round(std.math.clamp(v, 0.0, 255.0));
                    return @intFromFloat(rounded);
                }
            }.run;
            const rgba: u32 =
                (@as(u32, clamp_byte(clamp_unit(entry.channels[0]) * 255.0)) << 24) |
                (@as(u32, clamp_byte(clamp_unit(entry.channels[1]) * 255.0)) << 16) |
                (@as(u32, clamp_byte(clamp_unit(entry.channels[2]) * 255.0)) << 8) |
                @as(u32, clamp_byte(clamp_unit(entry.channels[3]) * 255.0));
            var flags: u8 = 0;
            if (entry.inspect_repr == .literal_long_hex) flags |= 0b0000_0001;
            if (entry.inspect_repr == .legacy_rgb_function) flags |= 0b0000_1000;
            if (entry.inspect_uppercase_hex) flags |= 0b0000_0010;
            if (entry.prefer_long_hex and entry.inspect_repr == .auto) flags |= 0b0000_0100;
            const color_idx: u32 = @intCast(ctx.prog.color_literals.items.len);
            try ctx.prog.color_literals.append(ctx.a, .{
                .rgba = rgba,
                .alpha = entry.channels[3],
                .flags = flags,
            });
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .literal_color,
                .payload = color_idx,
                .span = span,
            });
        },
        .list => {
            const handle: usize = @intCast(value.listHandle());
            if (handle >= ctx.static_eval_store.lists.items.len) return null;
            const items = ctx.static_eval_store.lists.items[handle];
            var elems: std.ArrayListUnmanaged(ExprIndex) = .empty;
            defer elems.deinit(ctx.a);
            try elems.ensureTotalCapacity(ctx.a, items.len);
            for (items) |item| {
                const child = try tryAppendStaticValueExpr(ctx, item, span) orelse return null;
                try elems.append(ctx.a, child);
            }
            const lmp = ctx.prog.value_list_meta_pool.items;
            return try appendListExprFromElems(
                ctx,
                elems.items,
                value.listSeparator(lmp),
                value.listBracketed(lmp),
                value.listIsMap(lmp),
                value.listCoerceSlash(lmp),
                span,
            );
        },
        else => return null,
    }
}

/// Whether chunks note where the values they store and write come from,
/// as source maps tell. Chunks that note them are not fused, so each note
/// stays at the instruction it is for.
pub threadlocal var note_value_origins: bool = false;

fn resolveExprMaybeStaticLiteral(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) ResolveError!ExprIndex {
    const expr = try resolveExpr(ast, ctx, node);
    // A source map tells where a variable's value comes from.
    if (note_value_origins) switch (ctx.prog.exprs.items[expr].kind) {
        .var_ref, .cross_var_ref => return expr,
        else => {},
    };
    // Inside a Flow control (@while/@for/@each/@if) or within a callable body,
    // static_slot_values remains the value at top-level initialization and is not updated, so
    // If static substitution is performed there, it will be inconsistent with the runtime value after reassignment.
    // Example: `$i: 1; @while ... { @include m($i); $i: $i + 1; }` inlines `$i` into literal 1.
    if (!ctx.runsOnceInOrder()) return expr;
    const n = ast.getNode(node);
    const span = Span{ .start = n.span_start, .end = n.span_end };
    const static_value = tryStaticEvalValue(ctx, expr) orelse return expr;
    return (try tryAppendStaticValueExpr(ctx, static_value, span)) orelse expr;
}

const WithConfigEntry = data_mod.WithConfigEntry;

const identifierEq = name_lookup.identifierEq;
const hasMixedIdentifierAliasChars = name_lookup.hasMixedIdentifierAliasChars;
const lookupConfigVarTargetInsensitive = name_lookup.lookupConfigVarTargetInsensitive;
const lookupCallableTargetInsensitive = name_lookup.lookupCallableTargetInsensitive;
const lookupIdentifierIdInsensitive = name_lookup.lookupIdentifierIdInsensitive;
const lookupIdentifierIdKeyInsensitive = name_lookup.lookupIdentifierIdKeyInsensitive;
const lookupVoidFlagInsensitive = name_lookup.lookupVoidFlagInsensitive;
const lookupUseBinding = name_lookup.lookupUseBinding;
const lookupStringMapIdentifierInsensitive = name_lookup.lookupStringMapIdentifierInsensitive;
const lookupStringMapIdentifierInsensitiveNoMixedKeys = name_lookup.lookupStringMapIdentifierInsensitiveNoMixedKeys;
const lookupStringMapIdentifierInsensitiveGated = name_lookup.lookupStringMapIdentifierInsensitiveGated;
const ModuleExports = data_mod.ModuleExports;

fn lookupExportsVarTarget(ex: *const ModuleExports, name: []const u8) ?VarTarget {
    return lookupStringMapIdentifierInsensitiveGated(VarTarget, &ex.vars, name, ex.vars_has_mixed_alias_keys);
}

fn lookupExportsDefaultVarTarget(ex: *const ModuleExports, name: []const u8) ?VarTarget {
    return lookupStringMapIdentifierInsensitiveGated(VarTarget, &ex.default_vars, name, ex.default_vars_has_mixed_alias_keys);
}

fn lookupExportsMixinTarget(ex: *const ModuleExports, name: []const u8) ?CallableTarget {
    return lookupStringMapIdentifierInsensitiveGated(CallableTarget, &ex.mixins, name, ex.mixins_has_mixed_alias_keys);
}

fn lookupExportsFunctionTarget(ex: *const ModuleExports, name: []const u8) ?CallableTarget {
    return lookupStringMapIdentifierInsensitiveGated(CallableTarget, &ex.functions, name, ex.functions_has_mixed_alias_keys);
}

const map_copy = @import("map_copy.zig");
const copyStringMapWithOwnedKeys = map_copy.copyStringMapWithOwnedKeys;
const copyStringSetWithOwnedKeys = map_copy.copyStringSetWithOwnedKeys;

/// markAmbiguousName in conjunction with scope undo log. set is ambiguous_star_* in ctx
/// (one of 3 types), specify specificity with map_id. record to undo log is
/// Only when there is an actual change from "non-existence to existence".
fn markAmbiguousNameCtx(
    ctx: *Ctx,
    map_id: UndoMapId,
    set: *std.StringHashMapUnmanaged(void),
    name: []const u8,
) !void {
    if (lookupVoidFlagInsensitive(set, name)) return;
    // Separately from case-insensitive lookup to determine found_existing with exact key match
    // View the result of getOrPut (same logic as old code).
    const gop = try set.getOrPut(ctx.a, name);
    if (gop.found_existing) return; // exact byte match existing, state unchanged
    const dup_key = try ctx.a.dupe(u8, name);
    gop.key_ptr.* = dup_key;
    if (ctx.undo_layers.items.len > 0) {
        const top = &ctx.undo_layers.items[ctx.undo_layers.items.len - 1];
        try top.entries.append(ctx.a, .{
            .map_id = map_id,
            .was_present = false,
            .key = dup_key,
            .prev = .{ .void_v = {} },
        });
    }
}

const sameCallableTarget = module_exports.sameCallableTarget;

fn internIdentifierDashCanonical(pool: *InternPool, alloc: std.mem.Allocator, name_id: InternId) !InternId {
    const raw = pool.get(name_id);
    var needs_normalize = false;
    for (raw) |c| {
        if (c == '_') {
            needs_normalize = true;
            break;
        }
    }
    if (!needs_normalize) return name_id;

    const buf = try alloc.alloc(u8, raw.len);
    defer alloc.free(buf);
    for (raw, 0..) |c, i| {
        buf[i] = if (c == '_') '-' else c;
    }
    return pool.intern(buf);
}

fn isDoubleDashIdentifier(name: []const u8) bool {
    return name.len >= 2 and name[0] == '-' and name[1] == '-';
}

fn cssIdentEquals(name: []const u8, expected_lower: []const u8) bool {
    if (name.len != expected_lower.len) return false;
    for (name, expected_lower) |raw, want| {
        var c = raw;
        if (c == '_') c = '-';
        if (std.ascii.toLower(c) != want) return false;
    }
    return true;
}

fn isReservedFunctionName(name: []const u8) bool {
    const reserved_lowercase = [_][]const u8{ "element", "expression", "url", "and", "or", "not" };
    for (reserved_lowercase) |r| {
        if (std.mem.eql(u8, name, r)) return true;
    }
    if (std.ascii.eqlIgnoreCase(name, "type")) return true;
    if (name.len > 1 and name[0] == '-') {
        if (std.mem.findScalar(u8, name[1..], '-')) |dash| {
            const base = name[dash + 2 ..];
            if (std.mem.eql(u8, base, "element")) return true;
        }
    }
    return false;
}

fn cssSpecialBaseName(raw_name: []const u8) ?[]const u8 {
    if (raw_name.len == 0) return null;
    if (std.ascii.startsWithIgnoreCase(raw_name, "progid:")) return "progid";

    var base = raw_name;
    if (raw_name[0] == '-') {
        if (std.mem.findScalar(u8, raw_name[1..], '-')) |dash_idx| {
            base = raw_name[dash_idx + 2 ..];
        }
    }
    var has_colon = false;
    if (std.mem.findScalar(u8, base, ':')) |colon| {
        base = base[0..colon];
        has_colon = true;
    }

    // `progid` is special only before its colon: `progid(1 + 2)` is a
    // plain function.
    if (cssIdentEquals(base, "calc") or
        cssIdentEquals(base, "element") or
        cssIdentEquals(base, "expression") or
        (has_colon and cssIdentEquals(base, "progid")) or
        cssIdentEquals(base, "url"))
    {
        return base;
    }
    return null;
}

fn isCssSpecialPassthroughFunction(name: []const u8) bool {
    if (cssSpecialBaseName(name)) |base| {
        return cssIdentEquals(base, "element") or
            cssIdentEquals(base, "expression") or
            cssIdentEquals(base, "progid") or
            cssIdentEquals(base, "url");
    }
    return false;
}

fn hasVendorPrefixedFunctionName(raw_name: []const u8) bool {
    return raw_name.len > 0 and raw_name[0] == '-' and
        std.mem.findScalar(u8, raw_name[1..], '-') != null;
}

/// Whether the text between the parentheses of `url(...)` makes it a plain
/// function call and no unquoted URL: it starts with a string, or holds a
/// variable or more than one word outside its interpolations. Such a call
/// keeps the name it is written with; an unquoted URL is written `url(`.
fn urlArgumentsArePlainCall(arguments: []const u8) bool {
    const inner = std.mem.trim(u8, arguments, " \t\r\n\x0c");
    if (inner.len == 0) return false;
    if (inner[0] == '"' or inner[0] == '\'') return true;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        switch (inner[i]) {
            '\\' => i = css_utils.escapeEnd(inner, i) - 1,
            '#' => if (i + 1 < inner.len and inner[i + 1] == '{') {
                i = css_utils.interpolationEnd(inner, i + 2, 0) orelse return false;
            },
            '$', ' ', '\t', '\r', '\n', '\x0c' => return true,
            else => {},
        }
    }
    return false;
}

fn canonicalizeCssSpecialFunctionName(alloc: std.mem.Allocator, raw_name: []const u8) ![]const u8 {
    if (cssSpecialBaseName(raw_name)) |base| {
        if (cssIdentEquals(base, "url")) {
            const owned = try alloc.dupe(u8, base);
            for (owned) |*c| c.* = std.ascii.toLower(c.*);
            return owned;
        }
    }
    if (std.ascii.startsWithIgnoreCase(raw_name, "progid:")) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(alloc);
        try out.ensureTotalCapacityPrecise(alloc, raw_name.len);
        for (raw_name[0..7]) |c| {
            out.appendAssumeCapacity(std.ascii.toLower(c));
        }
        try out.appendSlice(alloc, raw_name[7..]);
        return try out.toOwnedSlice(alloc);
    }
    if (raw_name.len > 0 and raw_name[0] == '-') {
        if (std.mem.findScalar(u8, raw_name, ':')) |colon| {
            const prefix = raw_name[0..colon];
            if (prefix.len >= 6 and std.ascii.eqlIgnoreCase(prefix[prefix.len - 6 ..], "progid")) {
                var out: std.ArrayListUnmanaged(u8) = .empty;
                defer out.deinit(alloc);
                try out.ensureTotalCapacityPrecise(alloc, raw_name.len);
                for (raw_name[0..colon]) |c| {
                    out.appendAssumeCapacity(std.ascii.toLower(c));
                }
                try out.appendSlice(alloc, raw_name[colon..]);
                return try out.toOwnedSlice(alloc);
            }
        }
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    try out.ensureTotalCapacityPrecise(alloc, raw_name.len);
    for (raw_name) |c| {
        out.appendAssumeCapacity(std.ascii.toLower(c));
    }
    return try out.toOwnedSlice(alloc);
}

fn resolveCssSpecialOpaqueCallExpr(ctx: *Ctx, span: Span, canonical_name: []const u8) !ExprIndex {
    const start: usize = @min(ctx.ast.source.len, @as(usize, span.start));
    const end: usize = @min(ctx.ast.source.len, @as(usize, span.end));
    if (end <= start) return error.SassError;
    const raw = ctx.ast.source[start..end];
    const lparen = std.mem.findScalar(u8, raw, '(') orelse return error.SassError;
    const rparen = std.mem.lastIndexOfScalar(u8, raw, ')') orelse return error.SassError;
    if (rparen < lparen) return error.SassError;
    const inner = raw[lparen + 1 .. rparen];
    const text = try ctx.a.print("{s}({s})", .{ canonical_name, inner });
    const id = if (ctx.calc_arg_mode) try markCalcArgText(ctx, text) else try ctx.pool.intern(text);
    return try appendExpr(ctx.prog, ctx.a, .{
        .kind = .literal_string,
        .payload = packLiteralStringPayload(id, false, false),
        .span = span,
    });
}

fn isIdentifierChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn markCalcArgText(ctx: *Ctx, raw: []const u8) ResolveError!InternId {
    const marked = try ctx.a.print("{s}{s}", .{ calc_arg_marker, raw });
    defer ctx.a.free(marked);
    return try ctx.pool.intern(marked);
}

fn markCalcInterpText(ctx: *Ctx, raw: []const u8) ResolveError!InternId {
    const marked = try ctx.a.print("{s}{s}", .{ calc_interp_marker, raw });
    defer ctx.a.free(marked);
    return try ctx.pool.intern(marked);
}

fn spaceListHasNonNumber(ast: *const ast_flat.Ast, n: AstNode) bool {
    const off: ExtraIndex = n.payload;
    const count = ast.getExtraU32(off);
    for (0..count) |i| {
        const item = ast.getNode(@fromBackingInt(@intCast(ast.getExtraU32(off + 1 + @as(u32, @intCast(i))))));
        if (item.tag != .expr_number_literal and item.tag != .expr_number_immediate) return true;
    }
    return false;
}

fn shouldPreserveCalcParensNode(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) bool {
    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_paren => shouldPreserveCalcParensNode(ast, ctx, @fromBackingInt(@intCast(n.payload))),
        // A constant of calculations is a number, in parentheses as well.
        .expr_unquoted_ident => !(n.span_start <= n.span_end and n.span_end <= ast.source.len and
            calculationConstantValue(std.mem.trim(u8, ast.source[n.span_start..n.span_end], " \t\r\n")) != null),
        .expr_interp, .expr_string_interp => true,
        .expr_func_call => blk: {
            const off: ExtraIndex = n.payload;
            const name_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const ns_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            if (ns_id != .none) break :blk false;
            const raw_name = ctx.pool.get(name_id);
            break :blk identifierEq(raw_name, "var") or identifierEq(raw_name, "env");
        },
        else => false,
    };
}

/// A call of a calculation that is no Sass function for plain numbers
/// (`sqrt()`, `clamp()`, not `min()`): after a written slash run it is
/// one more part of the run.
fn nodeIsStrictCalculationCall(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) bool {
    const n = ast.getNode(node);
    if (n.tag != .expr_func_call) return false;
    const off: ExtraIndex = n.payload;
    const ns_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
    if (ns_id != .none) return false;
    const raw_name = ctx.pool.get(@fromBackingInt(@intCast(ast.getExtraU32(off))));
    return isCalculationCallName(ctx, raw_name) and !isSassFallbackCalculationName(raw_name);
}

fn nodeIsCalcFunctionCall(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) bool {
    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_func_call => blk: {
            const off: ExtraIndex = n.payload;
            const name_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const ns_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            if (ns_id != .none) break :blk false;
            const raw_name = ctx.pool.get(name_id);
            break :blk calculationNameEq(raw_name, "calc") and isCalculationCallName(ctx, raw_name);
        },
        else => false,
    };
}

fn nodeContainsCalcArgOpaqueCssFunction(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) bool {
    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_paren => nodeContainsCalcArgOpaqueCssFunction(ast, ctx, @fromBackingInt(@intCast(n.payload))),
        .expr_unary_op => blk: {
            const off: ExtraIndex = n.payload;
            const operand: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            break :blk nodeContainsCalcArgOpaqueCssFunction(ast, ctx, operand);
        },
        .expr_binary_op, .expr_slash_expr => blk: {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            break :blk nodeContainsCalcArgOpaqueCssFunction(ast, ctx, lhs) or
                nodeContainsCalcArgOpaqueCssFunction(ast, ctx, rhs);
        },
        .expr_func_call => blk: {
            const off: ExtraIndex = n.payload;
            const name_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const ns_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            if (ns_id != .none) break :blk false;
            const raw_name = ctx.pool.get(name_id);
            break :blk identifierEq(raw_name, "var") or identifierEq(raw_name, "env");
        },
        else => false,
    };
}

fn resolveCalcArgInterpPart(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex, span: Span) ResolveError!ExprIndex {
    const n = ast.getNode(node);
    if (extractCalcArgStaticNumberInfo(ast, ctx, node)) |num| {
        return try appendNumberLiteral(ctx.prog, ctx.a, num.value, num.unit_id, span);
    }
    if (nodeContainsCalcArgOpaqueCssFunction(ast, ctx, node) and
        !calcArgNodeNeedsRuntimeInterpolation(ast, node) and
        n.span_start <= n.span_end and n.span_end <= ast.source.len)
    {
        const raw_expr = std.mem.trim(u8, ast.source[n.span_start..n.span_end], " \t\r\n");
        if (raw_expr.len != 0) {
            const marked_id = try markCalcArgText(ctx, raw_expr);
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .literal_string,
                .payload = packLiteralStringPayload(marked_id, false, false),
                .span = span,
            });
        }
    }
    return resolveExpr(ast, ctx, node);
}

/// Follows an expression the way the official CLI reads it, to tell which
/// of its `/` are divisions because they are inside parentheses.
///
/// The rules are taken from what the CLI writes: an opening parenthesis
/// puts what follows inside; so does nothing else, and a call or brackets
/// pass the state on. The second item of a space-separated list ends it
/// for the rest of the enclosing parentheses, after the first part of that
/// item has been read. When the item before it was no more than one
/// operation, without an operator other than `/`, the list is read again
/// from its first item, this time outside. After such an operator in the
/// same item a `/` is a division anywhere.
const SlashSim = struct {
    ast: *const ast_flat.Ast,
    allocator: std.mem.Allocator,
    in_parens: bool = false,
    divide: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// The divisions marked so far, in order, to take back a reading.
    marked: std.ArrayListUnmanaged(u32) = .empty,
    /// What reading an element marked and left the state at, by the
    /// element and the state it was entered with. A list read again reads
    /// what is nested in it again; without this the work would double
    /// with every level.
    read: std.AutoHashMapUnmanaged(u64, Read) = .empty,
    read_marks: std.ArrayListUnmanaged(u32) = .empty,

    const Read = struct { marks_start: u32, marks_len: u32, in_parens_after: bool };

    const Flow = enum { done, read_again };

    const Item = struct {
        /// The first part of an item after the first is still to come.
        first_part_pending: bool = false,
        /// The item before this one allows reading the list again.
        previous_allows: bool = false,
        saw_operator: bool = false,
        slashes: u32 = 0,
        /// The item began inside parentheses; a list nested in its first
        /// part may have ended them since.
        began_in_parens: bool = false,

        fn allowsReadingAgain(self: Item) bool {
            return !self.saw_operator and self.slashes < 2;
        }
    };

    fn deinit(self: *SlashSim) void {
        self.divide.deinit(self.allocator);
        self.marked.deinit(self.allocator);
        self.read.deinit(self.allocator);
        self.read_marks.deinit(self.allocator);
    }

    fn divides(self: *const SlashSim, node: NodeIndex) bool {
        return self.divide.contains(@backingInt(node));
    }

    /// Whether following is worth it for the expression at `n`: it has
    /// parentheses, brackets, or arguments, and a slash somewhere.
    fn startsAt(ast: *const ast_flat.Ast, n: AstNode) bool {
        switch (n.tag) {
            .expr_paren, .expr_map_literal, .expr_func_call, .expr_bracketed_list, .expr_comma_list => {},
            else => return false,
        }
        if (n.span_start > n.span_end or n.span_end > ast.source.len) return false;
        return std.mem.indexOfScalar(u8, ast.source[n.span_start..n.span_end], '/') != null;
    }

    fn run(self: *SlashSim, node: NodeIndex) ResolveError!void {
        var item: Item = .{};
        _ = try self.visit(node, &item);
    }

    /// A comma-separated list in parentheses has no node for them; its
    /// span starts at the parenthesis, before its first item.
    fn commaListIsParenthesized(self: *const SlashSim, n: AstNode) bool {
        const children = readChildList(self.ast, n.payload);
        if (n.span_start >= self.ast.source.len or self.ast.source[n.span_start] != '(') return false;
        if (children.len == 0) return true;
        return self.ast.getNode(@fromBackingInt(@intCast(children[0]))).span_start > n.span_start;
    }

    /// Reads what is between two commas: one item, or several separated
    /// by spaces.
    fn readElement(self: *SlashSim, node: NodeIndex) ResolveError!void {
        const key = (@as(u64, @backingInt(node)) << 1) | @intFromBool(self.in_parens);
        if (self.read.get(key)) |known| {
            for (self.read_marks.items[known.marks_start..][0..known.marks_len]) |mark| {
                try self.divide.put(self.allocator, mark, {});
                try self.marked.append(self.allocator, mark);
            }
            self.in_parens = known.in_parens_after;
            return;
        }
        const first_mark = self.marked.items.len;
        try self.readElementAnew(node);
        const marks_start: u32 = @intCast(self.read_marks.items.len);
        try self.read_marks.appendSlice(self.allocator, self.marked.items[first_mark..]);
        try self.read.put(self.allocator, key, .{
            .marks_start = marks_start,
            .marks_len = @intCast(self.marked.items.len - first_mark),
            .in_parens_after = self.in_parens,
        });
    }

    fn readElementAnew(self: *SlashSim, node: NodeIndex) ResolveError!void {
        const n = self.ast.getNode(node);
        const items: []const u32 = if (n.tag == .expr_space_list) readChildList(self.ast, n.payload) else &.{@backingInt(node)};
        const marked_before = self.marked.items.len;
        var again = false;
        while (true) {
            var previous_allows = false;
            var flow: Flow = .done;
            for (items, 0..) |child, index| {
                var item: Item = .{ .first_part_pending = index != 0, .previous_allows = previous_allows, .began_in_parens = self.in_parens };
                flow = try self.visit(@fromBackingInt(@intCast(child)), &item);
                if (flow == .read_again) break;
                previous_allows = item.allowsReadingAgain();
            }
            if (flow == .done or again) return;
            // Outside this time; nothing asks for another reading then.
            again = true;
            for (self.marked.items[marked_before..]) |taken_back| _ = self.divide.remove(taken_back);
            self.marked.items.len = marked_before;
            self.in_parens = false;
        }
    }

    fn readCommaSeparated(self: *SlashSim, children: []const u32) ResolveError!void {
        for (children) |child| try self.readElement(@fromBackingInt(@intCast(child)));
    }

    /// The first part of an item has been read.
    fn firstPartRead(self: *SlashSim, item: *Item) Flow {
        if (!item.first_part_pending) return .done;
        item.first_part_pending = false;
        if (!self.in_parens and !item.began_in_parens) return .done;
        self.in_parens = false;
        return if (item.previous_allows) .read_again else .done;
    }

    fn visit(self: *SlashSim, node: NodeIndex, item: *Item) ResolveError!Flow {
        if (node == .none) return .done;
        const n = self.ast.getNode(node);
        switch (n.tag) {
            .expr_slash_expr => {
                const lhs: NodeIndex = @fromBackingInt(@intCast(self.ast.getExtraU32(n.payload)));
                const rhs: NodeIndex = @fromBackingInt(@intCast(self.ast.getExtraU32(n.payload + 1)));
                if (try self.visit(lhs, item) == .read_again) return .read_again;
                // The operation on the left is settled when this slash is
                // read, before what is on its right.
                if (self.ast.getNode(lhs).tag == .expr_slash_expr and (self.in_parens or item.saw_operator)) {
                    try self.divide.put(self.allocator, @backingInt(lhs), {});
                    try self.marked.append(self.allocator, @backingInt(lhs));
                }
                item.slashes += 1;
                // A slash read inside parentheses is a division itself.
                if (self.in_parens) {
                    try self.divide.put(self.allocator, @backingInt(node), {});
                    try self.marked.append(self.allocator, @backingInt(node));
                }
                return try self.visit(rhs, item);
            },
            .expr_binary_op => {
                const lhs: NodeIndex = @fromBackingInt(@intCast(self.ast.getExtraU32(n.payload)));
                const rhs: NodeIndex = @fromBackingInt(@intCast(self.ast.getExtraU32(n.payload + 1)));
                if (try self.visit(lhs, item) == .read_again) return .read_again;
                item.saw_operator = true;
                return try self.visit(rhs, item);
            },
            .expr_unary_op => return try self.visit(@fromBackingInt(@intCast(self.ast.getExtraU32(n.payload))), item),
            .expr_paren => {
                const outside = self.in_parens;
                self.in_parens = true;
                const inner: NodeIndex = @fromBackingInt(@intCast(n.payload));
                const inner_node = self.ast.getNode(inner);
                if (inner_node.tag == .expr_comma_list) {
                    try self.readCommaSeparated(readChildList(self.ast, inner_node.payload));
                } else {
                    try self.readElement(inner);
                }
                self.in_parens = outside;
            },
            .expr_comma_list => {
                const outside = self.in_parens;
                const parenthesized = self.commaListIsParenthesized(n);
                if (parenthesized) self.in_parens = true;
                try self.readCommaSeparated(readChildList(self.ast, n.payload));
                if (parenthesized) self.in_parens = outside;
            },
            .expr_space_list => try self.readElement(node),
            .expr_map_literal => {
                const outside = self.in_parens;
                self.in_parens = true;
                // The keys are stored before the values; they are read
                // pair by pair.
                const pair_count = self.ast.getExtraU32(n.payload);
                var index: u32 = 0;
                while (index < pair_count) : (index += 1) {
                    try self.readElement(@fromBackingInt(@intCast(self.ast.getExtraU32(n.payload + 1 + index))));
                    try self.readElement(@fromBackingInt(@intCast(self.ast.getExtraU32(n.payload + 1 + pair_count + index))));
                }
                self.in_parens = outside;
            },
            // An interpolation and a spread are read where they stand.
            .expr_interp, .expr_splat => try self.readElement(@fromBackingInt(@intCast(n.payload))),
            .expr_string_interp, .expr_text_template => {
                const part_count = self.ast.getExtraU32(n.payload);
                var index: u32 = 0;
                while (index < part_count) : (index += 1) {
                    if (self.ast.getExtraU32(n.payload + 1 + index * 2) == 0) continue;
                    try self.readElement(@fromBackingInt(@intCast(self.ast.getExtraU32(n.payload + 2 + index * 2))));
                }
            },
            .expr_bracketed_list => {
                const children = readChildList(self.ast, n.payload);
                const comma_child: ?AstNode = if (children.len == 1) blk: {
                    const only = self.ast.getNode(@fromBackingInt(@intCast(children[0])));
                    break :blk if (only.tag == .expr_comma_list and !self.commaListIsParenthesized(only)) only else null;
                } else null;
                const trailing_comma = (n.flags & ast_flat.LIST_FLAG_TRAILING_COMMA) != 0;
                const items: []const u32 = if (comma_child) |list| readChildList(self.ast, list.payload) else children;
                if (self.in_parens and items.len != 0 and (comma_child != null or trailing_comma or items.len > 1)) {
                    // A comma in brackets ends the parentheses for what
                    // the brackets hold, as the second item of a
                    // space-separated list does, and only until they close.
                    const first: NodeIndex = @fromBackingInt(@intCast(items[0]));
                    const marked_before = self.marked.items.len;
                    var first_item: Item = .{};
                    const first_is_list = self.ast.getNode(first).tag == .expr_space_list;
                    if (first_is_list) {
                        try self.readElement(first);
                    } else {
                        _ = try self.visit(first, &first_item);
                    }
                    if (!first_is_list and first_item.allowsReadingAgain()) {
                        for (self.marked.items[marked_before..]) |taken_back| _ = self.divide.remove(taken_back);
                        self.marked.items.len = marked_before;
                        self.in_parens = false;
                        try self.readElement(first);
                    }
                    self.in_parens = false;
                    for (items[1..]) |child| try self.readElement(@fromBackingInt(@intCast(child)));
                    self.in_parens = true;
                } else {
                    for (items) |child| try self.readElement(@fromBackingInt(@intCast(child)));
                }
            },
            .expr_func_call => {
                const arg_count = self.ast.getExtraU32(n.payload + 2);
                var index: u32 = 0;
                while (index < arg_count) : (index += 1) {
                    try self.readElement(@fromBackingInt(@intCast(self.ast.getExtraU32(n.payload + 3 + index))));
                }
            },
            else => {},
        }
        return self.firstPartRead(item);
    }
};

/// Whether `node` is literal numbers with a slash between them: `1/2/3`.
/// A calc() call counts as a written number: `calc(1)/2`.
fn nodeIsLiteralNumberSlashRun(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) bool {
    const n = ast.getNode(node);
    if (n.tag != .expr_slash_expr) return false;
    const off: ExtraIndex = n.payload;
    const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
    const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
    return nodeIsWrittenSlashOperand(ast, ctx, rhs) and
        (nodeIsWrittenSlashOperand(ast, ctx, lhs) or nodeIsLiteralNumberSlashRun(ast, ctx, lhs));
}

fn nodeIsWrittenSlashOperand(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) bool {
    return isLiteralNumberNode(ast, node) or nodeIsStrictCalculationCall(ast, ctx, node);
}

fn nodeIsSlashLiteralOperand(ast: *const ast_flat.Ast, node: NodeIndex) bool {
    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_paren => nodeIsSlashLiteralOperand(ast, @fromBackingInt(@intCast(n.payload))),
        .expr_color_hex,
        => true,
        else => false,
    };
}

fn parseWithConfigEntries(ctx: *Ctx, config_extra: ExtraIndex) ResolveError![]WithConfigEntry {
    var out: std.ArrayListUnmanaged(WithConfigEntry) = .empty;
    errdefer out.deinit(ctx.a);

    const count = ctx.ast.getExtraU32(config_extra);
    var p: ExtraIndex = config_extra + 1;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const name_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(p)));
        const expr_node: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(p + 1)));
        const flags = ctx.ast.getExtraU32(p + 2);
        p += 3;

        const expr_idx = resolveBoundExpr(ctx.ast, ctx, expr_node) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownVar => return error.UnknownVar,
            else => return error.SassError,
        };
        // What a call gives, or a variable that a callable sets, is known
        // only when the module is loaded.
        var probe: ResolverEvalEnv = .{ .ctx = ctx, .allow_configurable_defaults = true, .canonical_literals = true };
        const run_known = if (resolver_eval.eval(&probe, ctx.prog, expr_idx)) |_| false else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NonStaticExpr => true,
            else => false,
        };
        var env: ResolverEvalEnv = .{
            .ctx = ctx,
            .allow_configurable_defaults = true,
            .keep_failure_message = true,
            .canonical_literals = true,
            .deprecation_opts = if (ctx.loader) |loader| loader.deprecation_opts else null,
            .direct_value = expr_idx,
        };
        const value = if (run_known) value_mod.Value.nil_v else resolver_eval.eval(&env, ctx.prog, expr_idx) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SassError,
        };
        const name = ctx.pool.get(name_id);
        for (out.items) |existing| {
            if (identifierEq(existing.name, name)) {
                error_format.setContextMessage("The same variable may only be configured once.");
                return error.SassError;
            }
        }
        // The file that is imported is as part of the one that imports it.
        const module_path = if (ctx.visiting_imports.items.len != 0) ctx.visiting_imports.items[0] else ctx.module_path;
        const configured_by = ctx.pool.get(try ctx.pool.intern(module_path));
        const origin: ?data_mod.ConfigOrigin = if (note_value_origins)
            // The path outlives this module's resolution in the pool.
            .{ .module_path = ctx.pool.get(try ctx.pool.intern(ctx.module_path)), .start = ctx.ast.getNode(expr_node).span_start }
        else
            null;
        try out.append(ctx.a, .{
            .name = name,
            .value = value,
            .is_default = (flags & 0b0000_0001) != 0,
            .origin = origin,
            .run_expr = if (run_known) expr_idx else null,
            .configured_by = configured_by,
        });
    }

    return try out.toOwnedSlice(ctx.a);
}

fn updateTopLevelStaticConfigValue(ctx: *Ctx, slot: SlotId, value_expr: ExprIndex) ResolveError!void {
    // The stored value is used as is (as a configuration seed, or written
    // back as a literal), so literals are evaluated to their canonical text.
    var used_callable_set = false;
    var env: ResolverEvalEnv = .{ .ctx = ctx, .allow_configurable_defaults = true, .canonical_literals = true, .used_callable_set = &used_callable_set };
    const value = resolver_eval.eval(&env, ctx.prog, value_expr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (decodeCrossAssignSlot(slot)) |cross| {
                if (ctx.loader) |loader| {
                    if (cross.module_id < loader.records_ptr.items.len) {
                        const prog = &loader.records_ptr.items[cross.module_id].prog;
                        try forgetStaticSlotValue(prog, prog.arena.allocator(), cross.slot);
                    }
                }
            } else {
                try forgetStaticSlotValue(ctx.prog, ctx.a, slot);
            }
            return;
        },
    };

    if (decodeCrossAssignSlot(slot)) |cross| {
        const loader = try requireModuleLoader(ctx);
        std.debug.assert(cross.module_id < loader.records_ptr.items.len);
        const target_prog = &loader.records_ptr.items[cross.module_id].prog;
        try setStaticSlotValue(target_prog, target_prog.arena.allocator(), cross.slot, value);
        if (used_callable_set) try target_prog.callable_set_slots.put(target_prog.arena.allocator(), cross.slot, {});
        return;
    }
    try setStaticSlotValue(ctx.prog, ctx.a, slot, value);
    if (used_callable_set) try ctx.prog.callable_set_slots.put(ctx.a, slot, {});
}

fn lookupStaticValueForSlotIncludingCross(ctx: *const Ctx, slot: SlotId) ?value_mod.Value {
    if (decodeCrossAssignSlot(slot)) |cross| {
        if (ctx.loader) |loader| return lookupModuleStaticOrConfigSeedValue(loader, cross.module_id, cross.slot);
        return null;
    }
    return lookupStaticSlotValue(ctx.prog, slot);
}

fn moduleSlotIsTopLevelDefaultVar(loader: *const ModuleResolver, module_id: u32, slot: SlotId) bool {
    if (module_id >= loader.records_ptr.items.len) return false;
    var it = loader.records_ptr.items[module_id].prog.default_vars.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == slot) return true;
    }
    return false;
}

fn tryResolveCrossVarStaticExpr(
    ctx: *Ctx,
    cross: CrossVarTarget,
    span: Span,
) ResolveError!?ExprIndex {
    // A source map points the value at where the variable got it.
    if (note_value_origins) return null;
    // Inside deferred callable-default resolution, keep cross_var_ref rather
    // than materializing the current value. The compiler's compileParamDefault
    //can only encode atom shapes (var_ref/cross_slot/value/binary/...); a
    // materialized list/map becomes `.list` which falls through to .none and
    // causes runtime BuiltinArity when the default is needed. Late-binding
    // via cross_slot also matches Sass's call-time default-evaluation model.
    if (ctx.resolving_callable_default) return null;
    // A callable runs later and a loop or content block runs again, when
    // the variable may have been set.
    if (ctx.in_callable or ctx.content_block_depth != 0 or ctx.inLoop()) return null;
    const loader = ctx.loader orelse return null;
    if (loader.runs_later or loader.loads_css) return null;
    if (cross.module_id < loader.records_ptr.items.len and
        loader.records_ptr.items[cross.module_id].prog.callable_set_slots.contains(cross.slot)) return null;
    if (lookupModuleStaticSlotValue(loader, cross.module_id, cross.slot)) |value| {
        if (try tryAppendStaticValueExpr(ctx, value, span)) |expr| return expr;
    }
    if (moduleSlotIsTopLevelDefaultVar(loader, cross.module_id, cross.slot)) {
        return null;
    }
    if (effectiveConfigSeedValue(loader, cross.module_id, cross.slot)) |seed| {
        if (try tryAppendStaticValueExpr(ctx, seed, span)) |expr| return expr;
    }
    return null;
}

/// What the variables that an `@import` sees configure the modules that the
/// imported file forwards with. The caller frees the list.
fn captureImportConfig(ctx: *Ctx) ResolveError!std.ArrayListUnmanaged(WithConfigEntry) {
    var out: std.ArrayListUnmanaged(WithConfigEntry) = .empty;
    errdefer out.deinit(ctx.a);
    // By the name with `-` for `_`.
    var seen: std.AutoHashMapUnmanaged(InternId, void) = .empty;
    defer seen.deinit(ctx.a);

    var scope_i: usize = ctx.scopes.items.len;
    while (scope_i > 0) {
        scope_i -= 1;
        var sit = ctx.scopes.items[scope_i].iterator();
        while (sit.next()) |entry| {
            // One an `@import` in this scope or a deeper one forwards comes
            // before it.
            if (ctx.lookupImportStarVar(entry.key_ptr.*)) |import_var| if (import_var.depth > scope_i) continue;
            try addImportConfig(ctx, &out, &seen, entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    var assigned: std.AutoHashMapUnmanaged(SlotId, void) = .empty;
    defer assigned.deinit(ctx.a);
    for (ctx.prog.assign_stmts.items) |assign| try assigned.put(ctx.a, assign.slot, {});

    // The members of a module that is used, not imported, are not among them.
    var star_it = ctx.star_vars.iterator();
    while (star_it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (ctx.lookupImportStarVar(name) == null or ctx.ownGlobalOverImport(name) != null) continue;
        const target = entry.value_ptr.*;
        try addImportConfig(ctx, &out, &seen, name, try encodeCrossAssignSlot(target.module_id, target.slot));
    }

    var git = ctx.prog.global_slots.iterator();
    while (git.next()) |entry| {
        if (!assigned.contains(entry.value_ptr.*)) continue;
        try addImportConfig(ctx, &out, &seen, entry.key_ptr.*, entry.value_ptr.*);
    }
    return out;
}

/// Keeps what the entries of `import_config` that only the run knows have as
/// the `@import` starts, for a file that sets variables before it forwards.
fn holdImportConfig(ctx: *Ctx, span: Span, out: *std.ArrayListUnmanaged(StmtIndex)) ResolveError!void {
    for (ctx.import_config.items) |*entry| {
        const expr = entry.run_expr orelse continue;
        // Past every slot of the module, with no name.
        const slot = @max(ctx.next_local_slot, ctx.prog.max_slot);
        ctx.next_local_slot = slot + 1;
        ctx.prog.max_slot = slot + 1;
        if (!ctx.in_callable) ctx.prog.top_level_locals_end = @max(ctx.prog.top_level_locals_end, slot + 1);
        try out.append(ctx.a, try appendHiddenAssign(ctx, slot, expr, span));
        entry.run_expr = try appendExpr(ctx.prog, ctx.a, .{ .kind = .var_ref, .payload = slot, .span = span });
    }
}

fn appendHiddenAssign(ctx: *Ctx, slot: SlotId, value_expr: ExprIndex, span: Span) ResolveError!StmtIndex {
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const aidx: u32 = @intCast(ctx.prog.assign_stmts.items.len);
    try ctx.prog.assign_stmts.append(ctx.a, .{
        .slot = slot,
        .value_expr = value_expr,
        .default = false,
        .global = false,
        .unset_ok = true,
    });
    try ctx.prog.stmts.append(ctx.a, .{ .kind = .assign_var, .payload = aidx, .span = span, .origin_id = ctx.currentOrigin() });
    return idx;
}

/// Flow control at the top level that sets a variable of this file, which a
/// `!default` one that an `@import` forwards hides, brings it back in use if
/// it runs. A callable declared between may run before or after that: for it,
/// the variable of this file has the value of the other until then.
fn keepFlowAssignedGlobals(ctx: *Ctx, ast: *const ast_flat.Ast, span: Span, out: *std.ArrayListUnmanaged(StmtIndex)) ResolveError!void {
    const root = ast.getNode(ast.root);
    if (root.tag != .stylesheet_root or ctx.import_star_vars.count() == 0) return;
    for (readChildList(ast, root.payload)) |child| {
        const node: NodeIndex = @fromBackingInt(@intCast(child));
        const n = ast.getNode(node);
        if (n.span_start < span.end or n.tag == .stmt_variable_decl) continue;
        try keepFlowAssignedIn(ctx, ast, node, span, .imported, out);
    }
}

const FlowAssignedAt = enum { imported, flow_control };

fn keepFlowAssignedIn(ctx: *Ctx, ast: *const ast_flat.Ast, node: NodeIndex, span: Span, at: FlowAssignedAt, out: *std.ArrayListUnmanaged(StmtIndex)) ResolveError!void {
    const n = ast.getNode(node);
    const off: ExtraIndex = n.payload;
    switch (n.tag) {
        .stmt_variable_decl => {
            const name = ctx.pool.get(@fromBackingInt(@intCast(ast.getExtraU32(off))));
            // Not one with `!default` or `!global`.
            if (ast.getExtraU32(off + 2) != 0) return;
            // The official CLI makes a local of one that reads itself.
            if (n.span_end > ast.source.len or mentionsName(ast.source[n.span_start..n.span_end], name, 0)) return;
            const import_var = ctx.lookupImportStarVarPtr(name) orelse return;
            if (!import_var.from_default or import_var.depth != 0 or ctx.ownGlobalOverImport(name) != null) return;
            const slot = lookupGlobalSlot(ctx.prog, name) orelse return;
            if (at == .imported and !hasResolvedAssignToSlot(ctx.prog, slot)) return;
            if (at == .flow_control and import_var.flow_slot == null) return;
            import_var.flow_slot = slot;
            try copyImportedToOwn(ctx, name, import_var, slot, span, out);
            // From here on it is in use.
            if (at == .flow_control) import_var.assigned_before -= 1;
        },
        .stmt_if => {
            try keepFlowAssignedInList(ctx, ast, ast.getExtraU32(off + 1), span, at, out);
            const elseif_count = ast.getExtraU32(off + 2);
            var q: ExtraIndex = off + 4;
            for (0..elseif_count) |_| {
                try keepFlowAssignedInList(ctx, ast, ast.getExtraU32(q), span, at, out);
                q += 2;
            }
            try keepFlowAssignedInList(ctx, ast, ast.getExtraU32(q - 1), span, at, out);
        },
        .stmt_for => try keepFlowAssignedInList(ctx, ast, ast.getExtraU32(off + 3), span, at, out),
        .stmt_each => try keepFlowAssignedInList(ctx, ast, ast.getExtraU32(off + 2 + ast.getExtraU32(off)), span, at, out),
        .stmt_while => try keepFlowAssignedInList(ctx, ast, ast.getExtraU32(off + 1), span, at, out),
        else => {},
    }
}

fn keepFlowAssignedInList(ctx: *Ctx, ast: *const ast_flat.Ast, body_extra: u32, span: Span, at: FlowAssignedAt, out: *std.ArrayListUnmanaged(StmtIndex)) ResolveError!void {
    if (body_extra == std.math.maxInt(u32)) return;
    for (readChildList(ast, body_extra)) |child| try keepFlowAssignedIn(ctx, ast, @fromBackingInt(@intCast(child)), span, at, out);
}

/// Gives the variable of this file at `slot` the value of the one that an
/// `@import` forwards by that name, which stays in use.
fn copyImportedToOwn(ctx: *Ctx, name: []const u8, import_var: *ImportStarVar, slot: SlotId, span: Span, out: *std.ArrayListUnmanaged(StmtIndex)) ResolveError!void {
    const target = lookupConfigVarTargetInsensitive(&ctx.star_vars, name) orelse return;
    const cidx: u32 = @intCast(ctx.prog.cross_var_refs.items.len);
    try ctx.prog.cross_var_refs.append(ctx.a, .{ .module_id = target.module_id, .slot = target.slot });
    const expr = try appendExpr(ctx.prog, ctx.a, .{ .kind = .cross_var_ref, .payload = cidx, .span = span });
    try noteAssignedValue(ctx, slot, expr, false);
    try out.append(ctx.a, try appendHiddenAssign(ctx, slot, expr, span));
    import_var.assigned_before = @intCast(ctx.prog.assign_stmts.items.len);
}

fn addImportConfig(
    ctx: *Ctx,
    out: *std.ArrayListUnmanaged(WithConfigEntry),
    seen: *std.AutoHashMapUnmanaged(InternId, void),
    name: []const u8,
    slot: SlotId,
) ResolveError!void {
    const normalized = try ctx.a.dupe(u8, name);
    defer ctx.a.free(normalized);
    std.mem.replaceScalar(u8, normalized, '_', '-');
    const key = try ctx.pool.intern(normalized);
    if ((try seen.getOrPut(ctx.a, key)).found_existing) return;

    var entry: WithConfigEntry = .{ .name = ctx.pool.get(key), .value = value_mod.Value.nil_v, .implicit = true };
    const cross = decodeCrossAssignSlot(slot);
    // What a callable may have set is known only when the import runs.
    const may_change = if (cross) |target| blk: {
        const loader = ctx.loader orelse return;
        break :blk loader.runs_later or loader.loads_css or
            loader.records_ptr.items[target.module_id].prog.callable_set_slots.contains(target.slot);
    } else ctx.prog.callable_set_slots.contains(slot);
    if (!may_change) if (lookupStaticValueForSlotIncludingCross(ctx, slot)) |value| {
        entry.value = value;
        return out.append(ctx.a, entry);
    };
    const span: Span = .{ .start = 0, .end = 0 };
    entry.run_expr = if (cross) |target| blk: {
        const cidx: u32 = @intCast(ctx.prog.cross_var_refs.items.len);
        try ctx.prog.cross_var_refs.append(ctx.a, .{ .module_id = target.module_id, .slot = target.slot });
        break :blk try appendExpr(ctx.prog, ctx.a, .{ .kind = .cross_var_ref, .payload = cidx, .span = span });
    } else try appendExpr(ctx.prog, ctx.a, .{ .kind = .var_ref, .payload = slot, .span = span });
    try out.append(ctx.a, entry);
}

const packSeedKey = data_mod.packConfigSeedKey;

const cross_assign_slot_flag: u32 = 0x8000_0000;
const cross_assign_slot_mask: u32 = 0x0000_ffff;
const cross_assign_module_mask: u32 = 0x7fff;

/// Stands for sass:math in an encoded slot: the slot is then an index in
/// `builtin_mod.math_variable_names`.
const math_module_id: u32 = cross_assign_module_mask;

/// The value of the variable at an encoded slot when it is one of sass:math.
pub fn mathVariableAt(module_id: u32, slot: SlotId) ?f64 {
    if (module_id != math_module_id or slot >= builtin_mod.math_variable_names.len) return null;
    return resolveBuiltinModuleVariableNumber("math", builtin_mod.math_variable_names[slot]);
}

fn encodeCrossAssignSlot(module_id: u32, slot: SlotId) ResolveError!SlotId {
    if (module_id >= math_module_id) return error.CrossAssignOverflow;
    if (slot > cross_assign_slot_mask) return error.CrossAssignOverflow;
    return @intCast(cross_assign_slot_flag | (module_id << 16) | (slot & cross_assign_slot_mask));
}

pub fn decodeCrossAssignSlot(slot: SlotId) ?struct { module_id: u32, slot: SlotId } {
    if ((slot & cross_assign_slot_flag) == 0) return null;
    return .{
        .module_id = (slot >> 16) & cross_assign_module_mask,
        .slot = slot & cross_assign_slot_mask,
    };
}

fn lookupStarMixinMapInsensitive(ctx: *const Ctx, name: []const u8) ?CrossCallableTarget {
    if (ctx.star_mixins_have_mixed_alias_keys) {
        return lookupCallableTargetInsensitive(&ctx.star_mixins, name);
    }
    return lookupStringMapIdentifierInsensitiveNoMixedKeys(CrossCallableTarget, &ctx.star_mixins, name);
}

fn lookupStarFunctionMapInsensitive(ctx: *const Ctx, name: []const u8) ?CrossCallableTarget {
    if (ctx.star_functions_have_mixed_alias_keys) {
        if (ctx.star_functions_underscore_keys_incomplete) return lookupCallableTargetInsensitive(&ctx.star_functions, name);
        return name_lookup.lookupStringMapIdentifierInsensitiveFiltered(CrossCallableTarget, &ctx.star_functions, name, &ctx.star_functions_underscore_keys);
    }
    return lookupStringMapIdentifierInsensitiveNoMixedKeys(CrossCallableTarget, &ctx.star_functions, name);
}

fn noteStarMixinMapKey(ctx: *Ctx, key: []const u8) void {
    if (hasMixedIdentifierAliasChars(key)) ctx.star_mixins_have_mixed_alias_keys = true;
}

fn noteStarFunctionMapKey(ctx: *Ctx, key: []const u8) void {
    if (hasMixedIdentifierAliasChars(key)) ctx.star_functions_have_mixed_alias_keys = true;
    if (std.mem.indexOfScalar(u8, key, '_') == null or ctx.star_functions_underscore_keys_incomplete) return;
    const canonical = name_lookup.canonicalAliasKeyAlloc(ctx.a, key) catch {
        ctx.star_functions_underscore_keys_incomplete = true;
        return;
    };
    ctx.star_functions_underscore_keys.put(ctx.a, canonical, {}) catch {
        ctx.star_functions_underscore_keys_incomplete = true;
    };
}

fn lookupCapturedUseBinding(
    bindings: []const PendingUseBinding,
    name: []const u8,
) ?UseBinding {
    for (bindings) |entry| {
        if (std.mem.eql(u8, entry.key, name)) return entry.value;
    }
    return null;
}

fn lookupUseBindingInContext(ctx: *const Ctx, name: []const u8) ?UseBinding {
    return lookupUseBinding(&ctx.prog.use_map, name) orelse
        lookupCapturedUseBinding(ctx.deferred_callable_default_use_bindings, name);
}

fn lookupSlotInsensitive(
    map: *const std.StringHashMapUnmanaged(SlotId),
    name: []const u8,
) ?SlotId {
    return lookupStringMapIdentifierInsensitive(SlotId, map, name);
}

fn lookupGlobalSlot(prog: *const ResolvedProgram, name: []const u8) ?SlotId {
    if (lookupStringMapIdentifierInsensitiveNoMixedKeys(SlotId, &prog.global_slots, name)) |s| return s;
    if (prog.global_slots_mixed_alias.count() == 0) return null;
    var scratch: [256]u8 = undefined;
    const canon = name_lookup.canonicalAliasKey(name, &scratch) orelse return null;
    return prog.global_slots_mixed_alias.get(canon);
}

fn packUserFunctionLookupCacheKey(module_id: u32, name_id: InternId) u64 {
    return (@as(u64, module_id) << 32) | @as(u64, @backingInt(name_id));
}

fn hasResolvedAssignToSlot(prog: *const ResolvedProgram, slot: SlotId) bool {
    for (prog.assign_stmts.items) |assign| {
        if (decodeCrossAssignSlot(assign.slot) != null) continue;
        if (assign.slot == slot) return true;
    }
    return false;
}

fn argNameEq(ctx: *Ctx, arg_name: InternId, expected: []const u8) bool {
    if (arg_name == .none or arg_name == call_arg_splat_sentinel) return false;
    var raw = ctx.pool.get(arg_name);
    if (raw.len > 0 and raw[0] == '$') raw = raw[1..];
    return identifierEq(raw, expected);
}

const LiteralStringInfo = struct {
    id: InternId,
    text: []const u8,
};

fn literalStringInfo(ctx: *Ctx, e: ExprIndex) ?LiteralStringInfo {
    const ex = ctx.prog.exprs.items[e];
    if (ex.kind != .literal_string) return null;
    const s = unpackLiteralStringPayload(ex.payload);
    return .{
        .id = s.id,
        .text = ctx.pool.get(s.id),
    };
}

fn unquoteCalcLiteralTextId(ast: *const ast_flat.Ast, pool: *InternPool, node: NodeIndex) ?InternId {
    if (node == .none) return null;
    const call_node = ast.getNode(node);
    if (call_node.tag != .expr_func_call) return null;

    const off: ExtraIndex = call_node.payload;
    const name_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off)));
    const ns_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
    const arg_count = ast.getExtraU32(off + 2);
    if (arg_count != 1) return null;

    const is_unquote = blk: {
        if (ns_id == .none and identifierEq(pool.get(name_id), "unquote")) break :blk true;
        if (ns_id != .none and identifierEq(pool.get(ns_id), "string") and identifierEq(pool.get(name_id), "unquote")) break :blk true;
        break :blk false;
    };
    if (!is_unquote) return null;

    const inner_node: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 3)));
    const inner = ast.getNode(inner_node);
    if (inner.tag != .expr_string_literal) return null;
    if ((inner.flags & 1) == 0) return null;

    const inner_off: ExtraIndex = inner.payload;
    const text_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(inner_off)));
    const text = std.mem.trim(u8, pool.get(text_id), " \t\r\n");
    if (!(std.ascii.startsWithIgnoreCase(text, "calc(") and text.len >= 6 and text[text.len - 1] == ')')) return null;
    return text_id;
}

fn tryFoldLiteralStringExpr(ctx: *Ctx, e: ExprIndex) !?InternId {
    const ex = ctx.prog.exprs.items[e];
    return switch (ex.kind) {
        .literal_string => unpackLiteralStringPayload(ex.payload).id,
        .interp => blk: {
            const interp = ctx.prog.interp_exprs.items[ex.payload];
            var out: std.ArrayListUnmanaged(u8) = .empty;
            defer out.deinit(ctx.a);
            var i: u32 = 0;
            while (i < interp.part_count) : (i += 1) {
                const part_expr = ctx.prog.interp_parts.items[interp.part_start + i];
                if (try tryFoldLiteralStringExpr(ctx, part_expr)) |part_id| {
                    try out.appendSlice(ctx.a, ctx.pool.get(part_id));
                    continue;
                }
                const static_value = tryStaticEvalValue(ctx, part_expr) orelse return null;
                if (!(try appendStaticInterpolationValueText(ctx, &out, static_value))) return null;
            }
            break :blk try ctx.pool.intern(out.items);
        },
        else => null,
    };
}

fn appendStaticInterpolationValueText(
    ctx: *Ctx,
    out: *std.ArrayListUnmanaged(u8),
    value: value_mod.Value,
) !bool {
    return switch (value.kind()) {
        .string => blk: {
            const text = if (value.stringIntern() == .none) "" else ctx.pool.get(value.stringIntern());
            try out.appendSlice(ctx.a, text);
            break :blk true;
        },
        .number => blk: {
            const unit_id = value.unitId(ctx.prog.value_number_pool);
            const unit = if (unit_id == .none) null else ctx.pool.get(unit_id);
            const text = try value_format.formatNumberWithUnit(ctx.a, value.asF64(ctx.prog.value_number_pool), unit);
            defer ctx.a.free(text);
            try out.appendSlice(ctx.a, text);
            break :blk true;
        },
        .boolean => blk: {
            try out.appendSlice(ctx.a, if (value.p64Of() != 0) "true" else "false");
            break :blk true;
        },
        .nil => true,
        else => false,
    };
}

fn literalBoolValueWithConfigDefaults(ctx: *Ctx, e: ExprIndex, allow_configurable_defaults: bool) ?bool {
    // `&` is evaluated against the selector context at the call site, not the
    // resolver's current style-rule depth.  A mixin/function can be defined at
    // top level and later included both with and without a parent selector:
    // `if(sass(&): "&"; else: "")` must therefore stay dynamic even when the
    // resolver is currently at top level.
    if (exprMayDependOnParentSelector(ctx, e)) return null;
    // A folded global call keeps its warning, not its value, at run time.
    if (e < ctx.prog.exprs.items.len and ctx.prog.exprs.items[e].kind == .builtin_call) {
        const p = ctx.prog.exprs.items[e].payload;
        if (p < ctx.prog.builtin_calls.items.len and ctx.prog.builtin_calls.items[p].builtin_id == builtin_mod.known_value_id) {
            return literalBoolValueWithConfigDefaults(ctx, ctx.prog.call_args.items[ctx.prog.builtin_calls.items[p].arg_start], allow_configurable_defaults);
        }
    }
    const value = tryStaticEvalValueWithConfigDefaults(ctx, e, allow_configurable_defaults) orelse return null;
    return value.isTruthy();
}

fn literalBoolValue(ctx: *Ctx, e: ExprIndex) ?bool {
    return literalBoolValueWithConfigDefaults(ctx, e, false);
}

/// Whether the condition `e` reads a folded global call, whose warning
/// it must still give when it is known in advance.
fn conditionReadsKnownValue(ctx: *Ctx, e: ExprIndex) bool {
    if (isKnownValueCall(ctx, e)) return true;
    const before = builtin_mod.known_value_reads;
    _ = literalBoolValueForFlowControl(ctx, e);
    return builtin_mod.known_value_reads != before;
}

fn isKnownValueCall(ctx: *Ctx, e: ExprIndex) bool {
    if (e >= ctx.prog.exprs.items.len or ctx.prog.exprs.items[e].kind != .builtin_call) return false;
    const p = ctx.prog.exprs.items[e].payload;
    return p < ctx.prog.builtin_calls.items.len and ctx.prog.builtin_calls.items[p].builtin_id == builtin_mod.known_value_id;
}

fn literalBoolValueForFlowControl(ctx: *Ctx, e: ExprIndex) ?bool {
    return literalBoolValueWithConfigDefaults(ctx, e, true);
}

fn exprMayDependOnParentSelector(ctx: *Ctx, e: ExprIndex) bool {
    if (e >= ctx.prog.exprs.items.len) return false;
    const ex = ctx.prog.exprs.items[e];
    return switch (ex.kind) {
        .literal_string => blk: {
            const payload = unpackLiteralStringPayload(ex.payload);
            if (payload.quoted) break :blk false;
            break :blk std.mem.eql(u8, ctx.pool.get(payload.id), "&");
        },
        .binary => blk: {
            if (ex.payload >= ctx.prog.binary_exprs.items.len) break :blk false;
            const b = ctx.prog.binary_exprs.items[ex.payload];
            break :blk exprMayDependOnParentSelector(ctx, b.lhs) or exprMayDependOnParentSelector(ctx, b.rhs);
        },
        .unary => blk: {
            if (ex.payload >= ctx.prog.unary_exprs.items.len) break :blk false;
            const u = ctx.prog.unary_exprs.items[ex.payload];
            break :blk exprMayDependOnParentSelector(ctx, u.operand);
        },
        .interp => blk: {
            if (ex.payload >= ctx.prog.interp_exprs.items.len) break :blk false;
            const ip = ctx.prog.interp_exprs.items[ex.payload];
            var i: u32 = 0;
            while (i < ip.part_count) : (i += 1) {
                const part_idx = ip.part_start + i;
                if (part_idx >= ctx.prog.interp_parts.items.len) break;
                if (exprMayDependOnParentSelector(ctx, ctx.prog.interp_parts.items[part_idx])) break :blk true;
            }
            break :blk false;
        },
        .list => blk: {
            if (ex.payload >= ctx.prog.list_exprs.items.len) break :blk false;
            const list = ctx.prog.list_exprs.items[ex.payload];
            var i: u32 = 0;
            while (i < list.elem_count) : (i += 1) {
                const elem_idx = list.elem_start + i;
                if (elem_idx >= ctx.prog.list_elems.items.len) break;
                if (exprMayDependOnParentSelector(ctx, ctx.prog.list_elems.items[elem_idx])) break :blk true;
            }
            break :blk false;
        },
        .if_builtin => blk: {
            if (ex.payload >= ctx.prog.call_exprs.items.len) break :blk false;
            const call = ctx.prog.call_exprs.items[ex.payload];
            break :blk anyCallArgsDepend(ctx, call.arg_start, call.arg_count);
        },
        .builtin_call => blk: {
            if (ex.payload >= ctx.prog.builtin_calls.items.len) break :blk false;
            const call = ctx.prog.builtin_calls.items[ex.payload];
            break :blk anyCallArgsDepend(ctx, call.arg_start, call.arg_count);
        },
        .call => blk: {
            if (ex.payload >= ctx.prog.call_exprs.items.len) break :blk false;
            const call = ctx.prog.call_exprs.items[ex.payload];
            break :blk anyCallArgsDepend(ctx, call.arg_start, call.arg_count);
        },
        else => false,
    };
}

fn anyCallArgsDepend(ctx: *Ctx, arg_start: u32, arg_count: u32) bool {
    var i: u32 = 0;
    while (i < arg_count) : (i += 1) {
        const arg_idx = arg_start + i;
        if (arg_idx >= ctx.prog.call_args.items.len) return false;
        if (exprMayDependOnParentSelector(ctx, ctx.prog.call_args.items[arg_idx])) return true;
    }
    return false;
}

fn isLiteralNull(ctx: *Ctx, e: ExprIndex) bool {
    return ctx.prog.exprs.items[e].kind == .literal_null;
}

fn mixinAcceptsContentById(ctx: *Ctx, mid: u32) bool {
    if (mid >= ctx.prog.mixins.items.len) return false;
    return ctx.prog.mixins.items[mid].accepts_content;
}

fn mixinCapturesCallersLocalsById(ctx: *Ctx, mid: u32) bool {
    if (mid >= ctx.prog.mixins.items.len) return false;
    return ctx.prog.mixins.items[mid].captures_callers_locals;
}

fn functionCapturesCallersLocalsById(ctx: *Ctx, fid: u32) bool {
    if (fid >= ctx.prog.functions.items.len) return false;
    return ctx.prog.functions.items[fid].captures_callers_locals;
}

const PreboundMetaCallable = struct {
    kind: PreboundCallableKind,
    module_id: u32,
    id: u32,
    accepts_content: bool,
    captures_callers_locals: bool,
    name: InternId,
};

fn tryResolvePreboundMetaCallable(
    ctx: *Ctx,
    builtin_id: u32,
    arg_start: u32,
    arg_count: u32,
) ResolveError!PreboundMetaCallable {
    var out: PreboundMetaCallable = .{
        .kind = PreboundCallableKind.none,
        .module_id = local_module_id_sentinel,
        .id = 0,
        .accepts_content = false,
        .captures_callers_locals = false,
        .name = .none,
    };

    if (builtin_id != builtin_mod.meta_get_function_id and builtin_id != builtin_mod.meta_get_mixin_id) {
        return out;
    }
    if (arg_count == 0) return out;

    var name_expr: ?ExprIndex = null;
    var css_expr: ?ExprIndex = null;
    var module_expr: ?ExprIndex = null;
    var positional_index: u32 = 0;

    var i: u32 = 0;
    while (i < arg_count) : (i += 1) {
        const idx = arg_start + i;
        const expr = ctx.prog.call_args.items[idx];
        const arg_name = ctx.prog.call_arg_names.items[idx];
        if (arg_name == call_arg_splat_sentinel) return out;

        if (arg_name == .none) {
            if (builtin_id == builtin_mod.meta_get_function_id) {
                switch (positional_index) {
                    0 => {
                        if (name_expr != null) return out;
                        name_expr = expr;
                    },
                    1 => {
                        if (css_expr != null) return out;
                        css_expr = expr;
                    },
                    2 => {
                        if (module_expr != null) return out;
                        module_expr = expr;
                    },
                    else => return out,
                }
            } else {
                switch (positional_index) {
                    0 => {
                        if (name_expr != null) return out;
                        name_expr = expr;
                    },
                    1 => {
                        if (module_expr != null) return out;
                        module_expr = expr;
                    },
                    else => return out,
                }
            }
            positional_index += 1;
            continue;
        }

        if (argNameEq(ctx, arg_name, "name")) {
            if (name_expr != null) return out;
            name_expr = expr;
            continue;
        }
        if (builtin_id == builtin_mod.meta_get_function_id and argNameEq(ctx, arg_name, "css")) {
            if (css_expr != null) return out;
            css_expr = expr;
            continue;
        }
        if (argNameEq(ctx, arg_name, "module")) {
            if (module_expr != null) return out;
            module_expr = expr;
            continue;
        }
        return out;
    }

    const name_e = name_expr orelse return out;
    const name_info = literalStringInfo(ctx, name_e) orelse return out;
    const name = name_info.text;

    if (module_expr) |me| {
        if (!isLiteralNull(ctx, me)) return out;
    }

    if (builtin_id == builtin_mod.meta_get_function_id) {
        if (css_expr) |ce| {
            const css = literalBoolValue(ctx, ce) orelse return out;
            if (css) return out;
        }
        // One declared further on is found when the call runs, if it has by then.
        const fid = (try declaredCallable(ctx, .function, name) orelse {
            const target = importedInBlock(ctx, .function, name) orelse return out;
            out.kind = .function;
            out.module_id = target.module_id;
            out.id = target.id;
            out.name = name_info.id;
            return out;
        }).id;
        out.kind = .function;
        out.id = fid;
        out.captures_callers_locals = functionCapturesCallersLocalsById(ctx, fid);
        out.name = name_info.id;
        return out;
    }

    const mid = (try declaredCallable(ctx, .mixin, name) orelse {
        const target = importedInBlock(ctx, .mixin, name) orelse return out;
        out.kind = .mixin;
        out.module_id = target.module_id;
        out.id = target.id;
        out.name = name_info.id;
        return out;
    }).id;
    out.kind = .mixin;
    out.id = mid;
    out.accepts_content = mixinAcceptsContentById(ctx, mid);
    out.captures_callers_locals = mixinCapturesCallersLocalsById(ctx, mid);
    out.name = name_info.id;
    return out;
}

/// The function or mixin that an `@import` in a block has brought from a
/// module: the maps the module has at runtime are without it.
fn importedInBlock(ctx: *Ctx, kind: CallableDeclKind, name: []const u8) ?CallableTarget {
    if (ctx.scopes.items.len == 0 or ctx.in_callable) return null;
    return switch (kind) {
        .function => if (lookupVoidFlagInsensitive(&ctx.ambiguous_star_functions, name)) null else lookupStarFunctionMapInsensitive(ctx, name),
        .mixin => if (lookupVoidFlagInsensitive(&ctx.ambiguous_star_mixins, name)) null else lookupStarMixinMapInsensitive(ctx, name),
    };
}

fn findVariableExistsNameArgExpr(ctx: *Ctx, arg_start: u32, arg_count: u32) ?ExprIndex {
    var name_expr: ?ExprIndex = null;
    var positional_index: u32 = 0;

    var i: u32 = 0;
    while (i < arg_count) : (i += 1) {
        const idx = arg_start + i;
        const expr = ctx.prog.call_args.items[idx];
        const arg_name = ctx.prog.call_arg_names.items[idx];
        if (arg_name == call_arg_splat_sentinel) return null;

        if (arg_name == .none) {
            if (positional_index == 0 and name_expr == null) {
                name_expr = expr;
            } else {
                return null;
            }
            positional_index += 1;
            continue;
        }

        if (argNameEq(ctx, arg_name, "name")) {
            if (name_expr != null) return null;
            name_expr = expr;
            continue;
        }
        return null;
    }

    return name_expr;
}

fn lookupScopedSlotByName(ctx: *Ctx, name: []const u8) ?SlotId {
    var i: usize = ctx.scopes.items.len;
    while (i > 0) {
        i -= 1;
        if (ctx.scopes.items[i].get(name)) |s| return s;
        if (lookupSlotInsensitive(&ctx.scopes.items[i], name)) |s| return s;
    }
    return null;
}

fn resolveBuiltinLocalSlotHint(ctx: *Ctx, builtin_id: u32, arg_start: u32, arg_count: u32) u32 {
    if (builtin_id != meta_variable_exists_builtin_id) return std.math.maxInt(u32);
    const name_expr = findVariableExistsNameArgExpr(ctx, arg_start, arg_count) orelse return std.math.maxInt(u32);
    const query = (literalNameText(ctx, name_expr) catch return std.math.maxInt(u32)) orelse return std.math.maxInt(u32);
    defer query.deinit(ctx.a);
    return lookupScopedSlotByName(ctx, query.text) orelse std.math.maxInt(u32);
}

fn mapBinOp(op: AstBinOp) BinOp {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .eq => .eq,
        .ne => .neq,
        .lt => .lt,
        .gt => .gt,
        .le => .le,
        .ge => .ge,
        .log_and => .and_op,
        .log_or => .or_op,
        .single_eq => .single_eq,
    };
}

fn mapUnaryOp(op: AstUnaryOp) UnaryOp {
    return switch (op) {
        .negate => .neg,
        .positive => .pos,
        .slash_prefix => .slash_prefix,
        .not => .not_op,
    };
}

fn appendExpr(prog: *ResolvedProgram, alloc: std.mem.Allocator, re: ResolvedExpr) !ExprIndex {
    const idx: ExprIndex = @intCast(prog.exprs.items.len);
    try prog.exprs.append(alloc, re);
    return idx;
}

/// A statement at the top level of its own file, though that file may be
/// imported into a rule.
fn isFileRootStmt(ctx: *const Ctx) bool {
    return ctx.scopes.items.len == ctx.file_root_scopes and ctx.nested_stmt_depth == ctx.file_root_nested_depth;
}

const private_member_message = "Private members can't be accessed from outside their modules.";

/// A variable a built-in module exposes: sass:math's constants.
fn isBuiltinModuleVariable(module_name: []const u8, name: []const u8) bool {
    if (!identifierEq(module_name, "math")) return false;
    const exposed = [_][]const u8{ "e", "pi", "epsilon", "max-safe-integer", "min-safe-integer", "max-number", "min-number" };
    for (exposed) |n| {
        if (identifierEq(name, n)) return true;
    }
    return false;
}
const ambiguous_star_var_message = "This variable is available from multiple global modules.";
const ambiguous_star_function_message = "This function is available from multiple global modules.";
const ambiguous_star_mixin_message = "This mixin is available from multiple global modules.";
const plain_css_interpolation_message = "Interpolation isn't allowed in plain CSS.";

/// The official CLI's error for a namespace no `@use` brought in.
fn setNoNamespaceMessage(ns: []const u8) void {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "There is no module with namespace \"{s}\".", .{ns}) catch return;
    error_format.setContextMessage(msg);
}

/// The same error raised when the code runs, where it may not.
fn appendNoNamespaceErrorExpr(ctx: *Ctx, ns: []const u8, span: Span) !ExprIndex {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "There is no module with namespace \"{s}\".", .{ns}) catch return appendSassErrorExpr(ctx, span);
    return appendRuntimeErrorExpr(ctx, msg, span);
}

/// Whether the code being resolved is in a callable or a flow block, which
/// may never run: a name it uses that does not exist is an error only then.
fn mayNotRun(ctx: *const Ctx) bool {
    return (ctx.in_callable or ctx.flow_control_depth > 0) and !ctx.resolving_callable_default;
}

/// `message` raised when the expression is evaluated.
fn appendRuntimeErrorExpr(ctx: *Ctx, message: []const u8, span: Span) !ExprIndex {
    return try appendExpr(ctx.prog, ctx.a, .{
        .kind = .sass_error,
        .payload = @backingInt(try ctx.pool.intern(message)),
        .span = span,
    });
}

fn appendSassErrorExpr(ctx: *Ctx, span: Span) !ExprIndex {
    return try appendExpr(ctx.prog, ctx.a, .{
        .kind = .sass_error,
        .payload = 0,
        .span = span,
    });
}

fn appendCallArgsWithNames(
    prog: *ResolvedProgram,
    alloc: std.mem.Allocator,
    args: []const ExprIndex,
    arg_names: []const InternId,
) !u32 {
    std.debug.assert(args.len == arg_names.len);
    std.debug.assert(prog.call_args.items.len == prog.call_arg_names.items.len);
    const start: u32 = @intCast(prog.call_args.items.len);
    for (args, arg_names) |e, name_id| {
        try prog.call_args.append(alloc, e);
        try prog.call_arg_names.append(alloc, name_id);
    }
    return start;
}

const literal_string_quoted_bit: u32 = 0x8000_0000;
const literal_string_named_color_bit: u32 = 0x4000_0000;
const literal_string_raw_text_bit: u32 = 0x2000_0000;
const literal_string_flag_mask: u32 =
    literal_string_quoted_bit | literal_string_named_color_bit | literal_string_raw_text_bit;

fn packLiteralStringPayload(id: InternId, quoted: bool, named_color_literal: bool) u32 {
    return packLiteralStringPayloadEx(id, quoted, named_color_literal, false);
}

fn packLiteralStringPayloadEx(id: InternId, quoted: bool, named_color_literal: bool, raw_text: bool) u32 {
    const raw: u32 = @backingInt(id);
    return (raw & ~literal_string_flag_mask) |
        (if (quoted) literal_string_quoted_bit else 0) |
        (if (named_color_literal) literal_string_named_color_bit else 0) |
        (if (raw_text) literal_string_raw_text_bit else 0);
}

pub fn unpackLiteralStringPayload(payload: u32) struct {
    id: InternId,
    quoted: bool,
    named_color_literal: bool,
    raw_text: bool,
} {
    return .{
        .id = @fromBackingInt(@intCast(payload & ~literal_string_flag_mask)),
        .quoted = (payload & literal_string_quoted_bit) != 0,
        .named_color_literal = (payload & literal_string_named_color_bit) != 0,
        .raw_text = (payload & literal_string_raw_text_bit) != 0,
    };
}

fn requireModuleLoader(ctx: *const Ctx) ResolveError!*ModuleResolver {
    return ctx.loader orelse error.InternalError;
}

const requireModuleExports = module_exports.requireModuleExports;

/// The entries of `entries` that the module declares with `!default`, but for
/// those an `@import` gave.
fn declaredConfigEntries(
    ctx: *Ctx,
    loader: *ModuleResolver,
    module_id: u32,
    entries: []const WithConfigEntry,
    out: *std.ArrayListUnmanaged(WithConfigEntry),
) ResolveError!void {
    const ex = try requireModuleExports(loader, module_id);
    for (entries) |entry| {
        if (entry.implicit or lookupVoidFlagInsensitive(&ex.ambiguous_default_vars, entry.name)) continue;
        if (lookupExportsDefaultVarTarget(ex, entry.name) == null) continue;
        var given = entry;
        given.is_default = false;
        try out.append(ctx.a, given);
    }
}

/// The variable that `entry` configures, unless the module it is of was
/// loaded before.
fn unloadedConfigTarget(loader: *ModuleResolver, ex: *const ModuleExports, known_before_count: u32, name: []const u8) ?VarTarget {
    if (lookupVoidFlagInsensitive(&ex.ambiguous_default_vars, name)) return null;
    const target = lookupExportsDefaultVarTarget(ex, name) orelse
        lookupStringMapIdentifierInsensitiveGated(VarTarget, &ex.private_default_vars, name, ex.private_default_vars_has_mixed_alias_keys) orelse
        return null;
    if (target.module_id < known_before_count and target.module_id >= loader.entry_records_baseline) return null;
    return target;
}

/// Adds to `out` those of `entries` that configure a variable of a module
/// that was not loaded before.
fn takenConfigEntries(
    ctx: *Ctx,
    loader: *ModuleResolver,
    module_id: u32,
    known_before_count: u32,
    entries: []const WithConfigEntry,
    out: *std.ArrayListUnmanaged(WithConfigEntry),
) ResolveError!void {
    if (module_id < known_before_count and module_id >= loader.entry_records_baseline) return;
    const ex = try requireModuleExports(loader, module_id);
    for (entries) |entry| {
        if (unloadedConfigTarget(loader, ex, known_before_count, entry.name) != null) try out.append(ctx.a, entry);
    }
}

/// The variables of the importing file that a module takes as it is forwarded
/// are not passed to those after it.
fn dropTakenImportConfig(
    ctx: *Ctx,
    loader: *ModuleResolver,
    module_id: u32,
    known_before_count: u32,
    prefix: ?[]const u8,
    show: ?[]const []const u8,
    hide: ?[]const []const u8,
) ResolveError!void {
    if (module_id < known_before_count and module_id >= loader.entry_records_baseline) return;
    const ex = try requireModuleExports(loader, module_id);
    var i: usize = 0;
    while (i < ctx.import_config.items.len) {
        const name = ctx.import_config.items[i].name;
        const taken = names.forwardAllowsVar(name, show, hide) and
            if (names.stripForwardPrefix(name, prefix)) |own| unloadedConfigTarget(loader, ex, known_before_count, own) != null else false;
        if (taken) _ = ctx.import_config.swapRemove(i) else i += 1;
    }
}

/// Configures the module with those of `entries` that an `@import` gave. A
/// module that is loaded already keeps what it has.
fn applyImplicitImportConfigEntries(
    ctx: *Ctx,
    loader: *ModuleResolver,
    module_id: u32,
    known_before_count: u32,
    entries: []const WithConfigEntry,
) ResolveError!void {
    // With cross-entry persistent, the module of the prior entry is treated as "unloaded" for this entry.
    if (module_id < known_before_count and module_id >= loader.entry_records_baseline) return;
    const ex = try requireModuleExports(loader, module_id);
    for (entries) |entry| {
        // `null` configures nothing.
        if (!entry.implicit or (entry.value.kind() == .nil and entry.run_expr == null)) continue;
        const target = unloadedConfigTarget(loader, ex, known_before_count, entry.name) orelse continue;
        const with_clause = module_exports.loaderHasExplicitConfigForTarget(loader, target);
        try applyConfigTarget(loader, target, entry.value, false, entry.origin);
        if (!with_clause) loader.config_seed_accum.getPtr(packSeedKey(target.module_id, target.slot)).?.implicit = true;
        if (entry.run_expr) |expr| try ctx.prog.run_configs.append(ctx.a, .{
            .module_id = target.module_id,
            .slot = target.slot,
            .value_expr = expr,
            .is_default = false,
            .implicit = true,
        });
    }
}

fn requireModuleBasePath(ctx: *const Ctx) ResolveError![]const u8 {
    if (ctx.module_path.len == 0) return error.UsermoduleBasePathMissing;
    return ctx.module_path;
}

fn mergeStarUserModule(ctx: *Ctx, module_id: u32) !void {
    ctx.markScopeRestoreDirty();
    const loader = try requireModuleLoader(ctx);
    const ex = try requireModuleExports(loader, module_id);

    // When merging the first module into an empty map, all entries are definitely unregistered, so
    // You can completely skip dedupe's `lookupCallableTargetInsensitive` (variant scan).
    // Large legacy `@import` chains can have enough mixins/functions per module
    // that duplicate checks dominate this merge path.
    const vars_fast = ctx.star_vars.count() == 0;
    const mixins_fast = ctx.star_mixins.count() == 0;
    const functions_fast = ctx.star_functions.count() == 0;

    if (vars_fast) {
        try ctx.star_vars.ensureUnusedCapacity(ctx.a, ex.vars.count());
    }
    var vit = ex.vars.iterator();
    while (vit.next()) |e| {
        const name = e.key_ptr.*;
        const target = e.value_ptr.*;
        // Collision between local $var and @use ... as * is an error.
        if (lookupGlobalSlot(ctx.prog, name)) |local_slot| {
            // Treated as a conflict only if there is already an assignment that has been previously resolved.
            // "Subsequent top-level $var declarations" prefetched with predeclare are @use as * after
            //Do not cause a conflict here as it is write-through to the module variable.
            if (hasResolvedAssignToSlot(ctx.prog, local_slot)) {
                try markAmbiguousNameCtx(ctx, .ambiguous_star_vars, &ctx.ambiguous_star_vars, name);
                continue;
            }
        }
        if (!vars_fast) {
            if (lookupConfigVarTargetInsensitive(&ctx.star_vars, name)) |existing| {
                if (existing.module_id != target.module_id or existing.slot != target.slot) {
                    try markAmbiguousNameCtx(ctx, .ambiguous_star_vars, &ctx.ambiguous_star_vars, name);
                    continue;
                }
                continue;
            }
            try ctx.recordMapMut(ctx.a, .star_vars, name);
            try ctx.star_vars.put(ctx.a, name, target);
        } else {
            try ctx.recordMapMut(ctx.a, .star_vars, name);
            ctx.star_vars.putAssumeCapacity(name, target);
        }
    }

    if (mixins_fast) {
        try ctx.star_mixins.ensureUnusedCapacity(ctx.a, ex.mixins.count());
    }
    var mit = ex.mixins.iterator();
    while (mit.next()) |e| {
        const name = e.key_ptr.*;
        const target = e.value_ptr.*;
        if (lookupIdentifierIdInsensitive(&ctx.prog.mixin_names, name) != null) {
            // A local mixin declaration shadows star-imported mixins once it
            // runs; until then an exists check still sees the import, so
            // keep the first binding without reporting ambiguity.
            if (lookupStarMixinMapInsensitive(ctx, name) == null) {
                try ctx.recordMapMut(ctx.a, .star_mixins, name);
                try ctx.star_mixins.put(ctx.a, name, target);
                noteStarMixinMapKey(ctx, name);
            }
            continue;
        }
        if (!mixins_fast) {
            if (lookupStarMixinMapInsensitive(ctx, name)) |existing| {
                if (!sameCallableTarget(existing, target)) {
                    try markAmbiguousNameCtx(ctx, .ambiguous_star_mixins, &ctx.ambiguous_star_mixins, name);
                    continue;
                }
                continue;
            }
            try ctx.recordMapMut(ctx.a, .star_mixins, name);
            try ctx.star_mixins.put(ctx.a, name, target);
            noteStarMixinMapKey(ctx, name);
        } else {
            try ctx.recordMapMut(ctx.a, .star_mixins, name);
            ctx.star_mixins.putAssumeCapacity(name, target);
            noteStarMixinMapKey(ctx, name);
        }
    }

    if (functions_fast) {
        try ctx.star_functions.ensureUnusedCapacity(ctx.a, ex.functions.count());
    }
    var fit = ex.functions.iterator();
    while (fit.next()) |e| {
        const name = e.key_ptr.*;
        const target = e.value_ptr.*;
        if (lookupIdentifierIdInsensitive(&ctx.prog.function_names, name) != null) {
            // A local function declaration shadows star-imported functions once it
            // runs; until then an exists check still sees the import, so
            // keep the first binding without reporting ambiguity.
            if (lookupStarFunctionMapInsensitive(ctx, name) == null) {
                try ctx.recordMapMut(ctx.a, .star_functions, name);
                try ctx.star_functions.put(ctx.a, name, target);
                noteStarFunctionMapKey(ctx, name);
            }
            continue;
        }
        if (!functions_fast) {
            if (lookupStarFunctionMapInsensitive(ctx, name)) |existing| {
                if (!sameCallableTarget(existing, target)) {
                    try markAmbiguousNameCtx(ctx, .ambiguous_star_functions, &ctx.ambiguous_star_functions, name);
                    continue;
                }
                continue;
            }
            try ctx.recordMapMut(ctx.a, .star_functions, name);
            try ctx.star_functions.put(ctx.a, name, target);
            noteStarFunctionMapKey(ctx, name);
        } else {
            try ctx.recordMapMut(ctx.a, .star_functions, name);
            ctx.star_functions.putAssumeCapacity(name, target);
            noteStarFunctionMapKey(ctx, name);
        }
    }
    const placeholders_fast = ctx.star_placeholders.count() == 0;
    if (placeholders_fast) {
        try ctx.star_placeholders.ensureUnusedCapacity(ctx.a, ex.placeholders.count());
    }
    var pit = ex.placeholders.iterator();
    while (pit.next()) |e| {
        const name = e.key_ptr.*;
        if (!placeholders_fast) {
            if (ctx.star_placeholders.get(name)) |existing_mid| {
                if (existing_mid != module_id) return error.SassError;
                continue;
            }
            try ctx.recordMapMut(ctx.a, .star_placeholders, name);
            try ctx.star_placeholders.put(ctx.a, name, module_id);
        } else {
            try ctx.recordMapMut(ctx.a, .star_placeholders, name);
            ctx.star_placeholders.putAssumeCapacity(name, module_id);
        }
    }

    const builtin_fast = ctx.star_builtin_fns.count() == 0;
    if (builtin_fast) {
        try ctx.star_builtin_fns.ensureUnusedCapacity(ctx.a, ex.builtin_functions.count());
    }
    var bit = ex.builtin_functions.iterator();
    while (bit.next()) |e| {
        const name = e.key_ptr.*;
        const target = e.value_ptr.*;
        if (!builtin_fast) {
            if (lookupIdentifierIdInsensitive(&ctx.star_builtin_fns, name)) |existing| {
                if (existing != target) return error.SassError;
                continue;
            }
            try ctx.recordMapMut(ctx.a, .star_builtin_fns, name);
            try ctx.star_builtin_fns.put(ctx.a, name, target);
        } else {
            try ctx.recordMapMut(ctx.a, .star_builtin_fns, name);
            ctx.star_builtin_fns.putAssumeCapacity(name, target);
        }
    }
    var bvit = ex.builtin_vars.iterator();
    while (bvit.next()) |e| {
        try ctx.recordMapMut(ctx.a, .star_builtin_vars, e.key_ptr.*);
        try ctx.star_builtin_vars.put(ctx.a, e.key_ptr.*, e.value_ptr.*);
    }
}

fn rebindUnassignedGlobalVarRefsToCrossTarget(
    ctx: *Ctx,
    name: []const u8,
    target: VarTarget,
) ResolveError!void {
    const slot = lookupGlobalSlot(ctx.prog, name) orelse return;
    if (hasResolvedAssignToSlot(ctx.prog, slot)) return;

    var fallbacks = ctx.prog.local_fallbacks.valueIterator();
    while (fallbacks.next()) |fallback| {
        if (fallback.outer == slot) fallback.outer = try encodeCrossAssignSlot(target.module_id, target.slot);
    }
    var ei: usize = 0;
    while (ei < ctx.prog.exprs.items.len) : (ei += 1) {
        var ex = &ctx.prog.exprs.items[ei];
        if (ex.kind != .var_ref) continue;
        if (ex.payload != slot) continue;

        const cidx: u32 = @intCast(ctx.prog.cross_var_refs.items.len);
        try ctx.prog.cross_var_refs.append(ctx.a, .{
            .module_id = target.module_id,
            .slot = target.slot,
        });
        ex.kind = .cross_var_ref;
        ex.payload = cidx;
    }
}

/// Expose `@forward` reached via `@import` to importer scope.
/// Inject the name after prefix/show/hide is applied to the same star map as `@use ... as *`.
/// Notes a function or mixin that an `@import` brings from a module. It
/// replaces one declared in the same scope. In the global scope it is found
/// as if declared there; in a block, after all that are declared.
fn importCallable(ctx: *Ctx, kind: CallableDeclKind, name: []const u8, target: CallableTarget, span: Span, out: *std.ArrayListUnmanaged(StmtIndex)) ResolveError!void {
    const key: data_mod.CallableKey = .{ .kind = kind, .name = try callableNameKey(ctx, name) };
    const level: u32 = @intCast(ctx.scopes.items.len);
    if (level != 0) {
        const last = ctx.prog.last_block_callable.getPtr(key) orelse return;
        const replaced = ctx.block_callables.items[last.*];
        if (replaced.level != level) return;
        const prev = last.*;
        last.* = @intCast(ctx.block_callables.items.len);
        try ctx.block_callables.append(ctx.a, .{
            .key = key,
            .prev = prev,
            .id = data_mod.no_callable_id,
            .level = level,
            .slot = replaced.slot,
            // Those after it are not given a variable here.
            .late_lookups_end = replaced.late_lookups_end,
        });
        return;
    }
    const declared = switch (kind) {
        .function => &ctx.prog.function_names,
        .mixin => &ctx.prog.mixin_names,
    };
    if (lookupIdentifierIdKeyInsensitive(declared, name)) |local_name| {
        switch (kind) {
            .function => try ctx.recordMapMut(ctx.a, .prog_function_names, local_name),
            .mixin => try ctx.recordMapMut(ctx.a, .prog_mixin_names, local_name),
        }
        _ = declared.remove(local_name);
    }
    const before = switch (kind) {
        .function => lookupStarFunctionMapInsensitive(ctx, name),
        .mixin => lookupStarMixinMapInsensitive(ctx, name),
    };
    // Nothing that is resolved already can be of that name.
    if (before == null and !ctx.prog.last_global_callable.contains(key) and !ctx.prog.last_late_lookup.contains(key)) return;
    try noteGlobalCallable(ctx, key, data_mod.no_callable_id);
    const slot = try declareCallableVariable(ctx, kind, ctx.pool.get(key.name));
    try out.append(ctx.a, try appendCallableDeclaredStmt(ctx, kind, target.module_id, target.id, key.name, slot, span));
}

fn noteGlobalCallable(ctx: *Ctx, key: data_mod.CallableKey, id: u32) !void {
    const last = try ctx.prog.last_global_callable.getOrPut(ctx.a, key);
    const prev = if (last.found_existing) last.value_ptr.* else data_mod.no_prev;
    last.value_ptr.* = @intCast(ctx.prog.global_callables.items.len);
    try ctx.prog.global_callables.append(ctx.a, .{ .id = id, .prev = prev });
}

fn mergeForwardRuleIntoImportScope(ctx: *Ctx, fr: ForwardRuleResolved, span: Span, out: *std.ArrayListUnmanaged(StmtIndex)) ResolveError!void {
    ctx.markScopeRestoreDirty();
    switch (fr.target) {
        .builtin_module => |module_name| {
            var builtin_functions: std.StringHashMapUnmanaged(u32) = .empty;
            defer builtin_functions.deinit(ctx.a);
            try builtin_mod.fillBuiltinFunctionNameToIdMap(ctx.a, module_name, &builtin_functions);

            var bit = builtin_functions.iterator();
            while (bit.next()) |entry| {
                const name = entry.key_ptr.*;
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, name);
                if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                if (lookupIdentifierIdInsensitive(&ctx.star_builtin_fns, out_name)) |existing| {
                    if (existing == entry.value_ptr.*) continue;
                }
                try ctx.recordMapMut(ctx.a, .star_builtin_fns, out_name);
                try ctx.star_builtin_fns.put(ctx.a, out_name, entry.value_ptr.*);
            }
            if (std.mem.eql(u8, module_name, "math")) for (builtin_mod.math_variable_names, 0..) |vname, index| {
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, vname);
                if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                try ctx.recordMapMut(ctx.a, .star_builtin_vars, out_name);
                try ctx.star_builtin_vars.put(ctx.a, out_name, @intCast(index));
            };
        },
        .user_module => |module_id| {
            const loader = try requireModuleLoader(ctx);
            const ex = try requireModuleExports(loader, module_id);

            var vit = ex.vars.iterator();
            while (vit.next()) |entry| {
                const name = entry.key_ptr.*;
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, name);
                if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                const is_default_export = if (lookupExportsDefaultVarTarget(ex, name)) |default_target|
                    (default_target.module_id == entry.value_ptr.*.module_id and default_target.slot == entry.value_ptr.*.slot)
                else
                    false;
                var same_existing = false;
                if (lookupConfigVarTargetInsensitive(&ctx.star_vars, out_name)) |existing| {
                    if (existing.module_id == entry.value_ptr.*.module_id and existing.slot == entry.value_ptr.*.slot) {
                        same_existing = true;
                    }
                }
                if (!same_existing) {
                    // @forward via import is overwritten with last win.
                    try ctx.recordMapMut(ctx.a, .star_vars, out_name);
                    try ctx.star_vars.put(ctx.a, out_name, entry.value_ptr.*);
                }
                // Importing it again leaves the variable in use as it is.
                const before = ctx.lookupImportStarVar(out_name);
                const known = if (same_existing) before else null;
                const depth: u32 = @intCast(ctx.scopes.items.len);
                try ctx.recordMapMut(ctx.a, .import_star_vars, out_name);
                try ctx.import_star_vars.put(ctx.a, out_name, .{
                    .from_default = is_default_export,
                    .depth = depth,
                    .flow_slot = if (known) |k| k.flow_slot else null,
                    .hides_own = depth != 0 and (if (before) |b| (b.depth == depth and b.hides_own) or ctx.ownGlobalOverImport(out_name) != null else true),
                    .assigned_before = if (known != null and known.?.depth == depth) known.?.assigned_before else @intCast(ctx.prog.assign_stmts.items.len),
                });
                try rebindUnassignedGlobalVarRefsToCrossTarget(ctx, out_name, entry.value_ptr.*);
            }
            var avit = ex.ambiguous_vars.iterator();
            while (avit.next()) |entry| {
                const name = entry.key_ptr.*;
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, name);
                if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                try markAmbiguousNameCtx(ctx, .ambiguous_star_vars, &ctx.ambiguous_star_vars, out_name);
            }

            var mit = ex.mixins.iterator();
            while (mit.next()) |entry| {
                const name = entry.key_ptr.*;
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, name);
                if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                try importCallable(ctx, .mixin, out_name, entry.value_ptr.*, span, out);
                if (lookupStarMixinMapInsensitive(ctx, out_name)) |existing| {
                    if (existing.module_id == entry.value_ptr.*.module_id and existing.id == entry.value_ptr.*.id) {
                        continue;
                    }
                }
                try ctx.recordMapMut(ctx.a, .star_mixins, out_name);
                try ctx.star_mixins.put(ctx.a, out_name, entry.value_ptr.*);
                noteStarMixinMapKey(ctx, out_name);
            }
            var amit = ex.ambiguous_mixins.iterator();
            while (amit.next()) |entry| {
                const name = entry.key_ptr.*;
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, name);
                if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                try markAmbiguousNameCtx(ctx, .ambiguous_star_mixins, &ctx.ambiguous_star_mixins, out_name);
            }

            var fit = ex.functions.iterator();
            while (fit.next()) |entry| {
                const name = entry.key_ptr.*;
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, name);
                if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                try importCallable(ctx, .function, out_name, entry.value_ptr.*, span, out);
                if (lookupStarFunctionMapInsensitive(ctx, out_name)) |existing| {
                    if (existing.module_id == entry.value_ptr.*.module_id and existing.id == entry.value_ptr.*.id) {
                        continue;
                    }
                }
                try ctx.recordMapMut(ctx.a, .star_functions, out_name);
                try ctx.star_functions.put(ctx.a, out_name, entry.value_ptr.*);
                noteStarFunctionMapKey(ctx, out_name);
            }
            var afit = ex.ambiguous_functions.iterator();
            while (afit.next()) |entry| {
                const name = entry.key_ptr.*;
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, name);
                if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                try markAmbiguousNameCtx(ctx, .ambiguous_star_functions, &ctx.ambiguous_star_functions, out_name);
            }

            var bit = ex.builtin_functions.iterator();
            while (bit.next()) |entry| {
                const name = entry.key_ptr.*;
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, name);
                if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                if (lookupIdentifierIdInsensitive(&ctx.star_builtin_fns, out_name)) |existing| {
                    if (existing == entry.value_ptr.*) continue;
                }
                try ctx.recordMapMut(ctx.a, .star_builtin_fns, out_name);
                try ctx.star_builtin_fns.put(ctx.a, out_name, entry.value_ptr.*);
            }
            var bvit = ex.builtin_vars.iterator();
            while (bvit.next()) |e| {
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, e.key_ptr.*);
                if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                try ctx.recordMapMut(ctx.a, .star_builtin_vars, out_name);
                try ctx.star_builtin_vars.put(ctx.a, out_name, e.value_ptr.*);
            }

            var pit = ex.placeholders.iterator();
            while (pit.next()) |entry| {
                const name = entry.key_ptr.*;
                const out_name = try withForwardPrefix(ctx.prog, fr.prefix, name);
                if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                if (ctx.star_placeholders.get(out_name)) |existing_mid| {
                    if (existing_mid == module_id) continue;
                }
                try ctx.recordMapMut(ctx.a, .star_placeholders, out_name);
                try ctx.star_placeholders.put(ctx.a, out_name, module_id);
            }
        },
    }
}

pub fn resolveBuiltinModuleVariableNumber(module_name: []const u8, var_name: []const u8) ?f64 {
    if (!identifierEqSass(module_name, "math")) return null;

    if (identifierEqSass(var_name, "pi")) return std.math.pi;
    if (identifierEqSass(var_name, "e")) return std.math.e;
    if (identifierEqSass(var_name, "epsilon")) return std.math.floatEps(f64);
    if (identifierEqSass(var_name, "max-safe-integer")) return 9007199254740991;
    if (identifierEqSass(var_name, "min-safe-integer")) return -9007199254740991;
    if (identifierEqSass(var_name, "max-number")) return std.math.floatMax(f64);
    if (identifierEqSass(var_name, "min-number")) return std.math.floatTrueMin(f64);
    if (identifierEqSass(var_name, "infinity")) return std.math.inf(f64);
    if (identifierEqSass(var_name, "-infinity")) return -std.math.inf(f64);
    if (identifierEqSass(var_name, "nan")) return std.math.nan(f64);
    return null;
}

fn exprLiteralStringText(ctx: *Ctx, expr_idx: ExprIndex) ?[]const u8 {
    if (expr_idx >= ctx.prog.exprs.items.len) return null;
    const ex = ctx.prog.exprs.items[expr_idx];
    if (ex.kind != .literal_string) return null;
    const payload = unpackLiteralStringPayload(ex.payload);
    return ctx.pool.get(payload.id);
}

const LiteralNameText = struct {
    text: []const u8,
    owned: bool,

    fn deinit(self: LiteralNameText, allocator: std.mem.Allocator) void {
        if (self.owned) allocator.free(self.text);
    }
};

/// The runtime text of a string literal used as a member name: a quoted
/// literal has its escapes decoded, an unquoted one has them canonicalized
/// as the compiler does for a value. So `"\\$"` and `\24` both name `\$`,
/// while `"$"` and the unquoted `\-a` (whose value is `\-a`, not `-a`) do not
/// name `$` and `-a`.
fn literalNameText(ctx: *Ctx, expr_idx: ExprIndex) ResolveError!?LiteralNameText {
    if (expr_idx >= ctx.prog.exprs.items.len) return null;
    const ex = ctx.prog.exprs.items[expr_idx];
    if (ex.kind != .literal_string) return null;
    const payload = unpackLiteralStringPayload(ex.payload);
    const raw = ctx.pool.get(payload.id);
    const text = if (payload.quoted)
        try css_utils.unescapeSassString(ctx.a, raw)
    else
        try css_utils.canonicalizeIdentifierValueEscapes(ctx.a, raw);
    return .{ .text = text, .owned = text.ptr != raw.ptr };
}

fn collapseStaticTextExprToIntern(ctx: *Ctx, expr_idx: ExprIndex) ?InternId {
    if (expr_idx >= ctx.prog.exprs.items.len) return null;
    const ex = ctx.prog.exprs.items[expr_idx];
    switch (ex.kind) {
        .literal_string => {
            const payload = unpackLiteralStringPayload(ex.payload);
            return payload.id;
        },
        .interp => {
            if (ex.payload >= ctx.prog.interp_exprs.items.len) return null;
            const ie = ctx.prog.interp_exprs.items[ex.payload];
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            defer buf.deinit(ctx.a);

            var i: u32 = 0;
            while (i < ie.part_count) : (i += 1) {
                const part_idx = ie.part_start + i;
                if (part_idx >= ctx.prog.interp_parts.items.len) return null;
                const part_expr = ctx.prog.interp_parts.items[part_idx];
                const text = exprLiteralStringText(ctx, part_expr) orelse return null;
                buf.appendSlice(ctx.a, text) catch return null;
            }
            return ctx.pool.intern(buf.items) catch null;
        },
        else => return null,
    }
}

fn reserveGlobalSlotPrefix(ctx: *Ctx, upto: SlotId) void {
    if (ctx.prog.next_global_slot < upto) ctx.prog.next_global_slot = upto;
    if (ctx.prog.max_slot < upto) ctx.prog.max_slot = upto;
}

fn ensureMetaModuleLoadedForIntrospection(
    ctx: *Ctx,
    builtin_id: u32,
    arg_exprs: []const ExprIndex,
    arg_names: []const InternId,
) ResolveError!void {
    const meta_module_variables_id: u32 = 133;
    const meta_module_functions_id: u32 = 134;
    const meta_module_mixins_id: u32 = 135;

    if (builtin_id != meta_module_variables_id and builtin_id != meta_module_functions_id and builtin_id != meta_module_mixins_id) {
        return;
    }
    if (arg_exprs.len != 1 or arg_names.len != 1) return;
    if (arg_names[0] != .none) {
        const arg_name = ctx.pool.get(arg_names[0]);
        if (!identifierEq(arg_name, "module")) return;
    }
    const module_name = exprLiteralStringText(ctx, arg_exprs[0]) orelse return;
    if (lookupUseBinding(&ctx.prog.use_map, module_name) != null) return;
    // A callable's call is checked when it runs, as the official CLI does.
    if (ctx.in_callable and !ctx.resolving_callable_default) return;
    setNoNamespaceMessage(module_name);
    return error.SassError;
}

/// Pull the module named by a literal `meta.load()` URL into the bundle so
/// the runtime can execute it in place. Targets that cannot be resolved
/// here (missing files, modules still being loaded) are left to the runtime,
/// which reports them only if the call actually runs.
fn noteMetaLoadTarget(
    ctx: *Ctx,
    builtin_id: u32,
    arg_exprs: []const ExprIndex,
    arg_names: []const InternId,
) ResolveError!void {
    if (builtin_id != builtin_mod.meta_load_id) return;
    var url_expr: ?ExprIndex = null;
    for (arg_exprs, 0..) |arg_expr, i| {
        const name_id = if (i < arg_names.len) arg_names[i] else .none;
        if (name_id == .none) {
            if (url_expr == null) url_expr = arg_expr;
            continue;
        }
        var raw = ctx.pool.get(name_id);
        if (raw.len > 0 and raw[0] == '$') raw = raw[1..];
        if (identifierEq(raw, "url")) url_expr = arg_expr;
    }
    const url = exprLiteralStringText(ctx, url_expr orelse return) orelse return;
    if (url.len == 0 or std.mem.startsWith(u8, url, "sass:")) return;
    const loader = ctx.loader orelse return;
    if (ctx.module_path.len == 0) return;

    // A refused or ambiguous URL is reported where `meta.load-css()` runs;
    // looking it up here leaves no message behind.
    const had_message = error_format.currentContextMessage() != null;
    const resolved_raw = (resolveUserModulePath(ctx.a, ctx.module_path, url, loader.load_paths, .{
        .pkg_importer_enabled = loader.pkg_importer_enabled,
        .file_access = resource_budget.ResourceBudget.fileAccess(loader.budget),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileImportDenied => return,
    }) orelse {
        if (!had_message) error_format.clearContextMessage();
        return;
    };
    defer ctx.a.free(resolved_raw);
    const canonical = try std.fs.path.resolve(ctx.a, &.{resolved_raw});
    defer ctx.a.free(canonical);
    if (isVisiting(loader, canonical)) return;

    const saved_pending_config = loader.pending_next_config_entries;
    loader.pending_next_config_entries = &.{};
    defer loader.pending_next_config_entries = saved_pending_config;
    loader.load_label = "@use";
    const saved_runs_later = loader.runs_later;
    if (!ctx.runsOnceInOrder()) loader.runs_later = true;
    defer loader.runs_later = saved_runs_later;
    const mid = try resolveUserModule(loader, ctx.module_path, url);
    for (ctx.prog.meta_load_deps.items) |existing| {
        if (existing == mid) return;
    }
    try ctx.prog.meta_load_deps.append(ctx.a, mid);
}

fn appendBoolLiteralExpr(ctx: *Ctx, value: bool, span: Span) ResolveError!ExprIndex {
    return appendExpr(ctx.prog, ctx.a, .{
        .kind = .literal_bool,
        .payload = if (value) 1 else 0,
        .span = span,
    });
}

const meta_function_exists_id: u32 = 129;
const meta_mixin_exists_id: u32 = 130;

fn tryFoldMetaBuiltinExists(
    ctx: *Ctx,
    builtin_id: u32,
    arg_exprs: []const ExprIndex,
    arg_names: []const InternId,
    span: Span,
) ResolveError!?ExprIndex {
    const meta_variable_exists_id: u32 = 127;

    if (builtin_id != meta_variable_exists_id and builtin_id != meta_function_exists_id and builtin_id != meta_mixin_exists_id) {
        return null;
    }
    if (arg_exprs.len != 1 or arg_names.len != 1) return null;
    if (arg_names[0] != .none) {
        const arg_name = ctx.pool.get(arg_names[0]);
        const expected_name = switch (builtin_id) {
            meta_variable_exists_id => "name",
            meta_function_exists_id => "name",
            meta_mixin_exists_id => "name",
            else => "",
        };
        if (!identifierEq(arg_name, expected_name)) return null;
    }
    const query = (try literalNameText(ctx, arg_exprs[0])) orelse return null;
    defer query.deinit(ctx.a);
    const query_name = query.text;
    // The call warns about such a name.
    const quoted = unpackLiteralStringPayload(ctx.prog.exprs.items[arg_exprs[0]].payload).quoted;
    if (!try meta_escape.isCanonical(ctx.a, query_name, quoted)) return null;

    return switch (builtin_id) {
        meta_variable_exists_id => blk: {
            if (lookupScopedSlotByName(ctx, query_name)) |slot| {
                // Whether it is set is known when it runs.
                if (ctx.prog.local_fallbacks.contains(slot)) return null;
                break :blk try appendBoolLiteralExpr(ctx, true, span);
            }
            if (lookupGlobalSlot(ctx.prog, query_name)) |slot| {
                if (ctx.globalMayBeUnset(slot)) return null;
                break :blk try appendBoolLiteralExpr(ctx, hasResolvedAssignToSlot(ctx.prog, slot), span);
            }
            if (lookupVoidFlagInsensitive(&ctx.ambiguous_star_vars, query_name)) {
                error_format.setContextMessage(ambiguous_star_var_message);
                return error.SassError;
            }
            if (lookupConfigVarTargetInsensitive(&ctx.star_vars, query_name) != null or
                lookupIdentifierIdInsensitive(&ctx.star_builtin_vars, query_name) != null)
            {
                break :blk try appendBoolLiteralExpr(ctx, true, span);
            }
            // A later declaration may set it before a callable runs, or in
            // an earlier pass of the loop.
            if (ctx.in_callable or ctx.inLoop()) return null;
            break :blk try appendBoolLiteralExpr(ctx, false, span);
        },
        meta_function_exists_id => blk: {
            // One declared further on exists only once that runs: not yet
            // in top-level code, which runs in order. A built-in or imported
            // member of that name may still exist meanwhile.
            if (try declaredCallable(ctx, .function, query_name) != null) {
                break :blk try appendBoolLiteralExpr(ctx, true, span);
            }
            if (ctx.in_callable) return null;
            if (lookupVoidFlagInsensitive(&ctx.ambiguous_star_functions, query_name)) {
                error_format.setContextMessage(ambiguous_star_function_message);
                return error.SassError;
            }
            if (ctx.lookupStarFunction(query_name) != null or
                lookupIdentifierIdInsensitive(&ctx.star_builtin_fns, query_name) != null or
                builtin_mod.resolveGlobalFunctionReference(query_name) != null)
            {
                break :blk try appendBoolLiteralExpr(ctx, true, span);
            }
            break :blk try appendBoolLiteralExpr(ctx, false, span);
        },
        meta_mixin_exists_id => blk: {
            // One declared further on exists only once that runs: not yet
            // in top-level code, which runs in order. A built-in or imported
            // member of that name may still exist meanwhile.
            if (try declaredCallable(ctx, .mixin, query_name) != null) {
                break :blk try appendBoolLiteralExpr(ctx, true, span);
            }
            if (ctx.in_callable) return null;
            if (lookupVoidFlagInsensitive(&ctx.ambiguous_star_mixins, query_name)) {
                error_format.setContextMessage(ambiguous_star_mixin_message);
                return error.SassError;
            }
            if (ctx.lookupStarMixin(query_name) != null) {
                break :blk try appendBoolLiteralExpr(ctx, true, span);
            }
            break :blk try appendBoolLiteralExpr(ctx, false, span);
        },
        else => null,
    };
}

fn resolveExprVariable(ast: *const ast_flat.Ast, ctx: *Ctx, n: AstNode, span: Span) ResolveError!ExprIndex {
    if (isPlainCssStylesheetPath(ctx.module_path)) {
        if (span.start <= span.end and span.end <= ast.source.len) {
            return resolveInterpolatedTextExpr(ctx, ast.source[span.start..span.end], span, false);
        }
        return error.SassError;
    }
    const name_id: InternId = @fromBackingInt(@intCast(n.payload));
    const raw_name = ctx.pool.get(name_id);
    const local_slot = if (ctx.nestedImportHasVar(name_id)) null else ctx.lookupScopedSlot(name_id);
    if (local_slot) |slot| {
        return try appendExpr(ctx.prog, ctx.a, .{ .kind = .var_ref, .payload = slot, .span = span });
    }
    if (lookupVoidFlagInsensitive(&ctx.ambiguous_star_vars, raw_name)) {
        error_format.setContextMessage(ambiguous_star_var_message);
        return error.SassError;
    }
    if (ctx.lookupStarVar(name_id)) |cross| {
        if (ctx.ownGlobalOverImport(raw_name)) |global_slot| {
            return try appendExpr(ctx.prog, ctx.a, .{ .kind = .var_ref, .payload = global_slot, .span = span });
        }
        if (ctx.in_callable) if (ctx.lookupImportStarVar(raw_name)) |import_var| if (import_var.flow_slot) |own| {
            return try appendExpr(ctx.prog, ctx.a, .{ .kind = .var_ref, .payload = own, .span = span });
        };
        if (try tryResolveCrossVarStaticExpr(ctx, cross, span)) |static_expr| {
            return static_expr;
        }
        const cidx: u32 = @intCast(ctx.prog.cross_var_refs.items.len);
        try ctx.prog.cross_var_refs.append(ctx.a, .{
            .module_id = cross.module_id,
            .slot = cross.slot,
        });
        return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .cross_var_ref,
            .payload = cidx,
            .span = span,
        });
    }
    if (lookupGlobalSlot(ctx.prog, raw_name)) |slot| {
        return try appendExpr(ctx.prog, ctx.a, .{ .kind = .var_ref, .payload = slot, .span = span });
    }
    if (lookupIdentifierIdInsensitive(&ctx.star_builtin_vars, raw_name)) |index| {
        if (resolveBuiltinModuleVariableNumber("math", builtin_mod.math_variable_names[index])) |num| {
            return try appendNumberLiteral(ctx.prog, ctx.a, num, .none, span);
        }
    }
    // A flow block may never run, so an undefined variable in it is an error
    // only when it is read.
    if (ctx.in_callable or ctx.in_lazy_branch or (ctx.flow_control_depth > 0 and !ctx.allow_unknown_var_literal)) {
        const slot = lookupGlobalSlot(ctx.prog, raw_name) orelse blk: {
            const new_slot = try ctx.declareGlobal(name_id);
            try ctx.prog.unknown_global_slots.append(ctx.a, new_slot);
            break :blk new_slot;
        };
        return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .var_ref,
            .payload = slot,
            .span = span,
        });
    }
    if (ctx.allow_unknown_var_literal) {
        if (span.start <= span.end and span.end <= ast.source.len) {
            const raw = std.mem.trim(u8, ast.source[span.start..span.end], " \t\r\n");
            if (raw.len != 0) {
                const id = try ctx.pool.intern(raw);
                return try appendExpr(ctx.prog, ctx.a, .{
                    .kind = .literal_string,
                    .payload = packLiteralStringPayload(id, false, false),
                    .span = span,
                });
            }
        }
        const name = ctx.pool.get(name_id);
        const text = try ctx.a.print("${s}", .{name});
        defer ctx.a.free(text);
        const id = try ctx.pool.intern(text);
        return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_string,
            .payload = packLiteralStringPayload(id, false, false),
            .span = span,
        });
    }
    return error.UnknownVar;
}

fn resolveExprNamespacedVar(ast: *const ast_flat.Ast, ctx: *Ctx, n: AstNode, span: Span) ResolveError!ExprIndex {
    if (isPlainCssStylesheetPath(ctx.module_path)) {
        if (span.start <= span.end and span.end <= ast.source.len) {
            return resolveInterpolatedTextExpr(ctx, ast.source[span.start..span.end], span, false);
        }
        return error.SassError;
    }
    const off: ExtraIndex = n.payload;
    const ns_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off)));
    const name_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
    const ns = ctx.pool.get(ns_id);
    const may_not_run = mayNotRun(ctx);
    const binding = lookupUseBindingInContext(ctx, ns) orelse {
        if (may_not_run) return try appendNoNamespaceErrorExpr(ctx, ns, span);
        setNoNamespaceMessage(ns);
        return error.UnknownVar;
    };
    switch (binding) {
        .builtin_module => |module_name| {
            if (resolveBuiltinModuleVariableNumber(module_name, ctx.pool.get(name_id))) |num| {
                return try appendNumberLiteral(ctx.prog, ctx.a, num, .none, span);
            }
            if (may_not_run) return try appendRuntimeErrorExpr(ctx, "Undefined variable.", span);
            return error.UnknownVar;
        },
        .user_module => |mid| {
            const ldr = try requireModuleLoader(ctx);
            const ex = try requireModuleExports(ldr, mid);
            if (lookupVoidFlagInsensitive(&ex.ambiguous_vars, ctx.pool.get(name_id))) {
                if (may_not_run) return try appendSassErrorExpr(ctx, span);
                return error.SassError;
            }
            const target = lookupExportsVarTarget(ex, ctx.pool.get(name_id)) orelse {
                if (lookupIdentifierIdInsensitive(&ex.builtin_vars, ctx.pool.get(name_id))) |index| {
                    if (resolveBuiltinModuleVariableNumber("math", builtin_mod.math_variable_names[index])) |num| {
                        return try appendNumberLiteral(ctx.prog, ctx.a, num, .none, span);
                    }
                }
                if (may_not_run) return try appendRuntimeErrorExpr(ctx, "Undefined variable.", span);
                return error.UnknownVar;
            };
            const cidx: u32 = @intCast(ctx.prog.cross_var_refs.items.len);
            try ctx.prog.cross_var_refs.append(ctx.a, .{
                .module_id = target.module_id,
                .slot = target.slot,
            });
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .cross_var_ref,
                .payload = cidx,
                .span = span,
            });
        },
    }
}

fn resolveExprUnquotedIdent(ctx: *Ctx, n: AstNode, span: Span) ResolveError!ExprIndex {
    const id: InternId = @fromBackingInt(@intCast(n.payload));
    const text = ctx.pool.get(id);
    if (isCssIfCallText(text)) {
        if (try resolveCssIfSyntaxExpr(ctx, text, span)) |expr_idx| {
            return expr_idx;
        }
    }
    if (try resolveCssIfLeadingComparisonExpr(ctx, text, span)) |expr_idx| {
        return expr_idx;
    }
    if (try resolveCssSpecialCallExprFromSourceText(ctx, text, span)) |expr_idx| {
        return expr_idx;
    }
    if (try resolveCssEqArgFunctionExprFromSourceText(ctx, text, span)) |expr_idx| {
        return expr_idx;
    }
    if (std.mem.indexOf(u8, text, "#{") != null) {
        const in_calculation = ctx.in_calculation_args and !ctx.calc_arg_mode;
        const saved_in_calculation = ctx.in_calculation_args;
        ctx.in_calculation_args = false;
        defer ctx.in_calculation_args = saved_in_calculation;
        const text_e = try resolveInterpolatedTextExpr(ctx, text, span, false);
        if (in_calculation) return try calculationInterpolationText(ctx, text_e, span);
        return text_e;
    }
    if (ctx.in_calculation_args) {
        // A constant written in a calculation is its number.
        if (calculationConstantValue(text)) |value| {
            return try appendNumberLiteral(ctx.prog, ctx.a, value, .none, span);
        }
    }
    if (ctx.calc_arg_mode and
        !(ctx.calc_arg_allow_numberish_ident_literals and isCalcArgNumberishIdentifier(text)))
    {
        const marked_id = try markCalcArgText(ctx, text);
        return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_string,
            .payload = packLiteralStringPayload(marked_id, false, false),
            .span = span,
        });
    }
    return try appendExpr(ctx.prog, ctx.a, .{
        .kind = .literal_string,
        .payload = packLiteralStringPayload(id, false, color_mod.lookupNamedColor(text) != null),
        .span = span,
    });
}

fn resolveExprTextTemplate(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex, span: Span) ResolveError!ExprIndex {
    // Interpolated Sass is not part of a surrounding calculation.
    const saved_in_calculation = ctx.in_calculation_args;
    ctx.in_calculation_args = false;
    defer ctx.in_calculation_args = saved_in_calculation;
    const saved_in_strict_calculation = ctx.in_strict_calculation_args;
    ctx.in_strict_calculation_args = false;
    defer ctx.in_strict_calculation_args = saved_in_strict_calculation;
    const saved_strict_sums = ctx.strict_calculation_sums;
    ctx.strict_calculation_sums = false;
    defer ctx.strict_calculation_sums = saved_strict_sums;
    const text_storage = try astTextNodeRawAlloc(ctx.a, ast, ctx.pool, node);
    defer ctx.a.free(text_storage);
    const text = text_storage;
    if (isCssIfCallText(text)) {
        if (try resolveCssIfSyntaxExpr(ctx, text, span)) |expr_idx| {
            return expr_idx;
        }
    }
    if (try resolveCssIfLeadingComparisonExpr(ctx, text, span)) |expr_idx| {
        return expr_idx;
    }
    if (try resolveCssSpecialCallExprFromSourceText(ctx, text, span)) |expr_idx| {
        return expr_idx;
    }
    if (try resolveCssEqArgFunctionExprFromSourceText(ctx, text, span)) |expr_idx| {
        return expr_idx;
    }
    if (astTextNodeHasInterpolation(ast, node) or std.mem.indexOf(u8, text, "#{") != null) {
        const text_e = try resolveInterpolatedTextExpr(ctx, text, span, false);
        if (saved_in_calculation and !ctx.calc_arg_mode) return try calculationInterpolationText(ctx, text_e, span);
        return text_e;
    }
    if (ctx.in_calculation_args) {
        // A constant written in a calculation is its number.
        if (calculationConstantValue(text)) |value| {
            return try appendNumberLiteral(ctx.prog, ctx.a, value, .none, span);
        }
    }
    if (ctx.calc_arg_mode and
        !(ctx.calc_arg_allow_numberish_ident_literals and isCalcArgNumberishIdentifier(text)))
    {
        const marked_id = try markCalcArgText(ctx, text);
        return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_string,
            .payload = packLiteralStringPayload(marked_id, false, false),
            .span = span,
        });
    }
    const id = try ctx.pool.intern(text);
    return try appendExpr(ctx.prog, ctx.a, .{
        .kind = .literal_string,
        .payload = packLiteralStringPayload(id, false, color_mod.lookupNamedColor(text) != null),
        .span = span,
    });
}

/// Numbers, or calculations, with slashes between them: `1/2/3`.
fn slashRunIsNumbers(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) bool {
    const n = ast.getNode(node);
    if (n.tag == .expr_slash_expr) {
        const off: ExtraIndex = n.payload;
        const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
        const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
        return slashRunIsNumbers(ast, ctx, lhs) and slashRunIsNumbers(ast, ctx, rhs);
    }
    return isLiteralNumberNode(ast, node) or nodeIsCalcFunctionCall(ast, ctx, node) or nodeIsStrictCalculationCall(ast, ctx, node);
}

/// Resolves a value that is bound to a variable, an argument, or a return
/// value.
fn resolveBoundExpr(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) ResolveError!ExprIndex {
    const saved = ctx.slash_bound;
    defer ctx.slash_bound = saved;
    ctx.slash_bound = ast.getNode(node).tag == .expr_slash_expr;
    return resolveExpr(ast, ctx, node);
}

fn resolveExprSlashExpr(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex, n: AstNode, span: Span) ResolveError!ExprIndex {
    // A division may warn when it runs, before a later error.
    ctx.has_runtime_diagnostics = true;
    const off: ExtraIndex = n.payload;
    const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
    const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
    if (ctx.calc_arg_mode and
        (calcArgCompositeNeedsRuntimeInterpolation(ast, lhs) or calcArgCompositeNeedsRuntimeInterpolation(ast, rhs)))
    {
        return try resolveCalcArgBinaryInterp(ast, ctx, lhs, rhs, " / ", span);
    }
    // An operand of another operator divides, and warns that it does.
    const operand_of_operator = ctx.slash_operand and !ctx.calc_arg_mode and !ctx.in_calculation_args;
    const bound = ctx.slash_bound and !ctx.calc_arg_mode and !ctx.in_calculation_args;
    ctx.slash_operand = false;
    ctx.slash_bound = false;
    // Resolving the operands can change the count.
    const outside_parens = if (ctx.slash_sim) |sim| !sim.divides(lhs) else ctx.slash_paren_depth == 0;
    const li = try resolveExpr(ast, ctx, lhs);
    const ri = try resolveExpr(ast, ctx, rhs);
    if (operand_of_operator and slashRunIsNumbers(ast, ctx, node)) {
        const bidx: u32 = @intCast(ctx.prog.binary_exprs.items.len);
        try ctx.prog.binary_exprs.append(ctx.a, .{ .lhs = li, .rhs = ri, .op = .div, .in_calculation = false });
        return try appendExpr(ctx.prog, ctx.a, .{ .kind = .binary, .payload = bidx, .span = span });
    }
    if (bound and slashRunIsNumbers(ast, ctx, node)) {
        const bidx: u32 = @intCast(ctx.prog.binary_exprs.items.len);
        try ctx.prog.binary_exprs.append(ctx.a, .{ .lhs = li, .rhs = ri, .op = .div, .in_calculation = false, .slash_bound = true });
        return try appendExpr(ctx.prog, ctx.a, .{ .kind = .binary, .payload = bidx, .span = span });
    }
    // A slash the official CLI reads inside parentheses is a division:
    // an element of `(1/2, 3/4)`, a value of a map.
    if (!ctx.calc_arg_mode and !ctx.in_calculation_args) {
        if (ctx.slash_sim) |sim| {
            if (sim.divides(node)) {
                const bidx: u32 = @intCast(ctx.prog.binary_exprs.items.len);
                try ctx.prog.binary_exprs.append(ctx.a, .{ .lhs = li, .rhs = ri, .op = .div, .in_calculation = false });
                return try appendExpr(ctx.prog, ctx.a, .{ .kind = .binary, .payload = bidx, .span = span });
            }
        }
    }
    const lhs_calc_like = nodeIsCalcFunctionCall(ast, ctx, lhs);
    const rhs_calc_like = nodeIsCalcFunctionCall(ast, ctx, rhs);

    // Outside a calculation, calc() beside a slash is an operand as a
    // written number is: `calc(1)/2` stays `1/2` until it is used as a number.
    const calc_operands = !ctx.in_calculation_args;
    // Another calculation beside calc() is an operand as well.
    const lhs_lit_number = isLiteralNumberNode(ast, lhs) or (calc_operands and
        (lhs_calc_like or nodeIsStrictCalculationCall(ast, ctx, lhs)));
    const rhs_lit_number = isLiteralNumberNode(ast, rhs) or (calc_operands and
        (rhs_calc_like or nodeIsStrictCalculationCall(ast, ctx, rhs)));
    if (lhs_lit_number and rhs_lit_number) {
        var elems = [_]ExprIndex{ li, ri };
        return try appendListExprFromElems(ctx, elems[0..], .slash, false, false, true, span);
    }

    if (ctx.in_declaration_value and
        (nodeIsSlashLiteralOperand(ast, lhs) or
            nodeIsSlashLiteralOperand(ast, rhs)))
    {
        var elems = [_]ExprIndex{ li, ri };
        return try appendListExprFromElems(ctx, elems[0..], .slash, false, false, false, span);
    }

    if (unquoteCalcLiteralTextId(ast, ctx.pool, lhs) != null or
        unquoteCalcLiteralTextId(ast, ctx.pool, rhs) != null)
    {
        var elems = [_]ExprIndex{ li, ri };
        return try appendListExprFromElems(ctx, elems[0..], .slash, false, false, false, span);
    }

    if (rhs_lit_number and isSlashListExpr(ctx.prog, li)) {
        const lex = ctx.prog.exprs.items[li];
        const ll = ctx.prog.list_exprs.items[lex.payload];
        const existing = ctx.prog.list_elems.items[ll.elem_start .. ll.elem_start + ll.elem_count];
        var elems: std.ArrayListUnmanaged(ExprIndex) = .empty;
        defer elems.deinit(ctx.a);
        try elems.ensureTotalCapacity(ctx.a, existing.len + 1);
        try elems.appendSlice(ctx.a, existing);
        try elems.append(ctx.a, ri);
        return try appendListExprFromElems(ctx, elems.items, .slash, ll.bracketed, false, ll.slash_coercible, span);
    }

    if (calc_operands and isSlashListExpr(ctx.prog, li) and nodeIsStrictCalculationCall(ast, ctx, rhs)) {
        const lex = ctx.prog.exprs.items[li];
        const ll = ctx.prog.list_exprs.items[lex.payload];
        const existing = ctx.prog.list_elems.items[ll.elem_start .. ll.elem_start + ll.elem_count];
        var elems: std.ArrayListUnmanaged(ExprIndex) = .empty;
        defer elems.deinit(ctx.a);
        try elems.ensureTotalCapacity(ctx.a, existing.len + 1);
        try elems.appendSlice(ctx.a, existing);
        try elems.append(ctx.a, ri);
        return try appendListExprFromElems(ctx, elems.items, .slash, ll.bracketed, false, ll.slash_coercible, span);
    }

    // A variable of another module resolves to such a list as well; the
    // numbers have to be written here.
    // A run that is kept as a list without being numbers
    // (`calc(#{$x})/2`) is written here as well.
    const lhs_written_slash = outside_parens and isSlashListExpr(ctx.prog, li) and
        ((nodeIsLiteralNumberSlashRun(ast, ctx, lhs) and ctx.prog.list_exprs.items[ctx.prog.exprs.items[li].payload].slash_coercible) or
            (ast.getNode(lhs).tag == .expr_slash_expr and !ctx.prog.list_exprs.items[ctx.prog.exprs.items[li].payload].slash_coercible));
    const bidx: u32 = @intCast(ctx.prog.binary_exprs.items.len);
    try ctx.prog.binary_exprs.append(ctx.a, .{ .lhs = li, .rhs = ri, .op = .div, .lhs_written_slash = lhs_written_slash, .in_calculation = ctx.in_calculation_args });
    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .binary, .payload = bidx, .span = span });
}

fn resolveExprParen(ast: *const ast_flat.Ast, ctx: *Ctx, n: AstNode, span: Span) ResolveError!ExprIndex {
    const inner: NodeIndex = @fromBackingInt(@intCast(n.payload));
    const inner_node = ast.getNode(inner);
    const saved_slash_paren_depth = ctx.slash_paren_depth;
    ctx.slash_paren_depth = saved_slash_paren_depth + 1;
    defer ctx.slash_paren_depth = saved_slash_paren_depth;
    if (ctx.calc_arg_mode and (inner_node.tag == .expr_variable or inner_node.tag == .expr_namespaced_var)) {
        const inner_e = try resolveExpr(ast, ctx, inner);
        const open_id = try markCalcArgText(ctx, "(");
        const close_id = try markCalcArgText(ctx, ")");
        const open_e = try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_string,
            .payload = packLiteralStringPayload(open_id, false, false),
            .span = span,
        });
        const close_e = try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_string,
            .payload = packLiteralStringPayload(close_id, false, false),
            .span = span,
        });
        const parts = [_]ExprIndex{ open_e, inner_e, close_e };
        return try appendInterpExprResolved(ctx, &parts, span, false);
    }
    if (ctx.calc_arg_mode and calcArgNodeNeedsRuntimeInterpolation(ast, inner)) {
        const inner_e = try resolveExpr(ast, ctx, inner);
        const open_id = try ctx.pool.intern("(");
        const close_id = try ctx.pool.intern(")");
        const open_e = try appendStringLiteralExpr(ctx.prog, ctx.a, open_id, span);
        const close_e = try appendStringLiteralExpr(ctx.prog, ctx.a, close_id, span);
        const parts = [_]ExprIndex{ open_e, inner_e, close_e };
        return try appendInterpExprResolved(ctx, &parts, span, false);
    }
    // Space-separated values that are not all numbers keep their
    // parentheses, whatever their values are.
    if (ctx.calc_arg_mode and inner_node.tag == .expr_space_list and spaceListHasNonNumber(ast, inner_node)) {
        return try appendUnaryResolvedExpr(ctx, try resolveExpr(ast, ctx, inner), .calc_paren, span);
    }
    if (ctx.calc_arg_mode and shouldPreserveCalcParensNode(ast, ctx, inner) and span.start <= span.end and span.end <= ast.source.len) {
        const raw_paren = std.mem.trim(u8, ast.source[span.start..span.end], " \t\r\n");
        if (raw_paren.len != 0) {
            const marked_id = try markCalcArgText(ctx, raw_paren);
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .literal_string,
                .payload = packLiteralStringPayload(marked_id, false, false),
                .span = span,
            });
        }
    }
    // Parentheses force slash-as-division semantics for the
    // immediately wrapped `/` expression (sass-spec
    // values/numbers/divide/slash_free/value.hrx::parentheses).
    // Short-circuit `expr_slash_expr` to a binary `div` so `(1/2)`
    // yields `0.5` rather than a slash list.
    if (inner_node.tag == .expr_slash_expr) {
        const off: ExtraIndex = inner_node.payload;
        const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
        const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
        const li = try resolveExpr(ast, ctx, lhs);
        const ri = try resolveExpr(ast, ctx, rhs);
        const bidx: u32 = @intCast(ctx.prog.binary_exprs.items.len);
        try ctx.prog.binary_exprs.append(ctx.a, .{ .lhs = li, .rhs = ri, .op = .div, .in_calculation = ctx.in_calculation_args });
        // Spanned as written inside the parentheses, as diagnostics show it.
        const inner_span = Span{ .start = inner_node.span_start, .end = inner_node.span_end };
        return try appendExpr(ctx.prog, ctx.a, .{ .kind = .binary, .payload = bidx, .span = inner_span });
    }
    if (ctx.in_calculation_args and !ctx.calc_arg_mode) {
        return try appendUnaryResolvedExpr(ctx, try resolveExpr(ast, ctx, inner), .calc_paren, span);
    }
    return resolveExpr(ast, ctx, inner);
}

/// `text`, which an interpolation in a calculation gave, as text the
/// arithmetic takes as it is: no number, whatever it reads as.
fn calculationInterpolationText(ctx: *Ctx, text: ExprIndex, span: Span) ResolveError!ExprIndex {
    const open_e = try appendStringLiteralExpr(ctx.prog, ctx.a, try ctx.pool.intern(calc_interp_preserve_start), span);
    const close_e = try appendStringLiteralExpr(ctx.prog, ctx.a, try ctx.pool.intern(calc_interp_preserve_end), span);
    const parts = [_]ExprIndex{ open_e, text, close_e };
    return try appendInterpExprResolved(ctx, &parts, span, false);
}

fn resolveExprStringInterp(ast: *const ast_flat.Ast, ctx: *Ctx, n: AstNode, span: Span) ResolveError!ExprIndex {
    // Interpolated Sass is not part of a surrounding calculation.
    const saved_in_calculation = ctx.in_calculation_args;
    ctx.in_calculation_args = false;
    defer ctx.in_calculation_args = saved_in_calculation;
    const saved_in_strict_calculation = ctx.in_strict_calculation_args;
    ctx.in_strict_calculation_args = false;
    defer ctx.in_strict_calculation_args = saved_in_strict_calculation;
    const saved_strict_sums = ctx.strict_calculation_sums;
    ctx.strict_calculation_sums = false;
    defer ctx.strict_calculation_sums = saved_strict_sums;
    const off: ExtraIndex = n.payload;
    const quoted = (n.flags & 1) != 0;
    const part_count = ast.getExtraU32(off);
    var p: ExtraIndex = off + 1;
    var has_interpolated_part = false;
    {
        var scan_i: u32 = 0;
        var scan_p: ExtraIndex = off + 1;
        while (scan_i < part_count) : (scan_i += 1) {
            if (ast.getExtraU32(scan_p) != 0) {
                has_interpolated_part = true;
                break;
            }
            scan_p += 2;
        }
    }
    var resolved_parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer resolved_parts.deinit(ctx.a);

    // Preserve quoted-string interpolation semantics without injecting
    // literal quote characters into the string payload itself.
    //
    // Interp lowering currently compiles as chained `add` operations.
    // Seeding with an empty quoted string makes the final concatenated
    // value quoted while keeping textual content unchanged.
    if (quoted) {
        const empty_id = try ctx.pool.intern("");
        const seed = try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_string,
            .payload = packLiteralStringPayload(empty_id, true, false),
            .span = span,
        });
        try resolved_parts.append(ctx.a, seed);
    }
    var i: u32 = 0;
    while (i < part_count) : (i += 1) {
        const kind = ast.getExtraU32(p);
        const val = ast.getExtraU32(p + 1);
        p += 2;
        if (kind == 0) {
            const id: InternId = @fromBackingInt(@intCast(val));
            const lit_text = ctx.pool.get(id);
            if (quoted and has_interpolated_part) {
                try appendLiteralExprPartWithQuote(ctx, &resolved_parts, lit_text, span, true);
            } else {
                try appendTextExprParts(ctx, &resolved_parts, lit_text, span, false);
            }
        } else {
            const inode: NodeIndex = @fromBackingInt(@intCast(val));
            const e = try resolveExpr(ast, ctx, inode);
            try resolved_parts.append(ctx.a, e);
        }
    }
    const text_e = try appendInterpExprResolved(ctx, resolved_parts.items, span, quoted);
    if (!quoted and has_interpolated_part and saved_in_calculation and !ctx.calc_arg_mode) {
        return try calculationInterpolationText(ctx, text_e, span);
    }
    return text_e;
}

fn resolveExprFuncCall(ast: *const ast_flat.Ast, ctx: *Ctx, n: AstNode, span: Span) ResolveError!ExprIndex {
    if (isPlainCssStylesheetPath(ctx.module_path)) {
        if (span.start <= span.end and span.end <= ast.source.len) {
            return resolveInterpolatedTextExpr(ctx, ast.source[span.start..span.end], span, false);
        }
        return error.SassError;
    }
    const off: ExtraIndex = n.payload;
    var name_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off)));
    const ns_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
    const arg_count = ast.getExtraU32(off + 2);
    const raw_name_is_interpolated = ns_id == .none and blk: {
        const raw_name = ctx.pool.get(name_id);
        break :blk std.mem.indexOf(u8, raw_name, "#{") != null;
    };
    if (ns_id == .none) {
        const raw_name = ctx.pool.get(name_id);
        if (std.mem.indexOf(u8, raw_name, "#{") != null) {
            // Canonicalize the literal text first: once the interpolation is
            // evaluated, an escape could swallow the text it produced.
            const canonical_name = try css_utils.canonicalizeSassIdentifierOutsideInterpolation(ctx.a, raw_name);
            defer if (canonical_name.ptr != raw_name.ptr) ctx.a.free(canonical_name);
            if (canonical_name.ptr != raw_name.ptr) name_id = try ctx.pool.intern(canonical_name);
            const name_expr = try resolveInterpolatedTextExpr(ctx, ctx.pool.get(name_id), span, false);
            if (try tryFoldLiteralStringExpr(ctx, name_expr)) |folded_name_id| {
                name_id = folded_name_id;
            }
        }
    }
    const raw_name_for_if = ctx.pool.get(name_id);
    const unescaped_name = try css_utils.unescapeSassIdentifier(ctx.a, raw_name_for_if);
    defer if (unescaped_name.ptr != raw_name_for_if.ptr) ctx.a.free(unescaped_name);
    // A calculation is one however its name is written (`CALC()`,
    // `Min()`), and is checked as one; a function is looked up by the
    // name as written.
    const name_slice = if (ns_id == .none) canonicalCalculationFunctionName(unescaped_name) orelse unescaped_name else unescaped_name;
    const lookup_name = unescaped_name;
    // Top-level code runs in order: a local function is no binding until
    // its declaration has run.
    const local_function_declared = ns_id == .none and (try declaredCallable(ctx, .function, lookup_name) != null or
        (ctx.in_callable and (lookupIdentifierIdInsensitive(&ctx.prog.function_names, lookup_name) != null or
            (canonicalCalculationFunctionName(lookup_name) != null and try ctx.blockDeclaresFunction(lookup_name)))));
    const has_custom_function_binding = ns_id == .none and
        (local_function_declared or ctx.lookupStarFunction(lookup_name) != null);
    // A module's function brought in by `@use ... as *` is no calculation.
    const is_calculation_call = ns_id == .none and !has_custom_function_binding and !raw_name_is_interpolated and
        lookupIdentifierIdInsensitive(&ctx.star_builtin_fns, lookup_name) == null;

    // The values a calculation is given are checked when they are known;
    // min(), max(), round(), and abs() are calculations unless their
    // arguments are not.
    const calc_values_checked = ns_id == .none and !has_custom_function_binding and !raw_name_is_interpolated and
        (isStrictCalculationFunctionName(name_slice) or (isCssCalculationFunctionName(name_slice) and
            !calculationArgsHaveIssue(ast, ctx, off, arg_count)));
    // A calculation whose var() or interpolation may make up the arguments
    // it lacks is left to the browser.
    const calc_passthrough = is_calculation_call and isStrictCalculationFunctionName(name_slice) and arg_count > 0 and
        arg_count < calculationArity(name_slice).min and calculationArgsMayExpand(ast, off, arg_count);
    // What is no calculation fails when it is evaluated, as in the
    // official CLI: not in a function that is never called.
    var arity_buf: [128]u8 = undefined;
    if (is_calculation_call) {
        if (calculationCallProblem(ast, ctx, name_slice, off, arg_count, &arity_buf, span)) |p| return try appendRuntimeErrorExpr(ctx, p.msg, p.span);
    }
    // Until the declaration further on that gives the name to a function has
    // run, the call is a calculation all the same.
    const waits_for_function = local_function_declared and !raw_name_is_interpolated and
        try declaredCallable(ctx, .function, lookup_name) == null and ctx.lookupStarFunction(lookup_name) == null and
        lookupIdentifierIdInsensitive(&ctx.star_builtin_fns, lookup_name) == null;

    if (ns_id == .none and !has_custom_function_binding and span.start <= span.end and span.end <= ast.source.len and identifierEq(name_slice, "calc")) {
        const raw_calc_call = ast.source[span.start..span.end];
        if (std.mem.indexOfScalar(u8, raw_calc_call, '$') == null) {
            validateRawCalcCallSyntax(ctx, raw_calc_call) catch |err| switch (err) {
                error.SassError => {
                    // An error it can name fails when the calculation runs.
                    const msg = error_format.currentContextMessage() orelse return err;
                    const msg_id = try ctx.pool.intern(msg);
                    error_format.clearContextMessage();
                    // Where in the call the error is, when it is known.
                    const at = error_format.error_state.last_error_ctx;
                    const error_span: Span = if (at.has_value and at.span_start >= span.start and at.span_end <= span.end and at.span_end > at.span_start)
                        .{ .start = at.span_start, .end = at.span_end }
                    else
                        span;
                    error_format.error_state.last_error_ctx.has_value = false;
                    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .sass_error, .payload = @backingInt(msg_id), .span = error_span });
                },
                else => return err,
            };
        }
    }

    if (ctx.calc_arg_mode and ns_id == .none and
        (identifierEq(name_slice, "var") or identifierEq(name_slice, "env")) and
        span.start <= span.end and span.end <= ast.source.len)
    {
        const raw_call = std.mem.trim(u8, ast.source[span.start..span.end], " \t\r\n");
        if (std.mem.indexOf(u8, raw_call, "#{") == null) {
            const marked_id = try markCalcArgText(ctx, raw_call);
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .literal_string,
                .payload = packLiteralStringPayload(marked_id, false, false),
                .span = span,
            });
        }
    }

    if (ns_id == .none and std.ascii.eqlIgnoreCase(raw_name_for_if, "if")) {
        if (span.start <= span.end and span.end <= ast.source.len) {
            if (try resolveCssIfSyntaxExpr(ctx, ast.source[span.start..span.end], span)) |expr_idx| {
                return expr_idx;
            }
        }
        // Non-CSS `if(...)` keeps flowing into the normal builtin
        // resolution below so arity validation happens on the same
        // resolved-expression path as ordinary function calls.
    }

    if (ns_id == .none and isDoubleDashIdentifier(name_slice)) {
        if (span.start <= span.end and span.end <= ast.source.len) {
            return resolveInterpolatedTextExpr(ctx, ast.source[span.start..span.end], span, false);
        }
        return error.SassError;
    }
    // `url(a b)` and `url("a" b)` are calls with arguments: they are
    // evaluated as any CSS function is, under the name they are written with.
    const url_with_arguments = ns_id == .none and !has_custom_function_binding and
        cssIdentEquals(name_slice, "url") and span.start <= span.end and span.end <= ast.source.len and blk: {
        const call_text = ast.source[span.start..span.end];
        const open = std.mem.findScalar(u8, call_text, '(') orelse break :blk false;
        break :blk lexer_mod.urlArgumentsAreWords(call_text, open + 1);
    };
    if (!url_with_arguments and ns_id == .none and !has_custom_function_binding and span.start <= span.end and span.end <= ast.source.len) {
        if (try resolveCssSpecialCallExprFromSourceText(ctx, ast.source[span.start..span.end], span)) |expr_idx| {
            return expr_idx;
        }
    }
    if (!url_with_arguments and ns_id == .none and !has_custom_function_binding and isCssSpecialPassthroughFunction(name_slice)) {
        // `URL("x")` is a call too, and keeps the name it is written with.
        const written_name: ?[]const u8 = if (cssIdentEquals(name_slice, "url") and span.start <= span.end and span.end <= ast.source.len) blk: {
            const call_text = std.mem.trim(u8, ast.source[span.start..span.end], " \t\r\n");
            const open = std.mem.findScalar(u8, call_text, '(') orelse break :blk null;
            if (call_text[call_text.len - 1] != ')') break :blk null;
            if (!cssIdentEquals(call_text[0..open], "url")) break :blk null;
            break :blk if (urlArgumentsArePlainCall(call_text[open + 1 .. call_text.len - 1])) call_text[0..open] else null;
        } else null;
        const canonical_name = if (written_name) |written|
            try ctx.a.dupe(u8, written)
        else
            try canonicalizeCssSpecialFunctionName(ctx.a, name_slice);
        defer ctx.a.free(canonical_name);
        return resolveCssSpecialOpaqueCallExpr(ctx, span, canonical_name);
    }
    const is_vendor_calc_special = if (ns_id == .none) blk: {
        if (cssSpecialBaseName(name_slice)) |base| {
            break :blk cssIdentEquals(base, "calc");
        }
        break :blk false;
    } else false;
    // The arguments of a calculation with a vendor prefix are text; those
    // of `calc()` itself are expressions, whose variables are to exist.
    const unknown_var_is_text = is_vendor_calc_special and !std.ascii.eqlIgnoreCase(name_slice, "calc");
    const is_calc_size_call = ns_id == .none and cssIdentEquals(name_slice, "calc-size");
    // min(), max(), round(), and abs() whose arguments are no calculation
    // (a rest argument, a keyword, `%`, a quoted string) are the Sass
    // functions, and their arguments are ordinary expressions.
    const args_are_no_calculation = ns_id == .none and !has_custom_function_binding and
        isCssCalculationFunctionName(name_slice) and !isStrictCalculationFunctionName(name_slice) and
        calculationArgsHaveIssue(ast, ctx, off, arg_count);
    const is_css_math_legacy_call = is_calculation_call and
        !args_are_no_calculation and
        isCssMathLegacyCalcFunctionName(name_slice);
    // Their arguments are a calculation's arithmetic; only one that is
    // several values with spaces between is kept as its text
    // (`min(a -b)`).
    const whole_call_calc_arg_mode = unknown_var_is_text or is_calc_size_call;
    // The arguments of a CSS calculation function are a calculation's,
    // where `/` divides without a deprecation; those of any other call are
    // not, even inside one.
    const args_in_calculation = ns_id == .none and !has_custom_function_binding and
        (whole_call_calc_arg_mode or (is_calculation_call and !args_are_no_calculation and isCssCalculationFunctionName(name_slice)));
    const calc_arg_allow_numberish_ident_literals = is_css_math_legacy_call and !calculationNameEq(name_slice, "abs");
    const preserve_unquote_calc_first_arg =
        ns_id == .none and (identifierEq(name_slice, "invert") or identifierEq(name_slice, "saturate"));
    // The legacy if() is warned about as it is read, before what its
    // arguments fail with.
    // Calls in the module's own text were warned about as it was parsed.
    const is_legacy_if = ns_id == .none and identifierEq(name_slice, "if");
    var legacy_if_warned = ctx.legacy_if_warned_on_parse and ast == ctx.ast and ctx.sub_source_delta == 0;
    errdefer if (is_legacy_if and !legacy_if_warned) warnLegacyIfFunction(ast, ctx, off, arg_count, span) catch {};
    // A name with interpolation in it is a plain CSS function's.
    const interpolated_name = span.start <= span.end and span.end <= ast.source.len and blk: {
        const call_text = ast.source[span.start..span.end];
        const open = std.mem.indexOfScalar(u8, call_text, '(') orelse break :blk false;
        break :blk std.mem.indexOf(u8, call_text[0..open], "#{") != null;
    };
    const args_bind_values = !args_in_calculation and !whole_call_calc_arg_mode and !interpolated_name and
        (has_custom_function_binding or ns_id != .none or globalBuiltinForCall(name_slice, false) != null or
            identifierEq(name_slice, "if"));
    const allow_unknown_var_for_calc_if = (ctx.calc_arg_mode or ctx.in_calculation_args) and
        ns_id == .none and
        identifierEq(name_slice, "if");

    var arg_buf: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer arg_buf.deinit(ctx.a);
    var arg_name_buf: std.ArrayListUnmanaged(InternId) = .empty;
    defer arg_name_buf.deinit(ctx.a);
    const arg_nodes_start: ExtraIndex = off + 3;
    const arg_names_start: ExtraIndex = arg_nodes_start + arg_count;
    var ai: u32 = 0;
    while (ai < arg_count) : (ai += 1) {
        const an: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + ai)));
        const raw_name: InternId = @fromBackingInt(@intCast(ast.getExtraU32(arg_names_start + ai)));
        const arg_node = ast.getNode(an);
        if (arg_node.tag == .expr_splat) {
            const inner: NodeIndex = @fromBackingInt(@intCast(arg_node.payload));
            const saved_calc_arg_mode = ctx.calc_arg_mode;
            const inherit_calc_arg_mode = saved_calc_arg_mode and args_in_calculation;
            ctx.calc_arg_mode = inherit_calc_arg_mode or whole_call_calc_arg_mode;
            defer ctx.calc_arg_mode = saved_calc_arg_mode;
            const saved_in_calculation = ctx.in_calculation_args;
            ctx.in_calculation_args = args_in_calculation;
            defer ctx.in_calculation_args = saved_in_calculation;
            // A rest argument is checked as the values it expands to are.
            const saved_in_strict_calculation = ctx.in_strict_calculation_args;
            ctx.in_strict_calculation_args = false;
            defer ctx.in_strict_calculation_args = saved_in_strict_calculation;
            const saved_strict_sums = ctx.strict_calculation_sums;
            ctx.strict_calculation_sums = false;
            defer ctx.strict_calculation_sums = saved_strict_sums;
            const saved_calc_arg_allow_numberish = ctx.calc_arg_allow_numberish_ident_literals;
            ctx.calc_arg_allow_numberish_ident_literals =
                saved_calc_arg_allow_numberish or calc_arg_allow_numberish_ident_literals;
            defer ctx.calc_arg_allow_numberish_ident_literals = saved_calc_arg_allow_numberish;
            const saved_in_declaration_value = ctx.in_declaration_value;
            ctx.in_declaration_value = false;
            defer ctx.in_declaration_value = saved_in_declaration_value;
            const saved_slash_paren_depth = ctx.slash_paren_depth;
            ctx.slash_paren_depth = saved_slash_paren_depth + 1;
            defer ctx.slash_paren_depth = saved_slash_paren_depth;
            const saved_allow_unknown_var = ctx.allow_unknown_var_literal;
            ctx.allow_unknown_var_literal = saved_allow_unknown_var or allow_unknown_var_for_calc_if;
            defer ctx.allow_unknown_var_literal = saved_allow_unknown_var;
            const saved_slash_bound = ctx.slash_bound;
            defer ctx.slash_bound = saved_slash_bound;
            // With a rest argument the call is one of a Sass function, even
            // of one that is also a calculation.
            ctx.slash_bound = (args_bind_values or (ns_id == .none and globalBuiltinForCall(name_slice, false) != null)) and
                ast.getNode(inner).tag == .expr_slash_expr;
            const resolved = resolveExpr(ast, ctx, inner) catch |err| {
                if (unknown_var_is_text and err == error.UnknownVar) {
                    const canonical_name = try canonicalizeCssSpecialFunctionName(ctx.a, name_slice);
                    defer ctx.a.free(canonical_name);
                    return resolveCssSpecialOpaqueCallExpr(ctx, span, canonical_name);
                }
                return err;
            };
            try arg_buf.append(ctx.a, resolved);
            try arg_name_buf.append(ctx.a, call_arg_splat_sentinel);
            continue;
        }
        const saved_calc_arg_mode = ctx.calc_arg_mode;
        const inherit_calc_arg_mode = saved_calc_arg_mode and args_in_calculation;
        const calc_arg_mode = whole_call_calc_arg_mode or
            (is_css_math_legacy_call and nodeIsSpaceSeparated(ast, an));
        ctx.calc_arg_mode = inherit_calc_arg_mode or calc_arg_mode;
        defer ctx.calc_arg_mode = saved_calc_arg_mode;
        const saved_in_calculation = ctx.in_calculation_args;
        ctx.in_calculation_args = args_in_calculation;
        defer ctx.in_calculation_args = saved_in_calculation;
        const saved_in_strict_calculation = ctx.in_strict_calculation_args;
        ctx.in_strict_calculation_args = args_in_calculation and calc_values_checked;
        defer ctx.in_strict_calculation_args = saved_in_strict_calculation;
        const saved_strict_sums = ctx.strict_calculation_sums;
        ctx.strict_calculation_sums = args_in_calculation and !isSassFallbackCalculationName(name_slice);
        defer ctx.strict_calculation_sums = saved_strict_sums;
        const saved_fallback_calculation = ctx.fallback_calculation;
        ctx.fallback_calculation = if (args_in_calculation and ns_id == .none) fallbackCalculationId(name_slice) else 0;
        defer ctx.fallback_calculation = saved_fallback_calculation;
        const saved_calc_arg_allow_numberish = ctx.calc_arg_allow_numberish_ident_literals;
        ctx.calc_arg_allow_numberish_ident_literals =
            saved_calc_arg_allow_numberish or calc_arg_allow_numberish_ident_literals;
        defer ctx.calc_arg_allow_numberish_ident_literals = saved_calc_arg_allow_numberish;
        const saved_in_declaration_value = ctx.in_declaration_value;
        ctx.in_declaration_value = false;
        defer ctx.in_declaration_value = saved_in_declaration_value;
        const saved_slash_paren_depth = ctx.slash_paren_depth;
        ctx.slash_paren_depth = saved_slash_paren_depth + 1;
        defer ctx.slash_paren_depth = saved_slash_paren_depth;
        const saved_allow_unknown_var = ctx.allow_unknown_var_literal;
        ctx.allow_unknown_var_literal = saved_allow_unknown_var or allow_unknown_var_for_calc_if;
        defer ctx.allow_unknown_var_literal = saved_allow_unknown_var;
        // A Sass function binds its arguments to its parameters.
        const saved_slash_bound = ctx.slash_bound;
        defer ctx.slash_bound = saved_slash_bound;
        ctx.slash_bound = args_bind_values and arg_node.tag == .expr_slash_expr;
        const saved_in_lazy_branch = ctx.in_lazy_branch;
        defer ctx.in_lazy_branch = saved_in_lazy_branch;
        if (is_legacy_if and ai != 0) ctx.in_lazy_branch = true;
        const resolved = resolveExpr(ast, ctx, an) catch |err| {
            if (unknown_var_is_text and err == error.UnknownVar) {
                const canonical_name = try canonicalizeCssSpecialFunctionName(ctx.a, name_slice);
                defer ctx.a.free(canonical_name);
                return resolveCssSpecialOpaqueCallExpr(ctx, span, canonical_name);
            }
            return err;
        };
        var arg_expr = resolved;
        if (preserve_unquote_calc_first_arg and ai == 0 and raw_name == .none) {
            if (unquoteCalcLiteralTextId(ast, ctx.pool, an)) |calc_text_id| {
                const wrap_node = ast.getNode(an);
                const arg_span = Span{ .start = wrap_node.span_start, .end = wrap_node.span_end };
                arg_expr = try appendExpr(ctx.prog, ctx.a, .{
                    .kind = .literal_string,
                    .payload = packLiteralStringPayload(calc_text_id, true, false),
                    .span = arg_span,
                });
            }
        }
        // Values written side by side are checked once they are known:
        // numbers lack an operator between them.
        if (args_in_calculation and calc_values_checked and !calculationNameEq(name_slice, "calc") and
            raw_name == .none and nodeIsSpaceSeparated(ast, an))
        {
            const wrap_node = ast.getNode(an);
            const arg_span = Span{ .start = wrap_node.span_start, .end = wrap_node.span_end };
            const written = try appendExpr(ctx.prog, ctx.a, .{ .kind = .literal_bool, .payload = 1, .span = arg_span });
            arg_expr = try wrapCalcValueCheckArgs(ctx, &.{ arg_expr, written }, arg_span);
        }
        try arg_buf.append(ctx.a, arg_expr);
        try arg_name_buf.append(ctx.a, raw_name);
    }

    if (raw_name_is_interpolated) {
        var can_lower_to_interpolated_css = true;
        for (arg_name_buf.items) |arg_name| {
            if (arg_name != .none) {
                can_lower_to_interpolated_css = false;
                break;
            }
        }
        if (can_lower_to_interpolated_css) {
            var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
            defer parts.deinit(ctx.a);
            try parts.ensureTotalCapacity(ctx.a, 3 + 2 * arg_buf.items.len);

            // The literal text was canonicalized above.
            parts.appendAssumeCapacity(try resolveInterpolatedTextExpr(ctx, raw_name_for_if, span, false));
            const open_id = try ctx.pool.intern("(");
            parts.appendAssumeCapacity(try appendStringLiteralExpr(ctx.prog, ctx.a, open_id, span));
            for (arg_buf.items, 0..) |arg_expr, idx| {
                if (idx != 0) {
                    const comma_id = try ctx.pool.intern(", ");
                    parts.appendAssumeCapacity(try appendStringLiteralExpr(ctx.prog, ctx.a, comma_id, span));
                }
                parts.appendAssumeCapacity(arg_expr);
            }
            const close_id = try ctx.pool.intern(")");
            parts.appendAssumeCapacity(try appendStringLiteralExpr(ctx.prog, ctx.a, close_id, span));

            return try appendInterpExprResolved(ctx, parts.items, span, false);
        }

        const astart = try appendCallArgsWithNames(ctx.prog, ctx.a, arg_buf.items, arg_name_buf.items);
        const cidx: u32 = @intCast(ctx.prog.call_exprs.items.len);
        try ctx.prog.call_exprs.append(ctx.a, .{
            .callee_module = 0,
            .callee_id = 0,
            .callee_name = name_id,
            .callee_is_css = true,
            .arg_start = astart,
            .arg_count = @intCast(arg_buf.items.len),
        });
        return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .call,
            .payload = cidx,
            .span = span,
        });
    }

    if (ns_id != .none) {
        const ns_str = ctx.pool.get(ns_id);
        const binding = lookupUseBindingInContext(ctx, ns_str) orelse {
            // A private member is reported as such first.
            const private = name_slice.len > 0 and (name_slice[0] == '-' or name_slice[0] == '_');
            if (mayNotRun(ctx)) {
                if (private) return try appendRuntimeErrorExpr(ctx, private_member_message, span);
                return try appendNoNamespaceErrorExpr(ctx, ns_str, span);
            }
            if (private) error_format.setContextMessage(private_member_message) else setNoNamespaceMessage(ns_str);
            return error.UnknownFunctionNsMissing;
        };
        switch (binding) {
            .builtin_module => |mod| {
                const bid = builtin_mod.resolveMember(mod, name_slice) orelse {
                    if (mayNotRun(ctx) or ctx.resolving_callable_default) return try appendRuntimeErrorExpr(ctx, "Undefined function.", span);
                    return error.UnknownFunctionInBuiltinNs;
                };
                try ensureMetaModuleLoadedForIntrospection(ctx, bid, arg_buf.items, arg_name_buf.items);
                try noteMetaLoadTarget(ctx, bid, arg_buf.items, arg_name_buf.items);
                if (try tryFoldMetaBuiltinExists(ctx, bid, arg_buf.items, arg_name_buf.items, span)) |folded| {
                    return folded;
                }
                const astart = try appendCallArgsWithNames(ctx.prog, ctx.a, arg_buf.items, arg_name_buf.items);
                const prebound = try tryResolvePreboundMetaCallable(ctx, bid, astart, @intCast(arg_buf.items.len));
                const bidx: u32 = @intCast(ctx.prog.builtin_calls.items.len);
                try ctx.prog.builtin_calls.append(ctx.a, .{
                    .builtin_id = bid,
                    .arg_start = astart,
                    .arg_count = @intCast(arg_buf.items.len),
                    .span_start = span.start,
                    .span_end = span.end,
                    .local_slot_hint = resolveBuiltinLocalSlotHint(ctx, bid, astart, @intCast(arg_buf.items.len)),
                    .prebound_kind = prebound.kind,
                    .prebound_module = prebound.module_id,
                    .prebound_id = prebound.id,
                    .prebound_accepts_content = prebound.accepts_content,
                    .prebound_capture_callers_locals = prebound.captures_callers_locals,
                    .prebound_name = prebound.name,
                });
                const expr = try appendExpr(ctx.prog, ctx.a, .{ .kind = .builtin_call, .payload = bidx, .span = span });
                try noteLateMetaLookup(ctx, expr, bid, arg_buf.items, arg_name_buf.items);
                return expr;
            },
            .user_module => |mid| {
                const user_fn_cache_key = packUserFunctionLookupCacheKey(mid, name_id);
                if (ctx.user_function_lookup_cache.get(user_fn_cache_key)) |target| {
                    const astart = try appendCallArgsWithNames(ctx.prog, ctx.a, arg_buf.items, arg_name_buf.items);
                    const cidx: u32 = @intCast(ctx.prog.call_exprs.items.len);
                    try ctx.prog.call_exprs.append(ctx.a, .{
                        .callee_module = target.module_id,
                        .callee_id = target.id,
                        .arg_start = astart,
                        .arg_count = @intCast(arg_buf.items.len),
                    });
                    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .call, .payload = cidx, .span = span });
                }
                const ldr = try requireModuleLoader(ctx);
                const ex = try requireModuleExports(ldr, mid);
                if (lookupVoidFlagInsensitive(&ex.ambiguous_functions, name_slice)) return error.SassError;
                if (lookupIdentifierIdInsensitive(&ex.builtin_functions, name_slice)) |bid| {
                    try ensureMetaModuleLoadedForIntrospection(ctx, bid, arg_buf.items, arg_name_buf.items);
                    try noteMetaLoadTarget(ctx, bid, arg_buf.items, arg_name_buf.items);
                    if (try tryFoldMetaBuiltinExists(ctx, bid, arg_buf.items, arg_name_buf.items, span)) |folded| {
                        return folded;
                    }
                    const astart = try appendCallArgsWithNames(ctx.prog, ctx.a, arg_buf.items, arg_name_buf.items);
                    const prebound = try tryResolvePreboundMetaCallable(ctx, bid, astart, @intCast(arg_buf.items.len));
                    const bidx: u32 = @intCast(ctx.prog.builtin_calls.items.len);
                    try ctx.prog.builtin_calls.append(ctx.a, .{
                        .builtin_id = bid,
                        .arg_start = astart,
                        .arg_count = @intCast(arg_buf.items.len),
                        .span_start = span.start,
                        .span_end = span.end,
                        .local_slot_hint = resolveBuiltinLocalSlotHint(ctx, bid, astart, @intCast(arg_buf.items.len)),
                        .prebound_kind = prebound.kind,
                        .prebound_module = prebound.module_id,
                        .prebound_id = prebound.id,
                        .prebound_accepts_content = prebound.accepts_content,
                        .prebound_capture_callers_locals = prebound.captures_callers_locals,
                        .prebound_name = prebound.name,
                    });
                    const expr = try appendExpr(ctx.prog, ctx.a, .{ .kind = .builtin_call, .payload = bidx, .span = span });
                    try noteLateMetaLookup(ctx, expr, bid, arg_buf.items, arg_name_buf.items);
                    return expr;
                }
                const target = lookupExportsFunctionTarget(ex, name_slice) orelse {
                    if (mayNotRun(ctx) or ctx.resolving_callable_default) return try appendRuntimeErrorExpr(ctx, "Undefined function.", span);
                    return error.UnknownFunctionInUserNs;
                };
                try ctx.user_function_lookup_cache.put(ctx.a, user_fn_cache_key, target);
                const astart = try appendCallArgsWithNames(ctx.prog, ctx.a, arg_buf.items, arg_name_buf.items);
                const cidx: u32 = @intCast(ctx.prog.call_exprs.items.len);
                try ctx.prog.call_exprs.append(ctx.a, .{
                    .callee_module = target.module_id,
                    .callee_id = target.id,
                    .arg_start = astart,
                    .arg_count = @intCast(arg_buf.items.len),
                });
                return try appendExpr(ctx.prog, ctx.a, .{ .kind = .call, .payload = cidx, .span = span });
            },
        }
    }
    if (is_legacy_if) {
        if (!legacy_if_warned) {
            legacy_if_warned = true;
            try warnLegacyIfFunction(ast, ctx, off, arg_count, span);
        }
        return resolveLegacyIfBuiltinExpr(ctx, arg_buf.items, arg_name_buf.items, span) catch |err| {
            // In a callable, arguments that do not fit fail when it runs.
            const msg = error_format.currentContextMessage() orelse return err;
            if (err != error.SassError or !ctx.in_callable or !isLegacyIfMissingMessage(msg)) return err;
            const msg_id = try ctx.pool.intern(msg);
            error_format.clearContextMessage();
            error_format.clearSecondarySpan();
            return try appendExpr(ctx.prog, ctx.a, .{ .kind = .sass_error, .payload = @backingInt(msg_id), .span = span });
        };
    }
    // Code runs in order: until a declaration runs, the call is to whatever
    // else has that name, or plain CSS.
    const declared = try declaredCallable(ctx, .function, lookup_name);
    // A global a local declaration further on replaces does not warn.
    const replaced_later = declared == null and lookupIdentifierIdInsensitive(&ctx.prog.function_names, lookup_name) != null;
    const astart = try appendCallArgsWithNames(ctx.prog, ctx.a, arg_buf.items, arg_name_buf.items);
    const call_expr: ExprIndex = fb: {
        if (declared) |target| {
            const cidx: u32 = @intCast(ctx.prog.call_exprs.items.len);
            try ctx.prog.call_exprs.append(ctx.a, .{
                .callee_module = local_module_id_sentinel,
                .callee_id = target.id,
                .callee_name = name_id,
                .callee_capture_callers_locals = functionCapturesCallersLocalsById(ctx, target.id),
                .arg_start = astart,
                .arg_count = @intCast(arg_buf.items.len),
            });
            break :fb try appendExpr(ctx.prog, ctx.a, .{ .kind = .call, .payload = cidx, .span = span });
        }
        if (lookupVoidFlagInsensitive(&ctx.ambiguous_star_functions, lookup_name)) {
            error_format.setContextMessage(ambiguous_star_function_message);
            return error.SassError;
        }
        if (ctx.lookupStarFunction(lookup_name)) |target| {
            const cidx: u32 = @intCast(ctx.prog.call_exprs.items.len);
            try ctx.prog.call_exprs.append(ctx.a, .{
                .callee_module = target.module_id,
                .callee_id = target.id,
                .arg_start = astart,
                .arg_count = @intCast(arg_buf.items.len),
            });
            break :fb try appendExpr(ctx.prog, ctx.a, .{ .kind = .call, .payload = cidx, .span = span });
        }
        if (lookupIdentifierIdInsensitive(&ctx.star_builtin_fns, lookup_name)) |bid| {
            const bidx: u32 = @intCast(ctx.prog.builtin_calls.items.len);
            const prebound = try tryResolvePreboundMetaCallable(ctx, bid, astart, @intCast(arg_buf.items.len));
            try ctx.prog.builtin_calls.append(ctx.a, .{
                .builtin_id = bid,
                .arg_start = astart,
                .arg_count = @intCast(arg_buf.items.len),
                .span_start = span.start,
                .span_end = span.end,
                .local_slot_hint = resolveBuiltinLocalSlotHint(ctx, bid, astart, @intCast(arg_buf.items.len)),
                .prebound_kind = prebound.kind,
                .prebound_module = prebound.module_id,
                .prebound_id = prebound.id,
                .prebound_accepts_content = prebound.accepts_content,
                .prebound_capture_callers_locals = prebound.captures_callers_locals,
                .prebound_name = prebound.name,
            });
            const expr = try appendExpr(ctx.prog, ctx.a, .{
                .kind = .builtin_call,
                .payload = bidx,
                .span = span,
            });
            try noteLateMetaLookup(ctx, expr, bid, arg_buf.items, arg_name_buf.items);
            break :fb expr;
        } else {
            // min(), max(), round(), and abs() are the Sass functions when their
            // arguments are no calculation; they warn as such.
            const sass_fallback = (is_calculation_call or waits_for_function) and isCssCalculationFunctionName(name_slice) and
                !isStrictCalculationFunctionName(name_slice) and calculationArgsHaveIssue(ast, ctx, off, arg_count);
            // The Sass functions are named in lower case: in any other case
            // the call is a plain CSS function.
            const not_the_sass_function = sass_fallback and !std.mem.eql(u8, unescaped_name, name_slice);
            if (if (calc_passthrough or not_the_sass_function) null else globalBuiltinForCall(name_slice, sass_fallback)) |bid| {
                if (try tryFoldMetaBuiltinExists(ctx, bid, arg_buf.items, arg_name_buf.items, span)) |folded| {
                    // The global name still warns when the call runs.
                    const fstart = try appendCallArgsWithNames(ctx.prog, ctx.a, &.{folded}, &.{.none});
                    const fidx: u32 = @intCast(ctx.prog.builtin_calls.items.len);
                    try ctx.prog.builtin_calls.append(ctx.a, .{
                        .builtin_id = builtin_mod.known_value_id,
                        .arg_start = fstart,
                        .arg_count = 1,
                        .span_start = span.start,
                        .span_end = span.end,
                        .global_name = try ctx.pool.intern(name_slice),
                    });
                    break :fb try appendExpr(ctx.prog, ctx.a, .{ .kind = .builtin_call, .payload = fidx, .span = span });
                }
                try noteMetaLoadTarget(ctx, bid, arg_buf.items, arg_name_buf.items);
                const bidx: u32 = @intCast(ctx.prog.builtin_calls.items.len);
                const prebound = try tryResolvePreboundMetaCallable(ctx, bid, astart, @intCast(arg_buf.items.len));
                try ctx.prog.builtin_calls.append(ctx.a, .{
                    .builtin_id = bid,
                    .arg_start = astart,
                    .arg_count = @intCast(arg_buf.items.len),
                    .span_start = span.start,
                    .span_end = span.end,
                    .local_slot_hint = resolveBuiltinLocalSlotHint(ctx, bid, astart, @intCast(arg_buf.items.len)),
                    .prebound_kind = prebound.kind,
                    .prebound_module = prebound.module_id,
                    .prebound_id = prebound.id,
                    .prebound_accepts_content = prebound.accepts_content,
                    .prebound_capture_callers_locals = prebound.captures_callers_locals,
                    .prebound_name = prebound.name,
                    // abs() with a rest argument is no calculation, so text it
                    // is given is not passed on as CSS. A global that a local
                    // declaration further on replaces does not warn.
                    .global_name = try ctx.pool.intern(name_slice),
                    .quiet_global = replaced_later,
                    .calculation = is_calculation_call and isCssCalculationFunctionName(name_slice) and
                        !isStrictCalculationFunctionName(name_slice) and !sass_fallback,
                    .sass_function = sass_fallback,
                });
                const expr = try appendExpr(ctx.prog, ctx.a, .{
                    .kind = .builtin_call,
                    .payload = bidx,
                    .span = span,
                });
                try noteLateMetaLookup(ctx, expr, bid, arg_buf.items, arg_name_buf.items);
                break :fb expr;
            }
            // A plain CSS call prints its name with every escape decoded.
            const printed_name = try css_utils.decodeSassIdentifierOutsideInterpolation(ctx.a, raw_name_for_if);
            defer if (printed_name.ptr != raw_name_for_if.ptr) ctx.a.free(printed_name);
            // A calculation left to the browser is written in lower case.
            const css_name_id = try ctx.pool.intern(if (calc_passthrough) name_slice else printed_name);
            const cidx: u32 = @intCast(ctx.prog.call_exprs.items.len);
            try ctx.prog.call_exprs.append(ctx.a, .{
                .callee_module = 0,
                .callee_id = 0,
                .callee_name = css_name_id,
                .callee_is_css = true,
                .callee_css_late_sass_resolution = ctx.in_callable,
                .arg_start = astart,
                .arg_count = @intCast(arg_buf.items.len),
            });
            break :fb try appendExpr(ctx.prog, ctx.a, .{
                .kind = .call,
                .payload = cidx,
                .span = span,
            });
        }
    };
    if (waits_for_function) {
        if (calculationCallProblem(ast, ctx, name_slice, off, arg_count, &arity_buf, span)) |p| {
            const failing = try appendRuntimeErrorExpr(ctx, p.msg, p.span);
            ctx.prog.exprs.items[call_expr] = ctx.prog.exprs.items[failing];
        }
    }
    try noteLateLookup(ctx, .{
        .key = .{ .kind = .function, .name = .none },
        .use = .call,
        .node = call_expr,
        .name_id = name_id,
        .arg_start = astart,
        .arg_count = @intCast(arg_buf.items.len),
        .level = if (declared) |target| target.level else 0,
    }, lookup_name);
    return call_expr;
}

fn resolveExpr(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) ResolveError!ExprIndex {
    try stack_guard.check();
    if (node == .none) return error.SassError;
    const n = ast.getNode(node);
    const span = Span{ .start = n.span_start, .end = n.span_end };
    var slash_sim: SlashSim = .{ .ast = ast, .allocator = ctx.a };
    defer slash_sim.deinit();
    const slash_sim_root = ctx.slash_sim == null and SlashSim.startsAt(ast, n);
    if (slash_sim_root) {
        try slash_sim.run(node);
        ctx.slash_sim = &slash_sim;
    }
    defer if (slash_sim_root) {
        ctx.slash_sim = null;
    };
    // CLI-FIX-E Step 2: When an error occurs, record the most recent expr span in thread-local.
    // The span of the innermost frame (= closest to the actual error location) remains (via recordErrorSpanIfUnset).
    // Resolver-only diagnostics do not yet carry the module file id here, so
    // this fallback records the entry span. Runtime errors use the VM
    // current_source_span.file_id path for module-specific frames.
    const resolved = resolveExprRecorded(ast, ctx, node, n, span) catch |err| {
        // A span of text parsed on its own is moved to where the source
        // holds that text.
        const moved_start = @as(i64, span.start) + ctx.sub_source_delta;
        const moved_end = @as(i64, span.end) + ctx.sub_source_delta;
        if (moved_start >= 0 and moved_end <= std.math.maxInt(u32)) {
            error_format.recordErrorSpanIfUnset(@intCast(moved_start), @intCast(moved_end), 0);
        } else {
            error_format.recordErrorSpanIfUnset(span.start, span.end, 0);
        }
        error_format.recordErrorTag(err);
        return err;
    };
    if (ctx.in_strict_calculation_args and calcValueNeedsCheck(ast, ctx, n)) return wrapCalcValueCheck(ctx, resolved, span);
    return resolved;
}

/// A variable's or a function's value, whose type a calculation knows only
/// when it runs. A calculation's own calls give one.
fn calcValueNeedsCheck(ast: *const ast_flat.Ast, ctx: *Ctx, n: ast_flat.AstNode) bool {
    return switch (n.tag) {
        .expr_variable, .expr_namespaced_var => true,
        .expr_func_call => blk: {
            const ns_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(n.payload + 1)));
            if (ns_id != .none) break :blk true;
            const text = if (n.span_end <= ast.source.len and n.span_start < n.span_end) ast.source[n.span_start..n.span_end] else "";
            const paren = std.mem.indexOfScalar(u8, text, '(') orelse text.len;
            const fname = text[0..paren];
            break :blk !isCalculationCallName(ctx, fname) and
                !std.ascii.eqlIgnoreCase(fname, "var") and !std.ascii.eqlIgnoreCase(fname, "env") and !std.ascii.eqlIgnoreCase(fname, "attr");
        },
        else => false,
    };
}

fn wrapForBoundCheck(ctx: *Ctx, args: []const ExprIndex, span: Span) ResolveError!ExprIndex {
    const arg_names = [_]InternId{ .none, .none };
    const astart = try appendCallArgsWithNames(ctx.prog, ctx.a, args, arg_names[0..args.len]);
    const bidx: u32 = @intCast(ctx.prog.builtin_calls.items.len);
    try ctx.prog.builtin_calls.append(ctx.a, .{
        .builtin_id = builtin_mod.for_bound_check_id,
        .arg_start = astart,
        .arg_count = @intCast(args.len),
        .span_start = span.start,
        .span_end = span.end,
    });
    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .builtin_call, .payload = bidx, .span = span });
}

fn wrapCalcValueCheck(ctx: *Ctx, inner: ExprIndex, span: Span) ResolveError!ExprIndex {
    return wrapCalcValueCheckArgs(ctx, &.{inner}, span);
}

/// With a second argument the value is a list as it is written in the
/// calculation, of which only numbers side by side are refused.
fn wrapCalcValueCheckArgs(ctx: *Ctx, args: []const ExprIndex, span: Span) ResolveError!ExprIndex {
    const arg_names = [_]InternId{ .none, .none };
    const astart = try appendCallArgsWithNames(ctx.prog, ctx.a, args, arg_names[0..args.len]);
    const bidx: u32 = @intCast(ctx.prog.builtin_calls.items.len);
    try ctx.prog.builtin_calls.append(ctx.a, .{
        .builtin_id = builtin_mod.calc_value_check_id,
        .arg_start = astart,
        .arg_count = @intCast(args.len),
        .span_start = span.start,
        .span_end = span.end,
    });
    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .builtin_call, .payload = bidx, .span = span });
}

fn resolveExprRecorded(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex, n: ast_flat.AstNode, span: Span) ResolveError!ExprIndex {
    switch (n.tag) {
        .expr_number_immediate => {
            const v: f64 = @floatFromInt(@as(i32, @bitCast(n.payload)));
            return try appendNumberLiteral(ctx.prog, ctx.a, v, .none, span);
        },
        .expr_number_literal => {
            const off: ExtraIndex = n.payload;
            const lo = ast.getExtraU32(off);
            const hi = ast.getExtraU32(off + 1);
            const unit_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off + 2)));
            const bits: u64 = (@as(u64, hi) << 32) | @as(u64, lo);
            const v: f64 = @bitCast(bits);
            return try appendNumberLiteral(ctx.prog, ctx.a, v, unit_id, span);
        },
        .expr_string_literal => {
            const off: ExtraIndex = n.payload;
            const id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const quoted = (n.flags & 1) != 0;
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .literal_string,
                .payload = packLiteralStringPayload(id, quoted, false),
                .span = span,
            });
        },
        .expr_color_hex => {
            const rgba = ast.getExtraU32(n.payload);
            const color_idx: u32 = @intCast(ctx.prog.color_literals.items.len);
            try ctx.prog.color_literals.append(ctx.a, .{
                .rgba = rgba,
                .alpha = std.math.nan(f64),
                .flags = n.flags,
            });
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .literal_color,
                .payload = color_idx,
                .span = span,
            });
        },
        .expr_bool_true => return try appendExpr(ctx.prog, ctx.a, .{ .kind = .literal_bool, .payload = 1, .span = span }),
        .expr_bool_false => return try appendExpr(ctx.prog, ctx.a, .{ .kind = .literal_bool, .payload = 0, .span = span }),
        .expr_null => return try appendExpr(ctx.prog, ctx.a, .{ .kind = .literal_null, .payload = 0, .span = span }),
        .expr_important => {
            const id = try ctx.pool.intern("!important");
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .literal_string,
                .payload = packLiteralStringPayload(id, false, false),
                .span = span,
            });
        },
        .expr_variable => return try resolveExprVariable(ast, ctx, n, span),
        .expr_namespaced_var => return try resolveExprNamespacedVar(ast, ctx, n, span),
        .expr_unquoted_ident => return try resolveExprUnquotedIdent(ctx, n, span),
        .expr_text_template => return try resolveExprTextTemplate(ast, ctx, node, span),
        .expr_binary_op => {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            const op_u = ast.getExtraU32(off + 2);
            const op: AstBinOp = @fromBackingInt(@intCast(@as(u8, @truncate(op_u))));
            if (ctx.calc_arg_mode and
                calcArgMathOpText(op) != null and
                (calcArgNodeNeedsRuntimeInterpolation(ast, lhs) or calcArgNodeNeedsRuntimeInterpolation(ast, rhs)))
            {
                return try resolveCalcArgBinaryInterp(ast, ctx, lhs, rhs, calcArgMathOpText(op).?, span);
            }
            if (ctx.calc_arg_mode and
                ((op == .add or op == .sub) and calcArgBinaryNeedsLiteralPreserve(ast, ctx, lhs, rhs)) and
                span.start <= span.end and span.end <= ast.source.len)
            {
                const raw_expr = std.mem.trim(u8, ast.source[span.start..span.end], " \t\r\n");
                if (raw_expr.len != 0) {
                    const marked_id = try markCalcArgText(ctx, raw_expr);
                    return try appendExpr(ctx.prog, ctx.a, .{
                        .kind = .literal_string,
                        .payload = packLiteralStringPayload(marked_id, false, false),
                        .span = span,
                    });
                }
            }
            const divides_operands = op != .single_eq;
            const saved_slash_operand = ctx.slash_operand;
            defer ctx.slash_operand = saved_slash_operand;
            ctx.slash_operand = divides_operands and ast.getNode(lhs).tag == .expr_slash_expr;
            const li = try resolveExpr(ast, ctx, lhs);
            // On the right of an operator `1/2` is a division, as it is
            // inside parentheses.
            const ri = ri: {
                const saved_slash_paren_depth = ctx.slash_paren_depth;
                ctx.slash_paren_depth = saved_slash_paren_depth + 1;
                defer ctx.slash_paren_depth = saved_slash_paren_depth;
                ctx.slash_operand = divides_operands and ast.getNode(rhs).tag == .expr_slash_expr;
                break :ri try resolveExpr(ast, ctx, rhs);
            };
            const bidx: u32 = @intCast(ctx.prog.binary_exprs.items.len);
            try ctx.prog.binary_exprs.append(ctx.a, .{
                .lhs = li,
                .rhs = ri,
                .op = mapBinOp(op),
                .in_calculation = ctx.in_calculation_args,
                .strict_sum = ctx.strict_calculation_sums and (op == .add or op == .sub),
                .fallback_calculation = if (op == .add or op == .sub) ctx.fallback_calculation else 0,
            });
            return try appendExpr(ctx.prog, ctx.a, .{ .kind = .binary, .payload = bidx, .span = span });
        },
        .expr_unary_op => {
            const off: ExtraIndex = n.payload;
            const operand: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const op_u = ast.getExtraU32(off + 1);
            const op: AstUnaryOp = @fromBackingInt(@intCast(@as(u8, @truncate(op_u))));
            const uop = mapUnaryOp(op);
            const oi = try resolveExpr(ast, ctx, operand);
            const uidx: u32 = @intCast(ctx.prog.unary_exprs.items.len);
            try ctx.prog.unary_exprs.append(ctx.a, .{ .operand = oi, .op = uop });
            return try appendExpr(ctx.prog, ctx.a, .{ .kind = .unary, .payload = uidx, .span = span });
        },
        .expr_slash_expr => return try resolveExprSlashExpr(ast, ctx, node, n, span),
        .expr_paren => {
            const e = try resolveExprParen(ast, ctx, n, span);
            if (note_value_origins) switch (ctx.prog.exprs.items[e].kind) {
                .var_ref, .cross_var_ref => {
                    var copy = ctx.prog.exprs.items[e];
                    copy.span = span;
                    const marked = try appendExpr(ctx.prog, ctx.a, copy);
                    try ctx.prog.paren_var_refs.put(ctx.a, marked, {});
                    return marked;
                },
                else => try ctx.prog.paren_starts.put(ctx.a, e, span.start),
            };
            return e;
        },
        .expr_comma_list, .expr_space_list => {
            const off: ExtraIndex = n.payload;
            const raw = readChildList(ast, off);
            var children: std.ArrayListUnmanaged(NodeIndex) = .empty;
            defer children.deinit(ctx.a);
            try children.ensureTotalCapacity(ctx.a, raw.len);
            for (raw) |u| {
                children.appendAssumeCapacity(@fromBackingInt(@intCast(u)));
            }
            const separator: ListSeparator = if (n.tag == .expr_comma_list) .comma else .space;
            // A comma-separated list in parentheses has no node for them.
            const parenthesized = n.tag == .expr_comma_list and span.start < ast.source.len and ast.source[span.start] == '(';
            const saved_slash_paren_depth = ctx.slash_paren_depth;
            if (parenthesized) ctx.slash_paren_depth = saved_slash_paren_depth + 1;
            defer if (parenthesized) {
                ctx.slash_paren_depth = saved_slash_paren_depth;
            };
            return try resolveList(ast, ctx, children.items, separator, false, span);
        },
        .expr_bracketed_list => {
            const off: ExtraIndex = n.payload;
            const raw = readChildList(ast, off);
            var children: std.ArrayListUnmanaged(NodeIndex) = .empty;
            defer children.deinit(ctx.a);
            for (raw) |u| {
                try children.append(ctx.a, @fromBackingInt(@intCast(u)));
            }
            const has_trailing_comma = (n.flags & ast_flat.LIST_FLAG_TRAILING_COMMA) != 0;
            const separator: ListSeparator = blk: {
                if (children.items.len == 0) break :blk .undecided;
                if (children.items.len == 1 and !has_trailing_comma) {
                    const child_tag = ast.getNode(children.items[0]).tag;
                    if (child_tag != .expr_comma_list and child_tag != .expr_space_list) {
                        break :blk .undecided;
                    }
                }
                break :blk .comma;
            };
            return try resolveList(ast, ctx, children.items, separator, true, span);
        },
        .expr_map_literal => {
            const saved_slash_paren_depth = ctx.slash_paren_depth;
            ctx.slash_paren_depth = saved_slash_paren_depth + 1;
            defer ctx.slash_paren_depth = saved_slash_paren_depth;
            const off: ExtraIndex = n.payload;
            const pair_count = ast.getExtraU32(off);
            const key_start: ExtraIndex = off + 1;
            const val_start: ExtraIndex = key_start + pair_count;
            var pair_exprs: std.ArrayListUnmanaged(ExprIndex) = .empty;
            defer pair_exprs.deinit(ctx.a);
            try pair_exprs.ensureTotalCapacity(ctx.a, pair_count * 2);
            var i: u32 = 0;
            while (i < pair_count) : (i += 1) {
                const kn: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(key_start + i)));
                const vn: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(val_start + i)));
                const ke = try resolveExpr(ast, ctx, kn);
                const ve = try resolveExpr(ast, ctx, vn);
                try pair_exprs.append(ctx.a, ke);
                try pair_exprs.append(ctx.a, ve);
            }
            const estart: u32 = @intCast(ctx.prog.list_elems.items.len);
            try ctx.prog.list_elems.appendSlice(ctx.a, pair_exprs.items);
            const lidx: u32 = @intCast(ctx.prog.list_exprs.items.len);
            try ctx.prog.list_exprs.append(ctx.a, .{
                .elem_start = estart,
                .elem_count = pair_count * 2,
                .separator = .comma,
                .bracketed = false,
                .is_map = true,
            });
            return try appendExpr(ctx.prog, ctx.a, .{
                .kind = .list,
                .payload = lidx,
                .span = span,
            });
        },
        .expr_interp => {
            const inner: NodeIndex = @fromBackingInt(@intCast(n.payload));
            // Interpolated Sass is not part of a surrounding calculation.
            const saved_in_calculation = ctx.in_calculation_args;
            ctx.in_calculation_args = false;
            defer ctx.in_calculation_args = saved_in_calculation;
            const saved_in_strict_calculation = ctx.in_strict_calculation_args;
            ctx.in_strict_calculation_args = false;
            defer ctx.in_strict_calculation_args = saved_in_strict_calculation;
            const saved_strict_sums = ctx.strict_calculation_sums;
            ctx.strict_calculation_sums = false;
            defer ctx.strict_calculation_sums = saved_strict_sums;
            const inner_e = try resolveExpr(ast, ctx, inner);
            if (saved_in_calculation and !ctx.calc_arg_mode) return try calculationInterpolationText(ctx, inner_e, span);
            const part = [_]ExprIndex{inner_e};
            return try appendInterpExprResolved(ctx, &part, span, false);
        },
        .expr_string_interp => return try resolveExprStringInterp(ast, ctx, n, span),
        .expr_func_call => return try resolveExprFuncCall(ast, ctx, n, span),
        else => {
            if (error_format.verboseErrorsEnabled()) {
                resolverStderrPrint("zsass resolver unsupported expr tag={s} module={s}\n", .{ @tagName(n.tag), ctx.module_path });
            }
            return error.SassError;
        },
    }
}

fn isLiteralNumberNode(ast: *const ast_flat.Ast, node: NodeIndex) bool {
    const tag = ast.getNode(node).tag;
    return tag == .expr_number_immediate or tag == .expr_number_literal;
}

const StaticNumberInfo = struct {
    value: f64,
    unit_id: InternId,
};

fn extractStaticNumberInfo(ast: *const ast_flat.Ast, node: NodeIndex) ?StaticNumberInfo {
    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_number_immediate => .{
            .value = @as(f64, @floatFromInt(@as(i32, @bitCast(n.payload)))),
            .unit_id = .none,
        },
        .expr_number_literal => blk: {
            const off: ExtraIndex = n.payload;
            const lo = ast.getExtraU32(off);
            const hi = ast.getExtraU32(off + 1);
            const bits: u64 = (@as(u64, hi) << 32) | @as(u64, lo);
            break :blk .{
                .value = @bitCast(bits),
                .unit_id = @fromBackingInt(@intCast(ast.getExtraU32(off + 2))),
            };
        },
        else => null,
    };
}

fn staticUnitsEqual(ctx: *Ctx, lhs: InternId, rhs: InternId) bool {
    if (lhs == .none or rhs == .none) return lhs == rhs;
    return std.mem.eql(u8, ctx.pool.get(lhs), ctx.pool.get(rhs));
}

fn convertComparableUnitValueStatic(ctx: *Ctx, value: f64, from: InternId, to: InternId) ?f64 {
    if (from == .none or to == .none) return null;
    if (staticUnitsEqual(ctx, from, to)) return value;
    return units.convertComparableUnitCi(value, ctx.pool.get(from), ctx.pool.get(to));
}

fn combineStaticAddSub(ctx: *Ctx, lhs: StaticNumberInfo, rhs: StaticNumberInfo, is_sub: bool) ?StaticNumberInfo {
    const rhs_value = if (is_sub) -rhs.value else rhs.value;
    if (lhs.unit_id == .none and rhs.unit_id == .none) {
        return .{ .value = lhs.value + rhs_value, .unit_id = .none };
    }
    if (lhs.unit_id == .none) {
        return .{ .value = lhs.value + rhs_value, .unit_id = rhs.unit_id };
    }
    if (rhs.unit_id == .none) {
        return .{ .value = lhs.value + rhs_value, .unit_id = lhs.unit_id };
    }
    if (staticUnitsEqual(ctx, lhs.unit_id, rhs.unit_id)) {
        return .{ .value = lhs.value + rhs_value, .unit_id = lhs.unit_id };
    }
    const rhs_converted = convertComparableUnitValueStatic(ctx, rhs_value, rhs.unit_id, lhs.unit_id) orelse return null;
    return .{ .value = lhs.value + rhs_converted, .unit_id = lhs.unit_id };
}

fn combineStaticMul(lhs: StaticNumberInfo, rhs: StaticNumberInfo) ?StaticNumberInfo {
    if (lhs.unit_id == .none and rhs.unit_id == .none) {
        return .{ .value = lhs.value * rhs.value, .unit_id = .none };
    }
    if (lhs.unit_id == .none) {
        return .{ .value = lhs.value * rhs.value, .unit_id = rhs.unit_id };
    }
    if (rhs.unit_id == .none) {
        return .{ .value = lhs.value * rhs.value, .unit_id = lhs.unit_id };
    }
    return null;
}

fn combineStaticDiv(ctx: *Ctx, lhs: StaticNumberInfo, rhs: StaticNumberInfo) ?StaticNumberInfo {
    if (rhs.value == 0) return null;
    if (rhs.unit_id == .none) {
        return .{ .value = lhs.value / rhs.value, .unit_id = lhs.unit_id };
    }
    if (lhs.unit_id == .none) return null;
    if (staticUnitsEqual(ctx, lhs.unit_id, rhs.unit_id)) {
        return .{ .value = lhs.value / rhs.value, .unit_id = .none };
    }
    const rhs_converted = convertComparableUnitValueStatic(ctx, rhs.value, rhs.unit_id, lhs.unit_id) orelse return null;
    return .{ .value = lhs.value / rhs_converted, .unit_id = .none };
}

fn extractCalcArgStaticNumberInfo(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) ?StaticNumberInfo {
    if (extractStaticNumberInfo(ast, node)) |base| return base;

    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_paren => extractCalcArgStaticNumberInfo(ast, ctx, @fromBackingInt(@intCast(n.payload))),
        .expr_unary_op => blk: {
            const off: ExtraIndex = n.payload;
            const operand: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const op_u = ast.getExtraU32(off + 1);
            const op: AstUnaryOp = @fromBackingInt(@intCast(@as(u8, @truncate(op_u))));
            const inner = extractCalcArgStaticNumberInfo(ast, ctx, operand) orelse break :blk null;
            break :blk switch (op) {
                .positive => inner,
                .negate => .{ .value = -inner.value, .unit_id = inner.unit_id },
                else => null,
            };
        },
        .expr_binary_op => blk: {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            const op_u = ast.getExtraU32(off + 2);
            const op: AstBinOp = @fromBackingInt(@intCast(@as(u8, @truncate(op_u))));
            const l = extractCalcArgStaticNumberInfo(ast, ctx, lhs) orelse break :blk null;
            const r = extractCalcArgStaticNumberInfo(ast, ctx, rhs) orelse break :blk null;
            break :blk switch (op) {
                .add => combineStaticAddSub(ctx, l, r, false),
                .sub => combineStaticAddSub(ctx, l, r, true),
                .mul => combineStaticMul(l, r),
                .div => combineStaticDiv(ctx, l, r),
                else => null,
            };
        },
        .expr_slash_expr => blk: {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            const l = extractCalcArgStaticNumberInfo(ast, ctx, lhs) orelse break :blk null;
            const r = extractCalcArgStaticNumberInfo(ast, ctx, rhs) orelse break :blk null;
            break :blk combineStaticDiv(ctx, l, r);
        },
        else => null,
    };
}

/// The CSS functions whose arguments are a calculation.
fn isCssCalculationFunctionName(name: []const u8) bool {
    const calculation_names = [_][]const u8{
        "calc", "clamp", "hypot", "max",  "min",  "round", "abs", "sign", "sqrt", "pow", "sin",
        "cos",  "tan",   "asin",  "acos", "atan", "atan2", "mod", "rem",  "exp",  "log",
    };
    for (calculation_names) |candidate| {
        if (calculationNameEq(name, candidate)) return true;
    }
    return false;
}

/// Calculation names are matched in any case, with `-` and `_` alike.
fn calculationNameEq(name: []const u8, candidate: []const u8) bool {
    if (name.len != candidate.len) return false;
    for (name, candidate) |n, c| {
        const lower = std.ascii.toLower(n);
        if (lower == c) continue;
        if ((lower == '-' and c == '_') or (lower == '_' and c == '-')) continue;
        return false;
    }
    return true;
}

/// The name of the calculation function `name` spells, in lower case.
fn canonicalCalculationFunctionName(name: []const u8) ?[]const u8 {
    const calculation_names = [_][]const u8{
        "calc", "clamp", "hypot", "max",  "min",   "round", "abs", "sign", "sqrt", "pow",       "sin", "cos",
        "tan",  "asin",  "acos",  "atan", "atan2", "mod",   "rem", "exp",  "log",  "calc-size",
    };
    for (calculation_names) |candidate| {
        if (calculationNameEq(name, candidate)) return candidate;
    }
    return null;
}

/// The calculation functions whose arguments must be a calculation; min(),
/// max(), round(), and abs() fall back to the Sass functions instead.
fn isStrictCalculationFunctionName(name: []const u8) bool {
    const strict_names = [_][]const u8{
        "calc", "clamp", "hypot", "sign", "sqrt", "pow", "sin", "cos",       "tan", "asin",
        "acos", "atan",  "atan2", "mod",  "rem",  "exp", "log", "calc-size",
    };
    for (strict_names) |candidate| {
        if (calculationNameEq(name, candidate)) return true;
    }
    return false;
}

const CalcIssue = enum { operation, expression, missing_operator, whitespace };

/// The official CLI rejects, as it parses them, a calculation's arguments
/// that are no calculation: an operator other than + - * /, a value of
/// another type, a unary operation, two values without an operator, and a
/// + or - without whitespace around it.
const CalcProblem = struct { msg: []const u8, span: Span };

/// Whether min(), max(), round(), or abs() is given what is no
/// calculation, keyword or rest arguments included, so that it is the
/// Sass function.
fn calculationArgsHaveIssue(ast: *const ast_flat.Ast, ctx: *Ctx, call_extra: ExtraIndex, arg_count: u32) bool {
    const arg_nodes_start: ExtraIndex = call_extra + 3;
    const arg_names_start: ExtraIndex = arg_nodes_start + arg_count;
    for (0..arg_count) |i| {
        const arg_name: InternId = @fromBackingInt(@intCast(ast.getExtraU32(arg_names_start + @as(u32, @intCast(i)))));
        const node: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i)))));
        if (arg_name != .none or ast.getNode(node).tag == .expr_splat) return true;
        // Values that lack an operator or the whitespace around one are
        // a calculation written wrong, not a call of the function.
        const saved_only = ctx.calc_issue_values_only;
        ctx.calc_issue_values_only = true;
        defer ctx.calc_issue_values_only = saved_only;
        if (calculationIssue(ast, ctx, node) != null) return true;
    }
    return false;
}

/// Where a calculation issue is: an operator that cannot be used, or that
/// lacks whitespace, is the operator alone.
fn calcIssueSpan(ast: *const ast_flat.Ast, found: CalcIssueAt) Span {
    if (found.at) |at| return at;
    const whole = nodeSpan(ast, found.node);
    if (found.issue == .expression) {
        // A list in parentheses is the list: from its first item up to the
        // closing parenthesis.
        const source = ast.source;
        if (whole.end > whole.start + 1 and whole.end <= source.len and source[whole.start] == '(' and source[whole.end - 1] == ')' and
            std.mem.indexOfScalar(u8, source[whole.start..whole.end], ',') != null)
        {
            var pos: usize = whole.start + 1;
            while (pos < whole.end - 1 and std.ascii.isWhitespace(source[pos])) pos += 1;
            return .{ .start = @intCast(pos), .end = whole.end - 1 };
        }
        return whole;
    }
    if (found.issue != .operation and found.issue != .whitespace) return whole;
    const n = ast.getNode(found.node);
    if (n.tag != .expr_binary_op and n.tag != .expr_slash_expr) return whole;
    const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(n.payload)));
    const source = ast.source;
    var pos: usize = ast.getNode(lhs).span_end;
    while (pos < source.len and std.ascii.isWhitespace(source[pos])) pos += 1;
    if (pos >= source.len) return whole;
    var end = pos + 1;
    if (found.issue == .operation) {
        if (std.ascii.isAlphabetic(source[pos])) {
            while (end < source.len and std.ascii.isAlphabetic(source[end])) end += 1;
        } else if (end < source.len and source[end] == '=' and std.mem.indexOfScalar(u8, "=!<>", source[pos]) != null) {
            end += 1;
        }
    }
    return .{ .start = @intCast(pos), .end = @intCast(end) };
}

fn nodeSpan(ast: *const ast_flat.Ast, node: NodeIndex) Span {
    const n = ast.getNode(node);
    return .{ .start = n.span_start, .end = n.span_end };
}

/// Values of a calculation that lack an operator between them or the
/// whitespace around one, if there are any.
fn calculationArrangementProblem(ast: *const ast_flat.Ast, ctx: *Ctx, call_extra: ExtraIndex, arg_count: u32) ?CalcProblem {
    const arg_nodes_start: ExtraIndex = call_extra + 3;
    for (0..arg_count) |i| {
        const node: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i)))));
        const found = calculationIssue(ast, ctx, node) orelse continue;
        const msg = switch (found.issue) {
            .missing_operator => "Missing math operator.",
            .whitespace => "\"+\" and \"-\" must be surrounded by whitespace in calculations.",
            .operation, .expression => continue,
        };
        return .{ .msg = msg, .span = calcIssueSpan(ast, found) };
    }
    return null;
}

/// What makes the call of a calculation function an error, if anything.
fn calculationCallProblem(ast: *const ast_flat.Ast, ctx: *Ctx, name: []const u8, call_extra: ExtraIndex, arg_count: u32, buf: []u8, span: Span) ?CalcProblem {
    if (isStrictCalculationFunctionName(name)) return calculationArgsProblem(ast, ctx, name, call_extra, arg_count, buf, span);
    if (identifierEq(name, "round") or identifierEq(name, "abs")) {
        // These fall back to the Sass functions, but not for a count of
        // arguments neither takes.
        // A rest argument is counted once it is expanded.
        const max: u32 = if (identifierEq(name, "round")) 3 else 1;
        // Keywords make it the Sass function, which binds them.
        const has_keyword = for (0..arg_count) |i| {
            const arg_name: InternId = @fromBackingInt(@intCast(ast.getExtraU32(call_extra + 3 + arg_count + @as(u32, @intCast(i)))));
            if (arg_name != .none) break true;
        } else false;
        if (!has_keyword and (arg_count == 0 or (arg_count > max and !calculationArgsHaveSplat(ast, call_extra, arg_count)))) {
            return .{ .msg = calculationArityMessage(buf, arg_count, 1, max), .span = span };
        }
    }
    // One that would be the Sass function only for how its values
    // are set side by side is a calculation written wrong.
    if (isSassFallbackCalculationName(name) and !calculationArgsHaveIssue(ast, ctx, call_extra, arg_count))
        return calculationArrangementProblem(ast, ctx, call_extra, arg_count);
    return null;
}

/// What makes a calculation's arguments no calculation, if anything.
fn calculationArgsProblem(ast: *const ast_flat.Ast, ctx: *Ctx, name: []const u8, call_extra: ExtraIndex, arg_count: u32, buf: []u8, call_span: Span) ?CalcProblem {
    const arg_nodes_start: ExtraIndex = call_extra + 3;
    const arg_names_start: ExtraIndex = arg_nodes_start + arg_count;
    for (0..arg_count) |i| {
        const arg_name: InternId = @fromBackingInt(@intCast(ast.getExtraU32(arg_names_start + @as(u32, @intCast(i)))));
        const node: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i)))));
        if (arg_name != .none) return .{ .msg = "Keyword arguments can't be used with calculations.", .span = nodeSpan(ast, node) };
        if (ast.getNode(node).tag == .expr_splat) return .{ .msg = "Rest arguments can't be used with calculations.", .span = nodeSpan(ast, node) };
    }
    // Too many arguments are reported before what they are; too few after.
    const arity = calculationArity(name);
    if (arg_count > arity.max) {
        return .{ .msg = calculationArityMessage(buf, arg_count, arity.min, arity.max), .span = call_span };
    }
    for (0..arg_count) |i| {
        const node: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i)))));
        if (calculationIssue(ast, ctx, node)) |found| {
            const msg = switch (found.issue) {
                .operation => "This operation can't be used in a calculation.",
                .expression => "This expression can't be used in a calculation.",
                .missing_operator => "Missing math operator.",
                .whitespace => "\"+\" and \"-\" must be surrounded by whitespace in calculations.",
            };
            return .{ .msg = msg, .span = calcIssueSpan(ast, found) };
        }
    }
    // A var() or interpolation may stand for several arguments, and too
    // few are checked once a variable's or function's value is known.
    const too_few = arg_count < arity.min and (arg_count == 0 or !calculationArgsMayExpand(ast, call_extra, arg_count) and !calculationArgsDeferred(ast, ctx, call_extra, arg_count));
    if (too_few) {
        return .{ .msg = calculationArityMessage(buf, arg_count, arity.min, arity.max), .span = call_span };
    }
    return null;
}

const CalcIssueAt = struct {
    issue: CalcIssue,
    node: NodeIndex,
    /// Where the issue is, when it is less than the node.
    at: ?Span = null,
};

/// A number, parenthesized calculation, or calculation call: what two of
/// side by side lack an operator between.
fn isCalcMathOperand(ast: *const ast_flat.Ast, ctx: *Ctx, n: ast_flat.AstNode) bool {
    return switch (n.tag) {
        .expr_number_literal, .expr_number_immediate, .expr_binary_op, .expr_slash_expr => true,
        // Parentheses are what they hold: (var(--y)) is text.
        .expr_paren => isCalcMathOperand(ast, ctx, ast.getNode(@fromBackingInt(@intCast(n.payload)))),
        .expr_func_call => isCalculationCallNode(ast, ctx, n),
        else => false,
    };
}

/// The built-in a global call resolves to. round() whose arguments are no
/// calculation is the Sass function, which takes one argument.
fn globalBuiltinForCall(name: []const u8, sass_fallback: bool) ?builtin_mod.Id {
    if (identifierEq(name, "round") and sass_fallback) return builtin_mod.resolve("math", "round");
    return builtin_mod.resolveLegacyGlobal(name);
}

/// How many arguments a calculation function takes.
fn calculationArity(name: []const u8) struct { min: u32, max: u32 } {
    if (identifierEq(name, "clamp")) return .{ .min = 3, .max = 3 };
    if (identifierEq(name, "atan2") or identifierEq(name, "pow") or identifierEq(name, "mod") or identifierEq(name, "rem")) return .{ .min = 2, .max = 2 };
    if (identifierEq(name, "log") or identifierEq(name, "calc-size")) return .{ .min = 1, .max = 2 };
    if (identifierEq(name, "hypot")) return .{ .min = 1, .max = std.math.maxInt(u32) };
    return .{ .min = 1, .max = 1 };
}

/// The official CLI's error for a calculation called with a count of
/// arguments it does not take.
fn calculationArityMessage(buf: []u8, arg_count: u32, min: u32, max: u32) []const u8 {
    if (arg_count == 0) return "Missing argument.";
    if (arg_count < min) return std.fmt.bufPrint(buf, "{d} arguments required, but only {d} {s} passed.", .{ min, arg_count, if (arg_count == 1) "was" else "were" }) catch "Missing argument.";
    return std.fmt.bufPrint(buf, "Only {d} argument{s} allowed, but {d} were passed.", .{ max, if (max == 1) "" else "s", arg_count }) catch "Missing argument.";
}

/// Whether an argument's value is only known when it runs: a variable or a
/// call of a function that is no calculation.
fn calculationArgsDeferred(ast: *const ast_flat.Ast, ctx: *Ctx, call_extra: ExtraIndex, arg_count: u32) bool {
    const arg_nodes_start: ExtraIndex = call_extra + 3;
    for (0..arg_count) |i| {
        const node: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i)))));
        if (calcArgDeferred(ast, ctx, node)) return true;
    }
    return false;
}

fn calcArgDeferred(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) bool {
    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_variable, .expr_namespaced_var => true,
        .expr_paren => calcArgDeferred(ast, ctx, @fromBackingInt(@intCast(n.payload))),
        .expr_func_call => !isCalculationCallNode(ast, ctx, n),
        else => false,
    };
}

fn nodeText(ast: *const ast_flat.Ast, n: ast_flat.AstNode) []const u8 {
    return if (n.span_end <= ast.source.len and n.span_start < n.span_end) ast.source[n.span_start..n.span_end] else "";
}

fn isCalculationCallNode(ast: *const ast_flat.Ast, ctx: *Ctx, n: ast_flat.AstNode) bool {
    const text = nodeText(ast, n);
    const fname = text[0 .. std.mem.indexOfScalar(u8, text, '(') orelse text.len];
    return isCalculationCallName(ctx, fname);
}

/// Whether a call written with `name` and no namespace is a calculation:
/// its name is one in any case, and no function has the name as written.
fn isCalculationCallName(ctx: *Ctx, name: []const u8) bool {
    if (canonicalCalculationFunctionName(name) == null) return false;
    return lookupIdentifierIdInsensitive(&ctx.prog.function_names, name) == null and
        ctx.lookupStarFunction(name) == null and
        lookupIdentifierIdInsensitive(&ctx.star_builtin_fns, name) == null;
}

fn calculationArgsHaveSplat(ast: *const ast_flat.Ast, call_extra: ExtraIndex, arg_count: u32) bool {
    const arg_nodes_start: ExtraIndex = call_extra + 3;
    for (0..arg_count) |i| {
        const node: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i)))));
        if (ast.getNode(node).tag == .expr_splat) return true;
    }
    return false;
}

/// Whether an argument may stand for several, so that too few are no
/// error: var(), env(), attr(), an unquoted interpolation, or an
/// identifier the browser reads, alone or in parentheses or a space list.
fn calculationArgsMayExpand(ast: *const ast_flat.Ast, call_extra: ExtraIndex, arg_count: u32) bool {
    const arg_nodes_start: ExtraIndex = call_extra + 3;
    for (0..arg_count) |i| {
        const node: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i)))));
        if (calcArgMayExpand(ast, node)) return true;
    }
    return false;
}

fn calcArgMayExpand(ast: *const ast_flat.Ast, node: NodeIndex) bool {
    const n = ast.getNode(node);
    switch (n.tag) {
        .expr_interp => return true,
        .expr_string_interp => return (n.flags & 1) == 0,
        .expr_unquoted_ident => {
            const text = nodeText(ast, n);
            // Named colors and the calculation constants are values.
            const constants = [_][]const u8{ "pi", "e", "infinity", "-infinity", "nan" };
            for (constants) |c| {
                if (std.ascii.eqlIgnoreCase(text, c)) return false;
            }
            return color_mod.lookupNamedColor(text) == null;
        },
        .expr_func_call => {
            const text = nodeText(ast, n);
            return std.ascii.startsWithIgnoreCase(text, "var(") or std.ascii.startsWithIgnoreCase(text, "env(") or
                std.ascii.startsWithIgnoreCase(text, "attr(");
        },
        .expr_unary_op => {
            // `-#{...}` is an identifier; `+#{...}` is not.
            const operand = ast.getNode(@fromBackingInt(@intCast(ast.getExtraU32(n.payload))));
            const op: ast_flat.UnaryOp = @fromBackingInt(@intCast(@as(u8, @truncate(ast.getExtraU32(n.payload + 1)))));
            return op == .negate and operand.tag == .expr_interp and operand.span_start == n.span_start + 1;
        },
        .expr_paren => return calcArgMayExpand(ast, @fromBackingInt(@intCast(n.payload))),
        .expr_space_list => {
            const off: ExtraIndex = n.payload;
            const count = ast.getExtraU32(off);
            for (0..count) |i| {
                if (calcArgMayExpand(ast, @fromBackingInt(@intCast(ast.getExtraU32(off + 1 + @as(u32, @intCast(i))))))) return true;
            }
            return false;
        },
        else => return false,
    }
}

fn calculationIssue(ast: *const ast_flat.Ast, ctx: *Ctx, node: NodeIndex) ?CalcIssueAt {
    if (stack_guard.overflowed() or !stack_guard.chargeWork(1)) return null;
    if (node == .none) return null;
    const n = ast.getNode(node);
    const source = ast.source;
    switch (n.tag) {
        .expr_binary_op => {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            const op: ast_flat.BinOp = @fromBackingInt(@intCast(@as(u8, @truncate(ast.getExtraU32(off + 2)))));
            switch (op) {
                .add, .sub, .mul, .div => {},
                else => return .{ .issue = .operation, .node = node },
            }
            if (calculationIssue(ast, ctx, lhs)) |found| return found;
            if (op == .add or op == .sub) {
                // The operator is the first + or - after the left operand
                // (the right one's span may start at it).
                // Comments are skipped to find it, and count as whitespace
                // around it.
                const op_char: u8 = if (op == .add) '+' else '-';
                var pos: usize = ast.getNode(lhs).span_end;
                while (pos < source.len) {
                    if (std.ascii.isWhitespace(source[pos])) {
                        pos += 1;
                    } else if (std.mem.startsWith(u8, source[pos..], "/*")) {
                        const close = std.mem.indexOfPos(u8, source, pos + 2, "*/") orelse break;
                        pos = close + 2;
                    } else if (std.mem.startsWith(u8, source[pos..], "//")) {
                        pos = error_format.lineTextEnd(source, pos);
                    } else break;
                }
                if (pos + 1 < source.len and source[pos] == op_char) {
                    const before = pos > 0 and (std.ascii.isWhitespace(source[pos - 1]) or
                        (pos >= 2 and source[pos - 2] == '*' and source[pos - 1] == '/'));
                    const rest = source[pos + 1 ..];
                    const after = std.ascii.isWhitespace(rest[0]) or std.mem.startsWith(u8, rest, "/*") or std.mem.startsWith(u8, rest, "//");
                    if ((!before or !after) and !ctx.calc_issue_values_only) return .{ .issue = .whitespace, .node = node };
                }
            }
            return calculationIssue(ast, ctx, rhs);
        },
        .expr_slash_expr => {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            if (calculationIssue(ast, ctx, lhs)) |found| return found;
            return calculationIssue(ast, ctx, rhs);
        },
        .expr_unary_op => {
            const off: ExtraIndex = n.payload;
            const operand: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const op: ast_flat.UnaryOp = @fromBackingInt(@intCast(@as(u8, @truncate(ast.getExtraU32(off + 1)))));
            const o = ast.getNode(operand);
            // `+1px` and `-1px` are signed numbers, and `-#{$x}` is an
            // identifier.
            const adjacent = o.span_start == n.span_start + 1;
            const signed = adjacent and (((op == .negate or op == .positive) and
                (o.tag == .expr_number_literal or o.tag == .expr_number_immediate)) or
                (op == .negate and o.tag == .expr_interp));
            if (signed) return null;
            return .{ .issue = .expression, .node = node };
        },
        .expr_paren => {
            const inner: NodeIndex = @fromBackingInt(@intCast(n.payload));
            return calculationIssue(ast, ctx, inner);
        },
        .expr_space_list => {
            // Each value is checked; two numbers side by side lack an
            // operator. Text the browser reads (an identifier, var(),
            // interpolation) may stand between them, and a variable's
            // value is checked when it is known.
            const off: ExtraIndex = n.payload;
            const count = ast.getExtraU32(off);
            for (0..count) |i| {
                const child: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1 + @as(u32, @intCast(i)))));
                const c = ast.getNode(child);
                if (i > 0) {
                    const prev = ast.getNode(@fromBackingInt(@intCast(ast.getExtraU32(off + @as(u32, @intCast(i))))));
                    // A signed number after a number or a variable is a +
                    // or - written without whitespace after it.
                    const signed = (c.tag == .expr_number_literal or c.tag == .expr_number_immediate) and
                        c.span_start < source.len and (source[c.span_start] == '-' or source[c.span_start] == '+');
                    const math_prev = switch (prev.tag) {
                        .expr_number_literal, .expr_number_immediate, .expr_variable, .expr_namespaced_var, .expr_paren => true,
                        else => false,
                    };
                    if (!ctx.calc_issue_values_only) {
                        // The sign is where it is.
                        if (signed and math_prev) return .{ .issue = .whitespace, .node = child, .at = .{ .start = c.span_start, .end = c.span_start + 1 } };
                        if (isCalcMathOperand(ast, ctx, prev) and isCalcMathOperand(ast, ctx, c)) return .{
                            .issue = .missing_operator,
                            .node = node,
                            // The two values side by side.
                            .at = .{ .start = prev.span_start, .end = c.span_end },
                        };
                    }
                }
                if (calculationIssue(ast, ctx, child)) |found| return found;
            }
            return null;
        },
        .expr_comma_list, .expr_bracketed_list, .expr_map_literal, .expr_bool_true, .expr_bool_false, .expr_null, .expr_color_hex => {
            return .{ .issue = .expression, .node = node };
        },
        .expr_string_literal, .expr_string_interp => {
            if ((n.flags & 1) != 0) return .{ .issue = .expression, .node = node };
            return null;
        },
        .expr_unquoted_ident => {
            const text = ctx.pool.get(@fromBackingInt(@intCast(n.payload)));
            if (color_mod.lookupNamedColor(text) != null or std.mem.startsWith(u8, text, "!")) {
                return .{ .issue = .expression, .node = node };
            }
            return null;
        },
        .expr_func_call => {
            // A function whose name is interpolated is none a calculation takes.
            const name_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(n.payload)));
            if (std.mem.indexOf(u8, ctx.pool.get(name_id), "#{") != null) return .{ .issue = .expression, .node = node };
            return null;
        },
        else => return null,
    }
}

/// The calculations that are a Sass function when their arguments are
/// no calculation.
fn fallbackCalculationId(name: []const u8) u3 {
    if (calculationNameEq(name, "min")) return 1;
    if (calculationNameEq(name, "max")) return 2;
    if (calculationNameEq(name, "round")) return 3;
    if (calculationNameEq(name, "abs")) return 4;
    return 0;
}

fn isSassFallbackCalculationName(name: []const u8) bool {
    return calculationNameEq(name, "min") or calculationNameEq(name, "max") or
        calculationNameEq(name, "round") or calculationNameEq(name, "abs");
}

fn nodeIsSpaceSeparated(ast: *const ast_flat.Ast, node: NodeIndex) bool {
    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_space_list => true,
        .expr_paren => nodeIsSpaceSeparated(ast, @fromBackingInt(@intCast(n.payload))),
        else => false,
    };
}

fn isCssMathLegacyCalcFunctionName(name: []const u8) bool {
    const calc_names = [_][]const u8{
        "clamp",
        "max",
        "min",
        "round",
        "abs",
    };
    for (calc_names) |candidate| {
        if (calculationNameEq(name, candidate)) return true;
    }
    return false;
}

/// The number a calculation constant names, in any case.
fn calculationConstantValue(text: []const u8) ?f64 {
    if (std.ascii.eqlIgnoreCase(text, "pi")) return std.math.pi;
    if (std.ascii.eqlIgnoreCase(text, "e")) return std.math.e;
    if (std.ascii.eqlIgnoreCase(text, "infinity")) return std.math.inf(f64);
    if (std.ascii.eqlIgnoreCase(text, "-infinity")) return -std.math.inf(f64);
    if (std.ascii.eqlIgnoreCase(text, "nan")) return std.math.nan(f64);
    return null;
}

fn isCalcArgNumberishIdentifier(text: []const u8) bool {
    const numberish_or_keyword = [_][]const u8{
        "infinity",
        "-infinity",
        "+infinity",
        "nan",
        "-nan",
        "+nan",
        "pi",
        "e",
        // round() strategy keywords should stay unmarked so positional
        // strategy parsing keeps working in legacy/global calls.
        "nearest",
        "up",
        "down",
        "to-zero",
    };
    for (numberish_or_keyword) |candidate| {
        if (cssIdentEquals(text, candidate)) return true;
    }
    return false;
}

fn calcArgBinaryNeedsLiteralPreserve(
    ast: *const ast_flat.Ast,
    ctx: *Ctx,
    lhs: NodeIndex,
    rhs: NodeIndex,
) bool {
    const l = extractCalcArgStaticNumberInfo(ast, ctx, lhs) orelse return false;
    const r = extractCalcArgStaticNumberInfo(ast, ctx, rhs) orelse return false;

    if (l.unit_id == .none or r.unit_id == .none) return false;

    const lu = ctx.pool.get(l.unit_id);
    const ru = ctx.pool.get(r.unit_id);
    if (std.mem.eql(u8, lu, ru)) return false;

    const l_is_percent = std.mem.eql(u8, lu, "%");
    const r_is_percent = std.mem.eql(u8, ru, "%");
    if (l_is_percent != r_is_percent) return true;

    // Units known not to go together are for the arithmetic to refuse.
    _ = units.canonicalComparableFactorCi(lu) orelse return true;
    _ = units.canonicalComparableFactorCi(ru) orelse return true;
    return false;
}

fn calcArgMathOpText(op: AstBinOp) ?[]const u8 {
    return switch (op) {
        .add => " + ",
        .sub => " - ",
        else => null,
    };
}

fn calcArgNodeNeedsRuntimeInterpolation(ast: *const ast_flat.Ast, node: NodeIndex) bool {
    if (node == .none) return false;
    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_variable => true,
        .expr_namespaced_var => true,
        .expr_interp, .expr_string_interp, .expr_text_template => true,
        .expr_unary_op => blk: {
            const off: ExtraIndex = n.payload;
            const operand: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            break :blk calcArgNodeNeedsRuntimeInterpolation(ast, operand);
        },
        .expr_paren => calcArgNodeNeedsRuntimeInterpolation(ast, @fromBackingInt(@intCast(n.payload))),
        .expr_binary_op => blk: {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            break :blk calcArgNodeNeedsRuntimeInterpolation(ast, lhs) or
                calcArgNodeNeedsRuntimeInterpolation(ast, rhs);
        },
        .expr_slash_expr => blk: {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            break :blk calcArgNodeNeedsRuntimeInterpolation(ast, lhs) or
                calcArgNodeNeedsRuntimeInterpolation(ast, rhs);
        },
        else => false,
    };
}

fn calcArgCompositeNeedsRuntimeInterpolation(ast: *const ast_flat.Ast, node: NodeIndex) bool {
    if (node == .none) return false;
    const n = ast.getNode(node);
    return switch (n.tag) {
        .expr_paren => calcArgNodeNeedsRuntimeInterpolation(ast, @fromBackingInt(@intCast(n.payload))),
        .expr_binary_op => blk: {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            break :blk calcArgNodeNeedsRuntimeInterpolation(ast, lhs) or
                calcArgNodeNeedsRuntimeInterpolation(ast, rhs);
        },
        .expr_slash_expr => blk: {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            break :blk calcArgNodeNeedsRuntimeInterpolation(ast, lhs) or
                calcArgNodeNeedsRuntimeInterpolation(ast, rhs);
        },
        else => false,
    };
}

fn resolveCalcArgBinaryInterp(
    ast: *const ast_flat.Ast,
    ctx: *Ctx,
    lhs: NodeIndex,
    rhs: NodeIndex,
    op_text: []const u8,
    span: Span,
) ResolveError!ExprIndex {
    const li = try resolveCalcArgInterpPart(ast, ctx, lhs, span);
    const ri = try resolveCalcArgInterpPart(ast, ctx, rhs, span);
    const marker_id = try markCalcInterpText(ctx, "");
    const marker_e = try appendStringLiteralExpr(ctx.prog, ctx.a, marker_id, span);
    const op_id = try ctx.pool.intern(op_text);
    const op_e = try appendStringLiteralExpr(ctx.prog, ctx.a, op_id, span);
    const parts = [_]ExprIndex{ marker_e, li, op_e, ri };
    return try appendInterpExprResolved(ctx, &parts, span, false);
}

fn isSlashListExpr(prog: *const ResolvedProgram, expr: ExprIndex) bool {
    const ex = prog.exprs.items[expr];
    if (ex.kind != .list) return false;
    const l = prog.list_exprs.items[ex.payload];
    return l.separator == .slash;
}

/// Expose for compiler: used to decide whether `emit_decl`'s value came
/// directly from a syntactic `a/b` slash list (preserve in output) vs. an
/// indirection (function return, if() branch, variable ref -- coerce).
pub fn isDirectSlashListValueExpr(prog: *const ResolvedProgram, expr: ExprIndex) bool {
    return isSlashListExpr(prog, expr);
}

const ParsedNonEmptyLine = struct {
    raw: []const u8,
    trimmed: []const u8,
};

fn nextNonEmptyLine(text: []const u8, cursor: *usize) ?ParsedNonEmptyLine {
    while (cursor.* < text.len) {
        while (cursor.* < text.len and (text[cursor.*] == '\n' or text[cursor.*] == '\r')) : (cursor.* += 1) {}
        const line_start = cursor.*;
        while (cursor.* < text.len and text[cursor.*] != '\n' and text[cursor.*] != '\r') : (cursor.* += 1) {}
        const raw_line = text[line_start..cursor.*];
        const trimmed = std.mem.trim(u8, raw_line, " \t");
        if (trimmed.len != 0) return .{ .raw = raw_line, .trimmed = trimmed };
    }
    return null;
}

fn leadingIndentColumns(line: []const u8) usize {
    var cols: usize = 0;
    for (line) |c| {
        switch (c) {
            ' ' => cols += 1,
            '\t' => cols += 4,
            else => break,
        }
    }
    return cols;
}

/// How a declaration value is written when it is a single dynamic term:
/// `$x` or `ns.$x`, `#{...}`, or `name(...)`.
fn valueSourceSingleDynamicKind(value_source: []const u8) enum { none, interpolation, other } {
    var trimmed = std.mem.trim(u8, value_source, " \t\r\n");
    // Parentheses around the whole value group it and change nothing.
    while (trimmed.len >= 2 and trimmed[0] == '(' and matchingParenthesis(trimmed) == trimmed.len - 1) {
        trimmed = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    }
    if (trimmed.len == 0) return .none;
    if (std.mem.startsWith(u8, trimmed, "#{")) {
        return if (valueSourceMixesInterpolation(trimmed)) .none else .interpolation;
    }
    var i: usize = 0;
    while (i < trimmed.len and (std.ascii.isAlphanumeric(trimmed[i]) or trimmed[i] == '-' or trimmed[i] == '_' or trimmed[i] == '.' or trimmed[i] == '$')) i += 1;
    if (i == trimmed.len) return if (std.mem.indexOfScalar(u8, trimmed, '$') != null) .other else .none;
    if (i == 0 or trimmed[i] != '(') return .none;
    // The call's closing parenthesis has to end the value.
    var depth: usize = 0;
    var in_string: u8 = 0;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => depth += 1,
            ')' => {
                depth -|= 1;
                if (depth == 0) return if (i + 1 == trimmed.len) .other else .none;
            },
            else => {},
        }
    }
    return .none;
}

/// The index of the `)` that closes the `(` `text` starts with.
fn matchingParenthesis(text: []const u8) ?usize {
    if (!stack_guard.chargeWork(text.len)) return null;
    var depth: usize = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// Whether a declaration value has an interpolation and something else
/// beside it. A value that is one interpolation (`#{$value}`) does not.
fn valueSourceMixesInterpolation(value_source: []const u8) bool {
    const trimmed = std.mem.trim(u8, value_source, " \t\r\n");
    const first = std.mem.indexOf(u8, trimmed, "#{") orelse return false;
    if (first != 0) return true;
    const end = interpolationEnd(trimmed, 2) orelse return true;
    return end + 1 != trimmed.len;
}

/// The index of the `}` that closes the interpolation whose content starts
/// at `start`. A brace in a string or a `/* */` comment inside it is text.
fn interpolationEnd(source: []const u8, start: usize) ?usize {
    var depth: usize = 1;
    var in_string: u8 = 0;
    var i = start;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            // `//` is left alone: it is part of a URL more often than
            // it starts a comment here.
            '/' => if (i + 1 < source.len and source[i + 1] == '*') {
                i = (std.mem.indexOfPos(u8, source, i + 2, "*/") orelse return null) + 1;
            },
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// Whether a number such as `0.5` is written outside every `#{...}` and
/// outside strings and function arguments.
fn valueSourceHasZeroDecimalOutsideInterpolation(value_source: []const u8) bool {
    // The depth inside functions other than calculations; a number there
    // is not shortened.
    var paren_depth: usize = 0;
    var calc_depth: usize = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < value_source.len) : (i += 1) {
        const c = value_source[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '#' and i + 1 < value_source.len and value_source[i + 1] == '{') {
            i = interpolationEnd(value_source, i + 2) orelse return false;
            continue;
        }
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => {
                var name_start = i;
                while (name_start > 0 and (std.ascii.isAlphanumeric(value_source[name_start - 1]) or value_source[name_start - 1] == '-')) name_start -= 1;
                const name = value_source[name_start..i];
                if (paren_depth == 0 and (css_utils.isCalculationFunctionName(name) or (name.len == 0 and calc_depth != 0))) {
                    calc_depth += 1;
                } else {
                    paren_depth += 1;
                }
            },
            ')' => if (paren_depth != 0) {
                paren_depth -= 1;
            } else {
                calc_depth -|= 1;
            },
            '0' => if (paren_depth == 0 and i + 2 < value_source.len and value_source[i + 1] == '.' and
                std.ascii.isDigit(value_source[i + 2]) and
                (i == 0 or !(std.ascii.isAlphanumeric(value_source[i - 1]) or value_source[i - 1] == '.' or value_source[i - 1] == '_' or value_source[i - 1] == '-')))
            {
                return true;
            },
            // `.5` is written `0.5` in expanded output.
            '.' => if (paren_depth == 0 and i + 1 < value_source.len and std.ascii.isDigit(value_source[i + 1]) and
                (i == 0 or !(std.ascii.isAlphanumeric(value_source[i - 1]) or value_source[i - 1] == '_' or value_source[i - 1] == '-')))
            {
                return true;
            },
            else => {},
        }
    }
    return false;
}

fn sourceSliceHasTopLevelComma(text: []const u8) bool {
    var paren_depth: u32 = 0;
    var bracket_depth: u32 = 0;
    var brace_depth: u32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => paren_depth += 1,
            ')' => {
                if (paren_depth > 0) paren_depth -= 1;
            },
            '[' => bracket_depth += 1,
            ']' => {
                if (bracket_depth > 0) bracket_depth -= 1;
            },
            '{' => brace_depth += 1,
            '}' => {
                if (brace_depth > 0) brace_depth -= 1;
            },
            ',' => {
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Requirements quick check for `sourceSpanLooksLikeBareMultilineComma`. declaration value
/// If raw text does not contain `,`, the end of the declaration start line cannot also be `,`
/// (Even in the `b: c,\n d` form of sass syntax, the value span is `c,...d` and includes `,`).
/// You can skip all line scans by confirming false for plain CSS-heavy inputs.
/// Aim for hot where `sourceSpanLooksLikeBareMultilineComma` accounted for perf flat 15%.
fn rawValueLooksLikeTrailingCommaCandidate(raw_val: []const u8) bool {
    return std.mem.indexOfScalar(u8, raw_val, ',') != null;
}

fn sourceSpanLooksLikeBareMultilineComma(ctx: *Ctx, span: Span) bool {
    const text = ctx.ast.source;
    const start: usize = @min(@as(usize, @intCast(span.start)), text.len);
    if (start >= text.len) return false;
    // It is about the line, which may hold a whole minified file.
    const known = &ctx.multiline_comma_line;
    if (known.source.ptr != text.ptr or known.source.len != text.len or start < known.start or start > known.end) known.* = readMultilineCommaLine(text, start);
    return known.result;
}

/// What `sourceSpanLooksLikeBareMultilineComma` found out about the line from
/// `start` to `end` of `source`.
const MultilineCommaLine = struct { source: []const u8 = "", start: usize = 0, end: usize = 0, result: bool = false };

fn readMultilineCommaLine(text: []const u8, start: usize) MultilineCommaLine {
    var line_start = start;
    while (line_start > 0 and text[line_start - 1] != '\n' and text[line_start - 1] != '\r') : (line_start -= 1) {}
    var line_end = start;
    while (line_end < text.len and text[line_end] != '\n' and text[line_end] != '\r') : (line_end += 1) {}

    return .{ .source = text, .start = line_start, .end = line_end, .result = lineLooksLikeBareMultilineComma(text, line_start, line_end) };
}

fn lineLooksLikeBareMultilineComma(text: []const u8, line_start: usize, line_end: usize) bool {
    const line_raw = text[line_start..line_end];
    const line_trimmed = std.mem.trim(u8, line_raw, " \t");
    if (line_trimmed.len == 0) return false;
    const colon = std.mem.indexOfScalar(u8, line_trimmed, ':') orelse return false;
    const value_part = std.mem.trim(u8, line_trimmed[colon + 1 ..], " \t");
    if (value_part.len == 0 or value_part[value_part.len - 1] != ',') return false;
    if (std.mem.indexOfScalar(u8, value_part, '(') != null or std.mem.indexOfScalar(u8, value_part, ')') != null) return false;

    var cursor = line_end;
    while (cursor < text.len and (text[cursor] == '\n' or text[cursor] == '\r')) : (cursor += 1) {}
    const next_line = nextNonEmptyLine(text, &cursor) orelse return false;

    const current_indent = leadingIndentColumns(line_raw);
    const next_indent = leadingIndentColumns(next_line.raw);
    if (next_indent <= current_indent) return false;
    if (std.mem.indexOfScalar(u8, next_line.trimmed, ':') != null) return false;
    return true;
}

fn declarationSourceHasHorizontalWhitespaceAfterColon(text: []const u8, span: Span) bool {
    const start: usize = @min(@as(usize, @intCast(span.start)), text.len);
    const end: usize = @min(@as(usize, @intCast(span.end)), text.len);
    if (end <= start) return false;
    const slice = text[start..end];
    const colon = css_utils.findDeclarationColon(slice) orelse return false;
    const next = colon + 1;
    return next < slice.len and (slice[next] == ' ' or slice[next] == '\t');
}

fn declarationSourceHasWhitespaceAfterColon(text: []const u8, span: Span) bool {
    const start: usize = @min(@as(usize, @intCast(span.start)), text.len);
    const end: usize = @min(@as(usize, @intCast(span.end)), text.len);
    if (end <= start) return false;
    const slice = text[start..end];
    const colon = css_utils.findDeclarationColon(slice) orelse return false;
    const next = colon + 1;
    return next < slice.len and std.ascii.isWhitespace(slice[next]);
}

fn appendListExprFromElems(
    ctx: *Ctx,
    elems: []const ExprIndex,
    separator: ListSeparator,
    bracketed: bool,
    is_map: bool,
    slash_coercible: bool,
    span: Span,
) !ExprIndex {
    const estart: u32 = @intCast(ctx.prog.list_elems.items.len);
    try ctx.prog.list_elems.appendSlice(ctx.a, elems);
    const lidx: u32 = @intCast(ctx.prog.list_exprs.items.len);
    try ctx.prog.list_exprs.append(ctx.a, .{
        .elem_start = estart,
        .elem_count = @intCast(elems.len),
        .separator = separator,
        .bracketed = bracketed,
        .is_map = is_map,
        .slash_coercible = slash_coercible,
    });
    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .list, .payload = lidx, .span = span });
}

fn resolveList(
    ast: *const ast_flat.Ast,
    ctx: *Ctx,
    children: []const NodeIndex,
    separator: ListSeparator,
    bracketed: bool,
    span: Span,
) !ExprIndex {
    // NOTE:
    // A child can itself be a list expression, and resolving that child
    // appends into `prog.list_elems`.  So we must not capture `estart`
    // before recursive `resolveExpr` calls, otherwise nested lists make the
    // parent list point at the wrong element window.
    var elems: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer elems.deinit(ctx.a);
    try elems.ensureTotalCapacity(ctx.a, children.len);
    const in_calculation = separator == .space and (ctx.in_calculation_args or ctx.calc_arg_mode);
    for (children) |ch| {
        const e = try resolveExpr(ast, ctx, ch);
        const child = ast.getNode(ch);
        if (in_calculation and child.tag == .expr_paren) {
            const inner_tag = ast.getNode(@fromBackingInt(@intCast(child.payload))).tag;
            if (inner_tag == .expr_binary_op or inner_tag == .expr_slash_expr) {
                try elems.append(ctx.a, try appendUnaryResolvedExpr(ctx, e, .calc_list_paren, .{ .start = child.span_start, .end = child.span_end }));
                continue;
            }
        }
        try elems.append(ctx.a, e);
    }
    var effective_separator = separator;
    if (!bracketed and effective_separator == .comma and children.len == 0) {
        effective_separator = .undecided;
    }
    return try appendListExprFromElems(ctx, elems.items, effective_separator, bracketed, false, false, span);
}

/// Closing `}` for `#{ ... }`, honoring nested `#{`, strings, and `//` / `/* */` comments.
fn findInterpExprEnd(text: []const u8, inner_start: usize) ?usize {
    var depth: u32 = 1;
    var p = inner_start;
    while (p < text.len) {
        if (p + 1 < text.len and text[p] == '#' and text[p + 1] == '{') {
            depth += 1;
            p += 2;
            continue;
        }
        if (text[p] == '}') {
            depth -= 1;
            if (depth == 0) return p;
            p += 1;
            continue;
        }
        if (text[p] == '"' or text[p] == '\'') {
            const quote = text[p];
            p += 1;
            while (p < text.len) {
                if (text[p] == '\\' and p + 1 < text.len) {
                    p += 2;
                    continue;
                }
                if (text[p] == quote) {
                    p += 1;
                    break;
                }
                p += 1;
            }
            continue;
        }
        if (p + 1 < text.len and text[p] == '/' and text[p + 1] == '/') {
            p += 2;
            while (p < text.len and text[p] != '\n') p += 1;
            continue;
        }
        if (p + 1 < text.len and text[p] == '/' and text[p + 1] == '*') {
            p += 2;
            while (p + 1 < text.len) {
                if (text[p] == '*' and text[p + 1] == '/') {
                    p += 2;
                    break;
                }
                p += 1;
            }
            continue;
        }
        p += 1;
    }
    return null;
}

fn interpolationStartEscaped(text: []const u8, hash_pos: usize) bool {
    var bs_count: usize = 0;
    var p = hash_pos;
    while (p > 0 and text[p - 1] == '\\') : (p -= 1) {
        bs_count += 1;
    }
    return (bs_count % 2) == 1;
}

fn findNextInterpolationStart(text: []const u8, start: usize) ?usize {
    var i = start;
    while (i + 1 < text.len) : (i += 1) {
        if (text[i] != '#' or text[i + 1] != '{') continue;
        if (interpolationStartEscaped(text, i)) continue;
        return i;
    }
    return null;
}

fn textHasRealInterpolationOutsideSkips(text: []const u8) bool {
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];

        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }

        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }

        if (c == '/' and i + 1 < text.len) {
            if (text[i + 1] == '*') {
                i += 2;
                while (i + 1 < text.len) : (i += 1) {
                    if (text[i] == '*' and text[i + 1] == '/') {
                        i += 1;
                        break;
                    }
                }
                continue;
            }
            if (text[i + 1] == '/') {
                i += 2;
                while (i < text.len and text[i] != '\n' and text[i] != '\r') : (i += 1) {}
                continue;
            }
        }

        if (c == '#' and i + 1 < text.len and text[i + 1] == '{' and !interpolationStartEscaped(text, i)) {
            return true;
        }
    }
    return false;
}

fn maxSyntaxDepth(ctx: *const Ctx) u32 {
    const loader = ctx.loader orelse return resource_budget.default_max_syntax_depth;
    const budget = loader.budget orelse return resource_budget.default_max_syntax_depth;
    return budget.limits.max_syntax_depth;
}

/// A failed re-parse of source text is a Sass error unless a limit stopped it.
fn subParseError(err: anyerror) ResolveError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (resource_budget.isLimitError(err)) return @errorCast(err);
    return error.SassError;
}

/// The media query being resolved when it is a copy of the source, of the
/// same length, and where in the source it starts.
threadlocal var media_query_origin: ?struct { ptr: usize, len: usize, base: u32 } = null;

/// `resolveMediaPreludeExpr` of `text`, a copy of what the source holds at
/// `base` when `base` is given.
fn resolveMediaPreludeExprAt(ctx: *Ctx, text: []const u8, span: Span, base: ?u32) ResolveError!ExprIndex {
    const saved = media_query_origin;
    media_query_origin = if (base) |b| .{ .ptr = @intFromPtr(text.ptr), .len = text.len, .base = b } else null;
    defer media_query_origin = saved;
    return resolveMediaPreludeExpr(ctx, text, span);
}

/// Where `text` leaves the nesting it starts in, or meets `stop` outside
/// any nesting: quotes, comments, interpolation, and brackets are skipped.
fn scanToCloserOrByte(text: []const u8, start: usize, stop: ?u8) ?usize {
    var depth: u32 = 0;
    var p = start;
    while (p < text.len) {
        const c = text[p];
        if (c == '\\') {
            p += 2;
            continue;
        }
        if (c == '"' or c == '\'') {
            p += 1;
            while (p < text.len and text[p] != c) {
                if (text[p] == '#' and p + 1 < text.len and text[p + 1] == '{') {
                    p = (findInterpExprEnd(text, p + 2) orelse return null) + 1;
                } else {
                    p += if (text[p] == '\\') 2 else 1;
                }
            }
            p += 1;
            continue;
        }
        if (c == '/' and p + 1 < text.len and text[p + 1] == '*') {
            const end = std.mem.indexOfPos(u8, text, p + 2, "*/") orelse return null;
            p = end + 2;
            continue;
        }
        if (c == '/' and p + 1 < text.len and text[p + 1] == '/') {
            p = std.mem.indexOfAnyPos(u8, text, p + 2, "\n\r\x0c") orelse return null;
            continue;
        }
        if (c == '#' and p + 1 < text.len and text[p + 1] == '{') {
            const end = findInterpExprEnd(text, p + 2) orelse return null;
            p = end + 1;
            continue;
        }
        if (c == '(' or c == '[') {
            depth += 1;
        } else if (c == ')' or c == ']') {
            if (depth == 0) return if (c == ')') p else null;
            depth -= 1;
        } else if (depth == 0 and stop != null and c == stop.?) {
            return p;
        }
        p += 1;
    }
    return null;
}

/// The query of an `@at-root`, `(<expression>)` or
/// `(<expression>: <expression>)`, as the text its expressions give: the
/// official CLI reads that text as the query when the rule runs.
fn resolveAtRootQueryExpr(ctx: *Ctx, raw: []const u8, span: Span) ResolveError!ExprIndex {
    const source = ctx.ast.source;
    const base: ?u32 = blk: {
        if (span.start > source.len or span.end > source.len or span.end < span.start) break :blk null;
        const at = std.mem.indexOf(u8, source[span.start..span.end], raw) orelse break :blk null;
        break :blk span.start + @as(u32, @intCast(at));
    };
    const fail = struct {
        fn at(message: []const u8, b: ?u32, offset: usize) ResolveError {
            error_format.setContextMessage(message);
            if (b) |start| {
                // Sass points at where it stopped reading, an empty span.
                const pos = start + @as(u32, @intCast(offset));
                error_format.recordErrorSpan(pos, pos, 0);
            }
            return error.SassError;
        }
    };
    const ws = " \t\r\n\x0c";
    std.debug.assert(raw.len > 0 and raw[0] == '(');
    const close = scanToCloserOrByte(raw, 1, null) orelse {
        const first = std.mem.indexOfNonePos(u8, raw, 1, ws) orelse raw.len;
        return fail.at("Expected expression.", base, @min(first + 1, raw.len));
    };
    if (std.mem.indexOfNonePos(u8, raw, close + 1, ws)) |extra| {
        return fail.at("expected \"{\".", base, extra);
    }
    const colon = scanToCloserOrByte(raw[0..close], 1, ':');

    const saved = sub_expr_closer_message;
    sub_expr_closer_message = "expected \")\".";
    defer sub_expr_closer_message = saved;
    const saved_allow_unknown_var = ctx.allow_unknown_var_literal;
    ctx.allow_unknown_var_literal = false;
    defer ctx.allow_unknown_var_literal = saved_allow_unknown_var;

    var parts: [5]ExprIndex = undefined;
    var n: usize = 0;
    parts[n] = try appendRawTextLiteralExpr(ctx.prog, ctx.a, try ctx.pool.intern("("), span);
    n += 1;
    const name_end = colon orelse close;
    const pieces = [_]?[2]usize{ .{ 1, name_end }, if (colon) |c| .{ c + 1, close } else null };
    for (pieces, 0..) |maybe_piece, i| {
        const piece = maybe_piece orelse continue;
        if (i == 1) {
            parts[n] = try appendRawTextLiteralExpr(ctx.prog, ctx.a, try ctx.pool.intern(": "), span);
            n += 1;
        }
        const first = std.mem.indexOfNonePos(u8, raw, piece[0], ws) orelse raw.len;
        if (first >= piece[1]) return fail.at("Expected expression.", base, piece[1]);
        const piece_expr = try parseSubExprAt(ctx, raw[piece[0]..piece[1]], span, if (base) |b| b + @as(u32, @intCast(piece[0])) else null);
        // A value that is no CSS is reported where it is written.
        parts[n] = if (i == 1) try appendUnaryResolvedExpr(ctx, piece_expr, .css_check, span) else piece_expr;
        n += 1;
    }
    parts[n] = try appendRawTextLiteralExpr(ctx.prog, ctx.a, try ctx.pool.intern(")"), span);
    n += 1;
    return try appendInterpExprResolved(ctx, parts[0..n], span, false);
}

/// The official CLI's message for what an expression in parentheses leaves
/// unread, set while such an expression is parsed.
threadlocal var sub_expr_closer_message: ?[]const u8 = null;
/// How long the opener before such an expression is (`#{` is 2), when an
/// expression that is missing is reported there.
threadlocal var sub_expr_opener_len: u32 = 0;

fn parseSubExpr(ctx: *Ctx, inner: []const u8, outer_span: Span) ResolveError!ExprIndex {
    return parseSubExprAt(ctx, inner, outer_span, null);
}

/// `parseSubExpr` of a copy of the text at `base` in the source spans
/// refer to; null when `inner` is a slice of the current source, or is
/// placed at `outer_span`.
fn parseSubExprAt(ctx: *Ctx, inner: []const u8, outer_span: Span, base: ?u32) ResolveError!ExprIndex {
    var sub_ast = ast_flat.Ast.init(ctx.a, inner, .none);
    defer sub_ast.deinit();
    var lexer = lexer_mod.Lexer.init(ctx.a, inner);
    lexer.source_is_fragment = true;
    defer lexer.deinit();
    const tokens = lexer.tokenize() catch return error.SassError;
    var parser = parser_mod.Parser.init(ctx.a, ctx.pool, tokens, inner);
    parser.max_syntax_depth = maxSyntaxDepth(ctx);
    defer parser.deinit();
    parser.pos = 0;
    parser_mod.resetSyntaxHints();
    const expr_root = parser.parseExpression(&sub_ast) catch |err| {
        const hint = parser_mod.takeSyntaxHint();
        if (err == error.OutOfMemory or resource_budget.isLimitError(err)) return subParseError(err);
        // What the parser expected, where the source has the text.
        const source = ctx.ast.source;
        const in_source = @intFromPtr(inner.ptr) >= @intFromPtr(source.ptr) and
            @intFromPtr(inner.ptr) + inner.len <= @intFromPtr(source.ptr) + source.len;
        const placed = base != null or in_source;
        const delta = subSourceDelta(ctx, inner, 0, base);
        // Where the first token of the text is: an expression missing at
        // the start is reported at the opener before the text, when it has
        // one.
        var first: usize = 0;
        while (first < parser.tokens.len) : (first += 1) {
            const t = parser.tokens[first].tag;
            if (t != .whitespace and t != .newline and t != .comment) break;
        }
        const first_start: u32 = if (first < parser.tokens.len) parser.tokens[first].span.start else @intCast(inner.len);
        const message: []const u8 = if (hint) |h| h.message else "Expected expression.";
        if (hint != null or error_format.currentContextMessage() == null) {
            error_format.setContextMessage(message);
            if (placed) {
                const fail_start: u32 = if (hint) |h| @min(h.start, @as(u32, @intCast(inner.len))) else @intCast(inner.len);
                const fail_len: u32 = if (hint) |h| @max(h.end -| h.start, 1) else 1;
                // Only what follows the opener at once is reported there.
                const at_opener = sub_expr_opener_len != 0 and std.mem.eql(u8, message, "Expected expression.") and
                    first_start == 0 and (if (hint != null) fail_start == 0 else parser.pos <= first) and
                    !std.mem.startsWith(u8, inner, "#{");
                const at: i64 = if (at_opener) delta - @as(i64, sub_expr_opener_len) else delta + @as(i64, @max(fail_start, first_start));
                const len: i64 = if (at_opener) sub_expr_opener_len else fail_len;
                if (at >= 0) error_format.recordErrorSpan(@intCast(at), @intCast(at + len), 0);
            }
        }
        return error.SassError;
    };
    var ppos = parser.pos;
    while (ppos < parser.tokens.len) {
        const t = parser.tokens[ppos].tag;
        if (t == .whitespace or t == .newline or t == .comment) {
            ppos += 1;
            continue;
        }
        break;
    }
    if (ppos < parser.tokens.len and parser.tokens[ppos].tag != .eof) {
        // What the expression leaves unread stands where its closer is to.
        if (sub_expr_closer_message) |msg| {
            error_format.setContextMessage(msg);
            const source = ctx.ast.source;
            const in_source = @intFromPtr(inner.ptr) >= @intFromPtr(source.ptr) and
                @intFromPtr(inner.ptr) + inner.len <= @intFromPtr(source.ptr) + source.len;
            if (base != null or in_source) {
                const delta = subSourceDelta(ctx, inner, 0, base);
                const tok = parser.tokens[ppos];
                const start: u32 = @intCast(@as(i64, tok.span.start) + delta);
                error_format.recordErrorSpan(start, start + (tok.span.end - tok.span.start), 0);
            }
        }
        return error.SassError;
    }

    var sub_ctx = Ctx{
        .ast = &sub_ast,
        .pool = ctx.pool,
        .prog = ctx.prog,
        .a = ctx.a,
        .root_alloc = ctx.root_alloc,
        .module_path = ctx.module_path,
        .loader = ctx.loader,
        .static_eval_store = ctx.static_eval_store,
        .color_pool = ctx.color_pool,
        .scopes = ctx.scopes,
        .star_vars = ctx.star_vars,
        .ambiguous_star_vars = ctx.ambiguous_star_vars,
        .star_mixins = ctx.star_mixins,
        .ambiguous_star_mixins = ctx.ambiguous_star_mixins,
        .star_functions = ctx.star_functions,
        .ambiguous_star_functions = ctx.ambiguous_star_functions,
        .star_mixins_have_mixed_alias_keys = ctx.star_mixins_have_mixed_alias_keys,
        .star_functions_have_mixed_alias_keys = ctx.star_functions_have_mixed_alias_keys,
        .star_functions_underscore_keys = ctx.star_functions_underscore_keys,
        .star_functions_underscore_keys_incomplete = ctx.star_functions_underscore_keys_incomplete,
        .star_placeholders = ctx.star_placeholders,
        .star_builtin_fns = ctx.star_builtin_fns,
        .star_builtin_vars = ctx.star_builtin_vars,
        .forward_rules = ctx.forward_rules,
        .next_local_slot = ctx.next_local_slot,
        .in_callable = ctx.in_callable,
        .resolving_callable_default = ctx.resolving_callable_default,
        .deferred_callable_default_use_bindings = ctx.deferred_callable_default_use_bindings,
        .mixin_accepts_content = ctx.mixin_accepts_content,
        .sub_source_delta = subSourceDelta(ctx, inner, 0, base),
        .file_source = ctx.file_source,
        .file_ast = ctx.file_ast orelse ctx.ast,
        // Read only: what has been declared.
        .block_callables = ctx.block_callables,
        .block_statements = ctx.block_statements,
        .callable_default_global_count = ctx.callable_default_global_count,
        .seen_function_decls = ctx.seen_function_decls,
        .seen_mixin_decls = ctx.seen_mixin_decls,
        .visiting_imports = ctx.visiting_imports,
    };
    const expr_base = ctx.prog.exprs.items.len;
    const call_base = ctx.prog.builtin_calls.items.len;
    // The message is for this text alone: what is parsed on the way to its
    // value has its own.
    const saved_closer_message = sub_expr_closer_message;
    sub_expr_closer_message = null;
    defer sub_expr_closer_message = saved_closer_message;
    const saved_opener_len = sub_expr_opener_len;
    sub_expr_opener_len = 0;
    defer sub_expr_opener_len = saved_opener_len;
    // A parameter's default is bound to it.
    const result = if (ctx.resolving_callable_default)
        try resolveBoundExpr(&sub_ast, &sub_ctx, expr_root)
    else
        try resolveExpr(&sub_ast, &sub_ctx, expr_root);
    if (base) |b| {
        shiftSubExprSpans(ctx, b, expr_base, call_base);
    } else {
        rebaseSubExprSpans(ctx, inner, 0, outer_span, expr_base, call_base);
    }
    return result;
}

/// How far the source a sub-parse of `inner` (after `prefix_len` bytes of
/// its own) reads is from the one spans refer to: `base` when it is a copy
/// of the text there in the current source, else from where `inner` lies in
/// the current source. The current source may itself be a sub-parse's.
fn subSourceDelta(ctx: *const Ctx, inner: []const u8, prefix_len: u32, base: ?u32) i64 {
    if (base) |b| return ctx.sub_source_delta + @as(i64, b) - @as(i64, prefix_len);
    const source = ctx.ast.source;
    const src_start = @intFromPtr(source.ptr);
    const inner_start = @intFromPtr(inner.ptr);
    if (inner_start < src_start or inner_start + inner.len > src_start + source.len) return ctx.sub_source_delta;
    return ctx.sub_source_delta + @as(i64, @intCast(inner_start - src_start)) - @as(i64, prefix_len);
}

fn shiftSubExprSpans(ctx: *Ctx, base: u32, expr_base: usize, call_base: usize) void {
    for (ctx.prog.exprs.items[expr_base..]) |*e| {
        e.span.start += base;
        e.span.end += base;
    }
    for (ctx.prog.builtin_calls.items[call_base..]) |*c| {
        if (c.span_start == std.math.maxInt(u32)) continue;
        c.span_start += base;
        c.span_end += base;
    }
}

/// The expressions a sub-parse made are spanned within the text it parsed,
/// which is `inner` after `prefix_len` bytes of its own; place them in the
/// module's source, or at `outer_span` when `inner` is not a slice of it, so
/// diagnostics point at the right place.
fn rebaseSubExprSpans(ctx: *Ctx, inner: []const u8, prefix_len: u32, outer_span: ?Span, expr_base: usize, call_base: usize) void {
    const source = ctx.ast.source;
    const src_start = @intFromPtr(source.ptr);
    const inner_start = @intFromPtr(inner.ptr);
    const within = inner_start >= src_start and inner_start + inner.len <= src_start + source.len;
    if (!within and outer_span == null) return;
    const offset: u32 = if (within) @intCast(inner_start - src_start) else 0;
    for (ctx.prog.exprs.items[expr_base..]) |*e| {
        if (within) {
            e.span.start = (e.span.start -| prefix_len) + offset;
            e.span.end = (e.span.end -| prefix_len) + offset;
        } else {
            e.span = outer_span.?;
        }
    }
    for (ctx.prog.builtin_calls.items[call_base..]) |*c| {
        if (c.span_start == std.math.maxInt(u32)) continue;
        if (within) {
            c.span_start = (c.span_start -| prefix_len) + offset;
            c.span_end = (c.span_end -| prefix_len) + offset;
        } else {
            c.span_start = outer_span.?.start;
            c.span_end = outer_span.?.end;
        }
    }
}

fn isBareVarIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn isBareNamespaceStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '-';
}

fn findNextBareVarReference(text: []const u8, start: usize) ?struct { start: usize, end: usize } {
    var i = start;
    var in_string: u8 = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '\\') {
            // An escaped `$` names no variable.
            i += 1;
            continue;
        }
        if (c == '$') {
            var j = i + 1;
            if (j >= text.len or !isBareVarIdentChar(text[j])) continue;
            while (j < text.len and isBareVarIdentChar(text[j])) : (j += 1) {}
            return .{ .start = i, .end = j };
        }
        if (!isBareNamespaceStart(c)) continue;
        var j = i + 1;
        while (j < text.len and isBareVarIdentChar(text[j])) : (j += 1) {}
        if (j + 2 > text.len or text[j] != '.' or text[j + 1] != '$') continue;
        var k = j + 2;
        if (k >= text.len or !isBareVarIdentChar(text[k])) continue;
        while (k < text.len and isBareVarIdentChar(text[k])) : (k += 1) {}
        return .{ .start = i, .end = k };
    }
    return null;
}

/// Scan the interpolation in `text` (bare `$var` / `ns.$var` when `#{...}` and `allow_bare_vars=true`),
/// Push the literal part and the interpolation expression to `out` in order. Old `appendInterpolatedTextParts` /
/// Consolidated version of `appendInterpTemplateParts`.
fn appendInterpolationParts(ctx: *Ctx, text: []const u8, span: Span, out: *std.ArrayListUnmanaged(ExprIndex), allow_bare_vars: bool) ResolveError!void {
    var i: usize = 0;
    while (i < text.len) {
        const next_interp_start = findNextInterpolationStart(text, i);
        const next_bare = if (allow_bare_vars) findNextBareVarReference(text, i) else null;

        const choose_interp = blk: {
            if (next_interp_start == null and next_bare == null) break :blk false;
            if (next_interp_start != null and next_bare == null) break :blk true;
            if (next_interp_start == null and next_bare != null) break :blk false;
            break :blk next_interp_start.? <= next_bare.?.start;
        };

        if (next_interp_start == null and next_bare == null) {
            if (i < text.len) {
                const lit_id = try ctx.pool.intern(text[i..text.len]);
                try out.append(ctx.a, try appendRawTextLiteralExpr(ctx.prog, ctx.a, lit_id, span));
            }
            break;
        }

        if (choose_interp) {
            const hash_pos = next_interp_start.?;
            if (hash_pos > i) {
                const lit_id = try ctx.pool.intern(text[i..hash_pos]);
                try out.append(ctx.a, try appendRawTextLiteralExpr(ctx.prog, ctx.a, lit_id, span));
            }
            const inner_start = hash_pos + 2;
            const inner_end = findInterpExprEnd(text, inner_start) orelse return error.SassError;
            const saved_allow_unknown_var = ctx.allow_unknown_var_literal;
            ctx.allow_unknown_var_literal = false;
            defer ctx.allow_unknown_var_literal = saved_allow_unknown_var;
            const expr_idx = expr: {
                // What the expression leaves unread stands where `}` is to.
                const saved_closer_message = sub_expr_closer_message;
                sub_expr_closer_message = "expected \"}\".";
                defer sub_expr_closer_message = saved_closer_message;
                const saved_opener_len = sub_expr_opener_len;
                sub_expr_opener_len = 2;
                defer sub_expr_opener_len = saved_opener_len;
                // Text the source holds as it is gives its expressions the
                // places they have there.
                const source = ctx.ast.source;
                const base: ?u32 = if (span.start <= source.len and text.len <= source.len - span.start and
                    std.mem.eql(u8, source[span.start..][0..text.len], text))
                    span.start + @as(u32, @intCast(inner_start))
                else
                    null;
                break :expr try parseSubExprAt(ctx, text[inner_start..inner_end], span, base);
            };
            try out.append(ctx.a, expr_idx);
            i = inner_end + 1;
            continue;
        }

        const bare = next_bare.?;
        if (bare.start > i) {
            const lit_id = try ctx.pool.intern(text[i..bare.start]);
            try out.append(ctx.a, try appendRawTextLiteralExpr(ctx.prog, ctx.a, lit_id, span));
        }
        const expr_idx = try parseSubExpr(ctx, text[bare.start..bare.end], span);
        try out.append(ctx.a, expr_idx);
        i = bare.end;
    }
}

fn appendCalcLiteralTextPart(ctx: *Ctx, out: *std.ArrayListUnmanaged(ExprIndex), text: []const u8, span: Span) ResolveError!void {
    if (text.len == 0) return;
    const normalized = calc_utils.simplifyInterpolatedCalcLiteralChunk(ctx.a, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer if (normalized) |buf| ctx.a.free(buf);
    const literal = normalized orelse text;
    const lit_id = try ctx.pool.intern(literal);
    try out.append(ctx.a, try appendRawTextLiteralExpr(ctx.prog, ctx.a, lit_id, span));
}

fn isSimpleSlashNumberToken(text: []const u8) bool {
    const raw = std.mem.trim(u8, text, " \t\r\n");
    if (raw.len == 0) return false;
    var i: usize = 0;
    if (raw[i] == '+' or raw[i] == '-') {
        i += 1;
        if (i >= raw.len) return false;
    }
    var saw_digit = false;
    if (i < raw.len and raw[i] == '.') {
        i += 1;
        while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) saw_digit = true;
    } else {
        while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) saw_digit = true;
        if (i < raw.len and raw[i] == '.') {
            i += 1;
            while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) saw_digit = true;
        }
    }
    if (!saw_digit) return false;
    if (i < raw.len and (raw[i] == 'e' or raw[i] == 'E')) {
        const exp_start = i;
        i += 1;
        if (i < raw.len and (raw[i] == '+' or raw[i] == '-')) i += 1;
        const digits_start = i;
        while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) {}
        if (i == digits_start) i = exp_start;
    }
    if (i < raw.len and raw[i] == '%') i += 1 else {
        while (i < raw.len and (std.ascii.isAlphabetic(raw[i]) or raw[i] == '_' or raw[i] == '-')) : (i += 1) {}
    }
    return i == raw.len;
}

fn appendCompactTrimmed(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    try out.appendSlice(allocator, std.mem.trim(u8, text, " \t\r\n"));
}

fn preservedCalcSlashInterpolationLiteral(ctx: *Ctx, text: []const u8) ResolveError!?[]const u8 {
    const raw = std.mem.trim(u8, text, " \t\r\n");
    if (raw.len == 0) return null;
    var depth: u32 = 0;
    var slash_pos: ?usize = null;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')') {
            if (depth == 0) return null;
            depth -= 1;
            continue;
        }
        if (depth == 0 and c == '/') {
            if (slash_pos != null) return null;
            slash_pos = i;
        } else if (depth == 0 and (c == '+' or c == '*' or c == ',' or c == '[' or c == ']' or c == '{' or c == '}')) {
            return null;
        } else if (depth == 0 and c == '-') {
            const prev = if (i == 0) 0 else raw[i - 1];
            if (i != 0 and prev != 'e' and prev != 'E' and prev != ' ' and prev != '\t' and prev != '\r' and prev != '\n') return null;
        }
    }
    const slash = slash_pos orelse return null;
    const left = raw[0..slash];
    const right = raw[slash + 1 ..];
    if (!isSimpleSlashNumberToken(left) or !isSimpleSlashNumberToken(right)) return null;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(ctx.a);
    try out.appendSlice(ctx.a, calc_interp_preserve_start);
    try appendCompactTrimmed(&out, ctx.a, left);
    try out.appendSlice(ctx.a, calc_interp_preserve_slash);
    try appendCompactTrimmed(&out, ctx.a, right);
    try out.appendSlice(ctx.a, calc_interp_preserve_end);
    return try out.toOwnedSlice(ctx.a);
}

/// Split an interpolated `calc()` argument like `appendInterpolationParts()`,
/// but let complete literal-only multiplicative terms simplify before runtime
/// interpolation concatenates the pieces. This keeps the existing calc marker
/// boundary while matching official Sass CLI for `calc(#{$x} + 4px * 2)` without
/// simplifying `calc(#{$x} * 2)`.
fn appendCalcInterpolationParts(ctx: *Ctx, text: []const u8, span: Span, out: *std.ArrayListUnmanaged(ExprIndex)) ResolveError!void {
    var i: usize = 0;
    while (i < text.len) {
        const next_interp_start = findNextInterpolationStart(text, i);
        if (next_interp_start == null) {
            try appendCalcLiteralTextPart(ctx, out, text[i..text.len], span);
            break;
        }

        const hash_pos = next_interp_start.?;
        if (hash_pos > i) {
            try appendCalcLiteralTextPart(ctx, out, text[i..hash_pos], span);
        }
        const inner_start = hash_pos + 2;
        const inner_end = findInterpExprEnd(text, inner_start) orelse return error.SassError;
        const saved_allow_unknown_var = ctx.allow_unknown_var_literal;
        ctx.allow_unknown_var_literal = false;
        defer ctx.allow_unknown_var_literal = saved_allow_unknown_var;
        const inner = text[inner_start..inner_end];
        if (try preservedCalcSlashInterpolationLiteral(ctx, inner)) |literal| {
            defer ctx.a.free(literal);
            try appendLiteralExprPart(ctx, out, literal, span);
        } else {
            const preserve_wrapped_interpolation = hash_pos > 0 and text[hash_pos - 1] == '(' and
                inner_end + 1 < text.len and text[inner_end + 1] == ')';
            if (preserve_wrapped_interpolation) try appendLiteralExprPart(ctx, out, calc_interp_preserve_start, span);
            const expr_idx = try parseSubExpr(ctx, inner, span);
            try out.append(ctx.a, expr_idx);
            if (preserve_wrapped_interpolation) try appendLiteralExprPart(ctx, out, calc_interp_preserve_end, span);
        }
        i = inner_end + 1;
    }
}

fn unwrapInterpolatedCalcOuterParensText(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '(' or trimmed[trimmed.len - 1] != ')') return text;
    const close = findMatchingParenSimple(trimmed, 0) orelse return text;
    if (close != trimmed.len - 1) return text;
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    if (std.mem.startsWith(u8, inner, "#{")) {
        const interp_end = findInterpExprEnd(inner, 2) orelse return text;
        if (interp_end + 1 == inner.len) return text;
    }
    if (std.mem.indexOfAny(u8, inner, "+-*/") == null) return text;
    return inner;
}

fn unwrapInterpolatedNestedCalcText(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 6 or !std.ascii.startsWithIgnoreCase(trimmed, "calc(") or trimmed[trimmed.len - 1] != ')') return text;
    const close = findMatchingParenSimple(trimmed, 4) orelse return text;
    if (close != trimmed.len - 1) return text;
    const inner = std.mem.trim(u8, trimmed[5..close], " \t\r\n");
    if (std.mem.startsWith(u8, inner, "#{\"") or std.mem.startsWith(u8, inner, "#{\'")) return text;
    return inner;
}

fn resolveInterpolatedTextExpr(ctx: *Ctx, text: []const u8, span: Span, allow_bare_vars: bool) ResolveError!ExprIndex {
    if (isCssIfCallText(text)) {
        if (try resolveCssIfSyntaxExpr(ctx, text, span)) |expr_idx| {
            return expr_idx;
        }
    }

    if (std.mem.indexOf(u8, text, "#{") == null and (!allow_bare_vars or std.mem.indexOfScalar(u8, text, '$') == null)) {
        const id = try ctx.pool.intern(text);
        return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_string,
            .payload = packLiteralStringPayload(id, false, false),
            .span = span,
        });
    }

    var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer parts.deinit(ctx.a);
    try appendInterpolationParts(ctx, text, span, &parts, allow_bare_vars);
    if (parts.items.len == 0) {
        const empty_id = try ctx.pool.intern("");
        return try appendStringLiteralExpr(ctx.prog, ctx.a, empty_id, span);
    }

    return try appendInterpExprResolved(ctx, parts.items, span, false);
}

fn appendStringLiteralExpr(prog: *ResolvedProgram, alloc: std.mem.Allocator, lit_id: InternId, span: Span) !ExprIndex {
    return appendStringLiteralExprWithQuote(prog, alloc, lit_id, span, false);
}

fn appendStringLiteralExprWithQuote(
    prog: *ResolvedProgram,
    alloc: std.mem.Allocator,
    lit_id: InternId,
    span: Span,
    quoted: bool,
) !ExprIndex {
    return try appendExpr(prog, alloc, .{
        .kind = .literal_string,
        .payload = packLiteralStringPayload(lit_id, quoted, false),
        .span = span,
    });
}

/// Raw-text literal: created from source-text fragments (e.g. interpolation
/// split produces literal chunks between `#{...}` boundaries).
/// Marked with `raw_text` so the compiler does NOT apply the literal_string
/// "&"  ->  load_parent_selector shortcut: the outer nesting resolver must
/// still see the bare `&` character to drive cartesian selector expansion.
fn appendRawTextLiteralExpr(prog: *ResolvedProgram, alloc: std.mem.Allocator, lit_id: InternId, span: Span) !ExprIndex {
    return try appendExpr(prog, alloc, .{
        .kind = .literal_string,
        .payload = packLiteralStringPayloadEx(lit_id, false, false, true),
        .span = span,
    });
}

const InterpCallSourceFlags = struct {
    name_has_interp: bool = false,
    args_have_interp: bool = false,
};

fn analyzeInterpolatedCallSource(text: []const u8) InterpCallSourceFlags {
    var flags: InterpCallSourceFlags = .{};
    var in_string: u8 = 0;
    var saw_lparen = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (!saw_lparen and c == '(') {
            saw_lparen = true;
            continue;
        }
        if (c == '#' and i + 1 < text.len and text[i + 1] == '{') {
            if (saw_lparen) {
                flags.args_have_interp = true;
            } else {
                flags.name_has_interp = true;
            }
            i += 1;
        }
    }
    return flags;
}

fn interpCallSourceFlagsFromSpan(ast: *const ast_flat.Ast, span: Span) InterpCallSourceFlags {
    if (span.start > span.end or span.end > ast.source.len) return .{};
    return analyzeInterpolatedCallSource(ast.source[span.start..span.end]);
}

fn appendInterpExprResolved(
    ctx: *Ctx,
    parts: []const ExprIndex,
    span: Span,
    preserve_quote: bool,
) ResolveError!ExprIndex {
    const pstart: u32 = @intCast(ctx.prog.interp_parts.items.len);
    for (parts) |part_expr| {
        try ctx.prog.interp_parts.append(ctx.a, part_expr);
    }
    const call_flags = interpCallSourceFlagsFromSpan(ctx.ast, span);
    const iidx: u32 = @intCast(ctx.prog.interp_exprs.items.len);
    try ctx.prog.interp_exprs.append(ctx.a, .{
        .part_start = pstart,
        .part_count = @intCast(parts.len),
        .preserve_quote = preserve_quote,
        .source_name_has_interp = call_flags.name_has_interp,
        .source_args_have_interp = call_flags.args_have_interp,
    });
    return try appendExpr(ctx.prog, ctx.a, .{
        .kind = .interp,
        .payload = iidx,
        .span = span,
    });
}

fn markInterpExprErrorOnUndeclaredVar(prog: *ResolvedProgram, expr: ExprIndex) void {
    const ex = prog.exprs.items[expr];
    if (ex.kind != .interp) return;
    prog.interp_exprs.items[ex.payload].error_on_undeclared_var = true;
}

fn appendLiteralExprPart(
    ctx: *Ctx,
    parts: *std.ArrayListUnmanaged(ExprIndex),
    text: []const u8,
    span: Span,
) ResolveError!void {
    return appendLiteralExprPartWithQuote(ctx, parts, text, span, false);
}

fn appendLiteralExprPartWithQuote(
    ctx: *Ctx,
    parts: *std.ArrayListUnmanaged(ExprIndex),
    text: []const u8,
    span: Span,
    quoted: bool,
) ResolveError!void {
    if (text.len == 0) return;
    const lit_id = try ctx.pool.intern(text);
    try parts.append(ctx.a, try appendStringLiteralExprWithQuote(ctx.prog, ctx.a, lit_id, span, quoted));
}

fn appendTextExprParts(
    ctx: *Ctx,
    parts: *std.ArrayListUnmanaged(ExprIndex),
    text: []const u8,
    span: Span,
    allow_bare_vars: bool,
) ResolveError!void {
    if (text.len == 0) return;
    if (std.mem.indexOf(u8, text, "#{") != null or
        (allow_bare_vars and std.mem.indexOfScalar(u8, text, '$') != null))
    {
        try appendInterpolationParts(ctx, text, span, parts, allow_bare_vars);
        return;
    }
    try appendLiteralExprPart(ctx, parts, text, span);
}

fn finishConcatExprParts(
    ctx: *Ctx,
    parts: []const ExprIndex,
    span: Span,
) ResolveError!ExprIndex {
    if (parts.len == 0) {
        const empty_id = try ctx.pool.intern("");
        return try appendStringLiteralExpr(ctx.prog, ctx.a, empty_id, span);
    }
    if (parts.len == 1) return parts[0];

    return try appendInterpExprResolved(ctx, parts, span, false);
}

fn findMatchingBracketSimple(text: []const u8, open_pos: usize) ?usize {
    if (open_pos >= text.len or text[open_pos] != '[') return null;
    var depth: u32 = 1;
    var i = open_pos + 1;
    var in_string: u8 = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '[') {
            depth += 1;
        } else if (c == ']') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn mediaOperandHasTopLevelGroupedSyntax(text: []const u8) bool {
    var i: usize = 0;
    var paren_depth: u32 = 0;
    var bracket_depth: u32 = 0;
    var in_string: u8 = 0;
    var interp_depth: u32 = 0;

    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (interp_depth > 0) {
            switch (c) {
                '{' => interp_depth += 1,
                '}' => {
                    interp_depth -= 1;
                },
                else => {},
            }
            continue;
        }
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '#' => if (i + 1 < text.len and text[i + 1] == '{') {
                interp_depth = 1;
                i += 1;
            },
            '"', '\'' => in_string = c,
            '(' => {
                if (paren_depth == 0 and bracket_depth == 0 and i != 0) return true;
                paren_depth += 1;
            },
            ')' => {
                if (paren_depth > 0) paren_depth -= 1;
            },
            '[' => {
                if (paren_depth == 0 and bracket_depth == 0) return true;
                bracket_depth += 1;
            },
            ']' => {
                if (bracket_depth > 0) bracket_depth -= 1;
            },
            ',' => if (paren_depth == 0 and bracket_depth == 0) return true,
            else => {},
        }
    }

    return false;
}

/// Whether the name or the value of a media feature is evaluated: it is
/// an expression whatever it holds.
fn mediaFeatureOperandNeedsParse(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return trimmed.len != 0 and !media_prelude.isMediaRatioLiteral(trimmed);
}

fn mediaOperandNeedsParse(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (media_prelude.looksLikeMediaLogicalCondition(trimmed) or media_prelude.isMediaRatioLiteral(trimmed)) {
        return false;
    }
    if (std.mem.indexOf(u8, trimmed, "#{") != null or std.mem.indexOfScalar(u8, trimmed, '$') != null) return true;
    if (css_utils.containsArithmeticOp(trimmed) or css_utils.containsTopLevelSlash(trimmed)) return true;
    if (media_prelude.findTopLevelMediaRangeOperator(trimmed) != null) return true;

    if (trimmed[0] == '(') {
        if (findMatchingParenSimple(trimmed, 0)) |close| {
            if (close == trimmed.len - 1) {
                if (stack_guard.overflowed()) return false;
                return mediaOperandNeedsParse(trimmed[1 .. trimmed.len - 1]);
            }
        }
    }
    if (trimmed[0] == '[') {
        if (findMatchingBracketSimple(trimmed, 0)) |close| {
            if (close == trimmed.len - 1) {
                return mediaOperandNeedsParse(trimmed[1 .. trimmed.len - 1]);
            }
        }
    }

    if (mediaOperandHasTopLevelGroupedSyntax(trimmed)) return true;
    return false;
}

fn resolveMediaDynamicOperandExpr(ctx: *Ctx, text: []const u8, span: Span) ResolveError!ExprIndex {
    const trimmed = std.mem.trim(u8, text, " \t\r\n\x0c");
    // In plain CSS `and`, `or`, `not`, and `null` are names.
    if (isPlainCssStylesheetPath(ctx.module_path) and holdsSassKeywordWord(trimmed)) {
        return try appendStringLiteralExpr(ctx.prog, ctx.a, try ctx.pool.intern(trimmed), span);
    }
    const saved = sub_expr_closer_message;
    sub_expr_closer_message = "expected \")\".";
    defer sub_expr_closer_message = saved;
    // Where the operand is in the source, when the query read is a copy
    // of it.
    const base: ?u32 = if (media_query_origin) |origin| blk: {
        const at = @intFromPtr(trimmed.ptr);
        if (at < origin.ptr or at + trimmed.len > origin.ptr + origin.len) break :blk null;
        break :blk origin.base + @as(u32, @intCast(at - origin.ptr));
    } else null;
    return try parseSubExprAt(ctx, trimmed, span, base);
}

/// Whether `and`, `or`, `not`, or `null` is written in `text` as a word of
/// its own outside its strings.
fn holdsSassKeywordWord(text: []const u8) bool {
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\\') {
            i += 2;
            continue;
        }
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            i += 1;
            continue;
        }
        if (isMediaNameByte(c)) {
            const start = i;
            while (i < text.len and isMediaNameByte(text[i])) i += 1;
            const word = text[start..i];
            for ([_][]const u8{ "and", "or", "not", "null" }) |keyword| {
                if (std.mem.eql(u8, word, keyword)) return true;
            }
            continue;
        }
        i += 1;
    }
    return false;
}

fn isMediaNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
}

fn isMediaSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c';
}

/// The official CLI's message for what is written between the conditions of
/// a group when it is neither `and` nor `or` with a parenthesized condition
/// after it, or null when the group is well formed. An interpolation may
/// stand for any part.
fn mediaGroupSyntaxError(group: []const u8) ?[]const u8 {
    var i: usize = 0;
    // Whether a condition is to come: at the start and after a keyword.
    var wants_condition = true;
    // `not` takes one condition, and `and` and `or` do not mix.
    var negated = false;
    var operator: []const u8 = "";
    while (i < group.len) {
        const c = group[i];
        if (isMediaSpace(c)) {
            i += 1;
        } else if (c == '(') {
            if (!wants_condition) return "expected \")\".";
            i = (findMatchingParenSimple(group, i) orelse return null) + 1;
            wants_condition = false;
        } else if (c == '#' and i + 1 < group.len and group[i + 1] == '{') {
            return null;
        } else if (isMediaNameByte(c)) {
            const start = i;
            while (i < group.len and isMediaNameByte(group[i])) i += 1;
            const word = group[start..i];
            if (wants_condition) {
                if (start != 0 or !std.ascii.eqlIgnoreCase(word, "not")) return "expected media condition in parentheses.";
                negated = true;
            } else if (!negated and (std.ascii.eqlIgnoreCase(word, "and") or std.ascii.eqlIgnoreCase(word, "or"))) {
                if (operator.len != 0 and !std.ascii.eqlIgnoreCase(word, operator)) return "expected \")\".";
                if (i == group.len or !isMediaSpace(group[i])) return "Expected whitespace.";
                operator = word;
                wants_condition = true;
            } else return "expected \")\".";
        } else {
            return if (wants_condition) "expected media condition in parentheses." else "expected \")\".";
        }
    }
    return if (wants_condition) "expected media condition in parentheses." else null;
}

/// Appends what is written between the parentheses of a media query to
/// `out`. The parts of a feature go to `out` one by one, so that the space
/// after the colon stays when the value is written as nothing: `(a: )`.
fn resolveMediaParenExpression(ctx: *Ctx, out: *std.ArrayListUnmanaged(ExprIndex), inner: []const u8, span: Span) ResolveError!void {
    if (css_utils.findDeclarationColon(inner)) |colon_pos| {
        const lhs_raw = inner[0..colon_pos];
        if (media_prelude.findTopLevelMediaRangeOperator(lhs_raw) == null) {
            const lhs = std.mem.trim(u8, lhs_raw, " \t\r\n");
            const rhs = std.mem.trim(u8, inner[colon_pos + 1 ..], " \t\r\n");
            if (mediaFeatureOperandNeedsParse(lhs)) {
                try out.append(ctx.a, try resolveMediaDynamicOperandExpr(ctx, lhs, span));
            } else {
                try appendTextExprParts(ctx, out, lhs, span, true);
            }
            try appendLiteralExprPart(ctx, out, ": ", span);
            if (mediaFeatureOperandNeedsParse(rhs)) {
                try out.append(ctx.a, try resolveMediaDynamicOperandExpr(ctx, rhs, span));
            } else {
                try appendTextExprParts(ctx, out, rhs, span, true);
            }
            return;
        }
    } else if (media_prelude.findTopLevelMediaRangeOperator(inner) == null) {
        const trimmed = std.mem.trim(u8, inner, " \t\r\n\x0c");
        if (trimmed.len == 0) return mediaConditionError("Expected expression.");
        if (trimmed.len >= 3 and std.ascii.eqlIgnoreCase(trimmed[0..3], "not")) {
            // `not` is the keyword unless a longer name starts with it.
            const names_more = trimmed.len > 3 and (std.ascii.isAlphanumeric(trimmed[3]) or
                trimmed[3] == '-' or trimmed[3] == '_' or trimmed[3] == '\\' or trimmed[3] >= 0x80);
            if (!names_more) {
                if (!mediaParenHoldsGroup(trimmed)) return mediaConditionError("Expected whitespace.");
            }
        }
        if (mediaParenHoldsGroup(trimmed)) {
            if (mediaGroupSyntaxError(std.mem.trimStart(u8, inner, " \t\r\n\x0c"))) |msg| {
                error_format.setContextMessage(msg);
                return error.SassError;
            }
            // A group of conditions: each one in it is read as a query is.
            try out.append(ctx.a, try resolveMediaPreludeExpr(ctx, trimmed, span));
            return;
        }
        // A condition that is no feature is one expression.
        if (mediaFeatureOperandNeedsParse(trimmed)) {
            try out.append(ctx.a, try resolveMediaDynamicOperandExpr(ctx, trimmed, span));
            return;
        }
    }
    try out.append(ctx.a, try resolveMediaParenText(ctx, inner, span));
}

fn mediaConditionError(comptime msg: []const u8) ResolveError {
    error_format.setContextMessage(msg);
    return error.SassError;
}

/// Whether what is written between two parentheses is a group of
/// conditions and no expression: it starts with a parenthesis or with `not`
/// and whitespace.
fn mediaParenHoldsGroup(trimmed: []const u8) bool {
    if (trimmed.len == 0) return false;
    if (trimmed[0] == '(') return true;
    return trimmed.len > 3 and std.ascii.eqlIgnoreCase(trimmed[0..3], "not") and isMediaSpace(trimmed[3]);
}

/// `text` with every comment of the source taken out of it, spaces in its
/// place. A comment starts in no string, no interpolation, and no unquoted
/// URL, and one that ends with its line only in parentheses. Returns `text` itself when it holds none; one that never ends stays.
fn stripMediaSourceComments(a: std.mem.Allocator, text: []const u8) ResolveError![]const u8 {
    if (std.mem.indexOf(u8, text, "/*") == null and std.mem.indexOf(u8, text, "//") == null) return text;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var in_string: u8 = 0;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\\' and i + 1 < text.len) {
            try out.appendSlice(a, text[i .. i + 2]);
            i += 2;
            continue;
        }
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
        } else if (c == '"' or c == '\'') {
            in_string = c;
        } else if (c == '#' and i + 1 < text.len and text[i + 1] == '{') {
            const end = findInterpExprEnd(text, i + 2) orelse text.len - 1;
            try out.appendSlice(a, text[i .. end + 1]);
            i = end + 1;
            continue;
        } else if (css_utils.unquotedUrlClose(text, i)) |close| {
            try out.appendSlice(a, text[i .. close + 1]);
            i = close + 1;
            continue;
        } else if (c == '/' and i + 1 < text.len and text[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, text, i + 2, "*/")) |end| {
                // As long as the comment, so that what follows stays
                // where the source has it.
                try out.appendNTimes(a, ' ', end + 2 - i);
                i = end + 2;
                continue;
            }
        } else if (c == '/' and i + 1 < text.len and text[i + 1] == '/' and depth != 0) {
            // In parentheses a comment may run to the end of its line.
            const end = std.mem.indexOfAnyPos(u8, text, i + 2, "\n\r\x0c") orelse text.len;
            try out.appendNTimes(a, ' ', end - i);
            i = end;
            continue;
        } else if (c == '(') {
            depth += 1;
        } else if (c == ')') {
            depth -|= 1;
        }
        try out.append(a, c);
        i += 1;
    }
    return try out.toOwnedSlice(a);
}

fn resolveMediaParenText(ctx: *Ctx, inner: []const u8, span: Span) ResolveError!ExprIndex {
    const trimmed_inner = std.mem.trim(u8, inner, " \t\r\n");
    if (trimmed_inner.len == 0) {
        const empty_id = try ctx.pool.intern("");
        return try appendStringLiteralExpr(ctx.prog, ctx.a, empty_id, span);
    }

    if (css_utils.findDeclarationColon(inner)) |colon_pos| {
        const lhs_raw = inner[0..colon_pos];
        if (media_prelude.findTopLevelMediaRangeOperator(lhs_raw) != null) {
            const raw_id = try ctx.pool.intern(trimmed_inner);
            return try appendStringLiteralExpr(ctx.prog, ctx.a, raw_id, span);
        }

        var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
        defer parts.deinit(ctx.a);

        const lhs = std.mem.trim(u8, lhs_raw, " \t\r\n");
        const rhs = std.mem.trim(u8, inner[colon_pos + 1 ..], " \t\r\n");

        if (mediaFeatureOperandNeedsParse(lhs)) {
            try parts.append(ctx.a, try resolveMediaDynamicOperandExpr(ctx, lhs, span));
        } else {
            try appendTextExprParts(ctx, &parts, lhs, span, true);
        }
        try appendLiteralExprPart(ctx, &parts, ": ", span);
        if (mediaFeatureOperandNeedsParse(rhs)) {
            try parts.append(ctx.a, try resolveMediaDynamicOperandExpr(ctx, rhs, span));
        } else {
            try appendTextExprParts(ctx, &parts, rhs, span, true);
        }
        return finishConcatExprParts(ctx, parts.items, span);
    }

    if (media_prelude.findTopLevelMediaRangeOperator(inner) != null) {
        var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
        defer parts.deinit(ctx.a);

        var start: usize = 0;
        var i: usize = 0;
        while (i < inner.len) {
            if (media_prelude.matchTopLevelMediaRangeOperator(inner, i)) |op_len| {
                const operand = std.mem.trim(u8, inner[start..i], " \t\r\n");
                if (mediaFeatureOperandNeedsParse(operand)) {
                    try parts.append(ctx.a, try resolveMediaDynamicOperandExpr(ctx, operand, span));
                } else {
                    try appendTextExprParts(ctx, &parts, operand, span, true);
                }
                try appendLiteralExprPart(ctx, &parts, " ", span);
                try appendLiteralExprPart(ctx, &parts, inner[i .. i + op_len], span);
                try appendLiteralExprPart(ctx, &parts, " ", span);
                i += op_len;
                start = i;
                continue;
            }
            i += 1;
        }

        const operand = std.mem.trim(u8, inner[start..], " \t\r\n");
        if (mediaFeatureOperandNeedsParse(operand)) {
            try parts.append(ctx.a, try resolveMediaDynamicOperandExpr(ctx, operand, span));
        } else {
            try appendTextExprParts(ctx, &parts, operand, span, true);
        }
        return finishConcatExprParts(ctx, parts.items, span);
    }

    if (mediaOperandNeedsParse(trimmed_inner)) {
        return try resolveMediaDynamicOperandExpr(ctx, trimmed_inner, span);
    }

    const raw_id = try ctx.pool.intern(trimmed_inner);
    return try appendStringLiteralExpr(ctx.prog, ctx.a, raw_id, span);
}

fn mediaPreludeNeedsEvaluation(text: []const u8) bool {
    if (std.mem.indexOf(u8, text, "#{") != null or std.mem.indexOfScalar(u8, text, '$') != null) return true;

    var i: usize = 0;
    var in_string: u8 = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 2;
                continue;
            }
            if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            i += 1;
            continue;
        }
        if (c == '(') {
            // What a condition holds is an expression or a group of them.
            return findMatchingParenSimple(text, i) != null;
        }
        i += 1;
    }
    return false;
}

fn resolveMediaPreludeExpr(ctx: *Ctx, text: []const u8, span: Span) ResolveError!ExprIndex {
    // A group in a group is read by this function again.
    try stack_guard.check();
    if (!stack_guard.chargeWork(text.len)) return error.OutOfMemory;
    var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer parts.deinit(ctx.a);

    const has_interpolation = std.mem.indexOf(u8, text, "#{") != null;
    var start: usize = 0;
    var i: usize = 0;
    var in_string: u8 = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 2;
                continue;
            }
            if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            i += 1;
            continue;
        }
        if (i + 1 < text.len and c == '#' and text[i + 1] == '{') {
            const inner_end = findInterpExprEnd(text, i + 2) orelse return error.SassError;
            i = inner_end + 1;
            continue;
        }
        if (c == '(') {
            const close = findMatchingParenSimple(text, i) orelse break;
            if (!has_interpolation) {
                const normalized_prefix = try prelude.normalizeMediaKeywords(ctx.a, text[start..i]);
                defer if (normalized_prefix.ptr != text[start..i].ptr) ctx.a.free(normalized_prefix);
                try appendTextExprParts(ctx, &parts, normalized_prefix, span, true);
            } else {
                try appendTextExprParts(ctx, &parts, text[start..i], span, true);
            }
            try appendLiteralExprPart(ctx, &parts, "(", span);
            try resolveMediaParenExpression(ctx, &parts, text[i + 1 .. close], span);
            try appendLiteralExprPart(ctx, &parts, ")", span);
            i = close + 1;
            start = i;
            continue;
        }
        i += 1;
    }

    if (!has_interpolation) {
        const normalized_tail = try prelude.normalizeMediaKeywords(ctx.a, text[start..]);
        defer if (normalized_tail.ptr != text[start..].ptr) ctx.a.free(normalized_tail);
        try appendTextExprParts(ctx, &parts, normalized_tail, span, true);
    } else {
        try appendTextExprParts(ctx, &parts, text[start..], span, true);
    }
    if (parts.items.len == 1 and std.mem.indexOf(u8, text, "#{") != null) {
        return try appendInterpExprResolved(ctx, parts.items, span, false);
    }
    return finishConcatExprParts(ctx, parts.items, span);
}

/// The index after the comment that starts at `i`, or null when none does.
fn supportsCommentEnd(text: []const u8, i: usize) ?usize {
    if (i + 1 >= text.len or text[i] != '/') return null;
    if (text[i + 1] == '*') return (std.mem.indexOfPos(u8, text, i + 2, "*/") orelse return text.len) + 2;
    if (text[i + 1] == '/') return std.mem.indexOfAnyPos(u8, text, i + 2, "\n\r\x0c") orelse text.len;
    return null;
}

/// The index of the `)` that closes the `(` at `open` in a condition. A
/// parenthesis in a string, an escape, or a comment is none, and the
/// contents of an unquoted URL are text in which no comment starts.
fn supportsParenClose(text: []const u8, open: usize) ?usize {
    var depth: u32 = 0;
    var in_string: u8 = 0;
    var i = open;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            continue;
        }
        if (supportsCommentEnd(text, i)) |end| {
            i = end - 1;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => {
                if (css_utils.unquotedUrlClose(text, i)) |url_close| {
                    if (depth == 0) return url_close;
                    i = url_close;
                    continue;
                }
                depth += 1;
            },
            ')' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// Whether `text` calls a CSS calculation function: one with no namespace
/// that no function of the stylesheet or of a module used `as *` replaces.
fn supportsValueHoldsCalculation(ctx: *Ctx, text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '"' or c == '\'') {
            i += 1;
            while (i < text.len and text[i] != c) : (i += 1) {
                if (text[i] == '\\') i += 1;
            }
            i += 1;
            continue;
        }
        if (c == '(') {
            // The contents of an unquoted URL are text.
            if (css_utils.unquotedUrlClose(text, i)) |url_close| {
                i = url_close + 1;
                continue;
            }
        }
        if (supportsCommentEnd(text, i)) |end| {
            i = end;
            continue;
        }
        if (c == '#' and i + 1 < text.len and text[i + 1] == '{') {
            // An interpolation is evaluated on its own.
            i = (css_utils.interpolationEnd(text, i + 2, 1) orelse return false) + 1;
            continue;
        }
        if (std.ascii.isAlphabetic(c) or c == '-' or c == '_') {
            const start = i;
            while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '-' or text[i] == '_')) i += 1;
            if (i >= text.len or text[i] != '(') continue;
            if (start > 0 and text[start - 1] == '.') continue;
            const name = text[start..i];
            if (!css_utils.isCalculationFunctionName(name)) continue;
            if (lookupIdentifierIdInsensitive(&ctx.prog.function_names, name) != null) continue;
            if (ctx.lookupStarFunction(name) != null) continue;
            if (lookupIdentifierIdInsensitive(&ctx.star_builtin_fns, name) != null) continue;
            return true;
        }
        i += 1;
    }
    return false;
}

fn supportsOperandNeedsEvaluation(ctx: *Ctx, text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (std.mem.indexOf(u8, trimmed, "#{") != null) return true;
    if (std.mem.indexOfScalar(u8, trimmed, '$') != null) return true;
    // A calculation is written as it is, not as its result.
    if (supportsValueHoldsCalculation(ctx, trimmed)) return false;
    return true;
}

/// Where `text` is in the module's source, when it is part of it.
fn sourceOffsetOf(ctx: *Ctx, text: []const u8) ?u32 {
    if (supports_text_origin) |origin| {
        const start = @intFromPtr(origin.text.ptr);
        const pos = @intFromPtr(text.ptr);
        if (pos >= start and pos + text.len <= start + origin.text.len) return origin.base + @as(u32, @intCast(pos - start));
    }
    const source = ctx.ast.source;
    const base = @intFromPtr(source.ptr);
    const pos = @intFromPtr(text.ptr);
    if (pos < base or pos + text.len > base + source.len) return null;
    return @intCast(pos - base);
}

fn resolveSupportsDynamicOperandExpr(ctx: *Ctx, text: []const u8, span: Span) ResolveError!ExprIndex {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) {
        const empty_id = try ctx.pool.intern("");
        return try appendStringLiteralExpr(ctx.prog, ctx.a, empty_id, span);
    }
    if (std.mem.indexOf(u8, trimmed, "#{") != null) {
        if (std.mem.startsWith(u8, trimmed, "#{")) {
            if (findInterpExprEnd(trimmed, 2)) |inner_end| {
                if (inner_end == trimmed.len - 1) {
                    const interp_inner = std.mem.trim(u8, trimmed[2..inner_end], " \t\r\n");
                    if (interp_inner.len > 5 and
                        std.ascii.eqlIgnoreCase(interp_inner[0..4], "calc") and
                        interp_inner[4] == '(')
                    {
                        if (findMatchingParenSimple(interp_inner, 4)) |calc_close| {
                            if (calc_close == interp_inner.len - 1) {
                                const calc_inner = std.mem.trim(u8, interp_inner[5..calc_close], " \t\r\n");
                                return try parseSubExpr(ctx, calc_inner, span);
                            }
                        }
                    }
                }
            }
        }
        // An interpolation is one part of the expression. A calculation
        // is written as it is, so there only the interpolation is
        // evaluated.
        if (!supportsValueHoldsCalculation(ctx, trimmed)) {
            if (parseSubExpr(ctx, trimmed, span)) |expr| {
                return try appendUnaryResolvedExpr(ctx, expr, .css_text, span);
            } else |err| switch (err) {
                error.SassError => {},
                else => return err,
            }
        }
        return try resolveInterpolatedTextExpr(ctx, trimmed, span, true);
    }
    if (supportsValueHoldsCalculation(ctx, trimmed) and std.mem.indexOfScalar(u8, trimmed, '$') != null) {
        return try resolveInterpolatedTextExpr(ctx, trimmed, span, true);
    }
    // The value is written as CSS: a string keeps its quotes.
    return try appendUnaryResolvedExpr(ctx, try parseSubExprAt(ctx, trimmed, span, sourceOffsetOf(ctx, trimmed)), .css_text, span);
}

/// Whether a declaration's value holds nothing but whitespace and comments.
fn supportsValueIsEmpty(value: []const u8) bool {
    var i: usize = 0;
    while (i < value.len) {
        if (std.ascii.isWhitespace(value[i])) {
            i += 1;
        } else if (std.mem.startsWith(u8, value[i..], "/*")) {
            i = (std.mem.indexOfPos(u8, value, i + 2, "*/") orelse return false) + 2;
        } else return false;
    }
    return true;
}

fn resolveSupportsDeclarationExpr(
    ctx: *Ctx,
    inner: []const u8,
    colon_pos: usize,
    span: Span,
) ResolveError!ExprIndex {
    const lhs_raw = inner[0..colon_pos];
    const rhs_raw = inner[colon_pos + 1 ..];
    const lhs = std.mem.trim(u8, lhs_raw, " \t\r\n");
    const rhs = std.mem.trim(u8, rhs_raw, " \t\r\n");
    // A comment may come before the name.
    var name_start: usize = 0;
    while (name_start < lhs.len) {
        if (std.ascii.isWhitespace(lhs[name_start])) {
            name_start += 1;
        } else if (std.mem.startsWith(u8, lhs[name_start..], "/*")) {
            name_start = (std.mem.indexOfPos(u8, lhs, name_start + 2, "*/") orelse break) + 2;
        } else break;
    }
    const is_custom = std.mem.startsWith(u8, lhs[name_start..], "--");

    if (is_custom) {
        if (std.mem.indexOf(u8, inner, "#{") != null or std.mem.indexOfScalar(u8, inner, '$') != null) {
            return try resolveInterpolatedTextExpr(ctx, inner, span, true);
        }
        const raw_id = try ctx.pool.intern(inner);
        return try appendStringLiteralExpr(ctx.prog, ctx.a, raw_id, span);
    }

    // The name is read before the value; neither may be left out.
    if (lhs[name_start..].len == 0) {
        error_format.setContextMessage("Expected identifier.");
        return error.SassError;
    }
    ir_validate.validateSupportsDeclarationName(lhs) catch return error.SassError;
    if (supportsValueIsEmpty(rhs)) {
        error_format.setContextMessage("Expected expression.");
        return error.SassError;
    }
    if (!supportsOperandNeedsEvaluation(ctx, lhs) and !supportsOperandNeedsEvaluation(ctx, rhs)) {
        const raw_id = try ctx.pool.intern(inner);
        return try appendStringLiteralExpr(ctx.prog, ctx.a, raw_id, span);
    }

    var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer parts.deinit(ctx.a);

    if (supportsOperandNeedsEvaluation(ctx, lhs)) {
        try parts.append(ctx.a, try resolveSupportsDynamicOperandExpr(ctx, lhs, span));
    } else {
        try appendTextExprParts(ctx, &parts, lhs, span, false);
    }
    try appendLiteralExprPart(ctx, &parts, ": ", span);
    if (supportsOperandNeedsEvaluation(ctx, rhs)) {
        try parts.append(ctx.a, try resolveSupportsDynamicOperandExpr(ctx, rhs, span));
    } else {
        try appendTextExprParts(ctx, &parts, rhs, span, false);
    }
    return finishConcatExprParts(ctx, parts.items, span);
}

/// The text of a `@supports` condition being read and where the source
/// holds it, when it does.
threadlocal var supports_text_origin: ?struct { text: []const u8, base: u32 } = null;

fn resolveSupportsPreludeExpr(ctx: *Ctx, text: []const u8, span: Span, base: ?u32) ResolveError!ExprIndex {
    const saved_origin = supports_text_origin;
    supports_text_origin = if (base) |b| .{ .text = text, .base = b } else null;
    defer supports_text_origin = saved_origin;
    var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer parts.deinit(ctx.a);
    try appendSupportsPreludeParts(ctx, &parts, text, span);
    return finishConcatExprParts(ctx, parts.items, span);
}

/// Appends the parts of a condition. A nested group adds its parts to the
/// same list, so that its text is not read a second time as a value.
fn appendSupportsPreludeParts(
    ctx: *Ctx,
    parts: *std.ArrayListUnmanaged(ExprIndex),
    text: []const u8,
    span: Span,
) ResolveError!void {
    try stack_guard.check();
    var start: usize = 0;
    var i: usize = 0;
    var in_string: u8 = 0;
    var after_escape = false;
    while (i < text.len) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 2;
                continue;
            }
            if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < text.len) {
            // An escaped character is part of a name.
            i = css_utils.escapeEnd(text, i);
            after_escape = true;
            continue;
        }
        const was_escape = after_escape;
        after_escape = false;
        if (c == '#' and i + 1 < text.len and text[i + 1] == '{') {
            // A parenthesis in an interpolation is its own.
            // Where its end is not found, go on as before.
            i = if (css_utils.interpolationEnd(text, i + 2, 1)) |end| end + 1 else i + 2;
            continue;
        }
        if (supportsCommentEnd(text, i)) |end| {
            // A comment is no part of the condition.
            i = end;
            continue;
        }
        if (c == '(') {
            const is_func = blk: {
                if (i == 0) break :blk false;
                if (was_escape) break :blk true;
                const prev = text[i - 1];
                // A name may end with an interpolation.
                break :blk std.ascii.isAlphanumeric(prev) or prev == '-' or prev == '_' or prev == '}' or prev >= 0x80;
            };
            if (!is_func) {
                const close = supportsParenClose(text, i) orelse break;
                try appendSupportsConditionText(ctx, parts, text[start..i], span);
                try appendLiteralExprPart(ctx, parts, "(", span);
                const inner = text[i + 1 .. close];
                if (css_utils.findDeclarationColon(inner)) |colon_pos| {
                    try parts.append(ctx.a, try resolveSupportsDeclarationExpr(ctx, inner, colon_pos, span));
                } else {
                    try appendSupportsPreludeParts(ctx, parts, inner, span);
                }
                try appendLiteralExprPart(ctx, parts, ")", span);
                i = close + 1;
                start = i;
                continue;
            }
            // The arguments of a function are its own: a parenthesis in
            // them is no group of the condition.
            i = (supportsParenClose(text, i) orelse break) + 1;
            continue;
        }
        i += 1;
    }

    try appendSupportsConditionText(ctx, parts, text[start..], span);
}

/// The text of a condition outside its declarations, which is written as it
/// is: an escape in it stays as written.
fn appendSupportsConditionText(
    ctx: *Ctx,
    parts: *std.ArrayListUnmanaged(ExprIndex),
    text: []const u8,
    span: Span,
) ResolveError!void {
    if (text.len == 0) return;
    if (std.mem.indexOf(u8, text, "#{") != null) return appendTextExprParts(ctx, parts, text, span, false);
    const id = try ctx.pool.intern(text);
    try parts.append(ctx.a, try appendRawTextLiteralExpr(ctx.prog, ctx.a, id, span));
}

const CssIfClause = struct {
    condition: []const u8,
    value: []const u8,
    is_else: bool,
};

const CssIfTokenKind = enum {
    clause,
    op_not,
    op_and,
    op_or,
    op_else,
};

const CssIfToken = struct {
    kind: CssIfTokenKind,
    text: []const u8,
};

fn isCssIfCallText(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 4) return false;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..2], "if")) return false;
    return trimmed[2] == '(';
}

fn isCssIfIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn cssIfKeywordKind(word: []const u8) ?CssIfTokenKind {
    if (std.ascii.eqlIgnoreCase(word, "not")) return .op_not;
    if (std.ascii.eqlIgnoreCase(word, "and")) return .op_and;
    if (std.ascii.eqlIgnoreCase(word, "or")) return .op_or;
    if (std.ascii.eqlIgnoreCase(word, "else")) return .op_else;
    return null;
}

fn isCssIfSyntax(args: []const u8) bool {
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const c = args[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < args.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')') {
            depth -= 1;
            continue;
        }
        if (depth == 0 and c == ':') {
            if (i > 0) {
                var j: usize = i - 1;
                while (j > 0 and (isIdentifierChar(args[j]) or args[j] == '-')) : (j -= 1) {}
                if (j < i and args[j] == '$') {
                    const before_dollar = std.mem.trimEnd(u8, args[0..j], " \t\n\r");
                    if (before_dollar.len == 0) continue;
                }
            }
            return true;
        }
        if (depth == 0 and c == ',') return false;
    }
    return false;
}

fn parseCssIfClause(text: []const u8) CssIfClause {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var ci: usize = 0;
    while (ci < trimmed.len) : (ci += 1) {
        const c = trimmed[ci];
        if (in_string != 0) {
            if (c == '\\' and ci + 1 < trimmed.len) {
                ci += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth == 0 and c == ':') {
            const cond_part = std.mem.trim(u8, trimmed[0..ci], " \t\r\n");
            const val_part = std.mem.trim(u8, trimmed[ci + 1 ..], " \t\r\n");
            return .{
                .condition = cond_part,
                .value = val_part,
                .is_else = std.ascii.eqlIgnoreCase(cond_part, "else"),
            };
        }
    }
    return .{ .condition = trimmed, .value = "", .is_else = false };
}

fn appendCssIfClauseToken(
    alloc: std.mem.Allocator,
    tokens: *std.ArrayListUnmanaged(CssIfToken),
    text: []const u8,
) ResolveError!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) {
        try tokens.append(alloc, .{ .kind = .clause, .text = "" });
        return;
    }
    try tokens.append(alloc, .{ .kind = .clause, .text = trimmed });
}

fn appendNonEmptyCssIfClauseToken(
    alloc: std.mem.Allocator,
    tokens: *std.ArrayListUnmanaged(CssIfToken),
    text: []const u8,
) ResolveError!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return;
    try tokens.append(alloc, .{ .kind = .clause, .text = trimmed });
}

const CssIfCondEval = union(enum) {
    sass_true,
    sass_false,
    css_unknown: ExprIndex,
    sass_expr: ExprIndex,
};

fn tokenizeCssIfCondition(alloc: std.mem.Allocator, text: []const u8) ResolveError!?std.ArrayListUnmanaged(CssIfToken) {
    var tokens: std.ArrayListUnmanaged(CssIfToken) = .empty;
    errdefer tokens.deinit(alloc);

    var depth: i32 = 0;
    var in_string: u8 = 0;
    var chunk_start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 2;
                continue;
            }
            if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            i += 1;
            continue;
        }
        if (c == '(') {
            if (depth == 0 and i > chunk_start) {
                const before = std.mem.trimEnd(u8, text[chunk_start..i], " \t\r\n");
                if (before.len > 0) {
                    const last = before[before.len - 1];
                    if (!isCssIfIdentChar(last) and last != '#' and last != '}') {
                        const start = blk: {
                            var s = i;
                            while (s > chunk_start and
                                (text[s - 1] == ' ' or text[s - 1] == '\t' or text[s - 1] == '\n' or text[s - 1] == '\r'))
                            {
                                s -= 1;
                            }
                            break :blk s;
                        };
                        if (start > chunk_start) return null;
                    }
                }
            }
            depth += 1;
            i += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        if (depth == 0 and std.ascii.isAlphabetic(c)) {
            const word_start = i;
            var word_end = i + 1;
            while (word_end < text.len and isCssIfIdentChar(text[word_end])) : (word_end += 1) {}
            if (cssIfKeywordKind(text[word_start..word_end])) |kind| {
                const prev_ok = word_start == 0 or !isCssIfIdentChar(text[word_start - 1]);
                const next_ok = word_end == text.len or !isCssIfIdentChar(text[word_end]);
                if (prev_ok and next_ok) {
                    if (word_end < text.len and text[word_end] == '(' and kind != .op_else) {
                        return null;
                    }
                    try appendNonEmptyCssIfClauseToken(alloc, &tokens, text[chunk_start..word_start]);
                    try tokens.append(alloc, .{ .kind = kind, .text = text[word_start..word_end] });
                    chunk_start = word_end;
                    i = word_end;
                    continue;
                }
            }
        }
        i += 1;
    }

    try appendCssIfClauseToken(alloc, &tokens, text[chunk_start..]);
    return tokens;
}

/// Note the official CLI's message for a malformed CSS `if()` condition,
/// unless a check nested deeper noted one, and fail.
/// The official CLI's message for the first clause of a CSS `if()` whose
/// condition its grammar rejects.
fn cssIfArgumentsGrammarMessage(args: []const u8) ResolveError!?[]const u8 {
    var depth: usize = 0;
    var in_string: u8 = 0;
    var clause_start: usize = 0;
    var colon: ?usize = null;
    var i: usize = 0;
    while (i <= args.len) : (i += 1) {
        const c: u8 = if (i < args.len) args[i] else ';';
        if (in_string != 0) {
            if (c == '\\') {
                i += 1;
            } else if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => depth += 1,
            ')' => depth -|= 1,
            ':' => if (depth == 0 and colon == null) {
                colon = i;
            },
            ';' => if (depth == 0) {
                if (colon) |at| {
                    if (try CssIfConditionGrammar.message(args[clause_start..at])) |message| return message;
                }
                clause_start = i + 1;
                colon = null;
            },
            else => {},
        }
    }
    return null;
}

/// The grammar of a CSS `if()` condition: `not <group>`, or groups joined
/// by `and` / `or`, where a group is a parenthesized condition or a
/// function call.
const CssIfConditionGrammar = struct {
    s: []const u8,
    i: usize = 0,
    depth: u32 = 0,

    fn message(cond: []const u8) ResolveError!?[]const u8 {
        var g: CssIfConditionGrammar = .{ .s = cond };
        g.skipSpace();
        if (g.eatKeyword("else")) {
            g.skipSpace();
            return if (g.i == g.s.len) null else "expected \":\".";
        }
        if (try g.condition()) |m| return m;
        g.skipSpace();
        return if (g.i < g.s.len) "expected \":\"." else null;
    }

    fn skipSpace(g: *CssIfConditionGrammar) void {
        while (g.i < g.s.len and std.ascii.isWhitespace(g.s[g.i])) g.i += 1;
    }

    fn eatKeyword(g: *CssIfConditionGrammar, word: []const u8) bool {
        if (g.i + word.len > g.s.len or !std.ascii.eqlIgnoreCase(g.s[g.i .. g.i + word.len], word)) return false;
        if (g.i + word.len < g.s.len and isCssIfIdentChar(g.s[g.i + word.len])) return false;
        g.i += word.len;
        return true;
    }

    fn condition(g: *CssIfConditionGrammar) ResolveError!?[]const u8 {
        if (g.eatKeyword("not")) {
            g.skipSpace();
            return try g.group();
        }
        if (try g.group()) |m| return m;
        while (true) {
            const saved = g.i;
            g.skipSpace();
            if (!(g.eatKeyword("and") or g.eatKeyword("or"))) {
                g.i = saved;
                return null;
            }
            g.skipSpace();
            if (try g.group()) |m| return m;
        }
    }

    fn group(g: *CssIfConditionGrammar) ResolveError!?[]const u8 {
        try stack_guard.check();
        if (g.i < g.s.len and g.s[g.i] == '(') {
            if (g.depth >= stack_guard.nestingLimit()) return stack_guard.refuse();
            g.depth += 1;
            defer g.depth -= 1;
            g.i += 1;
            g.skipSpace();
            if (try g.condition()) |m| return m;
            g.skipSpace();
            if (g.i < g.s.len and g.s[g.i] == ')') {
                g.i += 1;
                return null;
            }
            return "expected \")\".";
        }
        const name_start = g.i;
        while (g.i < g.s.len and isCssIfIdentChar(g.s[g.i])) g.i += 1;
        if (g.i == name_start or g.i >= g.s.len or g.s[g.i] != '(') return "expected \"(\".";
        const close = findMatchingParenSimple(g.s, g.i) orelse return "expected \")\".";
        g.i = close + 1;
        return null;
    }
};

test "CSS if diagnostic grammar honors syntax nesting limit" {
    const scope = stack_guard.begin(64 * 1024, 32, null);
    defer scope.end();
    const alloc = std.testing.allocator;
    const nested = try alloc.alloc(u8, 128);
    defer alloc.free(nested);
    @memset(nested[0..64], '(');
    @memset(nested[64..], ')');
    try std.testing.expectError(error.OutOfMemory, CssIfConditionGrammar.message(nested));
    try std.testing.expect(stack_guard.tripped());
}

/// The first condition of a CSS if() that is none, and where in `args` it
/// fails: a name that is no function, or what is no name.
fn cssIfConditionProblem(args: []const u8) ?struct { message: []const u8, offset: usize } {
    var clause_start: usize = 0;
    while (clause_start <= args.len) {
        const clause_end = topLevelIndexOf(args, clause_start, ';') orelse args.len;
        const cond_end = topLevelIndexOf(args[0..clause_end], clause_start, ':') orelse clause_end;
        var i = clause_start;
        while (i < cond_end) {
            const c = args[i];
            if (std.ascii.isWhitespace(c)) {
                i += 1;
                continue;
            }
            if (c == '(') {
                i = (findMatchingParenSimple(args, i) orelse return null) + 1;
                continue;
            }
            if (c == '#' and i + 1 < args.len and args[i + 1] == '{') {
                i = (css_utils.interpolationEnd(args, i + 2, 1) orelse return null) + 1;
                continue;
            }
            if (std.ascii.isAlphabetic(c) or c == '-' or c == '_' or c >= 0x80) {
                const start = i;
                while (i < args.len and (isCssIfIdentChar(args[i]) or args[i] >= 0x80)) i += 1;
                if (i < args.len and args[i] == '(') {
                    i = (findMatchingParenSimple(args, i) orelse return null) + 1;
                    continue;
                }
                if (cssIfKeywordKind(args[start..i]) != null) continue;
                return .{ .message = "expected \"(\".", .offset = i };
            }
            return .{ .message = "Expected identifier.", .offset = i };
        }
        if (clause_end >= args.len) break;
        clause_start = clause_end + 1;
    }
    return null;
}

/// The first `c` from `from` outside parentheses, strings, and
/// interpolations.
fn topLevelIndexOf(text: []const u8, from: usize, c: u8) ?usize {
    var depth: usize = 0;
    var i = from;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch == '"' or ch == '\'') {
            i += 1;
            while (i < text.len and text[i] != ch) : (i += 1) {
                if (text[i] == '\\') i += 1;
            }
            continue;
        }
        if (ch == '#' and i + 1 < text.len and text[i + 1] == '{') {
            i = css_utils.interpolationEnd(text, i + 2, 1) orelse return null;
            continue;
        }
        if (ch == '(') depth += 1;
        if (ch == ')' and depth > 0) depth -= 1;
        if (ch == c and depth == 0) return i;
    }
    return null;
}

fn cssIfFail(comptime message: []const u8) bool {
    if (error_format.currentContextMessage() == null) error_format.setContextMessage(message);
    return false;
}

fn validateCssIfClauseText(alloc: std.mem.Allocator, text: []const u8) ResolveError!bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return cssIfFail("Expected identifier.");
    if (std.ascii.eqlIgnoreCase(trimmed, "else")) return cssIfFail("expected \"(\".");

    if (trimmed[0] == '(') {
        if (findMatchingParenSimple(trimmed, 0)) |end_idx| {
            if (end_idx == trimmed.len - 1) {
                const inner = std.mem.trim(u8, trimmed[1..end_idx], " \t\r\n");
                if (inner.len == 0) return cssIfFail("Expected identifier.");
                return try validateCssIfCondition(alloc, inner);
            }
        }
    }

    var depth: i32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < trimmed.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '(') {
            if (depth == 0) {
                const prev = blk: {
                    var j = i;
                    while (j > 0) {
                        const p = trimmed[j - 1];
                        if (p == ' ' or p == '\t' or p == '\n' or p == '\r') {
                            j -= 1;
                            continue;
                        }
                        break :blk p;
                    }
                    break :blk @as(u8, 0);
                };
                if (prev == 0) return false;
                if (!isCssIfIdentChar(prev) and prev != '#' and prev != '}') {
                    return cssIfFail("expected \":\".");
                }
            }
            depth += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth == 0 and c == ',') return false;
    }
    // Two conditions with no operator between them run together only
    // through an arbitrary substitution.
    if (hasTopLevelConditionGap(trimmed) and !runsTogetherInCssIf(trimmed)) return cssIfFail("expected \":\".");
    return true;
}

/// Text whose conditions may run together: an arbitrary substitution, a
/// CSS custom function (`--a()`), or an interpolation in it.
fn runsTogetherInCssIf(text: []const u8) bool {
    if (hasTopLevelArbitrarySubstitution(text) or std.mem.indexOf(u8, text, "#{") != null) return true;
    return hasTopLevelCustomFunctionCall(text);
}

/// A call of a CSS custom function (`--a()`, `--t\65 st()`) at the top
/// level of a condition, outside strings, comments, and parentheses.
fn hasTopLevelCustomFunctionCall(text: []const u8) bool {
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) i += 1 else if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < text.len and text[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, text, i + 2, "*/") orelse text.len;
            i = @min(text.len, close + 2);
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => depth += 1,
            ')' => {
                if (depth > 0) depth -= 1;
            },
            '-', '\\' => if (depth == 0 and (i == 0 or !isCssIfIdentChar(text[i - 1]))) {
                const end = scanCssIfIdentifier(text, i);
                if (end > i and end < text.len and text[end] == '(' and startsWithTwoHyphens(text[i..end])) return true;
                i = @max(end, i + 1);
                continue;
            },
            else => {},
        }
        i += 1;
    }
    return false;
}

/// An identifier that starts with `--` once its escapes are read
/// (`\2d -a`, `\-\-a`).
fn startsWithTwoHyphens(ident: []const u8) bool {
    var i: usize = 0;
    var hyphens: usize = 0;
    while (hyphens < 2 and i < ident.len) {
        if (ident[i] == '-') {
            i += 1;
        } else if (ident[i] == '\\' and i + 1 < ident.len) {
            i += 1;
            var n: usize = 0;
            var cp: u32 = 0;
            while (i < ident.len and n < 6 and std.ascii.isHex(ident[i])) : (i += 1) {
                cp = cp * 16 + (std.fmt.charToDigit(ident[i], 16) catch 0);
                n += 1;
            }
            if (n == 0) {
                if (ident[i] != '-') return false;
                i += 1;
            } else {
                if (cp != '-') return false;
                if (i < ident.len and (ident[i] == ' ' or ident[i] == '\t' or ident[i] == '\n')) i += 1;
            }
        } else return false;
        hyphens += 1;
    }
    return hyphens == 2;
}

/// The end of the identifier characters and escapes from `start`.
fn scanCssIfIdentifier(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len) {
        if (isCssIfIdentChar(text[i]) or text[i] >= 0x80) {
            i += 1;
            continue;
        }
        if (text[i] != '\\' or i + 1 >= text.len) break;
        i += 1;
        var n: usize = 0;
        while (i < text.len and n < 6 and std.ascii.isHex(text[i])) : (i += 1) n += 1;
        if (n == 0) {
            i += 1;
        } else if (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n')) {
            i += 1;
        }
    }
    return i;
}

/// Whitespace between two parts of a condition at the top level. A hex
/// escape's terminating space and a comment are not such a gap.
fn hasTopLevelConditionGap(text: []const u8) bool {
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var saw_part = false;
    var gap = false;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) i += 1 else if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < text.len and text[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, text, i + 2, "*/") orelse text.len;
            i = @min(text.len, close + 2);
            if (depth == 0 and saw_part) gap = true;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            if (depth == 0 and saw_part) gap = true;
            i += 1;
            continue;
        }
        if (depth == 0 and gap) return true;
        saw_part = true;
        switch (c) {
            '\\' => {
                // A hex escape takes up to six digits and one space.
                i += 1;
                var n: usize = 0;
                while (i < text.len and n < 6 and std.ascii.isHex(text[i])) : (i += 1) n += 1;
                if (n == 0) {
                    i += 1;
                } else if (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n')) {
                    i += 1;
                }
                continue;
            },
            '"', '\'' => in_string = c,
            '(' => depth += 1,
            ')' => {
                if (depth > 0) depth -= 1;
            },
            else => {},
        }
        i += 1;
    }
    return false;
}

fn hasTopLevelWhitespace(text: []const u8) bool {
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth == 0 and (c == ' ' or c == '\t' or c == '\n' or c == '\r')) return true;
    }
    return false;
}

fn containsSassCondition(text: []const u8) bool {
    var i: usize = 0;
    while (i + 5 <= text.len) : (i += 1) {
        if (std.mem.startsWith(u8, text[i..], "sass(")) {
            if (i > 0 and isCssIfIdentChar(text[i - 1])) continue;
            return true;
        }
    }
    return false;
}

fn hasTopLevelArbitrarySubstitution(text: []const u8) bool {
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 2;
                continue;
            }
            if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            i += 1;
            continue;
        }
        if (c == '(') {
            depth += 1;
            i += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        if (depth != 0) {
            i += 1;
            continue;
        }

        if (std.ascii.isAlphabetic(c)) {
            const start_idx = i;
            i += 1;
            while (i < text.len and isCssIfIdentChar(text[i])) : (i += 1) {}
            const name = text[start_idx..i];
            var j = i;
            while (j < text.len and (text[j] == ' ' or text[j] == '\t' or text[j] == '\n' or text[j] == '\r')) {
                j += 1;
            }
            if (j < text.len and text[j] == '(') {
                if (std.ascii.eqlIgnoreCase(name, "var") or
                    std.ascii.eqlIgnoreCase(name, "attr") or
                    std.ascii.eqlIgnoreCase(name, "if"))
                {
                    return true;
                }
            }
            continue;
        }
        i += 1;
    }
    return false;
}

/// An `and(`, `not(`, or `or(` in a CSS `if()` condition, which needs
/// whitespace before the parenthesis: the keyword as written, and the
/// operators before it.
const GluedCssIfKeyword = struct { word: []const u8, after_clause: bool, prev_op: ?CssIfTokenKind };

fn gluedCssIfKeyword(text: []const u8) ?GluedCssIfKeyword {
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var after_clause = false;
    var prev_op: ?CssIfTokenKind = null;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) i += 1 else if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => depth += 1,
            ')' => {
                if (depth > 0) depth -= 1;
                if (depth == 0) after_clause = true;
            },
            else => {},
        }
        if (depth == 0 and std.ascii.isAlphabetic(c) and (i == 0 or !isCssIfIdentChar(text[i - 1]))) {
            var end = i + 1;
            while (end < text.len and isCssIfIdentChar(text[end])) : (end += 1) {}
            if (cssIfKeywordKind(text[i..end])) |kind| {
                if (kind != .op_else and end < text.len and text[end] == '(') {
                    return .{ .word = text[i..end], .after_clause = after_clause, .prev_op = prev_op };
                }
                if (kind == .op_and or kind == .op_or) prev_op = kind;
                after_clause = kind == .op_else;
            } else after_clause = true;
            i = end;
            continue;
        }
        i += 1;
    }
    return null;
}

fn reportGluedCssIfKeyword(text: []const u8) void {
    if (error_format.currentContextMessage() != null) return;
    const glued = gluedCssIfKeyword(text) orelse return;
    // After a condition the official CLI names "and" for either operator,
    // and an `or(` after an `and` is a missing ":"; with an arbitrary
    // substitution in the condition, or after `not`, it names the keyword.
    if (glued.after_clause and !hasTopLevelArbitrarySubstitution(text)) {
        if (glued.prev_op == .op_and and cssIfKeywordKind(glued.word) == .op_or) {
            error_format.setContextMessage("expected \":\".");
            return;
        }
        error_format.setContextMessage("Whitespace is required between \"and\" and \"(\"");
        return;
    }
    var buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Whitespace is required between \"{s}\" and \"(\"", .{glued.word}) catch return;
    error_format.setContextMessage(msg);
}

fn validateCssIfCondition(alloc: std.mem.Allocator, text: []const u8) ResolveError!bool {
    if (containsSassCondition(text) and hasTopLevelArbitrarySubstitution(text)) {
        return cssIfFail("if() conditions with arbitrary substitutions may not contain sass() expressions.");
    }

    var tokens = (try tokenizeCssIfCondition(alloc, text)) orelse {
        reportGluedCssIfKeyword(text);
        return false;
    };
    defer tokens.deinit(alloc);
    if (tokens.items.len == 0) return false;

    if (tokens.items.len == 1) {
        if (tokens.items[0].kind != .clause) return cssIfFail("expected \"(\".");
        return try validateCssIfClauseText(alloc, tokens.items[0].text);
    }

    if (tokens.items[0].kind == .op_not) {
        if (tokens.items[1].kind != .clause) return cssIfFail("expected \"(\".");
        if (tokens.items.len != 2) {
            if (!(try validateCssIfClauseText(alloc, tokens.items[1].text))) return false;
            return cssIfFail("expected \":\".");
        }
        if (!(try validateCssIfClauseText(alloc, tokens.items[1].text))) return false;
        if (hasTopLevelWhitespace(tokens.items[1].text)) return cssIfFail("expected \":\".");
        return true;
    }

    if (tokens.items[0].kind != .clause) return false;
    var expected_op: ?CssIfTokenKind = null;
    var idx: usize = 0;
    while (idx < tokens.items.len) : (idx += 1) {
        const tok = tokens.items[idx];
        if ((idx & 1) == 0) {
            if (tok.kind != .clause) return cssIfFail("expected \"(\".");
            if (!(try validateCssIfClauseText(alloc, tok.text))) return false;
        } else {
            if (tok.kind != .op_and and tok.kind != .op_or) {
                // With an arbitrary substitution the clauses run together,
                // and the keyword stands where a condition should.
                if (runsTogetherInCssIf(text)) return cssIfFail("expected \"(\".");
                return cssIfFail("expected \":\".");
            }
            if (expected_op == null) {
                expected_op = tok.kind;
            } else if (expected_op.? != tok.kind) {
                return cssIfFail("expected \":\".");
            }
        }
    }
    return true;
}

fn validateCssIfArguments(alloc: std.mem.Allocator, args: []const u8) ResolveError!bool {
    var trimmed = std.mem.trim(u8, args, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (trimmed[trimmed.len - 1] == ',') {
        trimmed = std.mem.trim(u8, trimmed[0 .. trimmed.len - 1], " \t\r\n");
        if (trimmed.len == 0) return false;
    }

    var trailing_semis: usize = 0;
    var end_idx = trimmed.len;
    while (end_idx > 0) {
        const c = trimmed[end_idx - 1];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            end_idx -= 1;
            continue;
        }
        if (c == ';') {
            trailing_semis += 1;
            end_idx -= 1;
            continue;
        }
        break;
    }
    if (trailing_semis > 1) return cssIfFail("Expected identifier.");
    if (trailing_semis == 1) {
        trimmed = std.mem.trim(u8, trimmed[0..end_idx], " \t\r\n");
        if (trimmed.len == 0) return false;
    }

    var depth: i32 = 0;
    var in_string: u8 = 0;
    var start_idx: usize = 0;
    var saw_empty = false;
    var saw_else = false;
    var saw_clause = false;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < trimmed.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth == 0 and c == ',') return cssIfFail("expected \")\".");
        if (depth == 0 and c == ';') {
            const seg = std.mem.trim(u8, trimmed[start_idx..i], " \t\r\n");
            if (seg.len == 0) {
                saw_empty = true;
            } else {
                if (saw_empty) return cssIfFail("Expected identifier.");
                const clause = parseCssIfClause(seg);
                if (clause.is_else) {
                    saw_else = true;
                } else {
                    if (saw_else) return false;
                    if (!(try validateCssIfCondition(alloc, clause.condition))) return false;
                }
                saw_clause = true;
            }
            start_idx = i + 1;
        }
    }

    const last = std.mem.trim(u8, trimmed[start_idx..], " \t\r\n");
    if (last.len == 0) {
        return !saw_empty and saw_clause;
    }
    if (saw_empty) return cssIfFail("Expected identifier.");

    const clause = parseCssIfClause(last);
    if (clause.is_else) {
        // trailing `else:` in css-if allows duplicates,
        // The first `else` that is reached is adopted and subsequent ones are ignored.
        return true;
    }
    if (saw_else) return false;
    return try validateCssIfCondition(alloc, clause.condition);
}

fn findMatchingParenSimple(text: []const u8, open_idx: usize) ?usize {
    if (open_idx >= text.len or text[open_idx] != '(') return null;
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var i = open_idx;
    if (!stack_guard.chargeWork(1)) return null;
    defer _ = stack_guard.chargeWork((i -| open_idx) / 4);
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (c == '(') depth += 1;
        if (c == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn calcTextHasTopLevelComma(text: []const u8) bool {
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')' and depth > 0) {
            depth -= 1;
            continue;
        }
        if (c == ',' and depth == 0) return true;
    }
    return false;
}

fn previousNonWhitespaceByte(text: []const u8, index: usize) ?u8 {
    if (index == 0) return null;
    var i = index;
    while (i > 0) {
        i -= 1;
        if (!std.ascii.isWhitespace(text[i])) return text[i];
    }
    return null;
}

fn calcHasModuloOperatorResolver(expr: []const u8) bool {
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < expr.len) : (i += 1) {
        const c = expr[i];
        // Interpolated Sass is not part of the calculation.
        if (in_string == 0 and c == '#' and i + 1 < expr.len and expr[i + 1] == '{') {
            var braces: usize = 0;
            while (i < expr.len) : (i += 1) {
                if (expr[i] == '{') braces += 1;
                if (expr[i] == '}') {
                    braces -= 1;
                    if (braces == 0) break;
                }
            }
            continue;
        }
        if (in_string != 0) {
            if (c == '\\' and i + 1 < expr.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')' and depth > 0) {
            depth -= 1;
            continue;
        }
        if (depth != 0 or c != '%') continue;
        if (i > 0 and !std.ascii.isWhitespace(expr[i - 1])) continue;

        const prev = previousNonWhitespaceByte(expr, i) orelse continue;
        var j = i + 1;
        while (j < expr.len and std.ascii.isWhitespace(expr[j])) : (j += 1) {}
        if (j >= expr.len) continue;
        const next = expr[j];
        const prev_is_operand = std.ascii.isDigit(prev) or prev == ')' or isIdentifierChar(prev);
        const next_is_operand = std.ascii.isDigit(next) or next == '$' or next == '(' or next == '.' or next == '-' or isIdentifierChar(next);
        if (prev_is_operand and next_is_operand) return true;
    }
    return false;
}

fn validateRawCalcCallSyntax(ctx: *Ctx, raw_text: []const u8) ResolveError!void {
    const trimmed = std.mem.trim(u8, raw_text, " \t\r\n");
    if (trimmed.len == 0 or trimmed[trimmed.len - 1] != ')') return;
    const lparen = std.mem.findScalar(u8, trimmed, '(') orelse return;
    const rparen = findMatchingParenSimple(trimmed, lparen) orelse return;
    if (rparen + 1 != trimmed.len) return;

    const raw_name = std.mem.trim(u8, trimmed[0..lparen], " \t\r\n");
    if (!identifierEq(raw_name, "calc")) return;

    // A comma may end the arguments.
    const inner = blk: {
        const args = std.mem.trimEnd(u8, trimmed[lparen + 1 .. rparen], " \t\r\n");
        if (args.len > 0 and args[args.len - 1] == ',') break :blk args[0 .. args.len - 1];
        break :blk trimmed[lparen + 1 .. rparen];
    };
    if (std.mem.trim(u8, inner, " \t\r\n").len == 0) return error.SassError;
    if (calcTextHasTopLevelComma(inner)) return error.SassError;
    if (calcHasModuloOperatorResolver(inner)) {
        error_format.setContextMessage("This operation can't be used in a calculation.");
        return error.SassError;
    }

    // Expressions containing variables/interpolation are evaluated on the runtime side.
    // Their terms are not numbers yet: `calc(#{2} * 1px + 1s)` is valid CSS.
    if (std.mem.findScalar(u8, inner, '$') != null or std.mem.indexOf(u8, inner, "#{") != null) return;
    calc_utils.last_incompatible_sum = "";
    if (calc_utils.recordCalcIncompatibleTermsMessage(ctx.a, inner)) {
        // The sum that fails is where the error is.
        const sum = calc_utils.last_incompatible_sum;
        const source = ctx.ast.source;
        if (sum.len != 0 and @intFromPtr(sum.ptr) >= @intFromPtr(source.ptr) and @intFromPtr(sum.ptr) + sum.len <= @intFromPtr(source.ptr) + source.len) {
            const start: u32 = @intCast(@intFromPtr(sum.ptr) - @intFromPtr(source.ptr));
            error_format.recordErrorSpan(start, start + @as(u32, @intCast(sum.len)), 0);
        }
        return error.SassError;
    }
}

fn resolveCssSpecialCallExprFromSourceText(ctx: *Ctx, raw_text: []const u8, span: Span) ResolveError!?ExprIndex {
    const trimmed = std.mem.trim(u8, raw_text, " \t\r\n");
    if (trimmed.len == 0 or trimmed[trimmed.len - 1] != ')') return null;

    const lparen = std.mem.findScalar(u8, trimmed, '(') orelse return null;
    const rparen = findMatchingParenSimple(trimmed, lparen) orelse return null;
    if (rparen + 1 != trimmed.len) return null;

    const raw_name = std.mem.trim(u8, trimmed[0..lparen], " \t\r\n");
    const inner = trimmed[lparen + 1 .. rparen];
    const base = cssSpecialBaseName(raw_name) orelse return null;
    const has_bare_var = std.mem.findScalar(u8, inner, '$') != null;
    const has_interpolation_marker = std.mem.indexOf(u8, inner, "#{") != null;
    const has_interpolation = if (cssIdentEquals(base, "calc"))
        textHasRealInterpolationOutsideSkips(inner)
    else
        has_interpolation_marker;
    const normalized_inner = if (cssIdentEquals(base, "url"))
        css_utils.trimUnquotedUrlContents(inner)
    else
        inner;
    const needs_inner_normalization = normalized_inner.len != inner.len;
    const url_eval_mode: enum { none, basic, structured } = if (cssIdentEquals(base, "url")) blk: {
        // An unquoted URL with interpolation is text: only the
        // interpolations are evaluated, and `//` is part of it.
        if (has_interpolation_marker and css_utils.isUnquotedUrlContents(inner)) break :blk .basic;
        if ((has_bare_var and !has_interpolation_marker) or css_utils.urlContentNeedsEval(normalized_inner, .structured)) {
            break :blk .structured;
        }
        if (has_bare_var or css_utils.urlContentNeedsEval(inner, .basic)) {
            break :blk .basic;
        }
        break :blk .none;
    } else .none;

    const preserve_vendor_url_name = cssIdentEquals(base, "url") and has_bare_var and hasVendorPrefixedFunctionName(raw_name);
    // Only an unquoted URL is written `url(`: with a variable, a string, or
    // more than one word in it the text is a plain function call, whose
    // name stays as written.
    const plain_url_call = cssIdentEquals(base, "url") and urlArgumentsArePlainCall(inner);
    const canonical_name = if (preserve_vendor_url_name or plain_url_call)
        try ctx.a.dupe(u8, raw_name)
    else
        try canonicalizeCssSpecialFunctionName(ctx.a, raw_name);
    defer ctx.a.free(canonical_name);

    if (std.mem.eql(u8, canonical_name, raw_name) and !has_interpolation and url_eval_mode == .none and !needs_inner_normalization) {
        return null;
    }
    // `CALC()` is the calculation `calc()` is, however it is written.
    if (std.ascii.eqlIgnoreCase(raw_name, "calc")) return null;

    if (url_eval_mode == .structured) {
        const inner_expr = parseSubExpr(ctx, normalized_inner, span) catch |err| blk: {
            if (cssIdentEquals(base, "url")) switch (err) {
                error.UnknownVar => return error.UnknownVar,
                else => {},
            };
            const normalized_text = try ctx.a.print("{s}({s})", .{ canonical_name, normalized_inner });
            defer ctx.a.free(normalized_text);
            break :blk try resolveInterpolatedTextExpr(ctx, normalized_text, span, true);
        };
        const name_id = try ctx.pool.intern(canonical_name);
        const args = [_]ExprIndex{inner_expr};
        const arg_names = [_]InternId{.none};
        const astart = try appendCallArgsWithNames(ctx.prog, ctx.a, &args, &arg_names);
        const cidx: u32 = @intCast(ctx.prog.call_exprs.items.len);
        try ctx.prog.call_exprs.append(ctx.a, .{
            .callee_module = 0,
            .callee_id = 0,
            .callee_name = name_id,
            .callee_is_css = true,
            .arg_start = astart,
            .arg_count = 1,
        });
        return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .call,
            .payload = cidx,
            .span = span,
        });
    }

    if (url_eval_mode == .basic) {
        // In an unquoted URL only the interpolations are evaluated: an
        // escaped `$` names no variable.
        const is_url_text = has_interpolation_marker and css_utils.isUnquotedUrlContents(inner);
        const canonical_inner = if (is_url_text)
            try css_utils.canonicalizeUnquotedUrlLiterals(ctx.a, normalized_inner)
        else
            try ctx.a.dupe(u8, normalized_inner);
        defer ctx.a.free(canonical_inner);
        const normalized_text = try ctx.a.print("{s}({s})", .{ canonical_name, canonical_inner });
        defer ctx.a.free(normalized_text);
        return try resolveInterpolatedTextExpr(ctx, normalized_text, span, !is_url_text);
    }

    if (!has_interpolation) {
        const text_out = try ctx.a.print("{s}({s})", .{ canonical_name, normalized_inner });
        defer ctx.a.free(text_out);
        const id = if (ctx.calc_arg_mode) try markCalcArgText(ctx, text_out) else try ctx.pool.intern(text_out);
        return try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_string,
            .payload = packLiteralStringPayload(id, false, false),
            .span = span,
        });
    }

    var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer parts.deinit(ctx.a);
    if (cssIdentEquals(base, "calc")) {
        try appendLiteralExprPart(ctx, &parts, calc_interp_marker, span);
    }
    try appendLiteralExprPart(ctx, &parts, canonical_name, span);
    try appendLiteralExprPart(ctx, &parts, "(", span);
    if (cssIdentEquals(base, "calc")) {
        const calc_inner = unwrapInterpolatedNestedCalcText(unwrapInterpolatedCalcOuterParensText(normalized_inner));
        try appendCalcInterpolationParts(ctx, calc_inner, span, &parts);
    } else try appendTextExprParts(ctx, &parts, normalized_inner, span, false);
    try appendLiteralExprPart(ctx, &parts, ")", span);
    return try finishConcatExprParts(ctx, parts.items, span);
}

const CssEqArgRange = struct {
    start: usize,
    end: usize,
};

fn splitTopLevelCommaEqArgRanges(
    allocator: std.mem.Allocator,
    inner: []const u8,
) ResolveError!std.ArrayListUnmanaged(CssEqArgRange) {
    var out: std.ArrayListUnmanaged(CssEqArgRange) = .empty;
    errdefer out.deinit(allocator);

    var seg_start: usize = 0;
    var depth_paren: u32 = 0;
    var depth_bracket: u32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        const c = inner[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < inner.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => depth_paren += 1,
            ')' => {
                if (depth_paren > 0) depth_paren -= 1;
            },
            '[' => depth_bracket += 1,
            ']' => {
                if (depth_bracket > 0) depth_bracket -= 1;
            },
            ',' => if (depth_paren == 0 and depth_bracket == 0) {
                try out.append(allocator, .{ .start = seg_start, .end = i });
                seg_start = i + 1;
            },
            else => {},
        }
    }
    try out.append(allocator, .{ .start = seg_start, .end = inner.len });
    return out;
}

fn detectCssEqArgPos(seg: []const u8) ?usize {
    var depth_paren: u32 = 0;
    var depth_bracket: u32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < seg.len) : (i += 1) {
        const c = seg[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < seg.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => depth_paren += 1,
            ')' => {
                if (depth_paren > 0) depth_paren -= 1;
            },
            '[' => depth_bracket += 1,
            ']' => {
                if (depth_bracket > 0) depth_bracket -= 1;
            },
            '=' => if (depth_paren == 0 and depth_bracket == 0) {
                if ((i > 0 and seg[i - 1] == '=') or (i + 1 < seg.len and seg[i + 1] == '=')) continue;
                return i;
            },
            else => {},
        }
    }
    return null;
}

fn isCssEqArgName(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

fn cssEqArgNeedsEvaluation(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (std.mem.indexOfScalar(u8, trimmed, '$') != null or std.mem.indexOf(u8, trimmed, "#{") != null) return true;
    if (css_utils.containsArithmeticOp(trimmed)) return true;
    return trimmed.len >= 2 and trimmed[0] == '.' and std.ascii.isDigit(trimmed[1]);
}

fn resolveCssEqArgFunctionExprFromSourceText(ctx: *Ctx, raw_text: []const u8, span: Span) ResolveError!?ExprIndex {
    const trimmed = std.mem.trim(u8, raw_text, " \t\r\n");
    if (trimmed.len == 0 or trimmed[trimmed.len - 1] != ')') return null;

    const lparen = std.mem.findScalar(u8, trimmed, '(') orelse return null;
    const rparen = findMatchingParenSimple(trimmed, lparen) orelse return null;
    if (rparen + 1 != trimmed.len) return null;

    const raw_name = std.mem.trim(u8, trimmed[0..lparen], " \t\r\n");
    if (raw_name.len == 0 or cssSpecialBaseName(raw_name) != null) return null;

    const inner = trimmed[lparen + 1 .. rparen];
    var ranges = try splitTopLevelCommaEqArgRanges(ctx.a, inner);
    defer ranges.deinit(ctx.a);
    if (ranges.items.len == 0) return null;

    var any_eval = false;
    for (ranges.items) |range| {
        const seg = inner[range.start..range.end];
        const eq_pos = detectCssEqArgPos(seg) orelse return null;
        const lhs = std.mem.trim(u8, seg[0..eq_pos], " \t\r\n");
        const rhs = std.mem.trim(u8, seg[eq_pos + 1 ..], " \t\r\n");
        if (!isCssEqArgName(lhs) or rhs.len == 0) return null;
        if (cssEqArgNeedsEvaluation(rhs)) any_eval = true;
    }
    if (!any_eval) return null;

    var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer parts.deinit(ctx.a);
    try parts.ensureTotalCapacity(ctx.a, 3 + 4 * ranges.items.len);
    try appendLiteralExprPart(ctx, &parts, raw_name, span);
    try appendLiteralExprPart(ctx, &parts, "(", span);

    for (ranges.items, 0..) |range, idx| {
        if (idx != 0) try appendLiteralExprPart(ctx, &parts, ", ", span);
        const seg = inner[range.start..range.end];
        const eq_pos = detectCssEqArgPos(seg).?;
        const lhs = std.mem.trim(u8, seg[0..eq_pos], " \t\r\n");
        const rhs = std.mem.trim(u8, seg[eq_pos + 1 ..], " \t\r\n");
        try appendLiteralExprPart(ctx, &parts, lhs, span);
        try appendLiteralExprPart(ctx, &parts, "=", span);

        const rhs_expr = parseSubExpr(ctx, rhs, span) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try resolveInterpolatedTextExpr(ctx, rhs, span, true),
        };
        parts.appendAssumeCapacity(rhs_expr);
    }

    try appendLiteralExprPart(ctx, &parts, ")", span);
    return try finishConcatExprParts(ctx, parts.items, span);
}

fn normalizeCssIfText(alloc: std.mem.Allocator, text: []const u8) ResolveError![]u8 {
    var collapsed: std.ArrayListUnmanaged(u8) = .empty;
    defer collapsed.deinit(alloc);
    var in_string: u8 = 0;
    var last_space = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string != 0) {
            try collapsed.append(alloc, c);
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                try collapsed.append(alloc, text[i]);
                continue;
            }
            if (c == in_string) in_string = 0;
            last_space = false;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            try collapsed.append(alloc, c);
            last_space = false;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (!last_space) try collapsed.append(alloc, ' ');
            last_space = true;
            continue;
        }
        try collapsed.append(alloc, c);
        last_space = false;
    }

    const collapsed_slice = std.mem.trim(u8, collapsed.items, " ");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    var j: usize = 0;
    while (j < collapsed_slice.len) : (j += 1) {
        const c = collapsed_slice[j];
        if (c == ' ') {
            if (out.items.len == 0) continue;
            if (j + 1 < collapsed_slice.len) {
                const next = collapsed_slice[j + 1];
                if (next == ')' or next == ':' or next == ';' or next == ',' or next == '(') continue;
            }
            const prev = out.items[out.items.len - 1];
            if (prev == '(') continue;
        }
        try out.append(alloc, c);
    }
    return out.toOwnedSlice(alloc);
}

fn appendCssIfInterpolationValue(
    ctx: *Ctx,
    out: *std.ArrayListUnmanaged(u8),
    inner: []const u8,
    span: Span,
) ResolveError!bool {
    const trimmed = std.mem.trim(u8, inner, " \t\r\n");
    if (trimmed.len == 0) return false;

    const expr_idx = parseSubExpr(ctx, trimmed, span) catch return false;
    const value = tryStaticEvalValue(ctx, expr_idx) orelse return false;
    var env: ResolverEvalEnv = .{ .ctx = ctx };
    const text_out = resolver_eval.valueToInterpolationTextOwned(&env, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer ctx.a.free(text_out);
    try out.appendSlice(ctx.a, text_out);
    return true;
}

fn simplifyCssIfInterpolations(ctx: *Ctx, text: []const u8, span: Span) ResolveError![]u8 {
    if (std.mem.indexOf(u8, text, "#{") == null) return try ctx.a.dupe(u8, text);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(ctx.a);
    var i: usize = 0;
    while (i < text.len) {
        if (i + 1 < text.len and text[i] == '#' and text[i + 1] == '{' and !interpolationStartEscaped(text, i)) {
            const inner_start = i + 2;
            const inner_end = findInterpExprEnd(text, inner_start) orelse return error.SassError;
            const inner = text[inner_start..inner_end];
            if (!(try appendCssIfInterpolationValue(ctx, &out, inner, span))) {
                try out.appendSlice(ctx.a, text[i .. inner_end + 1]);
            }
            i = inner_end + 1;
            continue;
        }
        try out.append(ctx.a, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(ctx.a);
}

fn resolveCssIfConditionTextExpr(ctx: *Ctx, text: []const u8, span: Span) ResolveError!ExprIndex {
    const simplified = try simplifyCssIfInterpolations(ctx, text, span);
    defer ctx.a.free(simplified);

    if (std.mem.indexOf(u8, simplified, "#{") != null or std.mem.indexOfScalar(u8, simplified, '$') != null) {
        return try resolveInterpolatedTextExpr(ctx, simplified, span, true);
    }

    const normalized = try normalizeCssIfText(ctx.a, simplified);
    defer ctx.a.free(normalized);
    const id = try ctx.pool.intern(normalized);
    return try appendStringLiteralExpr(ctx.prog, ctx.a, id, span);
}

fn maybeUnwrapLogicalCssUnknownText(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len >= 2 and trimmed[0] == '(' and trimmed[trimmed.len - 1] == ')') {
        var depth: i32 = 0;
        var matches_whole = true;
        for (trimmed, 0..) |c, idx| {
            if (c == '(') depth += 1;
            if (c == ')') depth -= 1;
            if (depth == 0 and idx < trimmed.len - 1) {
                matches_whole = false;
                break;
            }
        }
        if (matches_whole) {
            return std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
        }
    }
    return trimmed;
}

fn maybeUnwrapLogicalCssUnknownExpr(ctx: *Ctx, expr: ExprIndex, span: Span) ResolveError!ExprIndex {
    const folded_id = (try tryFoldLiteralStringExpr(ctx, expr)) orelse return expr;
    const raw = ctx.pool.get(folded_id);
    const unwrapped = maybeUnwrapLogicalCssUnknownText(raw);
    if (std.mem.eql(u8, raw, unwrapped)) return expr;
    const id = try ctx.pool.intern(unwrapped);
    return try appendStringLiteralExpr(ctx.prog, ctx.a, id, span);
}

fn evalCssIfAtomSymbolic(ctx: *Ctx, text: []const u8, span: Span) ResolveError!?CssIfCondEval {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .sass_false;

    if (trimmed[0] == '(' and findMatchingParenSimple(trimmed, 0) == trimmed.len - 1) {
        const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
        const inner_eval = (try evalCssIfConditionSymbolic(ctx, inner, span)) orelse return null;
        return switch (inner_eval) {
            .css_unknown => |expr_idx| .{ .css_unknown = try appendWrappedTextExpr(ctx, "(", expr_idx, ")", span) },
            else => inner_eval,
        };
    }

    if (std.ascii.startsWithIgnoreCase(trimmed, "sass(") and trimmed[trimmed.len - 1] == ')') {
        const end_idx = findMatchingParenSimple(trimmed, 4) orelse return null;
        if (end_idx == trimmed.len - 1) {
            const inner = std.mem.trim(u8, trimmed[5..end_idx], " \t\r\n");
            const expr_idx = parseSubExpr(ctx, inner, span) catch return null;
            // A folded global call still runs for its warning.
            if (conditionReadsKnownValue(ctx, expr_idx)) return .{ .sass_expr = expr_idx };
            if (literalBoolValue(ctx, expr_idx)) |cond| {
                return if (cond) .sass_true else .sass_false;
            }
            return .{ .sass_expr = expr_idx };
        }
    }

    return .{ .css_unknown = try resolveCssIfConditionTextExpr(ctx, trimmed, span) };
}

fn cssCondNot(ctx: *Ctx, evaled: CssIfCondEval, span: Span) ResolveError!CssIfCondEval {
    return switch (evaled) {
        .sass_true => .sass_false,
        .sass_false => .sass_true,
        .css_unknown => |expr_idx| .{ .css_unknown = try appendWrappedTextExpr(ctx, "not ", expr_idx, "", span) },
        .sass_expr => |expr_idx| .{ .sass_expr = try appendUnaryResolvedExpr(ctx, expr_idx, .not_op, span) },
    };
}

fn cssCondAnd(ctx: *Ctx, lhs: CssIfCondEval, rhs_text: []const u8, span: Span) ResolveError!?CssIfCondEval {
    switch (lhs) {
        .sass_false => return .sass_false,
        .sass_true => {
            const rhs = (try evalCssIfAtomSymbolic(ctx, rhs_text, span)) orelse return null;
            return switch (rhs) {
                .css_unknown => |expr_idx| .{ .css_unknown = try maybeUnwrapLogicalCssUnknownExpr(ctx, expr_idx, span) },
                else => rhs,
            };
        },
        .css_unknown => |lhs_expr| {
            const rhs = (try evalCssIfAtomSymbolic(ctx, rhs_text, span)) orelse return null;
            return switch (rhs) {
                .sass_false => .sass_false,
                .sass_true => .{ .css_unknown = try maybeUnwrapLogicalCssUnknownExpr(ctx, lhs_expr, span) },
                .css_unknown => |rhs_expr| .{ .css_unknown = try appendJoinedTextExpr(ctx, lhs_expr, " and ", rhs_expr, span) },
                .sass_expr => null,
            };
        },
        .sass_expr => |lhs_expr| {
            const rhs = (try evalCssIfAtomSymbolic(ctx, rhs_text, span)) orelse return null;
            return switch (rhs) {
                .sass_false => .sass_false,
                .sass_true => .{ .sass_expr = lhs_expr },
                .sass_expr => |rhs_expr| .{ .sass_expr = try appendBinaryResolvedExpr(ctx, lhs_expr, rhs_expr, .and_op, span) },
                .css_unknown => null,
            };
        },
    }
}

fn cssCondOr(ctx: *Ctx, lhs: CssIfCondEval, rhs_text: []const u8, span: Span) ResolveError!?CssIfCondEval {
    switch (lhs) {
        .sass_true => return .sass_true,
        .sass_false => {
            const rhs = (try evalCssIfAtomSymbolic(ctx, rhs_text, span)) orelse return null;
            return switch (rhs) {
                .css_unknown => |expr_idx| .{ .css_unknown = try maybeUnwrapLogicalCssUnknownExpr(ctx, expr_idx, span) },
                else => rhs,
            };
        },
        .css_unknown => |lhs_expr| {
            const rhs = (try evalCssIfAtomSymbolic(ctx, rhs_text, span)) orelse return null;
            return switch (rhs) {
                .sass_true => .sass_true,
                .sass_false => .{ .css_unknown = try maybeUnwrapLogicalCssUnknownExpr(ctx, lhs_expr, span) },
                .css_unknown => |rhs_expr| .{ .css_unknown = try appendJoinedTextExpr(ctx, lhs_expr, " or ", rhs_expr, span) },
                .sass_expr => null,
            };
        },
        .sass_expr => |lhs_expr| {
            const rhs = (try evalCssIfAtomSymbolic(ctx, rhs_text, span)) orelse return null;
            return switch (rhs) {
                .sass_true => .sass_true,
                .sass_false => .{ .sass_expr = lhs_expr },
                .sass_expr => |rhs_expr| .{ .sass_expr = try appendBinaryResolvedExpr(ctx, lhs_expr, rhs_expr, .or_op, span) },
                .css_unknown => null,
            };
        },
    }
}

fn evalCssIfConditionSymbolic(ctx: *Ctx, condition: []const u8, span: Span) ResolveError!?CssIfCondEval {
    var tokens = (try tokenizeCssIfCondition(ctx.a, condition)) orelse return null;
    defer tokens.deinit(ctx.a);
    if (tokens.items.len == 0) return null;

    if (tokens.items.len == 1) {
        if (tokens.items[0].kind != .clause) return null;
        return try evalCssIfAtomSymbolic(ctx, tokens.items[0].text, span);
    }

    if (tokens.items[0].kind == .op_not) {
        if (tokens.items.len != 2 or tokens.items[1].kind != .clause) return null;
        const inner = (try evalCssIfAtomSymbolic(ctx, tokens.items[1].text, span)) orelse return null;
        return try cssCondNot(ctx, inner, span);
    }

    if (tokens.items[0].kind != .clause) return null;
    var result = (try evalCssIfAtomSymbolic(ctx, tokens.items[0].text, span)) orelse return null;
    var expected_op: ?CssIfTokenKind = null;
    var idx: usize = 1;
    while (idx < tokens.items.len) : (idx += 2) {
        if (idx + 1 >= tokens.items.len) return null;
        const op = tokens.items[idx];
        if (op.kind != .op_and and op.kind != .op_or) return null;
        if (expected_op == null) {
            expected_op = op.kind;
        } else if (expected_op.? != op.kind) {
            return null;
        }
        if (tokens.items[idx + 1].kind != .clause) return null;
        result = switch (op.kind) {
            .op_and => (try cssCondAnd(ctx, result, tokens.items[idx + 1].text, span)) orelse return null,
            .op_or => (try cssCondOr(ctx, result, tokens.items[idx + 1].text, span)) orelse return null,
            else => unreachable,
        };
    }
    return result;
}

fn splitCssIfClauses(alloc: std.mem.Allocator, args: []const u8) ResolveError!std.ArrayListUnmanaged(CssIfClause) {
    var out: std.ArrayListUnmanaged(CssIfClause) = .empty;
    errdefer out.deinit(alloc);

    var trimmed = std.mem.trim(u8, args, " \t\r\n");
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == ',') {
        trimmed = std.mem.trim(u8, trimmed[0 .. trimmed.len - 1], " \t\r\n");
    }
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == ';') {
        trimmed = std.mem.trim(u8, trimmed[0 .. trimmed.len - 1], " \t\r\n");
    }

    var start_idx: usize = 0;
    var depth: i32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < trimmed.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth == 0 and c == ';') {
            const seg = std.mem.trim(u8, trimmed[start_idx..i], " \t\r\n");
            if (seg.len != 0) try out.append(alloc, parseCssIfClause(seg));
            start_idx = i + 1;
        }
    }
    const last = std.mem.trim(u8, trimmed[start_idx..], " \t\r\n");
    if (last.len != 0) try out.append(alloc, parseCssIfClause(last));
    return out;
}

fn resolveCssIfValueExpr(ctx: *Ctx, text: []const u8, span: Span) ResolveError!ExprIndex {
    const simplified = try simplifyCssIfInterpolations(ctx, text, span);
    defer ctx.a.free(simplified);

    if (std.mem.indexOf(u8, simplified, "#{") != null) {
        return try resolveInterpolatedTextExpr(ctx, simplified, span, true);
    }

    const normalized = try normalizeCssIfText(ctx.a, simplified);
    defer ctx.a.free(normalized);
    if (normalized.len == 0) {
        return try appendNullLiteralExpr(ctx, span);
    }
    return parseSubExpr(ctx, normalized, span) catch resolveInterpolatedTextExpr(ctx, normalized, span, true);
}

/// The `if-function` deprecation for the Sass `if()` at `span`, as the
/// official CLI writes it when parsing: with positional arguments, the CSS
/// `if()` that replaces it (`if(sass(c): a; else: b)`, without the `else`
/// when it is `null`).
const legacy_if_missing_condition = "Missing argument $condition.";
const legacy_if_missing_if_true = "Missing argument $if-true.";
const legacy_if_missing_if_false = "Missing argument $if-false.";

pub fn isLegacyIfMissingMessage(msg: []const u8) bool {
    return std.mem.eql(u8, msg, legacy_if_missing_condition) or std.mem.eql(u8, msg, legacy_if_missing_if_true) or
        std.mem.eql(u8, msg, legacy_if_missing_if_false);
}

/// The text of the Sass if()'s declaration.
pub const legacy_if_declaration = "@function if($condition, $if-true, $if-false) {";

/// An error in the arguments of the Sass if() shows its declaration.
fn noteLegacyIfDeclaration() void {
    const text = legacy_if_declaration;
    const prefix = "@function ";
    var frame: error_format.ErrorTraceFrame = .{};
    error_format.fillTraceFrame(&frame, "", "", 1, prefix.len + 1, 1, text.len - 1, text);
    error_format.error_state.secondary = frame;
    error_format.error_state.has_secondary = true;
    error_format.error_state.callee_label_len = 0;
}

/// The variable that an assignment written as `text` sets.
fn writtenVariableName(text: []const u8) []const u8 {
    return std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, ':') orelse text.len], " \t\r\n");
}

/// What Sass reports as it parses a file, before anything in it is
/// evaluated: a misplaced `@import`, then in source order the deprecation
/// of each `@import` of a Sass file and of each `@-moz-document` other than
/// the `url-prefix()` browsers still support.
fn resolverWarnOnParse(ctx: *Ctx) ResolveError!void {
    return warnOnParse(ctx);
}

fn warnOnParse(ctx: *Ctx) ResolveError!void {
    try checkImportPlacement(ctx);
    const loader = ctx.loader orelse return;
    const opts = loader.deprecation_opts orelse return;
    const Warning = struct { start: u32, end: u32, kind: deprecation_mod.DeprecationKind, node: NodeIndex = .none, parsed: ?ast_flat.ParseWarning = null };
    var warnings: std.ArrayListUnmanaged(Warning) = .empty;
    defer warnings.deinit(ctx.a);
    for (ctx.ast.parse_warnings.items) |w| {
        const kind: deprecation_mod.DeprecationKind = switch (w.kind) {
            .moz_document => .moz_document,
            .named_after_rest, .positional_after_rest => .misplaced_rest,
            .repeated_default, .repeated_global => .duplicate_var_flags,
            .elseif => .elseif,
            .private_configuration => .with_private,
            .function_declaration_name, .prefixed_expression, .invalid_prefixed_expression, .prefixed_url, .prefixed_progid => .function_name,
        };
        if (!deprecation_mod.mayReport(opts, kind)) continue;
        try warnings.append(ctx.a, .{ .start = w.start, .end = w.end, .kind = kind, .parsed = w });
    }
    if (!isPlainCssStylesheetPath(ctx.module_path)) {
        for (ctx.ast.nodes.items(.tag), 0..) |tag, idx| {
            if (tag != .stmt_import) continue;
            const stmt = ctx.ast.getNode(@fromBackingInt(@intCast(idx)));
            const url_node: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(stmt.payload)));
            if (!importUrlIsDeprecated(ctx, stmt, url_node)) continue;
            const url_ast = ctx.ast.getNode(url_node);
            try warnings.append(ctx.a, .{ .start = url_ast.span_start, .end = url_ast.span_end, .kind = .import });
        }
        for (ctx.ast.nodes.items(.tag), 0..) |tag, idx| {
            if (tag != .expr_binary_op) continue;
            const node: NodeIndex = @fromBackingInt(@intCast(idx));
            if (strictUnaryOperator(ctx.ast, node) == null) continue;
            const n = ctx.ast.getNode(node);
            try warnings.append(ctx.a, .{ .start = n.span_start, .end = n.span_end, .kind = .strict_unary, .node = node });
        }
        // The legacy if() is warned about as it is read.
        if (deprecation_mod.mayReport(opts, .if_function)) {
            for (ctx.ast.nodes.items(.tag), 0..) |tag, idx| {
                if (tag != .expr_func_call) continue;
                const node: NodeIndex = @fromBackingInt(@intCast(idx));
                if (!isLegacyIfCall(ctx.ast, ctx, ctx.ast.getNode(node))) continue;
                const n = ctx.ast.getNode(node);
                try warnings.append(ctx.a, .{ .start = n.span_start, .end = n.span_end, .kind = .if_function, .node = node });
            }
        }
    }
    if (warnings.items.len == 0) return;
    // In source order, except that what an expression holds is warned
    // about before it, as it is read first: an operation before one it is
    // the left side of, a call's arguments before the call.
    std.mem.sort(Warning, warnings.items, {}, struct {
        fn lessThan(_: void, a: Warning, b: Warning) bool {
            const a_in_b = b.start <= a.start and a.end <= b.end and (a.start != b.start or a.end != b.end);
            const b_in_a = a.start <= b.start and b.end <= a.end and (a.start != b.start or a.end != b.end);
            if (a_in_b) return true;
            if (b_in_a) return false;
            return a.start < b.start;
        }
    }.lessThan);
    const file_source = if (ctx.file_source.len > 0) ctx.file_source else ctx.ast.source;
    if (ctx.warning_source.ptr != file_source.ptr or ctx.warning_source.len != file_source.len) {
        ctx.warning_line_starts = try buildLineStarts(ctx.a, file_source);
        ctx.warning_source = file_source;
    }
    ctx.legacy_if_warned_on_parse = true;
    for (warnings.items) |w| {
        if (w.kind == .if_function) {
            const n = ctx.ast.getNode(w.node);
            try warnLegacyIfFunction(ctx.ast, ctx, n.payload, ctx.ast.getExtraU32(n.payload + 2), .{ .start = n.span_start, .end = n.span_end });
            continue;
        }
        const pos = data_mod.spanStartLineColOneBased(file_source.len, ctx.warning_line_starts, w.start);
        const end_pos = data_mod.spanStartLineColOneBased(file_source.len, ctx.warning_line_starts, w.end);
        var msg_buf: std.Io.Writer.Allocating = .init(ctx.a);
        defer msg_buf.deinit();
        if (w.kind == .misplaced_rest) {
            // Beside the argument, the rest argument it follows.
            const rest_pos = data_mod.spanStartLineColOneBased(file_source.len, ctx.warning_line_starts, w.parsed.?.other[0]);
            const rest_end = data_mod.spanStartLineColOneBased(file_source.len, ctx.warning_line_starts, w.parsed.?.other[1]);
            const line_start = ctx.warning_line_starts[rest_pos.line - 1];
            const line_end = error_format.lineTextEnd(file_source, line_start);
            error_format.fillTraceFrame(&error_format.error_state.secondary, ctx.module_path, "", rest_pos.line, rest_pos.col, rest_end.line, rest_end.col, file_source[line_start..line_end]);
            error_format.error_state.has_secondary = true;
            error_format.setSpanLabelsSharedBox(if (w.parsed.?.kind == .named_after_rest) "named argument" else "positional argument", "rest argument");
        }
        const msg = if (w.parsed) |parsed| blk: {
            writeParseWarningMessage(ctx, parsed, &msg_buf.writer) catch return error.OutOfMemory;
            break :blk msg_buf.written();
        } else switch (w.kind) {
            .strict_unary => blk: {
                writeStrictUnaryMessage(ctx.ast, ctx.pool, w.node, &msg_buf.writer) catch return error.OutOfMemory;
                break :blk msg_buf.written();
            },
            else => "Sass @import rules are deprecated and will be removed in Dart Sass 3.0.0.\n\nMore info and automated migrator: https://sass-lang.com/d/import",
        };
        deprecation_mod.emitDeprecationSpan(opts, w.kind, msg, ctx.module_path, pos.line, pos.col, end_pos.line, end_pos.col) catch |err| switch (err) {
            error.FatalDeprecation => {
                error_format.recordErrorSpan(w.start, w.end, 0);
                return error.SassError;
            },
            else => return error.SassError,
        };
    }
}

fn writeParseWarningMessage(ctx: *Ctx, w: ast_flat.ParseWarning, out: *std.Io.Writer) std.Io.Writer.Error!void {
    const error_in_2 = "\nThis will be an error in Dart Sass 2.0.0.";
    switch (w.kind) {
        .moz_document => try out.writeAll("@-moz-document is deprecated and support will be removed in Dart Sass 2.0.0.\n\nFor details, see https://sass-lang.com/d/moz-document."),
        .named_after_rest => try out.writeAll("Named arguments must come before rest arguments." ++ error_in_2),
        .positional_after_rest => try out.writeAll("Positional arguments must come before rest arguments." ++ error_in_2),
        .repeated_default => try out.writeAll("!default should only be written once for each variable." ++ error_in_2),
        .repeated_global => try out.writeAll("!global should only be written once for each variable." ++ error_in_2),
        .elseif => try out.writeAll("@elseif is deprecated and will not be supported in future Sass versions.\n\nRecommendation: @else if"),
        .private_configuration => try out.writeAll("Configuring private variables is deprecated." ++ error_in_2),
        .function_declaration_name => try out.writeAll("Custom functions with this name are deprecated and will be removed in a future\nrelease. Please choose a different name.\nMore info: https://sass-lang.com/d/function-name"),
        .prefixed_expression, .invalid_prefixed_expression, .prefixed_url => {
            const is_url = w.kind == .prefixed_url;
            try out.print("Vendor-prefixed {s}() functions will no longer have special parsing in a future release of Dart Sass. Once that happens, this argument will {s}. To preserve current behavior:\n\n", .{
                if (is_url) "url" else "expression",
                if (w.kind == .invalid_prefixed_expression) "no longer be valid syntax" else "be parsed as SassScript",
            });
            if (is_url) {
                // Sass suggests this, though no such function exists.
                try out.writeAll("null(#{");
            } else {
                const source = ctx.ast.source[@min(w.start, ctx.ast.source.len)..@min(w.end, ctx.ast.source.len)];
                const name = css_utils.unescapeSassIdentifier(ctx.a, source[0 .. std.mem.indexOfScalar(u8, source, '(') orelse source.len]) catch return error.WriteFailed;
                for (name) |c| try out.writeByte(std.ascii.toLower(c));
                try out.writeAll("(#{");
            }
            try writeFunctionTextAsString(ctx, w.node, if (is_url) .url else .arguments, out);
            try out.writeAll("})\n\nMore info: https://sass-lang.com/d/function-name");
        },
        .prefixed_progid => {
            try out.writeAll("Vendor-prefixed progid:...() functions will no longer be supported in a future release of Dart Sass. To preserve current behavior:\n\n#{");
            try writeFunctionTextAsString(ctx, w.node, .progid, out);
            try out.writeAll("}\n\nMore info: https://sass-lang.com/d/function-name");
        },
    }
}

/// The text of an opaque function `node` as a Sass string: all of it, its
/// arguments only, or `url(` before them. In single quotes when only double
/// ones are in it, interpolation aside.
fn writeFunctionTextAsString(ctx: *Ctx, node: NodeIndex, part: enum { progid, arguments, url }, out: *std.Io.Writer) std.Io.Writer.Error!void {
    const n = ctx.ast.getNode(node);
    const single = [_]u32{ 0, n.payload };
    const slots: []const u32 = if (n.tag == .expr_text_template)
        ctx.ast.extra.items[n.payload + 1 ..][0 .. ctx.ast.getExtraU32(n.payload) * 2]
    else
        &single;
    var has_double = false;
    var has_single = false;
    var i: usize = 0;
    while (i < slots.len) : (i += 2) {
        if (slots[i] != 0) continue;
        const text = ctx.pool.get(@fromBackingInt(@intCast(slots[i + 1])));
        if (std.mem.indexOfScalar(u8, text, '"') != null) has_double = true;
        if (std.mem.indexOfScalar(u8, text, '\'') != null) has_single = true;
    }
    const quote: u8 = if (has_double and !has_single) '\'' else '"';
    try out.writeByte(quote);
    if (part == .url) try out.writeAll("url(");
    i = 0;
    while (i < slots.len) : (i += 2) {
        if (slots[i] != 0) {
            try out.writeAll("#{");
            try writeExprAsSass(ctx.ast, ctx.pool, @fromBackingInt(@intCast(slots[i + 1])), out);
            try out.writeByte('}');
            continue;
        }
        var text = ctx.pool.get(@fromBackingInt(@intCast(slots[i + 1])));
        // A function in another one has its text in both warnings.
        if (!stack_guard.chargeWork(text.len)) return error.WriteFailed;
        if (i == 0) {
            const open = std.mem.indexOfScalar(u8, text, '(') orelse 0;
            switch (part) {
                .progid => for (text[0..open]) |c| {
                    // The name after the colon keeps its case.
                    if (c == ':') break;
                    try out.writeByte(std.ascii.toLower(c));
                },
                .arguments, .url => {},
            }
            text = if (part == .progid) text[std.mem.indexOfScalar(u8, text, ':') orelse 0 ..] else text[@min(open + 1, text.len)..];
            if (part == .url) text = std.mem.trimStart(u8, text, " \t\r\n\x0c");
        }
        if (i + 2 == slots.len and std.mem.endsWith(u8, text, ")")) {
            if (part != .progid) text = text[0 .. text.len - 1];
            if (part == .url) text = css_utils.trimUnquotedUrlContents(text);
        }
        for (text, 0..) |c, k| {
            if (c == '\n') {
                try out.writeAll("\\a");
                if (k + 1 < text.len and (std.ascii.isHex(text[k + 1]) or std.ascii.isWhitespace(text[k + 1]))) try out.writeByte(' ');
                continue;
            }
            if (c == quote or c == '\\') try out.writeByte('\\');
            try out.writeByte(c);
        }
    }
    if (part == .url) try out.writeByte(')');
    try out.writeByte(quote);
}

/// The `+` or `-` of an operation written with whitespace before it and
/// none after, which reads as the sign of the right operand.
fn strictUnaryOperator(ast: *const ast_flat.Ast, node: NodeIndex) ?u8 {
    const n = ast.getNode(node);
    const off: ExtraIndex = n.payload;
    const op: AstBinOp = @fromBackingInt(@intCast(@as(u8, @truncate(ast.getExtraU32(off + 2)))));
    if (op != .add and op != .sub) return null;
    const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
    const source = ast.source;
    var i: usize = ast.getNode(lhs).span_end;
    if (i == 0 or i >= source.len) return null;
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    if (i == ast.getNode(lhs).span_end) return null;
    if (i + 1 >= source.len or (source[i] != '+' and source[i] != '-')) return null;
    if (std.ascii.isWhitespace(source[i + 1])) return null;
    return source[i];
}

fn writeStrictUnaryOperand(ast: *const ast_flat.Ast, pool: anytype, node: NodeIndex, w: *std.Io.Writer) !void {
    const n = ast.getNode(node);
    if ((n.tag == .expr_number_literal or n.tag == .expr_number_immediate) and n.span_start < n.span_end and n.span_end <= ast.source.len) {
        var text = ast.source[n.span_start..n.span_end];
        if (text[0] == '+') text = text[1..];
        if (text.len > 0 and text[0] == '.') try w.writeByte('0');
        if (text.len > 1 and text[0] == '-' and text[1] == '.') {
            try w.writeAll("-0");
            text = text[1..];
        }
        return w.writeAll(text);
    }
    try writeExprAsSass(ast, pool, node, w);
}

fn writeStrictUnaryMessage(ast: *const ast_flat.Ast, pool: anytype, node: NodeIndex, w: *std.Io.Writer) !void {
    const op = strictUnaryOperator(ast, node) orelse return;
    const n = ast.getNode(node);
    const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(n.payload)));
    const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(n.payload + 1)));
    var left: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer left.deinit();
    try writeStrictUnaryOperand(ast, pool, lhs, &left.writer);
    var right: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer right.deinit();
    // A number read with the operator as its sign is shown without it.
    const rn = ast.getNode(rhs);
    if ((rn.tag == .expr_number_literal or rn.tag == .expr_number_immediate) and rn.span_start < ast.source.len and
        (ast.source[rn.span_start] == '+' or ast.source[rn.span_start] == '-'))
    {
        var text = ast.source[rn.span_start + 1 .. rn.span_end];
        if (text.len > 0 and text[0] == '.') try right.writer.writeByte('0');
        try right.writer.writeAll(text);
        text = "";
    } else {
        try writeStrictUnaryOperand(ast, pool, rhs, &right.writer);
    }
    try w.print(
        "This operation is parsed as:\n\n    {s} {c} {s}\n\nbut you may have intended it to mean:\n\n    {s} ({c}{s})\n\n" ++
            "Add a space after {c} to clarify that it's meant to be a binary operation, or wrap\n" ++
            "it in parentheses to make it a unary operation. This will be an error in future\n" ++
            "versions of Sass.\n\nMore info and automated migrator: https://sass-lang.com/d/strict-unary",
        .{ left.written(), op, right.written(), left.written(), op, right.written(), op },
    );
}

/// A Sass `@import` in control flow or a callable fails the parse, before
/// anything is evaluated or warned about.
fn checkImportPlacement(ctx: *Ctx) ResolveError!void {
    if (isPlainCssStylesheetPath(ctx.module_path)) return;
    const tags = ctx.ast.nodes.items(.tag);
    for (tags, 0..) |tag, idx| {
        if (tag != .stmt_import) continue;
        const stmt = ctx.ast.getNode(@fromBackingInt(@intCast(idx)));
        if (importStmtIsCssOnly(ctx, stmt)) continue;
        for (tags, ctx.ast.nodes.items(.span_start), ctx.ast.nodes.items(.span_end)) |outer, start, end| {
            switch (outer) {
                .stmt_if, .stmt_each, .stmt_for, .stmt_while, .stmt_mixin_decl, .stmt_function_decl => {},
                else => continue,
            }
            if (!(start < stmt.span_start and stmt.span_end <= end)) continue;
            var stmt_end = stmt.span_end;
            if (stmt_end > stmt.span_start and stmt_end <= ctx.ast.source.len and ctx.ast.source[stmt_end - 1] == ';') stmt_end -= 1;
            error_format.recordErrorSpan(stmt.span_start, stmt_end, 0);
            error_format.setContextMessage("This at-rule is not allowed here.");
            return error.SassError;
        }
    }
}

/// Whether an `@import` URL loads a Sass file, which is deprecated: no
/// media query follows it, and it is no plain CSS import. An interpolated
/// quoted URL is one too.
fn importUrlIsDeprecated(ctx: *Ctx, stmt: AstNode, url_node: NodeIndex) bool {
    _ = url_node;
    return !importStmtIsCssOnly(ctx, stmt);
}

/// An expression as Sass writes it back: operators with a space on each
/// side, list items after `, ` or ` `, and anything else as written.
fn writeExprAsSass(ast: *const ast_flat.Ast, pool: anytype, node: NodeIndex, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const n = ast.getNode(node);
    const source = ast.source;
    switch (n.tag) {
        .expr_binary_op, .expr_slash_expr => {
            const off: ExtraIndex = n.payload;
            const lhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off)));
            const rhs: NodeIndex = @fromBackingInt(@intCast(ast.getExtraU32(off + 1)));
            const op_text: []const u8 = if (n.tag == .expr_slash_expr) "/" else switch (@as(AstBinOp, @fromBackingInt(@intCast(@as(u8, @truncate(ast.getExtraU32(off + 2))))))) {
                .log_or => "or",
                .log_and => "and",
                .eq => "==",
                .ne => "!=",
                .gt => ">",
                .lt => "<",
                .ge => ">=",
                .le => "<=",
                .add => "+",
                .sub => "-",
                .mul => "*",
                .div => "/",
                .mod => "%",
                .single_eq => "=",
            };
            try writeExprAsSass(ast, pool, lhs, w);
            try w.print(" {s} ", .{op_text});
            // `1+2` is read with the operator as the sign of the number.
            const rn = ast.getNode(rhs);
            var op_at: usize = ast.getNode(lhs).span_end;
            while (op_at < source.len and std.ascii.isWhitespace(source[op_at])) op_at += 1;
            if ((rn.tag == .expr_number_literal or rn.tag == .expr_number_immediate) and rn.span_start == op_at and
                rn.span_start < rn.span_end and rn.span_end <= source.len and
                (source[rn.span_start] == '+' or source[rn.span_start] == '-'))
            {
                try w.writeAll(source[rn.span_start + 1 .. rn.span_end]);
            } else {
                try writeExprAsSass(ast, pool, rhs, w);
            }
        },
        .expr_paren => {
            const inner: NodeIndex = @fromBackingInt(@intCast(n.payload));
            try w.writeByte('(');
            try writeExprAsSass(ast, pool, inner, w);
            try w.writeByte(')');
        },
        .expr_bracketed_list => {
            const raw = readChildList(ast, n.payload);
            try w.writeByte('[');
            for (raw, 0..) |u, i| {
                if (i != 0) try w.writeAll(", ");
                try writeExprAsSass(ast, pool, @fromBackingInt(@intCast(u)), w);
            }
            try w.writeByte(']');
        },
        .expr_func_call => {
            const off: ExtraIndex = n.payload;
            const argc = ast.getExtraU32(off + 2);
            const text = if (n.span_start <= n.span_end and n.span_end <= source.len) source[n.span_start..n.span_end] else "";
            const open = std.mem.indexOfScalar(u8, text, '(') orelse return w.writeAll(text);
            try w.writeAll(text[0 .. open + 1]);
            const arg_nodes_start: ExtraIndex = off + 3;
            for (0..argc) |i| {
                if (i != 0) try w.writeAll(", ");
                const name: InternId = @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + argc + @as(u32, @intCast(i)))));
                if (name != .none) try w.print("${s}: ", .{pool.get(name)});
                try writeExprAsSass(ast, pool, @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i))))), w);
            }
            try w.writeByte(')');
        },
        .expr_comma_list, .expr_space_list => {
            const raw = readChildList(ast, n.payload);
            const parenthesized = n.tag == .expr_comma_list and n.span_start < source.len and source[n.span_start] == '(';
            if (parenthesized) try w.writeByte('(');
            for (raw, 0..) |u, i| {
                if (i != 0) try w.writeAll(if (n.tag == .expr_comma_list) ", " else " ");
                try writeExprAsSass(ast, pool, @fromBackingInt(@intCast(u)), w);
            }
            if (parenthesized) try w.writeByte(')');
        },
        .expr_interp => {
            try w.writeAll("#{");
            try writeExprAsSass(ast, pool, @fromBackingInt(@intCast(n.payload)), w);
            try w.writeByte('}');
        },
        else => {
            if (n.span_start > n.span_end or n.span_end > source.len) return;
            const text = std.mem.trim(u8, source[n.span_start..n.span_end], " \t\r\n");
            // Sass writes a string in double quotes unless they are in it.
            if (n.tag == .expr_string_literal and text.len >= 2 and text[0] == '\'' and
                std.mem.indexOfAny(u8, text[1 .. text.len - 1], "\"\\") == null)
            {
                return w.print("\"{s}\"", .{text[1 .. text.len - 1]});
            }
            try w.writeAll(text);
        },
    }
}

fn isLegacyIfCall(ast: *const ast_flat.Ast, ctx: *Ctx, n: AstNode) bool {
    const ns_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(n.payload + 1)));
    const name_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(n.payload)));
    if (ns_id != .none or !identifierEq(ctx.pool.get(name_id), "if")) return false;
    // The CSS if() syntax is no Sass if().
    if (ast.getExtraU32(n.payload + 2) == 0) return false;
    if (n.span_start >= n.span_end or n.span_end > ast.source.len) return false;
    const call_text = std.mem.trim(u8, ast.source[n.span_start..n.span_end], " \t\r\n");
    const open_idx = std.mem.indexOfScalar(u8, call_text, '(') orelse return false;
    const close_idx = findMatchingParenSimple(call_text, open_idx) orelse return true;
    return !isCssIfSyntax(call_text[open_idx + 1 .. close_idx]);
}

fn warnLegacyIfFunction(ast: *const ast_flat.Ast, ctx: *Ctx, call_extra: ExtraIndex, arg_count: u32, span: Span) ResolveError!void {
    const loader = ctx.loader orelse return;
    const opts = loader.deprecation_opts orelse return;
    if (!deprecation_mod.mayReport(opts, .if_function)) return;
    const source = ast.source;
    const head = "The Sass if() syntax is deprecated in favor of the modern CSS syntax.";
    const more_info = "More info: https://sass-lang.com/d/if-function";
    var suggestion: ?[]u8 = null;
    defer if (suggestion) |text| ctx.a.free(text);
    if (arg_count == 3) {
        const arg_nodes_start: ExtraIndex = call_extra + 3;
        const arg_names_start: ExtraIndex = arg_nodes_start + arg_count;
        var texts: [3][]const u8 = undefined;
        var owned_texts: [3]?[]const u8 = .{ null, null, null };
        defer for (owned_texts) |t| if (t) |text| ctx.a.free(text);
        var positional = true;
        for (0..3) |i| {
            const name: InternId = @fromBackingInt(@intCast(ast.getExtraU32(arg_names_start + @as(u32, @intCast(i)))));
            if (name != .none) positional = false;
            const node = ast.getNode(@fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i))))));
            if (node.span_end > source.len or node.span_start > node.span_end) positional = false;
            if (positional) {
                var aw = std.Io.Writer.Allocating.init(ctx.a);
                errdefer aw.deinit();
                writeExprAsSass(ast, ctx.pool, @fromBackingInt(@intCast(ast.getExtraU32(arg_nodes_start + @as(u32, @intCast(i))))), &aw.writer) catch return error.OutOfMemory;
                texts[i] = try aw.toOwnedSlice();
                owned_texts[i] = texts[i];
            }
        }
        if (positional) {
            suggestion = if (std.mem.eql(u8, texts[2], "null"))
                try std.fmt.allocPrint(ctx.a, "if(sass({s}): {s})", .{ texts[0], texts[1] })
            else
                try std.fmt.allocPrint(ctx.a, "if(sass({s}): {s}; else: {s})", .{ texts[0], texts[1], texts[2] });
        }
    }
    const msg = if (suggestion) |text|
        try std.fmt.allocPrint(ctx.a, "{s}\n\nSuggestion: {s}\n\n{s}", .{ head, text, more_info })
    else
        try std.fmt.allocPrint(ctx.a, "{s}\n\n{s}", .{ head, more_info });
    defer ctx.a.free(msg);
    // Inside a sub-parse, positions are moved into the module's source.
    const start: u32 = @intCast(@as(i64, span.start) + ctx.sub_source_delta);
    const end: u32 = @intCast(@as(i64, span.end) + ctx.sub_source_delta);
    const file_source = if (ctx.file_source.len > 0) ctx.file_source else source;
    if (ctx.warning_source.ptr != file_source.ptr or ctx.warning_source.len != file_source.len) {
        ctx.warning_line_starts = try buildLineStarts(ctx.a, file_source);
        ctx.warning_source = file_source;
    }
    const pos = data_mod.spanStartLineColOneBased(file_source.len, ctx.warning_line_starts, start);
    const end_pos = data_mod.spanStartLineColOneBased(file_source.len, ctx.warning_line_starts, end);
    deprecation_mod.emitDeprecationSpan(opts, .if_function, msg, ctx.module_path, pos.line, pos.col, end_pos.line, end_pos.col) catch |err| switch (err) {
        error.FatalDeprecation => {
            error_format.recordErrorSpan(start, end, 0);
            return error.SassError;
        },
        else => return error.SassError,
    };
}

const CallableDeclKind = data_mod.CallableKind;

/// The spelling names of functions and mixins are compared in.
fn callableNameKey(ctx: *Ctx, name: []const u8) ResolveError!InternId {
    return try internIdentifierDashCanonical(ctx.pool, ctx.a, try ctx.pool.intern(name));
}

const DeclaredCallable = struct {
    id: u32,
    /// `scopes.items.len` where it is declared.
    level: u32,
};

/// The function or mixin `name` is where the code being resolved is written:
/// the last one declared before it in the innermost scope that has one.
fn declaredCallable(ctx: *Ctx, kind: CallableDeclKind, name: []const u8) ResolveError!?DeclaredCallable {
    if (ctx.block_callables.items.len == 0 and ctx.prog.global_callables.items.len == 0) return null;
    const key: data_mod.CallableKey = .{ .kind = kind, .name = try callableNameKey(ctx, name) };
    var block = ctx.prog.last_block_callable.get(key) orelse data_mod.no_prev;
    while (block != data_mod.no_prev) {
        const entry = ctx.block_callables.items[block];
        if (entry.id != data_mod.no_callable_id) return .{ .id = entry.id, .level = entry.level };
        // An import has replaced those of its scope.
        while (block != data_mod.no_prev and ctx.block_callables.items[block].level == entry.level) block = ctx.block_callables.items[block].prev;
    }
    var index = ctx.prog.last_global_callable.get(key) orelse return null;
    if (ctx.callable_default_global_count) |count| while (index >= count) {
        index = ctx.prog.global_callables.items[index].prev;
        if (index == data_mod.no_prev) return null;
    };
    const id = ctx.prog.global_callables.items[index].id;
    return if (id == data_mod.no_callable_id) null else .{ .id = id, .level = 0 };
}

/// Notes a lookup of `name` that a declaration resolved later may change:
/// one in a callable, which may run after that.
fn noteLateLookup(ctx: *Ctx, lookup: data_mod.LateLookup, name: []const u8) ResolveError!void {
    if (!ctx.in_callable) return;
    var noted = lookup;
    noted.key.name = try callableNameKey(ctx, name);
    noted.global_count = ctx.callable_default_global_count orelse @intCast(ctx.prog.global_callables.items.len);
    const last = try ctx.prog.last_late_lookup.getOrPut(ctx.a, noted.key);
    noted.prev = if (last.found_existing) last.value_ptr.* else data_mod.no_prev;
    last.value_ptr.* = @intCast(ctx.prog.late_lookups.items.len);
    try ctx.prog.late_lookups.append(ctx.a, noted);
}

/// The same for the callable that a `meta` function is asked for by a name
/// that is known here.
fn noteLateMetaLookup(ctx: *Ctx, node: ExprIndex, builtin_id: u32, args: []const ExprIndex, arg_names: []const InternId) ResolveError!void {
    if (!ctx.in_callable) return;
    const kind: CallableDeclKind, const use: data_mod.LateLookup.Use = switch (builtin_id) {
        meta_function_exists_id => .{ .function, .exists },
        meta_mixin_exists_id => .{ .mixin, .exists },
        builtin_mod.meta_get_function_id => .{ .function, .get },
        builtin_mod.meta_get_mixin_id => .{ .mixin, .get },
        else => return,
    };
    const module_index: usize = if (use == .get and kind == .function) 2 else 1;
    var name_expr: ?ExprIndex = null;
    for (args, arg_names, 0..) |arg, arg_name, i| {
        if (arg_name == call_arg_splat_sentinel) return;
        if (if (arg_name == .none) i == 0 else argNameEq(ctx, arg_name, "name")) {
            if (name_expr != null) return;
            name_expr = arg;
        } else if (use == .get and kind == .function and (if (arg_name == .none) i == 1 else argNameEq(ctx, arg_name, "css"))) {
            // A plain CSS function.
            if (!isLiteralNull(ctx, arg) and (literalBoolValue(ctx, arg) orelse true)) return;
        } else if ((if (arg_name == .none) i != module_index else !argNameEq(ctx, arg_name, "module")) or !isLiteralNull(ctx, arg)) {
            // One of a module's, or an error.
            return;
        }
    }
    const text = (try literalNameText(ctx, name_expr orelse return)) orelse return;
    defer text.deinit(ctx.a);
    const declared = try declaredCallable(ctx, kind, text.text);
    try noteLateLookup(ctx, .{
        .key = .{ .kind = kind, .name = .none },
        .use = use,
        .node = node,
        .level = if (declared) |target| target.level else 0,
    }, text.text);
}

/// Makes a lookup find what the variable `slot` holds once a declaration
/// has set it.
fn bindLateLookup(ctx: *Ctx, lookup: *data_mod.LateLookup, slot: SlotId) ResolveError!void {
    if (lookup.slot == slot) return;
    lookup.slot = slot;
    const prog = ctx.prog;
    const node = lookup.node;
    const is_include = lookup.key.kind == .mixin and lookup.use == .call;
    const span = if (is_include) prog.stmts.items[node].span else prog.exprs.items[node].span;
    // Read from the module, not from the frame that runs: the variable is
    // younger than the callable.
    const cidx: u32 = @intCast(prog.cross_var_refs.items.len);
    try prog.cross_var_refs.append(ctx.a, .{ .module_id = local_module_id_sentinel, .slot = slot });
    const holder = try appendExpr(prog, ctx.a, .{ .kind = .cross_var_ref, .payload = cidx, .span = span });
    if (is_include) {
        const stmt = prog.stmts.items[node];
        if (stmt.kind == .include) {
            const include = &prog.include_stmts.items[stmt.payload];
            const is_builtin = include.mixin_id == load_css_mixin_sentinel or include.mixin_id == css_mixin_sentinel or include.mixin_id == apply_mixin_sentinel;
            if (!is_builtin) {
                include.late_callee = try appendLateCallee(ctx, include.late_callee, holder, span);
                return;
            }
        }
        const branch: StmtIndex = @intCast(prog.stmts.items.len);
        const iidx: u32 = @intCast(prog.include_stmts.items.len);
        try prog.include_stmts.append(ctx.a, .{
            .callee_module = local_module_id_sentinel,
            .mixin_id = data_mod.no_callable_id,
            .callee_name = lookup.name_id,
            .late_callee = holder,
            .arg_start = lookup.arg_start,
            .arg_count = lookup.arg_count,
            .content_block = lookup.content_block,
        });
        try prog.stmts.append(ctx.a, .{ .kind = .include, .payload = iidx, .span = span, .origin_id = stmt.origin_id });
        try prog.stmts.append(ctx.a, stmt);
        lookup.node = branch + 1;
        const bstart: u32 = @intCast(prog.if_branches.items.len);
        try prog.if_branches.append(ctx.a, .{ .cond_expr = holder, .body_start = branch, .body_len = 1 });
        try prog.if_branches.append(ctx.a, .{ .cond_expr = null, .body_start = branch + 1, .body_len = 1 });
        const if_idx: u32 = @intCast(prog.if_stmts.items.len);
        try prog.if_stmts.append(ctx.a, .{ .branches_start = bstart, .branches_count = 2 });
        prog.stmts.items[node] = .{ .kind = .if_chain, .payload = if_idx, .span = span, .origin_id = stmt.origin_id };
        return;
    }
    const expr = prog.exprs.items[node];
    if (lookup.use == .call and expr.kind == .call) {
        const call = &prog.call_exprs.items[expr.payload];
        call.late_callee = try appendLateCallee(ctx, call.late_callee, holder, span);
        return;
    }
    const other = try appendExpr(prog, ctx.a, expr);
    lookup.node = other;
    const replacement = switch (lookup.use) {
        .call => blk: {
            const call_idx: u32 = @intCast(prog.call_exprs.items.len);
            try prog.call_exprs.append(ctx.a, .{
                .callee_module = local_module_id_sentinel,
                .callee_id = data_mod.no_callable_id,
                .callee_name = lookup.name_id,
                .late_callee = holder,
                .arg_start = lookup.arg_start,
                .arg_count = lookup.arg_count,
            });
            const call = try appendExpr(prog, ctx.a, .{ .kind = .call, .payload = call_idx, .span = span });
            break :blk try appendIfBuiltinExpr(ctx, holder, call, other, span);
        },
        .exists => try appendIfBuiltinExpr(ctx, holder, try appendBoolLiteralExpr(ctx, true, span), other, span),
        .get => try appendIfBuiltinExpr(ctx, holder, holder, other, span),
    };
    prog.exprs.items[node] = prog.exprs.items[replacement];
}

/// `first`, or `second` when that is no callable.
fn appendLateCallee(ctx: *Ctx, first: ExprIndex, second: ExprIndex, span: Span) ResolveError!ExprIndex {
    if (first == data_mod.no_expr) return second;
    return try appendBinaryResolvedExpr(ctx, first, second, .or_op, span);
}

/// Notes the declaration of a function or mixin, which is about to be
/// resolved, and gives the lookups before it that may find it the variable
/// it sets. Returns that variable, if there is one.
fn declareCallable(ctx: *Ctx, kind: CallableDeclKind, name: []const u8, id: u32) ResolveError!?SlotId {
    const key: data_mod.CallableKey = .{ .kind = kind, .name = try callableNameKey(ctx, name) };
    const level: u32 = @intCast(ctx.scopes.items.len);
    if (level == 0) {
        // Lookups are given it once the whole module is resolved.
        try noteGlobalCallable(ctx, key, id);
        return try declareCallableVariable(ctx, kind, ctx.pool.get(key.name));
    }
    var slot: ?SlotId = null;
    var around = level;
    while (around > 0) {
        around -= 1;
        if (!ctx.scope_flags.items[around].is_content_boundary) continue;
        ctx.scope_flags.items[around].has_callables = true;
        break;
    }
    var start = ctx.scope_flags.items[level - 1].late_lookups_start;
    const last = try ctx.prog.last_block_callable.getOrPut(ctx.a, key);
    const prev = if (last.found_existing) last.value_ptr.* else data_mod.no_prev;
    last.value_ptr.* = @intCast(ctx.block_callables.items.len);
    if (prev != data_mod.no_prev and ctx.block_callables.items[prev].level == level) {
        // It has given its variable to those before it.
        slot = ctx.block_callables.items[prev].slot;
        start = ctx.block_callables.items[prev].late_lookups_end;
    }
    var next = ctx.prog.last_late_lookup.get(key) orelse data_mod.no_prev;
    while (next != data_mod.no_prev and next >= start) {
        const lookup = &ctx.prog.late_lookups.items[next];
        next = lookup.prev;
        if (lookup.level > level) continue;
        const variable = slot orelse blk: {
            const unique = try std.fmt.allocPrint(ctx.a, "#{d}", .{ctx.prog.cross_var_refs.items.len});
            defer ctx.a.free(unique);
            break :blk try declareCallableVariable(ctx, kind, unique);
        };
        slot = variable;
        try bindLateLookup(ctx, lookup, variable);
    }
    try ctx.block_callables.append(ctx.a, .{
        .key = key,
        .prev = prev,
        .id = id,
        .level = level,
        .slot = slot,
        .late_lookups_end = @intCast(ctx.prog.late_lookups.items.len),
    });
    return slot;
}

fn declareCallableVariable(ctx: *Ctx, kind: CallableDeclKind, name: []const u8) ResolveError!SlotId {
    const variable = try data_mod.declaredCallableVariable(ctx.a, kind, name);
    defer ctx.a.free(variable);
    const id = try ctx.pool.intern(variable);
    return try ctx.declareGlobal(id);
}

/// Gives the lookups in callables the global declarations resolved after
/// them.
fn bindGlobalLateLookups(ctx: *Ctx) ResolveError!void {
    for (ctx.prog.late_lookups.items) |*lookup| {
        if (lookup.level != 0) continue;
        const index = ctx.prog.last_global_callable.get(lookup.key) orelse continue;
        if (index < lookup.global_count) continue;
        try bindLateLookup(ctx, lookup, try declareCallableVariable(ctx, lookup.key.kind, ctx.pool.get(lookup.key.name)));
    }
    ctx.prog.late_lookups.clearRetainingCapacity();
    ctx.prog.last_late_lookup.clearRetainingCapacity();
}

/// A declaration runs where it is written: it sets its variable there.
fn appendCallableDeclaredStmt(ctx: *Ctx, kind: CallableDeclKind, module_id: u32, id: u32, name_id: InternId, slot: ?SlotId, span: Span) ResolveError!StmtIndex {
    const variable = slot orelse return try appendNoop(ctx, span);
    const bidx: u32 = @intCast(ctx.prog.builtin_calls.items.len);
    try ctx.prog.builtin_calls.append(ctx.a, .{
        .builtin_id = if (kind == .function) builtin_mod.meta_get_function_id else builtin_mod.meta_get_mixin_id,
        .arg_start = 0,
        .arg_count = 0,
        .prebound_kind = if (kind == .function) .function else .mixin,
        .prebound_module = module_id,
        .prebound_id = id,
        .prebound_accepts_content = kind == .mixin and module_id == local_module_id_sentinel and mixinAcceptsContentById(ctx, id),
        .prebound_capture_callers_locals = if (module_id != local_module_id_sentinel) false else if (kind == .function) functionCapturesCallersLocalsById(ctx, id) else mixinCapturesCallersLocalsById(ctx, id),
        .prebound_name = name_id,
    });
    const value_expr = try appendExpr(ctx.prog, ctx.a, .{ .kind = .builtin_call, .payload = bidx, .span = span });
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const aidx: u32 = @intCast(ctx.prog.assign_stmts.items.len);
    try ctx.prog.assign_stmts.append(ctx.a, .{ .slot = variable, .value_expr = value_expr, .default = false, .global = true });
    try ctx.prog.stmts.append(ctx.a, .{ .kind = .assign_var, .payload = aidx, .span = span, .origin_id = ctx.currentOrigin() });
    return idx;
}

fn appendIfBuiltinExpr(ctx: *Ctx, cond: ExprIndex, if_true: ExprIndex, if_false: ExprIndex, span: Span) ResolveError!ExprIndex {
    const astart: u32 = @intCast(ctx.prog.call_args.items.len);
    try ctx.prog.call_args.append(ctx.a, cond);
    try ctx.prog.call_args.append(ctx.a, if_true);
    try ctx.prog.call_args.append(ctx.a, if_false);
    try ctx.prog.call_arg_names.append(ctx.a, .none);
    try ctx.prog.call_arg_names.append(ctx.a, .none);
    try ctx.prog.call_arg_names.append(ctx.a, .none);

    const cidx: u32 = @intCast(ctx.prog.call_exprs.items.len);
    try ctx.prog.call_exprs.append(ctx.a, .{
        .callee_module = 0,
        .callee_id = std.math.maxInt(u32),
        .arg_start = astart,
        .arg_count = 3,
    });
    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .if_builtin, .payload = cidx, .span = span });
}

fn resolveLegacyIfBuiltinExpr(
    ctx: *Ctx,
    args: []const ExprIndex,
    arg_names: []const InternId,
    span: Span,
) ResolveError!ExprIndex {
    if (args.len != arg_names.len) return error.SassError;

    // Too many arguments by position are reported before any is bound.
    var positional_count: usize = 0;
    for (arg_names) |name| {
        if (name == call_arg_splat_sentinel) break;
        if (name == .none) positional_count += 1;
    } else if (positional_count > 3) {
        var buf: [96]u8 = undefined;
        error_format.setContextMessage(error_format.formatTooManyPositional(&buf, 3, positional_count, positional_count != args.len) catch return error.SassError);
        noteLegacyIfDeclaration();
        return error.SassError;
    }

    var condition_expr: ?ExprIndex = null;
    var if_true_expr: ?ExprIndex = null;
    var if_false_expr: ?ExprIndex = null;
    var positional_index: usize = 0;
    var unknown: [8]InternId = undefined;
    var unknown_count: usize = 0;

    const appendPositional = struct {
        fn append(
            condition_expr_ptr: *?ExprIndex,
            if_true_expr_ptr: *?ExprIndex,
            if_false_expr_ptr: *?ExprIndex,
            positional_index_ptr: *usize,
            expr: ExprIndex,
        ) ResolveError!void {
            switch (positional_index_ptr.*) {
                0 => {
                    if (condition_expr_ptr.* != null) return error.SassError;
                    condition_expr_ptr.* = expr;
                },
                1 => {
                    if (if_true_expr_ptr.* != null) return error.SassError;
                    if_true_expr_ptr.* = expr;
                },
                2 => {
                    if (if_false_expr_ptr.* != null) return error.SassError;
                    if_false_expr_ptr.* = expr;
                },
                else => return error.SassError,
            }
            positional_index_ptr.* += 1;
        }
    }.append;

    for (args, 0..) |expr, i| {
        const arg_name = arg_names[i];

        if (arg_name == call_arg_splat_sentinel) {
            const ex = ctx.prog.exprs.items[expr];
            if (ex.kind == .list) {
                const list = ctx.prog.list_exprs.items[ex.payload];
                if (!list.is_map) {
                    var elem_i: u32 = 0;
                    while (elem_i < list.elem_count) : (elem_i += 1) {
                        try appendPositional(
                            &condition_expr,
                            &if_true_expr,
                            &if_false_expr,
                            &positional_index,
                            ctx.prog.list_elems.items[list.elem_start + elem_i],
                        );
                    }
                    continue;
                }
            }
            try appendPositional(
                &condition_expr,
                &if_true_expr,
                &if_false_expr,
                &positional_index,
                expr,
            );
            continue;
        }

        if (arg_name == .none) {
            try appendPositional(
                &condition_expr,
                &if_true_expr,
                &if_false_expr,
                &positional_index,
                expr,
            );
            continue;
        }

        if (argNameEq(ctx, arg_name, "condition")) {
            if (condition_expr != null) return error.SassError;
            condition_expr = expr;
            continue;
        }
        if (argNameEq(ctx, arg_name, "if-true")) {
            if (if_true_expr != null) return error.SassError;
            if_true_expr = expr;
            continue;
        }
        if (argNameEq(ctx, arg_name, "if-false")) {
            if (if_false_expr != null) return error.SassError;
            if_false_expr = expr;
            continue;
        }
        // A name of no parameter is reported once a missing one is not.
        if (unknown_count == unknown.len) return error.SassError;
        unknown[unknown_count] = arg_name;
        unknown_count += 1;
    }

    const missing: ?[]const u8 = if (condition_expr == null)
        legacy_if_missing_condition
    else if (if_true_expr == null)
        legacy_if_missing_if_true
    else if (if_false_expr == null)
        legacy_if_missing_if_false
    else
        null;
    if (missing) |msg| {
        error_format.setContextMessage(msg);
        noteLegacyIfDeclaration();
        return error.SassError;
    }
    if (unknown_count != 0) {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.writeAll(if (unknown_count == 1) "No parameter named " else "No parameters named ") catch {};
        for (unknown[0..unknown_count], 0..) |name_id, i| {
            if (i > 0) w.writeAll(if (i == unknown_count - 1) " or " else ", ") catch {};
            const raw = ctx.pool.get(name_id);
            w.print("${s}", .{if (raw.len > 0 and raw[0] == '$') raw[1..] else raw}) catch {};
        }
        w.writeAll(".") catch {};
        error_format.setContextMessage(w.buffered());
        noteLegacyIfDeclaration();
        return error.SassError;
    }

    const else_expr = if_false_expr.?;

    return appendIfBuiltinExpr(ctx, condition_expr.?, if_true_expr.?, else_expr, span);
}

fn appendNullLiteralExpr(ctx: *Ctx, span: Span) ResolveError!ExprIndex {
    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .literal_null, .payload = 0, .span = span });
}

fn appendBinaryResolvedExpr(ctx: *Ctx, lhs: ExprIndex, rhs: ExprIndex, op: BinOp, span: Span) ResolveError!ExprIndex {
    const bidx: u32 = @intCast(ctx.prog.binary_exprs.items.len);
    try ctx.prog.binary_exprs.append(ctx.a, .{ .lhs = lhs, .rhs = rhs, .op = op, .in_calculation = ctx.in_calculation_args });
    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .binary, .payload = bidx, .span = span });
}

fn appendUnaryResolvedExpr(ctx: *Ctx, operand: ExprIndex, op: UnaryOp, span: Span) ResolveError!ExprIndex {
    const uidx: u32 = @intCast(ctx.prog.unary_exprs.items.len);
    try ctx.prog.unary_exprs.append(ctx.a, .{ .operand = operand, .op = op });
    return try appendExpr(ctx.prog, ctx.a, .{ .kind = .unary, .payload = uidx, .span = span });
}

fn appendWrappedTextExpr(
    ctx: *Ctx,
    prefix: []const u8,
    inner: ExprIndex,
    suffix: []const u8,
    span: Span,
) ResolveError!ExprIndex {
    var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer parts.deinit(ctx.a);
    try appendLiteralExprPart(ctx, &parts, prefix, span);
    try parts.append(ctx.a, inner);
    try appendLiteralExprPart(ctx, &parts, suffix, span);
    return finishConcatExprParts(ctx, parts.items, span);
}

fn appendJoinedTextExpr(
    ctx: *Ctx,
    lhs: ExprIndex,
    sep: []const u8,
    rhs: ExprIndex,
    span: Span,
) ResolveError!ExprIndex {
    var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer parts.deinit(ctx.a);
    try parts.append(ctx.a, lhs);
    try appendLiteralExprPart(ctx, &parts, sep, span);
    try parts.append(ctx.a, rhs);
    return finishConcatExprParts(ctx, parts.items, span);
}

fn appendCssIfRenderedExpr(
    ctx: *Ctx,
    cond_text: ExprIndex,
    if_true: ExprIndex,
    if_false: ?ExprIndex,
    span: Span,
) ResolveError!ExprIndex {
    var parts: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer parts.deinit(ctx.a);
    try appendLiteralExprPart(ctx, &parts, "if(", span);
    try parts.append(ctx.a, cond_text);
    try appendLiteralExprPart(ctx, &parts, ": ", span);
    try parts.append(ctx.a, if_true);
    if (if_false) |else_expr| {
        try appendLiteralExprPart(ctx, &parts, "; else: ", span);
        try parts.append(ctx.a, else_expr);
    }
    try appendLiteralExprPart(ctx, &parts, ")", span);
    const interp = try appendInterpExprResolved(ctx, parts.items, span, false);
    // Branch values use their CSS serialization (quoted strings keep their
    // quotes), which is what interpolated calls with an interpolated name and
    // literal arguments already do.
    const flags = &ctx.prog.interp_exprs.items[ctx.prog.exprs.items[interp].payload];
    flags.source_name_has_interp = true;
    flags.source_args_have_interp = false;
    return interp;
}

const ResolvedCssIfClause = struct {
    cond: CssIfCondEval,
    value_expr: ExprIndex,
};

fn lowerResolvedCssIfClauses(
    ctx: *Ctx,
    clauses: []const ResolvedCssIfClause,
    index: usize,
    else_expr: ?ExprIndex,
    span: Span,
) ResolveError!?ExprIndex {
    if (index >= clauses.len) return else_expr;

    const clause = clauses[index];
    const next_expr = try lowerResolvedCssIfClauses(ctx, clauses, index + 1, else_expr, span);
    return switch (clause.cond) {
        .sass_true => clause.value_expr,
        .sass_false => next_expr,
        .css_unknown => |cond_text| try appendCssIfRenderedExpr(ctx, cond_text, clause.value_expr, next_expr, span),
        .sass_expr => |cond_expr| blk: {
            const fallback = next_expr orelse try appendNullLiteralExpr(ctx, span);
            break :blk try appendIfBuiltinExpr(ctx, cond_expr, clause.value_expr, fallback, span);
        },
    };
}

fn resolveCssIfSyntaxExpr(ctx: *Ctx, raw_call: []const u8, span: Span) ResolveError!?ExprIndex {
    const call_text = std.mem.trim(u8, raw_call, " \t\r\n");
    const open_idx = std.mem.indexOfScalar(u8, call_text, '(') orelse return null;
    const close_idx = findMatchingParenSimple(call_text, open_idx) orelse return null;
    if (close_idx != call_text.len - 1) return null;
    const args = call_text[open_idx + 1 .. close_idx];
    const css_only = !std.mem.eql(u8, call_text[0..open_idx], "if");
    if (css_only or isCssIfSyntax(args)) {
        if (cssIfConditionProblem(args)) |problem| {
            error_format.setContextMessage(problem.message);
            const lead: u32 = @intCast(raw_call.len - std.mem.trimStart(u8, raw_call, " \t\r\n").len);
            const pos: u32 = span.start + lead + @as(u32, @intCast(open_idx + 1 + problem.offset));
            error_format.recordErrorSpan(pos, pos, 0);
            return error.SassError;
        }
    }
    if (!isCssIfSyntax(args)) return null;
    if (!(try validateCssIfArguments(ctx.a, args))) {
        // spec: malformed css-if operator / substitution layout is rejected
        // during resolve instead of flowing through the symbolic lowering.
        if (error_format.currentContextMessage() == null) {
            if (try cssIfArgumentsGrammarMessage(args)) |message| error_format.setContextMessage(message);
        }
        return error.SassError;
    }

    var clauses = try splitCssIfClauses(ctx.a, args);
    defer clauses.deinit(ctx.a);
    if (clauses.items.len == 0) return error.SassError;

    var resolved_clauses: std.ArrayListUnmanaged(ResolvedCssIfClause) = .empty;
    defer resolved_clauses.deinit(ctx.a);
    try resolved_clauses.ensureTotalCapacity(ctx.a, clauses.items.len);
    var else_expr: ?ExprIndex = null;

    // Evaluate clauses left-to-right with short-circuit.
    // - Static true picks the branch immediately when no symbolic clause precedes it.
    // - Static false skips value resolution entirely.
    // - Symbolic/css clauses are lowered and keep scanning for fallback.
    // - First reachable else wins; trailing else clauses are ignored.
    var saw_terminal_else = false;
    for (clauses.items) |clause| {
        if (saw_terminal_else) continue;

        if (clause.is_else) {
            if (else_expr == null) else_expr = try resolveCssIfValueExpr(ctx, clause.value, span);
            saw_terminal_else = true;
            continue;
        }

        const cond_eval = (try evalCssIfConditionSymbolic(ctx, clause.condition, span)) orelse {
            // spec: unresolved top-level symbolic/css operator mix is malformed.
            return error.SassError;
        };

        switch (cond_eval) {
            .sass_false => continue,
            .sass_true => {
                const value_expr = try resolveCssIfValueExpr(ctx, clause.value, span);
                if (resolved_clauses.items.len == 0) {
                    return value_expr;
                }
                else_expr = value_expr;
                saw_terminal_else = true;
            },
            .css_unknown, .sass_expr => {
                const value_expr = try resolveCssIfValueExpr(ctx, clause.value, span);
                resolved_clauses.appendAssumeCapacity(.{
                    .cond = cond_eval,
                    .value_expr = value_expr,
                });
            },
        }
    }

    if (resolved_clauses.items.len == 0) {
        return else_expr orelse try appendNullLiteralExpr(ctx, span);
    }
    const lowered = try lowerResolvedCssIfClauses(ctx, resolved_clauses.items, 0, else_expr, span);
    return lowered orelse try appendNullLiteralExpr(ctx, span);
}

fn resolveCssIfLeadingComparisonExpr(ctx: *Ctx, raw_text: []const u8, span: Span) ResolveError!?ExprIndex {
    const text = std.mem.trim(u8, raw_text, " \t\r\n");
    if (!std.ascii.startsWithIgnoreCase(text, "if(")) return null;

    const call_open_idx = std.mem.indexOfScalar(u8, text, '(') orelse return null;
    const call_close_idx = findMatchingParenSimple(text, call_open_idx) orelse return null;
    if (call_close_idx + 1 >= text.len) return null;

    const lhs_text = std.mem.trim(u8, text[0 .. call_close_idx + 1], " \t\r\n");
    const rest = std.mem.trimStart(u8, text[call_close_idx + 1 ..], " \t\r\n");

    // SAFETY: `op` is assigned in each recognized-operator branch before use.
    var op: BinOp = undefined;
    // SAFETY: `rhs_raw` is assigned together with `op`, and the non-assignment path returns null.
    var rhs_raw: []const u8 = undefined;
    if (std.mem.startsWith(u8, rest, "==")) {
        op = .eq;
        rhs_raw = rest[2..];
    } else if (std.mem.startsWith(u8, rest, "!=")) {
        op = .neq;
        rhs_raw = rest[2..];
    } else {
        return null;
    }

    const rhs_text = std.mem.trim(u8, rhs_raw, " \t\r\n");
    if (rhs_text.len == 0) return null;

    const lhs_expr = (try resolveCssIfSyntaxExpr(ctx, lhs_text, span)) orelse return null;
    const rhs_expr = parseSubExpr(ctx, rhs_text, span) catch
        (try resolveInterpolatedTextExpr(ctx, rhs_text, span, true));
    return try appendBinaryResolvedExpr(ctx, lhs_expr, rhs_expr, op, span);
}

fn parsePropertyNamespaceSelector(
    ctx: *Ctx,
    selector_text: []const u8,
    span: Span,
) ?struct { prefix: InternId, prefix_expr: ExprIndex, value_expr: ?ExprIndex, value_flags: u16 } {
    const trimmed = std.mem.trim(u8, selector_text, " \t\r\n");
    if (trimmed.len == 0) return null;
    // Where declarations are not allowed, `a: {` is a selector.
    if (ctx.style_rule_depth == 0 and !ctx.in_callable and ctx.content_block_depth == 0 and
        ctx.declaration_at_rule_depth == 0 and ctx.property_namespace_depth == 0) return null;

    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (c == '#') {
            if (i + 1 >= trimmed.len or trimmed[i + 1] != '{') return null;
            continue;
        }
    }

    const colon_idx = findPropertyNamespaceColon(trimmed) orelse return null;
    if (colon_idx == 0) return null;
    if (std.mem.indexOfScalarPos(u8, trimmed, colon_idx + 1, ':') != null) return null;

    const prefix_text = std.mem.trim(u8, trimmed[0..colon_idx], " \t\r\n");
    const value_region = trimmed[colon_idx + 1 ..];
    if (prefix_text.len == 0) return null;

    if (containsOutsideInterpolation(prefix_text, "&.[]()>+~,")) return null;

    const has_interp = std.mem.indexOf(u8, prefix_text, "#{") != null;
    if (!has_interp) {
        for (prefix_text) |c| {
            if (!isIdentifierChar(c)) return null;
        }
    }

    const value_text = std.mem.trim(u8, value_region, " \t\r\n");
    if (value_text.len > 0 and (value_region.len == 0 or !std.ascii.isWhitespace(value_region[0]))) {
        return null;
    }

    const prefix_expr = if (has_interp)
        resolveInterpolatedTextExpr(ctx, prefix_text, span, false) catch return null
    else
        appendStringLiteralExpr(ctx.prog, ctx.a, ctx.pool.intern(prefix_text) catch return null, span) catch return null;

    const value_expr: ?ExprIndex = if (value_text.len == 0)
        null
    else
        parseSubExpr(ctx, value_text, span) catch return null;

    const prefix_intern: InternId = if (has_interp) .none else ctx.pool.intern(prefix_text) catch return null;
    return .{
        .prefix = prefix_intern,
        .prefix_expr = prefix_expr,
        .value_expr = value_expr,
        .value_flags = (switch (valueSourceSingleDynamicKind(value_text)) {
            .none => @as(u16, 0),
            .interpolation => opcode_mod.emit_decl_flag_value_single_dynamic | opcode_mod.emit_decl_flag_value_single_interp,
            .other => opcode_mod.emit_decl_flag_value_single_dynamic,
        }) | (if (has_interp and !std.mem.startsWith(u8, prefix_text, "--")) opcode_mod.emit_decl_flag_prop_source_not_custom else @as(u16, 0)),
    };
}

fn findPropertyNamespaceColon(text: []const u8) ?usize {
    var i: usize = 0;
    var interp_depth: u32 = 0;
    var in_string: ?u8 = null;
    var escaped = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string) |q| {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (c == q) in_string = null;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '#' and i + 1 < text.len and text[i + 1] == '{') {
            interp_depth += 1;
            i += 1;
            continue;
        }
        if (interp_depth > 0) {
            if (c == '{') {
                interp_depth += 1;
            } else if (c == '}') {
                interp_depth -= 1;
            }
            continue;
        }
        if (c == ':') return i;
    }
    return null;
}

fn containsOutsideInterpolation(text: []const u8, needles: []const u8) bool {
    var i: usize = 0;
    var interp_depth: u32 = 0;
    var in_string: ?u8 = null;
    var escaped = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string) |q| {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (c == q) in_string = null;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '#' and i + 1 < text.len and text[i + 1] == '{') {
            interp_depth += 1;
            i += 1;
            continue;
        }
        if (interp_depth > 0) {
            if (c == '{') {
                interp_depth += 1;
            } else if (c == '}') {
                interp_depth -= 1;
            }
            continue;
        }
        if (std.mem.indexOfScalar(u8, needles, c) != null) return true;
    }
    return false;
}

fn exprNodeSourceText(ast: *const ast_flat.Ast, node: NodeIndex) ?[]const u8 {
    const n = ast.getNode(node);
    if (n.span_end < n.span_start or n.span_end > ast.source.len) return null;
    return ast.source[n.span_start..n.span_end];
}

/// `compactAdjacentSlashWhitespace` + `normalizeLeadingZeros` +
/// Determine the plain-CSS value where all three stages of `expandHexAlphaColors` are no-op
/// quick scan. Skip all alloc/free in plain-CSS declaration of hot path.
///
/// Conditions for each stage to make changes:
/// * compact slash: contains `/`
/// * leading zero: `.<digit>` appears in new leading-zero padding context
/// * hex alpha: `#` followed by 4 / 8 hex digits
///
/// False positive (=actually no-op but not returning true) is only a performance loss.
/// false negative (= return true even though conversion is actually required) is a behavior change
/// Be careful. Set it to the safe side with a simple judgment that does not include any of "/", "#", and ".".
fn plainCssValueNeedsNoNormalize(text: []const u8) bool {
    return std.mem.indexOfAny(u8, text, "/#.") == null;
}

fn compactAdjacentSlashWhitespace(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '/') == null) return allocator.dupe(u8, text);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch != '/') {
            try out.append(allocator, ch);
            continue;
        }

        try out.append(allocator, ch);
        var j = i + 1;
        while (j < text.len and std.ascii.isWhitespace(text[j])) : (j += 1) {}
        if (j < text.len and text[j] == '/') {
            i = j - 1;
        }
    }

    return out.toOwnedSlice(allocator);
}

fn appendDynamicTextExprParts(
    ctx: *Ctx,
    store: *std.ArrayListUnmanaged(ExprIndex),
    expr: ExprIndex,
) ResolveError!struct { start: u32, count: u32 } {
    const start: u32 = @intCast(store.items.len);
    const ex = ctx.prog.exprs.items[expr];
    if (ex.kind == .interp) {
        const interp = ctx.prog.interp_exprs.items[ex.payload];
        var i: u32 = 0;
        while (i < interp.part_count) : (i += 1) {
            try store.append(ctx.a, ctx.prog.interp_parts.items[interp.part_start + i]);
        }
        return .{ .start = start, .count = interp.part_count };
    }
    try store.append(ctx.a, expr);
    return .{ .start = start, .count = 1 };
}

fn validateResolvedLiteralSelector(selector: []const u8) bool {
    if (@import("../selector/selector_check.zig").check(selector) != null) return false;
    return validatePlainLiteralSelector(selector);
}

fn validatePlainLiteralSelector(selector: []const u8) bool {
    validateSelectorDelimiters(selector) catch return false;
    validateSelectorParentheses(selector) catch return false;
    validatePseudoClassArgs(selector) catch return false;
    return true;
}

fn resolvedLiteralSelectorSyntaxValid(ctx: *Ctx, literal_id: InternId) ResolveError!bool {
    const gop = try ctx.literal_selector_syntax_cache.getOrPut(ctx.a, literal_id);
    if (!gop.found_existing) {
        const text = ctx.pool.get(literal_id);
        // Plain CSS has selectors Sass's own do not allow: `.b&`.
        gop.value_ptr.* = if (isPlainCssStylesheetPath(ctx.module_path)) validatePlainLiteralSelector(text) else validateResolvedLiteralSelector(text);
    }
    return gop.value_ptr.*;
}

fn resolveSelectorRuleData(ctx: *Ctx, sel_node: NodeIndex, span: Span) ResolveError!RuleData {
    const sn = ctx.ast.getNode(sel_node);
    const in_plain_css_module = isPlainCssStylesheetPath(ctx.module_path);
    const raw_text = if (sn.tag == .expr_unquoted_ident)
        ctx.pool.get(@as(InternId, @fromBackingInt(@intCast(sn.payload))))
    else
        exprNodeSourceText(ctx.ast, sel_node) orelse return error.SassError;
    var stripped_selector_owned: ?[]const u8 = null;
    defer if (stripped_selector_owned) |owned| ctx.a.free(owned);
    const text = blk: {
        const stripped = try selector_helpers.stripSelectorComments(ctx.a, raw_text);
        if (stripped.ptr == raw_text.ptr and stripped.len == raw_text.len) break :blk raw_text;
        stripped_selector_owned = stripped;
        break :blk stripped;
    };
    if (in_plain_css_module) {
        const plain_css_is_top_level = ctx.plain_css_style_rule_depth == 0;
        validatePlainCssSelector(text, plain_css_is_top_level) catch return error.SassError;
    }
    const plain_css_parent_combine = in_plain_css_module and
        ctx.plain_css_style_rule_depth == 0 and
        ctx.style_rule_depth > 0;
    const plain_css_hoist_at_rules = in_plain_css_module and
        ctx.plain_css_style_rule_depth == 0 and
        ctx.style_rule_depth == 0;
    if (sn.tag == .expr_unquoted_ident and std.mem.indexOf(u8, text, "#{") == null) {
        const literal_id = try ctx.pool.intern(text);
        const literal_selector_syntax_valid = try resolvedLiteralSelectorSyntaxValid(ctx, literal_id);
        const is_placeholder = simplePlaceholderSelectorKey(text) != null;
        const prop_ns = parsePropertyNamespaceSelector(ctx, text, span);
        return .{
            .selector_kind = .literal,
            .literal_intern = literal_id,
            .is_placeholder = is_placeholder,
            .literal_selector_syntax_valid = literal_selector_syntax_valid,
            .is_plain_css = in_plain_css_module,
            .plain_css_parent_selector_combine = plain_css_parent_combine,
            .plain_css_hoist_block_at_rules = plain_css_hoist_at_rules,
            .prop_namespace_prefix = if (prop_ns) |v| v.prefix else .none,
            .prop_namespace_prefix_expr = if (prop_ns) |v| v.prefix_expr else null,
            .prop_namespace_value_expr = if (prop_ns) |v| v.value_expr else null,
            .prop_namespace_value_flags = if (prop_ns) |v| v.value_flags else 0,
            .dynamic_parts_start = 0,
            .dynamic_parts_count = 0,
            .body_direct = &.{},
        };
    }
    const text_expr = try resolveExpr(ctx.ast, ctx, sel_node);
    const tex = ctx.prog.exprs.items[text_expr];
    const literal_id = if (tex.kind == .literal_string)
        unpackLiteralStringPayload(tex.payload).id
    else
        InternId.none;

    if (literal_id != .none) {
        const literal_text = ctx.pool.get(literal_id);
        const literal_selector_syntax_valid = try resolvedLiteralSelectorSyntaxValid(ctx, literal_id);
        const is_placeholder = simplePlaceholderSelectorKey(literal_text) != null;
        const prop_ns = parsePropertyNamespaceSelector(ctx, text, span);
        return .{
            .selector_kind = .literal,
            .literal_intern = literal_id,
            .is_placeholder = is_placeholder,
            .literal_selector_syntax_valid = literal_selector_syntax_valid,
            .is_plain_css = in_plain_css_module,
            .plain_css_parent_selector_combine = plain_css_parent_combine,
            .plain_css_hoist_block_at_rules = plain_css_hoist_at_rules,
            .prop_namespace_prefix = if (prop_ns) |v| v.prefix else .none,
            .prop_namespace_prefix_expr = if (prop_ns) |v| v.prefix_expr else null,
            .prop_namespace_value_expr = if (prop_ns) |v| v.value_expr else null,
            .prop_namespace_value_flags = if (prop_ns) |v| v.value_flags else 0,
            .dynamic_parts_start = 0,
            .dynamic_parts_count = 0,
            .body_direct = &.{},
        };
    }
    const stored = try appendDynamicTextExprParts(ctx, &ctx.prog.selector_part_exprs, text_expr);
    const prop_ns = parsePropertyNamespaceSelector(ctx, text, span);
    return .{
        .selector_kind = .dynamic,
        .literal_intern = .none,
        .is_placeholder = false,
        .is_plain_css = in_plain_css_module,
        .plain_css_parent_selector_combine = plain_css_parent_combine,
        .plain_css_hoist_block_at_rules = plain_css_hoist_at_rules,
        .prop_namespace_prefix = if (prop_ns) |v| v.prefix else .none,
        .prop_namespace_prefix_expr = if (prop_ns) |v| v.prefix_expr else null,
        .prop_namespace_value_expr = if (prop_ns) |v| v.value_expr else null,
        .prop_namespace_value_flags = if (prop_ns) |v| v.value_flags else 0,
        .dynamic_parts_start = stored.start,
        .dynamic_parts_count = stored.count,
        .body_direct = &.{},
    };
}

fn resolveDeclPropData(ctx: *Ctx, prop_node: NodeIndex, _: Span) ResolveError!struct {
    prop_kind: DeclPropKind,
    prop_intern: InternId,
    prop_parts_start: u32,
    prop_parts_count: u32,
} {
    const pn = ctx.ast.getNode(prop_node);
    const text = if (pn.tag == .expr_unquoted_ident)
        ctx.pool.get(@as(InternId, @fromBackingInt(@intCast(pn.payload))))
    else
        exprNodeSourceText(ctx.ast, prop_node) orelse return error.SassError;
    const prop_expr = try resolveExpr(ctx.ast, ctx, prop_node);
    const ex = ctx.prog.exprs.items[prop_expr];
    if (ex.kind == .literal_string) {
        return .{
            .prop_kind = .literal,
            .prop_intern = unpackLiteralStringPayload(ex.payload).id,
            .prop_parts_start = 0,
            .prop_parts_count = 0,
        };
    }
    _ = text;
    const stored = try appendDynamicTextExprParts(ctx, &ctx.prog.decl_prop_part_exprs, prop_expr);
    return .{
        .prop_kind = .dynamic,
        .prop_intern = .none,
        .prop_parts_start = stored.start,
        .prop_parts_count = stored.count,
    };
}

const ResolvedStmtSlice = struct {
    start: StmtIndex,
    len: u32,
};

fn resolveStmtList(ctx: *Ctx, extra_off: ExtraIndex) ResolveError!ResolvedStmtSlice {
    const raw = readChildList(ctx.ast, extra_off);
    if (raw.len == 0) return .{ .start = 0, .len = 0 };
    const start: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    var last_child_idx: StmtIndex = start;
    for (raw) |u| {
        last_child_idx = try resolveStmt(ctx, @fromBackingInt(@intCast(u)));
        if (ctx.pending_extra_top.items.len > 0) {
            ctx.pending_extra_top.clearRetainingCapacity();
        }
    }
    if (raw.len == 1) return .{ .start = last_child_idx, .len = 1 };
    const len: u32 = @intCast(ctx.prog.stmts.items.len - start);
    return .{ .start = start, .len = len };
}

fn resolveStmtListInFlowControl(ctx: *Ctx, extra_off: ExtraIndex) ResolveError!ResolvedStmtSlice {
    ctx.flow_control_depth += 1;
    defer ctx.flow_control_depth -= 1;
    return resolveStmtList(ctx, extra_off);
}

fn resolveStmtListInFlowControlScope(ctx: *Ctx, extra_off: ExtraIndex) ResolveError!ResolvedStmtSlice {
    try ctx.pushScope(ctx.a);
    defer ctx.popScope(ctx.a);
    ctx.currentScopeFlags().is_flow_control = true;
    return resolveStmtListInFlowControl(ctx, extra_off);
}

fn appendNoop(ctx: *Ctx, span: Span) !StmtIndex {
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .noop,
        .payload = 0,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveErrorStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    const expr_node: NodeIndex = @fromBackingInt(@intCast(n.payload));
    const expr_idx = try resolveExpr(ctx.ast, ctx, expr_node);
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .error_stmt,
        .payload = expr_idx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveDebugStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    ctx.has_runtime_diagnostics = true;
    const expr_node: NodeIndex = @fromBackingInt(@intCast(n.payload));
    const expr_idx = try resolveExpr(ctx.ast, ctx, expr_node);
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .debug_stmt,
        .payload = expr_idx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveWarnStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    ctx.has_runtime_diagnostics = true;
    const expr_node: NodeIndex = @fromBackingInt(@intCast(n.payload));
    const expr_idx = try resolveExpr(ctx.ast, ctx, expr_node);
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .warn_stmt,
        .payload = expr_idx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

const parseNamespacedVariableAssign = module_directive.parseNamespacedVariableAssign;

fn resolveStyleRuleStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    const off: ExtraIndex = n.payload;
    const sel_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const body_extra = ctx.ast.getExtraU32(off + 1);
    var rd = try resolveSelectorRuleData(ctx, sel_n, span);
    if (ctx.property_namespace_depth > 0 and rd.prop_namespace_prefix_expr == null) {
        // A nested property holds only declarations: the name read here
        // lacks its `:`.
        error_format.setContextMessage("expected \":\".");
        var at: usize = ctx.ast.getNode(sel_n).span_end;
        while (at < ctx.ast.source.len and std.ascii.isWhitespace(ctx.ast.source[at])) at += 1;
        const pos: u32 = @intCast(@as(i64, @intCast(at)) + ctx.sub_source_delta);
        error_format.recordErrorSpan(pos, pos, 0);
        return error.SassError;
    }
    const raw = readChildList(ctx.ast, body_extra);
    var direct: std.ArrayListUnmanaged(StmtIndex) = .empty;
    const enters_property_namespace = rd.prop_namespace_prefix_expr != null;
    ctx.nested_stmt_depth += 1;
    ctx.style_rule_depth += 1;
    if (rd.is_plain_css) ctx.plain_css_style_rule_depth += 1;
    if (enters_property_namespace) ctx.property_namespace_depth += 1;
    try ctx.pushScope(ctx.a);
    if (!ctx.in_callable and ctx.next_local_slot < ctx.prog.next_global_slot) {
        ctx.next_local_slot = ctx.prog.next_global_slot;
    }
    const saved_plain_css_validate_values = ctx.plain_css_validate_values;
    if (rd.is_plain_css) ctx.plain_css_validate_values = true;
    defer {
        ctx.plain_css_validate_values = saved_plain_css_validate_values;
        ctx.popScope(ctx.a);
        if (rd.is_plain_css and ctx.plain_css_style_rule_depth > 0) ctx.plain_css_style_rule_depth -= 1;
        if (enters_property_namespace and ctx.property_namespace_depth > 0) ctx.property_namespace_depth -= 1;
        if (ctx.style_rule_depth > 0) ctx.style_rule_depth -= 1;
        ctx.nested_stmt_depth -= 1;
    }
    try ctx.declareVariablesOfCallables(raw);
    try direct.ensureTotalCapacity(ctx.a, raw.len);
    for (raw) |u| {
        const child_idx = try resolveStmt(ctx, @fromBackingInt(@intCast(u)));
        if (ctx.pending_extra_top.items.len > 0) {
            try direct.ensureUnusedCapacity(ctx.a, ctx.pending_extra_top.items.len);
            for (ctx.pending_extra_top.items) |ex| {
                direct.appendAssumeCapacity(ex);
            }
            ctx.pending_extra_top.clearRetainingCapacity();
        }
        try direct.append(ctx.a, child_idx);
    }
    rd.body_direct = try ctx.prog.arena.allocator().dupe(StmtIndex, direct.items);
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const ridx: u32 = @intCast(ctx.prog.rule_stmts.items.len);
    try ctx.prog.rule_stmts.append(ctx.a, rd);
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .rule,
        .payload = ridx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn normalizeSassTerminatedComment(allocator: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, raw, "/*")) return null;
    const trimmed_raw = std.mem.trimEnd(u8, raw, " \t\r\n\x0c");
    if (!std.mem.endsWith(u8, trimmed_raw, "*/")) return null;

    var first_nl: ?usize = null;
    for (2..raw.len) |i| {
        if (raw[i] == '\n' or raw[i] == '\r' or raw[i] == '\x0c') {
            first_nl = i;
            break;
        }
    }
    const nl_pos = first_nl orelse return null;
    for (raw[2..nl_pos]) |c| {
        if (c != ' ' and c != '\t') return null;
    }

    const Line = struct { indent: usize, content: []const u8 };
    var lines: std.ArrayListUnmanaged(Line) = .empty;
    defer lines.deinit(allocator);

    var pos = nl_pos + 1;
    if (raw[nl_pos] == '\r' and pos < raw.len and raw[pos] == '\n') pos += 1;

    while (pos < raw.len) {
        var line_end = pos;
        while (line_end < raw.len and raw[line_end] != '\n' and raw[line_end] != '\r' and raw[line_end] != '\x0c') line_end += 1;
        const line = raw[pos..line_end];
        var indent: usize = 0;
        while (indent < line.len and (line[indent] == ' ' or line[indent] == '\t')) indent += 1;
        try lines.append(allocator, .{ .indent = indent, .content = line[indent..] });
        if (line_end >= raw.len) break;
        pos = line_end + 1;
        if (line_end < raw.len and raw[line_end] == '\r' and pos < raw.len and raw[pos] == '\n') pos += 1;
    }

    if (lines.items.len == 0) return null;

    var min_indent: usize = std.math.maxInt(usize);
    for (lines.items) |line| {
        if (std.mem.trimEnd(u8, line.content, " \t").len > 0)
            min_indent = @min(min_indent, line.indent);
    }
    if (min_indent == std.math.maxInt(usize)) min_indent = 0;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var first = true;
    for (lines.items) |line| {
        if (first and std.mem.trimEnd(u8, line.content, " \t").len == 0) continue;
        const extra = if (line.indent > min_indent) line.indent - min_indent else 0;
        if (first) {
            try out.appendSlice(allocator, "/*");
            try out.appendNTimes(allocator, ' ', extra + 1);
            try out.appendSlice(allocator, line.content);
            first = false;
        } else {
            try out.appendSlice(allocator, "\n *");
            try out.appendNTimes(allocator, ' ', @max(@as(usize, 1), extra));
            try out.appendSlice(allocator, line.content);
        }
    }

    return try out.toOwnedSlice(allocator);
}

fn resolveCommentStmt(ctx: *Ctx, span: Span) ResolveError!StmtIndex {
    if (span.end > span.start and span.end <= ctx.ast.source.len) {
        const raw = ctx.ast.source[span.start..span.end];
        const effective_raw = if (ctx.ast.is_indented_syntax)
            (normalizeSassTerminatedComment(ctx.a, raw) catch null) orelse raw
        else
            raw;
        // The `*/` that ends the comment is read as operators inside an
        // interpolation left open, which then lacks its last operand.
        var scan: usize = 0;
        while (std.mem.indexOfPos(u8, effective_raw, scan, "#{")) |open| {
            scan = (interpolationEnd(effective_raw, open + 2) orelse {
                error_format.setContextMessage(if (std.mem.endsWith(u8, effective_raw, "*/")) "Expected expression." else "expected \"}\".");
                const trimmed_len = std.mem.trimEnd(u8, raw, " \t\r\n").len;
                const at: u32 = @intCast(@as(i64, span.start + @as(u32, @intCast(trimmed_len))) + ctx.sub_source_delta);
                error_format.recordErrorSpan(at, at, 0);
                return error.SassError;
            }) + 1;
        }
        const text_expr = if (std.mem.indexOf(u8, effective_raw, "#{") != null)
            try resolveInterpolatedTextExpr(ctx, effective_raw, span, false)
        else
            null;
        const id = if (text_expr) |expr_idx|
            collapseStaticTextExprToIntern(ctx, expr_idx) orelse .none
        else
            try ctx.pool.intern(effective_raw);
        const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
        const cidx: u32 = @intCast(ctx.prog.comment_stmts.items.len);
        // Calculate source column of `/*` directly from AST source. line start (= previous `\n`
        // Distance from source (start of source) is col. @import inline after compiling
        // Ast.source is always correct here, even if it comes from a file that differs from `cb.module_id`
        // It is reliable because it is calculated against.
        const source_col: u32 = blk: {
            const start: usize = @intCast(span.start);
            var line_start: usize = 0;
            if (std.mem.lastIndexOfScalar(u8, ctx.ast.source[0..start], '\n')) |nl| {
                line_start = nl + 1;
            }
            break :blk @intCast(start - line_start);
        };
        // `/*` Is there a non-blank character in the same line just before (backward scan of ast.source)?
        // Check from the beginning of line to just before `/*`, and if all are space/tab, there is no leading token (= line alone).
        // CR is treated as the same line assuming that only `\n` is used as a delimiter when calculating line_starts.
        var leading_same_line: bool = blk: {
            const start: usize = @intCast(span.start);
            var line_start: usize = 0;
            if (std.mem.lastIndexOfScalar(u8, ctx.ast.source[0..start], '\n')) |nl| {
                line_start = nl + 1;
            }
            for (ctx.ast.source[line_start..start]) |ch| {
                if (ch != ' ' and ch != '\t' and ch != '\r') break :blk true;
            }
            break :blk false;
        };
        // For `@include foo(...); /* c */` without a content block, the
        // trailing comment belongs to the include site, not the final
        // declaration emitted by the mixin body. The mixin body has a different
        // source position, so treating the comment as same-line would attach it
        // to the wrong output. Includes with content blocks keep the comment
        // behavior of caller-authored declarations.
        if (leading_same_line and ctx.prog.stmts.items.len > 0) {
            const prev_stmt = ctx.prog.stmts.items[ctx.prog.stmts.items.len - 1];
            if (prev_stmt.kind == .include) {
                const include_payload = prev_stmt.payload;
                if (include_payload < ctx.prog.include_stmts.items.len) {
                    const inc = ctx.prog.include_stmts.items[include_payload];
                    if (inc.content_block == std.math.maxInt(u32)) {
                        leading_same_line = false;
                    }
                }
            }
        }
        try ctx.prog.comment_stmts.append(ctx.a, .{
            .text_intern = id,
            .text_expr = if (id == .none) text_expr else null,
            .source_col = source_col,
            .leading_same_line = leading_same_line,
        });
        try ctx.prog.stmts.append(ctx.a, .{
            .kind = .comment,
            .payload = cidx,
            .span = span,
            .origin_id = ctx.currentOrigin(),
        });
        return idx;
    }
    return try appendNoop(ctx, span);
}

fn sourceColumn(source: []const u8, offset_u32: u32) u32 {
    const offset: usize = @min(source.len, @as(usize, offset_u32));
    const line_start: usize = error_format.lineStartBefore(source, offset);
    return @intCast(offset - line_start);
}

fn internMarkedCustomPropertyRawValue(ctx: *Ctx, raw_value: []const u8, prop_span_start: u32) ResolveError!InternId {
    const col = sourceColumn(ctx.ast.source, prop_span_start);
    var leading: usize = 0;
    while (leading < raw_value.len and (raw_value[leading] == ' ' or raw_value[leading] == '\t')) : (leading += 1) {}

    const marked = if (leading == 0)
        try ctx.a.print("{s}{d};{s}", .{
            opcode_mod.custom_property_source_col_marker,
            col,
            raw_value,
        })
    else
        try ctx.a.print("{s}{s}{d};{s}", .{
            raw_value[0..leading],
            opcode_mod.custom_property_source_col_marker,
            col,
            raw_value[leading..],
        });
    defer ctx.a.free(marked);
    return try ctx.pool.intern(marked);
}

/// Resolve fast path of declaration from `*.css` source. With plain CSS:
/// * Prop is only ident (not interpolation).
/// * value is a literal_string of raw text (no expression evaluation).
/// * namespaced var assign / callable_decl_context / for `$ns.foo = 1`
/// `in_declaration_value` save-restore cannot occur in plain CSS, so skip it.
/// Cut out the plain-CSS branch of generic `resolveDeclarationStmt` into a smaller path,
/// Eliminate generic dispatch costs such as `resolveExpr`. prop_ast.tag is
/// Called only when `.expr_unquoted_ident` (otherwise fallback to generic path).
fn resolvePlainCssDeclarationStmtFast(
    ctx: *Ctx,
    n: AstNode,
    span: Span,
    prop_n: NodeIndex,
    val_n: NodeIndex,
) ResolveError!StmtIndex {
    const prop_ast = ctx.ast.getNode(prop_n);
    const val_ast = ctx.ast.getNode(val_n);
    const prop_start: usize = @min(ctx.ast.source.len, @as(usize, prop_ast.span_start));
    const prop_end: usize = @min(ctx.ast.source.len, @as(usize, prop_ast.span_end));
    const val_start: usize = @min(ctx.ast.source.len, @as(usize, val_ast.span_start));
    const val_end: usize = @min(ctx.ast.source.len, @as(usize, val_ast.span_end));
    const raw_prop = if (prop_end > prop_start) ctx.ast.source[prop_start..prop_end] else "";
    const raw_val = if (val_end > val_start) ctx.ast.source[val_start..val_end] else "";

    if (std.mem.indexOf(u8, raw_prop, "#{") != null or
        std.mem.indexOf(u8, raw_val, "#{") != null)
    {
        error_format.setContextMessage(plain_css_interpolation_message);
        return error.SassError;
    }

    const trimmed_prop = std.mem.trim(u8, raw_prop, " \t\r\n");
    const is_custom_property = std.mem.startsWith(u8, trimmed_prop, "--");

    if (ctx.property_namespace_depth > 0 and is_custom_property) {
        return error.SassError;
    }

    if (ctx.plain_css_validate_values and !is_custom_property) {
        validatePlainCssValue(raw_val) catch return error.SassError;
    }

    const prop_intern: InternId = @fromBackingInt(@intCast(prop_ast.payload));

    var hex_alpha_expanded = false;
    const raw_id: InternId = if (is_custom_property)
        try ctx.pool.intern(raw_val)
    else if (plainCssValueNeedsNoNormalize(raw_val)) id: {
        const urls_written = try css_utils.canonicalizeUnquotedUrls(ctx.a, raw_val);
        defer if (urls_written.ptr != raw_val.ptr) ctx.a.free(urls_written);
        break :id try ctx.pool.intern(urls_written);
    } else id: {
        const compacted = try compactAdjacentSlashWhitespace(ctx.a, raw_val);
        defer ctx.a.free(compacted);
        const zero_filled = try value_format.normalizeLeadingZeros(ctx.a, compacted);
        defer ctx.a.free(zero_filled);
        const hex_expanded = try value_format.expandHexAlphaColors(ctx.a, zero_filled);
        defer ctx.a.free(hex_expanded);
        hex_alpha_expanded = !std.mem.eql(u8, hex_expanded, zero_filled);
        const urls_written = try css_utils.canonicalizeUnquotedUrls(ctx.a, hex_expanded);
        defer if (urls_written.ptr != hex_expanded.ptr) ctx.a.free(urls_written);
        break :id try ctx.pool.intern(urls_written);
    };

    const val_e = try appendExpr(ctx.prog, ctx.a, .{
        .kind = .literal_string,
        .payload = packLiteralStringPayloadEx(raw_id, false, false, true),
        .span = .{ .start = val_ast.span_start, .end = val_ast.span_end },
    });

    const important = (n.flags & 2) != 0;
    var emit_decl_flags: u16 = 0;
    if (hex_alpha_expanded) emit_decl_flags |= opcode_mod.emit_decl_flag_hex_alpha_expanded;
    if (sourceSliceHasTopLevelComma(raw_val)) {
        emit_decl_flags |= opcode_mod.emit_decl_flag_has_explicit_top_level_comma;
    }
    const value_has_newline = std.mem.indexOfAny(u8, raw_val, "\n\r") != null;
    if (value_has_newline) {
        emit_decl_flags |= opcode_mod.emit_decl_flag_value_source_multiline;
    }
    // `sourceSpanLooksLikeBareMultilineComma` scans span line in reverse/order direction
    // Heavy functions to do. A typical plain CSS declaration does not have trailing `,`, so
    // Check raw_val first; if it has no comma, skip the more expensive source scan.
    if (rawValueLooksLikeTrailingCommaCandidate(raw_val) and
        sourceSpanLooksLikeBareMultilineComma(ctx, span))
    {
        emit_decl_flags |= opcode_mod.emit_decl_flag_bare_multiline_comma_syntax;
    }
    if (is_custom_property and
        declarationSourceHasHorizontalWhitespaceAfterColon(ctx.ast.source, span))
    {
        emit_decl_flags |= opcode_mod.emit_decl_flag_custom_property_leading_space;
    }

    const raw_value_source_intern: InternId = if (is_custom_property and value_has_newline)
        try internMarkedCustomPropertyRawValue(ctx, raw_val, prop_ast.span_start)
    else
        .none;

    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const pidx: u32 = @intCast(ctx.prog.decl_stmts.items.len);
    try ctx.prog.decl_stmts.append(ctx.a, .{
        .prop_kind = .literal,
        .prop_intern = prop_intern,
        .prop_parts_start = 0,
        .prop_parts_count = 0,
        .value_expr = val_e,
        .important = important,
        .emit_decl_flags = emit_decl_flags,
        .raw_value_source_intern = raw_value_source_intern,
    });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .declaration,
        .payload = pidx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveDeclarationStmt(ctx: *Ctx, n: AstNode, span: Span, in_plain_css_module: bool) ResolveError!StmtIndex {
    const off: ExtraIndex = n.payload;
    const prop_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const val_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off + 1)));
    if (in_plain_css_module) {
        const prop_ast_for_fast = ctx.ast.getNode(prop_n);
        if (prop_ast_for_fast.tag == .expr_unquoted_ident) {
            return try resolvePlainCssDeclarationStmtFast(ctx, n, span, prop_n, val_n);
        }
    }
    var plain_css_is_custom_property = false;
    if (in_plain_css_module) {
        const prop_ast = ctx.ast.getNode(prop_n);
        const val_ast = ctx.ast.getNode(val_n);
        const prop_start: usize = @min(ctx.ast.source.len, @as(usize, prop_ast.span_start));
        const prop_end: usize = @min(ctx.ast.source.len, @as(usize, prop_ast.span_end));
        const val_start: usize = @min(ctx.ast.source.len, @as(usize, val_ast.span_start));
        const val_end: usize = @min(ctx.ast.source.len, @as(usize, val_ast.span_end));
        const raw_prop = if (prop_end > prop_start) ctx.ast.source[prop_start..prop_end] else "";
        const raw_val = if (val_end > val_start) ctx.ast.source[val_start..val_end] else "";
        if (std.mem.indexOf(u8, raw_prop, "#{") != null or
            std.mem.indexOf(u8, raw_val, "#{") != null)
        {
            error_format.setContextMessage(plain_css_interpolation_message);
            return error.SassError;
        }
        const trimmed_prop = std.mem.trim(u8, raw_prop, " \t\r\n");
        plain_css_is_custom_property = std.mem.startsWith(u8, trimmed_prop, "--");
        if (ctx.plain_css_validate_values and !plain_css_is_custom_property) {
            validatePlainCssValue(raw_val) catch return error.SassError;
        }
    }
    const prop_ast = ctx.ast.getNode(prop_n);
    {
        const raw_start: usize = @min(ctx.ast.source.len, @as(usize, prop_ast.span_start));
        const raw_end: usize = @min(ctx.ast.source.len, @as(usize, prop_ast.span_end));
        const raw_prop_text = if (raw_end > raw_start) ctx.ast.source[raw_start..raw_end] else "";
        const trimmed_prop_text = std.mem.trim(u8, raw_prop_text, " \t\r\n");
        if (ctx.property_namespace_depth > 0 and std.mem.startsWith(u8, trimmed_prop_text, "--")) {
            error_format.setContextMessage("Declarations whose names begin with \"--\" may not be nested.");
            return error.SassError;
        }
    }
    if (prop_ast.tag == .expr_unquoted_ident) {
        const prop_id: InternId = @fromBackingInt(@intCast(prop_ast.payload));
        const raw_prop = ctx.pool.get(prop_id);
        if (parseNamespacedVariableAssign(raw_prop)) |namespaced| {
            if ((n.flags & 0b1000) != 0) {
                error_format.setContextMessage("!global isn't allowed for variables in other modules.");
                return error.SassError;
            }
            const binding = lookupUseBindingInContext(ctx, namespaced.ns) orelse {
                setNoNamespaceMessage(namespaced.ns);
                return error.UnknownVar;
            };
            switch (binding) {
                .builtin_module => |module_name| {
                    // A module's own variable may not be set; another is
                    // undefined.
                    if (isBuiltinModuleVariable(module_name, namespaced.member)) {
                        recordSpanWithoutSemicolon(ctx, span);
                        error_format.setContextMessage("Cannot modify built-in variable.");
                    }
                    return error.UnknownVar;
                },
                .user_module => |mid| {
                    const loader = try requireModuleLoader(ctx);
                    const ex = try requireModuleExports(loader, mid);
                    if (lookupVoidFlagInsensitive(&ex.ambiguous_vars, namespaced.member)) return error.SassError;
                    const target = lookupConfigVarTargetInsensitive(&ex.shadowed_forward_vars, namespaced.member) orelse
                        lookupExportsVarTarget(ex, namespaced.member) orelse
                        return error.UnknownVar;
                    const val_e = try resolveExpr(ctx.ast, ctx, val_n);
                    const slot = try encodeCrossAssignSlot(target.module_id, target.slot);
                    const is_default = (n.flags & 0b0100) != 0;
                    try noteAssignedValue(ctx, slot, val_e, is_default);
                    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
                    const aidx: u32 = @intCast(ctx.prog.assign_stmts.items.len);
                    try ctx.prog.assign_stmts.append(ctx.a, .{
                        .slot = slot,
                        .value_expr = val_e,
                        .default = is_default,
                        .global = false,
                    });
                    try ctx.prog.stmts.append(ctx.a, .{
                        .kind = .assign_var,
                        .payload = aidx,
                        .span = span,
                        .origin_id = ctx.currentOrigin(),
                    });
                    return idx;
                },
            }
        }
    }
    if (ctx.callable_decl_context == .function) {
        error_format.setContextMessage("@function rules may not contain declarations.");
        return error.SassError;
    }
    const pd = try resolveDeclPropData(ctx, prop_n, span);
    const saved_in_declaration_value = ctx.in_declaration_value;
    ctx.in_declaration_value = true;
    defer ctx.in_declaration_value = saved_in_declaration_value;
    const val_ast = ctx.ast.getNode(val_n);
    const val_start: usize = @min(ctx.ast.source.len, @as(usize, val_ast.span_start));
    const val_end: usize = @min(ctx.ast.source.len, @as(usize, val_ast.span_end));
    const value_source = if (val_end > val_start) ctx.ast.source[val_start..val_end] else "";
    const important = (n.flags & 2) != 0;
    var hex_alpha_expanded = false;
    const base_val_e = if (in_plain_css_module) blk: {
        const raw_val = value_source;
        const raw_id = if (plain_css_is_custom_property) id: {
            // official Sass CLI uses plain CSS custom property (`--foo:`) value
            // retain verbatim (slash compaction / leading-zero / hex color expansion
            // Neither applies).
            break :id try ctx.pool.intern(raw_val);
        } else id: {
            const compacted = try compactAdjacentSlashWhitespace(ctx.a, raw_val);
            defer ctx.a.free(compacted);
            const zero_filled = try value_format.normalizeLeadingZeros(ctx.a, compacted);
            defer ctx.a.free(zero_filled);
            const hex_expanded = try value_format.expandHexAlphaColors(ctx.a, zero_filled);
            defer ctx.a.free(hex_expanded);
            hex_alpha_expanded = !std.mem.eql(u8, hex_expanded, zero_filled);
            const urls_written = try css_utils.canonicalizeUnquotedUrls(ctx.a, hex_expanded);
            defer if (urls_written.ptr != hex_expanded.ptr) ctx.a.free(urls_written);
            break :id try ctx.pool.intern(urls_written);
        };
        break :blk try appendExpr(ctx.prog, ctx.a, .{
            .kind = .literal_string,
            .payload = packLiteralStringPayloadEx(raw_id, false, false, true),
            .span = .{ .start = val_ast.span_start, .end = val_ast.span_end },
        });
    } else blk: {
        if (pd.prop_kind == .dynamic and std.mem.indexOf(u8, value_source, "#{") != null) {
            if (try resolveCssSpecialCallExprFromSourceText(ctx, value_source, .{ .start = val_ast.span_start, .end = val_ast.span_end })) |expr_idx| {
                break :blk expr_idx;
            }
        }
        break :blk try resolveExpr(ctx.ast, ctx, val_n);
    };
    const val_e = base_val_e;
    var emit_decl_flags: u16 = 0;
    if (hex_alpha_expanded) emit_decl_flags |= opcode_mod.emit_decl_flag_hex_alpha_expanded;
    if (sourceSliceHasTopLevelComma(value_source)) {
        emit_decl_flags |= opcode_mod.emit_decl_flag_has_explicit_top_level_comma;
    }
    if (std.mem.indexOfAny(u8, value_source, "\n\r") != null) {
        emit_decl_flags |= opcode_mod.emit_decl_flag_value_source_multiline;
    }
    if (rawValueLooksLikeTrailingCommaCandidate(value_source) and
        sourceSpanLooksLikeBareMultilineComma(ctx, span))
    {
        emit_decl_flags |= opcode_mod.emit_decl_flag_bare_multiline_comma_syntax;
    }
    const prop_source_is_custom = blk: {
        if (pd.prop_kind == .literal) break :blk std.mem.startsWith(u8, ctx.pool.get(pd.prop_intern), "--");
        const prop_source = exprNodeSourceText(ctx.ast, prop_n) orelse "";
        break :blk std.mem.startsWith(u8, std.mem.trim(u8, prop_source, " \t\r\n"), "--");
    };
    const custom_source_has_leading_space = if (pd.prop_kind == .dynamic)
        declarationSourceHasWhitespaceAfterColon(ctx.ast.source, span)
    else
        declarationSourceHasHorizontalWhitespaceAfterColon(ctx.ast.source, span);
    if ((prop_source_is_custom or pd.prop_kind == .dynamic) and custom_source_has_leading_space) {
        emit_decl_flags |= opcode_mod.emit_decl_flag_custom_property_leading_space;
    }
    if (pd.prop_kind == .dynamic and !prop_source_is_custom) {
        emit_decl_flags |= opcode_mod.emit_decl_flag_prop_source_not_custom;
    }
    switch (valueSourceSingleDynamicKind(value_source)) {
        .none => {},
        .interpolation => emit_decl_flags |= opcode_mod.emit_decl_flag_value_single_dynamic | opcode_mod.emit_decl_flag_value_single_interp,
        .other => emit_decl_flags |= opcode_mod.emit_decl_flag_value_single_dynamic,
    }
    if (valueSourceMixesInterpolation(value_source)) {
        if (valueSourceHasZeroDecimalOutsideInterpolation(value_source)) {
            emit_decl_flags |= opcode_mod.emit_decl_flag_zero_decimal_outside_interp;
        }
    }
    const raw_value_source_intern: InternId = if (prop_source_is_custom and
        std.mem.indexOfAny(u8, value_source, "\n\r") != null and
        std.mem.indexOf(u8, value_source, "#{") == null)
        try internMarkedCustomPropertyRawValue(ctx, value_source, prop_ast.span_start)
    else
        .none;
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const pidx: u32 = @intCast(ctx.prog.decl_stmts.items.len);
    try ctx.prog.decl_stmts.append(ctx.a, .{
        .prop_kind = pd.prop_kind,
        .prop_intern = pd.prop_intern,
        .prop_parts_start = pd.prop_parts_start,
        .prop_parts_count = pd.prop_parts_count,
        .value_expr = val_e,
        .important = important,
        .emit_decl_flags = emit_decl_flags,
        .raw_value_source_intern = raw_value_source_intern,
    });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .declaration,
        .payload = pidx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

/// A statement's span up to its semicolon, as the official CLI shows it.
fn recordSpanWithoutSemicolon(ctx: *Ctx, span: Span) void {
    var end = span.end;
    if (end > span.start and end <= ctx.ast.source.len and ctx.ast.source[end - 1] == ';') end -= 1;
    error_format.recordErrorSpan(span.start, end, 0);
}

const LocalAssignTarget = struct {
    /// The variable set, if there is one already.
    slot: ?SlotId = null,
    outside_callable: bool = false,
    /// A new local that stands for this one while it is not set.
    outer: ?SlotId = null,
    assigns_outer: bool = false,
};

/// What an assignment without `!global` sets, in a scope that is not the
/// global one. `reads_unset` says that the variable may be read before the
/// assignment runs.
fn localAssignTarget(ctx: *Ctx, name_id: InternId, is_default: bool, reads_unset: bool) ResolveError!LocalAssignTarget {
    const name = ctx.pool.get(name_id);
    if (ctx.lookupScopedSlot(name_id)) |slot| {
        // Out of a content block, only what a callable reads has to be set
        // in every frame: the block's own sets the others when it ends.
        const outside = (ctx.in_callable or slot < ctx.prog.next_global_slot) and ctx.scopedSlotIsOutsideCallable(name_id);
        if (lookupSlotInsensitive(ctx.currentScope(), name) == null) {
            if (ctx.prog.local_fallbacks.get(slot)) |fallback| {
                if (fallback.may_be_unset) return .{ .outer = slot, .assigns_outer = true, .outside_callable = outside };
            }
        }
        return .{ .slot = slot, .outside_callable = outside };
    }
    // One an `@import` forwards comes before this file's own.
    const import_hides = ctx.lookupImportStarVar(name) != null and ctx.ownGlobalOverImport(name) == null;
    const global = if (import_hides) null else lookupGlobalSlot(ctx.prog, name);
    if (ctx.setsGlobalsInFlow()) {
        if (global) |slot| {
            if (!ctx.globalMayBeUnset(slot)) return .{ .slot = slot };
            return .{ .outer = slot, .assigns_outer = true };
        }
    }
    if (ctx.flow_control_depth == 0 and !is_default) return .{};
    if (global) |slot| return .{ .outer = slot };
    if (ctx.lookupStarVar(name_id)) |target| return .{ .outer = try encodeCrossAssignSlot(target.module_id, target.slot) };
    if (lookupIdentifierIdInsensitive(&ctx.star_builtin_vars, name)) |index| {
        if (!reads_unset and !is_default) return .{};
        return .{ .outer = @intCast(cross_assign_slot_flag | (math_module_id << 16) | index) };
    }
    // Another declaration may still set a global before a callable runs.
    if (!reads_unset and !(ctx.in_callable and is_default)) return .{};
    const slot = try ctx.declareGlobal(name_id);
    try ctx.prog.unknown_global_slots.append(ctx.a, slot);
    return .{ .outer = slot, .assigns_outer = ctx.setsGlobalsInFlow() };
}

/// Declares the variables the statements of a loop's body set in the loop's
/// own scope that code before them may read: each pass sees what the one
/// before set. `from` is where in the source that code starts.
fn declareLoopVariables(ctx: *Ctx, body_extra: u32, from: u32) ResolveError!FreshSlots {
    if (!ctx.in_callable and !ctx.inLoop()) try predeclareGlobalSlotsInLoop(ctx, body_extra);
    ctx.currentScopeFlags().is_loop = true;
    const start: u32 = @intCast(ctx.prog.each_slots.items.len);
    ctx.flow_control_depth += 1;
    defer ctx.flow_control_depth -= 1;
    for (readChildList(ctx.ast, body_extra)) |child| {
        const n = ctx.ast.getNode(@fromBackingInt(@intCast(child)));
        if (n.tag != .stmt_variable_decl) continue;
        const name_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(n.payload)));
        const flags = ctx.ast.getExtraU32(n.payload + 2);
        const is_default = (flags & 1) != 0;
        const name = ctx.pool.get(name_id);
        if ((flags & 2) != 0 or lookupSlotInsensitive(ctx.currentScope(), name) != null) continue;
        const read_before = is_default or
            (from <= n.span_end and n.span_end <= ctx.ast.source.len and mentionsName(ctx.ast.source[from..n.span_end], name, n.span_start - from));
        if (!read_before and !ctx.setsGlobalsInFlow() and ctx.lookupScopedSlot(name_id) == null) continue;
        const target = try localAssignTarget(ctx, name_id, is_default, read_before);
        const outer = target.outer orelse continue;
        const slot = try ctx.declareLocalOver(name_id, outer, target.assigns_outer);
        ctx.prog.local_fallbacks.getPtr(slot).?.outer_outside_callable = target.outside_callable;
        try ctx.prog.each_slots.append(ctx.a, slot);
    }
    return .{ .start = start, .count = @intCast(ctx.prog.each_slots.items.len - start) };
}

/// The words of the mixins and functions among `children`. One further on
/// names what an earlier one may call it to read.
fn collectCallableWords(arena: std.mem.Allocator, ast: *const ast_flat.Ast, children: []const u32, out: *std.StringHashMapUnmanaged(bool)) !void {
    for (children) |child| {
        const n = ast.getNode(@fromBackingInt(@intCast(child)));
        if (n.tag != .stmt_mixin_decl and n.tag != .stmt_function_decl) continue;
        if (n.span_start > n.span_end or n.span_end > ast.source.len) continue;
        try collectWords(arena, ast.source[n.span_start..n.span_end], out);
    }
}

/// Adds each identifier in `text`, spelled as `canonicalAliasKeyAlloc` does,
/// and whether a `$` comes before it.
fn collectWords(arena: std.mem.Allocator, text: []const u8, out: *std.StringHashMapUnmanaged(bool)) !void {
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        while (i < text.len and (isIdentifierChar(text[i]) or text[i] >= 0x80)) i += 1;
        if (i == start) {
            i += 1;
            continue;
        }
        const entry = try out.getOrPutValue(arena, try name_lookup.canonicalAliasKeyAlloc(arena, text[start..i]), false);
        if (start > 0 and text[start - 1] == '$') entry.value_ptr.* = true;
    }
}

/// Whether `text` has the name of the variable whose declaration starts at
/// `decl` in it, other than that one.
fn mentionsName(text: []const u8, name: []const u8, decl: usize) bool {
    if (name.len == 0) return false;
    var i: usize = 0;
    while (i + name.len <= text.len) : (i += 1) {
        if (i == decl + 1) continue;
        if (i > 0 and isIdentifierChar(text[i - 1])) continue;
        if (i + name.len < text.len and isIdentifierChar(text[i + name.len])) continue;
        if (identifierEq(text[i..][0..name.len], name)) return true;
    }
    return false;
}

fn resolveVariableDeclStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    const off: ExtraIndex = n.payload;
    const name_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const val_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off + 1)));
    const flags_u = ctx.ast.getExtraU32(off + 2);
    const is_default = (flags_u & 1) != 0;
    const is_global = (flags_u & 2) != 0;
    const is_top_level_decl = ctx.scopes.items.len == 0 and ctx.nested_stmt_depth == 0;
    const name = ctx.pool.get(name_id);
    // A module-level variable the module has not declared, which more than
    // one `@use ... as *` provides, is ambiguous.
    // A variable an @import forwards is that one, not ambiguous.
    if (ctx.scopes.items.len == 0 and lookupGlobalSlot(ctx.prog, name) == null and
        lookupVoidFlagInsensitive(&ctx.ambiguous_star_vars, name) and
        ctx.lookupImportStarVar(name) == null)
    {
        error_format.setContextMessage(ambiguous_star_var_message);
        return error.SassError;
    }
    // A built-in module's variable in the global scope may not be set.
    if ((is_top_level_decl or is_global) and lookupGlobalSlot(ctx.prog, name) == null and
        lookupIdentifierIdInsensitive(&ctx.star_builtin_vars, name) != null)
    {
        // It has a value, which `!default` keeps.
        if (is_default) return appendNoop(ctx, span);
        var end = span.end;
        if (end > span.start and end <= ctx.ast.source.len and ctx.ast.source[end - 1] == ';') end -= 1;
        // In a flow block it is an error only if it runs.
        if (ctx.in_callable or !is_top_level_decl) {
            return module_stmt.appendStaticError(ctx, "Cannot modify built-in variable.", .{ .start = span.start, .end = end });
        }
        recordSpanWithoutSemicolon(ctx, span);
        error_format.setContextMessage("Cannot modify built-in variable.");
        return error.SassError;
    }
    const star_target = ctx.lookupStarVar(name_id);
    const from_import_default = ctx.importStarVarIsDefault(name);
    const import_sets_global = ctx.importSetsGlobal(name_id);
    var sets_import = ctx.nestedImportHasVar(name_id);
    if (sets_import and !is_default and !is_global and ctx.lookupScopedSlot(name_id) == null) {
        const import_name = ctx.importStarVarKey(name).?;
        const import_var = ctx.import_star_vars.get(import_name).?;
        if (lookupGlobalSlot(ctx.prog, name)) |own| if (import_var.hides_own and hasResolvedAssignToSlot(ctx.prog, own)) {
            // It hides a global of this file: the assignment makes a local.
            sets_import = false;
            if (import_var.depth == ctx.scopes.items.len) {
                try ctx.recordMapMut(ctx.a, .import_star_vars, import_name);
                _ = ctx.import_star_vars.remove(import_name);
            }
        };
    }
    const needs_global_path = ctx.scopes.items.len == 0 or is_global or sets_import or import_sets_global;
    // SAFETY: both branches below assign it.
    var slot: SlotId = undefined;
    // SAFETY: both branches below assign it.
    var val_e: ExprIndex = undefined;
    var writes_outer = false;
    var fresh = false;
    const was_assigned = is_default and if (lookupGlobalSlot(ctx.prog, name)) |existing| hasResolvedAssignToSlot(ctx.prog, existing) else false;

    if (needs_global_path) {
        val_e = try resolveBoundExpr(ctx.ast, ctx, val_n);
        slot = blk: {
            try ctx.markDeclaredGlobal(name_id);
            // The variable another module gives is set there. A `!default`
            // one an `@import` forwards is not: importing it again would
            // give CSS made with the new value.
            if (star_target) |target| {
                const makes_own = is_top_level_decl and from_import_default and !is_global and
                    ctx.ownGlobalOverImport(name) != null;
                if (!makes_own) break :blk try encodeCrossAssignSlot(target.module_id, target.slot);
            }
            const global_slot = lookupGlobalSlot(ctx.prog, name) orelse try ctx.declareGlobal(name_id);
            // Set by an assignment that may never run: reading it unset is
            // an error, as for a slot a callable's reference made. One that
            // does run marks it declared.
            if (ctx.in_callable or ctx.flow_control_depth > 0) {
                try ctx.prog.unknown_global_slots.append(ctx.a, global_slot);
            }
            break :blk global_slot;
        };
    } else {
        const target = try localAssignTarget(ctx, name_id, is_default, false);
        if (target.outer) |outer| {
            slot = try ctx.declareLocalOver(name_id, outer, target.assigns_outer);
            ctx.prog.local_fallbacks.getPtr(slot).?.outer_outside_callable = target.outside_callable;
            // One of a loop's body lasts until the loop ends.
            fresh = !ctx.currentScopeFlags().is_loop;
            val_e = try resolveBoundExpr(ctx.ast, ctx, val_n);
        } else {
            val_e = try resolveBoundExpr(ctx.ast, ctx, val_n);
            fresh = is_default and target.slot == null and !ctx.currentScopeFlags().is_loop;
            slot = target.slot orelse try ctx.declareLocal(name_id);
            // A callable that sets a variable of the style rule it is
            // declared in sets it there.
            writes_outer = target.outside_callable;
        }
        if (!is_default and lookupSlotInsensitive(ctx.currentScope(), name) == slot) {
            if (ctx.prog.local_fallbacks.getPtr(slot)) |fallback| {
                if (!fallback.assigns_outer) fallback.may_be_unset = false;
            }
        }
    }
    // A `with` clause may give this variable its value.
    // The first `!default` of the name takes it, also one of a module this
    // one forwards.
    const declares_default = is_default and is_top_level_decl and decodeCrossAssignSlot(slot) == null and
        !module_stmt.forwardTakesConfig(ctx, name);
    const takes_config = declares_default and lookupIdentifierIdInsensitive(&ctx.prog.default_vars, name) == null;
    const configurable = takes_config and was_assigned;
    const initial_config = if (takes_config) ctx.lookupInitialConfig(name) else null;
    const configured_at_run = if (ctx.loader) |loader| loader.configured_at_run else false;
    const initial_config_value: ?value_mod.Value = blk: {
        const configured = (initial_config orelse break :blk null).value;
        // `null` leaves the variable to its own value.
        break :blk if (configured.kind() == .nil) null else configured;
    };

    if (decodeCrossAssignSlot(slot) != null) {
        try noteAssignedValue(ctx, slot, val_e, is_default);
    } else if (takes_config and (if (initial_config) |config| config.run_expr != null or (config.is_default and configured_at_run) else configured_at_run)) {
        // The run gives it its value.
        removeStaticSlotValue(ctx.prog, slot);
        try ctx.prog.callable_set_slots.put(ctx.a, slot, {});
    } else if (ctx.runsOnceInOrder() and !ctx.prog.local_fallbacks.contains(slot)) {
        if (initial_config_value) |configured| {
            try setStaticSlotValue(ctx.prog, ctx.a, slot, configured);
        } else if (was_assigned and lookupStaticSlotValue(ctx.prog, slot) == null) {
            // It has a value that is known only when the module runs, which
            // decides whether this one is used.
        } else {
            try noteAssignedValue(ctx, slot, val_e, is_default);
        }
    } else {
        // If reassignment occurs within a flow control (@while/@for/@each/@if etc.) or within a callable body,
        // The runtime value is different from the one at top-level initialization, so invalidate the existing static_slot_values.
        // (Example: `$i: 1; @while ... { @include m($i); $i: $i + 1; }` causes `$i` to be inlined to the initial value 1)
        if (ctx.in_callable and needs_global_path) try ctx.prog.callable_set_slots.put(ctx.a, slot, {});
        var current = slot;
        try forgetStaticSlotValue(ctx.prog, ctx.a, current);
        while (ctx.prog.local_fallbacks.get(current)) |fallback| {
            if (!fallback.assigns_outer) break;
            current = fallback.outer;
            try forgetStaticSlotValue(ctx.prog, ctx.a, current);
        }
    }
    if (is_default and is_top_level_decl) ctx.takeImportConfig(name);
    if (declares_default) {
        const owned = try ctx.a.dupe(u8, name);
        const gop = try ctx.prog.default_vars.getOrPut(ctx.a, owned);
        if (gop.found_existing) {
            ctx.a.free(owned);
        } else {
            gop.key_ptr.* = owned;
        }
        gop.value_ptr.* = slot;
    }
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const aidx: u32 = @intCast(ctx.prog.assign_stmts.items.len);
    try ctx.prog.assign_stmts.append(ctx.a, .{
        .slot = slot,
        .value_expr = val_e,
        .default = is_default,
        .global = is_global or writes_outer or import_sets_global,
        .fresh = fresh,
        .configurable = configurable,
        .global_flag = if (!is_global) .none else if (is_top_level_decl) .at_root else .nested,
        .written_name = if (is_global) try ctx.pool.intern(writtenVariableName(ctx.ast.source[span.start..span.end])) else .none,
    });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .assign_var,
        .payload = aidx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveReturnStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    if (ctx.callable_decl_context != .function) {
        error_format.setContextMessage(not_allowed_here_message);
        return error.Unsupported;
    }
    const val_n: NodeIndex = @fromBackingInt(@intCast(n.payload));
    const val_e = try resolveBoundExpr(ctx.ast, ctx, val_n);
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const ridx: u32 = @intCast(ctx.prog.return_stmts.items.len);
    try ctx.prog.return_stmts.append(ctx.a, .{ .value_expr = val_e });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .return_stmt,
        .payload = ridx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveIfStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    const off: ExtraIndex = n.payload;
    const cond_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const then_body = ctx.ast.getExtraU32(off + 1);
    const elseif_count = ctx.ast.getExtraU32(off + 2);
    // `!global` variable declarations inside flow-control branches must
    // reserve module slots even for statically skipped branches.
    try predeclareGlobalSlotsInStmtList(ctx, then_body);
    {
        var pre_q: ExtraIndex = off + 3;
        var pre_i: u32 = 0;
        while (pre_i < elseif_count) : (pre_i += 1) {
            pre_q += 1; // cond expr
            try predeclareGlobalSlotsInStmtList(ctx, ctx.ast.getExtraU32(pre_q));
            pre_q += 1;
        }
        try predeclareGlobalSlotsInStmtList(ctx, ctx.ast.getExtraU32(pre_q));
    }
    var q: ExtraIndex = off + 3;
    const IfBranch = @TypeOf(ctx.prog.if_branches.items[0]);
    var own_branches: std.ArrayListUnmanaged(IfBranch) = .empty;
    defer own_branches.deinit(ctx.a);
    // Static branch pruning is only sound while resolving straight-line
    // top-level code.  Inside flow control the resolver's static slot table is
    // deliberately invalidated for assignments, but a condition may still
    // reference an earlier top-level initializer.  Pruning such a branch would
    // freeze the first-iteration value and drop runtime output from later loop
    // iterations (for example an @each that sets a sentinel and then tests it
    // on the next pass).
    const allow_static_pruning = ctx.runsOnceInOrder();

    {
        const cond_e = try resolveExpr(ctx.ast, ctx, cond_n);
        if (allow_static_pruning) {
            if (literalBoolValueForFlowControl(ctx, cond_e)) |cond| {
                if (cond) {
                    const then_res = try resolveStmtListInFlowControlScope(ctx, then_body);
                    try own_branches.append(ctx.a, .{
                        .cond_expr = cond_e,
                        .body_start = then_res.start,
                        .body_len = then_res.len,
                    });
                } else {
                    try checkSkippedBranch(ctx, then_body);
                    if (stmtListContainsContentCall(ctx.ast, then_body)) ctx.mixin_accepts_content = true;
                    // The condition still runs for the warning it gives.
                    if (conditionReadsKnownValue(ctx, cond_e)) try own_branches.append(ctx.a, .{ .cond_expr = cond_e, .body_start = 0, .body_len = 0 });
                }
            } else {
                const then_res = try resolveStmtListInFlowControlScope(ctx, then_body);
                try own_branches.append(ctx.a, .{
                    .cond_expr = cond_e,
                    .body_start = then_res.start,
                    .body_len = then_res.len,
                });
            }
        } else {
            const then_res = try resolveStmtListInFlowControlScope(ctx, then_body);
            try own_branches.append(ctx.a, .{
                .cond_expr = cond_e,
                .body_start = then_res.start,
                .body_len = then_res.len,
            });
        }
    }
    var saw_dynamic_branch = if (allow_static_pruning)
        (own_branches.items.len != 0 and own_branches.items[0].cond_expr != null and
            literalBoolValueForFlowControl(ctx, own_branches.items[0].cond_expr.?) == null)
    else
        own_branches.items.len != 0;
    var short_circuit_taken = if (allow_static_pruning)
        (own_branches.items.len != 0 and !saw_dynamic_branch and
            own_branches.items[0].cond_expr != null and literalBoolValueForFlowControl(ctx, own_branches.items[0].cond_expr.?).?)
    else
        false;
    var ei: u32 = 0;
    while (ei < elseif_count) : (ei += 1) {
        if (short_circuit_taken) {
            try checkSkippedBranch(ctx, ctx.ast.getExtraU32(q + 1));
            q += 2;
            continue;
        }
        const ec_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(q)));
        q += 1;
        const eb = ctx.ast.getExtraU32(q);
        q += 1;
        const ec_e = try resolveExpr(ctx.ast, ctx, ec_n);
        if (allow_static_pruning and !saw_dynamic_branch) {
            if (literalBoolValueForFlowControl(ctx, ec_e)) |cond| {
                if (!cond) {
                    try checkSkippedBranch(ctx, eb);
                    if (stmtListContainsContentCall(ctx.ast, eb)) ctx.mixin_accepts_content = true;
                    if (conditionReadsKnownValue(ctx, ec_e)) try own_branches.append(ctx.a, .{ .cond_expr = ec_e, .body_start = 0, .body_len = 0 });
                    continue;
                }
                const eb_res = try resolveStmtListInFlowControlScope(ctx, eb);
                try own_branches.append(ctx.a, .{
                    .cond_expr = ec_e,
                    .body_start = eb_res.start,
                    .body_len = eb_res.len,
                });
                short_circuit_taken = true;
                continue;
            }
        }
        const eb_res = try resolveStmtListInFlowControlScope(ctx, eb);
        try own_branches.append(ctx.a, .{
            .cond_expr = ec_e,
            .body_start = eb_res.start,
            .body_len = eb_res.len,
        });
        if (literalBoolValueForFlowControl(ctx, ec_e) == null) saw_dynamic_branch = true;
    }
    const else_extra = ctx.ast.getExtraU32(q);
    if (else_extra != std.math.maxInt(u32) and !short_circuit_taken) {
        const er = try resolveStmtListInFlowControlScope(ctx, else_extra);
        try own_branches.append(ctx.a, .{
            .cond_expr = null,
            .body_start = er.start,
            .body_len = er.len,
        });
    } else {
        try checkSkippedBranch(ctx, else_extra);
        if (else_extra != std.math.maxInt(u32) and stmtListContainsContentCall(ctx.ast, else_extra)) ctx.mixin_accepts_content = true;
    }
    if (own_branches.items.len == 0) return try appendNoop(ctx, span);
    const bstart: u32 = @intCast(ctx.prog.if_branches.items.len);
    for (own_branches.items) |br| {
        try ctx.prog.if_branches.append(ctx.a, br);
    }
    const br_count: u32 = @intCast(own_branches.items.len);
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const iidx: u32 = @intCast(ctx.prog.if_stmts.items.len);
    try ctx.prog.if_stmts.append(ctx.a, .{ .branches_start = bstart, .branches_count = br_count });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .if_chain,
        .payload = iidx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveForStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    const off: ExtraIndex = n.payload;
    const var_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const from_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off + 1)));
    const to_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off + 2)));
    const body_ex = ctx.ast.getExtraU32(off + 3);
    const through = (n.flags & 1) == 0;
    try ctx.pushScope(ctx.a);
    defer ctx.popScope(ctx.a);
    ctx.currentScopeFlags().is_flow_control = true;
    // Prevent local allocators from colliding with global prefixes, regardless of nesting position.
    if (!ctx.in_callable and ctx.next_local_slot < ctx.prog.next_global_slot) {
        ctx.next_local_slot = ctx.prog.next_global_slot;
    }
    const slot = try ctx.declareLocal(var_id);
    const cursor_slot = try ctx.declareLocal(try ctx.pool.intern("__zsass_for_cursor"));
    const to_slot = try ctx.declareLocal(try ctx.pool.intern("__zsass_for_to"));
    const step_slot = try ctx.declareLocal(try ctx.pool.intern("__zsass_for_step"));
    // The bounds are checked as the loop starts: `to` with `from`, which
    // is in the cursor by then.
    // A bound's errors are shown at the bound as written, parentheses and
    // all: each check is at its bound, and `from` is there in the second.
    const from_value = try resolveExpr(ctx.ast, ctx, from_n);
    const fe = try wrapForBoundCheck(ctx, &.{from_value}, nodeSpan(ctx.ast, from_n));
    const from_ref = try appendExpr(ctx.prog, ctx.a, .{ .kind = .var_ref, .payload = cursor_slot, .span = nodeSpan(ctx.ast, from_n) });
    const te = try wrapForBoundCheck(ctx, &.{ from_ref, try resolveExpr(ctx.ast, ctx, to_n) }, nodeSpan(ctx.ast, to_n));
    const fresh = try declareLoopVariables(ctx, body_ex, n.span_start);
    const body = try resolveStmtListInFlowControl(ctx, body_ex);
    const raw_for_body = readChildList(ctx.ast, body_ex);
    var fb_start = body.start;
    var fb_len = body.len;
    // style rule stacks child stmt first, parent rule statement last. If there is a single AST child and the last sentence is .rule, the body is only that one statement.
    if (raw_for_body.len == 1) {
        const last_si: StmtIndex = @intCast(ctx.prog.stmts.items.len - 1);
        if (ctx.prog.stmts.items[last_si].kind == .rule) {
            fb_start = last_si;
            fb_len = 1;
        }
    }
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const fidx: u32 = @intCast(ctx.prog.for_stmts.items.len);
    try ctx.prog.for_stmts.append(ctx.a, .{
        .slot = slot,
        .cursor_slot = cursor_slot,
        .to_slot = to_slot,
        .step_slot = step_slot,
        .from_expr = fe,
        .from_value_expr = from_value,
        .to_expr = te,
        .through = through,
        .body_start = fb_start,
        .body_len = fb_len,
        .fresh = fresh,
    });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .for_loop,
        .payload = fidx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveEachStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    const off: ExtraIndex = n.payload;
    const var_count = ctx.ast.getExtraU32(off);
    var q: ExtraIndex = off + 1;
    const slot_start: u32 = @intCast(ctx.prog.each_slots.items.len);
    try ctx.pushScope(ctx.a);
    defer ctx.popScope(ctx.a);
    ctx.currentScopeFlags().is_flow_control = true;
    if (!ctx.in_callable and ctx.next_local_slot < ctx.prog.next_global_slot) {
        ctx.next_local_slot = ctx.prog.next_global_slot;
    }
    const var_ids_start = q;
    var after_vars = q;
    var scan_vi: u32 = 0;
    while (scan_vi < var_count) : (scan_vi += 1) {
        after_vars += 1;
    }
    const list_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(after_vars)));
    const body_ex = ctx.ast.getExtraU32(after_vars + 1);
    const le = try resolveBoundExpr(ctx.ast, ctx, list_n);

    q = var_ids_start;
    var vi: u32 = 0;
    while (vi < var_count) : (vi += 1) {
        const vid: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(q)));
        q += 1;
        const s = try ctx.declareLocal(vid);
        try ctx.prog.each_slots.append(ctx.a, s);
    }
    const list_temp_name = try ctx.pool.intern("__zsass_each_list");
    const index_name = try ctx.pool.intern("__zsass_each_i");
    const list_temp_slot = try ctx.declareLocal(list_temp_name);
    const index_slot = try ctx.declareLocal(index_name);
    const fresh = try declareLoopVariables(ctx, body_ex, n.span_start);
    const body = try resolveStmtListInFlowControl(ctx, body_ex);
    const raw_each_body = readChildList(ctx.ast, body_ex);
    var eb_start = body.start;
    var eb_len = body.len;
    if (raw_each_body.len == 1) {
        const last_si: StmtIndex = @intCast(ctx.prog.stmts.items.len - 1);
        if (ctx.prog.stmts.items[last_si].kind == .rule) {
            eb_start = last_si;
            eb_len = 1;
        }
    }
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const eidx: u32 = @intCast(ctx.prog.each_stmts.items.len);
    try ctx.prog.each_stmts.append(ctx.a, .{
        .slot_start = slot_start,
        .slot_count = var_count,
        .list_temp_slot = list_temp_slot,
        .index_slot = index_slot,
        .list_expr = le,
        .body_start = eb_start,
        .body_len = eb_len,
        .fresh = fresh,
    });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .each_loop,
        .payload = eidx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveWhileStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    const off: ExtraIndex = n.payload;
    const cond_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const body_ex = ctx.ast.getExtraU32(off + 1);
    try ctx.pushScope(ctx.a);
    defer ctx.popScope(ctx.a);
    ctx.currentScopeFlags().is_flow_control = true;
    if (!ctx.in_callable and ctx.next_local_slot < ctx.prog.next_global_slot) {
        ctx.next_local_slot = ctx.prog.next_global_slot;
    }
    // The condition sees what the body set.
    const fresh = try declareLoopVariables(ctx, body_ex, n.span_start);
    const ce = try resolveExpr(ctx.ast, ctx, cond_n);
    const body = try resolveStmtListInFlowControl(ctx, body_ex);
    const raw_while_body = readChildList(ctx.ast, body_ex);
    var wb_start = body.start;
    var wb_len = body.len;
    if (raw_while_body.len == 1) {
        const last_si: StmtIndex = @intCast(ctx.prog.stmts.items.len - 1);
        if (ctx.prog.stmts.items[last_si].kind == .rule) {
            wb_start = last_si;
            wb_len = 1;
        }
    }
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const widx: u32 = @intCast(ctx.prog.while_stmts.items.len);
    try ctx.prog.while_stmts.append(ctx.a, .{
        .cond_expr = ce,
        .body_start = wb_start,
        .body_len = wb_len,
        .fresh = fresh,
    });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .while_loop,
        .payload = widx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

fn resolveStmt(ctx: *Ctx, node: NodeIndex) ResolveError!StmtIndex {
    try stack_guard.check();
    const n = ctx.ast.getNode(node);
    const span = Span{ .start = n.span_start, .end = n.span_end };
    // CLI-FIX-E Step 2: When an error occurs, record the most recent stmt span in thread-local.
    return resolveStmtRecorded(ctx, n, span) catch |err| {
        if (mayNotRun(ctx) and (err == error.UnknownVar or err == error.UnknownMixin))
            return appendErrorForRuntime(ctx, err, span);
        error_format.recordErrorSpanIfUnset(span.start, span.end, 0);
        error_format.recordErrorTag(err);
        return err;
    };
}

/// The statement in place of one that names something undefined.
fn appendErrorForRuntime(ctx: *Ctx, err: ResolveError, span: Span) ResolveError!StmtIndex {
    const idx = try module_stmt.appendStaticError(ctx, error_format.errorToUserMessageWithContext(err), span);
    if (error_format.takeErrorForRuntime()) |at| {
        ctx.prog.stmts.items[idx].span = .{ .start = at.span_start, .end = at.span_end };
    }
    return idx;
}

fn resolveStmtRecorded(ctx: *Ctx, n: ast_flat.AstNode, span: Span) ResolveError!StmtIndex {
    const in_plain_css_module = isPlainCssStylesheetPath(ctx.module_path);
    if (ctx.property_namespace_depth > ctx.content_property_namespace_depth) switch (n.tag) {
        .stmt_import, .stmt_at_root, .stmt_extend, .stmt_mixin_decl, .stmt_function_decl => {
            error_format.setContextMessage(not_allowed_here_message);
            return error.SassError;
        },
        else => {},
    };
    const is_top_level_stmt = ctx.scopes.items.len == 0 and ctx.nested_stmt_depth == 0;
    if (is_top_level_stmt) {
        const keeps_module_directive_open = module_directive.topLevelStmtKeepsModuleDirectiveOpen(ctx.ast, ctx.pool, n);
        if (!keeps_module_directive_open) ctx.module_directive_locked = true;
    }
    if (in_plain_css_module) {
        switch (n.tag) {
            .stmt_variable_decl => {
                error_format.setContextMessage("Sass variables aren't allowed in plain CSS.");
                return error.SassError;
            },
            .stmt_use,
            .stmt_forward,
            .stmt_return,
            .stmt_if,
            .stmt_for,
            .stmt_each,
            .stmt_while,
            .stmt_include_rule,
            .stmt_error,
            .stmt_debug,
            .stmt_warn,
            .stmt_mixin_decl,
            .stmt_function_decl,
            .stmt_at_root,
            .stmt_content,
            .stmt_extend,
            => {
                error_format.setContextMessage("This at-rule isn't allowed in plain CSS.");
                return error.SassError;
            },
            .stmt_comment => {
                const start: usize = @min(ctx.ast.source.len, @as(usize, span.start));
                const end: usize = @min(ctx.ast.source.len, @as(usize, span.end));
                if (end > start) {
                    const raw = ctx.ast.source[start..end];
                    if (std.mem.startsWith(u8, std.mem.trimStart(u8, raw, " \t\r\n"), "//")) {
                        error_format.setContextMessage("Silent comments aren't allowed in plain CSS.");
                        return error.SassError;
                    }
                }
            },
            else => {},
        }
    }
    if (ctx.callable_decl_context == .function) try checkFunctionBodyStmt(ctx, n.tag, span);
    switch (n.tag) {
        .stmt_comment => return try resolveCommentStmt(ctx, span),
        .stmt_declaration => return try resolveDeclarationStmt(ctx, n, span, in_plain_css_module),
        .stmt_style_rule => return try resolveStyleRuleStmt(ctx, n, span),
        .stmt_variable_decl => return try resolveVariableDeclStmt(ctx, n, span),
        .stmt_return => return try resolveReturnStmt(ctx, n, span),
        .stmt_if => return try resolveIfStmt(ctx, n, span),
        .stmt_for => return try resolveForStmt(ctx, n, span),
        .stmt_each => return try resolveEachStmt(ctx, n, span),
        .stmt_while => return try resolveWhileStmt(ctx, n, span),
        .stmt_include_rule => return try resolveIncludeStmt(ctx, n, span),
        .stmt_error => return try resolveErrorStmt(ctx, n, span),
        .stmt_debug => return try resolveDebugStmt(ctx, n, span),
        .stmt_warn => return try resolveWarnStmt(ctx, n, span),
        .stmt_mixin_decl => return try resolveMixinDecl(ctx, n, span),
        .stmt_function_decl => return try resolveFunctionDecl(ctx, n, span),
        .stmt_use => return try module_stmt.resolveUseStmt(ctx, n, span, is_top_level_stmt, isFileRootStmt(ctx), ModuleStmtDeps),
        .stmt_forward => return try module_stmt.resolveForwardStmt(ctx, n, span, is_top_level_stmt, isFileRootStmt(ctx), ModuleStmtDeps),
        .stmt_at_root => return try resolveAtRootStmt(ctx, n, span),
        .stmt_content => return try resolveContentStmt(ctx, n, span),
        .stmt_extend => return try resolveExtendStmt(ctx, n, span),
        .stmt_at_rule => return try resolveAtRuleStmt(ctx, n, span),
        .stmt_import => return try module_stmt.resolveImportStmt(ctx, n, span, ModuleStmtDeps),
        else => {
            // resolveStmt only accepts stmt_* nodes in root/body child list.
            std.debug.assert(false);
            unreachable;
        },
    }
}

const ModuleStmtDeps = struct {
    pub const warnOnParse = resolverWarnOnParse;
    pub const parseWithConfigEntries = resolverParseWithConfigEntries;
    pub const requireModuleLoader = resolverRequireModuleLoader;
    pub const requireModuleBasePath = resolverRequireModuleBasePath;
    pub const resolveUserModule = resolverResolveUserModule;
    pub const applyUseOrForwardConfig = resolverApplyUseOrForwardConfig;
    pub const configuresLoadedModule = module_exports.configuresLoadedModule;
    pub const declaredConfigEntries = resolverDeclaredConfigEntries;
    pub const takenConfigEntries = resolverTakenConfigEntries;
    pub const dropTakenImportConfig = resolverDropTakenImportConfig;
    pub const applyImplicitImportConfigEntries = resolverApplyImplicitImportConfigEntries;
    pub const mergeStarUserModule = resolverMergeStarUserModule;
    pub const appendNoop = resolverAppendNoop;
    pub const resolveImportedFile = resolverResolveImportedFile;
    pub const resolveInterpolatedTextExpr = resolverResolveInterpolatedTextExpr;
    pub const appendLiteralExprPart = resolverAppendLiteralExprPart;
    pub const finishConcatExprParts = resolverFinishConcatExprParts;
    pub const appendExpr = resolverAppendExpr;
    pub const packLiteralStringPayload = resolverPackLiteralStringPayload;
    pub const markInterpExprErrorOnUndeclaredVar = resolverMarkInterpExprErrorOnUndeclaredVar;
    pub const appendStringLiteralExpr = resolverAppendStringLiteralExpr;
    pub const appendTextExprParts = resolverAppendTextExprParts;
    pub const parseSubExpr = resolverParseSubExpr;
    pub const resolveMediaParenExpression = resolverResolveMediaParenExpression;
    pub const findMatchingParenSimple = resolverFindMatchingParenSimple;
    pub const resolverStderrPrint = resolverResolverStderrPrint;
    pub const captureImportConfig = resolverCaptureImportConfig;
    pub const holdImportConfig = resolverHoldImportConfig;
    pub const keepFlowAssignedGlobals = resolverKeepFlowAssignedGlobals;
    pub const snapshotStringMap = resolverSnapshotStringMap;
    pub const restoreStringMap = resolverRestoreStringMap;
    pub const predeclareTopLevelCallables = resolverPredeclareTopLevelCallables;
    pub const resolveRootStmtSequence = resolverResolveRootStmtSequence;
    pub const mergeForwardRuleIntoImportScope = resolverMergeForwardRuleIntoImportScope;
};

const resolverParseWithConfigEntries = parseWithConfigEntries;
const resolverRequireModuleLoader = requireModuleLoader;
const resolverRequireModuleBasePath = requireModuleBasePath;
const resolverResolveUserModule = resolveUserModule;
const resolverApplyUseOrForwardConfig = applyUseOrForwardConfig;
const resolverDeclaredConfigEntries = declaredConfigEntries;
const resolverTakenConfigEntries = takenConfigEntries;
const resolverDropTakenImportConfig = dropTakenImportConfig;
const resolverApplyImplicitImportConfigEntries = applyImplicitImportConfigEntries;
const resolverMergeStarUserModule = mergeStarUserModule;
const resolverAppendNoop = appendNoop;
const resolverResolveImportedFile = resolveImportedFile;
const resolverResolveInterpolatedTextExpr = resolveInterpolatedTextExpr;
const resolverAppendLiteralExprPart = appendLiteralExprPart;
const resolverFinishConcatExprParts = finishConcatExprParts;
const resolverAppendExpr = appendExpr;
const resolverPackLiteralStringPayload = packLiteralStringPayload;
const resolverMarkInterpExprErrorOnUndeclaredVar = markInterpExprErrorOnUndeclaredVar;
const resolverAppendStringLiteralExpr = appendStringLiteralExpr;
const resolverAppendTextExprParts = appendTextExprParts;
const resolverParseSubExpr = parseSubExpr;
const resolverResolveMediaParenExpression = resolveMediaParenText;
const resolverFindMatchingParenSimple = findMatchingParenSimple;
const resolverResolverStderrPrint = resolverStderrPrint;
const resolverCaptureImportConfig = captureImportConfig;
const resolverHoldImportConfig = holdImportConfig;
const resolverKeepFlowAssignedGlobals = keepFlowAssignedGlobals;
const resolverSnapshotStringMap = snapshotStringMap;
const resolverRestoreStringMap = restoreStringMap;
const resolverPredeclareTopLevelCallables = predeclareTopLevelCallables;
const resolverResolveRootStmtSequence = resolveRootStmtSequence;
const resolverReserveGlobalSlotPrefix = reserveGlobalSlotPrefix;
const resolverMergeForwardRuleIntoImportScope = mergeForwardRuleIntoImportScope;

const ast_text = @import("ast_text.zig");
const astTextNodeHasInterpolation = ast_text.astTextNodeHasInterpolation;
const astTextNodeStaticText = ast_text.astTextNodeStaticText;
const astTextNodeRawAlloc = ast_text.astTextNodeRawAlloc;
const readChildList = ast_text.readChildList;
const buildLineStarts = ast_text.buildLineStarts;
const module_resolver_state = @import("module_resolver_state.zig");
const bindRecordsToSelf = module_resolver_state.bindRecordsToSelf;
const bindRecordsToPersistent = module_resolver_state.bindRecordsToPersistent;
const deinitAll = module_resolver_state.deinitAll;
const isVisiting = module_resolver_state.isVisiting;

const isPlainCssImport = import_css.isPlainCssImport;
const stripOuterQuotes = import_css.stripOuterQuotes;
const importUrlHasDynamicDollar = import_css.importUrlHasDynamicDollar;
const identifierEqSass = names.identifierEqSass;
const defaultNamespaceForUse = names.defaultNamespaceForUse;
const forwardMatchesVarToken = names.forwardMatchesVarToken;
const forwardMatchesPlainToken = names.forwardMatchesPlainToken;
const forwardAllowsVar = names.forwardAllowsVar;
const forwardAllowsPlain = names.forwardAllowsPlain;
const withForwardPrefix = names.withForwardPrefix;
pub const resolveUserModulePath = path_resolution.resolveUserModulePath;
const resolveImportModulePathWithPolicy = path_resolution.resolveImportModulePathWithPolicy;
const test_only_path_resolver = path_resolution.test_only_path_resolver;
const isPlainCssStylesheetPath = path_resolution.isPlainCssStylesheetPath;

fn resolveImportedFile(ctx: *Ctx, url: []const u8, span: Span, url_span: Span) ResolveError!StmtIndex {
    return module_import_inline.resolveImportedFile(ctx, url, span, url_span, ModuleStmtDeps);
}

fn resolveAtRuleStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    return stmt_at_rule.resolveAtRuleStmt(ctx, n, span, AtRuleStmtDeps);
}

fn resolveAtRootStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    return stmt_at_rule.resolveAtRootStmt(ctx, n, span, AtRuleStmtDeps);
}

const AtRuleStmtDeps = struct {
    pub const validateAtRuleNameInterpolation = resolverValidateAtRuleNameInterpolation;
    pub const resolveInterpolatedTextExpr = resolverResolveInterpolatedTextExpr;
    pub const collapseStaticTextExprToIntern = resolverCollapseStaticTextExprToIntern;
    pub const appendLiteralExprPart = resolverAppendLiteralExprPart;
    pub const finishConcatExprParts = resolverFinishConcatExprParts;
    pub const mediaPreludeNeedsEvaluation = resolverMediaPreludeNeedsEvaluation;
    pub const stripMediaSourceComments = resolverStripMediaSourceComments;
    pub const resolveMediaPreludeExpr = resolverResolveMediaPreludeExpr;
    pub const resolveMediaPreludeExprAt = resolverResolveMediaPreludeExprAt;
    pub const resolveAtRootQueryExpr = resolverResolveAtRootQueryExpr;
    pub const resolveSupportsPreludeExpr = resolverResolveSupportsPreludeExpr;
    pub const resolveExpr = resolverResolveExpr;
    pub const appendExpr = resolverAppendExpr;
    pub const packLiteralStringPayload = resolverPackLiteralStringPayload;
    pub const resolveStmt = resolverResolveStmt;
    pub const appendNoop = resolverAppendNoop;
};

const resolverValidateAtRuleNameInterpolation = validateAtRuleNameInterpolation;
const resolverCollapseStaticTextExprToIntern = collapseStaticTextExprToIntern;
const resolverMediaPreludeNeedsEvaluation = mediaPreludeNeedsEvaluation;
const resolverStripMediaSourceComments = stripMediaSourceComments;
const resolverResolveMediaPreludeExpr = resolveMediaPreludeExpr;
const resolverResolveMediaPreludeExprAt = resolveMediaPreludeExprAt;
const resolverResolveAtRootQueryExpr = resolveAtRootQueryExpr;
const resolverResolveSupportsPreludeExpr = resolveSupportsPreludeExpr;
const resolverResolveExpr = resolveExpr;
const resolverResolveStmt = resolveStmt;

fn resolveContentBlock(ctx: *Ctx, using_extra: u32, body_extra: u32) ResolveError!u32 {
    const saved_property_depth = ctx.content_property_namespace_depth;
    ctx.content_property_namespace_depth = ctx.property_namespace_depth;
    defer ctx.content_property_namespace_depth = saved_property_depth;
    ctx.content_block_depth += 1;
    defer ctx.content_block_depth -= 1;
    return stmt_content.resolveContentBlock(ctx, using_extra, body_extra, ContentStmtDeps);
}

fn resolveContentStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    return stmt_content.resolveContentStmt(ctx, n, span, ContentStmtDeps);
}

fn stmtListContainsContentCall(ast: *const ast_flat.Ast, body_extra: u32) bool {
    return stmt_content.stmtListContainsContentCall(ast, body_extra);
}

const ContentStmtDeps = struct {
    pub const reserveGlobalSlotPrefix = resolverReserveGlobalSlotPrefix;
    pub const resolveExpr = resolverResolveExpr;
    pub const resolveStmt = resolverResolveStmt;
    pub const appendCallArgsWithNames = resolverAppendCallArgsWithNames;
};

const resolverAppendCallArgsWithNames = appendCallArgsWithNames;

fn predeclareGlobalSlotsInStmtList(ctx: *Ctx, body_extra: u32) ResolveError!void {
    if (body_extra == std.math.maxInt(u32)) return;
    const raw = readChildList(ctx.ast, body_extra);
    for (raw) |u| {
        try predeclareGlobalSlotsInStmt(ctx, @fromBackingInt(@intCast(u)));
    }
}

/// Declares the globals set anywhere in a loop's body: an assignment before
/// that place sets the global from the second pass on.
fn predeclareGlobalSlotsInLoop(ctx: *Ctx, body_extra: u32) ResolveError!void {
    if (body_extra == std.math.maxInt(u32)) return;
    const children = readChildList(ctx.ast, body_extra);
    if (children.len == 0) return;
    const start = ctx.ast.getNode(@fromBackingInt(@intCast(children[0]))).span_start;
    const end = ctx.ast.getNode(@fromBackingInt(@intCast(children[children.len - 1]))).span_end;
    if (start > end or end > ctx.ast.source.len) return;
    if (std.mem.indexOf(u8, ctx.ast.source[start..end], "global") == null) return;
    const nodes = ctx.ast.nodes.slice();
    for (nodes.items(.tag), nodes.items(.span_start), nodes.items(.span_end), 0..) |tag, node_start, node_end, i| {
        if (tag != .stmt_variable_decl or node_start < start or node_end > end) continue;
        try predeclareGlobalSlotsInStmt(ctx, @fromBackingInt(@intCast(i)));
    }
}

fn predeclareGlobalSlotsInStmt(ctx: *Ctx, node: NodeIndex) ResolveError!void {
    const n = ctx.ast.getNode(node);
    switch (n.tag) {
        .stmt_variable_decl => {
            const off: ExtraIndex = n.payload;
            const name_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
            const flags = ctx.ast.getExtraU32(off + 2);
            if ((flags & 0b0000_0010) == 0) return;
            const name = ctx.pool.get(name_id);
            try ctx.markDeclaredGlobal(name_id);
            if (lookupGlobalSlot(ctx.prog, name) != null) return;
            // Setting a built-in module's variable is an error, reported
            // when the declaration is resolved.
            if (lookupIdentifierIdInsensitive(&ctx.star_builtin_vars, name) != null) return;
            // The variable another module gives is the one it sets.
            if (ctx.lookupStarVar(name_id) != null) return;
            // Only a `!global` in a flow block declares it, which may not run.
            const slot = try ctx.declareGlobal(name_id);
            try ctx.prog.unknown_global_slots.append(ctx.a, slot);
        },
        .stmt_if => {
            const off: ExtraIndex = n.payload;
            try predeclareGlobalSlotsInStmtList(ctx, ctx.ast.getExtraU32(off + 1));
            const elseif_count = ctx.ast.getExtraU32(off + 2);
            var q: ExtraIndex = off + 3;
            var ei: u32 = 0;
            while (ei < elseif_count) : (ei += 1) {
                q += 1; // cond expr
                try predeclareGlobalSlotsInStmtList(ctx, ctx.ast.getExtraU32(q));
                q += 1;
            }
            try predeclareGlobalSlotsInStmtList(ctx, ctx.ast.getExtraU32(q));
        },
        else => {},
    }
}

fn resolveExtendStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    const off: ExtraIndex = n.payload;
    const sel_n: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const sel_node = ctx.ast.getNode(sel_n);
    const raw_sel = if (sel_node.tag == .expr_unquoted_ident)
        std.mem.trim(u8, ctx.pool.get(@as(InternId, @fromBackingInt(@intCast(sel_node.payload)))), " \t\r\n")
    else blk: {
        const raw = exprNodeSourceText(ctx.ast, sel_n) orelse return error.SassError;
        break :blk std.mem.trim(u8, raw, " \t\r\n");
    };
    if (raw_sel.len == 0) return try appendNoop(ctx, span);
    var normalized_sel_buf: ?[]u8 = null;
    defer if (normalized_sel_buf) |buf| ctx.a.free(buf);
    const sel_for_extend = blk: {
        if (std.mem.indexOfAny(u8, raw_sel, "\r\n") == null) break :blk raw_sel;
        const buf = try ctx.a.alloc(u8, raw_sel.len);
        normalized_sel_buf = buf;
        for (raw_sel, 0..) |ch, i| {
            buf[i] = switch (ch) {
                '\r', '\n', '\t' => ' ',
                else => ch,
            };
        }
        break :blk std.mem.trim(u8, buf, " \t");
    };

    const target_expr = try resolveExpr(ctx.ast, ctx, sel_n);
    const tex = ctx.prog.exprs.items[target_expr];
    // @extend target selectors should stay literal unless they contain interpolation.
    // Generic expression resolvers can reinterpret multiline selector text.
    const has_interp = std.mem.indexOf(u8, sel_for_extend, "#{") != null;
    const target_id = if (!has_interp)
        try ctx.pool.intern(sel_for_extend)
    else if (tex.kind == .literal_string)
        unpackLiteralStringPayload(tex.payload).id
    else
        InternId.none;
    var dynamic_parts_start: u32 = 0;
    var dynamic_parts_count: u32 = 0;
    if (target_id == .none) {
        const stored = try appendDynamicTextExprParts(ctx, &ctx.prog.selector_part_exprs, target_expr);
        dynamic_parts_start = stored.start;
        dynamic_parts_count = stored.count;
    }

    const target_module: u32 = local_module_id_sentinel;
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const eidx: u32 = @intCast(ctx.prog.extend_stmts.items.len);
    try ctx.prog.extend_stmts.append(ctx.a, .{
        .target_selector = target_id,
        .target_module = target_module,
        .optional = (n.flags & 1) != 0,
        .target_is_placeholder = target_id != .none and simplePlaceholderSelectorKey(sel_for_extend) != null,
        .target_dynamic = target_id == .none,
        .dynamic_parts_start = dynamic_parts_start,
        .dynamic_parts_count = dynamic_parts_count,
    });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .extend,
        .payload = eidx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

const ResolvedCallArgs = struct {
    arg_start: u32,
    arg_count: u32,
};

fn resolveExprFromSourceText(ctx: *Ctx, raw_src: []const u8) ResolveError!ExprIndex {
    var sub_ast = ast_flat.Ast.init(ctx.a, raw_src, .none);
    defer sub_ast.deinit();
    var lexer = lexer_mod.Lexer.init(ctx.a, raw_src);
    lexer.source_is_fragment = true;
    defer lexer.deinit();
    const tokens = lexer.tokenize() catch return error.SassError;
    var parser = parser_mod.Parser.init(ctx.a, ctx.pool, tokens, raw_src);
    parser.max_syntax_depth = maxSyntaxDepth(ctx);
    defer parser.deinit();
    parser.pos = 0;
    const expr_root = parser.parseExpression(&sub_ast) catch |err| return subParseError(err);
    var ppos = parser.pos;
    while (ppos < parser.tokens.len) {
        const t = parser.tokens[ppos].tag;
        if (t == .whitespace or t == .newline or t == .comment) {
            ppos += 1;
            continue;
        }
        break;
    }
    if (ppos < parser.tokens.len and parser.tokens[ppos].tag != .eof) return error.SassError;

    var sub_ctx = ctx.*;
    sub_ctx.file_ast = ctx.file_ast orelse ctx.ast;
    sub_ctx.ast = &sub_ast;
    sub_ctx.sub_source_delta = subSourceDelta(ctx, raw_src, 0, null);
    const expr_base = ctx.prog.exprs.items.len;
    const call_base = ctx.prog.builtin_calls.items.len;
    const result = try resolveExprMaybeStaticLiteral(&sub_ast, &sub_ctx, expr_root);
    rebaseSubExprSpans(ctx, raw_src, 0, null, expr_base, call_base);
    return result;
}

fn resolveIncludeArgsFromSource(ctx: *Ctx, inner_src: []const u8) ResolveError!ResolvedCallArgs {
    if (inner_src.len == 0) {
        return .{ .arg_start = 0, .arg_count = 0 };
    }

    const fake_call_src = try ctx.a.print("__zsass_include({s})", .{inner_src});
    var sub_ast = ast_flat.Ast.init(ctx.a, fake_call_src, .none);
    defer sub_ast.deinit();
    var lexer = lexer_mod.Lexer.init(ctx.a, fake_call_src);
    lexer.source_is_fragment = true;
    defer lexer.deinit();
    const tokens = lexer.tokenize() catch return error.SassError;
    var parser = parser_mod.Parser.init(ctx.a, ctx.pool, tokens, fake_call_src);
    parser.max_syntax_depth = maxSyntaxDepth(ctx);
    defer parser.deinit();
    parser.pos = 0;
    parser_mod.resetSyntaxHints();
    const expr_root = parser.parseExpression(&sub_ast) catch |err| {
        if (parser_mod.syntaxHintMessage()) |message| {
            if (error_format.currentContextMessage() == null) error_format.setContextMessage(message);
        }
        return subParseError(err);
    };
    var ppos = parser.pos;
    while (ppos < parser.tokens.len) {
        const t = parser.tokens[ppos].tag;
        if (t == .whitespace or t == .newline or t == .comment) {
            ppos += 1;
            continue;
        }
        break;
    }
    if (ppos < parser.tokens.len and parser.tokens[ppos].tag != .eof) return error.SassError;

    const root = sub_ast.getNode(expr_root);
    if (root.tag != .expr_func_call) return error.SassError;

    var sub_ctx = ctx.*;
    sub_ctx.file_ast = ctx.file_ast orelse ctx.ast;
    sub_ctx.ast = &sub_ast;
    sub_ctx.sub_source_delta = subSourceDelta(ctx, inner_src, "__zsass_include(".len, null);
    const expr_base = ctx.prog.exprs.items.len;
    const call_base = ctx.prog.builtin_calls.items.len;
    defer rebaseSubExprSpans(ctx, inner_src, "__zsass_include(".len, null, expr_base, call_base);

    const off: ExtraIndex = root.payload;
    const argc = sub_ast.getExtraU32(off + 2);
    var args: std.ArrayListUnmanaged(ExprIndex) = .empty;
    defer args.deinit(ctx.a);
    var arg_names: std.ArrayListUnmanaged(InternId) = .empty;
    defer arg_names.deinit(ctx.a);
    const arg_nodes_start: ExtraIndex = off + 3;
    const arg_names_start: ExtraIndex = arg_nodes_start + argc;
    var i: u32 = 0;
    while (i < argc) : (i += 1) {
        const arg_node_index: NodeIndex = @fromBackingInt(@intCast(sub_ast.getExtraU32(arg_nodes_start + i)));
        const raw_name: InternId = @fromBackingInt(@intCast(sub_ast.getExtraU32(arg_names_start + i)));
        const arg_node = sub_ast.getNode(arg_node_index);
        if (arg_node.tag == .expr_splat) {
            const inner_node: NodeIndex = @fromBackingInt(@intCast(arg_node.payload));
            sub_ctx.slash_bound = sub_ast.getNode(inner_node).tag == .expr_slash_expr;
            defer sub_ctx.slash_bound = false;
            try args.append(ctx.a, try resolveExprMaybeStaticLiteral(&sub_ast, &sub_ctx, inner_node));
            try arg_names.append(ctx.a, call_arg_splat_sentinel);
            continue;
        }
        // A mixin binds its arguments to its parameters.
        sub_ctx.slash_bound = arg_node.tag == .expr_slash_expr;
        defer sub_ctx.slash_bound = false;
        try args.append(ctx.a, try resolveExprMaybeStaticLiteral(&sub_ast, &sub_ctx, arg_node_index));
        try arg_names.append(ctx.a, raw_name);
    }

    return .{
        .arg_start = try appendCallArgsWithNames(ctx.prog, ctx.a, args.items, arg_names.items),
        .arg_count = @intCast(args.items.len),
    };
}

fn resolveIncludeStmt(ctx: *Ctx, n: AstNode, span: Span) ResolveError!StmtIndex {
    const off: ExtraIndex = n.payload;
    const name_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const namespace_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off + 1)));
    const args_extra = ctx.ast.getExtraU32(off + 2);
    const using_extra = ctx.ast.getExtraU32(off + 3);
    const body_extra = ctx.ast.getExtraU32(off + 4);

    const raw_name_slice = ctx.pool.get(name_id);
    const unescaped_name = try css_utils.unescapeSassIdentifier(ctx.a, raw_name_slice);
    defer if (unescaped_name.ptr != raw_name_slice.ptr) ctx.a.free(unescaped_name);
    const name_slice = unescaped_name;
    if (isDoubleDashIdentifier(name_slice)) {
        // `ns.--a` is a private member.
        // One no mixin is named (`__a` is) is undefined.
        error_format.setContextMessage(if (namespace_id != .none)
            "Private members can't be accessed from outside their modules."
        else if (lookupIdentifierIdInsensitive(&ctx.prog.mixin_names, name_slice) != null)
            "Sass @mixin names beginning with -- are forbidden for forward-compatibility with plain CSS mixins."
        else
            "Undefined mixin.");
        return error.SassError;
    }
    var callee_module = local_module_id_sentinel;
    // SAFETY: initialized before first read in this scope.
    var mid: MixinId = undefined;
    var declared: ?DeclaredCallable = null;
    if (namespace_id != .none) {
        const ns = ctx.pool.get(namespace_id);
        const binding = lookupUseBindingInContext(ctx, ns) orelse {
            // A private member is reported as such first.
            if (name_slice.len > 0 and (name_slice[0] == '-' or name_slice[0] == '_')) {
                error_format.setContextMessage(private_member_message);
            } else setNoNamespaceMessage(ns);
            return error.UnknownMixin;
        };
        switch (binding) {
            .builtin_module => |mod_name| {
                const bid = builtin_mod.resolveMixin(mod_name, name_slice) orelse return error.UnknownMixin;
                mid = builtinMixinIdToSentinel(ctx, bid) orelse return error.UnknownMixin;
                callee_module = local_module_id_sentinel;
            },
            .user_module => |mod_id| {
                const user_mixin_cache_key = packUserFunctionLookupCacheKey(mod_id, name_id);
                if (ctx.user_mixin_lookup_cache.get(user_mixin_cache_key)) |target| {
                    mid = @intCast(target.id);
                    callee_module = target.module_id;
                } else {
                    const ldr = try requireModuleLoader(ctx);
                    const ex = try requireModuleExports(ldr, mod_id);
                    if (lookupVoidFlagInsensitive(&ex.ambiguous_mixins, name_slice)) return error.SassError;
                    if (lookupIdentifierIdInsensitive(&ex.builtin_mixins, name_slice)) |bid| {
                        mid = builtinMixinIdToSentinel(ctx, bid) orelse return error.UnknownMixin;
                        callee_module = local_module_id_sentinel;
                        try ctx.user_mixin_lookup_cache.put(ctx.a, user_mixin_cache_key, .{
                            .module_id = callee_module,
                            .id = mid,
                        });
                    } else {
                        const target = lookupExportsMixinTarget(ex, name_slice) orelse return error.UnknownMixin;
                        try ctx.user_mixin_lookup_cache.put(ctx.a, user_mixin_cache_key, target);
                        mid = @intCast(target.id);
                        callee_module = target.module_id;
                    }
                }
            },
        }
    } else {
        // Code runs in order: until a declaration runs, the include is of
        // whatever else has that name, or fails.
        declared = try declaredCallable(ctx, .mixin, name_slice);
        if (declared) |target| {
            mid = target.id;
            callee_module = local_module_id_sentinel;
        } else if (lookupVoidFlagInsensitive(&ctx.ambiguous_star_mixins, name_slice)) {
            error_format.setContextMessage(ambiguous_star_mixin_message);
            return error.SassError;
        } else if (ctx.lookupStarMixin(name_slice)) |target| {
            mid = @intCast(target.id);
            callee_module = target.module_id;
        } else if (builtin_mod.resolveLegacyGlobalMixin(name_slice)) |bid| {
            mid = builtinMixinIdToSentinel(ctx, bid) orelse return error.UnknownMixin;
            callee_module = local_module_id_sentinel;
        } else if (ctx.in_callable or ctx.flow_control_depth > 0 or lookupIdentifierIdInsensitive(&ctx.prog.mixin_names, name_slice) != null) {
            // An error if it runs before a declaration, or if it runs: it
            // may be in a branch that does not.
            mid = data_mod.no_callable_id;
            callee_module = local_module_id_sentinel;
        } else {
            return error.UnknownMixin;
        }
    }

    var arg_start: u32 = 0;
    var arg_count: u32 = 0;
    if (args_extra != std.math.maxInt(u32)) {
        const inner = findIncludeArgsInnerSpan(ctx.ast.source, n.span_start, n.span_end) orelse return error.SassError;
        if (inner.end <= inner.start) {
            arg_count = 0;
        } else {
            const inner_src = ctx.ast.source[inner.start..inner.end];
            const resolved_args = try resolveIncludeArgsFromSource(ctx, inner_src);
            arg_start = resolved_args.arg_start;
            arg_count = resolved_args.arg_count;
        }
    }

    const content_block = resolveContentBlock(ctx, using_extra, body_extra) catch |err| {
        if (err == error.OutOfMemory) return err;
        // The arguments are bound before the content block can run.
        if (staticMissingMixinArgument(ctx, mid, callee_module, arg_start, arg_count)) |param| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Missing argument ${s}.", .{ctx.pool.get(param)}) catch "Missing argument.";
            error_format.setContextMessage(msg);
            error_format.recordErrorSpan(span.start, span.end, 0);
            return error.SassError;
        }
        return err;
    };

    const stmt = if (mid == data_mod.no_callable_id)
        try appendUndefinedMixinStmt(ctx, span)
    else
        try appendIncludeStmt(ctx, callee_module, mid, name_id, arg_start, arg_count, content_block, span);
    if (namespace_id == .none) try noteLateLookup(ctx, .{
        .key = .{ .kind = .mixin, .name = .none },
        .use = .call,
        .node = stmt,
        .name_id = name_id,
        .arg_start = arg_start,
        .arg_count = arg_count,
        .content_block = content_block,
        .level = if (declared) |target| target.level else 0,
    }, name_slice);
    return stmt;
}

/// `Undefined mixin.` when the include runs: it may be in a branch that
/// does not.
fn appendUndefinedMixinStmt(ctx: *Ctx, span: Span) ResolveError!StmtIndex {
    // The official CLI marks the spaces after the include as well.
    var err_span = span;
    while (err_span.end < ctx.ast.source.len and (ctx.ast.source[err_span.end] == ' ' or ctx.ast.source[err_span.end] == '\t')) err_span.end += 1;
    // ... or its content block.
    if (err_span.end < ctx.ast.source.len and ctx.ast.source[err_span.end] == '{') {
        if (findMatchingParenSimpleBrace(ctx.ast.source, err_span.end)) |close| err_span.end = @intCast(close + 1);
    }
    return module_stmt.appendStaticError(ctx, "Undefined mixin.", err_span);
}

fn findMatchingParenSimpleBrace(src: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

fn appendIncludeStmt(ctx: *Ctx, callee_module: u32, mid: MixinId, name_id: InternId, arg_start: u32, arg_count: u32, content_block: anytype, span: Span) ResolveError!StmtIndex {
    const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
    const iidx: u32 = @intCast(ctx.prog.include_stmts.items.len);
    try ctx.prog.include_stmts.append(ctx.a, .{
        .callee_module = callee_module,
        .mixin_id = mid,
        .callee_name = name_id,
        .capture_callers_locals = callee_module == local_module_id_sentinel and mixinCapturesCallersLocalsById(ctx, mid),
        .arg_start = arg_start,
        .arg_count = arg_count,
        .content_block = content_block,
    });
    try ctx.prog.stmts.append(ctx.a, .{
        .kind = .include,
        .payload = iidx,
        .span = span,
        .origin_id = ctx.currentOrigin(),
    });
    return idx;
}

/// The first required parameter of a resolved local mixin that positional
/// arguments leave unbound, if the call passes nothing else.
fn staticMissingMixinArgument(ctx: *Ctx, mid: MixinId, callee_module: anytype, arg_start: u32, arg_count: u32) ?InternId {
    if (callee_module != local_module_id_sentinel) return null;
    const idx: usize = @intCast(mid);
    if (idx >= ctx.prog.mixins.items.len) return null;
    const mixin = ctx.prog.mixins.items[idx];
    if (mixin.name == .none) return null;
    var i: u32 = 0;
    while (i < arg_count) : (i += 1) {
        const at: usize = arg_start + i;
        if (at >= ctx.prog.call_arg_names.items.len) return null;
        if (ctx.prog.call_arg_names.items[at] != .none) return null;
    }
    const required_len = mixin.param_names.len - @intFromBool(mixin.has_rest);
    var p: usize = arg_count;
    while (p < required_len) : (p += 1) {
        if (!mixinParamHasDefault(ctx, @intCast(idx), @intCast(p))) return mixin.param_names[p];
    }
    return null;
}

/// Whether the mixin declares a default for the parameter: defaults are
/// resolved later, and one that fails stays unresolved.
fn mixinParamHasDefault(ctx: *Ctx, mixin_id: u32, param_index: u32) bool {
    if (mixin_id < ctx.prog.mixins.items.len) {
        const declared = ctx.prog.mixins.items[mixin_id].defaults;
        if (param_index < declared.len and declared[param_index] != null) return true;
    }
    for (ctx.pending_callable_defaults.items) |pending| {
        if (pending.kind == .mixin and pending.callable_id == mixin_id and pending.param_index == param_index) return true;
    }
    return false;
}

fn findIncludeArgsInnerSpan(source: []const u8, span_start: u32, span_end: u32) ?struct { start: u32, end: u32 } {
    var p: usize = @intCast(span_start);
    const end_limit: usize = @min(source.len, @as(usize, @intCast(span_end)));
    while (p < end_limit and std.ascii.isWhitespace(source[p])) : (p += 1) {}
    if (p >= end_limit) return null;
    if (source[p] == '+') {
        p += 1;
    } else {
        if (p + "@include".len > end_limit) return null;
        if (!std.mem.startsWith(u8, source[p..end_limit], "@include")) return null;
        p += "@include".len;
    }
    while (p < end_limit and std.ascii.isWhitespace(source[p])) : (p += 1) {}
    while (p < end_limit) {
        const c = source[p];
        if (c == '\\' and p + 1 < end_limit) {
            p += 2;
            continue;
        }
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            p += 1;
            continue;
        }
        break;
    }
    if (p < end_limit and source[p] == '.') {
        p += 1;
        while (p < end_limit) {
            const c = source[p];
            if (c == '\\' and p + 1 < end_limit) {
                p += 2;
                continue;
            }
            if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
                p += 1;
                continue;
            }
            break;
        }
    }
    while (p < end_limit and std.ascii.isWhitespace(source[p])) : (p += 1) {}
    if (p >= end_limit or source[p] != '(') return null;
    const inner_start: u32 = @intCast(p + 1);
    var depth: u32 = 1;
    p += 1;
    while (p < end_limit) : (p += 1) {
        switch (source[p]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) {
                    return .{ .start = inner_start, .end = @intCast(p) };
                }
            },
            '"', '\'' => {
                const quote = source[p];
                p += 1;
                while (p < end_limit) : (p += 1) {
                    if (source[p] == '\\' and p + 1 < end_limit) {
                        p += 1;
                    } else if (source[p] == quote) {
                        break;
                    }
                }
            },
            else => {},
        }
    }
    return null;
}

/// Push callable scope and declare parameters in-order.
/// Default expr is resolved in the 2nd pass after module resolution is completed, so only the AST node reference is retained here.
/// In place of a default that does not resolve: it fails when it is used.
fn failedDefault(ctx: *Ctx, err: ResolveError, span: Span) ResolveError!ExprIndex {
    switch (err) {
        error.SassError, error.UnknownVar => {},
        else => return err,
    }
    if (isParseTimeError()) return err;
    const message = error_format.currentContextMessage() orelse if (err == error.UnknownVar) "Undefined variable." else return err;
    const failed = try appendRuntimeErrorExpr(ctx, message, span);
    error_format.clearErrorContext();
    return failed;
}

fn resolveCallableParams(
    ctx: *Ctx,
    params_extra: ExtraIndex,
    out_names: *std.ArrayListUnmanaged(InternId),
    out_slots: *std.ArrayListUnmanaged(SlotId),
    out_defaults: *std.ArrayListUnmanaged(?ExprIndex),
    out_default_nodes: *std.ArrayListUnmanaged(?NodeIndex),
    out_has_rest: *bool,
) !void {
    const ast = ctx.ast;
    const count = ast.getExtraU32(params_extra);
    const has_splat = ast.getExtraU32(params_extra + 1);
    out_has_rest.* = has_splat != 0;
    var q: ExtraIndex = params_extra + 2;

    const had_outer_scope = ctx.scopes.items.len > 0 or ctx.nested_stmt_depth > 0;
    try ctx.pushCallableScope(ctx.a);
    errdefer ctx.popScope(ctx.a);
    // Callable locals must not alias global slot indices (0..next_global_slot),
    // If there is an outer scope capture, maintain that slot bandwidth.
    if (had_outer_scope) {
        if (ctx.next_local_slot < ctx.prog.next_global_slot) {
            ctx.next_local_slot = ctx.prog.next_global_slot;
        }
    } else {
        ctx.next_local_slot = ctx.prog.next_global_slot;
    }

    // The parameters are next to each other: a default may declare a slot.
    const first_name = out_names.items.len;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const raw_name_id: InternId = @fromBackingInt(@intCast(ast.getExtraU32(q + 2 * i)));
        const name_id = try internIdentifierDashCanonical(ctx.pool, ctx.a, raw_name_id);
        try out_names.append(ctx.a, name_id);
        try out_slots.append(ctx.a, try ctx.declareLocal(name_id));
    }
    // One is in scope of the defaults after it.
    ctx.currentScope().clearRetainingCapacity();

    i = 0;
    while (i < count) : (i += 1) {
        q += 1;
        const def_or_max = ast.getExtraU32(q);
        q += 1;
        const name_id = out_names.items[first_name + i];
        const slot = out_slots.items[first_name + i];
        const is_rest_param = has_splat != 0 and i + 1 == count;
        if (is_rest_param or def_or_max == std.math.maxInt(u32)) {
            try out_defaults.append(ctx.a, null);
            try out_default_nodes.append(ctx.a, null);
        } else {
            const default_node: NodeIndex = @fromBackingInt(@intCast(def_or_max));
            if (had_outer_scope) {
                // What the rule the callable is declared in declares is
                // only in scope here; the default is resolved now, with
                // the parameters before it.
                const saved_in_callable = ctx.in_callable;
                const saved_resolving_default = ctx.resolving_callable_default;
                ctx.in_callable = true;
                ctx.resolving_callable_default = true;
                defer {
                    ctx.in_callable = saved_in_callable;
                    ctx.resolving_callable_default = saved_resolving_default;
                }
                const default = resolveExpr(ast, ctx, default_node) catch |err| failed: {
                    const n = ast.getNode(default_node);
                    break :failed try failedDefault(ctx, err, .{ .start = n.span_start, .end = n.span_end });
                };
                try out_defaults.append(ctx.a, default);
                try out_default_nodes.append(ctx.a, null);
            } else {
                try out_defaults.append(ctx.a, null);
                try out_default_nodes.append(ctx.a, default_node);
            }
        }
        try ctx.currentScope().put(ctx.a, ctx.pool.get(name_id), slot);
    }
}

fn dupExprNodeTextTrimmed(ctx: *Ctx, node_idx: NodeIndex) ![]const u8 {
    const n = ctx.ast.getNode(node_idx);
    const start: usize = @min(ctx.ast.source.len, @as(usize, n.span_start));
    const end: usize = @min(ctx.ast.source.len, @as(usize, n.span_end));
    if (end <= start) return try ctx.a.dupe(u8, "");
    const trimmed = std.mem.trim(u8, ctx.ast.source[start..end], " \t\r\n");
    return try ctx.a.dupe(u8, trimmed);
}

fn queueCallableDefaultNodes(
    ctx: *Ctx,
    kind: PendingCallableDefaultKind,
    callable_id: u32,
    global_count: u32,
    default_nodes: []const ?NodeIndex,
) !void {
    var captured_use_bindings: ?[]const PendingUseBinding = null;
    for (default_nodes, 0..) |maybe_node, i| {
        const node = maybe_node orelse continue;
        const text = try dupExprNodeTextTrimmed(ctx, node);
        const node_start = ctx.ast.getNode(node).span_start;
        const leading = if (node_start < ctx.ast.source.len)
            (std.mem.indexOfNone(u8, ctx.ast.source[node_start..], " \t\r\n") orelse 0)
        else
            0;
        const use_bindings = captured_use_bindings orelse blk: {
            const snap = try snapshotStringMap(UseBinding, ctx.a, &ctx.prog.use_map);
            captured_use_bindings = snap;
            break :blk snap;
        };
        try ctx.pending_callable_defaults.append(ctx.a, .{
            .kind = kind,
            .callable_id = callable_id,
            .param_index = @intCast(i),
            .expr_text = text,
            .expr_offset = @intCast(@as(i64, node_start) + @as(i64, @intCast(leading)) + ctx.sub_source_delta),
            .use_bindings = use_bindings,
            .global_count = global_count,
        });
    }
}

fn resolveDeferredCallableDefaultExpr(
    ctx: *Ctx,
    expr_text: []const u8,
    expr_offset: u32,
    use_bindings: []const PendingUseBinding,
    param_names: []const InternId,
    param_slots: []const SlotId,
    param_index: u32,
) ResolveError!ExprIndex {
    try ctx.pushTransientExprScope(ctx.a);
    defer ctx.popTransientExprScope(ctx.a);

    const names_len = @min(param_names.len, param_slots.len);
    const visible_count: usize = @min(@as(usize, @intCast(param_index)), names_len);
    var i: usize = 0;
    while (i < visible_count) : (i += 1) {
        const name = ctx.pool.get(param_names[i]);
        try ctx.currentScope().put(ctx.a, name, param_slots[i]);
    }

    // Since callable default is a prerequisite for call-time evaluation, here we use it as callable context.
    // Resolve (unresolved global references pre-reserve slot and evaluate later).
    const saved_in_callable = ctx.in_callable;
    ctx.in_callable = true;
    defer ctx.in_callable = saved_in_callable;

    // Suppress static materialization of cross-module var refs so
    // map/list-valued defaults (e.g. `$max-widths: $container-max-widths`)
    // stay as cross_var_ref and the compiler can encode them as
    // ParamDefault.cross_slot (evaluated at call time from module globals).
    const saved_resolving_default = ctx.resolving_callable_default;
    ctx.resolving_callable_default = true;
    defer ctx.resolving_callable_default = saved_resolving_default;

    const saved_use_bindings = ctx.deferred_callable_default_use_bindings;
    ctx.deferred_callable_default_use_bindings = use_bindings;
    defer ctx.deferred_callable_default_use_bindings = saved_use_bindings;

    return try parseSubExprAt(ctx, expr_text, .{
        .start = expr_offset,
        .end = expr_offset + @as(u32, @intCast(expr_text.len)),
    }, expr_offset);
}

fn resolvePendingCallableDefaults(ctx: *Ctx) ResolveError!void {
    defer ctx.callable_default_global_count = null;
    for (ctx.pending_callable_defaults.items) |pending| {
        ctx.callable_default_global_count = pending.global_count;
        const param_idx: usize = @intCast(pending.param_index);
        const span: Span = .{ .start = pending.expr_offset, .end = pending.expr_offset + @as(u32, @intCast(pending.expr_text.len)) };
        switch (pending.kind) {
            .mixin => {
                if (pending.callable_id >= ctx.prog.mixins.items.len) return error.Unsupported;
                var mixin = &ctx.prog.mixins.items[pending.callable_id];
                if (param_idx >= mixin.defaults.len) return error.Unsupported;
                const de = resolveDeferredCallableDefaultExpr(
                    ctx,
                    pending.expr_text,
                    pending.expr_offset,
                    pending.use_bindings,
                    mixin.param_names,
                    mixin.param_slots,
                    pending.param_index,
                ) catch |err| try failedDefault(ctx, err, span);
                mixin.defaults[param_idx] = de;
            },
            .function => {
                if (pending.callable_id >= ctx.prog.functions.items.len) return error.Unsupported;
                var func = &ctx.prog.functions.items[pending.callable_id];
                if (param_idx >= func.defaults.len) return error.Unsupported;
                const de = resolveDeferredCallableDefaultExpr(
                    ctx,
                    pending.expr_text,
                    pending.expr_offset,
                    pending.use_bindings,
                    func.param_names,
                    func.param_slots,
                    pending.param_index,
                ) catch |err| try failedDefault(ctx, err, span);
                func.defaults[param_idx] = de;
            },
        }
    }
}

fn finalizeResolvedMixins(ctx: *Ctx) ResolveError!void {
    try ensureMixinsLen(ctx, ctx.next_mixin_id);
    var unresolved_names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer unresolved_names.deinit(ctx.a);

    var it = ctx.prog.mixin_names.iterator();
    while (it.next()) |entry| {
        const id: usize = @intCast(entry.value_ptr.*);
        if (id >= ctx.prog.mixins.items.len) return error.Unsupported;
        if (ctx.prog.mixins.items[id].name == .none) {
            try unresolved_names.append(ctx.a, entry.key_ptr.*);
        }
    }
    for (unresolved_names.items) |name| {
        //Normally finalize is called at the outermost (no scope), so record is no-op. Pass to maintain invariant.
        try ctx.recordMapMut(ctx.a, .prog_mixin_names, name);
        _ = ctx.prog.mixin_names.remove(name);
    }
}

fn widenCallableLocalCounts(ctx: *Ctx) void {
    const global_slots = ctx.prog.next_global_slot;
    for (ctx.prog.mixins.items) |*m| {
        if (m.local_count < global_slots) m.local_count = global_slots;
    }
    for (ctx.prog.functions.items) |*f| {
        if (f.local_count < global_slots) f.local_count = global_slots;
    }
    for (ctx.prog.content_blocks.items) |*c| {
        if (c.local_count < global_slots) c.local_count = global_slots;
    }
}

fn ensureMixinsLen(ctx: *Ctx, need_len: usize) !void {
    while (ctx.prog.mixins.items.len < need_len) {
        const next_id: MixinId = @intCast(ctx.prog.mixins.items.len);
        try ctx.prog.mixins.append(ctx.a, .{
            .id = next_id,
            .name = .none,
            .param_names = &.{},
            .param_slots = &.{},
            .defaults = &.{},
            .has_rest = false,
            .global_slot_base = 0,
            .local_count = 0,
            .body_roots = &.{},
            .accepts_content = false,
            .captures_callers_locals = false,
        });
    }
}

fn ensureFunctionsLen(ctx: *Ctx, need_len: usize) !void {
    while (ctx.prog.functions.items.len < need_len) {
        const next_id: FunctionId = @intCast(ctx.prog.functions.items.len);
        try ctx.prog.functions.append(ctx.a, .{
            .id = next_id,
            .name = .none,
            .param_names = &.{},
            .param_slots = &.{},
            .defaults = &.{},
            .has_rest = false,
            .global_slot_base = 0,
            .local_count = 0,
            .body_roots = &.{},
            .captures_callers_locals = false,
        });
    }
}

const not_allowed_here_message = "This at-rule is not allowed here.";

/// The official CLI's error for a mixin or function declared where it may
/// not be: in a function, in a mixin, or in a control directive.
fn misplacedCallableDecl(ctx: *const Ctx, span: Span, comptime plural: []const u8, comptime kind: []const u8) ResolveError {
    // A content block is as the body of a mixin.
    const context: CallableDeclContext = if (ctx.inContentBlock()) .mixin else ctx.callable_decl_context;
    const msg = switch (context) {
        .function => not_allowed_here_message,
        .mixin => "Mixins may not contain " ++ kind ++ " declarations.",
        else => if (ctx.in_callable) not_allowed_here_message else plural ++ " may not be declared in control directives.",
    };
    // The error is at the rule's name and parameters, with the whitespace
    // after a name that has none; a rule not allowed at all, with the
    // whitespace after its parameters too.
    const source = ctx.ast.source;
    var end: usize = callableDeclSpan(source, span).end;
    if (end > 0 and end <= source.len and (source[end - 1] != ')' or msg.ptr == not_allowed_here_message.ptr)) {
        while (end < source.len and std.ascii.isWhitespace(source[end])) end += 1;
    }
    if (end > span.start and end <= span.end) error_format.recordErrorSpan(span.start, @intCast(end), 0);
    error_format.setContextMessage(msg);
    return error.Unsupported;
}

/// A callable's name and parameter list in its declaration, which errors
/// about its arguments show.
fn callableDeclSpan(source: []const u8, span: Span) Span {
    var i: usize = span.start;
    if (i >= source.len) return span;
    if (source[i] == '@') {
        i += 1;
        while (i < source.len and std.ascii.isAlphabetic(source[i])) i += 1;
    } else if (source[i] == '=') {
        i += 1;
    }
    while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
    const name_start = i;
    while (i < source.len) {
        const c = source[i];
        if (c == '\\' and i + 1 < source.len) {
            i += 2;
        } else if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80) {
            i += 1;
        } else break;
    }
    var end = i;
    var j = i;
    while (j < source.len and std.ascii.isWhitespace(source[j])) j += 1;
    if (j < source.len and source[j] == '(') {
        var depth: u32 = 0;
        while (j < source.len) : (j += 1) {
            if (source[j] == '(') depth += 1 else if (source[j] == ')') {
                depth -= 1;
                if (depth == 0) {
                    end = j + 1;
                    break;
                }
            }
        }
    }
    return .{ .start = @intCast(name_start), .end = @intCast(end) };
}

/// The spelling `name` has in the map already, with `-` or `_`, or `name`.
fn callableMapKey(map: *const std.StringHashMapUnmanaged(u32), name: []const u8) []const u8 {
    if (map.contains(name) or lookupIdentifierIdInsensitive(map, name) == null) return name;
    return lookupIdentifierIdKeyInsensitive(map, name) orelse name;
}

fn resolveMixinDecl(ctx: *Ctx, n: AstNode, span: Span) !StmtIndex {
    if (ctx.flow_control_depth > 0 or ctx.in_callable or ctx.inContentBlock()) return misplacedCallableDecl(ctx, span, "Mixins", "mixin");
    const off: ExtraIndex = n.payload;
    const name_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const params_ex = ctx.ast.getExtraU32(off + 1);
    const body_ex = ctx.ast.getExtraU32(off + 2);

    const raw_name = ctx.pool.get(name_id);
    const unescaped_name = try css_utils.unescapeSassIdentifier(ctx.a, raw_name);
    defer if (unescaped_name.ptr != raw_name.ptr) ctx.a.free(unescaped_name);
    if (isDoubleDashIdentifier(unescaped_name)) {
        error_format.setContextMessage("Sass @mixin names beginning with -- are forbidden for forward-compatibility with plain CSS mixins.");
        return error.SassError;
    }
    const name_str = unescaped_name;
    ctx.markScopeRestoreDirty();
    // Record prev state just before mutation (was_present + old value or absent).
    const map_key = callableMapKey(&ctx.prog.mixin_names, name_str);
    try ctx.recordMapMut(ctx.a, .seen_mixin_decls, map_key);
    const seen_gop = try ctx.seen_mixin_decls.getOrPut(ctx.a, map_key);
    if (!seen_gop.found_existing) seen_gop.key_ptr.* = try ctx.a.dupe(u8, map_key);
    try ctx.recordMapMut(ctx.a, .prog_mixin_names, map_key);
    const map_gop = try ctx.prog.mixin_names.getOrPut(ctx.a, map_key);
    if (!map_gop.found_existing) map_gop.key_ptr.* = try ctx.a.dupe(u8, map_key);
    // The first in the global scope has the id its name was given ahead.
    if (!map_gop.found_existing or seen_gop.found_existing or ctx.scopes.items.len != 0) {
        map_gop.value_ptr.* = ctx.next_mixin_id;
        ctx.next_mixin_id += 1;
    }
    const mid: MixinId = map_gop.value_ptr.*;
    const global_count: u32 = @intCast(ctx.prog.global_callables.items.len);
    const declared_slot = try declareCallable(ctx, .mixin, name_str, mid);
    const saved_next_local_slot = ctx.next_local_slot;
    defer ctx.next_local_slot = saved_next_local_slot;

    var param_names: std.ArrayListUnmanaged(InternId) = .empty;
    defer param_names.deinit(ctx.a);
    var param_slots: std.ArrayListUnmanaged(SlotId) = .empty;
    defer param_slots.deinit(ctx.a);
    var defaults: std.ArrayListUnmanaged(?ExprIndex) = .empty;
    defer defaults.deinit(ctx.a);
    var default_nodes: std.ArrayListUnmanaged(?NodeIndex) = .empty;
    defer default_nodes.deinit(ctx.a);
    var has_rest = false;
    const had_outer_scope = ctx.scopes.items.len > 0 or ctx.nested_stmt_depth > 0;
    // The locals of the style rule a mixin is declared in are in the band
    // it sees of its caller's frame.
    const global_slot_base = if (had_outer_scope and !ctx.in_callable)
        @max(ctx.prog.next_global_slot, saved_next_local_slot)
    else
        ctx.prog.next_global_slot;

    const saved_in_callable = ctx.in_callable;
    const saved_callable_decl_context = ctx.callable_decl_context;
    const saved_mixin_accepts_content = ctx.mixin_accepts_content;
    ctx.mixin_accepts_content = false;
    ctx.mixin_global_slot_base = global_slot_base;
    defer ctx.mixin_global_slot_base = 0;
    if (params_ex != std.math.maxInt(u32)) {
        try resolveCallableParams(ctx, params_ex, &param_names, &param_slots, &defaults, &default_nodes, &has_rest);
    } else {
        try ctx.pushCallableScope(ctx.a);
        if (had_outer_scope) {
            if (ctx.next_local_slot < ctx.prog.next_global_slot) {
                ctx.next_local_slot = ctx.prog.next_global_slot;
            }
        } else {
            ctx.next_local_slot = ctx.prog.next_global_slot;
        }
    }
    var scope_open = true;
    errdefer if (scope_open) ctx.popScope(ctx.a);
    ctx.in_callable = true;
    ctx.callable_decl_context = .mixin;
    defer {
        ctx.in_callable = saved_in_callable;
        ctx.callable_decl_context = saved_callable_decl_context;
        ctx.mixin_accepts_content = saved_mixin_accepts_content;
    }
    const raw_body = readChildList(ctx.ast, body_ex);
    const roots_buf = try ctx.prog.arena.allocator().alloc(StmtIndex, raw_body.len);
    for (raw_body, 0..) |u, i| {
        roots_buf[i] = try resolveStmt(ctx, @fromBackingInt(@intCast(u)));
    }
    const local_count = ctx.next_local_slot;
    ctx.popScope(ctx.a);
    scope_open = false;

    const pn = try ctx.prog.arena.allocator().dupe(InternId, param_names.items);
    const ps = try ctx.prog.arena.allocator().dupe(SlotId, param_slots.items);
    const ds = try ctx.prog.arena.allocator().dupe(?ExprIndex, defaults.items);

    const resolved: ResolvedMixin = .{
        .id = mid,
        .name = name_id,
        .param_names = pn,
        .param_slots = ps,
        .defaults = ds,
        .has_rest = has_rest,
        .global_slot_base = global_slot_base,
        .local_count = local_count,
        .body_roots = roots_buf,
        .accepts_content = ctx.mixin_accepts_content,
        .captures_callers_locals = had_outer_scope,
        .decl_start = callableDeclSpan(ctx.ast.source, span).start,
        .decl_end = callableDeclSpan(ctx.ast.source, span).end,
    };
    try ensureMixinsLen(ctx, @as(usize, @intCast(mid)) + 1);
    ctx.prog.mixins.items[mid] = resolved;
    reserveGlobalSlotPrefix(ctx, local_count);
    try queueCallableDefaultNodes(ctx, .mixin, mid, global_count, default_nodes.items);
    return try appendCallableDeclaredStmt(ctx, .mixin, local_module_id_sentinel, mid, name_id, declared_slot, span);
}

fn resolveFunctionDecl(ctx: *Ctx, n: AstNode, span: Span) !StmtIndex {
    if (ctx.flow_control_depth > 0 or ctx.in_callable or ctx.inContentBlock()) return misplacedCallableDecl(ctx, span, "Functions", "function");
    const off: ExtraIndex = n.payload;
    const name_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const params_ex = ctx.ast.getExtraU32(off + 1);
    const body_ex = ctx.ast.getExtraU32(off + 2);

    const raw_name = ctx.pool.get(name_id);
    const unescaped_name = try css_utils.unescapeSassIdentifier(ctx.a, raw_name);
    defer if (unescaped_name.ptr != raw_name.ptr) ctx.a.free(unescaped_name);
    if (isReservedFunctionName(unescaped_name)) {
        error_format.setContextMessage("Invalid function name.");
        const source = ctx.ast.source;
        if (span.end <= source.len and std.mem.startsWith(u8, source[span.start..span.end], "@function")) {
            var start: usize = span.start + "@function".len;
            while (start < span.end and std.ascii.isWhitespace(source[start])) start += 1;
            const end = std.mem.indexOfAnyPos(u8, source[0..span.end], start, "( \t\r\n/") orelse span.end;
            error_format.recordErrorSpan(@intCast(start), @intCast(end), 0);
        }
        return error.Unsupported;
    }
    const name_str = unescaped_name;
    ctx.markScopeRestoreDirty();
    const map_key = callableMapKey(&ctx.prog.function_names, name_str);
    try ctx.recordMapMut(ctx.a, .seen_function_decls, map_key);
    const seen_gop = try ctx.seen_function_decls.getOrPut(ctx.a, map_key);
    if (!seen_gop.found_existing) seen_gop.key_ptr.* = try ctx.a.dupe(u8, map_key);
    try ctx.recordMapMut(ctx.a, .prog_function_names, map_key);
    const map_gop = try ctx.prog.function_names.getOrPut(ctx.a, map_key);
    if (!map_gop.found_existing) map_gop.key_ptr.* = try ctx.a.dupe(u8, map_key);
    // The first in the global scope has the id its name was given ahead.
    if (!map_gop.found_existing or seen_gop.found_existing or ctx.scopes.items.len != 0) {
        map_gop.value_ptr.* = ctx.next_function_id;
        ctx.next_function_id += 1;
    }
    const fid: FunctionId = map_gop.value_ptr.*;
    const global_count: u32 = @intCast(ctx.prog.global_callables.items.len);
    const declared_slot = try declareCallable(ctx, .function, name_str, fid);
    const saved_next_local_slot = ctx.next_local_slot;
    defer ctx.next_local_slot = saved_next_local_slot;

    var param_names: std.ArrayListUnmanaged(InternId) = .empty;
    defer param_names.deinit(ctx.a);
    var param_slots: std.ArrayListUnmanaged(SlotId) = .empty;
    defer param_slots.deinit(ctx.a);
    var defaults: std.ArrayListUnmanaged(?ExprIndex) = .empty;
    defer defaults.deinit(ctx.a);
    var default_nodes: std.ArrayListUnmanaged(?NodeIndex) = .empty;
    defer default_nodes.deinit(ctx.a);
    var has_rest = false;
    const global_slot_base = ctx.prog.next_global_slot;
    const had_outer_scope = ctx.scopes.items.len > 0 or ctx.nested_stmt_depth > 0;

    try resolveCallableParams(ctx, params_ex, &param_names, &param_slots, &defaults, &default_nodes, &has_rest);
    var scope_open = true;
    errdefer if (scope_open) ctx.popScope(ctx.a);
    const saved_in_callable = ctx.in_callable;
    const saved_callable_decl_context = ctx.callable_decl_context;
    ctx.in_callable = true;
    ctx.callable_decl_context = .function;
    defer {
        ctx.in_callable = saved_in_callable;
        ctx.callable_decl_context = saved_callable_decl_context;
    }
    const raw_fn_body = readChildList(ctx.ast, body_ex);
    const fn_roots = try ctx.prog.arena.allocator().alloc(StmtIndex, raw_fn_body.len);
    for (raw_fn_body, 0..) |u, i| {
        fn_roots[i] = try resolveStmt(ctx, @fromBackingInt(@intCast(u)));
    }
    const local_count = ctx.next_local_slot;
    ctx.popScope(ctx.a);
    scope_open = false;

    const pn = try ctx.prog.arena.allocator().dupe(InternId, param_names.items);
    const ps = try ctx.prog.arena.allocator().dupe(SlotId, param_slots.items);
    const ds = try ctx.prog.arena.allocator().dupe(?ExprIndex, defaults.items);

    const resolved: ResolvedFunction = .{
        .id = fid,
        .name = name_id,
        .param_names = pn,
        .param_slots = ps,
        .defaults = ds,
        .has_rest = has_rest,
        .global_slot_base = global_slot_base,
        .local_count = local_count,
        .body_roots = fn_roots,
        .captures_callers_locals = had_outer_scope,
        .decl_start = callableDeclSpan(ctx.ast.source, span).start,
        .decl_end = callableDeclSpan(ctx.ast.source, span).end,
    };
    try ensureFunctionsLen(ctx, @as(usize, @intCast(fid)) + 1);
    ctx.prog.functions.items[fid] = resolved;
    reserveGlobalSlotPrefix(ctx, local_count);
    try queueCallableDefaultNodes(ctx, .function, fid, global_count, default_nodes.items);
    return try appendCallableDeclaredStmt(ctx, .function, local_module_id_sentinel, fid, name_id, declared_slot, span);
}

const ResolvedModuleTemp = struct {
    prog: ResolvedProgram,
    forward_rules: []const ForwardRuleResolved,
};

fn predeclareTopLevelCallables(ctx: *Ctx, raw_children: []const u32) !void {
    for (raw_children) |u| {
        const n = ctx.ast.getNode(@fromBackingInt(@intCast(u)));
        switch (n.tag) {
            // top-level `meta.variable-exists()`
            // before declaration must observe "not declared yet", even when module is configured via `with`.
            // Predeclare preempting the variable slot breaks this observation, so limit it to callable preregistration only.
            .stmt_variable_decl => {},
            .stmt_mixin_decl => {
                const name_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(n.payload)));
                const raw_name = ctx.pool.get(name_id);
                const unescaped_name = try css_utils.unescapeSassIdentifier(ctx.a, raw_name);
                const name = if (unescaped_name.ptr == raw_name.ptr)
                    try ctx.a.dupe(u8, unescaped_name)
                else
                    unescaped_name;
                var keep_name = false;
                defer if (!keep_name and name.ptr != raw_name.ptr) ctx.a.free(name);
                if (lookupIdentifierIdInsensitive(&ctx.prog.mixin_names, name)) |existing| {
                    if (existing >= ctx.next_mixin_id) ctx.next_mixin_id = existing + 1;
                } else {
                    const id: MixinId = ctx.next_mixin_id;
                    ctx.next_mixin_id += 1;
                    ctx.markScopeRestoreDirty();
                    try ctx.recordMapMut(ctx.a, .prog_mixin_names, name);
                    try ctx.prog.mixin_names.put(ctx.a, name, id);
                    keep_name = true;
                }
            },
            .stmt_function_decl => {
                const name_id: InternId = @fromBackingInt(@intCast(ctx.ast.getExtraU32(n.payload)));
                const raw_name = ctx.pool.get(name_id);
                const unescaped_name = try css_utils.unescapeSassIdentifier(ctx.a, raw_name);
                const name = if (unescaped_name.ptr == raw_name.ptr)
                    try ctx.a.dupe(u8, unescaped_name)
                else
                    unescaped_name;
                var keep_name = false;
                defer if (!keep_name and name.ptr != raw_name.ptr) ctx.a.free(name);
                if (lookupIdentifierIdInsensitive(&ctx.prog.function_names, name)) |existing| {
                    if (existing >= ctx.next_function_id) ctx.next_function_id = existing + 1;
                } else {
                    const id: FunctionId = ctx.next_function_id;
                    ctx.next_function_id += 1;
                    ctx.markScopeRestoreDirty();
                    try ctx.recordMapMut(ctx.a, .prog_function_names, name);
                    try ctx.prog.function_names.put(ctx.a, name, id);
                    keep_name = true;
                }
            },
            else => {},
        }
    }
}

fn importStmtIsCssOnly(ctx: *Ctx, n: AstNode) bool {
    if (n.tag != .stmt_import) return false;
    const off: ExtraIndex = n.payload;
    const url_node: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const cond_slot = ctx.ast.getExtraU32(off + 1);
    // A quoted URL with interpolation is loaded by its text as written.
    const url_static = astTextNodeStaticText(ctx.ast, ctx.pool, url_node) orelse blk: {
        const url_ast = ctx.ast.getNode(url_node);
        if (url_ast.span_start >= url_ast.span_end or url_ast.span_end > ctx.ast.source.len) return true;
        const text = ctx.ast.source[url_ast.span_start..url_ast.span_end];
        if (text[0] != '"' and text[0] != '\'') return true;
        break :blk text;
    };
    const url_raw = std.mem.trim(u8, url_static, " \t\n\r");
    const url_inner = stripOuterQuotes(url_raw);
    const has_conds = cond_slot != std.math.maxInt(u32);
    return isPlainCssStylesheetPath(ctx.module_path) or has_conds or isPlainCssImport(url_raw, url_inner);
}

fn appendResolvedRootStmt(
    ctx: *Ctx,
    out: *std.ArrayListUnmanaged(StmtIndex),
    node: NodeIndex,
) ResolveError!void {
    const n = ctx.ast.getNode(node);
    const at_top = ctx.scopes.items.len == 0 and ctx.nested_stmt_depth == 0 and ctx.import_star_vars.count() != 0;
    const span: Span = .{ .start = n.span_start, .end = n.span_end };
    if (at_top and n.tag != .stmt_variable_decl) try keepFlowAssignedIn(ctx, ctx.ast, node, span, .flow_control, out);
    const idx = try resolveStmt(ctx, node);
    copy: {
        if (!at_top or n.tag != .stmt_variable_decl) break :copy;
        const name = ctx.pool.get(@fromBackingInt(@intCast(ctx.ast.getExtraU32(n.payload))));
        const import_var = ctx.lookupImportStarVarPtr(name) orelse break :copy;
        const own = import_var.flow_slot orelse break :copy;
        if (ctx.ownGlobalOverImport(name) != null) break :copy;
        try out.append(ctx.a, idx);
        return copyImportedToOwn(ctx, name, import_var, own, span, out);
    }
    if (ctx.pending_extra_top.items.len > 0) {
        try out.ensureUnusedCapacity(ctx.a, ctx.pending_extra_top.items.len + 1);
        for (ctx.pending_extra_top.items) |ex| {
            out.appendAssumeCapacity(ex);
        }
        ctx.pending_extra_top.clearRetainingCapacity();
        out.appendAssumeCapacity(idx);
    } else {
        try out.append(ctx.a, idx);
    }
}

/// A function's body holds no style rule and no at-rule that writes CSS
/// or takes a block of a mixin. The error spans a style rule whole, and an
/// at-rule up to its block or its end.
fn checkFunctionBodyStmt(ctx: *Ctx, tag: ast_flat.AstTag, span: Span) ResolveError!void {
    const message = switch (tag) {
        .stmt_style_rule => "@function rules may not contain style rules.",
        .stmt_include_rule, .stmt_content, .stmt_extend, .stmt_at_root, .stmt_at_rule => not_allowed_here_message,
        else => return,
    };
    const source = ctx.ast.source;
    if (span.end > source.len or span.start >= span.end) {
        error_format.setContextMessage(message);
        return error.SassError;
    }
    // An interpolated name is reported as the at-rule is resolved.
    if (tag == .stmt_at_rule and span.start + 1 < source.len and source[span.start + 1] == '#') return;
    var end: usize = span.end;
    if (tag != .stmt_style_rule) {
        if (selector_helpers.selectorBlockStart(source, span.start, span.end)) |brace| {
            end = brace;
        } else {
            while (end > span.start and (std.ascii.isWhitespace(source[end - 1]) or source[end - 1] == ';')) end -= 1;
            // A block the span leaves out is still the end.
            var after = end;
            while (after < source.len and std.ascii.isWhitespace(source[after])) after += 1;
            if (after < source.len and source[after] == '{') end = after;
        }
    }
    error_format.recordErrorSpan(span.start, @intCast(end), 0);
    error_format.setContextMessage(message);
    return error.SassError;
}

/// An error Sass reports as it parses the file, before anything runs: one
/// of syntax, or of a rule where it may not be.
fn isParseTimeError() bool {
    const msg = error_format.currentContextMessage() orelse return false;
    return std.ascii.startsWithIgnoreCase(msg, "expected ") or
        std.mem.eql(u8, msg, not_allowed_here_message) or
        std.mem.eql(u8, msg, "@function rules may not contain declarations.") or
        std.mem.eql(u8, msg, "@function rules may not contain style rules.") or
        std.mem.eql(u8, msg, "Invalid function name.") or
        std.mem.startsWith(u8, msg, "Mixins may not contain ") or
        std.mem.endsWith(u8, msg, " may not be declared in control directives.");
}

/// Where the statement ends: the span of an `@include` has no content block.
fn stmtEnd(ast: *const ast_flat.Ast, n: AstNode) u32 {
    var last = n;
    while (last.tag == .stmt_include_rule) {
        const body_extra = ast.getExtraU32(last.payload + 4);
        if (body_extra == std.math.maxInt(u32)) break;
        const children = readChildList(ast, body_extra);
        if (children.len == 0) break;
        last = ast.getNode(@fromBackingInt(@intCast(children[children.len - 1])));
    }
    return last.span_end;
}

/// A rule that is where it may not be, whatever runs.
const MisplacedRule = struct {
    node: NodeIndex,
    start: u32,
    end: u32,
    /// The innermost one it is in.
    callable: CallableDeclContext,

    fn compareStart(start: u32, rule: MisplacedRule) std.math.Order {
        return std.math.order(start, rule.start);
    }
};

/// Those of the file being resolved, in order.
fn misplacedRules(ctx: *Ctx) error{OutOfMemory}![]const MisplacedRule {
    if (ctx.misplaced_rules) |rules| return rules;
    const Rule = struct {
        node: NodeIndex,
        start: u32,
        end: u32,

        fn before(_: void, a: @This(), b: @This()) bool {
            if (a.start != b.start) return a.start < b.start;
            if (a.end != b.end) return a.end > b.end;
            return @backingInt(a.node) < @backingInt(b.node);
        }
    };
    // A rule that others are in, with what the ones around it are.
    const Container = struct { start: u32, end: u32, callable: CallableDeclContext, in_control: bool };
    const ast = ctx.ast;
    var rules: std.ArrayListUnmanaged(Rule) = .empty;
    defer rules.deinit(ctx.a);
    for (ast.nodes.items(.tag), 0..) |tag, idx| switch (tag) {
        .stmt_mixin_decl, .stmt_function_decl, .stmt_include_rule, .stmt_if, .stmt_for, .stmt_each, .stmt_while, .stmt_style_rule, .stmt_content, .stmt_extend, .stmt_at_root, .stmt_at_rule, .stmt_declaration => {
            const node: NodeIndex = @fromBackingInt(@intCast(idx));
            const n = ast.getNode(node);
            try rules.append(ctx.a, .{ .node = node, .start = n.span_start, .end = stmtEnd(ast, n) });
        },
        else => {},
    };
    std.sort.pdq(Rule, rules.items, {}, Rule.before);
    var containers: std.ArrayListUnmanaged(Container) = .empty;
    defer containers.deinit(ctx.a);
    var out: std.ArrayListUnmanaged(MisplacedRule) = .empty;
    errdefer out.deinit(ctx.a);
    for (rules.items) |rule| {
        while (containers.getLastOrNull()) |last| {
            if (rule.end <= last.end and !(rule.start == last.start and rule.end == last.end)) break;
            _ = containers.pop();
        }
        const around = containers.getLastOrNull();
        const callable = if (around) |c| c.callable else .none;
        const in_control = if (around) |c| c.in_control else false;
        const tag = ast.getNode(rule.node).tag;
        switch (tag) {
            // A content block is as the body of a mixin.
            .stmt_mixin_decl, .stmt_function_decl, .stmt_include_rule => try containers.append(ctx.a, .{
                .start = rule.start,
                .end = rule.end,
                .callable = if (tag == .stmt_function_decl) .function else .mixin,
                .in_control = in_control,
            }),
            .stmt_if, .stmt_for, .stmt_each, .stmt_while => try containers.append(ctx.a, .{
                .start = rule.start,
                .end = rule.end,
                .callable = callable,
                .in_control = true,
            }),
            else => {},
        }
        const misplaced = switch (tag) {
            .stmt_mixin_decl, .stmt_function_decl => callable != .none or in_control,
            .stmt_if, .stmt_for, .stmt_each, .stmt_while => false,
            else => callable == .function,
        };
        if (misplaced) try out.append(ctx.a, .{ .node = rule.node, .start = rule.start, .end = ast.getNode(rule.node).span_end, .callable = callable });
    }
    const owned = try out.toOwnedSlice(ctx.a);
    ctx.misplaced_rules = owned;
    return owned;
}

/// The first rule from `start` to `end` that is where it may not be, which
/// Sass reports as it parses the file: a mixin or function declared in
/// another callable or a control directive, or what a function's body may
/// not hold. Its error is made current.
fn structuralParseTimeError(ctx: *Ctx, start: u32, end: u32) ?ResolveError {
    const rules = misplacedRules(ctx) catch return error.OutOfMemory;
    const first = std.sort.lowerBound(MisplacedRule, rules, start, MisplacedRule.compareStart);
    const rule = for (rules[first..]) |rule| {
        if (rule.start >= end) return null;
        if (rule.end <= end) break rule;
    } else return null;
    const n = ctx.ast.getNode(rule.node);
    const span: Span = .{ .start = n.span_start, .end = n.span_end };
    error_format.clearErrorContext();
    const saved_context = ctx.callable_decl_context;
    const saved_in_callable = ctx.in_callable;
    defer {
        ctx.callable_decl_context = saved_context;
        ctx.in_callable = saved_in_callable;
    }
    ctx.callable_decl_context = rule.callable;
    ctx.in_callable = rule.callable != .none;
    return switch (n.tag) {
        .stmt_mixin_decl => misplacedCallableDecl(ctx, span, "Mixins", "mixin"),
        .stmt_function_decl => misplacedCallableDecl(ctx, span, "Functions", "function"),
        .stmt_declaration => blk: {
            // Its span, as the resolver reports it.
            var scratch: std.ArrayListUnmanaged(StmtIndex) = .empty;
            defer scratch.deinit(ctx.a);
            _ = resolveStmt(ctx, rule.node) catch |err| break :blk err;
            break :blk error.SassError;
        },
        else => blk: {
            checkFunctionBodyStmt(ctx, n.tag, span) catch |err| break :blk err;
            break :blk null;
        },
    };
}

/// Reports a mixin or function declared in a branch that is not resolved,
/// as it never runs.
fn checkSkippedBranch(ctx: *Ctx, body_extra: u32) ResolveError!void {
    if (body_extra == std.math.maxInt(u32)) return;
    const children = readChildList(ctx.ast, body_extra);
    if (children.len == 0) return;
    const start = ctx.ast.getNode(@fromBackingInt(@intCast(children[0]))).span_start;
    const end = stmtEnd(ctx.ast, ctx.ast.getNode(@fromBackingInt(@intCast(children[children.len - 1]))));
    if (start > end or end > ctx.ast.source.len) return;
    const text = ctx.ast.source[start..end];
    // `=` declares a mixin in the indented syntax.
    if (std.mem.find(u8, text, "mixin") == null and std.mem.find(u8, text, "function") == null and
        !(std.mem.endsWith(u8, ctx.module_path, ".sass") and std.mem.findScalar(u8, text, '=') != null)) return;
    const saved_state = error_format.error_state;
    if (structuralParseTimeError(ctx, start, end)) |err| return err;
    error_format.error_state = saved_state;
}

/// The error of the first of `rest` that Sass would report as it parses
/// the file, with the error state left as that error's; null, with the
/// state as it was, when there is none. Rules that load other files are
/// passed over.
fn laterParseTimeError(ctx: *Ctx, rest: []const u32) ?ResolveError {
    if (rest.len == 0) return null;
    const saved_state = error_format.error_state;
    var scratch: std.ArrayListUnmanaged(StmtIndex) = .empty;
    defer scratch.deinit(ctx.a);
    for (rest) |raw| {
        const node: NodeIndex = @fromBackingInt(@intCast(raw));
        switch (ctx.ast.getNode(node).tag) {
            .stmt_import, .stmt_use, .stmt_forward => continue,
            else => {},
        }
        error_format.clearErrorContext();
        appendResolvedRootStmt(ctx, &scratch, node) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (isParseTimeError()) return err;
            // What is where it may not be after where this one failed.
            const n = ctx.ast.getNode(node);
            if (structuralParseTimeError(ctx, n.span_start, n.span_end)) |inner| return inner;
        };
    }
    error_format.error_state = saved_state;
    return null;
}

/// A statement that fails to resolve fails when the compile reaches it, as
/// Sass evaluates it there: what comes before it is still written.
fn appendResolvedRootStmtOrDeferError(
    ctx: *Ctx,
    out: *std.ArrayListUnmanaged(StmtIndex),
    node: NodeIndex,
    rest: []const u32,
) ResolveError!void {
    appendResolvedRootStmt(ctx, out, node) catch |err| {
        if (err == error.OutOfMemory or isParseTimeError()) return err;
        // Sass parses the whole file before it runs any of it.
        {
            const saved_state = error_format.error_state;
            const n = ctx.ast.getNode(node);
            if (structuralParseTimeError(ctx, n.span_start, n.span_end)) |inner| return inner;
            error_format.error_state = saved_state;
        }
        if (laterParseTimeError(ctx, rest)) |later| return later;
        if (!ctx.has_runtime_diagnostics or !error_format.deferCurrentError(err)) return err;
        ctx.prog.halts = true;
        const idx: StmtIndex = @intCast(ctx.prog.stmts.items.len);
        try ctx.prog.stmts.append(ctx.a, .{
            .kind = .deferred_error,
            .payload = 0,
            .span = .{ .start = 0, .end = 0 },
            .origin_id = ctx.currentOrigin(),
        });
        try out.append(ctx.a, idx);
    };
}

fn resolveRootStmtSequence(
    ctx: *Ctx,
    raw: []const u32,
    out: *std.ArrayListUnmanaged(StmtIndex),
) ResolveError!void {
    var i: usize = 0;
    while (i < raw.len and !ctx.prog.halts) {
        const node: NodeIndex = @fromBackingInt(@intCast(raw[i]));
        const n = ctx.ast.getNode(node);
        if (n.tag != .stmt_import) {
            try appendResolvedRootStmtOrDeferError(ctx, out, node, raw[i + 1 ..]);
            i += 1;
            continue;
        }

        var group_end = i + 1;
        while (group_end < raw.len) : (group_end += 1) {
            const next = ctx.ast.getNode(@fromBackingInt(@intCast(raw[group_end])));
            if (next.tag != .stmt_import or
                next.span_start != n.span_start or
                next.span_end != n.span_end)
            {
                break;
            }
        }

        if (group_end == i + 1) {
            try appendResolvedRootStmtOrDeferError(ctx, out, node, raw[group_end..]);
            i = group_end;
            continue;
        }

        var pass: usize = 0;
        while (pass < 2) : (pass += 1) {
            const want_css_only = pass == 0;
            var j: usize = i;
            while (j < group_end) : (j += 1) {
                const import_node: NodeIndex = @fromBackingInt(@intCast(raw[j]));
                const import_stmt = ctx.ast.getNode(import_node);
                if (importStmtIsCssOnly(ctx, import_stmt) != want_css_only) continue;
                try appendResolvedRootStmtOrDeferError(ctx, out, import_node, raw[group_end..]);
            }
        }

        i = group_end;
    }
}

// =============================================================================
// Import-preamble checkpoint (multi-entry batches)
//
// Entries whose FIRST root statement is the same single-URL textual `@import`
// share the resolver state reached just after that import subtree resolves.
// The first sighting per worker resolves the import normally and deep-copies
// the boundary state into the per-worker checkpoint store; later entries with
// the same resolved import path clone that state back into their fresh
// prog/ctx (and replay the recorded resolve-time deprecations), then resume
// with the remaining root statements. Worker-lifetime value/color/static-eval
// pools and import origins (pools-only persistent mode) keep all handles in
// the copied state valid across entries.
// Design: `.plans/20260610-import-preamble-checkpoint.md`.
// =============================================================================

pub const PreambleCheckpointStore = data_mod.PreambleCheckpointStore;

// Clone policy lists. Every field of ResolvedProgram / Ctx must appear in
// exactly one list (checked at comptime below), so adding a field without
// deciding its checkpoint policy breaks the build.

/// Per-entry wiring or per-entry source metadata; never cloned.
const preamble_prog_skip = [_][]const u8{
    "arena",
    // Checkpoints are not used while values are noted for source maps.
    "paren_var_refs",
    "paren_starts",
    "value_number_pool",
    "value_list_meta_pool",
    "value_string_flags_pool",
    "value_callable_payload_pool",
    "module_path",
    "line_starts",
    "source_len",
    "source",
    // Built from top_list at end of module; empty at the boundary.
    "top_stmts",
};

/// Append-only arrays of POD rows (u32 indices / InternIds / pool handles).
const preamble_prog_pod_lists = [_][]const u8{
    "static_error_spans",
    "exprs",
    "binary_exprs",
    "unary_exprs",
    "call_exprs",
    "builtin_calls",
    "cross_var_refs",
    "list_exprs",
    "interp_exprs",
    "call_args",
    "call_arg_names",
    "list_elems",
    "interp_parts",
    "number_pool",
    "color_literals",
    "static_slot_values",
    "unknown_global_slots",
    "stmts",
    "selector_part_exprs",
    "decl_stmts",
    "comment_stmts",
    "run_configs",
    "module_dep_stmts",
    "meta_load_deps",
    "decl_prop_part_exprs",
    "if_stmts",
    "if_branches",
    "for_stmts",
    "each_stmts",
    "while_stmts",
    "each_slots",
    "include_stmts",
    "late_lookups",
    "global_callables",
    "content_stmts",
    "extend_stmts",
    "return_stmts",
    "assign_stmts",
};

/// Rows carrying a nested `body_direct: []StmtIndex` slice (read-only after
/// creation, so forks may share the checkpoint copy).
const preamble_prog_body_rows = [_][]const u8{ "rule_stmts", "at_rule_stmts" };

/// Rows carrying param_names/param_slots/defaults/body_roots slices.
/// `defaults` is written in place at end-of-module
/// (resolvePendingCallableDefaults), so forks dupe it; the rest is shared.
const preamble_prog_callable_rows = [_][]const u8{ "mixins", "functions", "content_blocks" };

/// String-keyed maps with POD values. Capture dupes keys into the checkpoint
/// arena; forks share them (the store outlives every fork in the worker).
const preamble_prog_string_maps = .{
    .{ "mixin_names", MixinId },
    .{ "function_names", FunctionId },
    .{ "global_slots", SlotId },
    .{ "global_slots_mixed_alias", SlotId },
    .{ "declared_global_names", void },
    .{ "default_vars", SlotId },
    .{ "use_spans", data_mod.UseSpan },
    .{ "star_vars", VarTarget },
    .{ "ambiguous_star_vars", void },
    .{ "star_mixins", CallableTarget },
    .{ "ambiguous_star_mixins", void },
    .{ "star_functions", CallableTarget },
    .{ "ambiguous_star_functions", void },
    .{ "star_builtin_fns", u32 },
    .{ "star_builtin_vars", u32 },
    .{ "exported_mixins", CallableTarget },
    .{ "ambiguous_export_mixins", void },
    .{ "exported_functions", CallableTarget },
    .{ "ambiguous_export_functions", void },
    .{ "exported_builtin_fns", u32 },
    .{ "exported_builtin_vars", u32 },
    .{ "exported_vars", VarTarget },
    .{ "ambiguous_export_vars", void },
    .{ "exported_default_vars", VarTarget },
    .{ "ambiguous_export_default_vars", void },
};

const preamble_prog_scalars = [_][]const u8{
    "next_global_slot",
    "max_slot",
    "top_level_locals_end",
    "halts",
    "loads_css",
};

// "use_map" is special: UseBinding.builtin_module holds a slice.

/// Per-entry wiring; never cloned.
const preamble_ctx_skip = [_][]const u8{
    "ast",
    "pool",
    "prog",
    "a",
    "root_alloc",
    "module_path",
    "loader",
    "static_eval_store",
    "color_pool",
    "misplaced_rules",
};

/// Empty or at their default at any top-level statement boundary (verified by
/// preambleBoundaryValid at capture); the fork's fresh Ctx already has them.
const preamble_ctx_default_only = [_][]const u8{
    "scopes",
    "scope_flags",
    "undo_layers",
    "visiting_imports",
    "import_config",
    "pending_extra_top",
    "origin_stack",
    "initial_config_entries",
    "deferred_callable_default_use_bindings",
    "in_callable",
    "resolving_callable_default",
    "legacy_if_warned_on_parse",
    "flow_control_depth",
    "callable_decl_context",
    "mixin_global_slot_base",
    "nested_stmt_depth",
    "file_root_scopes",
    "block_callables",
    "callable_default_global_count",
    "import_global_scopes",
    "file_forward_start",
    "file_root_nested_depth",
    "style_rule_depth",
    "plain_css_style_rule_depth",
    "property_namespace_depth",
    "content_property_namespace_depth",
    "content_block_depth",
    "file_content_block_depth",
    "block_statements",
    "multiline_comma_line",
    "declaration_at_rule_depth",
    "allow_unknown_var_literal",
    "calc_arg_mode",
    "in_calculation_args",
    "calc_issue_values_only",
    "in_strict_calculation_args",
    "strict_calculation_sums",
    "sub_source_delta",
    "file_ast",
    "file_source",
    "warning_source",
    "warning_line_starts",
    "calc_arg_allow_numberish_ident_literals",
    "in_declaration_value",
    "slash_paren_depth",
    "slash_sim",
    "slash_operand",
    "slash_bound",
    "in_lazy_branch",
    "fallback_calculation",
    "plain_css_validate_values",
    "mixin_accepts_content",
    "has_runtime_diagnostics",
};

const preamble_ctx_string_maps = .{
    .{ "star_vars", CrossVarTarget },
    .{ "ambiguous_star_vars", void },
    .{ "star_mixins", CrossCallableTarget },
    .{ "ambiguous_star_mixins", void },
    .{ "star_functions", CrossCallableTarget },
    .{ "ambiguous_star_functions", void },
    .{ "star_functions_underscore_keys", void },
    .{ "star_placeholders", u32 },
    .{ "star_builtin_fns", u32 },
    .{ "star_builtin_vars", u32 },
    .{ "runtime_star_builtin_fns", u32 },
    .{ "runtime_star_builtin_vars", u32 },
    .{ "import_star_vars", ImportStarVar },
    .{ "seen_mixin_decls", void },
    .{ "seen_function_decls", void },
};

/// Pure resolve-time caches with POD keys/values; cloned so a fork resolves
/// its tail exactly like the capture entry would have.
const preamble_ctx_auto_maps = .{
    .{ "literal_selector_syntax_cache", InternId, bool },
    .{ "user_function_lookup_cache", u64, CallableTarget },
    .{ "user_mixin_lookup_cache", u64, CallableTarget },
};

const preamble_prog_auto_maps = .{
    .{ "local_fallbacks", SlotId, data_mod.LocalFallback },
    .{ "callable_set_slots", SlotId, void },
    .{ "last_late_lookup", data_mod.CallableKey, u32 },
    .{ "last_global_callable", data_mod.CallableKey, u32 },
    .{ "last_block_callable", data_mod.CallableKey, u32 },
};

const preamble_ctx_scalars = [_][]const u8{
    "star_mixins_have_mixed_alias_keys",
    "star_functions_have_mixed_alias_keys",
    "star_functions_underscore_keys_incomplete",
    "next_local_slot",
    "next_mixin_id",
    "next_function_id",
    "module_directive_locked",
};

const preamble_ctx_special = [_][]const u8{
    "forward_rules",
    "pending_callable_defaults",
};

comptime {
    @setEvalBranchQuota(100000);
    for (@typeInfo(ResolvedProgram).@"struct".field_names) |field_name| {
        var hits: usize = 0;
        for (preamble_prog_skip) |n| {
            if (std.mem.eql(u8, n, field_name)) hits += 1;
        }
        for (preamble_prog_pod_lists) |n| {
            if (std.mem.eql(u8, n, field_name)) hits += 1;
        }
        for (preamble_prog_body_rows) |n| {
            if (std.mem.eql(u8, n, field_name)) hits += 1;
        }
        for (preamble_prog_callable_rows) |n| {
            if (std.mem.eql(u8, n, field_name)) hits += 1;
        }
        for (preamble_prog_string_maps) |entry| {
            if (std.mem.eql(u8, entry[0], field_name)) hits += 1;
        }
        for (preamble_prog_auto_maps) |entry| {
            if (std.mem.eql(u8, entry[0], field_name)) hits += 1;
        }
        for (preamble_prog_scalars) |n| {
            if (std.mem.eql(u8, n, field_name)) hits += 1;
        }
        if (std.mem.eql(u8, "use_map", field_name)) hits += 1;
        if (hits != 1) @compileError("import-preamble checkpoint: missing or duplicate clone policy for ResolvedProgram." ++ field_name);
    }
    for (@typeInfo(Ctx).@"struct".field_names) |field_name| {
        var hits: usize = 0;
        for (preamble_ctx_skip) |n| {
            if (std.mem.eql(u8, n, field_name)) hits += 1;
        }
        for (preamble_ctx_default_only) |n| {
            if (std.mem.eql(u8, n, field_name)) hits += 1;
        }
        for (preamble_ctx_string_maps) |entry| {
            if (std.mem.eql(u8, entry[0], field_name)) hits += 1;
        }
        for (preamble_ctx_auto_maps) |entry| {
            if (std.mem.eql(u8, entry[0], field_name)) hits += 1;
        }
        for (preamble_ctx_scalars) |n| {
            if (std.mem.eql(u8, n, field_name)) hits += 1;
        }
        for (preamble_ctx_special) |n| {
            if (std.mem.eql(u8, n, field_name)) hits += 1;
        }
        if (hits != 1) @compileError("import-preamble checkpoint: missing or duplicate clone policy for Ctx." ++ field_name);
    }
}

fn PreambleListElem(comptime Owner: type, comptime name: []const u8) type {
    return std.meta.Child(@TypeOf(@field(@as(Owner, undefined), name).items));
}

fn PreambleListsSnapshot(comptime Owner: type, comptime list_names: []const []const u8) type {
    comptime var field_names: [list_names.len][:0]const u8 = undefined;
    comptime var field_types: [list_names.len]type = undefined;
    inline for (list_names, 0..) |name, i| {
        field_names[i] = name ++ "";
        field_types[i] = []const PreambleListElem(Owner, name);
    }
    return @Struct(.auto, null, &field_names, &field_types, &@splat(.{}));
}

fn PreambleMapsSnapshot(comptime maps: anytype) type {
    comptime var field_names: [maps.len][:0]const u8 = undefined;
    comptime var field_types: [maps.len]type = undefined;
    inline for (maps, 0..) |entry, i| {
        field_names[i] = entry[0] ++ "";
        field_types[i] = []const MapEntry(entry[1]);
    }
    return @Struct(.auto, null, &field_names, &field_types, &@splat(.{}));
}

fn PreambleAutoMapEntry(comptime K: type, comptime V: type) type {
    return struct { key: K, value: V };
}

fn PreambleAutoMapsSnapshot(comptime maps: anytype) type {
    comptime var field_names: [maps.len][:0]const u8 = undefined;
    comptime var field_types: [maps.len]type = undefined;
    inline for (maps, 0..) |entry, i| {
        field_names[i] = entry[0] ++ "";
        field_types[i] = []const PreambleAutoMapEntry(entry[1], entry[2]);
    }
    return @Struct(.auto, null, &field_names, &field_types, &@splat(.{}));
}

fn PreambleScalarsSnapshot(comptime Owner: type, comptime scalar_names: []const []const u8) type {
    comptime var field_names: [scalar_names.len][:0]const u8 = undefined;
    comptime var field_types: [scalar_names.len]type = undefined;
    inline for (scalar_names, 0..) |name, i| {
        field_names[i] = name ++ "";
        field_types[i] = @TypeOf(@field(@as(Owner, undefined), name));
    }
    return @Struct(.auto, null, &field_names, &field_types, &@splat(.{}));
}

const PreambleDeprecation = struct {
    kind: deprecation_mod.DeprecationKind,
    msg: []const u8,
    path: []const u8,
    line: u32,
    col: u32,
    /// True when the recorded path was the capturing entry's own module path
    /// (the `@import` deprecation of the first statement itself); forks re-emit
    /// it with their own path and import-statement position.
    entry_relative: bool,
};

const PreambleCheckpoint = struct {
    prog_lists: PreambleListsSnapshot(ResolvedProgram, &preamble_prog_pod_lists),
    prog_maps: PreambleMapsSnapshot(preamble_prog_string_maps),
    prog_auto_maps: PreambleAutoMapsSnapshot(preamble_prog_auto_maps),
    prog_scalars: PreambleScalarsSnapshot(ResolvedProgram, &preamble_prog_scalars),
    rule_stmts: []const PreambleListElem(ResolvedProgram, "rule_stmts"),
    at_rule_stmts: []const PreambleListElem(ResolvedProgram, "at_rule_stmts"),
    mixins: []const ResolvedMixin,
    functions: []const ResolvedFunction,
    content_blocks: []const ResolvedContentBlock,
    use_map: []const MapEntry(UseBinding),

    ctx_maps: PreambleMapsSnapshot(preamble_ctx_string_maps),
    ctx_auto_maps: PreambleAutoMapsSnapshot(preamble_ctx_auto_maps),
    ctx_scalars: PreambleScalarsSnapshot(Ctx, &preamble_ctx_scalars),
    forward_rules: []const ForwardRuleResolved,
    pending_callable_defaults: []const PendingCallableDefault,

    // Per-entry sidecar store prefixes at the boundary. The capture entry's
    // stores start empty and the import is statement #0, so these are exactly
    // the chain's contribution; the fork seeds its own empty stores with them,
    // which preserves every handle/OriginId a cloned Value or statement holds.
    value_number_pool: []const PreambleListElem(SharedValuePoolStorage, "number_pool"),
    value_list_meta_pool: []const PreambleListElem(SharedValuePoolStorage, "list_meta_pool"),
    value_string_flags_pool: []const PreambleListElem(SharedValuePoolStorage, "string_flags_pool"),
    value_callable_payload_pool: []const PreambleListElem(SharedValuePoolStorage, "callable_payload_pool"),
    color_pool: []const value_mod.ColorEntry,
    static_eval_lists: []const []const value_mod.Value,
    import_origins: []const origin_mod.CssOrigin,

    top_list: []const StmtIndex,
    deprecations: []const PreambleDeprecation,
};

fn preambleSnapshotStringMap(
    comptime V: type,
    arena: std.mem.Allocator,
    map: *const std.StringHashMapUnmanaged(V),
) error{OutOfMemory}![]MapEntry(V) {
    const out = try arena.alloc(MapEntry(V), map.count());
    var i: usize = 0;
    var it = map.iterator();
    while (it.next()) |e| {
        out[i] = .{ .key = try arena.dupe(u8, e.key_ptr.*), .value = e.value_ptr.* };
        i += 1;
    }
    return out;
}

fn preambleRestoreStringMap(
    comptime V: type,
    alloc: std.mem.Allocator,
    dst: *std.StringHashMapUnmanaged(V),
    snap: []const MapEntry(V),
) error{OutOfMemory}!void {
    if (snap.len == 0) return;
    try dst.ensureTotalCapacity(alloc, @intCast(snap.len));
    for (snap) |e| dst.putAssumeCapacity(e.key, e.value);
}

fn preambleSnapshotAutoMap(
    comptime K: type,
    comptime V: type,
    arena: std.mem.Allocator,
    map: *const std.AutoHashMapUnmanaged(K, V),
) error{OutOfMemory}![]PreambleAutoMapEntry(K, V) {
    const out = try arena.alloc(PreambleAutoMapEntry(K, V), map.count());
    var i: usize = 0;
    var it = map.iterator();
    while (it.next()) |e| {
        out[i] = .{ .key = e.key_ptr.*, .value = e.value_ptr.* };
        i += 1;
    }
    return out;
}

fn preambleRestoreAutoMap(
    comptime K: type,
    comptime V: type,
    alloc: std.mem.Allocator,
    dst: *std.AutoHashMapUnmanaged(K, V),
    snap: []const PreambleAutoMapEntry(K, V),
) error{OutOfMemory}!void {
    if (snap.len == 0) return;
    try dst.ensureTotalCapacity(alloc, @intCast(snap.len));
    for (snap) |e| dst.putAssumeCapacity(e.key, e.value);
}

fn preambleDupUseBinding(arena: std.mem.Allocator, binding: UseBinding) error{OutOfMemory}!UseBinding {
    return switch (binding) {
        .builtin_module => |s| .{ .builtin_module = try arena.dupe(u8, s) },
        .user_module => |mid| .{ .user_module = mid },
    };
}

fn preambleSnapshotUseMap(
    arena: std.mem.Allocator,
    map: *const std.StringHashMapUnmanaged(UseBinding),
) error{OutOfMemory}![]MapEntry(UseBinding) {
    const out = try arena.alloc(MapEntry(UseBinding), map.count());
    var i: usize = 0;
    var it = map.iterator();
    while (it.next()) |e| {
        out[i] = .{
            .key = try arena.dupe(u8, e.key_ptr.*),
            .value = try preambleDupUseBinding(arena, e.value_ptr.*),
        };
        i += 1;
    }
    return out;
}

fn preambleDupBodyRows(
    comptime T: type,
    arena: std.mem.Allocator,
    rows: []const T,
) error{OutOfMemory}![]T {
    const out = try arena.dupe(T, rows);
    for (out) |*row| row.body_direct = try arena.dupe(StmtIndex, row.body_direct);
    return out;
}

fn preambleDupCallableRows(
    comptime T: type,
    arena: std.mem.Allocator,
    rows: []const T,
) error{OutOfMemory}![]T {
    const out = try arena.dupe(T, rows);
    for (out) |*row| {
        row.param_names = try arena.dupe(InternId, row.param_names);
        row.param_slots = try arena.dupe(SlotId, row.param_slots);
        row.defaults = try arena.dupe(?ExprIndex, row.defaults);
        row.body_roots = try arena.dupe(StmtIndex, row.body_roots);
    }
    return out;
}

fn preambleRestoreCallableRows(
    comptime T: type,
    alloc: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(T),
    rows: []const T,
) error{OutOfMemory}!void {
    const base = list.items.len;
    try list.appendSlice(alloc, rows);
    for (list.items[base..]) |*row| {
        // resolvePendingCallableDefaults writes defaults in place at
        // end-of-module; the fork must not write into the shared checkpoint.
        row.defaults = try alloc.dupe(?ExprIndex, row.defaults);
    }
}

fn preambleDupStringList(
    arena: std.mem.Allocator,
    list: []const []const u8,
) error{OutOfMemory}![]const []const u8 {
    const out = try arena.alloc([]const u8, list.len);
    for (list, 0..) |s, i| out[i] = try arena.dupe(u8, s);
    return out;
}

fn preambleDupForwardRules(
    arena: std.mem.Allocator,
    rows: []const ForwardRuleResolved,
) error{OutOfMemory}![]ForwardRuleResolved {
    const out = try arena.dupe(ForwardRuleResolved, rows);
    for (out) |*row| {
        switch (row.target) {
            .builtin_module => |s| row.target = .{ .builtin_module = try arena.dupe(u8, s) },
            .user_module => {},
        }
        if (row.prefix) |p| row.prefix = try arena.dupe(u8, p);
        if (row.show) |list| row.show = try preambleDupStringList(arena, list);
        row.fixed = try preambleDupStringList(arena, row.fixed);
        if (row.hide) |list| row.hide = try preambleDupStringList(arena, list);
    }
    return out;
}

fn preambleDupPendingDefaults(
    arena: std.mem.Allocator,
    rows: []const PendingCallableDefault,
) error{OutOfMemory}![]PendingCallableDefault {
    const out = try arena.dupe(PendingCallableDefault, rows);
    for (out) |*row| {
        row.expr_text = try arena.dupe(u8, row.expr_text);
        const bindings = try arena.dupe(PendingUseBinding, row.use_bindings);
        for (bindings) |*b| {
            b.key = try arena.dupe(u8, b.key);
            b.value = try preambleDupUseBinding(arena, b.value);
        }
        row.use_bindings = bindings;
    }
    return out;
}

const PreambleFirstImport = struct {
    node: NodeIndex,
    span: Span,
};

fn preambleEligibleFirstImport(ctx: *Ctx, raw: []const u32) ?PreambleFirstImport {
    if (raw.len == 0) return null;
    const first_node: NodeIndex = @fromBackingInt(@intCast(raw[0]));
    const n = ctx.ast.getNode(first_node);
    if (n.tag != .stmt_import) return null;
    if (raw.len > 1) {
        // A same-span sibling import = multi-URL `@import "a", "b"` group:
        // resolveRootStmtSequence reorders those css-first; excluded.
        const second = ctx.ast.getNode(@fromBackingInt(@intCast(raw[1])));
        if (second.tag == .stmt_import and
            second.span_start == n.span_start and
            second.span_end == n.span_end) return null;
    }
    // predeclareTopLevelCallables pre-registers tail mixin/function names
    // before the import resolves, making the boundary state tail-dependent;
    // exclude entries with any top-level callable declaration.
    for (raw) |u| {
        const tag = ctx.ast.getNode(@fromBackingInt(@intCast(u))).tag;
        if (tag == .stmt_mixin_decl or tag == .stmt_function_decl) return null;
    }
    if (ctx.initial_config_entries.len != 0) return null;
    return .{ .node = first_node, .span = .{ .start = n.span_start, .end = n.span_end } };
}

/// Mirrors resolveImportStmt's textual-vs-css decision and resolveImportedFile's
/// top-level path resolution (visiting_imports is empty at the entry root, so
/// the load paths are unfiltered). Returns the canonical resolved path of the
/// first import when it is a plain single-URL textual import, else null.
fn preambleFirstImportKey(
    ctx: *Ctx,
    mr: *ModuleResolver,
    first: PreambleFirstImport,
) error{OutOfMemory}!?[]const u8 {
    const n = ctx.ast.getNode(first.node);
    const off: ExtraIndex = n.payload;
    const url_node: NodeIndex = @fromBackingInt(@intCast(ctx.ast.getExtraU32(off)));
    const cond_slot = ctx.ast.getExtraU32(off + 1);
    if (cond_slot != std.math.maxInt(u32)) return null;
    if (astTextNodeHasInterpolation(ctx.ast, url_node)) return null;
    if (isPlainCssStylesheetPath(ctx.module_path)) return null;
    const url_raw_storage = astTextNodeRawAlloc(ctx.a, ctx.ast, ctx.pool, url_node) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The normal path reproduces this error; just skip the checkpoint.
        error.SassError => return null,
    };
    defer ctx.a.free(url_raw_storage);
    const url_raw = std.mem.trim(u8, url_raw_storage, " \t\n\r");
    const url_inner = stripOuterQuotes(url_raw);
    if (importUrlHasDynamicDollar(url_raw)) return null;
    if (isPlainCssImport(url_raw, url_inner)) return null;
    if (std.mem.endsWith(u8, ctx.module_path, ".sass")) {
        // Indented syntax errors on a comma+newline between `@import` and the
        // URL (resolveImportStmt); keep such entries on the normal path.
        const stmt_start: usize = @min(ctx.ast.source.len, @as(usize, first.span.start));
        const url_ast = ctx.ast.getNode(url_node);
        const url_prefix_end: usize = @min(ctx.ast.source.len, @as(usize, url_ast.span_start));
        if (url_prefix_end > stmt_start) {
            const prefix = ctx.ast.source[stmt_start..url_prefix_end];
            if (std.mem.indexOfScalar(u8, prefix, ',') != null and
                std.mem.indexOfAny(u8, prefix, "\r\n") != null) return null;
        }
    }
    // A refused URL takes the normal path, which reports it.
    return resolveImportModulePathWithPolicy(ctx.a, ctx.module_path, url_inner, mr.load_paths, true, .{
        .pkg_importer_enabled = mr.pkg_importer_enabled,
        .file_access = resource_budget.ResourceBudget.fileAccess(mr.budget),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileImportDenied => return null,
    };
}

/// True when this entry's per-entry sidecar stores are empty: pools, color
/// pool, static-eval lists and import origins all start at index 0, which is
/// what makes checkpoint handle/OriginId numbering align between the capture
/// entry and every fork.
fn preambleSidecarsEmpty(ctx: *const Ctx, mr: *const ModuleResolver) bool {
    const pools = mr.shared_value_pools;
    if (pools.number_pool.items.len != 0) return false;
    if (pools.list_meta_pool.items.len != 0) return false;
    if (pools.string_flags_pool.items.len != 0) return false;
    if (pools.callable_payload_pool.items.len != 0) return false;
    const color_pool = ctx.color_pool orelse return false;
    if (color_pool.items.len != 0) return false;
    if (ctx.static_eval_store.lists.items.len != 0) return false;
    if (mr.import_origins_ptr.items.len != 0) return false;
    return true;
}

/// Boundary validity at capture. On violation the key is blocked and the
/// entry continues on the normal path; nothing is lost.
fn preambleBoundaryValid(
    ctx: *const Ctx,
    mr: *const ModuleResolver,
    records_before: usize,
    top_list: *const std.ArrayListUnmanaged(StmtIndex),
) bool {
    // A records delta means a module load inside the chain; per-entry records
    // cannot be shared across forks (the persistent-records validity problem
    // sourceMayReachUnknownConfiguration exists for).
    if (mr.records_ptr.items.len != records_before) return false;
    if (mr.config_seed_accum.count() != 0) return false;
    if (ctx.scopes.items.len != 0 or ctx.scope_flags.items.len != 0) return false;
    if (ctx.undo_layers.items.len != 0) return false;
    if (ctx.origin_stack.items.len != 0) return false;
    if (ctx.visiting_imports.items.len != 0) return false;
    if (ctx.import_config.items.len != 0) return false;
    if (ctx.pending_extra_top.items.len != 0) return false;
    if (ctx.in_callable or ctx.resolving_callable_default) return false;
    if (ctx.flow_control_depth != 0) return false;
    if (ctx.callable_decl_context != .none) return false;
    if (ctx.nested_stmt_depth != 0 or ctx.style_rule_depth != 0) return false;
    if (ctx.plain_css_style_rule_depth != 0 or ctx.property_namespace_depth != 0) return false;
    if (ctx.deferred_callable_default_use_bindings.len != 0) return false;
    if (ctx.initial_config_entries.len != 0) return false;
    if (ctx.allow_unknown_var_literal or ctx.calc_arg_mode) return false;
    if (ctx.calc_arg_allow_numberish_ident_literals or ctx.in_declaration_value) return false;
    if (!ctx.plain_css_validate_values) return false;
    if (ctx.mixin_accepts_content) return false;
    if (ctx.prog.halts) return false;
    if (ctx.prog.top_stmts.len != 0) return false;
    if (top_list.items.len == 0) return false;
    const last = top_list.items[top_list.items.len - 1];
    if (last >= ctx.prog.stmts.items.len) return false;
    // appendResolvedRootStmt flushes the expansion then appends the import's
    // own noop last; the fork rewrites that noop's span.
    if (ctx.prog.stmts.items[last].kind != .noop) return false;
    return true;
}

fn capturePreambleCheckpoint(
    store: *PreambleCheckpointStore,
    ctx: *Ctx,
    mr: *ModuleResolver,
    top_list: []const StmtIndex,
    recorded_deps: []const deprecation_mod.RecordedDeprecation,
) error{OutOfMemory}!*const PreambleCheckpoint {
    const arena = store.arena.allocator();
    const cp = try arena.create(PreambleCheckpoint);
    const prog = ctx.prog;

    inline for (preamble_prog_pod_lists) |name| {
        @field(cp.prog_lists, name) = try arena.dupe(PreambleListElem(ResolvedProgram, name), @field(prog, name).items);
    }
    inline for (preamble_prog_string_maps) |entry| {
        @field(cp.prog_maps, entry[0]) = try preambleSnapshotStringMap(entry[1], arena, &@field(prog, entry[0]));
    }
    inline for (preamble_prog_scalars) |name| {
        @field(cp.prog_scalars, name) = @field(prog, name);
    }
    cp.rule_stmts = try preambleDupBodyRows(PreambleListElem(ResolvedProgram, "rule_stmts"), arena, prog.rule_stmts.items);
    cp.at_rule_stmts = try preambleDupBodyRows(PreambleListElem(ResolvedProgram, "at_rule_stmts"), arena, prog.at_rule_stmts.items);
    cp.mixins = try preambleDupCallableRows(ResolvedMixin, arena, prog.mixins.items);
    cp.functions = try preambleDupCallableRows(ResolvedFunction, arena, prog.functions.items);
    cp.content_blocks = try preambleDupCallableRows(ResolvedContentBlock, arena, prog.content_blocks.items);
    cp.use_map = try preambleSnapshotUseMap(arena, &prog.use_map);

    inline for (preamble_ctx_string_maps) |entry| {
        @field(cp.ctx_maps, entry[0]) = try preambleSnapshotStringMap(entry[1], arena, &@field(ctx, entry[0]));
    }
    inline for (preamble_prog_auto_maps) |entry| {
        @field(cp.prog_auto_maps, entry[0]) = try preambleSnapshotAutoMap(entry[1], entry[2], arena, &@field(ctx.prog, entry[0]));
    }
    inline for (preamble_ctx_auto_maps) |entry| {
        @field(cp.ctx_auto_maps, entry[0]) = try preambleSnapshotAutoMap(entry[1], entry[2], arena, &@field(ctx, entry[0]));
    }
    inline for (preamble_ctx_scalars) |name| {
        @field(cp.ctx_scalars, name) = @field(ctx, name);
    }
    cp.forward_rules = try preambleDupForwardRules(arena, ctx.forward_rules.items);
    cp.pending_callable_defaults = try preambleDupPendingDefaults(arena, ctx.pending_callable_defaults.items);

    const pools = mr.shared_value_pools;
    cp.value_number_pool = try arena.dupe(PreambleListElem(SharedValuePoolStorage, "number_pool"), pools.number_pool.items);
    cp.value_list_meta_pool = try arena.dupe(PreambleListElem(SharedValuePoolStorage, "list_meta_pool"), pools.list_meta_pool.items);
    cp.value_string_flags_pool = try arena.dupe(PreambleListElem(SharedValuePoolStorage, "string_flags_pool"), pools.string_flags_pool.items);
    cp.value_callable_payload_pool = try arena.dupe(PreambleListElem(SharedValuePoolStorage, "callable_payload_pool"), pools.callable_payload_pool.items);
    cp.color_pool = try arena.dupe(value_mod.ColorEntry, ctx.color_pool.?.items);
    cp.static_eval_lists = blk: {
        const lists = ctx.static_eval_store.lists.items;
        const out = try arena.alloc([]const value_mod.Value, lists.len);
        for (lists, 0..) |items, i| out[i] = try arena.dupe(value_mod.Value, items);
        break :blk out;
    };
    cp.import_origins = blk: {
        const rows = try arena.dupe(origin_mod.CssOrigin, mr.import_origins_ptr.items);
        for (rows) |*row| {
            row.source_path = try arena.dupe(u8, row.source_path);
            row.line_starts = try arena.dupe(u32, row.line_starts);
        }
        break :blk rows;
    };

    cp.top_list = try arena.dupe(StmtIndex, top_list);
    cp.deprecations = blk: {
        const out = try arena.alloc(PreambleDeprecation, recorded_deps.len);
        for (recorded_deps, 0..) |d, i| {
            out[i] = .{
                .kind = d.kind,
                .msg = try arena.dupe(u8, d.msg),
                .path = try arena.dupe(u8, d.path),
                .line = d.line,
                .col = d.col,
                .entry_relative = std.mem.eql(u8, d.path, ctx.module_path),
            };
        }
        break :blk out;
    };
    return cp;
}

fn preambleReplayDeprecations(
    cp: *const PreambleCheckpoint,
    ctx: *Ctx,
    mr: *ModuleResolver,
    fork_import_span: Span,
) ResolveError!void {
    if (cp.deprecations.len == 0) return;
    const dep_opts = mr.deprecation_opts orelse return;
    for (cp.deprecations) |d| {
        if (d.entry_relative) {
            const pos = data_mod.spanStartLineColOneBased(ctx.ast.source.len, ctx.prog.line_starts, fork_import_span.start);
            try deprecation_mod.emitDeprecation(dep_opts, d.kind, d.msg, ctx.module_path, pos.line, pos.col);
        } else {
            try deprecation_mod.emitDeprecation(dep_opts, d.kind, d.msg, d.path, d.line, d.col);
        }
    }
}

fn forkPreambleCheckpoint(
    cp: *const PreambleCheckpoint,
    ctx: *Ctx,
    mr: *ModuleResolver,
    top_list: *std.ArrayListUnmanaged(StmtIndex),
    fork_import_span: Span,
) error{OutOfMemory}!void {
    const prog = ctx.prog;
    const a = ctx.a;

    // Seed the empty per-entry sidecar stores with the boundary prefixes so
    // every handle/OriginId in the cloned state lands on identical content.
    // Pool/color rows grow with the same allocators the entry itself uses
    // (poolAlloc/colorAllocator = root_alloc); static-eval list buffers and
    // origin strings are shared with the store (it outlives the entry, and
    // bundle/program builders deep-copy what they keep).
    const pools = mr.shared_value_pools;
    try pools.number_pool.appendSlice(ctx.root_alloc, cp.value_number_pool);
    try pools.list_meta_pool.appendSlice(ctx.root_alloc, cp.value_list_meta_pool);
    try pools.string_flags_pool.appendSlice(ctx.root_alloc, cp.value_string_flags_pool);
    try pools.callable_payload_pool.appendSlice(ctx.root_alloc, cp.value_callable_payload_pool);
    try ctx.color_pool.?.appendSlice(ctx.root_alloc, cp.color_pool);
    try ctx.static_eval_store.lists.appendSlice(ctx.static_eval_store.alloc, cp.static_eval_lists);
    try mr.import_origins_ptr.appendSlice(mr.records_alloc, cp.import_origins);

    inline for (preamble_prog_pod_lists) |name| {
        try @field(prog, name).appendSlice(a, @field(cp.prog_lists, name));
    }
    inline for (preamble_prog_string_maps) |entry| {
        try preambleRestoreStringMap(entry[1], a, &@field(prog, entry[0]), @field(cp.prog_maps, entry[0]));
    }
    inline for (preamble_prog_scalars) |name| {
        @field(prog, name) = @field(cp.prog_scalars, name);
    }
    if (prog.loads_css) mr.loads_css = true;
    // body_direct slices are read-only after creation; shared with the store.
    try prog.rule_stmts.appendSlice(a, cp.rule_stmts);
    try prog.at_rule_stmts.appendSlice(a, cp.at_rule_stmts);
    try preambleRestoreCallableRows(ResolvedMixin, a, &prog.mixins, cp.mixins);
    try preambleRestoreCallableRows(ResolvedFunction, a, &prog.functions, cp.functions);
    try preambleRestoreCallableRows(ResolvedContentBlock, a, &prog.content_blocks, cp.content_blocks);
    try preambleRestoreStringMap(UseBinding, a, &prog.use_map, cp.use_map);

    inline for (preamble_ctx_string_maps) |entry| {
        try preambleRestoreStringMap(entry[1], a, &@field(ctx, entry[0]), @field(cp.ctx_maps, entry[0]));
    }
    inline for (preamble_prog_auto_maps) |entry| {
        try preambleRestoreAutoMap(entry[1], entry[2], a, &@field(ctx.prog, entry[0]), @field(cp.prog_auto_maps, entry[0]));
    }
    inline for (preamble_ctx_auto_maps) |entry| {
        try preambleRestoreAutoMap(entry[1], entry[2], a, &@field(ctx, entry[0]), @field(cp.ctx_auto_maps, entry[0]));
    }
    inline for (preamble_ctx_scalars) |name| {
        @field(ctx, name) = @field(cp.ctx_scalars, name);
    }
    try ctx.forward_rules.appendSlice(a, cp.forward_rules);
    // expr_text / use_bindings are read-only during deferred default
    // resolution; shared with the store.
    try ctx.pending_callable_defaults.appendSlice(a, cp.pending_callable_defaults);

    try top_list.appendSlice(a, cp.top_list);
    // The trailing noop carries the capturing entry's import-statement span;
    // rewrite it to this entry's own.
    const last = top_list.items[top_list.items.len - 1];
    prog.stmts.items[last].span = fork_import_span;
}

/// Checkpoint dispatch for the entry root's statement sequence. Returns the
/// statements still to resolve normally: the full `raw` when the checkpoint
/// does not apply, or `raw[1..]` after the first import was forked from (or
/// captured into) the per-worker store.
fn resolvePreambleCheckpointPrefix(
    ctx: *Ctx,
    mr: *ModuleResolver,
    raw: []const u32,
    top_list: *std.ArrayListUnmanaged(StmtIndex),
) ResolveError![]const u32 {
    const store = mr.preamble_store orelse return raw;
    // Consume: child module resolves within this entry must not see the store.
    mr.preamble_store = null;
    const first = preambleEligibleFirstImport(ctx, raw) orelse return raw;
    // Capture and fork both require the per-entry sidecar stores to start
    // empty (handle/OriginId numbering must begin at 0 on both sides).
    if (!preambleSidecarsEmpty(ctx, mr)) return raw;
    const key = (try preambleFirstImportKey(ctx, mr, first)) orelse return raw;
    defer ctx.a.free(key);
    // Importing the entry itself is an error on the normal path; never fork it
    // (and never let another entry's checkpoint mask the error).
    if (std.mem.eql(u8, ctx.module_path, key)) return raw;

    switch (store.lookup(key)) {
        .hit => |payload| {
            const cp: *const PreambleCheckpoint = @ptrCast(@alignCast(payload));
            const fork_t = perf.timeBegin();
            try preambleReplayDeprecations(cp, ctx, mr, first.span);
            try forkPreambleCheckpoint(cp, ctx, mr, top_list, first.span);
            perf.timeEnd(.preamble_checkpoint_fork, fork_t);
            perf.note(.preamble_checkpoint_fork);
            return raw[1..];
        },
        .blocked => return raw,
        .absent => {},
    }

    const records_before = mr.records_ptr.items.len;
    var recorder: deprecation_mod.DeprecationRecorder = .{ .alloc = ctx.a };
    defer recorder.deinit();
    {
        const prev = deprecation_mod.swapActiveRecorder(&recorder);
        defer _ = deprecation_mod.swapActiveRecorder(prev);
        try resolveRootStmtSequence(ctx, raw[0..1], top_list);
    }
    if (stack_guard.limitReached()) return error.OutOfMemory;
    if (!recorder.failed and preambleBoundaryValid(ctx, mr, records_before, top_list)) {
        const capture_t = perf.timeBegin();
        const cp = try capturePreambleCheckpoint(store, ctx, mr, top_list.items, recorder.items.items);
        try store.put(key, cp);
        perf.timeEnd(.preamble_checkpoint_capture, capture_t);
        perf.note(.preamble_checkpoint_capture);
    } else {
        try store.put(key, null);
        perf.note(.preamble_checkpoint_reject);
    }
    return raw[1..];
}

fn resolveSingleAst(
    allocator: std.mem.Allocator,
    ast: *const ast_flat.Ast,
    intern_pool: *InternPool,
    module_path: []const u8,
    loader: ?*ModuleResolver,
    static_eval_store: *StaticEvalListStore,
    color_pool: ?*value_mod.ColorPool,
) ResolveError!ResolvedModuleTemp {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    // Shared value pool is held by loader (= MR). resolveSingleAst is assumed to be called only via MR
    //(ModuleResolver.resolveParsedModule). loader == null is unreachable because there is no legacy callsite.
    const mr = loader orelse unreachable;
    var prog = ResolvedProgram{
        .arena = arena,
        .value_number_pool = &mr.shared_value_pools.number_pool,
        .value_list_meta_pool = &mr.shared_value_pools.list_meta_pool,
        .value_string_flags_pool = &mr.shared_value_pools.string_flags_pool,
        .value_callable_payload_pool = &mr.shared_value_pools.callable_payload_pool,
    };
    errdefer prog.deinit();
    const a2 = prog.arena.allocator();
    prog.module_path = try a2.dupe(u8, module_path);
    prog.line_starts = try buildLineStarts(a2, ast.source);
    prog.source_len = @intCast(ast.source.len);
    // The loader may free the text it parsed before the module compiles.
    prog.source = try a2.dupe(u8, ast.source);

    var ctx: Ctx = .{
        .ast = ast,
        .pool = intern_pool,
        .prog = &prog,
        .a = a2,
        .root_alloc = allocator,
        .module_path = module_path,
        .loader = loader,
        .static_eval_store = static_eval_store,
        .color_pool = color_pool,
        .initial_config_entries = mr.active_initial_config_entries,
        .file_source = ast.source,
    };
    errdefer ctx.deinitScopes(a2);

    const root = ast.root;
    const root_node = ast.getNode(root);
    if (root_node.tag != .stylesheet_root) {
        // parser.parse() always returns stylesheet_root.
        unreachable;
    }
    const extra_off: ExtraIndex = root_node.payload;
    const raw = readChildList(ctx.ast, extra_off);
    ctx.next_mixin_id = @intCast(ctx.prog.mixin_names.count());
    ctx.next_function_id = @intCast(ctx.prog.function_names.count());
    try predeclareTopLevelCallables(&ctx, raw);
    try checkModuleRulePlacement(&ctx, raw);
    try warnOnParse(&ctx);
    var top_list: std.ArrayListUnmanaged(StmtIndex) = .empty;
    defer top_list.deinit(a2);
    const rest = try resolvePreambleCheckpointPrefix(&ctx, mr, raw, &top_list);
    try resolveRootStmtSequence(&ctx, rest, &top_list);
    widenCallableLocalCounts(&ctx);
    try resolvePendingCallableDefaults(&ctx);
    try bindGlobalLateLookups(&ctx);
    try finalizeResolvedMixins(&ctx);
    prog.top_stmts = try top_list.toOwnedSlice(a2);
    if (ctx.loader) |ld| prog.loads_css = prog.loads_css or ld.loads_css;
    {
        try copyStringMapWithOwnedKeys(CrossVarTarget, a2, &prog.star_vars, &ctx.star_vars);
        try copyStringSetWithOwnedKeys(a2, &prog.ambiguous_star_vars, &ctx.ambiguous_star_vars);
        try copyStringMapWithOwnedKeys(CrossCallableTarget, a2, &prog.star_mixins, &ctx.star_mixins);
        try copyStringSetWithOwnedKeys(a2, &prog.ambiguous_star_mixins, &ctx.ambiguous_star_mixins);
        try copyStringMapWithOwnedKeys(CrossCallableTarget, a2, &prog.star_functions, &ctx.star_functions);
        try copyStringSetWithOwnedKeys(a2, &prog.ambiguous_star_functions, &ctx.ambiguous_star_functions);
        {
            var rit = ctx.runtime_star_builtin_fns.iterator();
            while (rit.next()) |e| if (!ctx.star_builtin_fns.contains(e.key_ptr.*)) try ctx.star_builtin_fns.put(ctx.a, e.key_ptr.*, e.value_ptr.*);
            var rvit = ctx.runtime_star_builtin_vars.iterator();
            while (rvit.next()) |e| if (!ctx.star_builtin_vars.contains(e.key_ptr.*)) try ctx.star_builtin_vars.put(ctx.a, e.key_ptr.*, e.value_ptr.*);
        }
        try copyStringMapWithOwnedKeys(u32, a2, &prog.star_builtin_fns, &ctx.star_builtin_fns);
        try copyStringMapWithOwnedKeys(u32, a2, &prog.star_builtin_vars, &ctx.star_builtin_vars);
    }
    const forward_rules = try ctx.forward_rules.toOwnedSlice(a2);
    ctx.deinitScopes(a2);
    return .{
        .prog = prog,
        .forward_rules = forward_rules,
    };
}

/// `@use` and `@forward` come before other rules. The official CLI finds a
/// late one when it parses, before any `@import` above it loads.
fn checkModuleRulePlacement(ctx: *Ctx, raw: []const u32) ResolveError!void {
    if (isPlainCssStylesheetPath(ctx.module_path)) return;
    var locked = false;
    for (raw) |u| {
        const n = ctx.ast.getNode(@fromBackingInt(@intCast(u)));
        if (locked and (n.tag == .stmt_use or n.tag == .stmt_forward)) {
            error_format.setContextMessage(if (n.tag == .stmt_use)
                "@use rules must be written before any other rules."
            else
                "@forward rules must be written before any other rules.");
            // The rule, without its `;`.
            const ends_with_semicolon = n.span_end > n.span_start and n.span_end <= ctx.ast.source.len and ctx.ast.source[n.span_end - 1] == ';';
            error_format.recordErrorSpanIfUnset(n.span_start, if (ends_with_semicolon) n.span_end - 1 else n.span_end, 0);
            return error.SassError;
        }
        if (!module_directive.topLevelStmtKeepsModuleDirectiveOpen(ctx.ast, ctx.pool, n)) locked = true;
    }
}

fn patchLocalModuleRefs(prog: *ResolvedProgram, module_id: u32) void {
    for (prog.call_exprs.items) |*c| {
        if (c.callee_module == local_module_id_sentinel) c.callee_module = module_id;
    }
    for (prog.include_stmts.items) |*inc| {
        if (inc.callee_module == local_module_id_sentinel) inc.callee_module = module_id;
    }
    for (prog.cross_var_refs.items) |*ref| {
        if (ref.module_id == local_module_id_sentinel) ref.module_id = module_id;
    }
}

const module_exports = @import("module_exports.zig");
const buildModuleExports = module_exports.buildModuleExports;
const applyConfigTarget = module_exports.applyConfigTarget;
const applyUseOrForwardConfig = module_exports.applyUseOrForwardConfig;

const module_loader = @import("module_loader.zig");

fn resolveEntryAst(self: *ModuleResolver, ast: *const ast_flat.Ast, entry_path: []const u8) ResolveError!u32 {
    return module_loader.resolveEntryAst(self, ast, entry_path, resolveParsedModule);
}

fn resolveUserModule(self: *ModuleResolver, from_path: []const u8, url: []const u8) ResolveError!u32 {
    const id = try module_loader.resolveUserModule(self, from_path, url, resolveParsedModule);
    if (self.records_ptr.items[id].prog.loads_css) self.loads_css = true;
    return id;
}

fn resolveParsedModule(self: *ModuleResolver, ast: *const ast_flat.Ast, module_path: []const u8) ResolveError!u32 {
    if (self.id_by_path_ptr.get(module_path)) |id| {
        // Another entry loaded this one.
        if (id < self.entry_records_baseline) try module_loader.repeatWarnings(self, module_path, "root stylesheet", self.records_ptr.items[id].deprecations);
        return id;
    }
    if (isVisiting(self, module_path)) return error.UsermoduleCircular;
    try self.visiting.append(self.meta, module_path);
    defer _ = self.visiting.pop();

    // CLI-FIX-E Step 2c+: error stack frame push/pop. entry resolve is on the first push
    // label="root stylesheet", imported (= parent frame is already stacked) is label="@use".
    // dart distinguishes between @use/@forward/@import, but in Phase 1 it is fixed to @use (most callsites are @use),
    // Scheduled to be distinguished in subsequent phases. Even if the resolve is successful, pop it and return the stack to empty.
    // (stack represents only active resolve chain). In the case of an error, use the catch path of the driver.
    // Flush with clearErrorContext after reading stack.
    const _label: []const u8 = if (error_format.error_state.error_stack_len == 0) "root stylesheet" else self.load_label;
    error_format.pushFrame(module_path, ast.source, _label);
    defer error_format.popFrame();

    // Records that other entries take over keep what they warn of.
    var recorder: deprecation_mod.DeprecationRecorder = .{ .alloc = self.records_alloc, .once = .empty };
    const outer_recorder = deprecation_mod.swapActiveRecorder(null);
    const records_warnings = self.config_unsafe != null and (if (self.deprecation_opts) |opts| !opts.quiet else false);
    recorder.outer = outer_recorder;
    _ = deprecation_mod.swapActiveRecorder(if (records_warnings) &recorder else outer_recorder);
    defer _ = deprecation_mod.swapActiveRecorder(outer_recorder);

    const t_single = perf.timeBegin();
    var tmp = try resolveSingleAst(self.prog_arena_alloc, ast, self.pool, module_path, self, &self.static_eval_store, self.color_pool);
    perf.timeEnd(.resolve_single_ast_ns, t_single);
    const module_id: u32 = @intCast(self.records_ptr.items.len);
    patchLocalModuleRefs(&tmp.prog, module_id);
    const t_exports = perf.timeBegin();
    defer perf.timeEnd(.resolve_exports_build_ns, t_exports);
    var exports = buildModuleExports(self.records_alloc, &tmp.prog, module_id, tmp.forward_rules, self) catch |err| {
        tmp.prog.deinit();
        return err;
    };
    {
        const a = tmp.prog.arena.allocator();
        try copyStringMapWithOwnedKeys(CallableTarget, a, &tmp.prog.exported_mixins, &exports.mixins);
        try copyStringSetWithOwnedKeys(a, &tmp.prog.ambiguous_export_mixins, &exports.ambiguous_mixins);
        try copyStringMapWithOwnedKeys(CallableTarget, a, &tmp.prog.exported_functions, &exports.functions);
        try copyStringSetWithOwnedKeys(a, &tmp.prog.ambiguous_export_functions, &exports.ambiguous_functions);
        try copyStringMapWithOwnedKeys(u32, a, &tmp.prog.exported_builtin_fns, &exports.builtin_functions);
        try copyStringMapWithOwnedKeys(u32, a, &tmp.prog.exported_builtin_vars, &exports.builtin_vars);
        try copyStringMapWithOwnedKeys(VarTarget, a, &tmp.prog.exported_vars, &exports.vars);
        try copyStringSetWithOwnedKeys(a, &tmp.prog.ambiguous_export_vars, &exports.ambiguous_vars);
        try copyStringMapWithOwnedKeys(VarTarget, a, &tmp.prog.exported_default_vars, &exports.default_vars);
        try copyStringMapWithOwnedKeys(VarTarget, a, &tmp.prog.exported_default_vars, &exports.private_default_vars);
        try copyStringSetWithOwnedKeys(a, &tmp.prog.ambiguous_export_default_vars, &exports.ambiguous_default_vars);
    }
    const key = self.records_alloc.dupe(u8, module_path) catch |err| {
        exports.deinit(self.records_alloc);
        tmp.prog.deinit();
        return err;
    };

    if (stack_guard.limitReached()) {
        exports.deinit(self.records_alloc);
        tmp.prog.deinit();
        return error.OutOfMemory;
    }
    self.records_ptr.append(self.records_alloc, .{
        .path = key,
        .prog = tmp.prog,
        .exports = exports,
        .deprecations = recorder.items.items,
    }) catch |err| {
        exports.deinit(self.records_alloc);
        tmp.prog.deinit();
        return err;
    };
    errdefer {
        var popped = self.records_ptr.pop().?;
        popped.exports.deinit(self.records_alloc);
        popped.prog.deinit();
    }
    try self.id_by_path_ptr.put(self.records_alloc, key, module_id);
    return module_id;
}

const bundle_builder = @import("bundle_builder.zig");
const buildResolvedBundleFromResolver = bundle_builder.buildResolvedBundleFromResolver;

fn resolveSingleBundleImpl(
    allocator: std.mem.Allocator,
    ast: *const ast_flat.Ast,
    intern_pool: *InternPool,
    color_pool: ?*value_mod.ColorPool,
) ResolveError!ResolvedBundle {
    const t = perf.timeBegin();
    defer perf.timeEnd(.phase_resolve_ns, t);
    perf.note(.resolve_program);
    var meta_arena = std.heap.ArenaAllocator.init(allocator);
    defer meta_arena.deinit();
    var single_static_eval_lists: std.ArrayListUnmanaged([]const value_mod.Value) = .empty;
    // Shared static-eval Value pool storage (P4 c3 retry A.2): pointer stabilization with heap alloc,
    // Transfer ownership to bundle when bundle construction is successful, free with MR.deinitAll when construction fails.
    const shared_pools = try allocator.create(SharedValuePoolStorage);
    shared_pools.* = .{};
    var mr: ModuleResolver = .{
        .alloc = allocator,
        .meta = meta_arena.allocator(),
        .pool = intern_pool,
        .color_pool = color_pool,
        .records_alloc = meta_arena.allocator(),
        .prog_arena_alloc = allocator,
        .static_eval_store = StaticEvalListStore.initOwned(meta_arena.allocator(), &single_static_eval_lists),
        // SAFETY: Set by `bindRecordsToSelf` or `bindRecordsToPersistent` before any read.
        .records_ptr = undefined,
        // SAFETY: Set by `bindRecordsToSelf` or `bindRecordsToPersistent` before any read.
        .id_by_path_ptr = undefined,
        // SAFETY: Set by `bindRecordsToSelf` or `bindRecordsToPersistent` before any read.
        .import_origins_ptr = undefined,
        .shared_value_pools = shared_pools,
        .shared_value_pools_alloc = allocator,
        .owns_shared_value_pools = true,
    };
    bindRecordsToSelf(&mr);
    var ok = false;
    defer if (!ok) deinitAll(&mr);

    const root_id = try resolveParsedModule(&mr, ast, "");
    var bundle = try buildResolvedBundleFromResolver(allocator, &mr, root_id);
    // Success path: Transfer ownership of shared pool storage to bundle.
    bundle.shared_value_pools = mr.shared_value_pools;
    bundle.shared_value_pools_alloc = mr.shared_value_pools_alloc;
    bundle.owns_shared_value_pools = true;
    mr.owns_shared_value_pools = false;
    ok = true;
    return bundle;
}

fn resolve(allocator: std.mem.Allocator, ast: *const ast_flat.Ast, intern_pool: *InternPool) ResolveError!ResolvedBundle {
    return resolveSingleBundleImpl(allocator, ast, intern_pool, null);
}

pub fn resolveWithColorPool(
    allocator: std.mem.Allocator,
    ast: *const ast_flat.Ast,
    intern_pool: *InternPool,
    color_pool: *value_mod.ColorPool,
) ResolveError!ResolvedBundle {
    return resolveSingleBundleImpl(allocator, ast, intern_pool, color_pool);
}

fn resolveWithEntryPathImpl(
    allocator: std.mem.Allocator,
    ast: *const ast_flat.Ast,
    intern_pool: *InternPool,
    entry_path: []const u8,
    load_paths: []const []const u8,
    color_pool: ?*value_mod.ColorPool,
    source_cache: ?*source_cache_mod.SharedSourceCache,
    ast_cache: ?*ast_cache_mod.ParsedAstCache,
    persistent_ctx: ?PersistentResolveContext,
    deprecation_opts: ?*deprecation_mod.DeprecationOpts,
    preamble_store: ?*PreambleCheckpointStore,
    budget: ?*resource_budget.ResourceBudget,
    /// The modules it uses may have been loaded, and their variables set,
    /// before this runs.
    loads_css: bool,
) ResolveError!ResolvedBundle {
    const t = perf.timeBegin();
    defer perf.timeEnd(.phase_resolve_ns, t);
    perf.note(.resolve_program);
    var meta_arena = std.heap.ArenaAllocator.init(allocator);
    defer meta_arena.deinit();
    const records_alloc: std.mem.Allocator = if (persistent_ctx) |ps|
        ps.records_arena.allocator()
    else
        meta_arena.allocator();
    // child_allocator: persistent in prog.arena uses c_allocator (long-lived).
    // If arena_alloc is passed, it will be wiped by reset at the end of entry.
    const prog_arena_alloc: std.mem.Allocator = if (persistent_ctx) |ps|
        ps.alloc
    else
        allocator;
    var single_static_eval_lists: std.ArrayListUnmanaged([]const value_mod.Value) = .empty;
    const sel_store: StaticEvalListStore = if (persistent_ctx) |ps|
        StaticEvalListStore.initBorrowed(ps.records_arena.allocator(), ps.static_eval_lists)
    else
        StaticEvalListStore.initOwned(meta_arena.allocator(), &single_static_eval_lists);
    // Shared static-eval Value pool storage (P4 c3 retry A.2):
    // persistent: Owned by PersistentResolverState (shared across entries).
    // single-entry: stabilize pointer with heap alloc and transfer ownership to bundle.
    var shared_pools_owned: bool = false;
    const shared_pools_alloc: std.mem.Allocator = if (persistent_ctx) |ps| ps.alloc else allocator;
    const shared_pools_ptr: *SharedValuePoolStorage = if (persistent_ctx) |ps|
        ps.shared_value_pools
    else blk: {
        const p = try allocator.create(SharedValuePoolStorage);
        p.* = .{};
        shared_pools_owned = true;
        break :blk p;
    };
    var mr: ModuleResolver = .{
        .alloc = allocator,
        .meta = meta_arena.allocator(),
        .pool = intern_pool,
        .color_pool = color_pool,
        .load_paths = load_paths,
        .source_cache = source_cache,
        .ast_cache = ast_cache,
        .deprecation_opts = deprecation_opts,
        .budget = budget,
        .records_alloc = records_alloc,
        .prog_arena_alloc = prog_arena_alloc,
        .static_eval_store = sel_store,
        // SAFETY: Set by `bindRecordsToSelf` or `bindRecordsToPersistent` before any read.
        .records_ptr = undefined,
        // SAFETY: Set by `bindRecordsToSelf` or `bindRecordsToPersistent` before any read.
        .id_by_path_ptr = undefined,
        // SAFETY: Set by `bindRecordsToSelf` or `bindRecordsToPersistent` before any read.
        .import_origins_ptr = undefined,
        .loads_css = loads_css,
        .configured_at_run = loads_css,
        .shared_value_pools = shared_pools_ptr,
        .shared_value_pools_alloc = shared_pools_alloc,
        .owns_shared_value_pools = shared_pools_owned,
    };
    if (persistent_ctx) |ps| {
        bindRecordsToPersistent(&mr, ps.records, ps.id_by_path, ps.import_origins);
        mr.config_unsafe = ps.config_unsafe;
        mr.entry_unsafe = ps.entry_unsafe;
        mr.shared_configurable = ps.shared_configurable;
    } else {
        bindRecordsToSelf(&mr);
        // Import-preamble checkpointing applies only to the non-persistent
        // route: its capture/fork prefix seeding assumes per-entry pools,
        // origins and static-eval stores that start empty.
        mr.preamble_store = preamble_store;
    }
    // In cross-entry persistent mode, the module of the prior entry is treated as "unloaded" for this entry.
    // Get the baseline before resolveEntryAst and use it in the "already loaded" judgment of `@use ... with`.
    mr.entry_records_baseline = @intCast(mr.records_ptr.items.len);
    var ok = false;
    defer if (!ok) deinitAll(&mr);

    const t_entry = perf.timeBegin();
    const root_id = try resolveEntryAst(&mr, ast, entry_path);
    perf.timeEnd(.resolve_entry_ast_ns, t_entry);
    var bundle = try buildResolvedBundleFromResolver(allocator, &mr, root_id);
    if (persistent_ctx != null) bundle.persistent_modules = true;
    // Success path: Transfer ownership of shared pool storage to bundle (single-entry only).
    // persistent means PS continues to own it, bundle.owns_shared_value_pools = false;
    bundle.shared_value_pools = mr.shared_value_pools;
    bundle.shared_value_pools_alloc = mr.shared_value_pools_alloc;
    bundle.owns_shared_value_pools = mr.owns_shared_value_pools;
    mr.owns_shared_value_pools = false;
    ok = true;
    return bundle;
}

fn resolveWithEntryPath(
    allocator: std.mem.Allocator,
    ast: *const ast_flat.Ast,
    intern_pool: *InternPool,
    entry_path: []const u8,
    load_paths: []const []const u8,
) ResolveError!ResolvedBundle {
    return resolveWithEntryPathImpl(allocator, ast, intern_pool, entry_path, load_paths, null, null, null, null, null, null, null, false);
}

pub fn resolveWithEntryPathAndColorPool(
    allocator: std.mem.Allocator,
    ast: *const ast_flat.Ast,
    intern_pool: *InternPool,
    entry_path: []const u8,
    load_paths: []const []const u8,
    color_pool: *value_mod.ColorPool,
) ResolveError!ResolvedBundle {
    return resolveWithEntryPathImpl(allocator, ast, intern_pool, entry_path, load_paths, color_pool, null, null, null, null, null, null, false);
}

pub fn resolveWithEntryPathColorPoolCachesAndPersistent(
    allocator: std.mem.Allocator,
    ast: *const ast_flat.Ast,
    intern_pool: *InternPool,
    entry_path: []const u8,
    load_paths: []const []const u8,
    color_pool: *value_mod.ColorPool,
    source_cache: ?*source_cache_mod.SharedSourceCache,
    ast_cache: ?*ast_cache_mod.ParsedAstCache,
    persistent_ctx: ?PersistentResolveContext,
    deprecation_opts: ?*deprecation_mod.DeprecationOpts,
    preamble_store: ?*PreambleCheckpointStore,
    budget: ?*resource_budget.ResourceBudget,
) ResolveError!ResolvedBundle {
    return resolveWithEntryPathImpl(allocator, ast, intern_pool, entry_path, load_paths, color_pool, source_cache, ast_cache, persistent_ctx, deprecation_opts, preamble_store, budget, false);
}

/// Resolves a module that `meta.load-css()` loads while the compilation runs.
pub fn resolveForLoadCss(
    allocator: std.mem.Allocator,
    ast: *const ast_flat.Ast,
    intern_pool: *InternPool,
    entry_path: []const u8,
    load_paths: []const []const u8,
    color_pool: *value_mod.ColorPool,
    deprecation_opts: ?*deprecation_mod.DeprecationOpts,
    budget: ?*resource_budget.ResourceBudget,
) ResolveError!ResolvedBundle {
    return resolveWithEntryPathImpl(allocator, ast, intern_pool, entry_path, load_paths, color_pool, null, null, null, deprecation_opts, null, budget, true);
}

fn parseAndResolve(allocator: std.mem.Allocator, source: []const u8) !ResolvedBundle {
    // Scratch arena: owns InternPool + parse allocations. Defer runs last so ast/parser/lexer deinit first.
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    var lexer = lexer_mod.Lexer.init(a, source);
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    var pool = try InternPool.init(a);
    var parser = parser_mod.Parser.init(a, &pool, tokens, source);
    defer parser.deinit();
    var ast = try parser.parse();
    defer ast.deinit();

    return try resolve(allocator, &ast, &pool);
}

fn parseAndResolveWithPath(
    allocator: std.mem.Allocator,
    source: []const u8,
    entry_path: []const u8,
) !ResolvedBundle {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    const is_plain_css_source = if (syntax_override_mod.get()) |over|
        over == .css
    else
        std.mem.endsWith(u8, entry_path, ".css");
    var lexer = if (is_plain_css_source)
        lexer_mod.Lexer.initPlainCss(a, source)
    else
        lexer_mod.Lexer.init(a, source);
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    var pool = try InternPool.init(a);
    var parser = parser_mod.Parser.init(a, &pool, tokens, source);
    defer parser.deinit();
    var ast = try parser.parse();
    defer ast.deinit();

    return try resolveWithEntryPath(allocator, &ast, &pool, entry_path, &.{});
}

test "minimal rule + declaration" {
    var bundle = try parseAndResolve(std.testing.allocator, ".a { color: red; }");
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    try std.testing.expectEqual(@as(usize, 1), pr.rule_stmts.items.len);
    try std.testing.expectEqual(@as(usize, 1), pr.decl_stmts.items.len);
}

test "mixin + include name" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\@mixin m() { color: red; }
        \\.a { @include m; }
    );
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    try std.testing.expect(pr.mixin_names.get("m") != null);
    try std.testing.expectEqual(@as(usize, 1), pr.include_stmts.items.len);
}

test "interpolation in selector text resolves to dynamic rule" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\.a-#{1} { x: y; }
    );
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    try std.testing.expectEqual(@as(usize, 1), pr.rule_stmts.items.len);
    try std.testing.expect(pr.rule_stmts.items[0].selector_kind == .dynamic);
    try std.testing.expect(pr.rule_stmts.items[0].dynamic_parts_count > 0);
}

test "include arg: nested comma-list keeps space-list children" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\@mixin m($v) { --x: #{$v}; }
        \\.a { @include m((0 0.5em 1em -0.125em, 0 0px 0 1px)); }
    );
    defer bundle.deinit();
    const pr = &bundle.modules[0];

    try std.testing.expectEqual(@as(usize, 1), pr.include_stmts.items.len);
    const inc = pr.include_stmts.items[0];
    try std.testing.expectEqual(@as(u32, 1), inc.arg_count);

    const arg_expr = pr.call_args.items[inc.arg_start];
    try std.testing.expect(pr.exprs.items[arg_expr].kind == .list);
    const outer = pr.list_exprs.items[pr.exprs.items[arg_expr].payload];
    try std.testing.expect(outer.separator == .comma);
    try std.testing.expect(!outer.bracketed);
    try std.testing.expectEqual(@as(u32, 2), outer.elem_count);

    const lhs = pr.list_elems.items[outer.elem_start];
    const rhs = pr.list_elems.items[outer.elem_start + 1];
    try std.testing.expect(pr.exprs.items[lhs].kind == .list);
    try std.testing.expect(pr.exprs.items[rhs].kind == .list);

    const lhs_list = pr.list_exprs.items[pr.exprs.items[lhs].payload];
    const rhs_list = pr.list_exprs.items[pr.exprs.items[rhs].payload];
    try std.testing.expect(lhs_list.separator == .space);
    try std.testing.expect(rhs_list.separator == .space);
    try std.testing.expect(!lhs_list.bracketed);
    try std.testing.expect(!rhs_list.bracketed);
    try std.testing.expectEqual(@as(u32, 4), lhs_list.elem_count);
    try std.testing.expectEqual(@as(u32, 4), rhs_list.elem_count);
}

test "list literal: empty paren list resolves to undecided separator" {
    var bundle = try parseAndResolve(std.testing.allocator, ".a { b: (); }");
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    const decl = pr.decl_stmts.items[0];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.list, ex.kind);
    const l = pr.list_exprs.items[ex.payload];
    try std.testing.expect(l.separator == .undecided);
    try std.testing.expect(!l.bracketed);
    try std.testing.expectEqual(@as(u32, 0), l.elem_count);
}

test "list literal: single bracketed scalar resolves to undecided separator" {
    var bundle = try parseAndResolve(std.testing.allocator, ".a { b: [1]; }");
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    const decl = pr.decl_stmts.items[0];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.list, ex.kind);
    const l = pr.list_exprs.items[ex.payload];
    try std.testing.expect(l.separator == .undecided);
    try std.testing.expect(l.bracketed);
    try std.testing.expectEqual(@as(u32, 1), l.elem_count);
}

test "list literal: single bracketed scalar with trailing comma resolves to comma separator" {
    var bundle = try parseAndResolve(std.testing.allocator, ".a { b: [1,]; }");
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    const decl = pr.decl_stmts.items[0];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.list, ex.kind);
    const l = pr.list_exprs.items[ex.payload];
    try std.testing.expect(l.separator == .comma);
    try std.testing.expect(l.bracketed);
    try std.testing.expectEqual(@as(u32, 1), l.elem_count);
}

test "list literal: single bracketed nested list keeps comma outer separator" {
    var bundle = try parseAndResolve(std.testing.allocator, ".a { b: [1 2]; }");
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    const decl = pr.decl_stmts.items[0];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.list, ex.kind);
    const outer = pr.list_exprs.items[ex.payload];
    try std.testing.expect(outer.separator == .comma);
    try std.testing.expect(outer.bracketed);
    try std.testing.expectEqual(@as(u32, 1), outer.elem_count);

    const child = pr.list_elems.items[outer.elem_start];
    try std.testing.expectEqual(ExprKind.list, pr.exprs.items[child].kind);
    const inner = pr.list_exprs.items[pr.exprs.items[child].payload];
    try std.testing.expect(inner.separator == .space);
}

test "slash expr: literal numbers resolve as slash-list" {
    var bundle = try parseAndResolve(std.testing.allocator, ".a { b: 255 / 0.5; }");
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    const decl = pr.decl_stmts.items[0];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.list, ex.kind);
    const l = pr.list_exprs.items[ex.payload];
    try std.testing.expect(l.separator == .slash);
    try std.testing.expectEqual(@as(u32, 2), l.elem_count);
}

test "slash expr: variable rhs stays division" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\$x: 2;
        \\.a { b: 10 / $x; }
    );
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    const decl = pr.decl_stmts.items[0];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.binary, ex.kind);
    const b = pr.binary_exprs.items[ex.payload];
    try std.testing.expectEqual(BinOp.div, b.op);
}

test "slash expr: chained literal numbers flatten slash-list" {
    var bundle = try parseAndResolve(std.testing.allocator, ".a { b: 1 / 2 / 3; }");
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    const decl = pr.decl_stmts.items[0];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.list, ex.kind);
    const l = pr.list_exprs.items[ex.payload];
    try std.testing.expect(l.separator == .slash);
    try std.testing.expectEqual(@as(u32, 3), l.elem_count);
}

test "rgb modern slash syntax keeps alpha as slash-list in channel tail" {
    var bundle = try parseAndResolve(std.testing.allocator, ".a { b: rgb(10 20 30 / 0.4); }");
    defer bundle.deinit();
    const pr = &bundle.modules[0];
    const decl = pr.decl_stmts.items[0];
    const root = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.builtin_call, root.kind);
    const call = pr.builtin_calls.items[root.payload];
    try std.testing.expectEqual(@as(u32, 1), call.arg_count);

    const arg_expr = pr.call_args.items[call.arg_start];
    try std.testing.expectEqual(ExprKind.list, pr.exprs.items[arg_expr].kind);
    const outer = pr.list_exprs.items[pr.exprs.items[arg_expr].payload];
    try std.testing.expect(outer.separator == .space);
    try std.testing.expectEqual(@as(u32, 3), outer.elem_count);

    const tail_expr = pr.list_elems.items[outer.elem_start + 2];
    try std.testing.expectEqual(ExprKind.list, pr.exprs.items[tail_expr].kind);
    const tail = pr.list_exprs.items[pr.exprs.items[tail_expr].payload];
    try std.testing.expect(tail.separator == .slash);
    try std.testing.expectEqual(@as(u32, 2), tail.elem_count);
}

fn touchTmpFile(tmp_dir: *std.testing.TmpDir, rel_path: []const u8) !void {
    if (std.fs.path.dirname(rel_path)) |parent| {
        try tmp_dir.dir.createDirPath(zsass_io.io, parent);
    }
    const f = try tmp_dir.dir.createFile(zsass_io.io, rel_path, .{});
    f.close(zsass_io.io);
}

fn writeTmpFileAll(tmp_dir: *std.testing.TmpDir, rel_path: []const u8, bytes: []const u8) !void {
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

test "resolveUserModulePath allows css fallback for bare @use urls" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try touchTmpFile(&tmp_dir, "fixtures/podll-only-css.css");

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const fixtures_dir = try std.fs.path.join(allocator, &.{ tmp_path, "fixtures" });
    defer allocator.free(fixtures_dir);

    const load_paths = [_][]const u8{fixtures_dir};
    const resolved = try resolveUserModulePath(allocator, "/virtual/input.scss", "podll-only-css", &load_paths, .{});
    try std.testing.expect(resolved != null);
    defer allocator.free(resolved.?);
    try std.testing.expect(std.mem.endsWith(u8, resolved.?, "fixtures/podll-only-css.css"));
}

test "resolveUserModulePath keeps Sass-first ordering over css fallback" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try touchTmpFile(&tmp_dir, "fixtures/_podll-priority.scss");
    try touchTmpFile(&tmp_dir, "fixtures/podll-priority.css");

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const fixtures_dir = try std.fs.path.join(allocator, &.{ tmp_path, "fixtures" });
    defer allocator.free(fixtures_dir);

    const load_paths = [_][]const u8{fixtures_dir};
    const resolved = try resolveUserModulePath(allocator, "/virtual/input.scss", "podll-priority", &load_paths, .{});
    try std.testing.expect(resolved != null);
    defer allocator.free(resolved.?);
    try std.testing.expect(std.mem.endsWith(u8, resolved.?, "fixtures/_podll-priority.scss"));
}

test "resolveSassModulePathOnly ignores css fallback for @import expansion path" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try touchTmpFile(&tmp_dir, "fixtures/podll-import-css-only.css");

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const fixtures_dir = try std.fs.path.join(allocator, &.{ tmp_path, "fixtures" });
    defer allocator.free(fixtures_dir);

    const load_paths = [_][]const u8{fixtures_dir};
    const resolved = try test_only_path_resolver.resolveSassModulePathOnly(allocator, "/virtual/input.scss", "podll-import-css-only", &load_paths);
    try std.testing.expect(resolved == null);
}

test "resolveSassImportPathOnly prefers import-only candidates" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try touchTmpFile(&tmp_dir, "fixtures/_podll-import-priority.scss");
    try touchTmpFile(&tmp_dir, "fixtures/_podll-import-priority.import.scss");

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const fixtures_dir = try std.fs.path.join(allocator, &.{ tmp_path, "fixtures" });
    defer allocator.free(fixtures_dir);

    const load_paths = [_][]const u8{fixtures_dir};
    const resolved = try test_only_path_resolver.resolveSassImportPathOnly(allocator, "/virtual/input.scss", "podll-import-priority", &load_paths);
    try std.testing.expect(resolved != null);
    defer allocator.free(resolved.?);
    try std.testing.expect(std.mem.endsWith(u8, resolved.?, "_podll-import-priority.import.scss"));
}

test "resolveImportModulePathWithPolicy allows css fallback for bare @import" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try touchTmpFile(&tmp_dir, "fixtures/podll-import-css-only.css");

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const fixtures_dir = try std.fs.path.join(allocator, &.{ tmp_path, "fixtures" });
    defer allocator.free(fixtures_dir);

    const load_paths = [_][]const u8{fixtures_dir};
    const resolved = try resolveImportModulePathWithPolicy(
        allocator,
        "/virtual/input.scss",
        "podll-import-css-only",
        &load_paths,
        true,
        .{},
    );
    try std.testing.expect(resolved != null);
    defer allocator.free(resolved.?);
    try std.testing.expect(std.mem.endsWith(u8, resolved.?, "fixtures/podll-import-css-only.css"));
}

test "resolveImportModulePathWithPolicy prefers top-level css over nested index scss" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try touchTmpFile(&tmp_dir, "fixtures/podll-import-priority.css");
    try touchTmpFile(&tmp_dir, "fixtures/index/podll-import-priority.scss");

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const fixtures_dir = try std.fs.path.join(allocator, &.{ tmp_path, "fixtures" });
    defer allocator.free(fixtures_dir);

    const load_paths = [_][]const u8{fixtures_dir};
    const resolved = try resolveImportModulePathWithPolicy(
        allocator,
        "/virtual/input.scss",
        "podll-import-priority",
        &load_paths,
        true,
        .{},
    );
    try std.testing.expect(resolved != null);
    defer allocator.free(resolved.?);
    try std.testing.expect(std.mem.endsWith(u8, resolved.?, "fixtures/podll-import-priority.css"));
}

test "nested @import keeps imported function local to the rule scope" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "_other.scss",
        \\@function d() {@return e}
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\a { @import "other"; }
        \\b { c: d(); }
    , entry_path);
    defer bundle.deinit();

    const pr = &bundle.modules[bundle.root_index];
    try std.testing.expect(pr.decl_stmts.items.len >= 1);
    const decl = pr.decl_stmts.items[pr.decl_stmts.items.len - 1];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.call, ex.kind);
    const call = pr.call_exprs.items[ex.payload];
    try std.testing.expect(call.callee_is_css);
    try std.testing.expect(call.callee_name != .none);
}

test "import child module keeps its own @forward head even when parent lock is closed" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const entry_src =
        \\$a: configured;
        \\@import "midstream";
    ;
    try writeTmpFileAll(&tmp_dir, "_midstream.scss",
        \\@forward "upstream";
    );
    try writeTmpFileAll(&tmp_dir, "_upstream.scss",
        \\$a: original !default;
        \\b { c: $a; }
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator, entry_src, entry_path);
    defer bundle.deinit();
    try std.testing.expect(bundle.modules.len >= 2);
}

test "@imported callable default keeps defining file @use namespace" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "_defs.scss",
        \\@use "sass:map";
        \\@function keys-default($m: (a: 1), $keys: map.keys($m)) {
        \\  @return $keys;
        \\}
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\@import "defs";
        \\.x { y: keys-default(); }
    , entry_path);
    defer bundle.deinit();

    const root = &bundle.modules[bundle.root_index];
    try std.testing.expect(root.functions.items.len >= 1);
    try std.testing.expect(root.functions.items[0].defaults.len >= 2);
    const default_expr = root.functions.items[0].defaults[1] orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(ExprKind.builtin_call, root.exprs.items[default_expr].kind);
}

test "unused callable body defers missing namespace function error" {
    var bundle = try parseAndResolveWithPath(std.testing.allocator,
        \\@mixin unused() {
        \\  a: list.join((a), (b));
        \\}
        \\.x { y: z; }
    , "/virtual/entry.scss");
    defer bundle.deinit();

    const root = &bundle.modules[bundle.root_index];
    var found = false;
    for (root.exprs.items) |expr| {
        if (expr.kind == .sass_error) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "@use without entry path returns module base path missing" {
    try std.testing.expectError(error.UsermoduleBasePathMissing, parseAndResolve(std.testing.allocator,
        \\@use "theme";
    ));
}

test "@forward builtin module works without entry path" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\@forward "sass:math";
    );
    defer bundle.deinit();

    const root = &bundle.modules[bundle.root_index];
    try std.testing.expectEqual(@as(usize, 1), bundle.modules.len);
    try std.testing.expect(root.exported_builtin_fns.count() != 0);
}

test "@import without entry path returns module base path missing" {
    try std.testing.expectError(error.UsermoduleBasePathMissing, parseAndResolve(std.testing.allocator,
        \\@import "theme";
    ));
}

test "@import inside mixin body is SassError" {
    try std.testing.expectError(error.SassError, parseAndResolveWithPath(std.testing.allocator,
        \\@mixin m() {
        \\  @import "other";
        \\}
    , "/virtual/entry.scss"));
}

test "@function nested declaration is SassError" {
    try std.testing.expectError(error.SassError, parseAndResolveWithPath(std.testing.allocator,
        \\@function test() {
        \\  @if (false) {
        \\    @return 0;
        \\  } @else {
        \\    opacity: 1;
        \\  }
        \\}
    , "/virtual/entry.scss"));
}

test "nested property rule rejects nested style rule body" {
    try std.testing.expectError(error.SassError, parseAndResolve(std.testing.allocator,
        \\a {
        \\  display: block
        \\
        \\  b {
        \\    c {
        \\      foo: bar;
        \\    }
        \\  }
        \\}
    ));
}

test "@import missing file is SassError" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    try std.testing.expectError(error.SassError, parseAndResolveWithPath(allocator,
        \\@import "missing";
    , entry_path));
}

test "defaultNamespaceForUse strips dotted suffix and leading underscore" {
    try std.testing.expectEqualStrings("other", defaultNamespaceForUse("other.scss"));
    try std.testing.expectEqualStrings("other", defaultNamespaceForUse("other.foo.bar.scss"));
    try std.testing.expectEqualStrings("other", defaultNamespaceForUse("_other.foo.sass"));
    try std.testing.expectEqualStrings("theme", defaultNamespaceForUse("theme?rev=1"));
    try std.testing.expectEqualStrings("theme", defaultNamespaceForUse("dir/theme#x"));
    try std.testing.expectEqualStrings("theme", defaultNamespaceForUse("pkg:theme"));
}

test "@use with arithmetic expression lowers to config seed" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "_theme.scss",
        \\$spacing: 0px !default;
        \\.theme { gap: $spacing; }
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\$scale: 3;
        \\@use "theme" with ($spacing: 1px * $scale);
    , entry_path);
    defer bundle.deinit();

    try std.testing.expectEqual(@as(usize, 1), bundle.config_seeds.len);
    const seed = bundle.config_seeds[0];
    try std.testing.expectEqual(@as(value_mod.ValueKind, .number), seed.value.kind());
    try std.testing.expectEqual(@as(f64, 3.0), seed.value.asF64(bundle.modules[bundle.root_index].value_number_pool));
    try std.testing.expect(seed.value.unitId(bundle.modules[bundle.root_index].value_number_pool) != .none);
}

test "@charset keeps module directive head open for later @use with config" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "_theme.scss",
        \\$spacing: 0px !default;
        \\.theme { gap: $spacing; }
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\@charset "UTF-8";
        \\@use "theme" with ($spacing: 3px);
    , entry_path);
    defer bundle.deinit();

    try std.testing.expectEqual(@as(usize, 1), bundle.config_seeds.len);
    try std.testing.expectEqual(@as(value_mod.ValueKind, .number), bundle.config_seeds[0].value.kind());
    try std.testing.expectEqual(@as(f64, 3.0), bundle.config_seeds[0].value.asF64(bundle.modules[bundle.root_index].value_number_pool));
}

test "@use after @import is rejected" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "plain.css", ".plain {}\n");
    try writeTmpFileAll(&tmp_dir, "_theme.scss",
        \\$spacing: 0px !default;
        \\.theme { gap: $spacing; }
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    try std.testing.expectError(error.SassError, parseAndResolveWithPath(allocator,
        \\@import "plain.css";
        \\@use "theme" with ($spacing: 4px);
    , entry_path));
}

test "legacy variable-exists in imported top-level if folds false before resolving branch body" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "_child.scss",
        \\$x: 1 !default;
        \\@if variable-exists(y) {
        \\  $x: $y;
        \\}
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\@import "child";
        \\@mixin m($x: $x) {}
    , entry_path);
    defer bundle.deinit();
    try std.testing.expect(bundle.modules.len >= 1);
}

test "@use after a mixin or function declaration is rejected" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "_theme.scss",
        \\$spacing: 0px !default;
        \\.theme { gap: $spacing; }
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    try std.testing.expectError(error.SassError, parseAndResolveWithPath(allocator,
        \\@mixin noop() {}
        \\@use "theme" with ($spacing: 5px);
    , entry_path));
    try std.testing.expectError(error.SassError, parseAndResolveWithPath(allocator,
        \\@function noop() { @return null; }
        \\@use "theme" with ($spacing: 5px);
    , entry_path));
}

test "lookupUseBinding tells hyphen and underscore apart" {
    var map: std.StringHashMapUnmanaged(UseBinding) = .empty;
    defer map.deinit(std.testing.allocator);
    try map.put(std.testing.allocator, "my_mod", .{ .user_module = 7 });
    try std.testing.expect(lookupUseBinding(&map, "my-mod") == null);
    const got = lookupUseBinding(&map, "my_mod") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u32, 7), got.user_module);
}

test "parseNamespacedVariableAssign detects `ns.$member` form" {
    const parsed = parseNamespacedVariableAssign("math.$max-safe-integer") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("math", parsed.ns);
    try std.testing.expectEqualStrings("max-safe-integer", parsed.member);
}

test "parseNamespacedVariableAssign ignores plain declarations" {
    try std.testing.expect(parseNamespacedVariableAssign("color: red") == null);
    try std.testing.expect(parseNamespacedVariableAssign("ns.$bad*name") == null);
}

test "cross assign slot encode/decode round trip" {
    const encoded = try encodeCrossAssignSlot(17, 23);
    const decoded = decodeCrossAssignSlot(encoded) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u32, 17), decoded.module_id);
    try std.testing.expectEqual(@as(SlotId, 23), decoded.slot);
}

test "decodeCrossAssignSlot returns null for regular local slot" {
    try std.testing.expect(decodeCrossAssignSlot(1234) == null);
}

test "lookupSlotInsensitive treats hyphen and underscore as equal" {
    var map: std.StringHashMapUnmanaged(SlotId) = .empty;
    defer map.deinit(std.testing.allocator);
    try map.put(std.testing.allocator, "my_mod", 42);
    try std.testing.expectEqual(@as(SlotId, 42), lookupSlotInsensitive(&map, "my-mod").?);
}

test "lookupSlotInsensitive keeps mixed alias spelling fallback" {
    var map: std.StringHashMapUnmanaged(SlotId) = .empty;
    defer map.deinit(std.testing.allocator);
    try map.put(std.testing.allocator, "my_mod-name", 42);
    try std.testing.expectEqual(@as(SlotId, 42), lookupSlotInsensitive(&map, "my-mod_name").?);
}

test "lookupSlotInsensitive no-mixed-key fast path covers uniform aliases" {
    var map: std.StringHashMapUnmanaged(SlotId) = .empty;
    defer map.deinit(std.testing.allocator);
    try map.put(std.testing.allocator, "my-mod-name", 42);
    try std.testing.expectEqual(
        @as(SlotId, 42),
        lookupStringMapIdentifierInsensitiveNoMixedKeys(SlotId, &map, "my_mod_name").?,
    );
    try std.testing.expectEqual(
        @as(SlotId, 42),
        lookupStringMapIdentifierInsensitiveNoMixedKeys(SlotId, &map, "my_mod-name").?,
    );
}

test "lookupSlotInsensitive no-mixed-key fast path skips mixed-key scan" {
    var map: std.StringHashMapUnmanaged(SlotId) = .empty;
    defer map.deinit(std.testing.allocator);
    try map.put(std.testing.allocator, "my_mod-name", 42);
    try std.testing.expect(
        lookupStringMapIdentifierInsensitiveNoMixedKeys(SlotId, &map, "my-mod_name") == null,
    );
    try std.testing.expectEqual(@as(SlotId, 42), lookupSlotInsensitive(&map, "my-mod_name").?);
}

test "forward show/hide variable token requires `$` and allows -/_ equivalence" {
    try std.testing.expect(forwardMatchesVarToken("$a", "a"));
    try std.testing.expect(forwardMatchesVarToken("$my_var", "my-var"));
    try std.testing.expect(!forwardMatchesVarToken("a", "a"));
}

test "forward show/hide plain token treats - and _ as equal" {
    try std.testing.expect(forwardMatchesPlainToken("b_a", "b-a"));
    try std.testing.expect(forwardMatchesPlainToken("b-a", "b_a"));
}

test "forward visibility checks operate on exported (prefixed) name" {
    const show = [_][]const u8{"b_a"};
    const hide = [_][]const u8{"a"};
    try std.testing.expect(forwardAllowsPlain("b-a", &show, null));
    try std.testing.expect(forwardAllowsPlain("b-a", null, &hide));
}

test "plain css entry rejects local Sass functions" {
    try std.testing.expectError(error.SassError, parseAndResolveWithPath(std.testing.allocator,
        \\@function a() {@return b}
        \\c { d: a() }
    , "/virtual/plain.css"));
}

test "plain css entry rejects sass-only declaration values" {
    try std.testing.expectError(error.SassError, parseAndResolveWithPath(std.testing.allocator,
        \\a {
        \\  x: index(1 2 3, 1);
        \\}
    , "/virtual/plain.css"));
}

test "plain css entry rejects top-level leading combinator selectors" {
    try std.testing.expectError(error.SassError, parseAndResolveWithPath(std.testing.allocator,
        \\> a { b: c; }
    , "/virtual/plain.css"));
}

test "plain css entry rejects sass variable declarations" {
    try std.testing.expectError(error.SassError, parseAndResolveWithPath(std.testing.allocator,
        \\$var: value;
    , "/virtual/plain.css"));
}

test "plain css entry rejects interpolated import and multi import" {
    try std.testing.expectError(error.SassError, parseAndResolveWithPath(std.testing.allocator,
        \\@import url("foo#{bar}baz");
    , "/virtual/plain.css"));
    try std.testing.expectError(error.SassError, parseAndResolveWithPath(std.testing.allocator,
        \\@import "a", "b";
    , "/virtual/plain.css"));
}

test "plain css custom @function body keeps raw declaration values" {
    var bundle = try parseAndResolveWithPath(std.testing.allocator,
        \\@function --a() {
        \\  result: $b;
        \\}
    , "/virtual/plain.css");
    defer bundle.deinit();

    const pr = &bundle.modules[bundle.root_index];
    try std.testing.expectEqual(@as(usize, 1), pr.at_rule_stmts.items.len);
    const ar = pr.at_rule_stmts.items[0];
    try std.testing.expectEqual(@as(usize, 1), ar.body_direct.len);
    const stmt = pr.stmts.items[ar.body_direct[0]];
    try std.testing.expectEqual(StmtKind.declaration, stmt.kind);
    const decl = pr.decl_stmts.items[stmt.payload];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.literal_string, ex.kind);
}

test "nested @import rejects top-level plain css leading combinators" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "plain.css",
        \\> b { c: d; }
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "entry.scss" });
    defer allocator.free(entry_path);

    try std.testing.expectError(error.SassError, parseAndResolveWithPath(allocator,
        \\a { @import "plain"; }
    , entry_path));
}

test "resolver: reserved lowercase function names are rejected" {
    try std.testing.expectError(error.Unsupported, parseAndResolve(std.testing.allocator,
        \\@function element() {@return 1}
    ));
    try std.testing.expectError(error.Unsupported, parseAndResolve(std.testing.allocator,
        \\@function type() {@return 1}
    ));
}

test "resolver: css special function call is emitted as literal css call" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\@function URL() {@return 1}
        \\a { b: URL() }
    );
    defer bundle.deinit();

    const pr = &bundle.modules[bundle.root_index];
    const decl = pr.decl_stmts.items[0];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.literal_string, ex.kind);
    try std.testing.expectEqual(@as(usize, 0), pr.call_exprs.items.len);
    // The one that gives the function its declaration sets.
    try std.testing.expectEqual(@as(usize, 1), pr.builtin_calls.items.len);
}

test "resolver: vendor-prefixed css special call with unknown var compiles as literal" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\a { b: -c-element($d); }
    );
    defer bundle.deinit();
    const pr = &bundle.modules[bundle.root_index];
    try std.testing.expectEqual(@as(usize, 1), pr.decl_stmts.items.len);
    const decl = pr.decl_stmts.items[0];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.literal_string, ex.kind);
}

test "resolver: vendor-prefixed url with unknown var errors" {
    try std.testing.expectError(error.UnknownVar, parseAndResolve(std.testing.allocator,
        \\a { b: -c-url($d); }
    ));
}

test "resolver: custom css @function body keeps unknown var literal" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\@function --a() {
        \\  result: $b;
        \\}
    );
    defer bundle.deinit();
    const pr = &bundle.modules[bundle.root_index];
    try std.testing.expectEqual(@as(usize, 1), pr.at_rule_stmts.items.len);
    const ar = pr.at_rule_stmts.items[0];
    try std.testing.expectEqual(@as(usize, 1), ar.body_direct.len);
    const stmt = pr.stmts.items[ar.body_direct[0]];
    try std.testing.expectEqual(StmtKind.declaration, stmt.kind);
    const decl = pr.decl_stmts.items[stmt.payload];
    const ex = pr.exprs.items[decl.value_expr];
    try std.testing.expectEqual(ExprKind.literal_string, ex.kind);
}

test "resolver: include name starting with -- errors even with __ declaration" {
    try std.testing.expectError(error.SassError, parseAndResolve(std.testing.allocator,
        \\@mixin __a() { b: c; }
        \\d { @include --a; }
    ));
}

test "resolver: the query of an empty @at-root is kept to be evaluated" {
    // Verified with the official CLI: `@at-root (with: 1) {}` is an error.
    var bundle = try parseAndResolve(std.testing.allocator,
        \\@at-root (without: media) {}
    );
    defer bundle.deinit();
    const pr = &bundle.modules[bundle.root_index];
    try std.testing.expectEqual(@as(usize, 1), pr.at_rule_stmts.items.len);
    try std.testing.expect(pr.at_rule_stmts.items[0].at_root_is_query);
    try std.testing.expectEqual(@as(usize, 0), pr.at_rule_stmts.items[0].body_direct.len);
}

test "resolver: literal nested property rule is marked as property namespace" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\a {
        \\  b: {
        \\    c: d;
        \\  }
        \\}
    );
    defer bundle.deinit();

    const pr = &bundle.modules[bundle.root_index];
    const outer_stmt = pr.stmts.items[pr.top_stmts[0]];
    try std.testing.expectEqual(StmtKind.rule, outer_stmt.kind);
    const outer_rule = pr.rule_stmts.items[outer_stmt.payload];
    try std.testing.expectEqual(@as(usize, 1), outer_rule.body_direct.len);

    const inner_stmt = pr.stmts.items[outer_rule.body_direct[0]];
    try std.testing.expectEqual(StmtKind.rule, inner_stmt.kind);
    const inner_rule = pr.rule_stmts.items[inner_stmt.payload];
    try std.testing.expect(inner_rule.prop_namespace_prefix_expr != null);
    try std.testing.expectEqual(@as(?ExprIndex, null), inner_rule.prop_namespace_value_expr);
}

test "resolver: interpolated nested property rule is marked as property namespace" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\$name: b;
        \\a {
        \\  #{$name}: {
        \\    c: d;
        \\  }
        \\}
    );
    defer bundle.deinit();

    const pr = &bundle.modules[bundle.root_index];
    const outer_stmt = pr.stmts.items[pr.top_stmts[1]];
    try std.testing.expectEqual(StmtKind.rule, outer_stmt.kind);
    const outer_rule = pr.rule_stmts.items[outer_stmt.payload];
    try std.testing.expectEqual(@as(usize, 1), outer_rule.body_direct.len);

    const inner_stmt = pr.stmts.items[outer_rule.body_direct[0]];
    try std.testing.expectEqual(StmtKind.rule, inner_stmt.kind);
    const inner_rule = pr.rule_stmts.items[inner_stmt.payload];
    try std.testing.expect(inner_rule.prop_namespace_prefix_expr != null);
    try std.testing.expectEqual(@as(?ExprIndex, null), inner_rule.prop_namespace_value_expr);
}

test "resolver: nested property rule with script value keeps value expr" {
    var bundle = try parseAndResolve(std.testing.allocator,
        \\a {
        \\  b: c + d {
        \\    e: f;
        \\  }
        \\}
    );
    defer bundle.deinit();

    const pr = &bundle.modules[bundle.root_index];
    const outer_stmt = pr.stmts.items[pr.top_stmts[0]];
    try std.testing.expectEqual(StmtKind.rule, outer_stmt.kind);
    const outer_rule = pr.rule_stmts.items[outer_stmt.payload];
    try std.testing.expectEqual(@as(usize, 1), outer_rule.body_direct.len);

    const inner_stmt = pr.stmts.items[outer_rule.body_direct[0]];
    try std.testing.expectEqual(StmtKind.rule, inner_stmt.kind);
    const inner_rule = pr.rule_stmts.items[inner_stmt.payload];
    try std.testing.expect(inner_rule.prop_namespace_prefix_expr != null);
    try std.testing.expect(inner_rule.prop_namespace_value_expr != null);
}

test "resolver: star import keeps var and callable conflicts lazy until reference" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "mods/_a.scss",
        \\$shared: a;
        \\@mixin shared() {}
        \\@function shared() {
        \\  @return a;
        \\}
    );
    try writeTmpFileAll(&tmp_dir, "mods/_b.scss",
        \\$shared: b;
        \\@mixin shared() {}
        \\@function shared() {
        \\  @return b;
        \\}
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "mods", "entry.scss" });
    defer allocator.free(entry_path);

    const source =
        \\@use "a" as *;
        \\@use "b" as *;
        \\
    ;
    var bundle = try parseAndResolveWithPath(allocator, source, entry_path);
    defer bundle.deinit();

    const root = &bundle.modules[bundle.root_index];
    try std.testing.expectEqual(@as(usize, 1), root.ambiguous_star_vars.count());
    try std.testing.expectEqual(@as(usize, 1), root.ambiguous_star_mixins.count());
    try std.testing.expectEqual(@as(usize, 1), root.ambiguous_star_functions.count());
}

test "resolver: star import ambiguous variable read is deferred SassError" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "mods/_a.scss", "$shared: a;\n");
    try writeTmpFileAll(&tmp_dir, "mods/_b.scss", "$shared: b;\n");

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "mods", "entry.scss" });
    defer allocator.free(entry_path);

    try std.testing.expectError(error.SassError, parseAndResolveWithPath(allocator,
        \\@use "a" as *;
        \\@use "b" as *;
        \\.x { y: $shared; }
    , entry_path));
}

test "resolver: star import ambiguous callable reference is deferred SassError" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "mods/_a.scss",
        \\@mixin shared() {}
        \\@function shared() {
        \\  @return a;
        \\}
    );
    try writeTmpFileAll(&tmp_dir, "mods/_b.scss",
        \\@mixin shared() {}
        \\@function shared() {
        \\  @return b;
        \\}
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "mods", "entry.scss" });
    defer allocator.free(entry_path);

    try std.testing.expectError(error.SassError, parseAndResolveWithPath(allocator,
        \\@use "a" as *;
        \\@use "b" as *;
        \\.x {
        \\  @include shared;
        \\  y: shared();
        \\}
    , entry_path));
}

test "resolver: local callables shadow star imported callables" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "mods/_dep.scss",
        \\@mixin shared() {}
        \\@function shared() {
        \\  @return dep;
        \\}
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "mods", "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\@use "dep" as *;
        \\@mixin shared() {}
        \\@function shared() {
        \\  @return local;
        \\}
        \\.x {
        \\  @include shared;
        \\  y: shared();
        \\}
    , entry_path);
    defer bundle.deinit();

    const root = &bundle.modules[bundle.root_index];
    try std.testing.expectEqual(@as(usize, 0), root.ambiguous_star_mixins.count());
    try std.testing.expectEqual(@as(usize, 0), root.ambiguous_star_functions.count());
}

test "resolver: conflicting forwarded members are an error at the later @forward" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "mods/_a.scss",
        \\$shared: a !default;
        \\@mixin shared() {}
        \\@function shared() {
        \\  @return a;
        \\}
    );
    try writeTmpFileAll(&tmp_dir, "mods/_b.scss",
        \\$shared: b !default;
        \\@mixin shared() {}
        \\@function shared() {
        \\  @return b;
        \\}
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "mods", "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\@forward "a";
        \\@forward "b";
    , entry_path);
    defer bundle.deinit();
    const root = &bundle.modules[bundle.root_index];
    try std.testing.expectEqual(1, root.static_error_spans.items.len);
    try std.testing.expectEqual(.forward, root.static_error_spans.items[0].rule);
    try std.testing.expectEqual(0, root.static_error_spans.items[0].span.start);
}

test "resolver: forward export diamond remains usable" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "mods/_leaf.scss",
        \\$shared: leaf !default;
        \\@mixin shared() {}
        \\@function shared() {
        \\  @return leaf;
        \\}
    );
    try writeTmpFileAll(&tmp_dir, "mods/_a.scss",
        \\@forward "leaf";
    );
    try writeTmpFileAll(&tmp_dir, "mods/_b.scss",
        \\@forward "leaf";
    );
    try writeTmpFileAll(&tmp_dir, "mods/_hub.scss",
        \\@forward "a";
        \\@forward "b";
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "mods", "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\@use "hub";
        \\.x {
        \\  y: hub.$shared;
        \\  @include hub.shared;
        \\  y: hub.shared();
        \\}
    , entry_path);
    defer bundle.deinit();

    const root = &bundle.modules[bundle.root_index];
    try std.testing.expectEqual(@as(usize, 0), root.ambiguous_export_vars.count());
    try std.testing.expectEqual(@as(usize, 0), root.ambiguous_export_default_vars.count());
    try std.testing.expectEqual(@as(usize, 0), root.ambiguous_export_mixins.count());
    try std.testing.expectEqual(@as(usize, 0), root.ambiguous_export_functions.count());
}

test "resolver: forward export ignores callable-only global refs" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "mods/_functions.scss",
        \\@function use-member() {
        \\  @return $member;
        \\}
    );
    try writeTmpFileAll(&tmp_dir, "mods/_vars.scss",
        \\$member: value !default;
    );
    try writeTmpFileAll(&tmp_dir, "mods/_hub.scss",
        \\@forward "functions";
        \\@forward "vars";
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "mods", "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\@use "hub";
        \\a {b: hub.$member}
    , entry_path);
    defer bundle.deinit();
}

test "resolver: nested !global member stays exported" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeTmpFileAll(&tmp_dir, "mods/_other.scss",
        \\x {
        \\  @if false {
        \\    $member: value !global;
        \\  }
        \\}
    );

    const tmp_path = try zsass_io.realPathAlloc(tmp_dir.dir, ".", allocator);
    defer allocator.free(tmp_path);
    const entry_path = try std.fs.path.join(allocator, &.{ tmp_path, "mods", "entry.scss" });
    defer allocator.free(entry_path);

    var bundle = try parseAndResolveWithPath(allocator,
        \\@use "other";
        \\a {b: other.$member}
    , entry_path);
    defer bundle.deinit();
}

fn sourceLineCol(source: []const u8, offset: u32) struct { line: u32, col: u32 } {
    const end = @min(@as(usize, offset), source.len);
    const line_start = error_format.lineStartBefore(source, end);
    return .{ .line = @intCast(error_format.lineNumberAt(source, line_start)), .col = @intCast(end - line_start + 1) };
}

test "if warning source positions use the module line index" {
    const a = std.testing.allocator;
    const source = "one\ntwo\n if(true, 1, 2)";
    const starts = try buildLineStarts(a, source);
    defer a.free(starts);
    const pos = data_mod.spanStartLineColOneBased(source.len, starts, 9);
    try std.testing.expectEqual(@as(u32, 3), pos.line);
    try std.testing.expectEqual(@as(u32, 2), pos.col);
}
