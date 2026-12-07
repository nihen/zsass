//! sass:list builtins.
const std = @import("std");
const float_int = @import("../runtime/float_int.zig");
const shared = @import("shared.zig");
const intern_pool_mod = @import("../runtime/intern_pool.zig");
const error_format = @import("../runtime/error_format.zig");
const deprecation_mod = @import("../runtime/deprecation.zig");
const math = @import("math.zig");

const Value = shared.Value;
const ListSeparator = shared.ListSeparator;
const InternId = shared.InternId;
const BuiltinContext = shared.BuiltinContext;
const BuiltinError = shared.BuiltinError;
const ListIndexCacheKey = shared.ListIndexCacheKey;

const badArity = shared.badArity;
const internString = shared.internString;
const valueEql = shared.valueEql;
const bindNamedOrPositionalArgsStrict = shared.bindNamedOrPositionalArgsStrict;
const identifierEq = shared.identifierEq;
const listIndexNeedleIsCacheable = shared.listIndexNeedleIsCacheable;
const reportArgumentTypeMismatch = shared.reportArgumentTypeMismatch;

fn parseListSeparatorArg(ctx: *BuiltinContext, param_name: []const u8, value: Value) BuiltinError!?ListSeparator {
    if (value.kind() != .string) return reportArgumentTypeMismatch(ctx, param_name, value, "string");
    const raw = ctx.intern_pool.get(value.stringIntern());
    if (identifierEq(raw, "auto")) return null;
    if (identifierEq(raw, "space")) return .space;
    if (identifierEq(raw, "comma")) return .comma;
    if (identifierEq(raw, "slash")) return .slash;
    return shared.reportArgumentMessage(param_name, "Must be \"space\", \"comma\", \"slash\", or \"auto\".", .{});
}

const LogicalListView = struct {
    items: []const Value,
    separator: ListSeparator,
    bracketed: bool,
    is_map: bool,
};

fn logicalListView(ctx: *BuiltinContext, value: Value) ?LogicalListView {
    if (value.kind() != .list) return null;
    const items = ctx.list_pool.items[value.listHandle()];
    if (value.listBracketed(ctx.list_meta_pool.items) and value.listComma(ctx.list_meta_pool.items) and items.len == 1 and items[0].kind() == .list and !items[0].listBracketed(ctx.list_meta_pool.items) and !items[0].listIsMap(ctx.list_meta_pool.items)) {
        const inner_items = ctx.list_pool.items[items[0].listHandle()];
        return .{
            .items = inner_items,
            .separator = items[0].listSeparator(ctx.list_meta_pool.items),
            .bracketed = true,
            .is_map = false,
        };
    }
    return .{
        .items = items,
        .separator = value.listSeparator(ctx.list_meta_pool.items),
        .bracketed = value.listBracketed(ctx.list_meta_pool.items),
        .is_map = value.listIsMap(ctx.list_meta_pool.items),
    };
}

fn listAutoSeparatorCandidate(ctx: *BuiltinContext, value: Value) ?ListSeparator {
    const view = logicalListView(ctx, value) orelse return null;
    if (view.is_map) return if (view.items.len == 0) null else .comma;
    if (view.separator == .undecided) return null;
    return view.separator;
}

const pushListWithMeta = shared.pushListWithMeta;

fn pushPairList(ctx: *BuiltinContext, key: Value, value: Value) BuiltinError!Value {
    var pair: [2]Value = .{ key, value };
    return pushListWithMeta(ctx, pair[0..], .space, false, false);
}

fn appendListLikeItems(ctx: *BuiltinContext, out: *std.ArrayListUnmanaged(Value), value: Value) BuiltinError!void {
    if (logicalListView(ctx, value)) |view| {
        if (view.is_map) {
            var i: usize = 0;
            while (i + 1 < view.items.len) : (i += 2) {
                try out.append(ctx.allocator, try pushPairList(ctx, view.items[i], view.items[i + 1]));
            }
        } else {
            try out.appendSlice(ctx.allocator, view.items);
        }
        return;
    }
    switch (value.kind()) {
        .nil => {},
        else => try out.append(ctx.allocator, value),
    }
}

fn listEntryLen(ctx: *BuiltinContext, value: Value) usize {
    const view = logicalListView(ctx, value) orelse return 1;
    return if (view.is_map) view.items.len / 2 else view.items.len;
}

fn listItemTruthy(value: Value) bool {
    if (value.kind() == .nil) return false;
    if (value.kind() == .boolean) return value.p64Of() != 0;
    return true;
}

fn parseListIndexArg(ctx: *BuiltinContext, param_name: []const u8, value: Value) BuiltinError!i64 {
    if (value.kind() != .number) return reportArgumentTypeMismatch(ctx, param_name, value, "number");
    try shared.warnIgnoredUnit(ctx, param_name, value);
    const raw = value.asF64(ctx.number_pool);
    const whole = shared.fuzzyInt(raw) orelse return shared.reportNotInt(ctx, param_name, value);
    const idx = float_int.toI64(whole) orelse return shared.reportNotInt(ctx, param_name, value);
    if (idx == 0) return shared.reportArgumentMessage(param_name, "List index may not be 0.", .{});
    return idx;
}

fn reportInvalidListIndex(param_name: []const u8, index: i64, list_len: usize) BuiltinError {
    var buf: [192]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "${s}: Invalid index {d} for a list with {d} elements.", .{ param_name, index, list_len }) catch return error.BuiltinType;
    error_format.setContextMessage(msg);
    return error.BuiltinType;
}

/// Minimum compatibility equivalent to Legacy `Value.withoutSlash()`:
/// Revert the unpreserved `1/2`-derived slash-list (two-element unitless number) to number.
/// Note: Since there is currently no strict identifier for explicit `list.slash(1, 2)` on Value,
/// Limit the target to slash-free argument edges observed in core spec.
fn coerceSlashFreeNumberishTopLevel(ctx: *BuiltinContext, value: Value) Value {
    if (value.kind() != .list) return value;
    if (!value.listSlash(ctx.list_meta_pool.items) or value.listBracketed(ctx.list_meta_pool.items) or value.listComma(ctx.list_meta_pool.items) or value.listIsMap(ctx.list_meta_pool.items)) return value;
    // One `list.slash()` made is a list.
    if (value.listFromBuiltinSlash()) return value;

    const items = ctx.list_pool.items[value.listHandle()];
    if (items.len != 2) return value;
    if (items[0].kind() != .number or items[1].kind() != .number) return value;
    if (items[0].unitId(ctx.number_pool) != .none or items[1].unitId(ctx.number_pool) != .none) return value;

    return Value.numberUnitless(items[0].asF64(ctx.number_pool) / items[1].asF64(ctx.number_pool));
}

fn resolveOneBasedListIndex(len: usize, raw_idx: i64) ?usize {
    if (raw_idx == 0) return null;
    var resolved = raw_idx;
    if (resolved < 0) resolved = @as(i64, @intCast(len)) + resolved + 1;
    if (resolved <= 0 or resolved > len) return null;
    return @intCast(resolved - 1);
}

/// Lists shorter than this are copied on append; the reuse pays off only
/// for lists built up item by item.
const append_reuse_min_len = 16;

/// `list.append` for a plain list, without copying its items when the list
/// was itself made by `list.append` and nothing has appended to it since.
/// Item slices stay immutable: the new item goes into room past the end of
/// every existing list that shares the storage. Null when the reuse does
/// not apply.
fn appendReusingTail(
    ctx: *BuiltinContext,
    list_value: Value,
    new_value: Value,
    separator: ListSeparator,
    bracketed: bool,
) BuiltinError!?Value {
    const tails = ctx.list_append_tails orelse return null;
    if (list_value.kind() != .list or list_value.listIsMap(ctx.list_meta_pool.items)) return null;
    const handle = list_value.listHandle();
    const items = ctx.list_pool.items[handle];
    const view = logicalListView(ctx, list_value) orelse return null;
    // A bracketed list that wraps another one shows that one's items.
    if (view.items.ptr != items.ptr or view.items.len != items.len) return null;
    if (items.len < append_reuse_min_len) return null;

    var buf: []Value = &.{};
    var fresh = false;
    const query = ctx.list_parent_sel_none_query;
    if (tails.fetchRemove(handle)) |kv| {
        if (kv.value.buf.ptr == items.ptr and kv.value.used == items.len and kv.value.used < kv.value.buf.len) {
            buf = kv.value.buf;
        }
    }
    if (buf.len == 0) {
        buf = try ctx.allocator.alloc(Value, items.len * 2);
        @memcpy(buf[0..items.len], items);
        fresh = true;
    }
    errdefer if (fresh) ctx.allocator.free(buf);
    buf[items.len] = new_value;
    const slice = buf[0 .. items.len + 1];

    const new_handle: u32 = @intCast(ctx.list_pool.items.len);
    try ctx.list_pool.append(ctx.allocator, slice);
    errdefer _ = ctx.list_pool.pop();
    if (fresh or query == null) {
        try shared.maybeNoteListParentSelNoneHook(ctx, new_handle, slice);
    } else if (query.?(ctx.vm, handle)) {
        // Every earlier item is known to hold no `&`, so the new one decides.
        try shared.maybeNoteListParentSelNoneHook(ctx, new_handle, slice[items.len..]);
    }
    // Losing the entry only means the next append copies.
    tails.put(ctx.allocator, new_handle, .{ .buf = buf, .used = slice.len }) catch {};
    return Value.listWithMeta(new_handle, separator, bracketed, false);
}

pub fn list_append(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    if (args.len > 3) return badArity(2, args.len);
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "list", "val", "separator" }, 2);
    const list_value = bound[0].?;
    const new_value = bound[1].?;

    const view = logicalListView(ctx, list_value);
    var separator: ListSeparator = if (view) |v|
        (if (v.is_map)
            (if (v.items.len == 0) .space else .comma)
        else switch (v.separator) {
            .undecided => .space,
            else => v.separator,
        })
    else
        .space;
    const bracketed = if (view) |v| !v.is_map and v.bracketed else false;
    if (bound[2]) |separator_value| {
        if (try parseListSeparatorArg(ctx, "separator", separator_value)) |sep| separator = sep;
    }
    if (try appendReusingTail(ctx, list_value, new_value, separator, bracketed)) |reused| return reused;

    var appended: std.ArrayListUnmanaged(Value) = .empty;
    defer appended.deinit(ctx.allocator);
    try appendListLikeItems(ctx, &appended, list_value);
    try appended.append(ctx.allocator, new_value);
    return pushListWithMeta(ctx, appended.items, separator, bracketed, false);
}

pub fn list_index(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "list", "value" }, 2);
    const list_value = bound[0].?;
    const needle = bound[1].?;
    if (logicalListView(ctx, list_value)) |view| {
        if (view.is_map) {
            var i: usize = 0;
            var pair_index: usize = 0;
            while (i + 1 < view.items.len) : (i += 2) {
                const pair = try pushPairList(ctx, view.items[i], view.items[i + 1]);
                if (valueEql(ctx, pair, needle)) return Value.numberUnitless(@floatFromInt(pair_index + 1));
                pair_index += 1;
            }
            return Value.nil_v;
        }
        const cache_key = if (ctx.list_index_cache != null and list_value.kind() == .list and listIndexNeedleIsCacheable(needle))
            ListIndexCacheKey{
                .list_handle = list_value.listHandle(),
                .needle_kind = @backingInt(needle.kind()),
                .needle_p32 = needle.p32Of(),
                .needle_p64 = needle.p64Of(),
            }
        else
            null;
        if (cache_key) |key| {
            if (ctx.list_index_cache.?.get(key)) |cached| return cached;
        }
        for (view.items, 0..) |it, i| {
            if (valueEql(ctx, it, needle)) {
                const out = Value.numberUnitless(@floatFromInt(i + 1));
                if (cache_key) |key| try ctx.list_index_cache.?.put(ctx.allocator, key, out);
                return out;
            }
        }
        if (cache_key) |key| try ctx.list_index_cache.?.put(ctx.allocator, key, Value.nil_v);
        return Value.nil_v;
    }
    if (valueEql(ctx, list_value, needle)) return Value.numberUnitless(1);
    return Value.nil_v;
}

pub fn list_join(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    if (args.len > 4) return badArity(2, args.len);
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "list1", "list2", "separator", "bracketed" }, 2);
    const list1_raw = bound[0].?;
    const list2_raw = bound[1].?;
    const list1 = coerceSlashFreeNumberishTopLevel(ctx, list1_raw);
    const list2 = coerceSlashFreeNumberishTopLevel(ctx, list2_raw);

    var joined: std.ArrayListUnmanaged(Value) = .empty;
    defer joined.deinit(ctx.allocator);
    try appendListLikeItems(ctx, &joined, list1);
    try appendListLikeItems(ctx, &joined, list2);

    const separator = blk: {
        if (bound[2]) |separator_value| {
            if (try parseListSeparatorArg(ctx, "separator", separator_value)) |sep| break :blk sep;
        }
        if (listAutoSeparatorCandidate(ctx, list1)) |sep| break :blk sep;
        break :blk listAutoSeparatorCandidate(ctx, list2) orelse .space;
    };

    var bracketed = list1.kind() == .list and list1.listBracketed(ctx.list_meta_pool.items);
    if (bound[3]) |bracketed_value| {
        if (bracketed_value.kind() == .string and identifierEq(ctx.intern_pool.get(bracketed_value.stringIntern()), "auto")) {
            // keep default from the first list
        } else {
            bracketed = listItemTruthy(bracketed_value);
        }
    }

    const out = try joined.toOwnedSlice(ctx.allocator);
    const handle: u32 = @intCast(ctx.list_pool.items.len);
    {
        errdefer ctx.allocator.free(out);
        try ctx.list_pool.append(ctx.allocator, out);
    }
    errdefer {
        _ = ctx.list_pool.pop();
        ctx.allocator.free(out);
    }
    try shared.maybeNoteListParentSelNoneHook(ctx, handle, out);
    return Value.listWith(handle, separator, bracketed);
}

const ZipExpandedEntry = struct {
    items: []const Value,
};

fn mapZipPairsInArena(
    ctx: *BuiltinContext,
    allocator: std.mem.Allocator,
    items: []const Value,
) BuiltinError![]Value {
    const pair_count = items.len / 2;
    const mapped = try allocator.alloc(Value, pair_count);
    var i: usize = 0;
    var pair_index: usize = 0;
    while (i + 1 < items.len) : (i += 2) {
        mapped[pair_index] = try pushPairList(ctx, items[i], items[i + 1]);
        pair_index += 1;
    }
    return mapped;
}

fn scalarZipSliceInArena(allocator: std.mem.Allocator, value: Value) BuiltinError![]Value {
    const owned = try allocator.alloc(Value, 1);
    owned[0] = value;
    return owned;
}

fn allocZipRow(ctx: *BuiltinContext, expanded: []const ZipExpandedEntry, row_index: usize) BuiltinError![]Value {
    const nested = try ctx.allocator.alloc(Value, expanded.len);
    for (expanded, 0..) |entry, j| {
        nested[j] = entry.items[row_index];
    }
    return nested;
}

pub fn list_length(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{"list"}, 1);
    const list_value = bound[0].?;
    if (list_value.kind() != .list) return Value.numberUnitless(1);
    return Value.numberUnitless(@floatFromInt(listEntryLen(ctx, list_value)));
}

pub fn list_nth(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "list", "n" }, 2);
    const list_value = bound[0].?;
    const index_value = bound[1].?;
    const idx = try parseListIndexArg(ctx, "n", index_value);

    if (list_value.kind() != .list) {
        if (idx == 1 or idx == -1) return coerceSlashFreeNumberishTopLevel(ctx, list_value);
        return reportInvalidListIndex("n", idx, 1);
    }

    const view = logicalListView(ctx, list_value).?;
    if (view.is_map) {
        const resolved_pair = resolveOneBasedListIndex(view.items.len / 2, idx) orelse return reportInvalidListIndex("n", idx, view.items.len / 2);
        return pushPairList(ctx, view.items[resolved_pair * 2], view.items[resolved_pair * 2 + 1]);
    }

    const resolved = resolveOneBasedListIndex(view.items.len, idx) orelse return reportInvalidListIndex("n", idx, view.items.len);
    const item = view.items[resolved];
    const out = coerceSlashFreeNumberishTopLevel(ctx, item);
    // A division a list without commas keeps as written is one when it is
    // taken out.
    if (!list_value.listComma(ctx.list_meta_pool.items) and isWrittenDivision(ctx, item)) try warnSlashDivOfItem(ctx, item);
    return out;
}

/// Two numbers with a slash between them as written, not `list.slash()`.
fn isWrittenDivision(ctx: *BuiltinContext, item: Value) bool {
    const meta = ctx.list_meta_pool.items;
    if (item.kind() != .list or !item.listSlash(meta) or item.listBracketed(meta) or item.listIsMap(meta) or item.listFromBuiltinSlash()) return false;
    const items = ctx.list_pool.items[item.listHandle()];
    if (items.len < 2) return false;
    for (items) |v| if (v.kind() != .number) return false;
    return true;
}

fn warnSlashDivOfItem(ctx: *BuiltinContext, item: Value) BuiltinError!void {
    const opts = ctx.deprecation_opts orelse return;
    if (!deprecation_mod.mayReport(opts, .slash_div)) return;
    const items = ctx.list_pool.items[item.listHandle()];
    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();
    const w = &aw.writer;
    w.writeAll("Using / for division is deprecated and will be removed in Dart Sass 2.0.0.\n\nRecommendation: ") catch return error.OutOfMemory;
    // Numbers before the last are divided first.
    for (0..items.len - 1) |_| w.writeAll("math.div(") catch return error.OutOfMemory;
    for (items, 0..) |v, i| {
        const text = try math.numberTextForMessage(ctx, v);
        defer ctx.allocator.free(text);
        w.writeAll(text) catch return error.OutOfMemory;
        if (i > 0) w.writeByte(')') catch return error.OutOfMemory;
        if (i + 1 < items.len) w.writeAll(", ") catch return error.OutOfMemory;
    }
    w.writeAll("\n\nMore info and automated migrator: https://sass-lang.com/d/slash-div") catch return error.OutOfMemory;
    const msg = aw.written();
    deprecation_mod.emitDeprecation(opts, .slash_div, msg, "", 0, 0) catch return error.SassError;
}

pub fn list_set_nth(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "list", "n", "value" }, 3);
    const list_value = bound[0].?;
    const index_value = bound[1].?;
    const new_value = bound[2].?;
    const idx = try parseListIndexArg(ctx, "n", index_value);

    if (list_value.kind() != .list) {
        if (idx != 1 and idx != -1) return reportInvalidListIndex("n", idx, 1);
        const nl = try ctx.allocator.alloc(Value, 1);
        nl[0] = new_value;
        const h_single: u32 = @intCast(ctx.list_pool.items.len);
        {
            errdefer ctx.allocator.free(nl);
            try ctx.list_pool.append(ctx.allocator, nl);
        }
        errdefer {
            _ = ctx.list_pool.pop();
            ctx.allocator.free(nl);
        }
        try shared.maybeNoteListParentSelNoneHook(ctx, h_single, nl);
        return Value.listWithSpace(h_single, false);
    }

    const view = logicalListView(ctx, list_value).?;
    if (view.is_map) {
        const resolved_pair = resolveOneBasedListIndex(view.items.len / 2, idx) orelse return reportInvalidListIndex("n", idx, view.items.len / 2);
        var out: std.ArrayListUnmanaged(Value) = .empty;
        defer out.deinit(ctx.allocator);
        var i: usize = 0;
        var pair_index: usize = 0;
        while (i + 1 < view.items.len) : (i += 2) {
            if (pair_index == resolved_pair) {
                try out.append(ctx.allocator, new_value);
            } else {
                try out.append(ctx.allocator, try pushPairList(ctx, view.items[i], view.items[i + 1]));
            }
            pair_index += 1;
        }
        return pushListWithMeta(ctx, out.items, .comma, false, false);
    }

    const resolved = resolveOneBasedListIndex(view.items.len, idx) orelse return reportInvalidListIndex("n", idx, view.items.len);
    const nl = try ctx.allocator.alloc(Value, view.items.len);
    @memcpy(nl, view.items);
    nl[resolved] = new_value;
    const h: u32 = @intCast(ctx.list_pool.items.len);
    {
        errdefer ctx.allocator.free(nl);
        try ctx.list_pool.append(ctx.allocator, nl);
    }
    errdefer {
        _ = ctx.list_pool.pop();
        ctx.allocator.free(nl);
    }
    try shared.maybeNoteListParentSelNoneHook(ctx, h, nl);
    return Value.listWith(h, view.separator, view.bracketed);
}

pub fn list_slash(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    var positional: usize = 0;
    for (0..args.len) |i| {
        if (i >= arg_names.len or arg_names[i] == .none) positional += 1;
    }
    if (positional < 2) {
        error_format.setContextMessage("At least two elements are required.");
        return error.BuiltinArity;
    }
    const named_len = @min(arg_names.len, args.len);
    for (arg_names[0..named_len]) |name_id| {
        if (name_id != .none) return error.BuiltinArity;
    }
    const nl = try ctx.allocator.dupe(Value, args);
    const h: u32 = @intCast(ctx.list_pool.items.len);
    {
        errdefer ctx.allocator.free(nl);
        try ctx.list_pool.append(ctx.allocator, nl);
    }
    errdefer {
        _ = ctx.list_pool.pop();
        ctx.allocator.free(nl);
    }
    try shared.maybeNoteListParentSelNoneHook(ctx, h, nl);
    return Value.listWithSlash(h, false).withBuiltinSlashList();
}

pub fn list_zip(ctx: *BuiltinContext, args: []const Value) BuiltinError!Value {
    if (args.len == 0) {
        const empty: [0]Value = .{};
        return pushListWithMeta(ctx, empty[0..], .comma, false, false);
    }

    var scratch = std.heap.ArenaAllocator.init(ctx.allocator);
    defer scratch.deinit();
    const scratch_alloc = scratch.allocator();

    var expanded: std.ArrayListUnmanaged(ZipExpandedEntry) = .empty;
    defer expanded.deinit(scratch_alloc);
    try expanded.ensureTotalCapacity(scratch_alloc, args.len);

    for (args) |arg| {
        if (logicalListView(ctx, arg)) |view| {
            if (view.is_map) {
                const mapped = try mapZipPairsInArena(ctx, scratch_alloc, view.items);
                expanded.appendAssumeCapacity(.{ .items = mapped });
            } else {
                expanded.appendAssumeCapacity(.{ .items = view.items });
            }
        } else {
            const owned = try scalarZipSliceInArena(scratch_alloc, arg);
            expanded.appendAssumeCapacity(.{ .items = owned });
        }
    }

    var min_len: usize = expanded.items[0].items.len;
    for (expanded.items[1..]) |entry| {
        if (entry.items.len < min_len) min_len = entry.items.len;
    }

    const outer = try ctx.allocator.alloc(Value, min_len);
    const start_pool_len = ctx.list_pool.items.len;
    // After this point any failure must roll the pool back to its prior
    // state -- otherwise nested rows we appended below would dangle once
    // `outer` itself fails to land or the final hook errors out.
    errdefer {
        while (ctx.list_pool.items.len > start_pool_len) {
            const popped = ctx.list_pool.pop().?;
            ctx.allocator.free(popped);
        }
    }
    {
        errdefer ctx.allocator.free(outer);
        for (0..min_len) |i| {
            const nested = try allocZipRow(ctx, expanded.items, i);
            {
                errdefer ctx.allocator.free(nested);
                try ctx.list_pool.append(ctx.allocator, nested);
            }
            const nested_h: u32 = @intCast(ctx.list_pool.items.len - 1);
            try shared.maybeNoteListParentSelNoneHook(ctx, nested_h, nested);
            outer[i] = Value.listWithSpace(nested_h, false);
        }
    }

    const h: u32 = @intCast(ctx.list_pool.items.len);
    {
        errdefer ctx.allocator.free(outer);
        try ctx.list_pool.append(ctx.allocator, outer);
    }
    // `outer` is now the most recent entry in the pool; the outer
    // `errdefer` above will pop+free it (along with every nested row)
    // if the hook call fails.
    try shared.maybeNoteListParentSelNoneHook(ctx, h, outer);
    return Value.listWithComma(h, false);
}

pub fn list_is_bracketed(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{"list"}, 1);
    const list_value = bound[0].?;
    if (list_value.kind() != .list) return Value.false_v;
    return if (list_value.listBracketed(ctx.list_meta_pool.items)) Value.true_v else Value.false_v;
}

pub fn list_separator(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{"list"}, 1);
    const list_value = bound[0].?;
    const sep_name = blk: {
        if (list_value.kind() != .list) break :blk "space";
        const view = logicalListView(ctx, list_value).?;
        if (view.is_map) {
            break :blk if (view.items.len == 0) "space" else "comma";
        }
        break :blk switch (view.separator) {
            .comma => "comma",
            .slash => "slash",
            .space => "space",
            .undecided => "space",
        };
    };
    const id = try internString(ctx, sep_name);
    return Value.string(id, false);
}

const testing = std.testing;
const InternPool = intern_pool_mod.InternPool;
const ColorPool = shared.ColorPool;

const ListTestHarness = struct {
    allocator: std.mem.Allocator,
    intern_pool: InternPool,
    list_pool: std.ArrayListUnmanaged([]Value),
    color_pool: ColorPool,
    number_pool: shared.NumberPool,
    callable_payload_pool: shared.CallablePayloadPool,
    list_meta_pool: shared.ListMetaPool,
    string_flags_pool: shared.StringFlagsPool,
    random_state: u64,

    fn init(allocator: std.mem.Allocator) !ListTestHarness {
        return .{
            .allocator = allocator,
            .intern_pool = try InternPool.init(allocator),
            .list_pool = .empty,
            .color_pool = .empty,
            .number_pool = .empty,
            .callable_payload_pool = .empty,
            .list_meta_pool = .empty,
            .string_flags_pool = .empty,
            .random_state = 0x1234_5678_9abc_def0,
        };
    }

    fn deinit(self: *ListTestHarness) void {
        for (self.list_pool.items) |items| self.allocator.free(items);
        self.list_pool.deinit(self.allocator);
        self.color_pool.deinit(self.allocator);
        self.number_pool.deinit(self.allocator);
        self.callable_payload_pool.deinit(self.allocator);
        self.list_meta_pool.deinit(self.allocator);
        self.string_flags_pool.deinit(self.allocator);
        self.intern_pool.deinit(self.allocator);
    }

    fn context(self: *ListTestHarness) BuiltinContext {
        return .{
            .allocator = self.allocator,
            .intern_pool = &self.intern_pool,
            .list_pool = &self.list_pool,
            .color_pool = &self.color_pool,
            .number_pool = &self.number_pool,
            .callable_payload_pool = &self.callable_payload_pool,
            .list_meta_pool = &self.list_meta_pool,
            .string_flags_pool = &self.string_flags_pool,
            .random_state = &self.random_state,
            .vm = @ptrFromInt(1),
        };
    }
};

fn pushTestList(ctx: *BuiltinContext, items: []const Value, separator: ListSeparator) !Value {
    const handle: u32 = @intCast(ctx.list_pool.items.len);
    const owned = try ctx.allocator.dupe(Value, items);
    try ctx.list_pool.append(ctx.allocator, owned);
    return Value.listWithMeta(handle, separator, false, false);
}

test "list.join coerces slash-free rest-like slash lists" {
    var harness = try ListTestHarness.init(testing.allocator);
    defer harness.deinit();

    var ctx = harness.context();

    const slash_a_items = [_]Value{ Value.numberUnitless(1), Value.numberUnitless(2) };
    const slash_b_items = [_]Value{ Value.numberUnitless(3), Value.numberUnitless(4) };
    const slash_a = try pushTestList(&ctx, slash_a_items[0..], .slash);
    const slash_b = try pushTestList(&ctx, slash_b_items[0..], .slash);

    const args = [_]Value{ slash_a, slash_b };
    const names = [_]InternId{ .none, .none };
    const result = try list_join(&ctx, args[0..], names[0..]);

    try testing.expectEqual(@as(u8, @backingInt(ListSeparator.space)), @as(u8, @backingInt(result.listSeparator(ctx.list_meta_pool.items))));
    const out_items = ctx.list_pool.items[result.listHandle()];
    try testing.expectEqual(@as(usize, 2), out_items.len);
    try testing.expectEqual(.number, out_items[0].kind());
    try testing.expectEqual(.number, out_items[1].kind());
    try testing.expectApproxEqAbs(@as(f64, 0.5), out_items[0].asF64(ctx.number_pool), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.75), out_items[1].asF64(ctx.number_pool), 1e-12);
}

test "list.nth coerces slash-free slash-list element" {
    var harness = try ListTestHarness.init(testing.allocator);
    defer harness.deinit();

    var ctx = harness.context();

    const slash_items = [_]Value{ Value.numberUnitless(1), Value.numberUnitless(2) };
    const slash_val = try pushTestList(&ctx, slash_items[0..], .slash);
    const outer_items = [_]Value{ slash_val, Value.numberUnitless(3) };
    const outer = try pushTestList(&ctx, outer_items[0..], .space);

    const args = [_]Value{ outer, Value.numberUnitless(1) };
    const names = [_]InternId{ .none, .none };
    const result = try list_nth(&ctx, args[0..], names[0..]);

    try testing.expectEqual(.number, result.kind());
    try testing.expectApproxEqAbs(@as(f64, 0.5), result.asF64(ctx.number_pool), 1e-12);
}
