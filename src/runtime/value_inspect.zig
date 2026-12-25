const std = @import("std");
const stack_guard = @import("stack_guard.zig");
const value_mod = @import("value.zig");
const intern_pool_mod = @import("intern_pool.zig");
const value_format = @import("value_format.zig");
const color_format = @import("../color/color_format.zig");
const calc_utils = @import("calc_utils.zig");

pub const Value = value_mod.Value;
pub const NumberPool = value_mod.NumberPool;
pub const ListMetaPool = value_mod.ListMetaPool;
pub const ColorPool = value_mod.ColorPool;
pub const CallablePayloadPool = value_mod.CallablePayloadPool;
pub const InternPool = intern_pool_mod.InternPool;

pub const Context = struct {
    allocator: std.mem.Allocator,
    intern_pool: *InternPool,
    number_pool: *NumberPool,
    list_pool: *const std.ArrayListUnmanaged([]Value),
    list_meta_pool: *const ListMetaPool,
    color_pool: *const ColorPool,
    callable_payload_pool: *const CallablePayloadPool,
    /// Slash lists list.slash() made; any other is a division as written.
    slash_list_preserve: ?*const std.AutoHashMapUnmanaged(u32, void) = null,
};

fn isWrittenDivision(ctx: *const Context, value: Value) bool {
    if (value.kind() != .list or !value.listSlash(ctx.list_meta_pool.items)) return false;
    const preserved = ctx.slash_list_preserve orelse return false;
    return !preserved.contains(value.listHandle());
}

pub fn indefiniteArticle(expected_kind: []const u8) []const u8 {
    if (expected_kind.len == 0) return "a";
    return switch (std.ascii.toLower(expected_kind[0])) {
        'a', 'e', 'i', 'o', 'u' => "an",
        else => "a",
    };
}

threadlocal var inspection_depth: usize = 0;

/// Bound a diagnostic before materializing shared list references repeatedly.
fn fitsDiagnostic(ctx: *const Context, value: Value, remaining: *usize) std.mem.Allocator.Error!bool {
    try stack_guard.check();
    if (remaining.* == 0) return false;
    remaining.* -= 1;
    if (value.kind() == .string) {
        const len = ctx.intern_pool.get(value.stringIntern()).len;
        if (len > remaining.* / 2) return false;
        remaining.* -= len * 2;
    }
    if (value.kind() == .list) {
        const view = value_mod.inspectLogicalListView(ctx.list_pool.items, value) orelse return true;
        for (view.items) |child| {
            if (!try fitsDiagnostic(ctx, child, remaining)) return false;
        }
    }
    return true;
}

pub fn formatValueForArgMismatch(ctx: *const Context, value: Value) std.mem.Allocator.Error![]const u8 {
    if (inspection_depth == 0) {
        var remaining: usize = 64 * 1024;
        if (!try fitsDiagnostic(ctx, value, &remaining)) return ctx.allocator.dupe(u8, "...");
    }
    inspection_depth += 1;
    defer inspection_depth -= 1;
    const message_numbers = value_format.MessageNumbers.begin();
    defer message_numbers.end();
    return switch (value.kind()) {
        .nil => ctx.allocator.dupe(u8, "null"),
        .boolean => ctx.allocator.dupe(u8, if (value.p64Of() != 0) "true" else "false"),
        .number => formatNumberValue(ctx, value),
        .string => formatStringValue(ctx, value),
        .list => formatListValue(ctx, value),
        .color => color_format.formatColorInspect(ctx.allocator, value.colorEntry(ctx.color_pool).*) catch error.OutOfMemory,
        .callable => formatCallableValue(ctx, value),
        .module => ctx.allocator.dupe(u8, value_mod.moduleRefDisplay(ctx.intern_pool.get(value.moduleRefKey()))),
        else => ctx.allocator.dupe(u8, "()"),
    };
}

fn formatNumberValue(ctx: *const Context, value: Value) std.mem.Allocator.Error![]const u8 {
    std.debug.assert(value.kind() == .number);
    const unit_id = value.unitId(ctx.number_pool);
    const unit = if (unit_id == .none) null else ctx.intern_pool.get(unit_id);
    if (unit) |u| {
        if (try value_format.formatCompoundUnitNumber(ctx.allocator, value.asF64(ctx.number_pool), u)) |text| return text;
    }
    return value_format.formatNumberWithUnit(ctx.allocator, value.asF64(ctx.number_pool), unit) catch error.OutOfMemory;
}

fn formatStringValue(ctx: *const Context, value: Value) std.mem.Allocator.Error![]const u8 {
    std.debug.assert(value.kind() == .string);
    const raw = calc_utils.stripCalcArgMarker(ctx.intern_pool.get(value.stringIntern()));
    if (!value.stringQuoted(value_mod.empty_string_flags_pool)) return ctx.allocator.dupe(u8, raw);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(ctx.allocator);

    try out.ensureTotalCapacity(ctx.allocator, raw.len * 2 + 2);
    out.appendAssumeCapacity('"');
    for (raw) |ch| {
        if (ch == '"' or ch == '\\') out.appendAssumeCapacity('\\');
        out.appendAssumeCapacity(ch);
    }
    out.appendAssumeCapacity('"');
    return out.toOwnedSlice(ctx.allocator);
}

fn formatCallableValue(ctx: *const Context, value: Value) std.mem.Allocator.Error![]const u8 {
    std.debug.assert(value.kind() == .callable);
    const name_id = value.callableNameIntern(ctx.callable_payload_pool);
    if (name_id == .none) return ctx.allocator.dupe(u8, "()");

    const name = ctx.intern_pool.get(name_id);
    const display = if (value.callableIsMixin(ctx.callable_payload_pool)) "get-mixin" else "get-function";

    if (value.callableIsCss(ctx.callable_payload_pool)) {
        return ctx.allocator.print("{s}(\"{s}\")", .{ display, name }) catch error.OutOfMemory;
    }
    // A module member is stored as `namespace.name`; only the member name is
    // shown, written as a quoted string.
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

fn formatListValue(ctx: *const Context, value: Value) std.mem.Allocator.Error![]const u8 {
    std.debug.assert(value.kind() == .list);
    // A list is shown as meta.inspect() writes it, in parentheses unless
    // it has its own.
    const inner = try formatListInspect(ctx, value);
    // Brackets, a map's parentheses, an empty list's, and those of a list
    // of one with a trailing separator are the list's own.
    const view = value_mod.inspectLogicalListView(ctx.list_pool.items, value);
    const own = if (view) |v|
        isWrittenDivision(ctx, value) or v.bracketed or (v.is_map and v.items.len % 2 == 0) or v.items.len == 0 or
            (v.items.len == 1 and (v.separator == .comma or v.separator == .slash))
    else
        true;
    if (own) return inner;
    defer ctx.allocator.free(inner);
    return std.fmt.allocPrint(ctx.allocator, "({s})", .{inner});
}

/// A list as meta.inspect() writes it.
fn formatListInspect(ctx: *const Context, value: Value) std.mem.Allocator.Error![]const u8 {
    try stack_guard.check();
    const view = value_mod.inspectLogicalListView(ctx.list_pool.items, value) orelse return ctx.allocator.dupe(u8, "()");
    const items = view.items;

    if (view.is_map and items.len % 2 == 0) {
        return formatMapListValue(ctx, items);
    }

    if (items.len == 0) {
        return ctx.allocator.dupe(u8, if (view.bracketed) "[]" else "()");
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(ctx.allocator);

    if (items.len == 1 and (view.separator == .comma or view.separator == .slash)) {
        try out.append(ctx.allocator, if (view.bracketed) '[' else '(');
        const inner = try formatInspectItem(ctx, items[0]);
        defer ctx.allocator.free(inner);
        const needs_parens = value_mod.inspectNestedListNeedsParens(ctx.list_pool.items, items[0], view.separator);
        if (needs_parens) try out.append(ctx.allocator, '(');
        try out.appendSlice(ctx.allocator, inner);
        if (needs_parens) try out.append(ctx.allocator, ')');
        if (view.separator == .comma) {
            try out.append(ctx.allocator, ',');
        } else if (view.bracketed) {
            try out.appendSlice(ctx.allocator, " /");
        } else {
            try out.append(ctx.allocator, '/');
        }
        try out.append(ctx.allocator, if (view.bracketed) ']' else ')');
        return out.toOwnedSlice(ctx.allocator);
    }

    if (view.bracketed) try out.append(ctx.allocator, '[');
    const sep = if (isWrittenDivision(ctx, value)) "/" else value_mod.listSeparatorCssFrom(view.separator);
    for (items, 0..) |item, i| {
        if (i > 0) try out.appendSlice(ctx.allocator, sep);
        const part = try formatInspectItem(ctx, item);
        defer ctx.allocator.free(part);
        const needs_parens = !isWrittenDivision(ctx, item) and
            value_mod.inspectNestedListNeedsParens(ctx.list_pool.items, item, view.separator);
        if (needs_parens) try out.append(ctx.allocator, '(');
        try out.appendSlice(ctx.allocator, part);
        if (needs_parens) try out.append(ctx.allocator, ')');
    }
    if (view.bracketed) try out.append(ctx.allocator, ']');
    return out.toOwnedSlice(ctx.allocator);
}

/// An item of a list, written as meta.inspect() writes it.
fn formatInspectItem(ctx: *const Context, item: Value) std.mem.Allocator.Error![]const u8 {
    if (item.kind() == .list) return formatListInspect(ctx, item);
    return formatValueForArgMismatch(ctx, item);
}

fn formatMapListValue(ctx: *const Context, items: []const Value) std.mem.Allocator.Error![]const u8 {
    try stack_guard.check();
    if (items.len == 0) return ctx.allocator.dupe(u8, "()");

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(ctx.allocator);

    try out.append(ctx.allocator, '(');
    var i: usize = 0;
    var wrote_any = false;
    while (i + 1 < items.len) : (i += 2) {
        if (wrote_any) try out.appendSlice(ctx.allocator, ", ");

        const key_raw = items[i];
        const val_raw = items[i + 1];
        // Keys and values are written as meta.inspect() writes them.
        const key = try formatInspectItem(ctx, key_raw);
        defer ctx.allocator.free(key);
        const val = try formatInspectItem(ctx, val_raw);
        defer ctx.allocator.free(val);

        const wrap_key = value_mod.inspectMapListNeedsParens(ctx.list_pool.items, key_raw, .key);
        const wrap_val = value_mod.inspectMapListNeedsParens(ctx.list_pool.items, val_raw, .value);

        if (wrap_key) try out.append(ctx.allocator, '(');
        try out.appendSlice(ctx.allocator, key);
        if (wrap_key) try out.append(ctx.allocator, ')');

        try out.appendSlice(ctx.allocator, ": ");

        if (wrap_val) try out.append(ctx.allocator, '(');
        try out.appendSlice(ctx.allocator, val);
        if (wrap_val) try out.append(ctx.allocator, ')');

        wrote_any = true;
    }

    try out.append(ctx.allocator, ')');
    return out.toOwnedSlice(ctx.allocator);
}
