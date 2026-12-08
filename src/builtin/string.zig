//! sass:string builtins.
const std = @import("std");
const float_int = @import("../runtime/float_int.zig");
const shared = @import("shared.zig");
const css_utils = @import("../runtime/css_utils.zig");
const calc_utils = @import("../runtime/calc_utils.zig");

const Value = shared.Value;
const BuiltinContext = shared.BuiltinContext;
const BuiltinError = shared.BuiltinError;
const InternId = shared.InternId;

const badArity = shared.badArity;
const expectArity = shared.expectArity;
const internString = shared.internString;
const bindNamedOrPositionalArgsStrict = shared.bindNamedOrPositionalArgsStrict;
const reportArgumentTypeMismatch = shared.reportArgumentTypeMismatch;

var unique_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

/// The text of a string argument. A string value already holds its decoded
/// text (a quoted string) or its canonical identifier text (an unquoted one),
/// so string functions work on these bytes directly.
fn stringArgText(ctx: *BuiltinContext, param_name: []const u8, value: Value) BuiltinError![]const u8 {
    if (!value.isString() or value.stringIsCalculation()) return reportArgumentTypeMismatch(ctx, param_name, value, "string");
    const text = ctx.intern_pool.get(value.stringIntern());
    // The marks a calculation's text is carried with are no part of it.
    const plain = try calc_utils.textWithoutCalculationMarks(ctx.allocator, text);
    if (plain.ptr == text.ptr) return text;
    defer ctx.allocator.free(plain);
    return ctx.intern_pool.get(try ctx.intern_pool.intern(plain));
}

fn pushListWithMeta(
    ctx: *BuiltinContext,
    items: []const Value,
    separator: shared.ListSeparator,
    bracketed: bool,
) BuiltinError!Value {
    return shared.pushListWithMeta(ctx, items, separator, bracketed, false);
}

fn utf8CodepointCount(s: []const u8) usize {
    if (std.unicode.Utf8View.init(s)) |view| {
        var it = view.iterator();
        var count: usize = 0;
        while (it.nextCodepointSlice() != null) : (count += 1) {}
        return count;
    } else |_| {
        var count: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const byte_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const actual_len = if (i + byte_len > s.len) 1 else byte_len;
            count += 1;
            i += actual_len;
        }
        return count;
    }
}

fn utf8OffsetForCodepoint(s: []const u8, cp_index: usize) ?usize {
    if (std.unicode.Utf8View.init(s)) |view| {
        var it = view.iterator();
        var count: usize = 0;
        var offset: usize = 0;
        while (it.nextCodepointSlice()) |cp| {
            if (count == cp_index) return offset;
            offset += cp.len;
            count += 1;
        }
        if (count == cp_index) return offset;
        return null;
    } else |_| {
        var count: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            if (count == cp_index) return i;
            const byte_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const actual_len = if (i + byte_len > s.len) 1 else byte_len;
            i += actual_len;
            count += 1;
        }
        if (count == cp_index) return i;
        return null;
    }
}

fn parseIntIndex(ctx: *BuiltinContext, v: Value) BuiltinError!i64 {
    if (!v.isNumber()) return error.BuiltinType;
    if (v.unitId(ctx.number_pool) != .none) return error.BuiltinType;
    const raw = v.asF64(ctx.number_pool);
    if (!std.math.isFinite(raw)) return error.BuiltinType;
    const truncated = @trunc(raw);
    if (truncated != raw) return error.BuiltinType;
    return float_int.toI64(truncated) orelse error.BuiltinType;
}

/// An index argument: unitless and an int. Sass names the argument in
/// every message except `string.slice()`'s "is not an int", so the caller
/// says whether to.
fn parseIntIndexNamed(ctx: *BuiltinContext, param_name: []const u8, v: Value, name_in_int_message: bool) BuiltinError!i64 {
    if (!v.isNumber()) return reportArgumentTypeMismatch(ctx, param_name, v, "number");
    if (v.unitId(ctx.number_pool) != .none) return reportExpectedNoUnits(ctx, param_name, v);
    const whole = shared.fuzzyInt(v.asF64(ctx.number_pool)) orelse
        return shared.reportNotInt(ctx, if (name_in_int_message) param_name else null, v);
    return float_int.toI64(whole) orelse shared.reportNotInt(ctx, if (name_in_int_message) param_name else null, v);
}

fn reportExpectedNoUnits(ctx: *BuiltinContext, param_name: []const u8, v: Value) BuiltinError {
    return shared.reportArgumentMismatchPhraseExpected(ctx, param_name, v, "to have no units");
}

fn resolveIndex(len: usize, index: i64) usize {
    const slen: i64 = @intCast(len);
    // SAFETY: initialized before first read in this scope.
    var resolved: i64 = undefined;
    if (index >= 0) {
        resolved = index - 1;
    } else {
        resolved = slen + index;
    }
    if (resolved < 0) return 0;
    if (resolved > slen) return len;
    return @intCast(resolved);
}

pub fn string_index(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "string", "substring" }, 2);
    const hay_v = bound[0].?;
    const needle_v = bound[1].?;
    const hay = try stringArgText(ctx, "string", hay_v);
    const needle = try stringArgText(ctx, "substring", needle_v);
    const byte_idx = std.mem.find(u8, hay, needle) orelse return Value.nil_v;
    const cp_idx = utf8CodepointCount(hay[0..byte_idx]) + 1;
    return Value.numberUnitless(@floatFromInt(cp_idx));
}

pub fn string_insert(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "string", "insert", "index" }, 3);
    const base_v = bound[0].?;
    const ins_v = bound[1].?;
    const idx_v = bound[2].?;
    const idx = try parseIntIndexNamed(ctx, "index", idx_v, true);
    const base = try stringArgText(ctx, "string", base_v);
    const ins = try stringArgText(ctx, "insert", ins_v);

    const cp_len = utf8CodepointCount(base);
    const slen: i64 = @intCast(cp_len);
    // SAFETY: initialized before first read in this scope.
    var cp_pos_i: i64 = undefined;
    if (idx >= 0) {
        cp_pos_i = idx - 1;
    } else {
        cp_pos_i = slen + idx + 1;
    }
    if (cp_pos_i < 0) cp_pos_i = 0;
    if (cp_pos_i > slen) cp_pos_i = slen;
    const cp_pos: usize = @intCast(cp_pos_i);
    const byte_offset = utf8OffsetForCodepoint(base, cp_pos) orelse base.len;

    const out = try ctx.allocator.alloc(u8, base.len + ins.len);
    defer ctx.allocator.free(out);
    @memcpy(out[0..byte_offset], base[0..byte_offset]);
    @memcpy(out[byte_offset .. byte_offset + ins.len], ins);
    @memcpy(out[byte_offset + ins.len ..], base[byte_offset..]);

    const id = try internString(ctx, out);
    return Value.string(id, base_v.stringQuoted(ctx.string_flags_pool.items));
}

pub fn string_length(ctx: *BuiltinContext, args: []const Value) BuiltinError!Value {
    try expectArity(args, 1);
    const s = try stringArgText(ctx, "string", args[0]);
    return Value.numberUnitless(@floatFromInt(utf8CodepointCount(s)));
}

pub fn string_slice(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    if (args.len > 3) return badArity(2, args.len);
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "string", "start-at", "end-at" }, 2);
    const str_v = bound[0].?;
    const start_v = bound[1].?;
    const end_v = bound[2];
    const s = try stringArgText(ctx, "string", str_v);
    const quoted = str_v.stringQuoted(ctx.string_flags_pool.items);
    const start_raw = try parseIntIndexNamed(ctx, "start-at", start_v, false);
    const end_raw: ?i64 = if (end_v) |v| try parseIntIndexNamed(ctx, "end-at", v, false) else null;

    const cp_len = utf8CodepointCount(s);
    if (cp_len == 0) {
        const id = try internString(ctx, "");
        return Value.string(id, quoted);
    }

    var start_idx = resolveIndex(cp_len, start_raw);
    var end_idx: usize = blk: {
        if (end_raw) |raw| {
            if (raw == 0) {
                const id = try internString(ctx, "");
                return Value.string(id, quoted);
            }
            if (raw < 0) {
                const slen: i64 = @intCast(cp_len);
                if (slen + raw < 0) {
                    const id = try internString(ctx, "");
                    return Value.string(id, quoted);
                }
            }
            break :blk resolveIndex(cp_len, raw);
        }
        break :blk cp_len - 1;
    };

    if (start_idx >= cp_len) start_idx = cp_len;
    if (end_idx >= cp_len) end_idx = cp_len - 1;
    if (start_idx > end_idx) {
        const id = try internString(ctx, "");
        return Value.string(id, quoted);
    }

    const byte_start = utf8OffsetForCodepoint(s, start_idx) orelse s.len;
    const byte_end = utf8OffsetForCodepoint(s, end_idx + 1) orelse s.len;
    if (byte_start >= byte_end) {
        const id = try internString(ctx, "");
        return Value.string(id, quoted);
    }

    const id = try internString(ctx, s[byte_start..byte_end]);
    return Value.string(id, quoted);
}

fn parseSplitLimit(ctx: *BuiltinContext, v: Value) BuiltinError!usize {
    if (!v.isNumber()) return error.BuiltinType;
    if (v.unitId(ctx.number_pool) != .none) return error.BuiltinType;
    const raw = v.asF64(ctx.number_pool);
    if (!std.math.isFinite(raw)) return error.BuiltinType;
    const truncated = @trunc(raw);
    if (truncated != raw) return error.BuiltinArity;
    if (truncated < 1) return error.BuiltinArity;
    const limit = float_int.toI64(truncated) orelse return error.BuiltinArity;
    return std.math.cast(usize, limit) orelse error.BuiltinArity;
}

/// `$limit` of `string.split()`: an int of at least 1. Sass ignores its
/// unit.
fn parseSplitLimitNamed(ctx: *BuiltinContext, param_name: []const u8, v: Value) BuiltinError!usize {
    if (!v.isNumber()) return reportArgumentTypeMismatch(ctx, param_name, v, "number");
    const raw = v.asF64(ctx.number_pool);
    const whole = shared.fuzzyInt(raw) orelse return shared.reportNotInt(ctx, param_name, v);
    const limit = float_int.toI64(whole) orelse return shared.reportNotInt(ctx, param_name, v);
    if (limit < 1) return shared.reportArgumentMessage(param_name, "Must be 1 or greater, was {d}.", .{limit});
    return std.math.cast(usize, limit) orelse error.BuiltinType;
}

pub fn string_split(ctx: *BuiltinContext, args: []const Value, arg_names: []const InternId) BuiltinError!Value {
    if (args.len > 3) return badArity(2, args.len);
    const bound = try bindNamedOrPositionalArgsStrict(ctx, args, arg_names, &.{ "string", "separator", "limit" }, 2);
    const str_v = bound[0].?;
    const separator_v = bound[1].?;
    const limit_v = bound[2];
    const hay = try stringArgText(ctx, "string", str_v);
    const needle = try stringArgText(ctx, "separator", separator_v);
    const quoted = str_v.stringQuoted(ctx.string_flags_pool.items);
    const limit: ?usize = if (limit_v) |v| try parseSplitLimitNamed(ctx, "limit", v) else null;

    var parts: std.ArrayListUnmanaged(Value) = .empty;
    defer parts.deinit(ctx.allocator);

    if (needle.len == 0) {
        const cp_len = utf8CodepointCount(hay);
        var cp_i: usize = 0;
        var split_count: usize = 0;
        while (cp_i < cp_len) {
            if (limit) |lim| {
                if (split_count >= lim) {
                    const byte_start = utf8OffsetForCodepoint(hay, cp_i) orelse hay.len;
                    const id = try internString(ctx, hay[byte_start..]);
                    try parts.append(ctx.allocator, Value.string(id, quoted));
                    break;
                }
            }
            const byte_start = utf8OffsetForCodepoint(hay, cp_i) orelse hay.len;
            const byte_end = utf8OffsetForCodepoint(hay, cp_i + 1) orelse hay.len;
            const id = try internString(ctx, hay[byte_start..byte_end]);
            try parts.append(ctx.allocator, Value.string(id, quoted));
            cp_i += 1;
            split_count += 1;
        }
    } else if (hay.len != 0) {
        var start: usize = 0;
        var split_count: usize = 0;
        while (start <= hay.len) {
            if (limit) |lim| {
                if (split_count >= lim) {
                    const id = try internString(ctx, hay[start..]);
                    try parts.append(ctx.allocator, Value.string(id, quoted));
                    break;
                }
            }
            if (std.mem.findPos(u8, hay, start, needle)) |pos| {
                const id = try internString(ctx, hay[start..pos]);
                try parts.append(ctx.allocator, Value.string(id, quoted));
                start = pos + needle.len;
                split_count += 1;
            } else {
                const id = try internString(ctx, hay[start..]);
                try parts.append(ctx.allocator, Value.string(id, quoted));
                break;
            }
        }
    }

    return pushListWithMeta(ctx, parts.items, .comma, true);
}

pub fn string_to_lower(ctx: *BuiltinContext, args: []const Value) BuiltinError!Value {
    try expectArity(args, 1);
    const s = try stringArgText(ctx, "string", args[0]);
    const out = try ctx.allocator.alloc(u8, s.len);
    defer ctx.allocator.free(out);
    for (s, 0..) |c, i| {
        out[i] = std.ascii.toLower(c);
    }
    const id = try internString(ctx, out);
    return Value.string(id, args[0].stringQuoted(ctx.string_flags_pool.items));
}

pub fn string_to_upper(ctx: *BuiltinContext, args: []const Value) BuiltinError!Value {
    try expectArity(args, 1);
    const s = try stringArgText(ctx, "string", args[0]);
    const out = try ctx.allocator.alloc(u8, s.len);
    defer ctx.allocator.free(out);
    for (s, 0..) |c, i| {
        out[i] = std.ascii.toUpper(c);
    }
    const id = try internString(ctx, out);
    return Value.string(id, args[0].stringQuoted(ctx.string_flags_pool.items));
}

pub fn string_quote(ctx: *BuiltinContext, args: []const Value) BuiltinError!Value {
    try expectArity(args, 1);
    if (!args[0].isString() or args[0].stringIsCalculation()) return reportArgumentTypeMismatch(ctx, "string", args[0], "string");
    if (args[0].stringQuoted(ctx.string_flags_pool.items)) return Value.string(args[0].stringIntern(), true);
    // An unquoted string spells a private-use character as an escape; the
    // quoted string holds the character itself.
    const stored = ctx.intern_pool.get(args[0].stringIntern());
    const raw = calc_utils.stripCalcArgMarker(stored);
    const text = try css_utils.decodePrivateUseEscapes(ctx.allocator, raw);
    defer if (text.ptr != raw.ptr) ctx.allocator.free(text);
    if (text.ptr == stored.ptr) return Value.string(args[0].stringIntern(), true);
    return Value.string(try internString(ctx, text), true);
}

fn unquotedStringNeedsDeclTextPreserve(raw: []const u8) bool {
    return std.mem.indexOf(u8, raw, "calc(") != null or
        std.mem.indexOf(u8, raw, "min(") != null or
        std.mem.indexOf(u8, raw, "max(") != null or
        std.mem.indexOf(u8, raw, "clamp(") != null;
}

fn markUnquotedStringPreserve(raw: []const u8, value: Value) Value {
    // What unquote() returns is a string it computed: `&` in it stays text.
    const literal = value.withPreserveLiteralText().withPreserveAmpersand();
    return if (unquotedStringNeedsDeclTextPreserve(raw)) literal.withPreserveDeclText() else literal;
}

pub fn string_unquote(ctx: *BuiltinContext, args: []const Value) BuiltinError!Value {
    try expectArity(args, 1);
    if (!args[0].isString() or args[0].stringIsCalculation()) return reportArgumentTypeMismatch(ctx, "string", args[0], "string");
    // unquote() is a SassScript-computed string -> declaration serialize
    // plain CSS normalization (space after comma / space before !important / ' / ' in color function)
    // Add a marker to skip.
    if (!args[0].stringQuoted(ctx.string_flags_pool.items)) {
        const raw = ctx.intern_pool.get(args[0].stringIntern());
        if (std.mem.startsWith(u8, raw, calc_utils.calc_interp_marker)) {
            const unmarked = raw[calc_utils.calc_interp_marker.len..];
            if (css_utils.containsCalcFunction(unmarked)) {
                const normalized = try calc_utils.normalizeCalcInDeclValueForMarkedInterpolation(ctx.allocator, unmarked);
                defer if (normalized.ptr != unmarked.ptr) ctx.allocator.free(normalized);
                const compact = try calc_utils.trimParenEdgeWhitespace(ctx.allocator, normalized);
                defer if (compact.ptr != normalized.ptr) ctx.allocator.free(compact);
                const id = try internString(ctx, compact);
                return markUnquotedStringPreserve(compact, Value.string(id, false));
            }
        }
        return args[0].withPreserveLiteralText().withPreserveAmpersand();
    }
    const raw = ctx.intern_pool.get(args[0].stringIntern());
    return markUnquotedStringPreserve(raw, Value.string(args[0].stringIntern(), false));
}

pub fn string_unique_id(ctx: *BuiltinContext, args: []const Value) BuiltinError!Value {
    try expectArity(args, 0);
    const n = unique_counter.fetchAdd(1, .monotonic);
    var buf: [24]u8 = undefined;
    const raw = std.fmt.bufPrint(&buf, "u{x}", .{n}) catch |err| {
        std.debug.panic("string.unique-id formatting failed: {s}", .{@errorName(err)});
    };
    const id = try internString(ctx, raw);
    return Value.string(id, false);
}

test "utf8 helpers count and offsets for multibyte scalars" {
    const s = "\u{1F46D}a";
    try std.testing.expectEqual(@as(usize, 2), utf8CodepointCount(s));
    try std.testing.expectEqual(@as(?usize, 0), utf8OffsetForCodepoint(s, 0));
    try std.testing.expectEqual(@as(?usize, 4), utf8OffsetForCodepoint(s, 1));
    try std.testing.expectEqual(@as(?usize, 5), utf8OffsetForCodepoint(s, 2));
}

test "utf8 helpers fallback on invalid utf8 bytes" {
    const invalid = [_]u8{0xf0};
    try std.testing.expectEqual(@as(usize, 1), utf8CodepointCount(invalid[0..]));
    try std.testing.expectEqual(@as(?usize, 1), utf8OffsetForCodepoint(invalid[0..], 1));
}
