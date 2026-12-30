const std = @import("std");
const error_format = @import("../runtime/error_format.zig");

const builtin_mod = @import("../builtin/mod.zig");
const resolver_eval = @import("resolver_eval.zig");
const value_mod = @import("../runtime/value.zig");
const intern_pool_mod = @import("../runtime/intern_pool.zig");
const data = @import("data.zig");
const names = @import("names.zig");
const name_lookup = @import("name_lookup.zig");
const stack_guard = @import("../runtime/stack_guard.zig");

const CallableTarget = data.CallableTarget;
const ForwardRuleResolved = data.ForwardRuleResolved;
const ModuleExports = data.ModuleExports;
const ModuleResolver = data.ModuleResolver;
const ResolvedProgram = data.ResolvedProgram;
const ResolveError = data.ResolveError;
const SlotId = data.SlotId;
const VarTarget = data.VarTarget;
const WithConfigEntry = data.WithConfigEntry;
const InternPool = intern_pool_mod.InternPool;

const forwardAllowsPlain = names.forwardAllowsPlain;
const forwardAllowsVar = names.forwardAllowsVar;
const isPrivateMemberName = names.isPrivateMemberName;
const withForwardPrefix = names.withForwardPrefix;
const hasMixedIdentifierAliasChars = name_lookup.hasMixedIdentifierAliasChars;
const lookupCallableTargetInsensitive = name_lookup.lookupCallableTargetInsensitive;
const lookupConfigVarTargetInsensitive = name_lookup.lookupConfigVarTargetInsensitive;
const lookupIdentifierIdInsensitive = name_lookup.lookupIdentifierIdInsensitive;
const lookupVoidFlagInsensitive = name_lookup.lookupVoidFlagInsensitive;

fn noteMixedAliasKey(flag: *bool, name: []const u8) void {
    if (!flag.* and hasMixedIdentifierAliasChars(name)) flag.* = true;
}

fn lookupVarTargetGated(
    map: *const std.StringHashMapUnmanaged(VarTarget),
    name: []const u8,
    may_have_mixed_keys: bool,
) ?VarTarget {
    return name_lookup.lookupStringMapIdentifierInsensitiveGated(VarTarget, map, name, may_have_mixed_keys);
}

fn lookupCallableTargetGated(
    map: *const std.StringHashMapUnmanaged(CallableTarget),
    name: []const u8,
    may_have_mixed_keys: bool,
) ?CallableTarget {
    return name_lookup.lookupStringMapIdentifierInsensitiveGated(CallableTarget, map, name, may_have_mixed_keys);
}

fn sameVarTarget(a: VarTarget, b: VarTarget) bool {
    return a.module_id == b.module_id and a.slot == b.slot;
}

pub fn sameCallableTarget(a: CallableTarget, b: CallableTarget) bool {
    return a.module_id == b.module_id and a.id == b.id;
}

fn markAmbiguousName(
    alloc: std.mem.Allocator,
    set: *std.StringHashMapUnmanaged(void),
    name: []const u8,
) !void {
    if (lookupVoidFlagInsensitive(set, name)) return;
    const gop = try set.getOrPut(alloc, name);
    if (!gop.found_existing) gop.key_ptr.* = try alloc.dupe(u8, name);
}

pub fn requireModuleExports(loader: *const ModuleResolver, module_id: u32) ResolveError!*const ModuleExports {
    if (module_id >= loader.records_ptr.items.len) return error.InternalError;
    return &loader.records_ptr.items[module_id].exports;
}

fn valueEqSimple(a: value_mod.Value, b: value_mod.Value) bool {
    return a.kind() == b.kind() and a.p32Of() == b.p32Of() and a.p64Of() == b.p64Of();
}

const LoaderValueEqEnv = struct {
    loader: *const ModuleResolver,

    pub fn allocator(self: *const LoaderValueEqEnv) std.mem.Allocator {
        return self.loader.alloc;
    }

    /// Long-lived alloc used when appending to the Sidecar Value pool.
    pub fn poolAlloc(self: *const LoaderValueEqEnv) std.mem.Allocator {
        return self.loader.alloc;
    }

    pub fn pool(self: *const LoaderValueEqEnv) *InternPool {
        return self.loader.pool;
    }

    pub fn numberPool(self: *LoaderValueEqEnv) *value_mod.NumberPool {
        return &self.loader.shared_value_pools.number_pool;
    }

    pub fn listMetaPool(self: *LoaderValueEqEnv) *value_mod.ListMetaPool {
        return &self.loader.shared_value_pools.list_meta_pool;
    }

    pub fn stringFlagsPool(self: *LoaderValueEqEnv) *value_mod.StringFlagsPool {
        return &self.loader.shared_value_pools.string_flags_pool;
    }

    pub fn callablePayloadPool(self: *LoaderValueEqEnv) *value_mod.CallablePayloadPool {
        return &self.loader.shared_value_pools.callable_payload_pool;
    }

    pub fn colorPool(self: *const LoaderValueEqEnv) ?*value_mod.ColorPool {
        return self.loader.color_pool;
    }

    pub fn lookupVar(_: *const LoaderValueEqEnv, _: SlotId) ?value_mod.Value {
        return null;
    }

    pub fn lookupCrossVar(_: *const LoaderValueEqEnv, _: u32, _: SlotId) ?value_mod.Value {
        return null;
    }

    pub fn getStaticList(self: *const LoaderValueEqEnv, handle: value_mod.ListHandle) ?[]const value_mod.Value {
        const idx: usize = @intCast(handle);
        if (idx >= self.loader.static_eval_store.lists.items.len) return null;
        return self.loader.static_eval_store.lists.items[idx];
    }
};

fn configValueEq(loader: *const ModuleResolver, a: value_mod.Value, b: value_mod.Value) bool {
    if (valueEqSimple(a, b)) return true;
    if (a.kind() != .list and a.kind() != .color and b.kind() != .list and b.kind() != .color) return false;
    var env: LoaderValueEqEnv = .{ .loader = loader };
    return resolver_eval.valueEq(&env, a, b);
}

const packSeedKey = data.packConfigSeedKey;

pub fn loaderHasExplicitConfigForTarget(loader: *const ModuleResolver, target: VarTarget) bool {
    const key = packSeedKey(target.module_id, target.slot);
    if (loader.config_seed_accum.get(key)) |acc| {
        return acc.explicit_set;
    }
    return false;
}

fn loaderExplicitConfigValueForTarget(loader: *const ModuleResolver, target: VarTarget) ?value_mod.Value {
    const key = packSeedKey(target.module_id, target.slot);
    if (loader.config_seed_accum.get(key)) |acc| {
        if (acc.explicit_set) return acc.explicit_value;
    }
    return null;
}

fn sameExportSourceModule(loader: *const ModuleResolver, a_module_id: u32, b_module_id: u32) bool {
    if (a_module_id == b_module_id) return true;
    if (a_module_id >= loader.records_ptr.items.len or b_module_id >= loader.records_ptr.items.len) return false;
    return std.mem.eql(u8, loader.records_ptr.items[a_module_id].path, loader.records_ptr.items[b_module_id].path);
}

fn putExportSourceModule(
    alloc: std.mem.Allocator,
    map: *std.StringHashMapUnmanaged(u32),
    name: []const u8,
    source_module_id: u32,
) !void {
    try map.put(alloc, name, source_module_id);
}

pub const MemberKind = enum { variable, function, mixin };

/// A member two `@forward`s give, by the name they give it.
pub const ForwardConflict = struct { kind: MemberKind, name: []const u8 };

/// What a forwarded name is: a member of the module that first declares it,
/// or a built-in one.
const ForwardedMember = struct {
    const no_module = std.math.maxInt(u32);
    module: u32,
    id: u32,

    fn same(a: ForwardedMember, b: ForwardedMember, loader: *const ModuleResolver) bool {
        if (a.module == no_module or b.module == no_module) return a.module == b.module and a.id == b.id;
        return sameExportSourceModule(loader, a.module, b.module);
    }
};

/// The members of one kind a `@forward` gives, before its prefix, `show`,
/// and `hide`.
const ForwardedMembers = struct {
    rule: ForwardRuleResolved,
    kind: MemberKind,
    exports: ?*const ModuleExports = null,
    builtins: std.StringHashMapUnmanaged(u32) = .empty,
    owns_builtins: bool = false,

    fn init(alloc: std.mem.Allocator, loader: *const ModuleResolver, rule: ForwardRuleResolved, kind: MemberKind) ResolveError!ForwardedMembers {
        var self: ForwardedMembers = .{ .rule = rule, .kind = kind };
        switch (rule.target) {
            .user_module => |id| {
                const exports = try requireModuleExports(loader, id);
                self.exports = exports;
                self.builtins = switch (kind) {
                    .variable => exports.builtin_vars,
                    .function => exports.builtin_functions,
                    .mixin => exports.builtin_mixins,
                };
            },
            .builtin_module => |module| {
                self.owns_builtins = true;
                // The names are put in a map for each comparison.
                if (!stack_guard.chargeWork(256)) return error.OutOfMemory;
                errdefer self.builtins.deinit(alloc);
                switch (kind) {
                    .variable => if (std.mem.eql(u8, module, "math")) {
                        for (builtin_mod.math_variable_names, 0..) |name, index| try self.builtins.put(alloc, name, @intCast(index));
                    },
                    .function => try builtin_mod.fillBuiltinFunctionNameToIdMap(alloc, module, &self.builtins),
                    .mixin => try builtin_mod.fillBuiltinMixinNameToIdMap(alloc, module, &self.builtins),
                }
            },
        }
        return self;
    }

    fn deinit(self: *ForwardedMembers, alloc: std.mem.Allocator) void {
        if (self.owns_builtins) self.builtins.deinit(alloc);
    }

    fn count(self: *const ForwardedMembers) usize {
        const exports = self.exports orelse return self.builtins.count();
        return self.builtins.count() + switch (self.kind) {
            .variable => exports.vars.count(),
            .function => exports.functions.count(),
            .mixin => exports.mixins.count(),
        };
    }

    fn allows(self: *const ForwardedMembers, name: []const u8) bool {
        return if (self.kind == .variable)
            forwardAllowsVar(name, self.rule.show, self.rule.hide)
        else
            forwardAllowsPlain(name, self.rule.show, self.rule.hide);
    }

    /// The member forwarded as `name`.
    fn get(self: *const ForwardedMembers, name: []const u8) ?ForwardedMember {
        const own = names.stripForwardPrefix(name, self.rule.prefix) orelse return null;
        const found = self.getOwn(own) orelse return null;
        return if (self.allows(name)) found else null;
    }

    fn getOwn(self: *const ForwardedMembers, name: []const u8) ?ForwardedMember {
        if (self.exports) |exports| switch (self.kind) {
            .variable => if (lookupVarTargetGated(&exports.vars, name, exports.vars_has_mixed_alias_keys)) |target| {
                return .{ .module = lookupIdentifierIdInsensitive(&exports.var_source_modules, name) orelse target.module_id, .id = target.slot };
            },
            inline .function, .mixin => |kind| {
                const map = if (kind == .function) &exports.functions else &exports.mixins;
                const mixed = if (kind == .function) exports.functions_has_mixed_alias_keys else exports.mixins_has_mixed_alias_keys;
                const sources = if (kind == .function) &exports.function_source_modules else &exports.mixin_source_modules;
                if (lookupCallableTargetGated(map, name, mixed)) |target| {
                    return .{ .module = lookupIdentifierIdInsensitive(sources, name) orelse target.module_id, .id = target.id };
                }
            },
        };
        const id = lookupIdentifierIdInsensitive(&self.builtins, name) orelse return null;
        return .{ .module = ForwardedMember.no_module, .id = id };
    }

    /// The first of `these` names, as declared, that `other` gives to
    /// something else.
    fn firstConflict(self: *const ForwardedMembers, prog: *ResolvedProgram, loader: *const ModuleResolver, other: *const ForwardedMembers) ResolveError!?[]const u8 {
        var first: ?[]const u8 = null;
        var first_id: u32 = std.math.maxInt(u32);
        if (self.exports) |exports| switch (self.kind) {
            .variable => try self.conflictIn(prog, loader, other, &exports.vars, &first, &first_id),
            .function => try self.conflictIn(prog, loader, other, &exports.functions, &first, &first_id),
            .mixin => try self.conflictIn(prog, loader, other, &exports.mixins, &first, &first_id),
        };
        if (first == null) try self.conflictIn(prog, loader, other, &self.builtins, &first, &first_id);
        return first;
    }

    fn conflictIn(
        self: *const ForwardedMembers,
        prog: *ResolvedProgram,
        loader: *const ModuleResolver,
        other: *const ForwardedMembers,
        map: anytype,
        first: *?[]const u8,
        first_id: *u32,
    ) ResolveError!void {
        if (!stack_guard.chargeWork(4 * @as(u64, map.count()))) return error.OutOfMemory;
        var it = map.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            // Most names are in no conflict and need no copy that stays.
            var buf: [256]u8 = undefined;
            const name = if (self.rule.prefix) |prefix|
                std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix, key }) catch try withForwardPrefix(prog, prefix, key)
            else
                key;
            const theirs = other.get(name) orelse continue;
            const ours = self.get(name) orelse continue;
            if (ours.same(theirs, loader)) continue;
            if (first.* != null and ours.id >= first_id.*) continue;
            first.* = try withForwardPrefix(prog, self.rule.prefix, key);
            first_id.* = ours.id;
        }
    }
};

/// Whether a name can begin with both prefixes.
fn prefixesMeet(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return true;
    const y = b orelse return true;
    const len = @min(x.len, y.len);
    return name_lookup.identifierEq(x[0..len], y[0..len]);
}

/// A member both `old` and `new` forward that is not the same in each.
pub fn forwardConflict(
    alloc: std.mem.Allocator,
    prog: *ResolvedProgram,
    loader: *const ModuleResolver,
    old: ForwardRuleResolved,
    new: ForwardRuleResolved,
) ResolveError!?ForwardConflict {
    // Each `@forward` is compared with all before it.
    if (!stack_guard.chargeWork(1)) return error.OutOfMemory;
    if (!prefixesMeet(old.prefix, new.prefix)) return null;
    for ([_]MemberKind{ .variable, .function, .mixin }) |kind| {
        var a = try ForwardedMembers.init(alloc, loader, old, kind);
        defer a.deinit(alloc);
        if (a.count() == 0) continue;
        var b = try ForwardedMembers.init(alloc, loader, new, kind);
        defer b.deinit(alloc);
        const found = if (a.count() <= b.count()) try a.firstConflict(prog, loader, &b) else try b.firstConflict(prog, loader, &a);
        if (found) |name| return .{ .kind = kind, .name = name };
    }
    return null;
}

/// The built-in functions or mixins a module forwards, which are found by
/// their names with `_` as `-`.
const ForwardedBuiltins = struct {
    out: *std.StringHashMapUnmanaged(u32),
    ids: std.StringHashMapUnmanaged(u32) = .empty,

    fn put(self: *ForwardedBuiltins, alloc: std.mem.Allocator, name: []const u8, id: u32, from_import: bool) !void {
        const known = try self.ids.getOrPut(alloc, try name_lookup.canonicalAliasKeyAlloc(alloc, name));
        if (known.found_existing and (known.value_ptr.* == id or !from_import)) return;
        known.value_ptr.* = id;
        try self.out.put(alloc, name, id);
    }
};

fn mergeForwardVarExport(
    alloc: std.mem.Allocator,
    out: *ModuleExports,
    loader: *const ModuleResolver,
    module_id: u32,
    name: []const u8,
    target: VarTarget,
    source_module_id: u32,
    from_import: bool,
) ResolveError!void {
    if (lookupVoidFlagInsensitive(&out.ambiguous_vars, name)) return;
    if (lookupVarTargetGated(&out.vars, name, out.vars_has_mixed_alias_keys)) |existing| {
        if (existing.module_id == module_id) {
            if (from_import) {
                noteMixedAliasKey(&out.vars_has_mixed_alias_keys, name);
                try out.vars.put(alloc, name, target);
            } else {
                // The module's own variable stands for the one it forwards.
                try out.shadowed_forward_vars.put(alloc, name, target);
            }
            try putExportSourceModule(alloc, &out.var_source_modules, name, source_module_id);
            return;
        }
        if (sameVarTarget(existing, target) or sameExportSourceModule(loader, existing.module_id, target.module_id)) return;
        const existing_source_module_id = lookupIdentifierIdInsensitive(&out.var_source_modules, name) orelse existing.module_id;
        // A variable and the one a module declares over it are no conflict:
        // the later `@forward` gives its own. Any other conflict was
        // reported at the `@forward`.
        if (!from_import and !sameExportSourceModule(loader, existing_source_module_id, source_module_id)) return;
    }
    noteMixedAliasKey(&out.vars_has_mixed_alias_keys, name);
    try out.vars.put(alloc, name, target);
    try putExportSourceModule(alloc, &out.var_source_modules, name, source_module_id);
}

/// Whether `name` is in `fixed_vars`, and what it says there.
pub fn fixedVar(ex: *const ModuleExports, name: []const u8) ?bool {
    return name_lookup.lookupStringMapIdentifierInsensitive(bool, &ex.fixed_vars, name);
}

fn putFixedVar(alloc: std.mem.Allocator, out: *ModuleExports, prog: anytype, rule: ForwardRuleResolved, name: []const u8) !void {
    const out_name = try withForwardPrefix(prog, rule.prefix, name);
    if (!forwardAllowsVar(out_name, rule.show, rule.hide)) return;
    try out.fixed_vars.put(alloc, out_name, lookupIdentifierIdInsensitive(&prog.default_vars, out_name) != null);
}

fn markForwardAmbiguousVarExport(
    alloc: std.mem.Allocator,
    out: *ModuleExports,
    module_id: u32,
    name: []const u8,
    from_import: bool,
) !void {
    if (lookupVoidFlagInsensitive(&out.ambiguous_vars, name)) return;
    if (lookupVarTargetGated(&out.vars, name, out.vars_has_mixed_alias_keys)) |existing| {
        if (existing.module_id == module_id and !from_import) return;
    }
    try markAmbiguousName(alloc, &out.ambiguous_vars, name);
}

fn mergeForwardDefaultVarExport(
    alloc: std.mem.Allocator,
    out: *ModuleExports,
    loader: *const ModuleResolver,
    module_id: u32,
    name: []const u8,
    target: VarTarget,
    source_module_id: u32,
    from_import: bool,
) ResolveError!void {
    if (lookupVoidFlagInsensitive(&out.ambiguous_default_vars, name)) return;
    if (lookupVarTargetGated(&out.default_vars, name, out.default_vars_has_mixed_alias_keys)) |existing| {
        if (existing.module_id == module_id) {
            if (from_import) {
                noteMixedAliasKey(&out.default_vars_has_mixed_alias_keys, name);
                try out.default_vars.put(alloc, name, target);
                try putExportSourceModule(alloc, &out.default_var_source_modules, name, source_module_id);
            }
            return;
        }
        const existing_source_module_id = lookupIdentifierIdInsensitive(&out.default_var_source_modules, name) orelse existing.module_id;
        if (sameVarTarget(existing, target) or sameExportSourceModule(loader, existing_source_module_id, source_module_id)) return;
        if (!from_import) return;
    }
    noteMixedAliasKey(&out.default_vars_has_mixed_alias_keys, name);
    try out.default_vars.put(alloc, name, target);
    try putExportSourceModule(alloc, &out.default_var_source_modules, name, source_module_id);
}

fn markForwardAmbiguousDefaultVarExport(
    alloc: std.mem.Allocator,
    out: *ModuleExports,
    module_id: u32,
    name: []const u8,
    from_import: bool,
) !void {
    if (lookupVoidFlagInsensitive(&out.ambiguous_default_vars, name)) return;
    if (lookupVarTargetGated(&out.default_vars, name, out.default_vars_has_mixed_alias_keys)) |existing| {
        if (existing.module_id == module_id and !from_import) return;
    }
    try markAmbiguousName(alloc, &out.ambiguous_default_vars, name);
}

fn mergeForwardCallableExport(
    alloc: std.mem.Allocator,
    map: *std.StringHashMapUnmanaged(CallableTarget),
    map_mixed_flag: *bool,
    source_map: *std.StringHashMapUnmanaged(u32),
    ambiguous: *std.StringHashMapUnmanaged(void),
    loader: *const ModuleResolver,
    module_id: u32,
    name: []const u8,
    target: CallableTarget,
    source_module_id: u32,
    from_import: bool,
) ResolveError!void {
    if (lookupVoidFlagInsensitive(ambiguous, name)) return;
    if (lookupCallableTargetGated(map, name, map_mixed_flag.*)) |existing| {
        if (existing.module_id == module_id) {
            if (from_import) {
                noteMixedAliasKey(map_mixed_flag, name);
                try map.put(alloc, name, target);
                try putExportSourceModule(alloc, source_map, name, source_module_id);
            }
            return;
        }
        const existing_source_module_id = lookupIdentifierIdInsensitive(source_map, name) orelse existing.module_id;
        if (sameCallableTarget(existing, target) or sameExportSourceModule(loader, existing_source_module_id, source_module_id)) return;
        if (!from_import) return;
    }
    noteMixedAliasKey(map_mixed_flag, name);
    try map.put(alloc, name, target);
    try putExportSourceModule(alloc, source_map, name, source_module_id);
}

fn markForwardAmbiguousCallableExport(
    alloc: std.mem.Allocator,
    map: *const std.StringHashMapUnmanaged(CallableTarget),
    map_mixed_flag: bool,
    ambiguous: *std.StringHashMapUnmanaged(void),
    module_id: u32,
    name: []const u8,
    from_import: bool,
) !void {
    if (lookupVoidFlagInsensitive(ambiguous, name)) return;
    if (lookupCallableTargetGated(map, name, map_mixed_flag)) |existing| {
        if (existing.module_id == module_id and !from_import) return;
    }
    try markAmbiguousName(alloc, ambiguous, name);
}

pub fn buildModuleExports(
    meta_alloc: std.mem.Allocator,
    prog: *ResolvedProgram,
    module_id: u32,
    forward_rules: []const ForwardRuleResolved,
    loader: *const ModuleResolver,
) ResolveError!ModuleExports {
    var out: ModuleExports = .{};
    errdefer out.deinit(meta_alloc);

    var vit = prog.global_slots.iterator();
    while (vit.next()) |e| {
        const name = e.key_ptr.*;
        if (isPrivateMemberName(name)) continue;
        if (!lookupVoidFlagInsensitive(&prog.declared_global_names, name)) continue;
        if (!out.vars.contains(name)) {
            noteMixedAliasKey(&out.vars_has_mixed_alias_keys, name);
            try out.vars.put(meta_alloc, name, .{
                .module_id = module_id,
                .slot = e.value_ptr.*,
            });
            try out.var_source_modules.put(meta_alloc, name, module_id);
        }
    }
    var dvit = prog.default_vars.iterator();
    while (dvit.next()) |e| {
        const name = e.key_ptr.*;
        if (isPrivateMemberName(name)) {
            if (lookupVarTargetGated(&out.private_default_vars, name, out.private_default_vars_has_mixed_alias_keys) == null) {
                noteMixedAliasKey(&out.private_default_vars_has_mixed_alias_keys, name);
                try out.private_default_vars.put(meta_alloc, name, .{
                    .module_id = module_id,
                    .slot = e.value_ptr.*,
                });
            }
            continue;
        }
        if (!out.default_vars.contains(name)) {
            noteMixedAliasKey(&out.default_vars_has_mixed_alias_keys, name);
            try out.default_vars.put(meta_alloc, name, .{
                .module_id = module_id,
                .slot = e.value_ptr.*,
            });
            try out.default_var_source_modules.put(meta_alloc, name, module_id);
        }
    }
    var mit = prog.mixin_names.iterator();
    while (mit.next()) |e| {
        const name = e.key_ptr.*;
        if (isPrivateMemberName(name)) continue;
        if (!out.mixins.contains(name)) {
            noteMixedAliasKey(&out.mixins_has_mixed_alias_keys, name);
            try out.mixins.put(meta_alloc, name, .{
                .module_id = module_id,
                .id = e.value_ptr.*,
            });
            try out.mixin_source_modules.put(meta_alloc, name, module_id);
        }
    }
    var fit = prog.function_names.iterator();
    while (fit.next()) |e| {
        const name = e.key_ptr.*;
        if (isPrivateMemberName(name)) continue;
        if (!out.functions.contains(name)) {
            noteMixedAliasKey(&out.functions_has_mixed_alias_keys, name);
            try out.functions.put(meta_alloc, name, .{
                .module_id = module_id,
                .id = e.value_ptr.*,
            });
            try out.function_source_modules.put(meta_alloc, name, module_id);
        }
    }
    for (prog.rule_stmts.items) |r| {
        if (r.selector_kind != .literal or !r.is_placeholder) continue;
        const name = loader.pool.get(r.literal_intern);
        if (!out.placeholders.contains(name)) try out.placeholders.put(meta_alloc, name, {});
    }

    var forwarded_functions: ForwardedBuiltins = .{ .out = &out.builtin_functions };
    var forwarded_mixins: ForwardedBuiltins = .{ .out = &out.builtin_mixins };
    for (forward_rules) |fr| {
        switch (fr.target) {
            .builtin_module => |module_name| {
                var builtin_functions: std.StringHashMapUnmanaged(u32) = .empty;
                defer builtin_functions.deinit(meta_alloc);
                try builtin_mod.fillBuiltinFunctionNameToIdMap(meta_alloc, module_name, &builtin_functions);

                var builtin_mixins: std.StringHashMapUnmanaged(u32) = .empty;
                defer builtin_mixins.deinit(meta_alloc);
                try builtin_mod.fillBuiltinMixinNameToIdMap(meta_alloc, module_name, &builtin_mixins);

                var fbit = builtin_functions.iterator();
                while (fbit.next()) |e| {
                    const name = e.key_ptr.*;
                    // Internal aliases such as `list-separator` are no members.
                    if (builtin_mod.memberOrder(module_name, name) >= 1000) continue;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                    try forwarded_functions.put(meta_alloc, out_name, e.value_ptr.*, fr.from_import);
                }
                var mbit = builtin_mixins.iterator();
                while (mbit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                    try forwarded_mixins.put(meta_alloc, out_name, e.value_ptr.*, fr.from_import);
                }
                if (std.mem.eql(u8, module_name, "math")) {
                    for (builtin_mod.math_variable_names, 0..) |name, index| {
                        const out_name = try withForwardPrefix(prog, fr.prefix, name);
                        if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                        try out.builtin_vars.put(meta_alloc, out_name, @intCast(index));
                    }
                }
            },
            .user_module => |forward_module_id| {
                const dep = try requireModuleExports(loader, forward_module_id);
                var fvit = dep.vars.iterator();
                while (fvit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                    const source_module_id = lookupIdentifierIdInsensitive(&dep.var_source_modules, name) orelse e.value_ptr.*.module_id;
                    try mergeForwardVarExport(meta_alloc, &out, loader, module_id, out_name, e.value_ptr.*, source_module_id, fr.from_import);
                }
                for (fr.fixed) |name| try putFixedVar(meta_alloc, &out, prog, fr, name);
                var fixed = dep.fixed_vars.iterator();
                while (fixed.next()) |e| if (!e.value_ptr.*) try putFixedVar(meta_alloc, &out, prog, fr, e.key_ptr.*);
                for ([_]*const std.StringHashMapUnmanaged(VarTarget){ &dep.shadowed_forward_vars, &dep.configured_shadowed_vars }) |shadowed| {
                    var svit = shadowed.iterator();
                    while (svit.next()) |e| {
                        if (fixedVar(dep, e.key_ptr.*) != null) continue;
                        const out_name = try withForwardPrefix(prog, fr.prefix, e.key_ptr.*);
                        if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                        if (!loaderHasExplicitConfigForTarget(loader, e.value_ptr.*)) continue;
                        const gop = try out.configured_shadowed_vars.getOrPut(meta_alloc, out_name);
                        if (!gop.found_existing) gop.value_ptr.* = e.value_ptr.*;
                    }
                }
                var afvit = dep.ambiguous_vars.iterator();
                while (afvit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                    try markForwardAmbiguousVarExport(meta_alloc, &out, module_id, out_name, fr.from_import);
                }
                var fdvit = dep.default_vars.iterator();
                while (fdvit.next()) |e| {
                    if (loaderHasExplicitConfigForTarget(loader, e.value_ptr.*)) continue;
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                    const source_module_id = lookupIdentifierIdInsensitive(&dep.default_var_source_modules, name) orelse e.value_ptr.*.module_id;
                    try mergeForwardDefaultVarExport(meta_alloc, &out, loader, module_id, out_name, e.value_ptr.*, source_module_id, fr.from_import);
                }
                var afdvit = dep.ambiguous_default_vars.iterator();
                while (afdvit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                    try markForwardAmbiguousDefaultVarExport(meta_alloc, &out, module_id, out_name, fr.from_import);
                }
                // In the first forward dep where out.mixins / out.ambiguous_mixins is empty, all
                // mergeForwardCallableExport lookup twice (ambiguous + map) can be
                // skipped and bulk inserted. Large legacy `@forward` chains make
                // this route hot.
                const fmixins_fast = out.mixins.count() == 0 and out.ambiguous_mixins.count() == 0;
                if (fmixins_fast) {
                    try out.mixins.ensureUnusedCapacity(meta_alloc, dep.mixins.count());
                    try out.mixin_source_modules.ensureUnusedCapacity(meta_alloc, dep.mixins.count());
                }
                var fmit = dep.mixins.iterator();
                while (fmit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                    const source_module_id = lookupIdentifierIdInsensitive(&dep.mixin_source_modules, name) orelse e.value_ptr.*.module_id;
                    if (fmixins_fast) {
                        noteMixedAliasKey(&out.mixins_has_mixed_alias_keys, out_name);
                        out.mixins.putAssumeCapacity(out_name, e.value_ptr.*);
                        out.mixin_source_modules.putAssumeCapacity(out_name, source_module_id);
                    } else {
                        try mergeForwardCallableExport(meta_alloc, &out.mixins, &out.mixins_has_mixed_alias_keys, &out.mixin_source_modules, &out.ambiguous_mixins, loader, module_id, out_name, e.value_ptr.*, source_module_id, fr.from_import);
                    }
                }
                var afmit = dep.ambiguous_mixins.iterator();
                while (afmit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                    try markForwardAmbiguousCallableExport(meta_alloc, &out.mixins, out.mixins_has_mixed_alias_keys, &out.ambiguous_mixins, module_id, out_name, fr.from_import);
                }
                const ffunctions_fast = out.functions.count() == 0 and out.ambiguous_functions.count() == 0;
                if (ffunctions_fast) {
                    try out.functions.ensureUnusedCapacity(meta_alloc, dep.functions.count());
                    try out.function_source_modules.ensureUnusedCapacity(meta_alloc, dep.functions.count());
                }
                var ffit = dep.functions.iterator();
                while (ffit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                    const source_module_id = lookupIdentifierIdInsensitive(&dep.function_source_modules, name) orelse e.value_ptr.*.module_id;
                    if (ffunctions_fast) {
                        noteMixedAliasKey(&out.functions_has_mixed_alias_keys, out_name);
                        out.functions.putAssumeCapacity(out_name, e.value_ptr.*);
                        out.function_source_modules.putAssumeCapacity(out_name, source_module_id);
                    } else {
                        try mergeForwardCallableExport(meta_alloc, &out.functions, &out.functions_has_mixed_alias_keys, &out.function_source_modules, &out.ambiguous_functions, loader, module_id, out_name, e.value_ptr.*, source_module_id, fr.from_import);
                    }
                }
                var affit = dep.ambiguous_functions.iterator();
                while (affit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                    try markForwardAmbiguousCallableExport(meta_alloc, &out.functions, out.functions_has_mixed_alias_keys, &out.ambiguous_functions, module_id, out_name, fr.from_import);
                }
                var fbit = dep.builtin_functions.iterator();
                while (fbit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                    try forwarded_functions.put(meta_alloc, out_name, e.value_ptr.*, fr.from_import);
                }
                var bvit = dep.builtin_vars.iterator();
                while (bvit.next()) |e| {
                    const out_name = try withForwardPrefix(prog, fr.prefix, e.key_ptr.*);
                    if (!forwardAllowsVar(out_name, fr.show, fr.hide)) continue;
                    try out.builtin_vars.put(meta_alloc, out_name, e.value_ptr.*);
                }
                var bmit = dep.builtin_mixins.iterator();
                while (bmit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                    try forwarded_mixins.put(meta_alloc, out_name, e.value_ptr.*, fr.from_import);
                }
                var fpit = dep.placeholders.iterator();
                while (fpit.next()) |e| {
                    const name = e.key_ptr.*;
                    const out_name = try withForwardPrefix(prog, fr.prefix, name);
                    if (!forwardAllowsPlain(out_name, fr.show, fr.hide)) continue;
                    if (out.placeholders.contains(out_name)) continue;
                    try out.placeholders.put(meta_alloc, out_name, {});
                }
            },
        }
    }

    // The module's own members shadow forwarded built-in ones, once the
    // forwards have been checked for conflicts.
    for ([_]struct { own: *const std.StringHashMapUnmanaged(u32), fwd: *std.StringHashMapUnmanaged(u32) }{
        .{ .own = &prog.function_names, .fwd = &out.builtin_functions },
        .{ .own = &prog.mixin_names, .fwd = &out.builtin_mixins },
    }) |pair| {
        if (pair.own.count() == 0 or pair.fwd.count() == 0) continue;
        var own: std.StringHashMapUnmanaged(void) = .empty;
        var own_it = pair.own.keyIterator();
        while (own_it.next()) |name| try own.put(meta_alloc, try name_lookup.canonicalAliasKeyAlloc(meta_alloc, name.*), {});
        var shadowed: std.ArrayListUnmanaged([]const u8) = .empty;
        var fwd_it = pair.fwd.keyIterator();
        while (fwd_it.next()) |name| {
            if (own.contains(try name_lookup.canonicalAliasKeyAlloc(meta_alloc, name.*))) try shadowed.append(meta_alloc, name.*);
        }
        for (shadowed.items) |name| _ = pair.fwd.remove(name);
    }

    return out;
}

pub fn applyConfigTarget(
    self: *ModuleResolver,
    target: VarTarget,
    value: value_mod.Value,
    is_default: bool,
    origin: ?data.ConfigOrigin,
) ResolveError!void {
    const key = packSeedKey(target.module_id, target.slot);
    const gop = try self.config_seed_accum.getOrPut(self.meta, key);
    if (!gop.found_existing) {
        gop.value_ptr.* = .{};
    }
    const acc = gop.value_ptr;

    if (is_default) {
        // A module is configured from the inside out, so a later `!default`
        // comes from an outer `@forward` and takes precedence. A `null`
        // leaves the default that is already in place.
        if (acc.default_set and value.kind() == .nil) return;
        acc.default_set = true;
        acc.default_value = value;
        acc.default_origin = origin;
        return;
    }

    if (acc.explicit_set) {
        if (!configValueEq(self, acc.explicit_value, value)) return error.SassError;
        return;
    }
    acc.explicit_set = true;
    acc.explicit_value = value;
    acc.explicit_origin = origin;
}

/// The official CLI's error for configuring a variable the module does not
/// declare with `!default`.
fn notDeclaredDefault() ResolveError {
    error_format.setContextMessage("This variable was not declared with !default in the @used module.");
    return error.SassError;
}

/// Whether `entries` name a `!default` variable of a module loaded before
/// this rule, which `applyUseOrForwardConfig` reports as already loaded
/// before any variable it does not know.
pub fn configuresLoadedModule(
    self: *ModuleResolver,
    module_id: u32,
    entries: []const WithConfigEntry,
    known_before_count: u32,
    allow_same_already_configured: bool,
) ResolveError!bool {
    const ex = try requireModuleExports(self, module_id);
    for (entries) |entry| {
        const target = lookupVarTargetGated(&ex.default_vars, entry.name, ex.default_vars_has_mixed_alias_keys) orelse
            lookupVarTargetGated(&ex.private_default_vars, entry.name, ex.private_default_vars_has_mixed_alias_keys) orelse
            continue;
        if (target.module_id < known_before_count and target.module_id >= self.entry_records_baseline) {
            if (allow_same_already_configured) {
                if (loaderExplicitConfigValueForTarget(self, target)) |existing| {
                    if (configValueEq(self, existing, entry.value)) continue;
                }
            }
            return true;
        }
    }
    return false;
}

/// The variable that a module's own variable `name`, or the one it forwards
/// by that name, stands before.
pub fn shadowedConfigTarget(ex: *const ModuleExports, name: []const u8) ?VarTarget {
    if (fixedVar(ex, name) != null) return null;
    return lookupConfigVarTargetInsensitive(&ex.configured_shadowed_vars, name) orelse
        lookupConfigVarTargetInsensitive(&ex.shadowed_forward_vars, name);
}

pub fn applyUseOrForwardConfig(
    self: *ModuleResolver,
    module_id: u32,
    entries: []const WithConfigEntry,
    known_before_count: u32,
    allow_same_already_configured: bool,
) ResolveError!void {
    if (entries.len == 0) return;
    if (try configuresLoadedModule(self, module_id, entries, known_before_count, allow_same_already_configured)) {
        error_format.setContextMessage("This module was already loaded, so it can't be configured using \"with\".");
        return error.SassError;
    }
    const ex = try requireModuleExports(self, module_id);
    for (entries) |entry| {
        if (lookupVoidFlagInsensitive(&ex.ambiguous_default_vars, entry.name)) return error.SassError;
        const target = lookupVarTargetGated(&ex.default_vars, entry.name, ex.default_vars_has_mixed_alias_keys) orelse
            lookupVarTargetGated(&ex.private_default_vars, entry.name, ex.private_default_vars_has_mixed_alias_keys) orelse {
            if (fixedVar(ex, entry.name) != null) return notDeclaredDefault();
            // One that a `@forward` between passed on has its value already.
            const passed_on = shadowedConfigTarget(ex, entry.name) orelse
                lookupVarTargetGated(&ex.vars, entry.name, ex.vars_has_mixed_alias_keys) orelse
                return notDeclaredDefault();
            if (loaderExplicitConfigValueForTarget(self, passed_on)) |existing| {
                if (configValueEq(self, existing, entry.value)) continue;
            }
            return notDeclaredDefault();
        };
        // Sass: Already loaded module cannot be reconfigured with with().
        // `known_before_count` is the number of modules that existed before this stmt was executed.
        // If you try to set a module_id smaller than that, an "already loaded" error will occur.
        // However, in cross-entry persistent mode, the module only loaded by the prior entry is
        // Allow config (less than entry_records_baseline) since this is the "first load" for this entry.
        if (target.module_id < known_before_count and target.module_id >= self.entry_records_baseline) {
            if (allow_same_already_configured) {
                if (loaderExplicitConfigValueForTarget(self, target)) |existing| {
                    if (configValueEq(self, existing, entry.value)) continue;
                }
            }
            error_format.setContextMessage("This module was already loaded, so it can't be configured using \"with\".");
            return error.SassError;
        }
        try applyConfigTarget(self, target, entry.value, entry.is_default, entry.origin);
        const acc = self.config_seed_accum.getPtr(packSeedKey(target.module_id, target.slot)).?;
        acc.configured_by = entry.configured_by;
        if (!entry.is_default) continue;
        // One that only the run knows takes the place of what a `@forward`
        // further in gives.
        acc.default_yields = entry.run_expr != null or (acc.default_yields and entry.value.kind() == .nil);
    }
}

/// Adds what the entries of a `with` clause give when the module is loaded.
/// `applyUseOrForwardConfig` has accepted them.
pub fn appendRunConfigs(
    self: *ModuleResolver,
    prog: *ResolvedProgram,
    alloc: std.mem.Allocator,
    module_id: u32,
    entries: []const WithConfigEntry,
) ResolveError!void {
    for (entries) |entry| {
        const expr = entry.run_expr orelse continue;
        const ex = try requireModuleExports(self, module_id);
        // One that a module between configured already is not among them.
        const target = lookupVarTargetGated(&ex.default_vars, entry.name, ex.default_vars_has_mixed_alias_keys) orelse
            lookupVarTargetGated(&ex.private_default_vars, entry.name, ex.private_default_vars_has_mixed_alias_keys) orelse
            shadowedConfigTarget(ex, entry.name) orelse
            lookupVarTargetGated(&ex.vars, entry.name, ex.vars_has_mixed_alias_keys) orelse
            return notDeclaredDefault();
        try prog.run_configs.append(alloc, .{
            .module_id = target.module_id,
            .slot = target.slot,
            .value_expr = expr,
            .is_default = entry.is_default,
        });
    }
}
