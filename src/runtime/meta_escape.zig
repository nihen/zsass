//! The `meta-escape` deprecation: names given to `sass:meta` as strings
//! whose text is not the canonical form of a CSS identifier.
const std = @import("std");
const deprecation_mod = @import("deprecation.zig");

const Allocator = std.mem.Allocator;
const Text = std.ArrayListUnmanaged(u8);

/// What a name is for.
pub const Use = enum { name, module, configuration_key, argument };

/// A string given as a name. `inspected` is a quoted one as meta.inspect()
/// writes it.
pub const Name = struct { text: []const u8, quoted: bool, inspected: []const u8 = "" };

/// Warns when `name` will mean something else, or be an error, in Dart Sass
/// 3.0.0. The warning is at the current call.
pub fn warn(allocator: Allocator, opts: *deprecation_mod.DeprecationOpts, comptime function: []const u8, use: Use, name: Name) !void {
    var identifier: Text = .empty;
    defer identifier.deinit(allocator);
    var message = std.Io.Writer.Allocating.init(allocator);
    defer message.deinit();
    writeMessage(allocator, &message.writer, &identifier, function, use, name) catch return error.OutOfMemory;
    if (message.written().len == 0) return;
    try deprecation_mod.emitDeprecation(opts, .meta_escape, message.written(), "", 0, 0);
}

/// Whether a string given as a name is the canonical form of an identifier.
pub fn isCanonical(allocator: Allocator, text: []const u8, quoted: bool) Allocator.Error!bool {
    var value: Text = .empty;
    defer value.deinit(allocator);
    if (quoted) {
        if (text.len == 0) return false;
        try value.appendSlice(allocator, text);
    } else if (!try appendIdentifierValue(allocator, &value, text)) return false;
    var identifier: Text = .empty;
    defer identifier.deinit(allocator);
    try appendIdentifier(allocator, &identifier, value.items);
    return std.mem.eql(u8, identifier.items, text);
}

fn writeMessage(allocator: Allocator, w: *std.Io.Writer, identifier: *Text, comptime function: []const u8, use: Use, name: Name) !void {
    if (use == .argument) return writeArgumentMessage(allocator, w, identifier, name);
    if (name.quoted) {
        if (name.text.len == 0) {
            try w.writeAll(function ++ "() will throw an error for\nthe string \"\" in Dart Sass 3.0.0 because it can't represent\nthe value of a valid CSS identifier.");
        } else {
            try appendIdentifier(allocator, identifier, name.text);
            if (std.mem.eql(u8, identifier.items, name.text)) return;
            try w.print(function ++ "() will interpret the\nquoted string {s} as the semantic value of an identifier\nin Dart Sass 3.0.0. For forwards-compatibility, use an unquoted string instead:\n\n", .{name.inspected});
            try writeSuggestion(w, function, use, identifier.items);
            // The official CLI writes one more here.
            try w.writeAll(")");
        }
    } else {
        var value: Text = .empty;
        defer value.deinit(allocator);
        if (!try appendIdentifierValue(allocator, &value, name.text)) {
            try w.print(function ++ "() will throw an error or\nthe unquoted string `{s}` in Dart Sass 3.0.0 because it\nisn't a valid CSS identifier.", .{name.text});
        } else {
            try appendIdentifier(allocator, identifier, value.items);
            if (std.mem.eql(u8, identifier.items, name.text)) return;
            try w.print(function ++ "() will interpret the\nunquoted string `{s}` as its value with escapes resolved in Dart Sass 3.0.0. For forwards-compatibility, use an unquoted string in canonical form instead:\n\n", .{name.text});
            try writeSuggestion(w, function, use, identifier.items);
        }
    }
    try w.writeAll("\n\nMore info: https://sass-lang.com/d/meta-escape");
}

/// A name that no identifier can have is not warned about.
fn writeArgumentMessage(allocator: Allocator, w: *std.Io.Writer, identifier: *Text, name: Name) !void {
    var value: Text = .empty;
    defer value.deinit(allocator);
    if (name.quoted) {
        if (name.text.len == 0) return;
        try value.appendSlice(allocator, name.text);
    } else if (!try appendIdentifierValue(allocator, &value, name.text)) return;
    try appendIdentifier(allocator, identifier, value.items);
    if (std.mem.eql(u8, identifier.items, name.text)) return;
    if (name.quoted) {
        try w.print("Function calls will interpret the quoted\nstring {s} as the semantic value of an argument name in Dart\nSass 3.0.0. For forwards-compatibility, use an unquoted string instead:", .{name.inspected});
    } else {
        try w.print("Function calls will interpret the unquoted\nstring `{s}` as its value with escapes resolved in Dart Sass\n3.0.0. For forwards-compatibility, use an unquoted string in canonical form\ninstead:", .{name.text});
    }
    try w.print("\n\nSuggestion: {s}: ...\n\nMore info: https://sass-lang.com/d/meta-escape", .{identifier.items});
}

fn writeSuggestion(w: *std.Io.Writer, comptime function: []const u8, use: Use, identifier: []const u8) !void {
    try w.writeAll("Suggestion: " ++ function ++ "(");
    switch (use) {
        .name => try w.print("{s})", .{identifier}),
        .module => try w.print("..., $module: {s})", .{identifier}),
        .argument => {},
        .configuration_key => try w.print("..., $with: ({s}: ...))", .{identifier}),
    }
}

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

fn isName(c: u8) bool {
    return isNameStart(c) or std.ascii.isDigit(c) or c == '-';
}

/// The identifier whose value is `value`, escaped where it must be.
fn appendIdentifier(allocator: Allocator, out: *Text, value: []const u8) Allocator.Error!void {
    if (std.mem.eql(u8, value, "-")) return out.appendSlice(allocator, "\\2d ");
    const custom = std.mem.startsWith(u8, value, "--");
    // A digit cannot come first, or after one leading `-`.
    const first: usize = if (custom) value.len else @intFromBool(std.mem.startsWith(u8, value, "-"));
    for (value, 0..) |c, i| {
        if (isName(c) and !(i == first and std.ascii.isDigit(c))) {
            try out.append(allocator, c);
        } else if (std.ascii.isDigit(c) or std.ascii.isControl(c)) {
            try out.print(allocator, "\\{x} ", .{c});
        } else {
            try out.appendSlice(allocator, &.{ '\\', c });
        }
    }
}

/// The value of the identifier `text`, its escapes resolved. False when the
/// text is not one identifier.
fn appendIdentifierValue(allocator: Allocator, out: *Text, text: []const u8) Allocator.Error!bool {
    var i: usize = 0;
    if (std.mem.startsWith(u8, text, "--")) {
        try out.appendSlice(allocator, "--");
        i = 2;
    } else {
        if (std.mem.startsWith(u8, text, "-")) {
            try out.append(allocator, '-');
            i = 1;
        }
        if (i >= text.len or !(isNameStart(text[i]) or text[i] == '\\')) return false;
    }
    while (i < text.len) {
        if (isName(text[i])) {
            try out.append(allocator, text[i]);
            i += 1;
            continue;
        }
        if (text[i] != '\\') return false;
        i += 1;
        var code: u32 = 0;
        const digits_start = i;
        while (i < text.len and i - digits_start < 6) : (i += 1) {
            code = code * 16 + (std.fmt.charToDigit(text[i], 16) catch break);
        }
        if (i == digits_start and i < text.len) {
            if (text[i] == '\n' or text[i] == '\r' or text[i] == '\x0c') return false;
            // The rest of a longer character are name characters.
            try out.append(allocator, text[i]);
            i += 1;
            continue;
        }
        if (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
        // Also for a backslash at the end of the text.
        const char: u21 = if (code == 0 or code > 0x10ffff or (code >= 0xd800 and code <= 0xdfff)) 0xfffd else @intCast(code);
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(char, &buf) catch unreachable;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return true;
}

test "meta escape: identifiers" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "a_b", "a_b" },   .{ "1x", "\\31 x" }, .{ "-", "\\2d " },   .{ "--", "--" },     .{ "--1", "--1" },
        .{ "-1", "-\\31 " }, .{ "a b", "a\\ b" }, .{ "a\n", "a\\a " }, .{ "--.", "--\\." }, .{ "\x7f", "\\7f " },
    };
    for (cases) |case| {
        var out: Text = .empty;
        defer out.deinit(a);
        try appendIdentifier(a, &out, case[0]);
        try std.testing.expectEqualStrings(case[1], out.items);
        // Reading what was written gives the value back.
        var value: Text = .empty;
        defer value.deinit(a);
        try std.testing.expect(try appendIdentifierValue(a, &value, out.items));
        try std.testing.expectEqualStrings(case[0], value.items);
    }
    for ([_][]const u8{ "", "-", "1x", "a b", "a.b", "\\61  b", "--." }) |text| {
        var value: Text = .empty;
        defer value.deinit(a);
        try std.testing.expect(!try appendIdentifierValue(a, &value, text));
    }
}
