const std = @import("std");
const color_mod = @import("color.zig");
const value_mod = @import("../runtime/value.zig");
const value_format = @import("../runtime/value_format.zig");
const perf = @import("../runtime/perf.zig");

const ColorEntry = value_mod.ColorEntry;
const ColorMissingMask = value_mod.ColorMissingMask;
fn channelMissing(mask: ColorMissingMask, idx: u2) bool {
    const bit: ColorMissingMask = @as(ColorMissingMask, 1) << idx;
    return (mask & bit) != 0;
}

fn clampLegacyByte(v: f64) f64 {
    if (std.math.isNan(v)) return 0.0;
    if (std.math.isPositiveInf(v)) return 255.0;
    if (std.math.isNegativeInf(v)) return 0.0;
    return std.math.clamp(v, 0.0, 255.0);
}

fn clampLegacyAlpha(v: f64) f64 {
    if (std.math.isNan(v)) return 0.0;
    if (std.math.isPositiveInf(v)) return 1.0;
    if (std.math.isNegativeInf(v)) return 0.0;
    return std.math.clamp(v, 0.0, 1.0);
}

fn normalizeHueDeg(v: f64) f64 {
    var h = @mod(v, 360.0);
    if (h < 0.0) h += 360.0;
    return h;
}

fn canShortHex(r: u8, g: u8, b: u8) bool {
    return ((r >> 4) == (r & 0xF)) and
        ((g >> 4) == (g & 0xF)) and
        ((b >> 4) == (b & 0xF));
}

fn allocHexColor(alloc: std.mem.Allocator, r: u8, g: u8, b: u8, short: bool) std.mem.Allocator.Error![]u8 {
    if (short and canShortHex(r, g, b)) {
        return alloc.print("#{x}{x}{x}", .{
            @as(u4, @intCast(r >> 4)),
            @as(u4, @intCast(g >> 4)),
            @as(u4, @intCast(b >> 4)),
        });
    }
    return alloc.print("#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b });
}

/// Named CSS colors reverse lookup.
/// Source of truth lives in color.zig.
fn namedColorForRgb(r: u8, g: u8, b: u8) ?[]const u8 {
    return color_mod.namedColorForRgb(r, g, b);
}

fn allocPreferredNamedOrHex(alloc: std.mem.Allocator, r: u8, g: u8, b: u8) std.mem.Allocator.Error![]u8 {
    const hex_len: usize = if (canShortHex(r, g, b)) 4 else 7;
    if (namedColorForRgb(r, g, b)) |name| {
        if (name.len <= hex_len) return alloc.dupe(u8, name);
    }
    return allocHexColor(alloc, r, g, b, true);
}

fn zeroIfNan(v: f64) f64 {
    return if (std.math.isNan(v)) 0.0 else v;
}

fn formatLegacyHslCss(
    alloc: std.mem.Allocator,
    h_raw: f64,
    s_raw: f64,
    l_raw: f64,
    alpha_raw: f64,
    force_alpha: bool,
) std.mem.Allocator.Error![]u8 {
    // Converted channels that come out as NaN behave as zero.
    const h = if (std.math.isFinite(h_raw)) h_raw else 0.0;
    const s = zeroIfNan(s_raw);
    const l = zeroIfNan(l_raw);
    const alpha = clampLegacyAlpha(alpha_raw);
    const hh = try value_format.formatNumberCore(alloc, normalizeHueDeg(h));
    defer alloc.free(hh);
    const ss = try value_format.formatNumberWithUnit(alloc, s, "%");
    defer alloc.free(ss);
    const ll = try value_format.formatNumberWithUnit(alloc, l, "%");
    defer alloc.free(ll);
    const has_alpha = force_alpha or alpha < 1.0 - 1e-10;
    if (has_alpha) {
        const aa = try value_format.formatNumberCore(alloc, alpha);
        defer alloc.free(aa);
        return alloc.print("hsla({s}, {s}, {s}, {s})", .{ hh, ss, ll, aa });
    }
    return alloc.print("hsl({s}, {s}, {s})", .{ hh, ss, ll });
}

fn appendFormattedNumber(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    value: f64,
) std.mem.Allocator.Error!void {
    const s = try value_format.formatNumberCore(alloc, value);
    defer alloc.free(s);
    try out.appendSlice(alloc, s);
}

fn appendColorChannel(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    raw: f64,
    missing: bool,
    scale: f64,
    unit: []const u8,
) std.mem.Allocator.Error!void {
    if (missing) {
        try out.appendSlice(alloc, "none");
        return;
    }
    if (unit.len == 0) {
        try appendFormattedNumber(alloc, out, raw * scale);
        return;
    }
    const formatted = try value_format.formatNumberWithUnit(alloc, raw * scale, unit);
    defer alloc.free(formatted);
    try out.appendSlice(alloc, formatted);
}

fn colorSpaceCssNameForFunction(space: color_mod.ColorSpace) []const u8 {
    return switch (space) {
        .srgb => "srgb",
        .srgb_linear => "srgb-linear",
        .display_p3 => "display-p3",
        .display_p3_linear => "display-p3-linear",
        .a98_rgb => "a98-rgb",
        .prophoto_rgb => "prophoto-rgb",
        .rec2020 => "rec2020",
        .xyz_d50 => "xyz-d50",
        .xyz_d65 => "xyz",
        .hsl => "hsl",
        .hwb => "hwb",
        .lab => "lab",
        .lch => "lch",
        .oklab => "oklab",
        .oklch => "oklch",
    };
}

fn appendAlphaTail(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    alpha: f64,
    missing_alpha: bool,
    always_emit: bool,
) std.mem.Allocator.Error!void {
    if (!always_emit and !missing_alpha and @abs(alpha - 1.0) < 1e-12) return;
    try out.appendSlice(alloc, " / ");
    if (missing_alpha) {
        try out.appendSlice(alloc, "none");
        return;
    }
    try appendFormattedNumber(alloc, out, alpha);
}

/// Serializes in-gamut legacy rgb()/rgba() channels (0-255). Legacy colors
/// with any non-integer channel serialize every channel as a percentage, so
/// that rgb() never carries non-percent decimal channels. Unlike the hex
/// shorthand, this integer check is exact: a computed channel such as
/// 51.00000000000001 still selects percentages.
fn formatLegacyRgbFunction(
    alloc: std.mem.Allocator,
    channels: [3]f64,
    alpha: f64,
) std.mem.Allocator.Error![]u8 {
    const integers = channels[0] == @round(channels[0]) and
        channels[1] == @round(channels[1]) and
        channels[2] == @round(channels[2]);
    var parts: [3][]u8 = undefined;
    var filled: usize = 0;
    defer for (parts[0..filled]) |part| alloc.free(part);
    for (channels) |channel| {
        parts[filled] = if (integers)
            try value_format.formatNumberCore(alloc, channel)
        else
            try value_format.formatNumberWithUnit(alloc, channel / 255.0 * 100.0, "%");
        filled += 1;
    }
    if (@abs(alpha - 1.0) < 5e-6) {
        return alloc.print("rgb({s}, {s}, {s})", .{ parts[0], parts[1], parts[2] });
    }
    const a = try value_format.formatNumberCore(alloc, alpha);
    defer alloc.free(a);
    return alloc.print("rgba({s}, {s}, {s}, {s})", .{ parts[0], parts[1], parts[2], a });
}

/// The official CLI collapses a legacy color to hex only when every channel
/// is within its fuzzy-number epsilon of an integer byte; e.g.
/// `color.change(red, $red: 0.000001)` serializes as rgb(...%).
const hex_integer_tol: f64 = 1e-11;

/// Whether a channel, 0 to 255, is outside its range by more than a margin.
fn legacyRgbOutOfGamut(channels: [3]f64) bool {
    const tol = 5e-6;
    for (channels) |channel| {
        if (!std.math.isFinite(channel) or channel < -tol or channel > 255.0 + tol) return true;
    }
    return false;
}

fn formatLegacySrgb(alloc: std.mem.Allocator, entry: ColorEntry) std.mem.Allocator.Error![]u8 {
    const primitive = color_mod.Color.init(
        entry.channels[0],
        entry.channels[1],
        entry.channels[2],
        entry.channels[3],
        entry.space,
    );
    const srgb = if (entry.space == .srgb) primitive else color_mod.convert(primitive, .srgb);

    const r_raw = srgb.channels[0] * 255.0;
    const g_raw = srgb.channels[1] * 255.0;
    const b_raw = srgb.channels[2] * 255.0;
    const alpha_raw = srgb.channels[3];
    const alpha = clampLegacyAlpha(alpha_raw);

    const missing_r = channelMissing(entry.missing, 0);
    const missing_g = channelMissing(entry.missing, 1);
    const missing_b = channelMissing(entry.missing, 2);
    const missing_a = channelMissing(entry.missing, 3);

    // The hex shorthand needs channels within `hex_integer_tol` of an integer
    // byte.
    const out_of_gamut = legacyRgbOutOfGamut(.{ r_raw, g_raw, b_raw });

    const r_clamped = clampLegacyByte(r_raw);
    const g_clamped = clampLegacyByte(g_raw);
    const b_clamped = clampLegacyByte(b_raw);
    const is_integer_byte = @abs(r_clamped - @round(r_clamped)) <= hex_integer_tol and
        @abs(g_clamped - @round(g_clamped)) <= hex_integer_tol and
        @abs(b_clamped - @round(b_clamped)) <= hex_integer_tol;

    if (entry.inspect_repr != .legacy_rgb_function and
        !missing_r and !missing_g and !missing_b and !missing_a and !out_of_gamut and
        @abs(alpha - 1.0) < 5e-6 and is_integer_byte)
    {
        const r = color_mod.clampByte(r_clamped);
        const g = color_mod.clampByte(g_clamped);
        const b = color_mod.clampByte(b_clamped);
        if (entry.inspect_repr == .literal_long_hex or entry.inspect_repr == .literal_short_hex) {
            const short = entry.inspect_repr == .literal_short_hex;
            const rendered = try allocHexColor(alloc, r, g, b, short);
            if (!entry.inspect_uppercase_hex) return rendered;
            for (rendered) |*c| {
                c.* = std.ascii.toUpper(c.*);
            }
            return rendered;
        }
        if (entry.prefer_long_hex) {
            if (namedColorForRgb(r, g, b)) |name| {
                return alloc.dupe(u8, name);
            }
            return allocHexColor(alloc, r, g, b, false);
        }
        return allocPreferredNamedOrHex(alloc, r, g, b);
    }

    if (!missing_r and !missing_g and !missing_b and !missing_a and out_of_gamut) {
        const hsl = color_mod.convert(srgb, .hsl).channels;
        return formatLegacyHslCss(alloc, hsl[0], hsl[1], hsl[2], alpha, false);
    }

    if (!missing_r and !missing_g and !missing_b and !missing_a) {
        if (@abs(alpha - 1.0) < 5e-6 and entry.legacy and is_integer_byte and
            entry.inspect_repr != .legacy_rgb_function)
        {
            return allocPreferredNamedOrHex(
                alloc,
                color_mod.clampByte(r_clamped),
                color_mod.clampByte(g_clamped),
                color_mod.clampByte(b_clamped),
            );
        }
        return formatLegacyRgbFunction(alloc, .{ r_clamped, g_clamped, b_clamped }, alpha);
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "rgb(");
    try appendColorChannel(alloc, &out, r_clamped, missing_r, 1.0, "");
    try out.append(alloc, ' ');
    try appendColorChannel(alloc, &out, g_clamped, missing_g, 1.0, "");
    try out.append(alloc, ' ');
    try appendColorChannel(alloc, &out, b_clamped, missing_b, 1.0, "");
    try appendAlphaTail(alloc, &out, alpha, missing_a, missing_a);
    try out.append(alloc, ')');
    return out.toOwnedSlice(alloc);
}

fn formatLegacyHsl(alloc: std.mem.Allocator, entry: ColorEntry) std.mem.Allocator.Error![]u8 {
    const alpha_missing = channelMissing(entry.missing, 3);
    const h = if (channelMissing(entry.missing, 0)) 0.0 else entry.channels[0];
    const s = if (channelMissing(entry.missing, 1)) 0.0 else entry.channels[1];
    const l = if (channelMissing(entry.missing, 2)) 0.0 else entry.channels[2];
    const alpha = if (alpha_missing) 0.0 else entry.channels[3];
    return formatLegacyHslCss(alloc, h, s, l, alpha, false);
}

fn formatLegacyHwb(alloc: std.mem.Allocator, entry: ColorEntry) std.mem.Allocator.Error![]u8 {
    const primitive = color_mod.Color.init(
        entry.channels[0],
        entry.channels[1],
        entry.channels[2],
        entry.channels[3],
        entry.space,
    );
    const srgb = color_mod.convert(primitive, .srgb);
    const r_raw = srgb.channels[0] * 255.0;
    const g_raw = srgb.channels[1] * 255.0;
    const b_raw = srgb.channels[2] * 255.0;
    const alpha = clampLegacyAlpha(srgb.channels[3]);
    const out_of_gamut = legacyRgbOutOfGamut(.{ r_raw, g_raw, b_raw });
    const r_clamped = clampLegacyByte(r_raw);
    const g_clamped = clampLegacyByte(g_raw);
    const b_clamped = clampLegacyByte(b_raw);
    const is_integer_byte = @abs(r_clamped - @round(r_clamped)) <= hex_integer_tol and
        @abs(g_clamped - @round(g_clamped)) <= hex_integer_tol and
        @abs(b_clamped - @round(b_clamped)) <= hex_integer_tol;

    if (entry.missing == 0 and !out_of_gamut and @abs(alpha - 1.0) < 5e-6 and is_integer_byte) {
        const r = color_mod.clampByte(r_clamped);
        const g = color_mod.clampByte(g_clamped);
        const b = color_mod.clampByte(b_clamped);
        if (namedColorForRgb(r, g, b)) |name| {
            return alloc.dupe(u8, name);
        }
        return allocHexColor(alloc, r, g, b, false);
    }

    const hsl = color_mod.convert(primitive, .hsl);
    return formatLegacyHslCss(alloc, hsl.channels[0], hsl.channels[1], hsl.channels[2], alpha, false);
}

fn formatHslLike(
    alloc: std.mem.Allocator,
    entry: ColorEntry,
    comptime name: []const u8,
    c1_unit: []const u8,
    c2_unit: []const u8,
    c0_scale: f64,
    c1_scale: f64,
    c2_scale: f64,
) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, name);
    try out.append(alloc, '(');
    try appendColorChannel(alloc, &out, entry.channels[0], channelMissing(entry.missing, 0), c0_scale, "deg");
    try out.append(alloc, ' ');
    try appendColorChannel(alloc, &out, entry.channels[1], channelMissing(entry.missing, 1), c1_scale, c1_unit);
    try out.append(alloc, ' ');
    try appendColorChannel(alloc, &out, entry.channels[2], channelMissing(entry.missing, 2), c2_scale, c2_unit);
    try appendAlphaTail(alloc, &out, entry.channels[3], channelMissing(entry.missing, 3), false);
    try out.append(alloc, ')');
    return out.toOwnedSlice(alloc);
}

fn formatLabLike(
    alloc: std.mem.Allocator,
    entry: ColorEntry,
    comptime name: []const u8,
    prefix: []const u8,
    c0_scale: f64,
    c2_unit: []const u8,
) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, name);
    try out.append(alloc, '(');
    try out.appendSlice(alloc, prefix);
    try appendColorChannel(alloc, &out, entry.channels[0], channelMissing(entry.missing, 0), c0_scale, "%");
    try out.append(alloc, ' ');
    try appendColorChannel(alloc, &out, entry.channels[1], channelMissing(entry.missing, 1), 1.0, "");
    try out.append(alloc, ' ');
    const ch2_missing = channelMissing(entry.missing, 2);
    if (ch2_missing) {
        try out.appendSlice(alloc, "none");
    } else {
        try appendColorChannel(alloc, &out, entry.channels[2], false, 1.0, c2_unit);
    }
    try appendAlphaTail(alloc, &out, entry.channels[3], channelMissing(entry.missing, 3), false);
    try out.append(alloc, ')');
    return out.toOwnedSlice(alloc);
}

/// `prefix` goes before the channels.
fn formatLabSpace(alloc: std.mem.Allocator, entry: ColorEntry, prefix: []const u8) std.mem.Allocator.Error![]u8 {
    return switch (entry.space) {
        .lab => formatLabLike(alloc, entry, "lab", prefix, 1.0, ""),
        .lch => formatLabLike(alloc, entry, "lch", prefix, 1.0, "deg"),
        .oklab => formatLabLike(alloc, entry, "oklab", prefix, 100.0, ""),
        .oklch => formatLabLike(alloc, entry, "oklch", prefix, 100.0, "deg"),
        else => unreachable,
    };
}

fn formatLabLikeOutOfRange(
    alloc: std.mem.Allocator,
    entry: ColorEntry,
) std.mem.Allocator.Error![]u8 {
    const primitive = color_mod.Color.init(
        entry.channels[0],
        entry.channels[1],
        entry.channels[2],
        entry.channels[3],
        entry.space,
    );
    // No color() can stand for a missing channel.
    if (entry.missing & 0x7 != 0) return formatLabSpace(alloc, entry, "from black ");
    const xyz = color_mod.convert(primitive, .xyz_d65);
    const x = try value_format.formatNumberCore(alloc, xyz.channels[0]);
    defer alloc.free(x);
    const y = try value_format.formatNumberCore(alloc, xyz.channels[1]);
    defer alloc.free(y);
    const z = try value_format.formatNumberCore(alloc, xyz.channels[2]);
    defer alloc.free(z);

    const alpha = if (channelMissing(entry.missing, 3)) 0 else entry.channels[3];
    var tail: std.ArrayListUnmanaged(u8) = .empty;
    defer tail.deinit(alloc);
    try appendAlphaTail(alloc, &tail, alpha, false, false);

    return alloc.print(
        "color-mix(in {s}, color(xyz {s} {s} {s}{s}) 100%, black)",
        .{ colorSpaceCssNameForFunction(entry.space), x, y, z, tail.items },
    );
}

fn formatColorFunction(alloc: std.mem.Allocator, entry: ColorEntry) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "color(");
    try out.appendSlice(alloc, colorSpaceCssNameForFunction(entry.space));
    try out.append(alloc, ' ');
    try appendColorChannel(alloc, &out, entry.channels[0], channelMissing(entry.missing, 0), 1.0, "");
    try out.append(alloc, ' ');
    try appendColorChannel(alloc, &out, entry.channels[1], channelMissing(entry.missing, 1), 1.0, "");
    try out.append(alloc, ' ');
    try appendColorChannel(alloc, &out, entry.channels[2], channelMissing(entry.missing, 2), 1.0, "");
    try appendAlphaTail(alloc, &out, entry.channels[3], channelMissing(entry.missing, 3), false);
    try out.append(alloc, ')');
    return out.toOwnedSlice(alloc);
}

/// How compressed output writes a color of a space that is not legacy: no
/// units, no zero before a point, and no spaces around the slash.
pub fn formatColorCompressed(alloc: std.mem.Allocator, entry: ColorEntry) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    const name = colorSpaceCssNameForFunction(entry.space);
    switch (entry.space) {
        .lab, .lch, .oklab, .oklch => if (labLightnessOutOfRange(entry)) {
            if (entry.missing & 0x7 != 0) {
                try out.print(alloc, "{s}(from red ", .{name});
            } else {
                const xyz = color_mod.convert(color_mod.Color.init(entry.channels[0], entry.channels[1], entry.channels[2], entry.channels[3], entry.space), .xyz_d65);
                try out.print(alloc, "color-mix(in {s},color(xyz ", .{name});
                // The conversion makes a missing alpha zero.
                var channels = xyz.channels;
                if (channelMissing(entry.missing, 3)) channels[3] = 0;
                try appendCompressedChannels(alloc, &out, channels, 0);
                try out.appendSlice(alloc, "100%,red)");
                return out.toOwnedSlice(alloc);
            }
        } else try out.print(alloc, "{s}(", .{name}),
        else => try out.print(alloc, "color({s} ", .{name}),
    }
    try appendCompressedChannels(alloc, &out, entry.channels, entry.missing);
    return out.toOwnedSlice(alloc);
}

/// Three channels, the alpha and the closing parenthesis.
fn appendCompressedChannels(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), channels: [4]f64, missing: ColorMissingMask) std.mem.Allocator.Error!void {
    for (0..3) |i| {
        if (i != 0) try out.append(alloc, ' ');
        try appendCompressedChannel(alloc, out, channels[i], channelMissing(missing, @intCast(i)));
    }
    if (channelMissing(missing, 3) or @abs(channels[3] - 1.0) >= 1e-12) {
        try out.append(alloc, '/');
        try appendCompressedChannel(alloc, out, channels[3], channelMissing(missing, 3));
    }
    try out.append(alloc, ')');
}

fn appendCompressedChannel(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), value: f64, missing: bool) std.mem.Allocator.Error!void {
    if (missing) return out.appendSlice(alloc, "none");
    const text = try value_format.formatNumberCore(alloc, value);
    defer alloc.free(text);
    const negative = std.mem.startsWith(u8, text, "-0.");
    if (!negative and !std.mem.startsWith(u8, text, "0.")) return out.appendSlice(alloc, text);
    // As for other numbers, the zero stays when the number has ten decimals
    // as it is, and after a minus sign unless the number was rounded.
    var shortest_buf: [400]u8 = undefined;
    const shortest = std.fmt.bufPrint(&shortest_buf, "{d}", .{value}) catch return out.appendSlice(alloc, text);
    const dot = std.mem.indexOfScalar(u8, shortest, '.') orelse return out.appendSlice(alloc, text);
    const decimals = shortest.len - dot - 1;
    if (decimals == 10 or (negative and decimals < 10)) return out.appendSlice(alloc, text);
    if (negative) try out.append(alloc, '-');
    try out.appendSlice(alloc, text[if (negative) 2 else 1..]);
}

fn labLightnessOutOfRange(entry: ColorEntry) bool {
    const lab_tol = 1e-10;
    const white: f64 = if (entry.space == .lab or entry.space == .lch) 100.0 else 1.0;
    const lightness = entry.channels[0];
    return !channelMissing(entry.missing, 0) and (lightness < -lab_tol or lightness > white + lab_tol);
}

pub fn formatColorCss(alloc: std.mem.Allocator, entry: ColorEntry) std.mem.Allocator.Error![]u8 {
    perf.note(.format_color);
    if (entry.legacy and entry.space == .srgb) {
        return formatLegacySrgb(alloc, entry);
    }

    return switch (entry.space) {
        .srgb => if (entry.legacy)
            formatLegacySrgb(alloc, entry)
        else
            formatColorFunction(alloc, entry),
        .hsl => if (entry.legacy)
            formatLegacyHsl(alloc, entry)
        else
            formatHslLike(alloc, entry, "hsl", "%", "%", 1.0, 1.0, 1.0),
        .hwb => if (entry.legacy)
            formatLegacyHwb(alloc, entry)
        else
            formatHslLike(alloc, entry, "hwb", "%", "%", 1.0, 1.0, 1.0),
        .lab, .lch, .oklab, .oklch => {
            if (labLightnessOutOfRange(entry)) return formatLabLikeOutOfRange(alloc, entry);
            return formatLabSpace(alloc, entry, "");
        },
        else => formatColorFunction(alloc, entry),
    };
}

pub fn formatColorCssRaw(alloc: std.mem.Allocator, entry: ColorEntry) std.mem.Allocator.Error![]u8 {
    if (entry.legacy and entry.space == .srgb) {
        const primitive = color_mod.Color.init(
            entry.channels[0],
            entry.channels[1],
            entry.channels[2],
            entry.channels[3],
            entry.space,
        );
        const srgb = if (entry.space == .srgb) primitive else color_mod.convert(primitive, .srgb);
        const r_raw = srgb.channels[0] * 255.0;
        const g_raw = srgb.channels[1] * 255.0;
        const b_raw = srgb.channels[2] * 255.0;
        const alpha = clampLegacyAlpha(srgb.channels[3]);
        const out_of_gamut = legacyRgbOutOfGamut(.{ r_raw, g_raw, b_raw });
        if (entry.missing != 0 or out_of_gamut) {
            return formatLegacySrgb(alloc, entry);
        }
        const r = color_mod.clampByte(clampLegacyByte(r_raw));
        const g = color_mod.clampByte(clampLegacyByte(g_raw));
        const b = color_mod.clampByte(clampLegacyByte(b_raw));
        const raw_channels = [3]f64{ clampLegacyByte(r_raw), clampLegacyByte(g_raw), clampLegacyByte(b_raw) };
        if (@abs(alpha - 1.0) < 5e-6) {
            if (entry.inspect_repr == .literal_long_hex or entry.inspect_repr == .literal_short_hex) {
                const short = entry.inspect_repr == .literal_short_hex;
                const rendered = try allocHexColor(alloc, r, g, b, short);
                if (!entry.inspect_uppercase_hex) return rendered;
                for (rendered) |*c| c.* = std.ascii.toUpper(c.*);
                return rendered;
            }
            const is_integer_byte = @abs(raw_channels[0] - @round(raw_channels[0])) <= hex_integer_tol and
                @abs(raw_channels[1] - @round(raw_channels[1])) <= hex_integer_tol and
                @abs(raw_channels[2] - @round(raw_channels[2])) <= hex_integer_tol;
            if (entry.inspect_repr != .legacy_rgb_function and is_integer_byte) {
                if (namedColorForRgb(r, g, b)) |name| return alloc.dupe(u8, name);
                return allocHexColor(alloc, r, g, b, false);
            }
            if (entry.prefer_long_hex and entry.inspect_repr == .auto and is_integer_byte) {
                if (namedColorForRgb(r, g, b)) |name| return alloc.dupe(u8, name);
                return allocHexColor(alloc, r, g, b, false);
            }
        }
        return formatLegacyRgbFunction(alloc, raw_channels, alpha);
    }
    return formatColorCss(alloc, entry);
}

/// The text of meta.inspect() and of messages: the channels as they are, also
/// where CSS has no such color and formatColorCss() writes another one.
pub fn formatColorInspect(alloc: std.mem.Allocator, entry: ColorEntry) std.mem.Allocator.Error![]u8 {
    if (entry.legacy and entry.space == .srgb and entry.missing == 0) {
        const channels = [3]f64{ entry.channels[0] * 255.0, entry.channels[1] * 255.0, entry.channels[2] * 255.0 };
        if (legacyRgbOutOfGamut(channels)) return formatLegacyRgbFunction(alloc, channels, clampLegacyAlpha(entry.channels[3]));
    }
    return switch (entry.space) {
        .lab, .lch, .oklab, .oklch => formatLabSpace(alloc, entry, ""),
        else => formatColorCss(alloc, entry),
    };
}
