//! Runtime-backed sass:meta builtins.
const std = @import("std");
const value_format = @import("value_format.zig");
const stack_guard = @import("stack_guard.zig");
const color_format = @import("../color/color_format.zig");
const shared = @import("../builtin/shared.zig");
const meta_helpers = @import("../builtin/meta_helpers.zig");
const value_mod = @import("value.zig");
const css_utils = @import("css_utils.zig");
const calc_utils = @import("calc_utils.zig");
const vm_mod = @import("vm.zig");
const resolver = @import("../resolve/resolver.zig");
const color_mod = @import("../color/color.zig");
const meta_dispatch_abi = @import("../builtin/meta_dispatch_abi.zig");

const Value = shared.Value;
const BuiltinContext = shared.BuiltinContext;
const BuiltinError = shared.BuiltinError;
const InternId = shared.InternId;
const Id = shared.Id;
const color_preserve_slash_marker = "\x01zsass-color-preserve-slash:";

const expectArity = shared.expectArity;
const internString = shared.internString;
const reportArgumentTypeMismatch = shared.reportArgumentTypeMismatch;

const VM = vm_mod.VM;
const error_format = @import("error_format.zig");
const deprecation_mod = @import("deprecation.zig");
const vm_module_load = @import("vm_module_load.zig");
const vm_dispatch = @import("vm_dispatch.zig");
const meta_escape = @import("meta_escape.zig");

fn getVM(ctx: *BuiltinContext) *VM {
    return @ptrCast(@alignCast(ctx.vm));
}

const ModuleId = union(enum) {
    current,
    user: u32,
    builtin: []const u8,
    not_found,
};

const CalcCall = struct {
    name: []const u8,
    args_text: []const u8,
};

const MapPair = struct {
    key: Value,
    value: Value,
};

const LookupIdResult = struct {
    key: []const u8,
    value: u32,
};

const LookupCallableResult = struct {
    key: []const u8,
    value: resolver.CallableTarget,
};

const LookupVarTargetResult = struct {
    key: []const u8,
    value: resolver.VarTarget,
};

fn trimSassNamespace(name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, "sass:")) name["sass:".len..] else name;
}

fn findUseBinding(
    use_map: *const std.StringHashMapUnmanaged(resolver.UseBinding),
    module_name: []const u8,
) ?resolver.UseBinding {
    if (use_map.get(module_name)) |binding| return binding;

    const trimmed = trimSassNamespace(module_name);
    if (!std.mem.eql(u8, trimmed, module_name)) {
        if (use_map.get(trimmed)) |binding| return binding;
    }
    return null;
}

/// The value of `name` in `map`, `_` and `-` being the same.
fn sassNameIn(comptime V: type, map: *const std.StringHashMapUnmanaged(V), name: []const u8) ?V {
    if (map.get(name)) |v| return v;
    var it = map.iterator();
    while (it.next()) |entry| {
        if (@import("../builtin/mod.zig").identifierEqSassCase(entry.key_ptr.*, name)) return entry.value_ptr.*;
    }
    return null;
}

fn voidMapContainsIdentifier(map: *const std.StringHashMapUnmanaged(void), name: []const u8) bool {
    if (map.contains(name)) return true;
    var it = map.iterator();
    while (it.next()) |entry| {
        if (shared.identifierEq(entry.key_ptr.*, name)) return true;
    }
    return false;
}

fn lookupIdentifierId(map: *const std.StringHashMapUnmanaged(u32), name: []const u8) ?LookupIdResult {
    var it = map.iterator();
    while (it.next()) |entry| {
        if (shared.identifierEq(entry.key_ptr.*, name)) {
            return .{
                .key = entry.key_ptr.*,
                .value = entry.value_ptr.*,
            };
        }
    }
    return null;
}

fn lookupIdentifierCallable(
    map: *const std.StringHashMapUnmanaged(resolver.CallableTarget),
    name: []const u8,
) ?LookupCallableResult {
    var it = map.iterator();
    while (it.next()) |entry| {
        if (shared.identifierEq(entry.key_ptr.*, name)) {
            return .{
                .key = entry.key_ptr.*,
                .value = entry.value_ptr.*,
            };
        }
    }
    return null;
}

fn lookupIdentifierVarTarget(
    map: *const std.StringHashMapUnmanaged(resolver.VarTarget),
    name: []const u8,
) ?LookupVarTargetResult {
    var it = map.iterator();
    while (it.next()) |entry| {
        if (shared.identifierEq(entry.key_ptr.*, name)) {
            return .{
                .key = entry.key_ptr.*,
                .value = entry.value_ptr.*,
            };
        }
    }
    return null;
}

fn moduleDeclaredVarExists(vm: *VM, module_id: u32, name: []const u8) bool {
    if (module_id >= vm.program.modules.len) return false;
    const mod = &vm.program.modules[module_id];
    const local = lookupIdentifierId(&mod.global_slots, name) orelse return false;
    return vm.isModuleGlobalDeclared(module_id, local.value);
}

fn internDisplayIdentifier(ctx: *BuiltinContext, raw: []const u8) BuiltinError!InternId {
    if (std.mem.findScalar(u8, raw, '_') == null) return internString(ctx, raw);
    const buf = try ctx.allocator.dupe(u8, raw);
    defer ctx.allocator.free(buf);
    for (buf) |*c| {
        if (c.* == '_') c.* = '-';
    }
    return internString(ctx, buf);
}

fn internQualifiedDisplayIdentifier(ctx: *BuiltinContext, module_name: []const u8, raw: []const u8) BuiltinError!InternId {
    const member_id = try internDisplayIdentifier(ctx, raw);
    const member = ctx.intern_pool.get(member_id);
    const full = try ctx.allocator.print("{s}.{s}", .{ module_name, member });
    defer ctx.allocator.free(full);
    return internString(ctx, full);
}

fn memberTargetOrder(module_id: u32, id: anytype) u64 {
    return (@as(u64, module_id) << 33) | (@as(u64, 1) << 32) | @as(u64, @intCast(id));
}

/// A built-in module's member forwarded by module `mid`: after the members
/// of the modules it forwards, before its own.
fn forwardedBuiltinOrder(mid: u32, order: u32) u64 {
    return (@as(u64, mid) << 33) | order;
}

/// The members in the order the official CLI lists them.
fn sortMapPairsByOrder(items: []MapPair, orders: []u64) void {
    std.debug.assert(items.len == orders.len);
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        var j = i;
        while (j > 0 and orders[j - 1] > orders[j]) : (j -= 1) {
            std.mem.swap(MapPair, &items[j - 1], &items[j]);
            std.mem.swap(u64, &orders[j - 1], &orders[j]);
        }
    }
}

fn sortMapPairs(ctx: *BuiltinContext, items: []MapPair) void {
    const Ctx = struct {
        ctx: *BuiltinContext,

        fn keyBytes(self: @This(), v: Value) []const u8 {
            if (v.isString()) return self.ctx.intern_pool.get(v.stringIntern());
            return "";
        }

        fn lessThan(self: @This(), lhs: MapPair, rhs: MapPair) bool {
            return std.mem.lessThan(u8, self.keyBytes(lhs.key), self.keyBytes(rhs.key));
        }
    };
    std.sort.block(MapPair, items, Ctx{ .ctx = ctx }, Ctx.lessThan);
}

fn pushMapPairs(ctx: *BuiltinContext, pairs: []const MapPair) BuiltinError!Value {
    const owned = try ctx.allocator.alloc(Value, pairs.len * 2);
    for (pairs, 0..) |pair, i| {
        owned[i * 2] = pair.key;
        owned[i * 2 + 1] = pair.value;
    }
    const handle: u32 = @intCast(ctx.list_pool.items.len);
    {
        errdefer ctx.allocator.free(owned);
        try ctx.list_pool.append(ctx.allocator, owned);
    }
    // After `append` succeeds the pool holds a borrowed pointer into
    // `owned`; if the hook fails we must pop+free atomically.
    errdefer {
        _ = ctx.list_pool.pop();
        ctx.allocator.free(owned);
    }
    try shared.maybeNoteListParentSelNoneHook(ctx, handle, owned);
    return Value.listWithMeta(handle, .comma, false, true);
}

fn callableWithPreboundFlag(ctx: *BuiltinContext, value: Value) BuiltinError!Value {
    if (value.kind() != .callable) return value;
    const flags = value.callableRawFlags(ctx.callable_payload_pool);
    if ((flags & value_mod.callable_flag_prebound) != 0) return value;
    return try Value.callableMake(
        value.callableHandle(ctx.callable_payload_pool),
        flags | value_mod.callable_flag_prebound,
        value.callableModuleId(ctx.callable_payload_pool),
        value.callableNameIntern(ctx.callable_payload_pool),
        ctx.callable_payload_pool,
        ctx.allocator,
    );
}

fn makeGlobalFunctionCallable(ctx: *BuiltinContext, builtin_id: u32, name: []const u8) BuiltinError!Value {
    return try Value.callableMake(
        builtin_id,
        value_mod.callable_flag_is_builtin | value_mod.callable_flag_is_global,
        0,
        try internDisplayIdentifier(ctx, name),
        ctx.callable_payload_pool,
        ctx.allocator,
    );
}

fn makeBuiltinFunctionCallable(ctx: *BuiltinContext, builtin_id: u32, display_name: []const u8, css: bool) BuiltinError!Value {
    var flags: u16 = value_mod.callable_flag_is_builtin;
    if (css) flags |= value_mod.callable_flag_is_css;
    return try Value.callableMake(
        builtin_id,
        flags,
        0,
        try internDisplayIdentifier(ctx, display_name),
        ctx.callable_payload_pool,
        ctx.allocator,
    );
}

fn makeCssFunctionCallable(ctx: *BuiltinContext, display_name: []const u8) BuiltinError!Value {
    return try Value.callableMake(
        0,
        value_mod.callable_flag_is_css,
        0,
        try internDisplayIdentifier(ctx, display_name),
        ctx.callable_payload_pool,
        ctx.allocator,
    );
}

fn makeUserFunctionCallable(ctx: *BuiltinContext, module_id: u32, function_id: u32, display_name: []const u8) BuiltinError!Value {
    const vm = getVM(ctx);
    var flags: u16 = value_mod.callable_flag_has_module | value_mod.callable_flag_prebound;
    if (module_id < vm.program.modules.len and function_id < vm.program.modules[module_id].functions.len and
        vm.program.modules[module_id].functions[function_id].captures_callers_locals)
    {
        flags |= value_mod.callable_flag_capture_callers_locals;
    }
    return try Value.callableMake(
        function_id,
        flags,
        @truncate(module_id),
        try internDisplayIdentifier(ctx, display_name),
        ctx.callable_payload_pool,
        ctx.allocator,
    );
}

fn makeUserFunctionCallableQualified(ctx: *BuiltinContext, module_name: []const u8, module_id: u32, function_id: u32, display_name: []const u8) BuiltinError!Value {
    const vm = getVM(ctx);
    var flags: u16 = value_mod.callable_flag_has_module | value_mod.callable_flag_prebound;
    if (module_id < vm.program.modules.len and function_id < vm.program.modules[module_id].functions.len and
        vm.program.modules[module_id].functions[function_id].captures_callers_locals)
    {
        flags |= value_mod.callable_flag_capture_callers_locals;
    }
    return try Value.callableMake(
        function_id,
        flags,
        @truncate(module_id),
        try internQualifiedDisplayIdentifier(ctx, module_name, display_name),
        ctx.callable_payload_pool,
        ctx.allocator,
    );
}

fn makeModuleFunctionCallable(ctx: *BuiltinContext, module_name: ?[]const u8, module_id: u32, function_id: u32, display_name: []const u8) BuiltinError!Value {
    if (module_name) |label| return makeUserFunctionCallableQualified(ctx, label, module_id, function_id, display_name);
    return makeUserFunctionCallable(ctx, module_id, function_id, display_name);
}

fn makeBuiltinMixinCallable(ctx: *BuiltinContext, builtin_id: u32, display_name: []const u8, accepts_content: bool) BuiltinError!Value {
    var flags: u16 = value_mod.callable_flag_is_mixin | value_mod.callable_flag_is_builtin;
    if (accepts_content) flags |= value_mod.callable_flag_accepts_content;
    return try Value.callableMake(
        builtin_id,
        flags,
        0,
        try internDisplayIdentifier(ctx, display_name),
        ctx.callable_payload_pool,
        ctx.allocator,
    );
}

fn makeUserMixinCallable(ctx: *BuiltinContext, module_id: u32, mixin_id: u32, display_name: []const u8, accepts_content: bool) BuiltinError!Value {
    var flags: u16 = value_mod.callable_flag_is_mixin | value_mod.callable_flag_has_module | value_mod.callable_flag_prebound;
    if (accepts_content) flags |= value_mod.callable_flag_accepts_content;
    const vm = getVM(ctx);
    if (module_id < vm.program.modules.len and mixin_id < vm.program.modules[module_id].mixins.len and
        vm.program.modules[module_id].mixins[mixin_id].captures_callers_locals)
    {
        flags |= value_mod.callable_flag_capture_callers_locals;
    }
    return try Value.callableMake(
        mixin_id,
        flags,
        @truncate(module_id),
        try internDisplayIdentifier(ctx, display_name),
        ctx.callable_payload_pool,
        ctx.allocator,
    );
}

fn makeUserMixinCallableQualified(ctx: *BuiltinContext, module_name: []const u8, module_id: u32, mixin_id: u32, display_name: []const u8, accepts_content: bool) BuiltinError!Value {
    var flags: u16 = value_mod.callable_flag_is_mixin | value_mod.callable_flag_has_module | value_mod.callable_flag_prebound;
    if (accepts_content) flags |= value_mod.callable_flag_accepts_content;
    const vm = getVM(ctx);
    if (module_id < vm.program.modules.len and mixin_id < vm.program.modules[module_id].mixins.len and
        vm.program.modules[module_id].mixins[mixin_id].captures_callers_locals)
    {
        flags |= value_mod.callable_flag_capture_callers_locals;
    }
    return try Value.callableMake(
        mixin_id,
        flags,
        @truncate(module_id),
        try internQualifiedDisplayIdentifier(ctx, module_name, display_name),
        ctx.callable_payload_pool,
        ctx.allocator,
    );
}

fn isCalcName(name: []const u8) bool {
    return shared.identifierEq(name, "calc") or
        shared.identifierEq(name, "clamp") or
        shared.identifierEq(name, "min") or
        shared.identifierEq(name, "max");
}

/// `wide`: any calculation function's name, for a value known to be a
/// calculation; otherwise those whose call text alone says so.
fn parseCalculationCall(raw: []const u8, wide: bool) ?CalcCall {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const lparen = std.mem.findScalar(u8, text, '(') orelse return null;
    if (text.len < lparen + 2 or text[text.len - 1] != ')') return null;

    const name = std.mem.trim(u8, text[0..lparen], " \t\r\n");
    if (name.len == 0) return null;
    if (!isCalcName(name) and !(wide and (css_utils.isCalculationFunctionName(name) or shared.identifierEq(name, "calc-size")))) return null;

    var depth: u32 = 0;
    var in_quote: u8 = 0;
    var i: usize = lparen;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_quote != 0) {
            if (c == '\\' and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == in_quote) in_quote = 0;
            continue;
        }

        switch (c) {
            '"', '\'' => in_quote = c,
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0 and i != text.len - 1) return null;
            },
            else => {},
        }
    }

    if (depth != 0 or in_quote != 0) return null;
    return .{
        .name = name,
        .args_text = text[lparen + 1 .. text.len - 1],
    };
}

fn splitCalculationArgs(
    alloc: std.mem.Allocator,
    args_text: []const u8,
    out: *std.ArrayListUnmanaged([]const u8),
) BuiltinError!void {
    const all_trimmed = std.mem.trim(u8, args_text, " \t\r\n");
    if (all_trimmed.len == 0) return;

    var depth: u32 = 0;
    var in_quote: u8 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < args_text.len) : (i += 1) {
        const c = args_text[i];
        if (in_quote != 0) {
            if (c == '\\' and i + 1 < args_text.len) {
                i += 1;
                continue;
            }
            if (c == in_quote) in_quote = 0;
            continue;
        }

        switch (c) {
            '"', '\'' => in_quote = c,
            '(' => depth += 1,
            ')' => {
                if (depth > 0) depth -= 1;
            },
            ',' => {
                if (depth == 0) {
                    const piece = std.mem.trim(u8, args_text[start..i], " \t\r\n");
                    try out.append(alloc, piece);
                    start = i + 1;
                }
            },
            else => {},
        }
    }

    const tail = std.mem.trim(u8, args_text[start..], " \t\r\n");
    try out.append(alloc, tail);
}

fn isUnitChar(c: u8) bool {
    return std.ascii.isAlphabetic(c) or std.ascii.isDigit(c) or c == '%' or c == '-' or c == '_';
}

fn parseSimpleNumber(ctx: *BuiltinContext, raw: []const u8) BuiltinError!?Value {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return null;

    var i: usize = 0;
    if (text[i] == '+' or text[i] == '-') i += 1;

    var saw_digit = false;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
        saw_digit = true;
    }
    if (i < text.len and text[i] == '.') {
        i += 1;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
            saw_digit = true;
        }
    }
    if (!saw_digit) return null;

    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        const exp_mark = i;
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        const exp_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
        if (exp_start == i) return null;
        if (exp_mark == 0) return null;
    }

    const number_part = text[0..i];
    const unit_part = text[i..];
    for (unit_part) |c| {
        if (!isUnitChar(c)) return null;
    }

    const value = std.fmt.parseFloat(f64, number_part) catch return null;
    if (unit_part.len == 0) return Value.numberUnitless(value);
    const unit_id = try internString(ctx, unit_part);
    return try Value.number(value, unit_id, ctx.number_pool, ctx.allocator);
}

fn calcArgToValue(ctx: *BuiltinContext, raw: []const u8, simplify_number: bool) BuiltinError!Value {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        const id_empty = try internString(ctx, "");
        return Value.string(id_empty, false);
    }
    if (simplify_number) {
        if (try parseSimpleNumber(ctx, trimmed)) |num_v| return num_v;
    }
    const id = try internString(ctx, trimmed);
    // An argument that is itself a calculation stays one.
    if (parseCalculationCall(trimmed, true) != null) return Value.string(id, false).withCalculation();
    return Value.string(id, false);
}

fn pushCommaList(ctx: *BuiltinContext, items: []const Value) BuiltinError!Value {
    const h: u32 = @intCast(ctx.list_pool.items.len);
    const owned = try ctx.allocator.dupe(Value, items);
    {
        errdefer ctx.allocator.free(owned);
        try ctx.list_pool.append(ctx.allocator, owned);
    }
    errdefer {
        _ = ctx.list_pool.pop();
        ctx.allocator.free(owned);
    }
    try shared.maybeNoteListParentSelNoneHook(ctx, h, owned);
    return Value.listWithComma(h, false);
}

fn calcTypeTagForString(ctx: *BuiltinContext, v: Value) BuiltinError!?[]const u8 {
    if (v.stringQuoted(ctx.string_flags_pool.items) or v.stringFromInspect(ctx.string_flags_pool.items)) return null;

    const raw = shared.stripCalcArgMarker(ctx.intern_pool.get(v.stringIntern()));
    if (color_mod.lookupNamedColor(raw) != null) return "color";
    // An unquoted string that only reads like a calculation is a string.
    if (!v.stringIsCalculation()) return null;

    const calc = parseCalculationCall(raw, true) orelse return null;
    if (shared.identifierEq(calc.name, "calc")) {
        var args: std.ArrayListUnmanaged([]const u8) = .empty;
        defer args.deinit(ctx.allocator);
        try splitCalculationArgs(ctx.allocator, calc.args_text, &args);
        if (args.items.len == 1) {
            if ((try parseSimpleNumber(ctx, args.items[0])) != null) return "number";
        }
    }
    return "calculation";
}

fn builtinFunctionExistsCompat(ctx: *BuiltinContext, module_name: []const u8, function_name: []const u8) BuiltinError!bool {
    return (try builtinFunctionIdCompat(ctx, module_name, function_name)) != null;
}

fn builtinFunctionIdCompat(ctx: *BuiltinContext, module_name: []const u8, function_name: []const u8) BuiltinError!?u32 {
    const builtin_mod = @import("../builtin/mod.zig");
    if (builtin_mod.resolveMember(module_name, function_name)) |id| return id;
    if (std.mem.findScalar(u8, function_name, '_') != null) {
        const normalized = try ctx.allocator.dupe(u8, function_name);
        defer ctx.allocator.free(normalized);
        for (normalized) |*ch| {
            if (ch.* == '_') ch.* = '-';
        }
        if (builtin_mod.resolveMember(module_name, normalized)) |id| return id;
    }
    return null;
}

fn reportModuleArgumentMismatch(ctx: *BuiltinContext, value: Value) BuiltinError {
    return shared.reportArgumentMismatchPhrase(ctx, "module", value, "neither a string nor a module reference");
}

fn reportMissingNamespace(namespace: []const u8) BuiltinError {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "There is no module with namespace \"{s}\".", .{namespace}) catch return error.SassError;
    error_format.setContextMessage(msg);
    return error.SassError;
}

fn makeBuiltinModuleRef(ctx: *BuiltinContext, name: []const u8) BuiltinError!Value {
    return vm_module_load.makeBuiltinModuleRef(getVM(ctx), name);
}

fn makeUserModuleRef(ctx: *BuiltinContext, module_id: u32) BuiltinError!Value {
    return vm_module_load.makeUserModuleRef(getVM(ctx), module_id);
}

fn moduleRefTarget(ctx: *BuiltinContext, ref: Value) ModuleId {
    return switch (vm_module_load.resolveModuleRef(getVM(ctx), ref)) {
        .builtin => |name| .{ .builtin = name },
        .user => |mid| .{ .user = mid },
        .not_found => .not_found,
    };
}

/// The `meta-escape` warning for a string given as a name.
fn warnEscapedName(ctx: *BuiltinContext, comptime function: []const u8, use: meta_escape.Use, name_v: Value) BuiltinError!void {
    if (name_v.kind() != .string) return;
    const opts = ctx.deprecation_opts orelse return;
    if (!deprecation_mod.mayReport(opts, .meta_escape)) return;
    const quoted = name_v.stringQuoted(ctx.string_flags_pool.items);
    const inspected = if (quoted) try valueToInspectCssString(ctx, name_v) else "";
    defer if (quoted) ctx.allocator.free(inspected);
    try meta_escape.warn(ctx.allocator, opts, function, use, .{
        .text = ctx.intern_pool.get(name_v.stringIntern()),
        .quoted = quoted,
        .inspected = inspected,
    });
}

/// The `meta-escape` warning for the name of an argument in a map, at the
/// current span.
pub fn warnEscapedArgumentName(vm: *VM, name_v: Value) BuiltinError!void {
    var ctx = vm_dispatch.builtinContext(vm);
    const saved_site = deprecation_mod.builtin_call_site;
    deprecation_mod.builtin_call_site = vm_dispatch.builtinCallSiteOf(vm);
    defer deprecation_mod.builtin_call_site = saved_site;
    try warnEscapedName(&ctx, "", .argument, name_v);
}

/// The warnings for the name of a variable that `function` configures, a
/// string: about its form and, for the first private one, that it is
/// private. A name that no variable can have is an error.
pub fn checkConfigurationKey(vm: *VM, comptime function: []const u8, key_v: Value, warned_private: *bool) BuiltinError!void {
    var ctx = vm_dispatch.builtinContext(vm);
    const saved_site = deprecation_mod.builtin_call_site;
    deprecation_mod.builtin_call_site = vm_dispatch.builtinCallSiteOf(vm);
    defer deprecation_mod.builtin_call_site = saved_site;
    try warnEscapedName(&ctx, function, .configuration_key, key_v);
    const name = ctx.intern_pool.get(key_v.stringIntern());
    if (!try meta_escape.isCanonical(ctx.allocator, name, false)) {
        const msg = try std.fmt.allocPrint(ctx.allocator, "${s} was not declared with !default in the @used module.", .{name});
        defer ctx.allocator.free(msg);
        error_format.setContextMessage(msg);
        return error.SassError;
    }
    if (warned_private.* or (name[0] != '-' and name[0] != '_')) return;
    warned_private.* = true;
    if (!deprecation_mod.mayReport(&vm.deprecation_opts, .with_private)) return;
    const msg = try std.fmt.allocPrint(ctx.allocator, "Configuring private variables (such as ${s}) is deprecated.\nThis will be an error in Dart Sass 2.0.0.", .{name});
    defer ctx.allocator.free(msg);
    try deprecation_mod.emitDeprecation(&vm.deprecation_opts, .with_private, msg, "", 0, 0);
}

/// The module the `$module` argument of `function` names.
fn findModuleArg(ctx: *BuiltinContext, comptime function: []const u8, module_v: ?Value) BuiltinError!ModuleId {
    if (module_v) |v| try warnEscapedName(ctx, function, .module, v);
    return findModule(ctx, module_v);
}

/// The module that is the one argument of a function, or that
/// meta.get-mixin() looks in.
fn findOnlyModuleArg(ctx: *BuiltinContext, module_v: ?Value) BuiltinError!ModuleId {
    if (module_v) |v| try warnEscapedName(ctx, "meta.get-module", .name, v);
    return findModule(ctx, module_v);
}

fn findModule(ctx: *BuiltinContext, module_name_v: ?Value) BuiltinError!ModuleId {
    if (module_name_v == null or module_name_v.?.kind() == .nil) return .current;
    if (module_name_v.?.kind() == .module) return moduleRefTarget(ctx, module_name_v.?);
    if (module_name_v.?.kind() != .string) return reportModuleArgumentMismatch(ctx, module_name_v.?);
    const name = ctx.intern_pool.get(module_name_v.?.stringIntern());
    const vm = getVM(ctx);
    const mod = &vm.program.modules[vm.current_module];
    if (findUseBinding(&mod.use_map, name)) |binding| {
        return switch (binding) {
            .builtin_module => |bname| .{ .builtin = bname },
            .user_module => |id| .{ .user = id },
        };
    }
    // Named in the official CLI's words, for the caller that fails on it.
    var buf: [256]u8 = undefined;
    if (std.fmt.bufPrint(&buf, "There is no module with namespace \"{s}\".", .{name})) |msg| {
        error_format.setContextMessage(msg);
    } else |_| {}
    return .not_found;
}

fn builtinModuleVariableExists(module_name: []const u8, variable_name: []const u8) bool {
    if (!shared.identifierEq(module_name, "math")) return false;
    return shared.identifierEq(variable_name, "e") or
        shared.identifierEq(variable_name, "pi") or
        shared.identifierEq(variable_name, "epsilon") or
        shared.identifierEq(variable_name, "max-safe-integer") or
        shared.identifierEq(variable_name, "min-safe-integer") or
        shared.identifierEq(variable_name, "max-number") or
        shared.identifierEq(variable_name, "min-number");
}

const ForwardedMetaCallable = struct {
    target: Value,
    args: []Value,
    arg_names: []InternId,

    fn deinit(self: @This(), alloc: std.mem.Allocator) void {
        alloc.free(self.args);
        alloc.free(self.arg_names);
    }
};

fn splitMetaCallableArgs(
    ctx: *BuiltinContext,
    args: []const Value,
    arg_names: []const InternId,
    control_name: []const u8,
) BuiltinError!ForwardedMetaCallable {
    const control_idx = meta_helpers.findMetaControlArgOffset(ctx.intern_pool, arg_names, args.len, control_name) orelse return error.BuiltinArity;
    const forwarded_len = args.len - 1;
    const forwarded_args = try ctx.allocator.alloc(Value, forwarded_len);
    errdefer ctx.allocator.free(forwarded_args);
    const forwarded_names = try ctx.allocator.alloc(InternId, forwarded_len);
    errdefer ctx.allocator.free(forwarded_names);

    var out_i: usize = 0;
    for (args, 0..) |arg, i| {
        if (i == control_idx) continue;
        forwarded_args[out_i] = arg;
        forwarded_names[out_i] = if (i < arg_names.len) arg_names[i] else .none;
        out_i += 1;
    }
    return .{
        .target = args[control_idx],
        .args = forwarded_args,
        .arg_names = forwarded_names,
    };
}

fn invokeMetaCallable(
    ctx: *BuiltinContext,
    expect_mixin: bool,
    target: Value,
    args: []const Value,
    arg_names: []const InternId,
) BuiltinError!Value {
    const vm = getVM(ctx);
    const call_target = try callableWithPreboundFlag(ctx, target);
    vm.validateMetaCallTarget(call_target, expect_mixin) catch |err| return switch (err) {
        error.BuiltinType => error.BuiltinType,
        else => error.SassError,
    };
    return vm.invokeCallableFromBuiltinSync(expect_mixin, call_target, args, arg_names) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BuiltinArity => error.BuiltinArity,
        error.BuiltinType => error.BuiltinType,
        error.BuiltinUnsupported => error.BuiltinUnsupported,
        error.SassError => error.SassError,
        else => blk: {
            std.log.debug("zsass meta callable trampoline failure err={}", .{err});
            break :blk error.SassError;
        },
    };
}

fn meta_call(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    var forwarded = try splitMetaCallableArgs(ctx, args, arg_names, "function");
    defer forwarded.deinit(ctx.allocator);
    return invokeMetaCallable(ctx, false, forwarded.target, forwarded.args, forwarded.arg_names);
}

fn meta_apply(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    var forwarded = try splitMetaCallableArgs(ctx, args, arg_names, "mixin");
    defer forwarded.deinit(ctx.allocator);
    return invokeMetaCallable(ctx, true, forwarded.target, forwarded.args, forwarded.arg_names);
}

fn meta_type_of(ctx: *BuiltinContext, args: []const Value, _: []const InternId) BuiltinError!Value {
    try expectArity(args, 1);
    const value = args[0];
    const tag: []const u8 = blk: {
        if (value.kind() == .nil) break :blk "null";
        if (value.kind() == .boolean) break :blk "bool";
        if (value.isNumber()) break :blk "number";
        if (value.isString()) break :blk (try calcTypeTagForString(ctx, value)) orelse "string";
        if (value.kind() == .color) break :blk "color";
        if (value.kind() == .list) {
            if (value.listIsMap(ctx.list_meta_pool.items)) break :blk "map";
            const vm = getVM(ctx);
            if (vm.arglist_keyword_lists.contains(value.listHandle())) break :blk "arglist";
            break :blk "list";
        }
        if (value.kind() == .calc_fragment) break :blk "calculation";
        if (value.kind() == .callable) break :blk if (value.callableIsMixin(ctx.callable_payload_pool)) "mixin" else "function";
        if (value.kind() == .module) break :blk "module";
        break :blk "unknown";
    };
    const id = try internString(ctx, tag);
    return Value.string(id, false);
}

fn inspectStringValue(ctx: *BuiltinContext, value: Value) BuiltinError![]const u8 {
    std.debug.assert(value.kind() == .string);
    const stored = ctx.intern_pool.get(value.stringIntern());
    const raw = if (std.mem.startsWith(u8, stored, color_preserve_slash_marker)) stored[color_preserve_slash_marker.len..] else stored;
    if (!value.stringQuoted(ctx.string_flags_pool.items)) return ctx.allocator.dupe(u8, raw) catch error.OutOfMemory;
    const quote_char = preferredQuoteChar(raw);
    var acc: std.ArrayListUnmanaged(u8) = .empty;
    defer acc.deinit(ctx.allocator);
    try acc.ensureTotalCapacity(ctx.allocator, raw.len + 2);
    try acc.append(ctx.allocator, quote_char);
    if (std.unicode.Utf8View.init(raw)) |view| {
        var it = view.iterator();
        while (it.nextCodepointSlice()) |cp_slice| {
            if (cp_slice.len == 1 and (cp_slice[0] == '\\' or cp_slice[0] == quote_char)) {
                try acc.append(ctx.allocator, '\\');
                try acc.append(ctx.allocator, cp_slice[0]);
                continue;
            }
            const cp = std.unicode.utf8Decode(cp_slice) catch {
                try acc.appendSlice(ctx.allocator, cp_slice);
                continue;
            };
            // Control characters other than a tab are escaped as CSS output
            // escapes them.
            if (css_utils.isPrivateUseCodePoint(cp) or (cp < 0x20 and cp != '\t') or cp == 0x7f) {
                var buf: [16]u8 = undefined;
                const escaped = std.fmt.bufPrint(&buf, "\\{x}", .{cp}) catch |err| {
                    std.debug.panic("meta.inspectStringValue formatting failed: {s}", .{@errorName(err)});
                };
                try acc.appendSlice(ctx.allocator, escaped);
                if (it.i < raw.len and (std.ascii.isHex(raw[it.i]) or raw[it.i] == ' ' or raw[it.i] == '\t')) {
                    try acc.append(ctx.allocator, ' ');
                }
                continue;
            }
            try acc.appendSlice(ctx.allocator, cp_slice);
        }
    } else |_| {
        for (raw) |c| {
            switch (c) {
                '\\' => {
                    try acc.append(ctx.allocator, '\\');
                    try acc.append(ctx.allocator, c);
                },
                else => {
                    if (c == quote_char) {
                        try acc.append(ctx.allocator, '\\');
                        try acc.append(ctx.allocator, c);
                    } else {
                        try acc.append(ctx.allocator, c);
                    }
                },
            }
        }
    }
    try acc.append(ctx.allocator, quote_char);
    return acc.toOwnedSlice(ctx.allocator) catch error.OutOfMemory;
}

fn preferredQuoteChar(raw: []const u8) u8 {
    var single_count: usize = 0;
    var double_count: usize = 0;
    for (raw) |c| {
        if (c == '\'') single_count += 1;
        if (c == '"') double_count += 1;
    }
    if (single_count < double_count) return '\'';
    return '"';
}

fn channelToByte(raw: f64) ?u8 {
    if (!std.math.isFinite(raw)) return null;
    const scaled = raw * 255.0;
    if (scaled < -1e-8 or scaled > 255.0 + 1e-8) return null;
    const rounded = @round(scaled);
    if (@abs(scaled - rounded) > 1e-8) return null;
    const clamped = std.math.clamp(rounded, 0.0, 255.0);
    return @intFromFloat(clamped);
}

fn encodeHexNibble(n: u8, uppercase: bool) u8 {
    std.debug.assert(n < 16);
    if (n < 10) return '0' + n;
    const base: u8 = if (uppercase) 'A' else 'a';
    return base + (n - 10);
}

fn formatHexColor(
    alloc: std.mem.Allocator,
    r: u8,
    g: u8,
    b: u8,
    short_form: bool,
    uppercase: bool,
) BuiltinError![]const u8 {
    var out: []u8 = if (short_form) try alloc.alloc(u8, 4) else try alloc.alloc(u8, 7);
    out[0] = '#';
    if (short_form) {
        out[1] = encodeHexNibble(r >> 4, uppercase);
        out[2] = encodeHexNibble(g >> 4, uppercase);
        out[3] = encodeHexNibble(b >> 4, uppercase);
        return out;
    }
    out[1] = encodeHexNibble(r >> 4, uppercase);
    out[2] = encodeHexNibble(r & 0x0f, uppercase);
    out[3] = encodeHexNibble(g >> 4, uppercase);
    out[4] = encodeHexNibble(g & 0x0f, uppercase);
    out[5] = encodeHexNibble(b >> 4, uppercase);
    out[6] = encodeHexNibble(b & 0x0f, uppercase);
    return out;
}

fn maybeExpandShortHexInspectAuto(alloc: std.mem.Allocator, text: []const u8) BuiltinError!?[]const u8 {
    if (text.len != 4 or text[0] != '#') return null;
    if (!std.ascii.isHex(text[1]) or !std.ascii.isHex(text[2]) or !std.ascii.isHex(text[3])) return null;
    var out = try alloc.alloc(u8, 7);
    out[0] = '#';
    out[1] = text[1];
    out[2] = text[1];
    out[3] = text[2];
    out[4] = text[2];
    out[5] = text[3];
    out[6] = text[3];
    return out;
}

fn inspectColorValue(ctx: *BuiltinContext, value: Value) BuiltinError![]const u8 {
    std.debug.assert(value.kind() == .color);
    if (value.colorHandle() >= ctx.color_pool.items.len) return error.BuiltinType;
    const entry = ctx.color_pool.items[value.colorHandle()];

    if (entry.space == .srgb and entry.legacy and entry.missing == 0) {
        const rb = channelToByte(entry.channels[0]);
        const gb = channelToByte(entry.channels[1]);
        const bb = channelToByte(entry.channels[2]);
        const alpha = entry.channels[3];
        if (rb != null and gb != null and bb != null and std.math.isFinite(alpha) and @abs(alpha - 1.0) <= 1e-12) {
            switch (entry.inspect_repr) {
                .literal_short_hex => {
                    return formatHexColor(ctx.allocator, rb.?, gb.?, bb.?, true, entry.inspect_uppercase_hex);
                },
                .literal_long_hex => {
                    return formatHexColor(ctx.allocator, rb.?, gb.?, bb.?, false, entry.inspect_uppercase_hex);
                },
                .legacy_rgb_function => {},
                .auto => {},
            }
        }
    }

    var css: []const u8 = try color_format.formatColorInspect(ctx.allocator, entry);
    errdefer ctx.allocator.free(css);
    if (entry.inspect_repr == .auto) {
        if (try maybeExpandShortHexInspectAuto(ctx.allocator, css)) |expanded| {
            ctx.allocator.free(css);
            css = expanded;
        }
    }
    return css;
}

fn inspectWrittenDivision(ctx: *BuiltinContext, value: Value) bool {
    if (value.kind() != .list or !value.listSlash(ctx.list_meta_pool.items)) return false;
    // A slash list list.slash() made is kept; one a division wrote is not.
    const preserved = ctx.slash_list_preserve orelse return false;
    return !preserved.contains(value.listHandle());
}

fn valueToInspectCssString(ctx: *BuiltinContext, value: Value) BuiltinError![]const u8 {
    try stack_guard.check();
    if (value.isString()) {
        return inspectStringValue(ctx, value);
    }
    if (value.kind() == .color) {
        return inspectColorValue(ctx, value);
    }
    if (value.kind() == .module) {
        return ctx.allocator.dupe(u8, value_mod.moduleRefDisplay(ctx.intern_pool.get(value.moduleRefKey()))) catch error.OutOfMemory;
    }
    if (value.kind() == .callable) {
        const name = ctx.intern_pool.get(value.callableNameIntern(ctx.callable_payload_pool));
        const display = if (value.callableIsMixin(ctx.callable_payload_pool)) "get-mixin" else "get-function";
        if (value.callableIsCss(ctx.callable_payload_pool)) {
            return ctx.allocator.print("{s}(\"{s}\")", .{ display, name }) catch error.OutOfMemory;
        }
        // A module member is stored as `namespace.name`; only the member
        // name is shown, written as a quoted string.
        const member = if (!value.callableIsBuiltin(ctx.callable_payload_pool))
            if (value_mod.callableNamespaceDot(name)) |dot| name[dot + 1 ..] else name
        else
            name;
        var quoted: std.ArrayListUnmanaged(u8) = .empty;
        defer quoted.deinit(ctx.allocator);
        for (member) |ch| {
            if (ch == '"' or ch == '\\') try quoted.append(ctx.allocator, '\\');
            try quoted.append(ctx.allocator, ch);
        }
        return ctx.allocator.print("{s}(\"{s}\")", .{ display, quoted.items }) catch error.OutOfMemory;
    }
    if (value.kind() == .list) {
        const view = value_mod.inspectLogicalListView(ctx.list_pool.items, value) orelse unreachable;
        const items = view.items;
        var acc: std.ArrayListUnmanaged(u8) = .empty;
        defer acc.deinit(ctx.allocator);

        if (items.len == 0 and !view.is_map) {
            if (view.bracketed) {
                return ctx.allocator.dupe(u8, "[]") catch error.OutOfMemory;
            }
            return ctx.allocator.dupe(u8, "()") catch error.OutOfMemory;
        }

        // map rendering: map values with listIsMap bit are output in `(k: v, k: v)` format
        if (view.is_map and items.len % 2 == 0) {
            try acc.append(ctx.allocator, '(');
            var i: usize = 0;
            var wrote_any = false;
            while (i + 1 < items.len) : (i += 2) {
                if (wrote_any) try acc.appendSlice(ctx.allocator, ", ");
                const key_raw = items[i];
                const key = try valueToInspectCssString(ctx, key_raw);
                defer ctx.allocator.free(key);
                const val_raw = items[i + 1];
                const val_s = try valueToInspectCssString(ctx, val_raw);
                defer ctx.allocator.free(val_s);
                const wrap_key_in_map = value_mod.inspectMapListNeedsParens(ctx.list_pool.items, key_raw, .key);
                if (wrap_key_in_map) try acc.append(ctx.allocator, '(');
                try acc.appendSlice(ctx.allocator, key);
                if (wrap_key_in_map) try acc.append(ctx.allocator, ')');
                try acc.appendSlice(ctx.allocator, ": ");
                const wrap_list_in_map = value_mod.inspectMapListNeedsParens(ctx.list_pool.items, val_raw, .value);
                if (wrap_list_in_map) try acc.append(ctx.allocator, '(');
                try acc.appendSlice(ctx.allocator, val_s);
                if (wrap_list_in_map) try acc.append(ctx.allocator, ')');
                wrote_any = true;
            }
            try acc.append(ctx.allocator, ')');
            return acc.toOwnedSlice(ctx.allocator) catch error.OutOfMemory;
        }

        if (items.len == 0) {
            if (view.bracketed) {
                try acc.appendSlice(ctx.allocator, "[]");
            } else {
                try acc.appendSlice(ctx.allocator, "()");
            }
            return acc.toOwnedSlice(ctx.allocator) catch error.OutOfMemory;
        }

        if (items.len == 1 and (view.separator == .comma or view.separator == .slash)) {
            const inner = try valueToInspectCssString(ctx, items[0]);
            defer ctx.allocator.free(inner);
            if (view.bracketed) {
                try acc.append(ctx.allocator, '[');
                try acc.appendSlice(ctx.allocator, inner);
                try acc.appendSlice(ctx.allocator, if (view.separator == .comma) ",]" else " /]");
            } else {
                try acc.append(ctx.allocator, '(');
                try acc.appendSlice(ctx.allocator, inner);
                try acc.appendSlice(ctx.allocator, if (view.separator == .comma) ",)" else "/)");
            }
            return acc.toOwnedSlice(ctx.allocator) catch error.OutOfMemory;
        }

        if (view.bracketed) try acc.append(ctx.allocator, '[');

        // A division written with a slash is inspected as it was written.
        const sep = if (inspectWrittenDivision(ctx, value)) "/" else value_mod.listSeparatorCssFrom(view.separator);
        try acc.ensureUnusedCapacity(ctx.allocator, items.len * (sep.len + 2) + 1);
        for (items, 0..) |item, i| {
            if (i > 0) try acc.appendSlice(ctx.allocator, sep);
            const part = try valueToInspectCssString(ctx, item);
            defer ctx.allocator.free(part);
            const needs_parens = !inspectWrittenDivision(ctx, item) and
                value_mod.inspectNestedListNeedsParens(ctx.list_pool.items, item, view.separator);
            if (needs_parens) try acc.append(ctx.allocator, '(');
            try acc.appendSlice(ctx.allocator, part);
            if (needs_parens) try acc.append(ctx.allocator, ')');
        }
        if (view.bracketed) try acc.append(ctx.allocator, ']');
        return acc.toOwnedSlice(ctx.allocator) catch error.OutOfMemory;
    }
    if (value.kind() == .nil) {
        return ctx.allocator.dupe(u8, "null") catch error.OutOfMemory;
    }
    if (value.kind() == .number) {
        const unit_id = value.unitId(ctx.number_pool);
        if (unit_id != .none) {
            if (value_format.formatCompoundUnitNumber(ctx.allocator, value.asF64(ctx.number_pool), ctx.intern_pool.get(unit_id)) catch return error.OutOfMemory) |text| return text;
        }
    }
    return shared.valueToCssString(ctx, value);
}

fn meta_inspect(ctx: *BuiltinContext, args: []const Value, _: []const InternId) BuiltinError!Value {
    try expectArity(args, 1);
    // inspect() writes a number in full, as a message does.
    const message_numbers = value_format.MessageNumbers.begin();
    defer message_numbers.end();
    const s = try valueToInspectCssString(ctx, args[0]);
    defer ctx.allocator.free(s);
    const plain = try calc_utils.textWithoutCalculationMarks(ctx.allocator, s);
    defer if (plain.ptr != s.ptr) ctx.allocator.free(plain);
    const id = try internString(ctx, plain);
    return Value.stringWithFlags(id, false, true).withPreserveLiteralText();
}

fn meta_feature_exists(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"feature"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const feature_v = b[0] orelse return error.BuiltinArity;
    // It warns once its argument is bound, whatever the argument is.
    if (ctx.deprecation_opts) |opts| {
        try deprecation_mod.emitDeprecation(opts, .feature_exists, "The feature-exists() function is deprecated.\n\nMore info: https://sass-lang.com/d/feature-exists", "", 0, 0);
    }
    if (feature_v.kind() != .string) return reportArgumentTypeMismatch(ctx, "feature", feature_v, "string");
    const feature = ctx.intern_pool.get(feature_v.stringIntern());
    // feature-exists() does not equate dash/underscore (dash-sensitive).
    const exists = std.mem.eql(u8, feature, "global-variable-shadowing") or
        std.mem.eql(u8, feature, "extend-selector-pseudoclass") or
        std.mem.eql(u8, feature, "units-level-3") or
        std.mem.eql(u8, feature, "at-error") or
        std.mem.eql(u8, feature, "custom-property");
    return if (exists) Value.true_v else Value.false_v;
}

fn meta_accepts_content(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"mixin"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const mixinv = b[0] orelse return error.BuiltinArity;
    if (mixinv.kind() != .callable or !mixinv.callableIsMixin(ctx.callable_payload_pool)) return reportArgumentTypeMismatch(ctx, "mixin", mixinv, "mixin reference");
    return if (vm_dispatch.mixinTakesContent(getVM(ctx), mixinv)) Value.true_v else Value.false_v;
}

/// A member two `@use ... as *` modules both provide.
fn reportAmbiguousGlobal(comptime kind: []const u8) BuiltinError {
    error_format.setContextMessage("This " ++ kind ++ " is available from multiple global modules.");
    return error.SassError;
}

fn meta_content_exists(ctx: *BuiltinContext, args: []const Value, _: []const InternId) BuiltinError!Value {
    try expectArity(args, 0);
    const vm = getVM(ctx);
    const outside_mixin = switch (vm.current_chunk) {
        .mixin => vm.frame_stack.items.len == 0 or vm.frame_stack.items[vm.frame_stack.items.len - 1].evaluating_defaults,
        else => true,
    };
    if (outside_mixin) {
        error_format.setContextMessage("content-exists() may only be called within a mixin.");
        return error.SassError;
    }
    const fr = vm.frame_stack.items[vm.frame_stack.items.len - 1];
    const exists = fr.content_chunk_id != std.math.maxInt(u32);
    return if (exists) Value.true_v else Value.false_v;
}

fn meta_keywords(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"args"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const arg_list = b[0] orelse return error.BuiltinArity;
    if (arg_list.kind() != .list) return reportArgumentTypeMismatch(ctx, "args", arg_list, "argument list");

    const vm = getVM(ctx);
    const kw_handle = vm.arglist_keyword_lists.get(arg_list.listHandle()) orelse return error.BuiltinType;
    if (kw_handle >= ctx.list_pool.items.len) return error.BuiltinType;
    return Value.listWithMeta(kw_handle, .comma, false, true);
}

const CalcText = struct {
    text: []const u8,
    owned: ?[]u8 = null,

    fn deinit(self: @This(), alloc: std.mem.Allocator) void {
        if (self.owned) |buf| alloc.free(buf);
    }
};

fn calcValueText(ctx: *BuiltinContext, value: Value) BuiltinError!CalcText {
    if (value.isString()) {
        // A string that reads like a calculation is still a string.
        if (value.stringQuoted(ctx.string_flags_pool.items) or !value.stringIsCalculation()) return error.BuiltinType;
        const marked = ctx.intern_pool.get(value.stringIntern());
        const plain = try calc_utils.textWithoutCalculationMarks(ctx.allocator, marked);
        if (plain.ptr == marked.ptr) return .{ .text = marked };
        return .{ .text = plain, .owned = @constCast(plain) };
    }
    if (value.kind() == .calc_fragment or value.kind() == .interp_fragment) {
        const rendered = try shared.valueToCssString(ctx, value);
        return .{ .text = rendered, .owned = @constCast(rendered) };
    }
    return error.BuiltinType;
}

fn meta_calc_name(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"calc"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const calc_v = b[0] orelse return error.BuiltinArity;
    const raw = calcValueText(ctx, calc_v) catch |err| switch (err) {
        error.BuiltinType => return reportArgumentTypeMismatch(ctx, "calc", calc_v, "calculation"),
        else => return err,
    };
    defer raw.deinit(ctx.allocator);
    const parsed = parseCalculationCall(raw.text, true) orelse return reportArgumentTypeMismatch(ctx, "calc", calc_v, "calculation");
    const name_id = try internString(ctx, parsed.name);
    return Value.string(name_id, true);
}

fn meta_calc_args(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"calc"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const calc_v = b[0] orelse return error.BuiltinArity;
    const raw = calcValueText(ctx, calc_v) catch |err| switch (err) {
        error.BuiltinType => return reportArgumentTypeMismatch(ctx, "calc", calc_v, "calculation"),
        else => return err,
    };
    defer raw.deinit(ctx.allocator);
    const parsed = parseCalculationCall(raw.text, true) orelse return reportArgumentTypeMismatch(ctx, "calc", calc_v, "calculation");

    var arg_texts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer arg_texts.deinit(ctx.allocator);
    try splitCalculationArgs(ctx.allocator, parsed.args_text, &arg_texts);

    var values: std.ArrayListUnmanaged(Value) = .empty;
    defer values.deinit(ctx.allocator);
    try values.ensureTotalCapacity(ctx.allocator, arg_texts.items.len);

    const simplify_numbers = !shared.identifierEq(parsed.name, "calc");
    for (arg_texts.items) |arg_text| {
        try values.append(ctx.allocator, try calcArgToValue(ctx, arg_text, simplify_numbers));
    }

    return pushCommaList(ctx, values.items);
}

fn meta_variable_exists(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"name"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const name_v = b[0] orelse return error.BuiltinArity;
    if (name_v.kind() != .string) return reportArgumentTypeMismatch(ctx, "name", name_v, "string");
    try warnEscapedName(ctx, "meta.variable-exists", .name, name_v);
    const name = ctx.intern_pool.get(name_v.stringIntern());
    const vm = getVM(ctx);

    if (vm.currentBuiltinLocalSlotHint()) |slot| {
        if (vm.isCurrentFrameSlotDeclared(slot)) return Value.true_v;
    }

    const mod = &vm.program.modules[vm.current_module];
    const local_exists = moduleDeclaredVarExists(vm, vm.current_module, name);
    if (voidMapContainsIdentifier(&mod.ambiguous_star_vars, name) and !local_exists) {
        return reportAmbiguousGlobal("variable");
    }
    if (local_exists) return Value.true_v;
    if (lookupIdentifierVarTarget(&mod.star_vars, name)) |target| {
        if (vm.isModuleGlobalDeclared(target.value.module_id, target.value.slot)) {
            return Value.true_v;
        }
    }
    // A `sass:math` variable `@use`d `as *`.
    var bit = mod.star_builtin_vars.iterator();
    while (bit.next()) |entry| {
        if (@import("../builtin/mod.zig").identifierEqSassCase(name, entry.key_ptr.*)) return Value.true_v;
    }
    return Value.false_v;
}

fn meta_global_variable_exists(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{ "name", "module" };
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const name_v = b[0] orelse return error.SassError;
    if (name_v.kind() != .string) return reportArgumentTypeMismatch(ctx, "name", name_v, "string");
    try warnEscapedName(ctx, "meta.global-variable-exists", .name, name_v);
    const name = ctx.intern_pool.get(name_v.stringIntern());

    const vm = getVM(ctx);
    const current_mod = &vm.program.modules[vm.current_module];

    const has_module_arg = if (b[1]) |module_v|
        module_v.kind() != .nil
    else
        false;
    if (has_module_arg) {
        const module_info = try findModuleArg(ctx, "meta.global-variable-exists", b[1]);
        switch (module_info) {
            .current => {
                return if (moduleDeclaredVarExists(vm, vm.current_module, name)) Value.true_v else Value.false_v;
            },
            .user => |mid| {
                if (mid < vm.program.modules.len and lookupIdentifierId(&vm.program.modules[mid].exported_builtin_vars, name) != null) return Value.true_v;
                return if (moduleDeclaredVarExists(vm, mid, name)) Value.true_v else Value.false_v;
            },
            .builtin => |module_name| {
                return if (builtinModuleVariableExists(module_name, name)) Value.true_v else Value.false_v;
            },
            .not_found => return error.SassError,
        }
    }

    const local_exists = moduleDeclaredVarExists(vm, vm.current_module, name);
    if (voidMapContainsIdentifier(&current_mod.ambiguous_star_vars, name) and !local_exists) return reportAmbiguousGlobal("variable");
    if (local_exists) return Value.true_v;
    if (lookupIdentifierId(&current_mod.star_builtin_vars, name) != null) return Value.true_v;
    if (lookupIdentifierVarTarget(&current_mod.star_vars, name)) |target| {
        if (vm.isModuleGlobalDeclared(target.value.module_id, target.value.slot)) {
            return Value.true_v;
        }
    }
    return Value.false_v;
}

fn resolveCurrentFunctionCallable(ctx: *BuiltinContext, name: []const u8) BuiltinError!?Value {
    const vm = getVM(ctx);
    const mod = &vm.program.modules[vm.current_module];
    const builtin_mod = @import("../builtin/mod.zig");

    if (try vm_dispatch.declaredCallable(vm, .function, name)) |callable| {
        const shown = if (lookupIdentifierId(&mod.function_names, name)) |entry| entry.key else name;
        return try makeUserFunctionCallable(ctx, callable.callableModuleId(&vm.callable_payload_pool), callable.callableHandle(&vm.callable_payload_pool), shown);
    }
    if (voidMapContainsIdentifier(&mod.ambiguous_star_functions, name)) {
        return reportAmbiguousGlobal("function");
    }
    if (lookupIdentifierCallable(&mod.star_functions, name)) |entry| {
        return try makeUserFunctionCallable(ctx, entry.value.module_id, entry.value.id, entry.key);
    }
    if (lookupIdentifierId(&mod.star_builtin_fns, name)) |entry| {
        return try makeBuiltinFunctionCallable(ctx, entry.value, entry.key, false);
    }
    if (builtin_mod.resolveGlobalFunctionReference(name)) |builtin_id| {
        // As a function value, the global min()/max() are the Sass
        // functions, not the CSS ones a plain call can stay as.
        const id = builtin_mod.sassFunctionForCssMathGlobal(builtin_id);
        return try makeGlobalFunctionCallable(ctx, id, name);
    }
    return null;
}

fn resolveSpecificFunctionCallable(ctx: *BuiltinContext, module_info: ModuleId, module_name: ?[]const u8, name: []const u8) BuiltinError!?Value {
    const vm = getVM(ctx);
    switch (module_info) {
        .current => return resolveCurrentFunctionCallable(ctx, name),
        .user => |mid| {
            if (mid >= vm.program.modules.len) return null;
            const mod = &vm.program.modules[mid];
            if (voidMapContainsIdentifier(&mod.ambiguous_export_functions, name)) {
                return error.SassError;
            }
            if (lookupIdentifierCallable(&mod.exported_functions, name)) |entry| {
                if (module_name) |label| {
                    return try makeUserFunctionCallableQualified(ctx, label, entry.value.module_id, entry.value.id, entry.key);
                }
                return try makeUserFunctionCallable(ctx, entry.value.module_id, entry.value.id, entry.key);
            }
            if (lookupIdentifierId(&mod.exported_builtin_fns, name)) |entry| {
                // Named as the member it is, not as it is forwarded.
                const member_name = if (@import("../builtin/mod.zig").forwardedMember(entry.value, entry.key)) |m| m.name else entry.key;
                return try makeBuiltinFunctionCallable(ctx, entry.value, member_name, false);
            }
            return null;
        },
        .builtin => |bname| {
            if (try builtinFunctionIdCompat(ctx, bname, name)) |builtin_id| {
                return try makeBuiltinFunctionCallable(ctx, builtin_id, name, false);
            }
            return null;
        },
        .not_found => return error.SassError,
    }
}

fn mixinAcceptsContent(vm: *VM, module_id: u32, mixin_id: u32) bool {
    if (module_id >= vm.program.modules.len) return false;
    const mod = &vm.program.modules[module_id];
    if (mixin_id >= mod.mixins.len) return false;
    return mod.mixins[mixin_id].has_content;
}

fn resolveCurrentMixinCallable(ctx: *BuiltinContext, name: []const u8) BuiltinError!?Value {
    const vm = getVM(ctx);
    const mod = &vm.program.modules[vm.current_module];
    if (try vm_dispatch.declaredCallable(vm, .mixin, name)) |callable| {
        const module_id = callable.callableModuleId(&vm.callable_payload_pool);
        const id = callable.callableHandle(&vm.callable_payload_pool);
        const shown = if (lookupIdentifierId(&mod.mixin_names, name)) |entry| entry.key else name;
        return try makeUserMixinCallable(ctx, module_id, id, shown, mixinAcceptsContent(vm, module_id, id));
    }
    if (voidMapContainsIdentifier(&mod.ambiguous_star_mixins, name)) {
        return reportAmbiguousGlobal("mixin");
    }
    if (lookupIdentifierCallable(&mod.star_mixins, name)) |entry| {
        return try makeUserMixinCallable(ctx, entry.value.module_id, entry.value.id, entry.key, mixinAcceptsContent(vm, entry.value.module_id, entry.value.id));
    }
    return null;
}

fn resolveSpecificMixinCallable(ctx: *BuiltinContext, module_info: ModuleId, module_name: ?[]const u8, name: []const u8) BuiltinError!?Value {
    const vm = getVM(ctx);
    const builtin_mod = @import("../builtin/mod.zig");
    switch (module_info) {
        .current => return resolveCurrentMixinCallable(ctx, name),
        .user => |mid| {
            if (mid >= vm.program.modules.len) return null;
            const mod = &vm.program.modules[mid];
            if (voidMapContainsIdentifier(&mod.ambiguous_export_mixins, name)) {
                return error.SassError;
            }
            if (lookupIdentifierCallable(&mod.exported_mixins, name)) |entry| {
                if (module_name) |label| {
                    return try makeUserMixinCallableQualified(ctx, label, entry.value.module_id, entry.value.id, entry.key, mixinAcceptsContent(vm, entry.value.module_id, entry.value.id));
                }
                return try makeUserMixinCallable(ctx, entry.value.module_id, entry.value.id, entry.key, mixinAcceptsContent(vm, entry.value.module_id, entry.value.id));
            }
            return null;
        },
        .builtin => |bname| {
            if (builtin_mod.resolveMixin(bname, name)) |builtin_id| {
                const display_name = if (builtin_id == builtin_mod.meta_apply_mixin_id)
                    "apply"
                else if (builtin_id == builtin_mod.meta_css_mixin_id)
                    "css"
                else
                    "load-css";
                return try makeBuiltinMixinCallable(ctx, builtin_id, display_name, builtin_id == builtin_mod.meta_apply_mixin_id);
            }
            return null;
        },
        .not_found => return error.SassError,
    }
}

fn meta_get_function(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{ "name", "css", "module" };
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const name_v = b[0] orelse return error.BuiltinArity;
    if (name_v.kind() != .string) return reportArgumentTypeMismatch(ctx, "name", name_v, "string");
    const name = ctx.intern_pool.get(name_v.stringIntern());

    // Any value but `false` and `null` is true.
    const css_mode = if (b[1]) |css_v| css_v.kind() != .nil and !(css_v.kind() == .boolean and css_v.p64Of() == 0) else false;
    const has_module_arg = b[2] != null and b[2].?.kind() != .nil;

    const module_info = try findModuleArg(ctx, "meta.get-function", b[2]);
    if (module_info == .not_found) return error.SassError;
    try warnEscapedName(ctx, "meta.get-function", .name, name_v);
    if (css_mode and has_module_arg) {
        error_format.setContextMessage("$css and $module may not both be passed at once.");
        return error.SassError;
    }
    const module_name = if (b[2]) |module_v|
        if (module_v.kind() == .string) ctx.intern_pool.get(module_v.stringIntern()) else null
    else
        null;
    if (css_mode) return makeCssFunctionCallable(ctx, name);
    return (try resolveSpecificFunctionCallable(ctx, module_info, module_name, name)) orelse reportCallableNotFound(ctx, "Function", name_v);
}

fn meta_get_mixin(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{ "name", "module" };
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const name_v = b[0] orelse return error.BuiltinArity;
    if (name_v.kind() != .string) return reportArgumentTypeMismatch(ctx, "name", name_v, "string");
    try warnEscapedName(ctx, "meta.get-mixin", .name, name_v);
    const name = ctx.intern_pool.get(name_v.stringIntern());

    const module_info = try findOnlyModuleArg(ctx, b[1]);
    const module_name = if (b[1]) |module_v|
        if (module_v.kind() == .string) ctx.intern_pool.get(module_v.stringIntern()) else null
    else
        null;
    return (try resolveSpecificMixinCallable(ctx, module_info, module_name, name)) orelse reportCallableNotFound(ctx, "Mixin", name_v);
}

/// 'Function not found: "nope"', as the official CLI writes it.
/// The name is written as meta.inspect() writes the string given.
fn reportCallableNotFound(ctx: *BuiltinContext, comptime kind: []const u8, name_v: Value) BuiltinError {
    if (error_format.currentContextMessage() != null) return error.SassError;
    const text = valueToInspectCssString(ctx, name_v) catch return error.SassError;
    defer ctx.allocator.free(text);
    // A long name is cut where the message buffer ends rather than lost.
    const msg = std.fmt.allocPrint(ctx.allocator, kind ++ " not found: {s}", .{text}) catch return error.SassError;
    defer ctx.allocator.free(msg);
    error_format.setContextMessage(msg);
    return error.SassError;
}

fn meta_function_exists(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{ "name", "module" };
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const name_v = b[0] orelse return error.BuiltinArity;
    if (name_v.kind() != .string) return reportArgumentTypeMismatch(ctx, "name", name_v, "string");
    try warnEscapedName(ctx, "meta.function-exists", .name, name_v);
    const name = ctx.intern_pool.get(name_v.stringIntern());
    const vm = getVM(ctx);
    const exists = switch (try findModuleArg(ctx, "meta.function-exists", b[1])) {
        .current => (try resolveCurrentFunctionCallable(ctx, name)) != null,
        .user => |mid| blk: {
            if (mid >= vm.program.modules.len) break :blk false;
            const mod = &vm.program.modules[mid];
            if (voidMapContainsIdentifier(&mod.ambiguous_export_functions, name)) return error.SassError;
            break :blk lookupIdentifierCallable(&mod.exported_functions, name) != null or
                lookupIdentifierId(&mod.exported_builtin_fns, name) != null;
        },
        .builtin => |bname| try builtinFunctionExistsCompat(ctx, bname, name),
        .not_found => return error.SassError,
    };
    return if (exists) Value.true_v else Value.false_v;
}

fn meta_mixin_exists(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{ "name", "module" };
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const name_v = b[0] orelse return error.BuiltinArity;
    if (name_v.kind() != .string) return reportArgumentTypeMismatch(ctx, "name", name_v, "string");
    try warnEscapedName(ctx, "meta.mixin-exists", .name, name_v);
    const name = ctx.intern_pool.get(name_v.stringIntern());
    const vm = getVM(ctx);
    const builtin_mod = @import("../builtin/mod.zig");

    const exists = switch (try findModuleArg(ctx, "meta.mixin-exists", b[1])) {
        .current => (try resolveCurrentMixinCallable(ctx, name)) != null,
        .user => |mid| blk: {
            if (mid >= vm.program.modules.len) break :blk false;
            const mod = &vm.program.modules[mid];
            if (voidMapContainsIdentifier(&mod.ambiguous_export_mixins, name)) return error.SassError;
            break :blk lookupIdentifierCallable(&mod.exported_mixins, name) != null;
        },
        .builtin => |bname| builtin_mod.resolveMixin(bname, name) != null,
        .not_found => return error.SassError,
    };
    return if (exists) Value.true_v else Value.false_v;
}

fn meta_module_variables(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"module"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    if (b[0]) |m| if (m.kind() == .nil) return reportModuleArgumentMismatch(ctx, m);
    const module_info = try findOnlyModuleArg(ctx, b[0] orelse return error.BuiltinArity);
    const vm = getVM(ctx);
    const builtin_mod = @import("../builtin/mod.zig");

    var pairs: std.ArrayListUnmanaged(MapPair) = .empty;
    defer pairs.deinit(ctx.allocator);
    var orders: std.ArrayListUnmanaged(u64) = .empty;
    defer orders.deinit(ctx.allocator);

    switch (module_info) {
        .current => {
            const mid = vm.current_module;
            const mod = &vm.program.modules[mid];
            const globals = vm.mod_globals_bufs[mid];
            var it = mod.global_slots.iterator();
            while (it.next()) |entry| {
                try pairs.append(ctx.allocator, .{
                    .key = Value.string(try internDisplayIdentifier(ctx, entry.key_ptr.*), true),
                    .value = if (entry.value_ptr.* < globals.len) globals[entry.value_ptr.*] else Value.nil_v,
                });
                try orders.append(ctx.allocator, memberTargetOrder(mid, entry.value_ptr.*));
            }
        },
        .user => |mid| {
            if (mid < vm.program.modules.len) {
                const mod = &vm.program.modules[mid];
                var it = mod.exported_vars.iterator();
                while (it.next()) |entry| {
                    if (voidMapContainsIdentifier(&mod.ambiguous_export_vars, entry.key_ptr.*)) continue;
                    // Listed in the place of the built-in variable it shadows.
                    if (sassNameIn(u32, &mod.exported_builtin_vars, entry.key_ptr.*) != null) continue;
                    const target = entry.value_ptr.*;
                    const value = if (target.module_id < vm.mod_globals_bufs.len) blk: {
                        const globals = vm.mod_globals_bufs[target.module_id];
                        break :blk if (target.slot < globals.len) globals[target.slot] else Value.nil_v;
                    } else Value.nil_v;
                    try pairs.append(ctx.allocator, .{
                        .key = Value.string(try internDisplayIdentifier(ctx, entry.key_ptr.*), true),
                        .value = value,
                    });
                    try orders.append(ctx.allocator, memberTargetOrder(target.module_id, target.slot));
                }
                var bit = mod.exported_builtin_vars.iterator();
                while (bit.next()) |entry| {
                    const name = builtin_mod.math_variable_names[entry.value_ptr.*];
                    // A variable of the module itself gives its value in the
                    // built-in one's place.
                    const value = if (sassNameIn(resolver.VarTarget, &mod.exported_vars, entry.key_ptr.*)) |target| blk: {
                        if (target.module_id >= vm.mod_globals_bufs.len) break :blk Value.nil_v;
                        const globals = vm.mod_globals_bufs[target.module_id];
                        break :blk if (target.slot < globals.len) globals[target.slot] else Value.nil_v;
                    } else Value.numberUnitless(resolver.resolveBuiltinModuleVariableNumber("math", name) orelse continue);
                    try pairs.append(ctx.allocator, .{
                        .key = Value.string(try internDisplayIdentifier(ctx, entry.key_ptr.*), true),
                        .value = value,
                    });
                    try orders.append(ctx.allocator, forwardedBuiltinOrder(mid, 23 + entry.value_ptr.*));
                }
            }
        },
        .builtin => |bname| {
            if (std.mem.eql(u8, bname, "math")) for (builtin_mod.math_variable_names) |n| {
                const v = resolver.resolveBuiltinModuleVariableNumber("math", n) orelse continue;
                try pairs.append(ctx.allocator, .{ .key = Value.string(try internString(ctx, n), true), .value = Value.numberUnitless(v) });
                try orders.append(ctx.allocator, builtin_mod.memberOrder("math", n));
            };
        },
        .not_found => return error.SassError,
    }

    sortMapPairsByOrder(pairs.items, orders.items);
    return pushMapPairs(ctx, pairs.items);
}

fn meta_module_functions(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"module"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    if (b[0]) |m| if (m.kind() == .nil) return reportModuleArgumentMismatch(ctx, m);
    const module_info = try findOnlyModuleArg(ctx, b[0] orelse return error.BuiltinArity);
    const module_v = b[0] orelse return error.BuiltinArity;
    const module_name: ?[]const u8 = if (module_v.kind() == .string) ctx.intern_pool.get(module_v.stringIntern()) else null;
    const vm = getVM(ctx);
    const builtin_mod = @import("../builtin/mod.zig");

    var pairs: std.ArrayListUnmanaged(MapPair) = .empty;
    defer pairs.deinit(ctx.allocator);
    var orders: std.ArrayListUnmanaged(u64) = .empty;
    defer orders.deinit(ctx.allocator);

    switch (module_info) {
        .current => {
            const mid = vm.current_module;
            const mod = &vm.program.modules[mid];
            var it = mod.exported_functions.iterator();
            while (it.next()) |entry| {
                if (voidMapContainsIdentifier(&mod.ambiguous_export_functions, entry.key_ptr.*)) continue;
                const display_id = try internDisplayIdentifier(ctx, entry.key_ptr.*);
                try pairs.append(ctx.allocator, .{
                    .key = Value.string(display_id, true),
                    .value = try makeModuleFunctionCallable(ctx, module_name, entry.value_ptr.*.module_id, entry.value_ptr.*.id, entry.key_ptr.*),
                });
                try orders.append(ctx.allocator, memberTargetOrder(entry.value_ptr.*.module_id, entry.value_ptr.*.id));
            }
            var bit = mod.exported_builtin_fns.iterator();
            while (bit.next()) |entry| {
                const member = builtin_mod.forwardedMember(entry.value_ptr.*, entry.key_ptr.*) orelse continue;
                const display_id = try internDisplayIdentifier(ctx, entry.key_ptr.*);
                try pairs.append(ctx.allocator, .{
                    .key = Value.string(display_id, true),
                    .value = try makeBuiltinFunctionCallable(ctx, entry.value_ptr.*, member.name, false),
                });
                try orders.append(ctx.allocator, forwardedBuiltinOrder(mid, member.order));
            }
        },
        .user => |mid| {
            if (mid < vm.program.modules.len) {
                const mod = &vm.program.modules[mid];
                var it = mod.exported_functions.iterator();
                while (it.next()) |entry| {
                    if (voidMapContainsIdentifier(&mod.ambiguous_export_functions, entry.key_ptr.*)) continue;
                    const display_id = try internDisplayIdentifier(ctx, entry.key_ptr.*);
                    try pairs.append(ctx.allocator, .{
                        .key = Value.string(display_id, true),
                        .value = try makeModuleFunctionCallable(ctx, module_name, entry.value_ptr.*.module_id, entry.value_ptr.*.id, entry.key_ptr.*),
                    });
                    try orders.append(ctx.allocator, memberTargetOrder(entry.value_ptr.*.module_id, entry.value_ptr.*.id));
                }
                var bit = mod.exported_builtin_fns.iterator();
                while (bit.next()) |entry| {
                    const member = builtin_mod.forwardedMember(entry.value_ptr.*, entry.key_ptr.*) orelse continue;
                    const display_id = try internDisplayIdentifier(ctx, entry.key_ptr.*);
                    try pairs.append(ctx.allocator, .{
                        .key = Value.string(display_id, true),
                        .value = try makeBuiltinFunctionCallable(ctx, entry.value_ptr.*, member.name, false),
                    });
                    try orders.append(ctx.allocator, forwardedBuiltinOrder(mid, member.order));
                }
            }
        },
        .builtin => |bname| {
            var fns: std.StringHashMapUnmanaged(u32) = .empty;
            defer fns.deinit(ctx.allocator);
            try builtin_mod.fillBuiltinFunctionNameToIdMap(ctx.allocator, bname, &fns);
            var it = fns.iterator();
            while (it.next()) |entry| {
                if (builtin_mod.memberOrder(bname, entry.key_ptr.*) >= 1000) continue;
                const display_id = try internDisplayIdentifier(ctx, entry.key_ptr.*);
                try pairs.append(ctx.allocator, .{
                    .key = Value.string(display_id, true),
                    .value = try makeBuiltinFunctionCallable(ctx, entry.value_ptr.*, entry.key_ptr.*, false),
                });
                try orders.append(ctx.allocator, builtin_mod.memberOrder(bname, entry.key_ptr.*));
            }
        },
        .not_found => return error.SassError,
    }

    sortMapPairsByOrder(pairs.items, orders.items);
    return pushMapPairs(ctx, pairs.items);
}

fn meta_module_mixins(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"module"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const module_info = try findOnlyModuleArg(ctx, b[0] orelse return error.BuiltinArity);
    const vm = getVM(ctx);
    const builtin_mod = @import("../builtin/mod.zig");

    var pairs: std.ArrayListUnmanaged(MapPair) = .empty;
    defer pairs.deinit(ctx.allocator);
    var orders: std.ArrayListUnmanaged(u64) = .empty;
    defer orders.deinit(ctx.allocator);

    switch (module_info) {
        .current => {
            const mid = vm.current_module;
            const mod = &vm.program.modules[mid];
            var it = mod.exported_mixins.iterator();
            while (it.next()) |entry| {
                if (voidMapContainsIdentifier(&mod.ambiguous_export_mixins, entry.key_ptr.*)) continue;
                const display_id = try internDisplayIdentifier(ctx, entry.key_ptr.*);
                try pairs.append(ctx.allocator, .{
                    .key = Value.string(display_id, true),
                    .value = try makeUserMixinCallable(ctx, entry.value_ptr.*.module_id, entry.value_ptr.*.id, entry.key_ptr.*, mixinAcceptsContent(vm, entry.value_ptr.*.module_id, entry.value_ptr.*.id)),
                });
                try orders.append(ctx.allocator, memberTargetOrder(entry.value_ptr.*.module_id, entry.value_ptr.*.id));
            }
        },
        .user => |mid| {
            if (mid < vm.program.modules.len) {
                const mod = &vm.program.modules[mid];
                var it = mod.exported_mixins.iterator();
                while (it.next()) |entry| {
                    if (voidMapContainsIdentifier(&mod.ambiguous_export_mixins, entry.key_ptr.*)) continue;
                    const display_id = try internDisplayIdentifier(ctx, entry.key_ptr.*);
                    try pairs.append(ctx.allocator, .{
                        .key = Value.string(display_id, true),
                        .value = try makeUserMixinCallable(ctx, entry.value_ptr.*.module_id, entry.value_ptr.*.id, entry.key_ptr.*, mixinAcceptsContent(vm, entry.value_ptr.*.module_id, entry.value_ptr.*.id)),
                    });
                    try orders.append(ctx.allocator, memberTargetOrder(entry.value_ptr.*.module_id, entry.value_ptr.*.id));
                }
            }
        },
        .builtin => |bname| {
            if (std.mem.eql(u8, bname, "meta")) {
                const css_id = try internString(ctx, "css");
                try pairs.append(ctx.allocator, .{
                    .key = Value.string(css_id, true),
                    .value = try makeBuiltinMixinCallable(ctx, builtin_mod.meta_css_mixin_id, "css", false),
                });
                try orders.append(ctx.allocator, 0);
                const apply_id = try internString(ctx, "apply");
                try pairs.append(ctx.allocator, .{
                    .key = Value.string(apply_id, true),
                    .value = try makeBuiltinMixinCallable(ctx, builtin_mod.meta_apply_mixin_id, "apply", true),
                });
                try orders.append(ctx.allocator, 2);
                const load_css_id = try internString(ctx, "load-css");
                try pairs.append(ctx.allocator, .{
                    .key = Value.string(load_css_id, true),
                    .value = try makeBuiltinMixinCallable(ctx, builtin_mod.meta_load_css_mixin_id, "load-css", false),
                });
                try orders.append(ctx.allocator, 1);
            }
        },
        .not_found => return error.SassError,
    }

    sortMapPairsByOrder(pairs.items, orders.items);
    return pushMapPairs(ctx, pairs.items);
}

fn meta_get_module(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const params = [_][]const u8{"module"};
    const b = try shared.bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &params, 1);
    const module_v = b[0] orelse return error.BuiltinArity;
    if (module_v.kind() == .module) return module_v;
    if (module_v.kind() != .string) return reportModuleArgumentMismatch(ctx, module_v);
    try warnEscapedName(ctx, "meta.get-module", .name, module_v);
    const namespace = ctx.intern_pool.get(module_v.stringIntern());
    const vm = getVM(ctx);
    const mod = &vm.program.modules[vm.current_module];
    const binding = mod.use_map.get(namespace) orelse return reportMissingNamespace(namespace);
    return switch (binding) {
        .builtin_module => |name| makeBuiltinModuleRef(ctx, name),
        .user_module => |mid| makeUserModuleRef(ctx, mid),
    };
}

fn meta_load(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const vm = getVM(ctx);
    return vm.invokeMetaLoad(ctx, args, arg_names);
}

pub export fn zsass_builtin_meta_dispatch(
    ctx: *BuiltinContext,
    id: Id,
    args_ptr: [*]const Value,
    args_len: usize,
    arg_names_ptr: [*]const InternId,
    arg_names_len: usize,
    out_value: *Value,
) callconv(.c) meta_dispatch_abi.Status {
    const args = args_ptr[0..args_len];
    const arg_names = arg_names_ptr[0..arg_names_len];
    const dispatch_kind = meta_dispatch_abi.dispatchKindById(id) orelse return .builtin_unsupported;
    const result = switch (dispatch_kind) {
        .call => meta_call(ctx, args, arg_names),
        .apply => meta_apply(ctx, args, arg_names),
        .type_of => meta_type_of(ctx, args, arg_names),
        .inspect => meta_inspect(ctx, args, arg_names),
        .feature_exists => meta_feature_exists(ctx, args, arg_names),
        .accepts_content => meta_accepts_content(ctx, args, arg_names),
        .variable_exists => meta_variable_exists(ctx, args, arg_names),
        .global_variable_exists => meta_global_variable_exists(ctx, args, arg_names),
        .function_exists => meta_function_exists(ctx, args, arg_names),
        .mixin_exists => meta_mixin_exists(ctx, args, arg_names),
        .content_exists => meta_content_exists(ctx, args, arg_names),
        .keywords => meta_keywords(ctx, args, arg_names),
        .module_variables => meta_module_variables(ctx, args, arg_names),
        .module_functions => meta_module_functions(ctx, args, arg_names),
        .module_mixins => meta_module_mixins(ctx, args, arg_names),
        .calc_name => meta_calc_name(ctx, args, arg_names),
        .calc_args => meta_calc_args(ctx, args, arg_names),
        .get_function => meta_get_function(ctx, args, arg_names),
        .get_mixin => meta_get_mixin(ctx, args, arg_names),
        .load => meta_load(ctx, args, arg_names),
        .get_module => meta_get_module(ctx, args, arg_names),
    };
    out_value.* = result catch |err| return meta_dispatch_abi.statusFromBuiltinError(err);
    return .ok;
}
