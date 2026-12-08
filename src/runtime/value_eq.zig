const std = @import("std");
const stack_guard = @import("stack_guard.zig");
const color_mod = @import("../color/color.zig");
const value_mod = @import("value.zig");
const intern_pool_mod = @import("intern_pool.zig");
const calc_utils = @import("calc_utils.zig");
const units = @import("units.zig");

pub const Value = value_mod.Value;
const ColorPool = value_mod.ColorPool;
const InternPool = intern_pool_mod.InternPool;

/// The text two strings are compared by. A string value already holds its
/// decoded text, so this is the stored text without the calculation marker.
fn comparableStringBytes(pool: *InternPool, v: Value) []const u8 {
    return calc_utils.stripCalcArgMarker(pool.get(v.stringIntern()));
}

fn comparableStringsEqualFast(pool: *InternPool, a: Value, b: Value) ?bool {
    const raw_a = calc_utils.stripCalcArgMarker(pool.get(a.stringIntern()));
    const raw_b = calc_utils.stripCalcArgMarker(pool.get(b.stringIntern()));
    if ((!a.stringQuoted(value_mod.empty_string_flags_pool) and std.mem.indexOf(u8, raw_a, "calc(") != null) or
        (!b.stringQuoted(value_mod.empty_string_flags_pool) and std.mem.indexOf(u8, raw_b, "calc(") != null))
        return null;

    // Strings compare as their stored text. This is hot in large map/list
    // equality checks where many distinct InternIds carry identical bytes.
    if (raw_a.len != raw_b.len) return false;
    return std.mem.eql(u8, raw_a, raw_b);
}

fn normalizedCalcStringEqual(alloc: std.mem.Allocator, raw_a: []const u8, raw_b: []const u8) ?bool {
    if (std.mem.indexOf(u8, raw_a, "calc(") == null and std.mem.indexOf(u8, raw_b, "calc(") == null) return null;
    const norm_a = calc_utils.normalizeCalcInDeclValueForMarkedInterpolation(alloc, raw_a) catch return null;
    defer if (!calc_utils.sameSliceStorage(norm_a, raw_a)) alloc.free(norm_a);
    const norm_b = calc_utils.normalizeCalcInDeclValueForMarkedInterpolation(alloc, raw_b) catch return null;
    defer if (!calc_utils.sameSliceStorage(norm_b, raw_b)) alloc.free(norm_b);
    return std.mem.eql(u8, norm_a, norm_b);
}

const convertComparableUnitValueRuntime = units.convertComparableUnitCi;

fn numberEq(pool: *InternPool, number_pool: *value_mod.NumberPool, a: Value, b: Value) bool {
    std.debug.assert(a.kind() == .number and b.kind() == .number);
    const ua = a.unitId(number_pool);
    const ub = b.unitId(number_pool);
    if (ua == ub) {
        return std.math.approxEqAbs(f64, a.asF64(number_pool), b.asF64(number_pool), 1e-11);
    }
    if (ua == .none or ub == .none) return false;

    const ua_text = pool.get(ua);
    const ub_text = pool.get(ub);
    if (convertComparableUnitValueRuntime(b.asF64(number_pool), ub_text, ua_text)) |converted| {
        return std.math.approxEqAbs(f64, a.asF64(number_pool), converted, 1e-9);
    }
    if (convertComparableUnitValueRuntime(a.asF64(number_pool), ua_text, ub_text)) |converted| {
        return std.math.approxEqAbs(f64, converted, b.asF64(number_pool), 1e-9);
    }
    return false;
}

fn colorEqApprox(color_pool: *const ColorPool, a: Value, b: Value) bool {
    std.debug.assert(a.kind() == .color and b.kind() == .color);
    const ae = a.colorEntry(color_pool);
    const be = b.colorEntry(color_pool);

    if (ae.space == be.space) {
        if (ae.missing != be.missing) return false;
        return std.math.approxEqAbs(f64, ae.channels[0], be.channels[0], 1e-6) and
            std.math.approxEqAbs(f64, ae.channels[1], be.channels[1], 1e-6) and
            std.math.approxEqAbs(f64, ae.channels[2], be.channels[2], 1e-6) and
            std.math.approxEqAbs(f64, ae.channels[3], be.channels[3], 1e-6);
    }

    if (value_mod.isLegacyColorSpace(ae.space) and value_mod.isLegacyColorSpace(be.space)) {
        const a0 = if ((ae.missing & 0x1) != 0) 0.0 else ae.channels[0];
        const a1 = if ((ae.missing & 0x2) != 0) 0.0 else ae.channels[1];
        const a2 = if ((ae.missing & 0x4) != 0) 0.0 else ae.channels[2];
        const a3 = if ((ae.missing & 0x8) != 0) 0.0 else ae.channels[3];
        const b0 = if ((be.missing & 0x1) != 0) 0.0 else be.channels[0];
        const b1 = if ((be.missing & 0x2) != 0) 0.0 else be.channels[1];
        const b2 = if ((be.missing & 0x4) != 0) 0.0 else be.channels[2];
        const b3 = if ((be.missing & 0x8) != 0) 0.0 else be.channels[3];
        const ca = color_mod.Color.init(
            a0,
            a1,
            a2,
            a3,
            ae.space,
        );
        const cb = color_mod.Color.init(
            b0,
            b1,
            b2,
            b3,
            be.space,
        );
        const as = if (ae.space == .srgb) ca else color_mod.convert(ca, .srgb);
        const bs = if (be.space == .srgb) cb else color_mod.convert(cb, .srgb);
        return std.math.approxEqAbs(f64, as.channels[0], bs.channels[0], 1e-6) and
            std.math.approxEqAbs(f64, as.channels[1], bs.channels[1], 1e-6) and
            std.math.approxEqAbs(f64, as.channels[2], bs.channels[2], 1e-6) and
            std.math.approxEqAbs(f64, as.channels[3], bs.channels[3], 1e-6);
    }

    return false;
}

fn namedColorLiteralEqColor(pool: *InternPool, color_pool: *const ColorPool, named: Value, color_value: Value) bool {
    std.debug.assert(named.kind() == .string and color_value.kind() == .color);
    if (!named.stringNamedColorLiteral(value_mod.empty_string_flags_pool) or named.stringQuoted(value_mod.empty_string_flags_pool)) return false;
    const raw_name = calc_utils.stripCalcArgMarker(pool.get(named.stringIntern()));
    const parsed = color_mod.lookupNamedColor(raw_name) orelse return false;

    const lhs = color_mod.Color.init(
        parsed.r / 255.0,
        parsed.g / 255.0,
        parsed.b / 255.0,
        parsed.a,
        .srgb,
    );

    const entry = color_value.colorEntry(color_pool);
    const c0 = if ((entry.missing & 0x1) != 0) 0.0 else entry.channels[0];
    const c1 = if ((entry.missing & 0x2) != 0) 0.0 else entry.channels[1];
    const c2 = if ((entry.missing & 0x4) != 0) 0.0 else entry.channels[2];
    const c3 = if ((entry.missing & 0x8) != 0) 0.0 else entry.channels[3];
    const rhs_src = color_mod.Color.init(c0, c1, c2, c3, entry.space);
    const rhs = if (entry.space == .srgb) rhs_src else color_mod.convert(rhs_src, .srgb);

    return std.math.approxEqAbs(f64, lhs.channels[0], rhs.channels[0], 1e-6) and
        std.math.approxEqAbs(f64, lhs.channels[1], rhs.channels[1], 1e-6) and
        std.math.approxEqAbs(f64, lhs.channels[2], rhs.channels[2], 1e-6) and
        std.math.approxEqAbs(f64, lhs.channels[3], rhs.channels[3], 1e-6);
}

fn mapListsEqual(env: anytype, a_items: []const Value, b_items: []const Value) bool {
    if (a_items.len != b_items.len or (a_items.len % 2) != 0) return false;
    var i: usize = 0;
    while (i + 1 < a_items.len) : (i += 2) {
        // Each pair is looked up among all pairs of the other map.
        if (!stack_guard.chargeWork(b_items.len / 2)) return false;
        var found = false;
        var j: usize = 0;
        while (j + 1 < b_items.len) : (j += 2) {
            if (valueEqInner(env, a_items[i], b_items[j]) and valueEqInner(env, a_items[i + 1], b_items[j + 1])) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

fn valueEqInner(env: anytype, a: Value, b: Value) bool {
    if (stack_guard.overflowed()) return false;
    if (a.kind() != b.kind()) {
        if (a.kind() == .string and b.kind() == .color) {
            const color_pool = env.colorPool() orelse return false;
            return namedColorLiteralEqColor(env.pool(), color_pool, a, b);
        }
        if (a.kind() == .color and b.kind() == .string) {
            const color_pool = env.colorPool() orelse return false;
            return namedColorLiteralEqColor(env.pool(), color_pool, b, a);
        }
        return false;
    }
    if (a.isNumber()) return numberEq(env.pool(), env.numberPool(), a, b);

    if (a.isString()) {
        if (a.stringNamedColorLiteral(env.stringFlagsPool().items) != b.stringNamedColorLiteral(env.stringFlagsPool().items)) return false;
        // A calculation is no string, whatever the string reads.
        if (a.stringIsCalculation() != b.stringIsCalculation()) return false;
        if (a.stringIntern() == b.stringIntern()) return true;
        // Comparing long text costs about one step per 8 bytes.
        if (!stack_guard.chargeWork(@min(env.pool().get(a.stringIntern()).len, env.pool().get(b.stringIntern()).len) / 8)) return false;
        if (comparableStringsEqualFast(env.pool(), a, b)) |fast| return fast;
        const ca = comparableStringBytes(env.pool(), a);
        const cb = comparableStringBytes(env.pool(), b);
        if (!a.stringQuoted(env.stringFlagsPool().items) and !b.stringQuoted(env.stringFlagsPool().items)) {
            // Normalizing calc() text allocates and rewrites both strings.
            if (std.mem.indexOf(u8, ca, "calc(") != null or std.mem.indexOf(u8, cb, "calc(") != null) {
                if (!stack_guard.chargeWork(4 * (ca.len + cb.len))) return false;
            }
            if (normalizedCalcStringEqual(env.allocator(), ca, cb)) |eq| return eq;
        }
        return std.mem.eql(u8, ca, cb);
    }

    if (a.kind() == .boolean) return a.p64Of() == b.p64Of();
    if (a.kind() == .nil) return true;

    if (a.kind() == .color) {
        const color_pool = env.colorPool() orelse return false;
        return colorEqApprox(color_pool, a, b);
    }

    if (a.kind() == .list) {
        const a_items = env.getStaticList(a.listHandle()) orelse return false;
        const b_items = env.getStaticList(b.listHandle()) orelse return false;

        const lmp = env.listMetaPool().items;
        if (a.listBracketed(lmp) != b.listBracketed(lmp)) return false;
        if (a_items.len == 0 and b_items.len == 0) return true;

        if (a.listIsMap(lmp) or b.listIsMap(lmp)) {
            if (!(a.listIsMap(lmp) and b.listIsMap(lmp))) return false;
            return mapListsEqual(env, a_items, b_items);
        }

        if (a_items.len != b_items.len) return false;
        if (a_items.len > 1 and a.listSeparator(lmp) != b.listSeparator(lmp)) return false;
        // Descending into lists is what makes a comparison cost more than
        // the instruction that asked for it, above all when they share
        // structure. Comparing two scalars is not counted.
        if (!stack_guard.chargeWork(a_items.len)) return false;
        for (a_items, b_items) |lhs, rhs| {
            if (!valueEqInner(env, lhs, rhs)) return false;
        }
        return true;
    }

    if (a.kind() == .calc_fragment or a.kind() == .interp_fragment) return a.p64Of() == b.p64Of();
    if (a.kind() == .module) return a.moduleRefKey() == b.moduleRefKey();

    if (a.kind() == .callable) {
        if (a.callableIsMixin(env.callablePayloadPool()) != b.callableIsMixin(env.callablePayloadPool())) return false;
        if (a.callableIsBuiltin(env.callablePayloadPool()) != b.callableIsBuiltin(env.callablePayloadPool())) return false;
        if (a.callableIsCss(env.callablePayloadPool()) != b.callableIsCss(env.callablePayloadPool())) return false;
        if (a.callableHandle(env.callablePayloadPool()) != b.callableHandle(env.callablePayloadPool())) return false;
        if (a.callableIsCss(env.callablePayloadPool()) and a.callableNameIntern(env.callablePayloadPool()) != b.callableNameIntern(env.callablePayloadPool())) return false;
        if (!a.callableIsBuiltin(env.callablePayloadPool()) and (a.callableHasModule(env.callablePayloadPool()) or b.callableHasModule(env.callablePayloadPool())) and
            a.callableModuleId(env.callablePayloadPool()) != b.callableModuleId(env.callablePayloadPool())) return false;
        return true;
    }

    return false;
}

pub fn valueEqEnv(env: anytype, a: Value, b: Value) bool {
    return valueEqInner(env, a, b);
}
