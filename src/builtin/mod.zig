//! Stage 1b-A3 built-in Sass functions for zsass (split modules).
const std = @import("std");
const shared = @import("shared.zig");
const math = @import("math.zig");
const string = @import("string.zig");
const selector = @import("selector.zig");
const color = @import("color.zig");
pub const isLegacyAlphaFilterSyntax = color.isLegacyAlphaFilterSyntax;
const list = @import("list.zig");
const map = @import("map.zig");
const meta_dispatch_abi = @import("meta_dispatch_abi.zig");
const signatures = @import("signatures.zig");
const declarations = @import("declarations.zig");
const global_builtins = @import("global_builtins.zig");
const error_format = @import("../runtime/error_format.zig");
const value_mod = @import("../runtime/value.zig");
const color_diagnose = @import("color_diagnose.zig");

const Value = shared.Value;
const InternId = shared.InternId;

/// Re-export: error set returned by all builtin implementations.
pub const BuiltinError = shared.BuiltinError;
/// Re-export: per-call context (allocator + intern/color pools + diagnostics).
pub const BuiltinContext = shared.BuiltinContext;
pub const ListIndexCacheKey = shared.ListIndexCacheKey;
pub const ListTail = shared.ListTail;
/// Re-export: opaque builtin dispatch id (stable across a single build).
pub const Id = shared.Id;

/// Dispatch id for `meta.apply` (mixin).
pub const meta_apply_mixin_id: Id = meta_dispatch_abi.meta_apply_mixin_id;
/// Dispatch id for `meta.load-css` (mixin).
pub const meta_load_css_mixin_id: Id = meta_dispatch_abi.meta_load_css_mixin_id;
/// Dispatch id for `meta.get-function` (function).
pub const meta_get_function_id: Id = meta_dispatch_abi.meta_get_function_id;
/// Dispatch id for `meta.get-mixin` (function).
pub const meta_get_mixin_id: Id = meta_dispatch_abi.meta_get_mixin_id;
/// Dispatch id for `meta.load` (function).
pub const meta_load_id: Id = meta_dispatch_abi.meta_load_id;
/// Dispatch id for `meta.get-module` (function).
const meta_get_module_id: Id = meta_dispatch_abi.meta_get_module_id;
/// Dispatch id for `meta.css` (mixin).
pub const meta_css_mixin_id: Id = meta_dispatch_abi.meta_css_mixin_id;

pub fn isCrossEntryStatefulFunction(id: Id) bool {
    return switch (id) {
        31, // string.unique-id
        109, // math.random
        // meta.load executes another module's top, so replaying the caller's
        // end-state would skip that module's execution.
        meta_load_id,
        => true,
        else => false,
    };
}

fn isMixinOnlyId(id: Id) bool {
    return meta_dispatch_abi.isMixinOnlyId(id);
}

/// Look up the builtin function `module.name` (e.g. `math.abs`) and return its
/// dispatch `Id`, or null if no such builtin exists. Mixin-only builtins are
/// excluded; see `resolveMixin`.
pub fn resolve(module: []const u8, name: []const u8) ?Id {
    // A member of a module is named in the case it is declared in.
    for (name) |c| {
        if (std.ascii.isUpper(c)) return null;
    }
    const table = buildResolveTable();
    for (table) |row| {
        if (shared.identifierEq(row.m, module) and shared.identifierEq(row.n, name) and !isMixinOnlyId(row.id)) {
            return row.id;
        }
    }
    if (std.mem.eql(u8, module, "meta")) {
        for (meta_dispatch_abi.meta_builtin_specs) |spec| {
            if (shared.identifierEq(spec.name, name) and !isMixinOnlyId(spec.id)) {
                return spec.id;
            }
        }
    }
    return null;
}

/// Look up the builtin mixin `meta.name` (e.g. `meta.apply`, `meta.load-css`)
/// and return its dispatch `Id`, or null for non-meta modules / unknown names.
pub fn resolveMixin(module: []const u8, name: []const u8) ?Id {
    if (!std.mem.eql(u8, module, "meta")) return null;
    return meta_dispatch_abi.resolveMixinId(name);
}

/// For `@use "sass:<module>" as *`: use builtin functions under module
/// Add to lookup map without namespace (preserve existing keys).
pub fn addModuleToStarMap(
    module: []const u8,
    out: *std.StringHashMapUnmanaged(Id),
    alloc: std.mem.Allocator,
) !void {
    const table = buildResolveTable();
    const meta_extra = if (std.mem.eql(u8, module, "meta")) meta_dispatch_abi.meta_builtin_specs.len else 0;
    try out.ensureUnusedCapacity(alloc, @intCast(table.len + meta_extra));
    for (table) |row| {
        if (!std.mem.eql(u8, row.m, module)) continue;
        if (isMixinOnlyId(row.id)) continue;
        // Internal names such as `list-separator` are no members.
        if (memberOrder(row.m, row.n) >= 1000) continue;
        if (out.contains(row.n)) continue;
        out.putAssumeCapacity(row.n, row.id);
    }
    if (meta_extra != 0) {
        for (meta_dispatch_abi.meta_builtin_specs) |spec| {
            if (isMixinOnlyId(spec.id)) continue;
            if (out.contains(spec.name)) continue;
            out.putAssumeCapacity(spec.name, spec.id);
        }
    }
}

pub fn identifierEqSassCase(raw: []const u8, expected: []const u8) bool {
    if (raw.len != expected.len) return false;
    for (raw, expected) |rc, ec| {
        if (rc == ec) continue;
        if ((rc == '_' and ec == '-') or (rc == '-' and ec == '_')) continue;
        return false;
    }
    return true;
}

fn resolveCssMathLegacyGlobal(name: []const u8) ?Id {
    // CSS Values L4 math globals. `exp`/`sign`/`mod`/`rem` reach the dispatch
    // ids directly because they are deliberately not exposed as `sass:math`
    // members (matching official Sass CLI), so `resolve("math", ...)` cannot find them.
    const mappings = [_]struct { query: []const u8, id: Id }{
        .{ .query = "abs", .id = 0 },
        .{ .query = "min", .id = 4 },
        .{ .query = "max", .id = 5 },
        .{ .query = "clamp", .id = 110 },
        .{ .query = "hypot", .id = 21 },
        .{ .query = "sqrt", .id = 11 },
        .{ .query = "pow", .id = 12 },
        .{ .query = "log", .id = 13 },
        .{ .query = "sin", .id = 14 },
        .{ .query = "cos", .id = 15 },
        .{ .query = "tan", .id = 16 },
        .{ .query = "asin", .id = 17 },
        .{ .query = "acos", .id = 18 },
        .{ .query = "atan", .id = 19 },
        .{ .query = "atan2", .id = 20 },
        .{ .query = "exp", .id = 105 },
        .{ .query = "sign", .id = 106 },
        .{ .query = "mod", .id = 107 },
        .{ .query = "rem", .id = 108 },
    };
    inline for (mappings) |entry| {
        if (shared.identifierEq(name, entry.query)) return entry.id;
    }
    return null;
}

/// The global function a name refers to as a value or for
/// `function-exists()`: of the calculation functions only `abs()`,
/// `min()` and `max()` are functions as well (`round()` is found as the
/// function it is); `clamp()`, `sqrt()` and the others are not.
pub fn resolveGlobalFunctionReference(name: []const u8) ?Id {
    if (std.mem.eql(u8, name, "if")) return legacy_if_id;
    if (resolveCssMathLegacyGlobal(name)) |id| {
        const functions = [_][]const u8{ "abs", "min", "max" };
        for (functions) |function| {
            if (std.mem.eql(u8, name, function)) return id;
        }
        return null;
    }
    return resolveLegacyGlobal(name);
}

/// Fallback for non-namespaced calls for compatibility purposes.
/// The `sass:math` function behind a CSS math global that has a separate
/// id for the CSS form: `min()`/`max()`.
pub fn sassFunctionForCssMathGlobal(id: Id) Id {
    return switch (id) {
        4 => 116,
        5 => 117,
        else => id,
    };
}

/// The global hwb(), which unlike color.hwb() takes only `$channels`.
pub const global_hwb_id: Id = 191;
/// Checks that a value a calculation is given can be used in one.
pub const calc_value_check_id: Id = 192;
/// Checks a `@for` bound: one argument is `from`, two are `from` and `to`.
pub const for_bound_check_id: Id = 202;
/// Its one argument, which is a value the resolver already knows: a global
/// call so folded warns as the call would have.
pub const known_value_id: Id = 203;

/// How many folded global calls have been read: a condition that read one
/// still runs for the warning the call gives.
pub threadlocal var known_value_reads: u32 = 0;
/// The legacy `if()` as a function value: `meta.get-function(if)`.
pub const legacy_if_id: Id = 204;
/// sass:color's stand-ins for the global color functions it lacks, which
/// take their arguments and then say so: 193 through 201.
pub const not_in_color_module_first_id: Id = 193;
pub const not_in_color_module_names = [_][]const u8{ "adjust-hue", "darken", "desaturate", "fade-in", "fade-out", "lighten", "opacify", "saturate", "transparentize" };

pub fn resolveLegacyGlobal(name: []const u8) ?Id {
    // `scale()` is frequently used as a CSS transform function and is a Sass legacy global
    // Not builtin. Only `scale-color()` is builtin resolved.
    if (shared.identifierEq(name, "scale")) return null;
    if (resolveCssMathLegacyGlobal(name)) |id| return id;
    // The name of a Sass function is matched in the case it is written
    // in: `Lighten(red, 10%)` is a plain CSS function. Only the
    // calculation functions above are read in any case.
    for (name) |c| {
        if (std.ascii.isUpper(c)) return null;
    }

    // Sass identifiers treat `_` and `-` equivalently and are ASCII case insensitive.
    // The legacy global alias below is a Sass-only name that does not conflict with CSS function names, so
    //Normalize comparison using `shared.identifierEq` (e.g. `map_get`  ->  `map.get`).
    if (shared.identifierEq(name, "index")) {
        return resolve("list", "index");
    }
    if (shared.identifierEq(name, "length")) {
        return resolve("list", "length");
    }
    if (shared.identifierEq(name, "comparable")) {
        return resolve("math", "compatible");
    }
    if (shared.identifierEq(name, "alpha")) return 185;
    if (shared.identifierEq(name, "opacity")) return 186;
    if (shared.identifierEq(name, "grayscale")) return 187;
    if (shared.identifierEq(name, "hwb")) return global_hwb_id;
    if (shared.identifierEq(name, "scale-color")) return 49;
    if (shared.identifierEq(name, "adjust-color")) return 50;
    if (shared.identifierEq(name, "change-color")) return 51;
    if (shared.identifierEq(name, "lighten")) return 44;
    if (shared.identifierEq(name, "darken")) return 45;
    if (shared.identifierEq(name, "saturate")) return 46;
    if (shared.identifierEq(name, "desaturate")) return 47;
    if (shared.identifierEq(name, "adjust-hue")) return 48;
    if (shared.identifierEq(name, "opacify")) return 88;
    if (shared.identifierEq(name, "fade-in")) return 88;
    if (shared.identifierEq(name, "transparentize")) return 89;
    if (shared.identifierEq(name, "fade-out")) return 89;
    if (shared.identifierEq(name, "unitless")) {
        return resolve("math", "is-unitless");
    }
    if (shared.identifierEq(name, "round")) return resolve("math", "math-round");
    if (shared.identifierEq(name, "map-get")) return resolve("map", "get");
    if (shared.identifierEq(name, "map-merge")) return resolve("map", "merge");
    if (shared.identifierEq(name, "map-remove")) return resolve("map", "remove");
    if (shared.identifierEq(name, "map-keys")) return resolve("map", "keys");
    if (shared.identifierEq(name, "map-values")) return resolve("map", "values");
    if (shared.identifierEq(name, "map-has-key")) return resolve("map", "has-key");
    if (shared.identifierEq(name, "list-separator")) return resolve("list", "separator");
    if (shared.identifierEq(name, "str-slice")) return resolve("string", "slice");
    if (shared.identifierEq(name, "str-length")) return resolve("string", "length");
    if (shared.identifierEq(name, "str-insert")) return resolve("string", "insert");
    if (shared.identifierEq(name, "str-index")) return resolve("string", "index");
    if (shared.identifierEq(name, "selector-append")) return resolve("selector", "append");
    if (shared.identifierEq(name, "selector-nest")) return resolve("selector", "nest");
    if (shared.identifierEq(name, "selector-extend")) return resolve("selector", "extend");
    if (shared.identifierEq(name, "selector-replace")) return resolve("selector", "replace");
    if (shared.identifierEq(name, "selector-unify")) return resolve("selector", "unify");
    if (shared.identifierEq(name, "selector-parse")) return resolve("selector", "parse");
    if (shared.identifierEq(name, "is-superselector")) return resolve("selector", "is-superselector");
    if (shared.identifierEq(name, "simple-selectors")) return resolve("selector", "simple-selectors");

    // Legacy global meta builtins are Sass identifiers: `_` and `-` are
    // equivalent, while ASCII case is significant. Keep `TYPE-OF()` as a
    // plain CSS function, but resolve `type_of()` like `type-of()`.
    for (meta_dispatch_abi.meta_builtin_specs) |spec| {
        if (isMixinOnlyId(spec.id)) continue;
        if (identifierEqSassCase(name, spec.name)) {
            // Only in sass:meta.
            for ([_][]const u8{ "calc-name", "calc-args", "accepts-content" }) |only| {
                if (std.mem.eql(u8, spec.name, only)) return null;
            }
            return spec.id;
        }
    }

    const order = [_][]const u8{
        "color",
        "math",
        "string",
        "list",
        "map",
        "meta",
        "selector",
    };
    // Only the functions Sass also defines globally; `div()` or `split()`
    // alone is a plain CSS function.
    if (globalBuiltinRow(name) == 0 and !isUnwarnedGlobal(name)) return null;
    // `_` and `-` are the same in a Sass name.
    var hyphen_buf: [64]u8 = undefined;
    const hyphenated: []const u8 = if (name.len <= hyphen_buf.len) blk: {
        for (name, 0..) |c, i| hyphen_buf[i] = if (c == '_') '-' else c;
        break :blk hyphen_buf[0..name.len];
    } else name;
    for (order) |mod| {
        if (resolveCaseSensitive(mod, hyphenated)) |id| {
            // Sass module-only functions (math.log/sin/...) do not resolve to legacy global.
            if (std.mem.eql(u8, mod, "math") and id >= 11 and id <= 21) continue;
            return id;
        }
    }
    return null;
}

/// Global functions that warn of no deprecation.
fn isUnwarnedGlobal(name: []const u8) bool {
    for ([_][]const u8{ "rgb", "rgba", "hsl", "hsla", "color", "lab", "lch", "oklab", "oklch", "ie-hex-str" }) |n| {
        if (shared.identifierEq(name, n)) return true;
    }
    return false;
}

/// The member `name` of the built-in `module`, as `module.name` finds it:
/// none of the internal names `resolve` also knows.
pub fn resolveMember(module: []const u8, name: []const u8) ?Id {
    if (memberOrder(module, name) >= 1000) return null;
    return resolve(module, name);
}

/// A case-sensitive version of `resolve`. Legacy global lookup keeps CSS
/// builtin name conflicts (rgb/rgba/hsl/.../length/nth/append/...)
/// case-sensitive, so mixed-case calls remain plain CSS functions. CSS math
/// functions (min/max/abs/round/...) resolve case-insensitively through
/// `resolveCssMathLegacyGlobal` only.
fn resolveCaseSensitive(module: []const u8, name: []const u8) ?Id {
    const table = buildResolveTable();
    for (table) |row| {
        if (std.mem.eql(u8, row.m, module) and std.mem.eql(u8, row.n, name) and !isMixinOnlyId(row.id)) {
            return row.id;
        }
    }
    if (std.mem.eql(u8, module, "meta")) {
        for (meta_dispatch_abi.meta_builtin_specs) |spec| {
            if (std.mem.eql(u8, spec.name, name) and !isMixinOnlyId(spec.id)) {
                return spec.id;
            }
        }
    }
    return null;
}

/// Resolve plain (unnamespaced) legacy global mixin names (`apply`, `load-css`)
/// to their meta-module dispatch ids. Used when a `@include` has no module prefix.
/// A built-in call failed without a message: when its arguments do not fit
/// the function, the official CLI's message for that ("Only 2 arguments
/// allowed, but 3 were passed.", "Missing argument $color."), from the
/// signatures the CLI reports.
pub fn reportSignatureMismatch(pool: anytype, id: Id, args_len: usize, arg_names: []const InternId) void {
    if (hasSpreadArgument(arg_names)) return;
    const row = signatureFor(id) orelse return;
    if (fullSignatureMismatch(pool, row, args_len, arg_names)) return;
    if (overloadsFor(row)) |overloads| {
        var buf_o: [160]u8 = undefined;
        const msg = overloadMismatch(pool, overloads, args_len, arg_names, &buf_o) orelse return;
        error_format.setContextMessage(msg);
        return;
    }
    var positional: usize = 0;
    for (0..args_len) |i| {
        if (i >= arg_names.len or arg_names[i] == .none) positional += 1;
    }
    var buf: [160]u8 = undefined;
    if (row.max >= 0 and positional > @as(usize, @intCast(row.max))) {
        const msg = error_format.formatTooManyPositional(&buf, @intCast(row.max), positional, positional != args_len) catch return;
        error_format.setContextMessage(msg);
        return;
    }
    for (row.required, 0..) |param, idx| {
        if (idx < positional) continue;
        var named = false;
        for (arg_names) |name_id| {
            if (name_id == .none) continue;
            const raw = pool.get(name_id);
            const bare = if (raw.len > 0 and raw[0] == '$') raw[1..] else raw;
            if (shared.identifierEq(bare, param)) named = true;
        }
        if (named) continue;
        const msg = std.fmt.bufPrint(&buf, "Missing argument ${s}.", .{param}) catch return;
        error_format.setContextMessage(msg);
        return;
    }
}

/// "Only 2 arguments allowed, but 3 were passed." for a call with more
/// positional arguments than the signature takes, which the official CLI
/// reports before the function runs.
pub fn tooManyPositionalMessage(id: Id, arg_names: []const InternId, args_len: usize, buf: []u8) ?[]const u8 {
    if (hasSpreadArgument(arg_names)) return null;
    const row = signatureFor(id) orelse return null;
    if (row.max < 0 or overloadsFor(row) != null) return null;
    var positional: usize = 0;
    for (0..args_len) |i| {
        if (i >= arg_names.len or arg_names[i] == .none) positional += 1;
    }
    if (positional <= @as(usize, @intCast(row.max))) return null;
    return error_format.formatTooManyPositional(buf, @intCast(row.max), positional, positional != args_len) catch null;
}

/// For a function every parameter of which is required, the signature
/// names them all, so an argument named for none is reported as the
/// official CLI reports it, with the rest in its order. True when it set
/// the message.
fn fullSignatureMismatch(pool: anytype, row: *const signatures.Row, args_len: usize, arg_names: []const InternId) bool {
    if (row.max < 0 or row.required.len != @as(usize, @intCast(row.max)) or overloadsFor(row) != null) return false;
    var positional: usize = 0;
    var named: usize = 0;
    for (0..args_len) |i| {
        if (i >= arg_names.len or arg_names[i] == .none) positional += 1 else named += 1;
    }
    const o: Overload = .{ .params = row.required, .required = row.required.len };
    var buf: [512]u8 = undefined;
    const msg = bindError(pool, o, positional, named, arg_names, &buf) orelse return false;
    error_format.setContextMessage(msg);
    return true;
}

/// Whether a built-in's arguments fail to bind to it, when its signature
/// names every parameter; the message is then set.
pub fn reportFullSignatureMismatch(pool: anytype, id: Id, args_len: usize, arg_names: []const InternId) bool {
    if (hasSpreadArgument(arg_names)) return false;
    const row = signatureFor(id) orelse return false;
    return fullSignatureMismatch(pool, row, args_len, arg_names);
}

/// 1 + the row of `global_builtins.rows` for the global function `name`,
/// or 0 when calling it by that name does not warn.
pub fn globalBuiltinRow(name: []const u8) u16 {
    for (global_builtins.rows, 0..) |row, i| {
        if (shared.identifierEq(name, row.name)) return @intCast(i + 1);
    }
    return 0;
}

pub fn globalBuiltinReplacement(row: u16) []const u8 {
    return global_builtins.rows[row - 1].replacement;
}

pub fn globalBuiltinName(row: u16) []const u8 {
    return global_builtins.rows[row - 1].name;
}

/// The `global-builtin` deprecation of a call by the global name of `row`,
/// as the official CLI warns: null when the arguments do not fit, and for a
/// CSS filter function (`grayscale(50%)`).
pub fn globalBuiltinWarning(
    buf: []u8,
    pool: anytype,
    number_pool: *const value_mod.NumberPool,
    string_flags: *const value_mod.StringFlagsPool,
    id: Id,
    row: u16,
    args: []const Value,
    arg_names: []const InternId,
) ?[]const u8 {
    if (!signatureFits(pool, id, args.len, arg_names)) return null;
    const name = globalBuiltinName(row);
    // A number or a special function such as var() makes it CSS's
    // filter function, which is no Sass function to warn about.
    for ([_][]const u8{ "grayscale", "invert", "opacity" }) |filter| {
        if (std.mem.eql(u8, name, filter) and (args.len == 0 or isCssFilterArgument(pool, string_flags, args[0]))) return null;
    }
    // saturate() with one argument is CSS's, whatever the argument.
    if (std.mem.eql(u8, name, "saturate") and args.len <= 1) return null;
    // abs() warns for a number only, and a percentage has its own
    // deprecation instead.
    if (std.mem.eql(u8, name, "abs")) {
        if (args.len != 1 or args[0].kind() != .number) return null;
        const unit = args[0].unitId(number_pool);
        if (unit != .none and std.mem.eql(u8, pool.get(unit), "%")) return null;
    }
    return std.fmt.bufPrint(buf, "Global built-in functions are deprecated and will be removed in Dart Sass 3.0.0.\nUse {s} instead.\n\nMore info and automated migrator: https://sass-lang.com/d/import", .{globalBuiltinReplacement(row)}) catch null;
}

fn isCssFilterArgument(pool: anytype, string_flags: *const value_mod.StringFlagsPool, v: Value) bool {
    if (v.isNumber() or v.kind() == .calc_fragment or v.kind() == .interp_fragment) return true;
    if (!v.isString() or v.stringQuoted(string_flags.items)) return false;
    return color_diagnose.isSpecialText(pool.get(v.stringIntern()));
}

/// Whether arguments fit the function, as far as its signature says.
pub fn signatureFits(pool: anytype, id: Id, args_len: usize, arg_names: []const InternId) bool {
    // Spread arguments are not counted here; the function binds them.
    if (hasSpreadArgument(arg_names)) return true;
    const row = signatureFor(id) orelse return true;
    if (overloadsFor(row)) |overloads| {
        var buf_o: [160]u8 = undefined;
        return overloadMismatch(pool, overloads, args_len, arg_names, &buf_o) == null;
    }
    var positional: usize = 0;
    for (0..args_len) |i| {
        if (i >= arg_names.len or arg_names[i] == .none) positional += 1;
    }
    if (row.max >= 0 and positional > @as(usize, @intCast(row.max))) return false;
    for (row.required, 0..) |param, idx| {
        if (idx < positional) continue;
        var named = false;
        for (arg_names) |name_id| {
            if (name_id == .none) continue;
            const raw = pool.get(name_id);
            const bare = if (raw.len > 0 and raw[0] == '$') raw[1..] else raw;
            if (shared.identifierEq(bare, param)) named = true;
        }
        if (!named) return false;
    }
    // A keyword the declaration has no parameter for does not fit.
    if (declarationFor(id, "", args_len, false)) |decl| {
        if (std.mem.indexOf(u8, decl.text, "...") == null) {
            for (arg_names) |name_id| {
                if (name_id == .none) continue;
                const raw = pool.get(name_id);
                const bare = if (raw.len > 0 and raw[0] == '$') raw[1..] else raw;
                if (!declarationHasParam(decl.text, bare)) return false;
            }
        }
    }
    return true;
}

fn declarationHasParam(text: []const u8, name: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '$')) |at| {
        var end = at + 1;
        while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '-' or text[end] == '_')) end += 1;
        if (shared.identifierEq(text[at + 1 .. end], name)) return true;
        i = end;
    }
    return false;
}

/// One way to call an overloaded function: its parameters, of which the
/// first `required` must be passed.
const Overload = struct { params: []const []const u8, required: usize };

// The color constructors' overloads, as the Sass documentation lists them.
// The official CLI also binds three channels apart from the four with
// $alpha (it reports `rgb(1, 2, 3, $alpha: 1, $x: 1)` with "No parameters
// named $alpha or $x."). The order is the one it tries them in.
const rgb_overloads = [_]Overload{
    .{ .params = &.{"channels"}, .required = 1 },
    .{ .params = &.{ "red", "green", "blue" }, .required = 3 },
    .{ .params = &.{ "red", "green", "blue", "alpha" }, .required = 3 },
    .{ .params = &.{ "color", "alpha" }, .required = 2 },
};
const hsl_overloads = [_]Overload{
    .{ .params = &.{"channels"}, .required = 1 },
    .{ .params = &.{ "hue", "saturation", "lightness" }, .required = 3 },
    .{ .params = &.{ "hue", "saturation", "lightness", "alpha" }, .required = 3 },
    // Binds so that the function can say $lightness is missing.
    .{ .params = &.{ "hue", "saturation" }, .required = 2 },
};
const hwb_overloads = [_]Overload{
    .{ .params = &.{"channels"}, .required = 1 },
    .{ .params = &.{ "hue", "whiteness", "blackness", "alpha" }, .required = 3 },
};

/// Whether one of a color constructor's overloads takes the arguments;
/// `module` is empty for the global function.
pub fn colorConstructorArgumentsBind(pool: anytype, module: []const u8, name: []const u8, args_len: usize, arg_names: []const InternId) bool {
    const row: signatures.Row = .{ .module = module, .name = name, .max = -1, .required = &.{} };
    const overloads = overloadsFor(&row) orelse return true;
    var buf: [160]u8 = undefined;
    return overloadMismatch(pool, overloads, args_len, arg_names, &buf) == null;
}

/// For a color constructor called with named arguments, the arguments in
/// the order of the overload that takes them: the index into the arguments
/// of each parameter it is passed, written to `order`. Null when no
/// overload takes them, none is named, or `mixed_only` and none is
/// positional.
pub fn colorConstructorArgumentOrder(pool: anytype, module: []const u8, name: []const u8, arg_names: []const InternId, order: []usize, mixed_only: bool) ?usize {
    const row: signatures.Row = .{ .module = module, .name = name, .max = -1, .required = &.{} };
    const overloads = overloadsFor(&row) orelse return null;
    if (hasSpreadArgument(arg_names)) return null;
    var positional: usize = 0;
    var named: usize = 0;
    for (arg_names) |name_id| {
        if (name_id == .none) positional += 1 else named += 1;
    }
    if (named == 0 or (mixed_only and positional == 0)) return null;
    // Positional arguments need not come first once a spread is expanded.
    var positional_index: [8]usize = undefined;
    if (positional > positional_index.len) return null;
    var k: usize = 0;
    for (arg_names, 0..) |name_id, j| {
        if (name_id != .none) continue;
        positional_index[k] = j;
        k += 1;
    }
    var buf: [160]u8 = undefined;
    for (overloads) |o| {
        if (bindError(pool, o, positional, named, arg_names, &buf) != null) continue;
        if (o.params.len > order.len) return null;
        var n: usize = 0;
        for (o.params, 0..) |param, i| {
            const index: ?usize = if (i < positional) positional_index[i] else blk: {
                for (arg_names, 0..) |name_id, j| {
                    if (name_id != .none and shared.identifierEq(bareName(pool, name_id), param)) break :blk j;
                }
                break :blk null;
            };
            // Only a trailing optional parameter may be left out.
            order[n] = index orelse break;
            n += 1;
        }
        return if (n == positional + named) n else null;
    }
    return null;
}

fn overloadsFor(row: *const signatures.Row) ?[]const Overload {
    const name = row.name;
    if (std.mem.eql(u8, name, "rgb") or std.mem.eql(u8, name, "rgba")) return &rgb_overloads;
    if (std.mem.eql(u8, name, "hsl") or std.mem.eql(u8, name, "hsla")) return &hsl_overloads;
    // The global hwb() has only the one-argument form.
    if (std.mem.eql(u8, name, "hwb") and row.module.len != 0) return &hwb_overloads;
    return null;
}

/// Why no overload takes the arguments, as the official CLI says it: the
/// error binding the first overload whose parameters fit the positional
/// arguments, else the one taking the most, else the first. Null when one
/// takes them.
fn overloadMismatch(pool: anytype, overloads: []const Overload, args_len: usize, arg_names: []const InternId, buf: []u8) ?[]const u8 {
    var positional: usize = 0;
    var named: usize = 0;
    for (0..args_len) |i| {
        if (i >= arg_names.len or arg_names[i] == .none) positional += 1 else named += 1;
    }
    for (overloads) |o| {
        if (bindError(pool, o, positional, named, arg_names, buf) == null) return null;
    }
    var widest = overloads[0];
    for (overloads) |o| {
        if (o.params.len > widest.params.len) widest = o;
    }
    const chosen = blk: {
        for (overloads) |o| {
            if (o.required <= positional and positional <= o.params.len) break :blk o;
        }
        break :blk if (positional > widest.params.len) widest else overloads[0];
    };
    return bindError(pool, chosen, positional, named, arg_names, buf);
}

fn bindError(pool: anytype, o: Overload, positional: usize, named: usize, arg_names: []const InternId, buf: []u8) ?[]const u8 {
    for (o.params[0..@min(positional, o.params.len)]) |param| {
        if (isNamed(pool, arg_names, param)) return std.fmt.bufPrint(buf, "Argument ${s} was passed both by position and by name.", .{param}) catch null;
    }
    if (positional > o.params.len) {
        const kind = if (named > 0) " positional" else "";
        const noun = if (o.params.len == 1) "argument" else "arguments";
        const verb = if (positional == 1) "was" else "were";
        return std.fmt.bufPrint(buf, "Only {d}{s} {s} allowed, but {d} {s} passed.", .{ o.params.len, kind, noun, positional, verb }) catch null;
    }
    for (o.params[0..o.required], 0..) |param, i| {
        if (i < positional) continue;
        if (!isNamed(pool, arg_names, param)) return std.fmt.bufPrint(buf, "Missing argument ${s}.", .{param}) catch null;
    }
    var unknown: [8][]const u8 = undefined;
    var n_unknown: usize = 0;
    for (arg_names) |name_id| {
        if (name_id == .none) continue;
        const bare = bareName(pool, name_id);
        var known = false;
        for (o.params) |param| {
            if (shared.identifierEq(bare, param)) known = true;
        }
        if (!known and n_unknown < unknown.len) {
            unknown[n_unknown] = bare;
            n_unknown += 1;
        }
    }
    if (n_unknown == 0) return null;
    // A message too long for `buf` is cut short, never dropped: the call
    // still fails.
    var w: std.Io.Writer = .fixed(buf);
    if (n_unknown == 1) {
        w.print("No parameter named ${s}.", .{unknown[0]}) catch {};
        return w.buffered();
    }
    w.writeAll("No parameters named ") catch return w.buffered();
    for (unknown[0..n_unknown], 0..) |u, i| {
        if (i > 0) w.writeAll(if (i == n_unknown - 1) " or " else ", ") catch return w.buffered();
        w.print("${s}", .{u}) catch return w.buffered();
    }
    w.writeAll(".") catch return w.buffered();
    return w.buffered();
}

fn bareName(pool: anytype, name_id: InternId) []const u8 {
    const raw = pool.get(name_id);
    return if (raw.len > 0 and raw[0] == '$') raw[1..] else raw;
}

fn isNamed(pool: anytype, arg_names: []const InternId, param: []const u8) bool {
    for (arg_names) |name_id| {
        if (name_id == .none) continue;
        if (shared.identifierEq(bareName(pool, name_id), param)) return true;
    }
    return false;
}

/// Whether a name is the marker of a `$args...` spread, which no pool holds.
fn hasSpreadArgument(arg_names: []const InternId) bool {
    for (arg_names) |name_id| {
        if (@backingInt(name_id) == std.math.maxInt(u32)) return true;
    }
    return false;
}

/// The declaration the official CLI shows beside an error in the
/// arguments of a call that passes `positional` arguments by position, or,
/// when `too_many`, more than the function takes.
pub fn declarationFor(id: Id, call_name: []const u8, positional: usize, too_many: bool) ?*const declarations.Row {
    if (id >= declaration_by_id.len or declaration_by_id[id] == no_signature) return null;
    const want: i8 = if (too_many or positional > 7) -1 else @intCast(positional);
    // A global name that shares its function with another is declared by
    // the name it was called by.
    const start: usize = for (declarations.rows, 0..) |row, i| {
        if (call_name.len != 0 and row.module.len == 0 and std.mem.eql(u8, row.name, call_name)) break i;
    } else declaration_by_id[id];
    const first = &declarations.rows[start];
    // The row for the count, or else the one for the most arguments short
    // of it that the CLI was seen to show.
    var best: *const declarations.Row = first;
    for (declarations.rows[start..]) |*row| {
        if (!std.mem.eql(u8, row.module, first.module) or !std.mem.eql(u8, row.name, first.name)) break;
        if (row.positional == want) return row;
        if (row.positional >= 0 and (want < 0 or row.positional <= want) and row.positional >= best.positional) best = row;
    }
    return best;
}

/// The first declaration row of each built-in id, a module function's
/// before a global's.
const declaration_by_id: [512]u16 = blk: {
    @setEvalBranchQuota(100_000_000);
    var table: [512]u16 = @splat(no_signature);
    for (declarations.rows, 0..) |row, i| {
        if (row.module.len == 0) continue;
        if (i > 0 and std.mem.eql(u8, declarations.rows[i - 1].module, row.module) and std.mem.eql(u8, declarations.rows[i - 1].name, row.name)) continue;
        const id = resolve(row.module, row.name) orelse continue;
        if (id < table.len and table[id] == no_signature) table[id] = i;
    }
    for (declarations.rows, 0..) |row, i| {
        if (row.module.len != 0) continue;
        if (i > 0 and declarations.rows[i - 1].module.len == 0 and std.mem.eql(u8, declarations.rows[i - 1].name, row.name)) continue;
        const id = (if (std.mem.eql(u8, row.name, "if")) @as(?Id, legacy_if_id) else resolveLegacyGlobal(row.name)) orelse continue;
        if (id < table.len and table[id] == no_signature) table[id] = i;
    }
    break :blk table;
};

/// For a function whose rest parameter takes no keywords, the error for
/// arguments named for no other parameter, as the official CLI reports it
/// before the function runs.
pub fn unknownKeywordMessage(pool: anytype, id: Id, arg_names: []const InternId, buf: []u8) ?[]const u8 {
    if (id >= declaration_by_id.len or declaration_by_id[id] == no_signature) return null;
    return unknownKeywordsIn(pool, declarations.rows[declaration_by_id[id]].text, arg_names, buf, true);
}

/// "Missing argument $x." or "No parameter named $x." for a call with
/// keywords whose positional arguments fit a built-in without a rest
/// parameter: the arguments are bound, and that checked, before the
/// function runs.
pub fn boundUnknownKeywordMessage(pool: anytype, id: Id, args_len: usize, arg_names: []const InternId, buf: []u8) ?[]const u8 {
    if (hasSpreadArgument(arg_names)) return null;
    var positional: usize = 0;
    var named = false;
    for (0..args_len) |i| {
        if (i >= arg_names.len or arg_names[i] == .none) positional += 1 else named = true;
    }
    if (!named) return null;
    const row = signatureFor(id) orelse return null;
    // One that takes any number of arguments binds them itself.
    if (overloadsFor(row) != null or row.max < 0) return null;
    if (positional > @as(usize, @intCast(row.max))) return null;
    // Overloads are told apart by how many arguments there are.
    const decl = declarationFor(id, "", args_len, false) orelse return null;
    if (std.mem.indexOf(u8, decl.text, "...") != null) return null;
    // A required parameter left out is reported first.
    for (row.required, 0..) |param, idx| {
        if (idx < positional) continue;
        var found = false;
        for (arg_names) |name_id| {
            if (name_id != .none and shared.identifierEq(bareName(pool, name_id), param)) found = true;
        }
        if (!found) return std.fmt.bufPrint(buf, "Missing argument ${s}.", .{param}) catch null;
    }
    return unknownKeywordsIn(pool, decl.text, arg_names, buf, false);
}

fn unknownKeywordsIn(pool: anytype, text: []const u8, arg_names: []const InternId, buf: []u8, rest_only: bool) ?[]const u8 {
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    if (close <= open) return null;
    const params_text = text[open + 1 .. close];
    if (rest_only and !std.mem.endsWith(u8, params_text, "...")) return null;
    var unknown: [8][]const u8 = undefined;
    var n_unknown: usize = 0;
    for (arg_names) |name_id| {
        if (name_id == .none) continue;
        const bare = bareName(pool, name_id);
        var known = false;
        var it = std.mem.splitSequence(u8, params_text, ", ");
        while (it.next()) |param| {
            const p = if (param.len > 0 and param[0] == '$') param[1..] else param;
            // The rest parameter takes no keywords, unless it is for them.
            if (std.mem.endsWith(u8, p, "...")) {
                const rest = p[0 .. p.len - 3];
                if (std.mem.eql(u8, rest, "kwargs") or std.mem.eql(u8, rest, "args")) return null;
                continue;
            }
            const end = std.mem.indexOfScalar(u8, p, ':') orelse p.len;
            if (shared.identifierEq(bare, p[0..end])) known = true;
        }
        if (!known and n_unknown < unknown.len) {
            unknown[n_unknown] = bare;
            n_unknown += 1;
        }
    }
    if (n_unknown == 0) return null;
    // A message too long for `buf` is cut short, never dropped: the call
    // still fails.
    var w: std.Io.Writer = .fixed(buf);
    if (n_unknown == 1) {
        w.print("No parameter named ${s}.", .{unknown[0]}) catch {};
        return w.buffered();
    }
    w.writeAll("No parameters named ") catch return w.buffered();
    for (unknown[0..n_unknown], 0..) |u, i| {
        if (i > 0) w.writeAll(if (i == n_unknown - 1) " or " else ", ") catch return w.buffered();
        w.print("${s}", .{u}) catch return w.buffered();
    }
    w.writeAll(".") catch return w.buffered();
    return w.buffered();
}

/// Whether `message` says the arguments of a call do not fit the callable.
pub fn isArgumentBindingMessage(message: []const u8) bool {
    return std.mem.startsWith(u8, message, "Missing argument $") or
        (std.mem.startsWith(u8, message, "Only ") and std.mem.indexOf(u8, message, " allowed, but ") != null) or
        std.mem.startsWith(u8, message, "No parameter named $") or
        std.mem.startsWith(u8, message, "No parameters named $") or
        (std.mem.startsWith(u8, message, "Argument $") and std.mem.endsWith(u8, message, " was passed both by position and by name."));
}

fn signatureFor(id: Id) ?*const signatures.Row {
    if (id >= signature_by_id.len) return null;
    const row = signature_by_id[id];
    return if (row == no_signature) null else &signatures.rows[row];
}

const no_signature = std.math.maxInt(u16);

/// The signature row of each built-in id, built when compiling: a module
/// function's row before a global's, as they share an id when they are the
/// same function.
const signature_by_id: [512]u16 = blk: {
    @setEvalBranchQuota(10_000_000);
    var table: [512]u16 = @splat(no_signature);
    for (signatures.rows, 0..) |row, i| {
        if (row.module.len == 0) continue;
        const id = resolve(row.module, row.name) orelse continue;
        if (id < table.len and table[id] == no_signature) table[id] = i;
    }
    for (signatures.rows, 0..) |row, i| {
        if (row.module.len != 0) continue;
        const id = (if (std.mem.eql(u8, row.name, "if")) @as(?Id, legacy_if_id) else resolveLegacyGlobal(row.name)) orelse continue;
        if (id < table.len and table[id] == no_signature) table[id] = i;
    }
    break :blk table;
};

pub fn resolveLegacyGlobalMixin(name: []const u8) ?Id {
    if (shared.identifierEq(name, "apply")) return meta_apply_mixin_id;
    if (shared.identifierEq(name, "load-css")) return meta_load_css_mixin_id;
    return null;
}

const ResolveRow = struct { m: []const u8, n: []const u8, id: Id };

fn buildResolveTable() []const ResolveRow {
    // zig fmt: off
    const rows: []const ResolveRow = &.{
        .{ .m = "math", .n = "abs", .id = 118 },
        .{ .m = "math", .n = "floor", .id = 1 },
        .{ .m = "math", .n = "ceil", .id = 2 },
        .{ .m = "math", .n = "round", .id = 113 },
        .{ .m = "math", .n = "min", .id = 116 },
        .{ .m = "math", .n = "max", .id = 117 },
        .{ .m = "math", .n = "div", .id = 6 },
        .{ .m = "math", .n = "percentage", .id = 7 },
        .{ .m = "math", .n = "unit", .id = 8 },
        .{ .m = "math", .n = "is-unitless", .id = 9 },
        .{ .m = "math", .n = "compatible", .id = 10 },
        .{ .m = "math", .n = "sqrt", .id = 11 },
        .{ .m = "math", .n = "pow", .id = 12 },
        .{ .m = "math", .n = "log", .id = 13 },
        .{ .m = "math", .n = "sin", .id = 14 },
        .{ .m = "math", .n = "cos", .id = 15 },
        .{ .m = "math", .n = "tan", .id = 16 },
        .{ .m = "math", .n = "asin", .id = 17 },
        .{ .m = "math", .n = "acos", .id = 18 },
        .{ .m = "math", .n = "atan", .id = 19 },
        .{ .m = "math", .n = "atan2", .id = 20 },
        .{ .m = "math", .n = "hypot", .id = 21 },
        .{ .m = "math", .n = "random", .id = 109 },
        .{ .m = "math", .n = "clamp", .id = 119 },
        // legacy global aliases (via resolveLegacyGlobal)
        .{ .m = "math", .n = "math-ceil", .id = 111 },
        .{ .m = "math", .n = "math-floor", .id = 112 },
        .{ .m = "math", .n = "math-round", .id = 3 },
        .{ .m = "math", .n = "math-min", .id = 114 },
        .{ .m = "math", .n = "math-max", .id = 115 },
        .{ .m = "string", .n = "index", .id = 22 },
        .{ .m = "string", .n = "insert", .id = 23 },
        .{ .m = "string", .n = "length", .id = 24 },
        .{ .m = "string", .n = "slice", .id = 25 },
        .{ .m = "string", .n = "split", .id = 26 },
        .{ .m = "string", .n = "to-lower-case", .id = 27 },
        .{ .m = "string", .n = "to-upper-case", .id = 28 },
        .{ .m = "string", .n = "quote", .id = 29 },
        .{ .m = "string", .n = "unquote", .id = 30 },
        .{ .m = "string", .n = "unique-id", .id = 31 },
        .{ .m = "selector", .n = "append", .id = 32 },
        .{ .m = "selector", .n = "nest", .id = 33 },
        .{ .m = "selector", .n = "parse", .id = 34 },
        .{ .m = "selector", .n = "unify", .id = 35 },
        .{ .m = "selector", .n = "is-superselector", .id = 36 },
        .{ .m = "selector", .n = "replace", .id = 37 },
        .{ .m = "selector", .n = "extend", .id = 38 },
        .{ .m = "selector", .n = "simple-selectors", .id = 140 },
        .{ .m = "color", .n = "rgb", .id = 39 },
        .{ .m = "color", .n = "rgba", .id = 40 },
        .{ .m = "color", .n = "hsl", .id = 41 },
        .{ .m = "color", .n = "hsla", .id = 42 },
        .{ .m = "color", .n = "mix", .id = 43 },
        .{ .m = "color", .n = "scale", .id = 49 },
        .{ .m = "color", .n = "adjust", .id = 50 },
        .{ .m = "color", .n = "change", .id = 51 },
        .{ .m = "color", .n = "color", .id = 52 },
        .{ .m = "color", .n = "red", .id = 53 },
        .{ .m = "color", .n = "green", .id = 54 },
        .{ .m = "color", .n = "blue", .id = 55 },
        .{ .m = "color", .n = "hue", .id = 56 },
        .{ .m = "color", .n = "saturation", .id = 57 },
        .{ .m = "color", .n = "lightness", .id = 58 },
        .{ .m = "color", .n = "alpha", .id = 59 },
        .{ .m = "color", .n = "opacity", .id = 184 },
        .{ .m = "color", .n = "whiteness", .id = 83 },
        .{ .m = "color", .n = "blackness", .id = 84 },
        .{ .m = "color", .n = "complement", .id = 85 },
        .{ .m = "color", .n = "adjust-hue", .id = 193 },
        .{ .m = "color", .n = "darken", .id = 194 },
        .{ .m = "color", .n = "desaturate", .id = 195 },
        .{ .m = "color", .n = "fade-in", .id = 196 },
        .{ .m = "color", .n = "fade-out", .id = 197 },
        .{ .m = "color", .n = "lighten", .id = 198 },
        .{ .m = "color", .n = "opacify", .id = 199 },
        .{ .m = "color", .n = "saturate", .id = 200 },
        .{ .m = "color", .n = "transparentize", .id = 201 },
        .{ .m = "color", .n = "invert", .id = 86 },
        .{ .m = "color", .n = "grayscale", .id = 87 },
        .{ .m = "color", .n = "ie-hex-str", .id = 90 },
        .{ .m = "color", .n = "hwb", .id = 91 },
        .{ .m = "color", .n = "lab", .id = 92 },
        .{ .m = "color", .n = "lch", .id = 93 },
        .{ .m = "color", .n = "oklab", .id = 94 },
        .{ .m = "color", .n = "oklch", .id = 95 },
        .{ .m = "color", .n = "is-legacy", .id = 96 },
        .{ .m = "color", .n = "is-in-gamut", .id = 97 },
        .{ .m = "color", .n = "is-missing", .id = 98 },
        .{ .m = "color", .n = "is-powerless", .id = 99 },
        .{ .m = "color", .n = "space", .id = 100 },
        .{ .m = "color", .n = "same", .id = 101 },
        .{ .m = "color", .n = "to-gamut", .id = 102 },
        .{ .m = "color", .n = "to-space", .id = 103 },
        .{ .m = "color", .n = "channel", .id = 81 },
        .{ .m = "list", .n = "append", .id = 60 },
        .{ .m = "list", .n = "index", .id = 61 },
        .{ .m = "list", .n = "join", .id = 62 },
        .{ .m = "list", .n = "length", .id = 63 },
        .{ .m = "list", .n = "nth", .id = 64 },
        .{ .m = "list", .n = "set-nth", .id = 65 },
        .{ .m = "list", .n = "slash", .id = 66 },
        .{ .m = "list", .n = "list-slash", .id = 66 },
        .{ .m = "list", .n = "zip", .id = 67 },
        .{ .m = "list", .n = "is-bracketed", .id = 68 },
        .{ .m = "list", .n = "list-separator", .id = 104 },
        .{ .m = "list", .n = "separator", .id = 104 },
        .{ .m = "map", .n = "get", .id = 69 },
        .{ .m = "map", .n = "has-key", .id = 70 },
        .{ .m = "map", .n = "merge", .id = 71 },
        .{ .m = "map", .n = "remove", .id = 72 },
        .{ .m = "map", .n = "keys", .id = 73 },
        .{ .m = "map", .n = "values", .id = 74 },
        .{ .m = "map", .n = "deep-merge", .id = 75 },
        .{ .m = "map", .n = "deep-remove", .id = 76 },
        .{ .m = "map", .n = "set", .id = 82 },
    };
    // zig fmt: on
    return rows;
}

/// `module` is `color` / `math` etc. (without `sass:`). Function name listed in resolve table  ->  Register builtin id.
pub fn fillBuiltinFunctionNameToIdMap(
    alloc: std.mem.Allocator,
    module: []const u8,
    out: *std.StringHashMapUnmanaged(Id),
) !void {
    const table = buildResolveTable();
    const meta_extra = if (std.mem.eql(u8, module, "meta")) meta_dispatch_abi.meta_builtin_specs.len else 0;
    try out.ensureUnusedCapacity(alloc, @intCast(table.len + meta_extra));
    for (table) |row| {
        if (!std.mem.eql(u8, row.m, module)) continue;
        if (isMixinOnlyId(row.id)) continue;
        // Internal names such as `list-separator` are no members.
        if (memberOrder(row.m, row.n) >= 1000) continue;
        if (out.contains(row.n)) continue;
        out.putAssumeCapacity(row.n, row.id);
    }
    if (meta_extra != 0) {
        for (meta_dispatch_abi.meta_builtin_specs) |spec| {
            if (isMixinOnlyId(spec.id)) continue;
            if (out.contains(spec.name)) continue;
            out.putAssumeCapacity(spec.name, spec.id);
        }
    }
}

/// `module` is `meta` etc. (without `sass:`). Mixin-only builtin name -> id.
pub fn fillBuiltinMixinNameToIdMap(
    alloc: std.mem.Allocator,
    module: []const u8,
    out: *std.StringHashMapUnmanaged(Id),
) !void {
    if (!std.mem.eql(u8, module, "meta")) return;
    try out.ensureUnusedCapacity(alloc, meta_dispatch_abi.meta_builtin_specs.len);
    for (meta_dispatch_abi.meta_builtin_specs) |spec| {
        if (!isMixinOnlyId(spec.id)) continue;
        if (out.contains(spec.name)) continue;
        out.putAssumeCapacity(spec.name, spec.id);
    }
}

/// Reverse lookup: builtin dispatch `Id`  ->  its registered name (for logging /
/// error messages). Returns null for unknown ids.
fn legacyIf(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "condition", "if-true", "if-false" }, 3);
    const condition = b[0] orelse return error.BuiltinArity;
    return (if (condition.isTruthy()) b[1] else b[2]) orelse error.BuiltinArity;
}

pub fn debugNameById(id: Id) ?[]const u8 {
    if (id == legacy_if_id) return "if";
    const table = buildResolveTable();
    for (table) |row| {
        if (row.id == id) {
            return row.n;
        }
    }
    for (meta_dispatch_abi.meta_builtin_specs) |spec| {
        if (spec.id == id) return spec.name;
    }
    return null;
}

extern fn zsass_builtin_meta_dispatch(
    ctx: *BuiltinContext,
    id: Id,
    args_ptr: [*]const Value,
    args_len: usize,
    arg_names_ptr: [*]const InternId,
    arg_names_len: usize,
    out_value: *Value,
) callconv(.c) meta_dispatch_abi.Status;

/// Unified entry for invoking a resolved builtin by `Id`. Dispatch-tier
/// builtins (meta module) trampoline through `zsass_builtin_meta_dispatch`;
/// the rest fan out to per-module inline tables. `arg_names` carries named
/// keyword arguments (interned); positional args come through `args`.
fn positionalCount(argc: usize, arg_names: []const InternId) usize {
    var n: usize = 0;
    while (n < argc and (n >= arg_names.len or arg_names[n] == .none)) n += 1;
    return n;
}

pub fn dispatch(ctx: *BuiltinContext, id: Id, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    if (meta_dispatch_abi.isDispatchId(id)) {
        var out: Value = Value.nil_v;
        const status = zsass_builtin_meta_dispatch(
            ctx,
            id,
            args.ptr,
            args.len,
            arg_names.ptr,
            arg_names.len,
            &out,
        );
        return switch (status) {
            .ok => out,
            else => meta_dispatch_abi.builtinErrorFromStatus(status),
        };
    }
    return switch (id) {
        0 => math.math_abs(ctx, args, arg_names),
        118 => math.math_abs_module(ctx, args, arg_names),
        119 => math.math_clamp_module(ctx, args, arg_names),
        1 => math.math_floor(ctx, args, arg_names),
        2 => math.math_ceil(ctx, args, arg_names),
        3 => math.math_round(ctx, args, arg_names),
        4 => math.math_min(ctx, args, arg_names),
        5 => math.math_max(ctx, args, arg_names),
        6 => math.math_div(ctx, args, arg_names),
        7 => math.math_percentage(ctx, args),
        8 => math.math_unit(ctx, args),
        9 => math.math_is_unitless(ctx, args),
        10 => math.math_compatible(ctx, args),
        11 => math.math_sqrt(ctx, args),
        12 => math.math_pow(ctx, args, arg_names),
        13 => math.math_log(ctx, args, arg_names),
        14 => math.math_sin(ctx, args),
        15 => math.math_cos(ctx, args),
        16 => math.math_tan(ctx, args),
        17 => math.math_asin(ctx, args),
        18 => math.math_acos(ctx, args),
        19 => math.math_atan(ctx, args),
        20 => math.math_atan2(ctx, args, arg_names),
        21 => math.math_hypot(ctx, args, arg_names),
        105 => math.math_exp(ctx, args),
        106 => math.math_sign(ctx, args),
        107 => math.math_mod(ctx, args, arg_names),
        108 => math.math_rem(ctx, args, arg_names),
        109 => math.math_random(ctx, args, arg_names),
        110 => math.math_clamp(ctx, args, arg_names),
        111 => math.math_ceil(ctx, args, arg_names),
        112 => math.math_floor(ctx, args, arg_names),
        113 => math.math_round_namespaced(ctx, args, arg_names),
        114 => math.math_min(ctx, args, arg_names),
        115 => math.math_max(ctx, args, arg_names),
        116 => math.math_min_module(ctx, args, arg_names),
        117 => math.math_max_module(ctx, args, arg_names),
        22 => string.string_index(ctx, args, arg_names),
        23 => string.string_insert(ctx, args, arg_names),
        24 => string.string_length(ctx, args),
        25 => string.string_slice(ctx, args, arg_names),
        26 => string.string_split(ctx, args, arg_names),
        27 => string.string_to_lower(ctx, args),
        28 => string.string_to_upper(ctx, args),
        29 => string.string_quote(ctx, args),
        30 => string.string_unquote(ctx, args),
        31 => string.string_unique_id(ctx, args),
        // Their rest parameter takes the arguments passed by position; one
        // passed by name is reported once they have run.
        32 => selector.selector_append(ctx, args[0..positionalCount(args.len, arg_names)]),
        33 => selector.selector_nest(ctx, args[0..positionalCount(args.len, arg_names)]),
        34 => selector.selector_parse(ctx, args, arg_names),
        35 => selector.selector_unify(ctx, args, arg_names),
        36 => selector.selector_is_super(ctx, args, arg_names),
        37 => selector.selector_replace(ctx, args, arg_names),
        38 => selector.selector_extend(ctx, args, arg_names),
        140 => selector.selector_simple_selectors(ctx, args, arg_names),
        39 => color.color_rgb(ctx, args, arg_names),
        40 => color.color_rgba(ctx, args, arg_names),
        41 => color.color_hsl(ctx, args, arg_names),
        42 => color.color_hsla(ctx, args, arg_names),
        43 => color.color_mix(ctx, args, arg_names),
        44 => color.color_lighten(ctx, args),
        45 => color.color_darken(ctx, args),
        46 => color.color_saturate(ctx, args),
        47 => color.color_desaturate(ctx, args),
        48 => color.color_adjust_hue(ctx, args),
        49 => color.color_scale(ctx, args, arg_names),
        50 => color.color_adjust(ctx, args, arg_names),
        51 => color.color_change(ctx, args, arg_names),
        52 => color.color_color(ctx, args, arg_names),
        53 => color.color_red(ctx, args),
        54 => color.color_green(ctx, args),
        55 => color.color_blue(ctx, args),
        56 => color.color_hue(ctx, args),
        57 => color.color_saturation(ctx, args),
        58 => color.color_lightness(ctx, args),
        59 => color.color_alpha(ctx, args, arg_names),
        184 => color.color_opacity(ctx, args, arg_names),
        185 => color.global_alpha(ctx, args, arg_names),
        186 => color.global_opacity(ctx, args, arg_names),
        83 => color.color_whiteness(ctx, args),
        84 => color.color_blackness(ctx, args),
        85 => color.color_complement(ctx, args, arg_names),
        86 => color.color_invert(ctx, args, arg_names),
        87 => color.color_grayscale(ctx, args),
        187 => color.global_grayscale(ctx, args),
        88 => color.color_opacify(ctx, args),
        89 => color.color_transparentize(ctx, args),
        90 => color.color_ie_hex_str(ctx, args),
        91 => color.color_hwb(ctx, args, arg_names),
        global_hwb_id => color.global_hwb(ctx, args, arg_names),
        calc_value_check_id => math.calcValueCheck(ctx, args),
        for_bound_check_id => math.forBoundCheck(ctx, args),
        known_value_id => blk: {
            known_value_reads += 1;
            break :blk if (args.len == 1) args[0] else error.BuiltinArity;
        },
        legacy_if_id => legacyIf(ctx, args, arg_names),
        193...201 => color.notInColorModule(ctx, args, arg_names, not_in_color_module_names[id - not_in_color_module_first_id]),
        60 => list.list_append(ctx, args, arg_names),
        61 => list.list_index(ctx, args, arg_names),
        62 => list.list_join(ctx, args, arg_names),
        63 => list.list_length(ctx, args, arg_names),
        64 => list.list_nth(ctx, args, arg_names),
        65 => list.list_set_nth(ctx, args, arg_names),
        66 => list.list_slash(ctx, args, arg_names),
        67 => list.list_zip(ctx, args),
        68 => list.list_is_bracketed(ctx, args, arg_names),
        104 => list.list_separator(ctx, args, arg_names),
        69 => map.map_get(ctx, args),
        70 => map.map_has_key(ctx, args),
        71 => map.map_merge(ctx, args),
        72 => map.map_remove(ctx, args, arg_names),
        73 => map.map_keys(ctx, args),
        74 => map.map_values(ctx, args),
        75 => map.map_deep_merge(ctx, args),
        76 => map.map_deep_remove(ctx, args),
        82 => map.map_set(ctx, args, arg_names),
        81 => color.color_channel(ctx, args, arg_names),
        92 => color.color_lab(ctx, args, arg_names),
        93 => color.color_lch(ctx, args, arg_names),
        94 => color.color_oklab(ctx, args, arg_names),
        95 => color.color_oklch(ctx, args, arg_names),
        96 => color.color_is_legacy(ctx, args, arg_names),
        97 => color.color_is_in_gamut(ctx, args, arg_names),
        98 => color.color_is_missing(ctx, args, arg_names),
        99 => color.color_is_powerless(ctx, args, arg_names),
        100 => color.color_space(ctx, args, arg_names),
        101 => color.color_same(ctx, args, arg_names),
        102 => color.color_to_gamut(ctx, args, arg_names),
        103 => color.color_to_space(ctx, args, arg_names),
        else => error.BuiltinUnsupported,
    };
}

const testing = std.testing;

test "resolveLegacyGlobal: css math names are case-insensitive" {
    try testing.expectEqual(@as(?Id, 0), resolveLegacyGlobal("AbS"));
    try testing.expectEqual(@as(?Id, 118), resolve("math", "abs"));
    // The bare globals are CSS min()/max(), which keep incompatible units as
    // CSS; the sass:math members refuse them.
    try testing.expectEqual(@as(?Id, 4), resolveLegacyGlobal("MiN"));
    try testing.expectEqual(@as(?Id, 5), resolveLegacyGlobal("MaX"));
    try testing.expectEqual(@as(?Id, 116), resolve("math", "min"));
    try testing.expectEqual(@as(?Id, 117), resolve("math", "max"));
    try testing.expectEqual(@as(?Id, 110), resolveLegacyGlobal("ClAmP"));
    try testing.expectEqual(@as(?Id, 119), resolve("math", "clamp"));
    try testing.expectEqual(resolve("math", "hypot"), resolveLegacyGlobal("hYpOt"));
    // mod/rem/exp/sign exist only as bare CSS L4 globals, not as sass:math members.
    try testing.expectEqual(@as(?Id, null), resolve("math", "mod"));
    try testing.expectEqual(@as(?Id, null), resolve("math", "rem"));
    try testing.expectEqual(@as(?Id, 107), resolveLegacyGlobal("MoD"));
    try testing.expectEqual(@as(?Id, 108), resolveLegacyGlobal("ReM"));
    try testing.expectEqual(@as(?Id, 105), resolveLegacyGlobal("ExP"));
    try testing.expectEqual(@as(?Id, 106), resolveLegacyGlobal("SiGn"));
}

test "resolveLegacyGlobal: scale keeps CSS transform passthrough" {
    try testing.expectEqual(@as(?Id, null), resolveLegacyGlobal("ScAlE"));
}

test "resolveLegacyGlobal: meta names accept underscores but keep case-sensitive CSS fallback" {
    try testing.expectEqual(resolve("meta", "type-of"), resolveLegacyGlobal("type_of"));
    try testing.expectEqual(resolve("meta", "feature-exists"), resolveLegacyGlobal("feature_exists"));
    try testing.expectEqual(@as(?Id, null), resolveLegacyGlobal("TYPE-OF"));
}

/// The order the official CLI lists a built-in module's members in.
const member_orders = [_]struct { module: []const u8, names: []const []const u8 }{
    .{ .module = "math", .names = &.{ "abs", "acos", "asin", "atan", "atan2", "ceil", "clamp", "cos", "compatible", "floor", "hypot", "is-unitless", "log", "max", "min", "percentage", "pow", "random", "round", "sin", "sqrt", "tan", "unit", "div", "e", "pi", "epsilon", "max-safe-integer", "min-safe-integer", "max-number", "min-number" } },
    .{ .module = "string", .names = &.{ "unquote", "quote", "to-upper-case", "to-lower-case", "length", "insert", "index", "slice", "unique-id", "split" } },
    .{ .module = "list", .names = &.{ "length", "nth", "set-nth", "join", "append", "zip", "index", "is-bracketed", "separator", "slash" } },
    .{ .module = "map", .names = &.{ "get", "set", "merge", "remove", "keys", "values", "has-key", "deep-merge", "deep-remove" } },
    .{ .module = "selector", .names = &.{ "is-superselector", "simple-selectors", "parse", "nest", "append", "extend", "replace", "unify" } },
    .{ .module = "color", .names = &.{ "red", "green", "blue", "mix", "invert", "hue", "saturation", "lightness", "adjust-hue", "lighten", "darken", "saturate", "desaturate", "grayscale", "hwb", "whiteness", "blackness", "opacify", "fade-in", "transparentize", "fade-out", "alpha", "opacity", "space", "to-space", "is-legacy", "is-missing", "is-in-gamut", "to-gamut", "channel", "same", "is-powerless", "complement", "adjust", "scale", "change", "ie-hex-str" } },
    .{ .module = "meta", .names = &.{ "feature-exists", "inspect", "type-of", "keywords", "calc-name", "calc-args", "accepts-content", "global-variable-exists", "variable-exists", "function-exists", "mixin-exists", "content-exists", "module-variables", "module-functions", "module-mixins", "get-function", "get-mixin", "get-module", "load", "call", "css", "load-css", "apply" } },
};

/// A member's place in that order: in `module`, or in any module when
/// `module` is empty. Unknown names come last.
pub fn memberOrder(module: []const u8, name: []const u8) u32 {
    for (member_orders) |row| {
        if (module.len > 0 and !std.mem.eql(u8, row.module, module)) continue;
        for (row.names, 0..) |n, i| {
            if (n.len != name.len) continue;
            var same = true;
            for (n, name) |a, b| {
                if (a != b and !((a == '-' and b == '_') or (a == '_' and b == '-'))) same = false;
            }
            if (same) return @intCast(i);
        }
        if (module.len > 0) break;
    }
    return 1000;
}

/// The member a forwarded built-in function is, by the name it is
/// forwarded as: the longest member name `key` ends with. Null for a name
/// the official CLI does not list.
pub fn forwardedMember(id: Id, key: []const u8) ?struct { name: []const u8, order: u32 } {
    const table = buildResolveTable();
    var best: ?[]const u8 = null;
    var best_module: []const u8 = "";
    // The longest member name `key` ends with that the official CLI lists:
    // an internal alias such as `list-slash` is no member.
    for (table) |row| {
        if (row.id != id or !std.mem.endsWith(u8, key, row.n)) continue;
        if (memberOrder(row.m, row.n) >= 1000) continue;
        if (best == null or row.n.len > best.?.len) {
            best = row.n;
            best_module = row.m;
        }
    }
    for (meta_dispatch_abi.meta_builtin_specs) |spec| {
        if (spec.id != id or !std.mem.endsWith(u8, key, spec.name)) continue;
        if (memberOrder("meta", spec.name) >= 1000) continue;
        if (best == null or spec.name.len > best.?.len) {
            best = spec.name;
            best_module = "meta";
        }
    }
    const name = best orelse return null;
    const order = memberOrder(best_module, name);
    // Grouped by module; the order of the modules themselves is not kept.
    var module_rank: u32 = 0;
    for (member_orders, 0..) |row, i| {
        if (std.mem.eql(u8, row.module, best_module)) module_rank = @intCast(i);
    }
    return .{ .name = name, .order = module_rank * 100 + order };
}

/// The variables of `sass:math`, in the order the official CLI lists them.
pub const math_variable_names = [_][]const u8{ "e", "pi", "epsilon", "max-safe-integer", "min-safe-integer", "max-number", "min-number" };
