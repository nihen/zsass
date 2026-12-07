//! The prelude of `@-moz-document`: a comma-separated list of `url()`,
//! `url-prefix()`, `domain()` and `regexp()` functions (or a whole
//! interpolation), which takes an unquoted URL as its argument.
const std = @import("std");

pub const Failure = struct {
    message: []const u8,
    start: u32,
    end: u32,
};

pub const Scan = struct {
    /// Where the scan stopped: the `{` of the block when it succeeded.
    end: u32,
    failure: ?Failure = null,
    /// Every function is `url-prefix()` with no argument or an empty
    /// string, the form browsers still support, which Sass does not warn about.
    only_empty_prefix: bool = true,
    /// Whitespace and comments the output drops: inside a function's
    /// parentheses around an unquoted URL, and before each comma and the block.
    drops: [max_drops]Range = undefined,
    drop_count: usize = 0,
    /// Function names written with escapes, written as they read.
    renames: [max_drops]Rename = undefined,
    rename_count: usize = 0,

    fn drop(self: *Scan, start: u32, end: u32) void {
        if (start >= end or self.drop_count == max_drops) return;
        self.drops[self.drop_count] = .{ .start = start, .end = end };
        self.drop_count += 1;
    }
};

pub const Range = struct { start: u32, end: u32 };
pub const Rename = struct { start: u32, end: u32, name: []const u8 };

const known_names = [_][]const u8{ "url", "url-prefix", "domain", "regexp" };
const max_drops = 64;

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
}

fn skipSpace(src: []const u8, start: u32) u32 {
    var i = start;
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c') {
            i += 1;
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, src, i + 2, "*/") orelse return @intCast(src.len);
            i = @intCast(close + 2);
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            const nl = std.mem.indexOfAnyPos(u8, src, i, "\n\r\x0c") orelse return @intCast(src.len);
            i = @intCast(nl);
        } else break;
    }
    return i;
}

fn skipBlanks(src: []const u8, start: u32) u32 {
    var i = start;
    while (i < src.len and (src[i] == ' ' or src[i] == '\t' or src[i] == '\n' or src[i] == '\r' or src[i] == '\x0c')) i += 1;
    return i;
}

/// The end of the escape that starts at `start` (`\\`): up to six hex
/// digits and one whitespace after them, or one character.
fn escapeEnd(src: []const u8, start: u32) u32 {
    var i = start + 1;
    if (i >= src.len) return i;
    if (!std.ascii.isHex(src[i])) return i + 1;
    const hex_start = i;
    while (i < src.len and i - hex_start < 6 and std.ascii.isHex(src[i])) i += 1;
    if (i < src.len and (src[i] == ' ' or src[i] == '\t' or src[i] == '\n' or src[i] == '\r' or src[i] == '\x0c')) i += 1;
    return i;
}

/// A name with its escapes read, in `buf`; empty when it does not fit.
fn unescapeName(name: []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    var i: u32 = 0;
    while (i < name.len) {
        var c: u32 = name[i];
        var next = i + 1;
        if (name[i] == '\\') {
            next = escapeEnd(name, i);
            if (i + 1 >= name.len) return "";
            if (std.ascii.isHex(name[i + 1])) {
                var j = i + 1;
                c = 0;
                while (j < next and std.ascii.isHex(name[j])) : (j += 1) c = c * 16 + @as(u32, std.fmt.charToDigit(name[j], 16) catch 0);
            } else c = name[i + 1];
        }
        if (c > 0x7f or len >= buf.len) return "";
        buf[len] = @intCast(c);
        len += 1;
        i = next;
    }
    return buf[0..len];
}

/// The end of the interpolation that starts at `start` (`#{`), or null.
fn interpolationEnd(src: []const u8, start: u32) ?u32 {
    var depth: usize = 0;
    var i = start + 1;
    var quote: u8 = 0;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
            } else if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '/' => if (i + 1 < src.len and src[i + 1] == '*') {
                const close = std.mem.indexOfPos(u8, src, i + 2, "*/") orelse return null;
                i = @intCast(close + 1);
            } else if (i + 1 < src.len and src[i + 1] == '/') {
                // A line comment runs to the end of its line.
                const nl = std.mem.indexOfAnyPos(u8, src, i + 2, "\n\r\x0c") orelse return null;
                i = @intCast(nl);
            },
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        }
    }
    return null;
}

/// The end of the quoted string that starts at `start`, or null.
fn stringEnd(src: []const u8, start: u32) ?u32 {
    const quote = src[start];
    var i = start + 1;
    while (i < src.len) {
        const c = src[i];
        if (c == '\\') {
            i += 2;
        } else if (c == quote) {
            return i + 1;
        } else if (c == '\n') {
            return null;
        } else if (c == '#' and i + 1 < src.len and src[i + 1] == '{') {
            i = interpolationEnd(src, i) orelse return null;
        } else i += 1;
    }
    return null;
}

/// The end of an unquoted URL from `start` up to its `)`, or null when
/// the text is no unquoted URL.
fn unquotedUrlEnd(src: []const u8, start: u32) ?u32 {
    var i = start;
    while (i < src.len) {
        const c = src[i];
        if (c == ')') return i;
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c') {
            const after = skipBlanks(src, i);
            if (after < src.len and src[after] == ')') return i;
            return null;
        }
        if (c == '"' or c == '\'' or c == '(') return null;
        if (c == '\\') {
            i += 2;
        } else if (c == '#' and i + 1 < src.len and src[i + 1] == '{') {
            i = interpolationEnd(src, i) orelse return null;
        } else i += 1;
    }
    return null;
}

/// Scans the prelude from `start` (after the at-rule name).
pub fn scan(src: []const u8, start: u32) Scan {
    var result: Scan = .{ .end = start };
    var i = skipSpace(src, start);
    while (true) {
        const name_start = i;
        var interpolated = false;
        var plain = false;
        while (i < src.len) {
            if (src[i] == '#' and i + 1 < src.len and src[i + 1] == '{') {
                i = interpolationEnd(src, i) orelse break;
                interpolated = true;
            } else if (isNameChar(src[i]) or src[i] == '\\') {
                if (src[i] == '\\' and i + 1 < src.len and (src[i + 1] == '\n' or src[i + 1] == '\r' or src[i + 1] == '\x0c')) {
                    result.failure = .{ .message = "Expected escape sequence.", .start = i + 1, .end = i + 1 };
                    result.end = i;
                    return result;
                }
                i = if (src[i] == '\\') escapeEnd(src, i) else i + 1;
                plain = true;
            } else break;
        }
        if (i == name_start) {
            result.failure = .{ .message = "Expected identifier.", .start = i, .end = i };
            result.end = i;
            return result;
        }
        if (interpolated and !plain) {
            result.only_empty_prefix = false;
        } else {
            var name_buf: [16]u8 = undefined;
            const name = unescapeName(src[name_start..i], &name_buf);
            var known_name: ?[]const u8 = null;
            if (!interpolated) for (known_names) |k| {
                if (std.mem.eql(u8, name, k)) known_name = k;
            };
            const known = known_name != null;
            if (known_name) |k| if (!std.mem.eql(u8, src[name_start..i], k) and result.rename_count < max_drops) {
                result.renames[result.rename_count] = .{ .start = name_start, .end = i, .name = k };
                result.rename_count += 1;
            };
            if (!known) {
                result.failure = .{ .message = "Invalid function name.", .start = name_start, .end = if (interpolated) name_start + 1 else i };
                result.end = i;
                return result;
            }
            if (i >= src.len or src[i] != '(') {
                result.failure = .{ .message = "expected \"(\".", .start = i, .end = i };
                result.end = i;
                return result;
            }
            i += 1;
            const arg_start = skipBlanks(src, i);
            var empty_arg = false;
            const unquoted = if (std.mem.eql(u8, name, "regexp")) null else unquotedUrlEnd(src, arg_start);
            if (unquoted) |url_end| {
                const close = skipBlanks(src, url_end);
                empty_arg = url_end == arg_start;
                result.drop(i, arg_start);
                result.drop(url_end, close);
                i = close + 1;
            } else if (arg_start < src.len and (src[arg_start] == '"' or src[arg_start] == '\'')) {
                const str_end = stringEnd(src, arg_start) orelse {
                    result.failure = .{ .message = "Expected string.", .start = arg_start, .end = arg_start };
                    result.end = arg_start;
                    return result;
                };
                if (str_end >= src.len or src[str_end] != ')') {
                    result.failure = .{ .message = "expected \")\".", .start = str_end, .end = str_end };
                    result.end = str_end;
                    return result;
                }
                empty_arg = str_end == arg_start + 2;
                i = str_end + 1;
            } else {
                result.failure = .{ .message = "Expected string.", .start = arg_start, .end = arg_start };
                result.end = arg_start;
                return result;
            }
            if (!(std.mem.eql(u8, name, "url-prefix") and empty_arg)) result.only_empty_prefix = false;
        }
        const item_end = i;
        i = skipSpace(src, i);
        if (i < src.len and src[i] == ',') {
            result.drop(item_end, i);
            i = skipSpace(src, i + 1);
            continue;
        }
        result.end = i;
        result.drop(item_end, i);
        if (i >= src.len or src[i] != '{') {
            result.failure = .{ .message = "expected \"{\".", .start = i, .end = i };
        }
        return result;
    }
}

test "moz-document prelude" {
    const ok = scan("@-moz-document url-prefix( ) , domain(x) {}", 14);
    try std.testing.expect(ok.failure == null);
    try std.testing.expect(!ok.only_empty_prefix);
    try std.testing.expect(scan("@-moz-document url-prefix(\"\") {}", 14).only_empty_prefix);
    try std.testing.expectEqualStrings("Invalid function name.", scan("@-moz-document foo(x) {}", 14).failure.?.message);
    try std.testing.expectEqualStrings("Expected string.", scan("@-moz-document regexp(x) {}", 14).failure.?.message);
}
