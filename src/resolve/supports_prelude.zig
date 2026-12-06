const std = @import("std");
const stack_guard = @import("../runtime/stack_guard.zig");
const error_format = @import("../runtime/error_format.zig");
const comment_strip = @import("../frontend/comment_strip.zig");
const css_utils = @import("../runtime/css_utils.zig");
const ir_validate = @import("../ir/validate.zig");

pub const Error = error{
    OutOfMemory,
    SassError,
};

const findMatchingParen = css_utils.findMatchingParen;
const findDeclarationColon = css_utils.findDeclarationColon;
const supportsInnerHasTopLevelAndOr = css_utils.supportsInnerHasTopLevelAndOr;
const supportsInnerStartsWithNot = css_utils.supportsInnerStartsWithNot;

/// The `not`, `and`, and `or` of a condition written in the source are
/// keywords in any case and need no space before or after a group: `NOT(a)`
/// reads `not (a)` and `(a)AND(b)` reads `(a) and (b)`. Only a condition's
/// words are keywords: one in a function's arguments, a declaration, a
/// string, or an interpolation is left as written. `not` starts a condition
/// or follows `and`; `and` and `or` follow a group or a function, or an
/// interpolation and a space. A `:` outside parentheses makes the text a
/// declaration (the argument of an `@import`'s `supports()`).
pub fn canonicalizeKeywords(allocator: std.mem.Allocator, text: []const u8) Error![]const u8 {
    const Prev = enum { start, open, close, interpolation, keyword, other };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    // Per open parenthesis: whether it holds a condition (a group whose
    // declaration has not reached its `:`).
    var conditions: [64]bool = undefined;
    // Per open parenthesis: whether it is in the value of a declaration
    // whose property is no custom property, and whether it starts with `--`.
    var values: [64]bool = undefined;
    var custom: [64]bool = undefined;
    var depth: usize = 0;
    var copied: usize = 0;
    var changed = false;
    var in_string: u8 = 0;
    var interp_depth: usize = 0;
    var prev: Prev = .start;
    var top_is_condition = true;
    var top_is_value = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\') {
                i += 1;
            } else if (c == in_string) in_string = 0;
            continue;
        }
        if (interp_depth > 0) {
            switch (c) {
                '"', '\'' => in_string = c,
                '#' => if (i + 1 < text.len and text[i + 1] == '{') {
                    interp_depth += 1;
                    i += 1;
                },
                '/' => if (i + 1 < text.len and text[i + 1] == '*') {
                    const close = std.mem.indexOfPos(u8, text, i + 2, "*/") orelse break;
                    i = close + 1;
                } else if (i + 1 < text.len and text[i + 1] == '/') {
                    i = std.mem.indexOfScalarPos(u8, text, i + 2, '\n') orelse break;
                },
                '}' => {
                    interp_depth -= 1;
                    if (interp_depth == 0) prev = .interpolation;
                },
                else => {},
            }
            continue;
        }
        if (std.ascii.isWhitespace(c)) continue;
        // A comment stands between two tokens as whitespace does.
        if (c == '/' and i + 1 < text.len and text[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, text, i + 2, "*/") orelse break;
            i = close + 1;
            continue;
        }
        const in_condition = if (depth == 0) top_is_condition else (depth <= conditions.len and conditions[depth - 1]);
        if (c == '/' and i + 1 < text.len and text[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, text, i + 2, '\n') orelse break;
            continue;
        }
        switch (c) {
            '"', '\'' => {
                in_string = c;
                prev = .other;
            },
            '#' => if (i + 1 < text.len and text[i + 1] == '{') {
                interp_depth += 1;
                i += 1;
            } else {
                prev = .other;
            },
            '\\' => {
                i += 1;
                prev = .other;
            },
            '(' => {
                // A keyword written against its group is no function name.
                const is_function = prev != .keyword and i > 0 and isNameByte(text[i - 1]);
                if (depth < conditions.len) {
                    conditions[depth] = in_condition and !is_function;
                    values[depth] = depth > 0 and values[depth - 1];
                    custom[depth] = startsCustomProperty(text[i + 1 ..]);
                }
                depth += 1;
                prev = if (in_condition and !is_function) .open else .other;
            },
            ')' => {
                depth -|= 1;
                prev = .close;
            },
            ':' => {
                if (depth == 0) {
                    if (top_is_condition and !startsCustomProperty(text)) top_is_value = true;
                    top_is_condition = false;
                } else if (depth <= conditions.len) {
                    if (conditions[depth - 1] and !custom[depth - 1]) values[depth - 1] = true;
                    conditions[depth - 1] = false;
                }
                prev = .other;
            },
            else => {
                if (!isNameByte(c) or (i > 0 and (isNameByte(text[i - 1]) or text[i - 1] == '\\'))) {
                    prev = .other;
                    continue;
                }
                var end = i;
                while (end < text.len and isNameByte(text[end])) end += 1;
                const word = text[i..end];
                const before = prev;
                prev = .other;
                const next: u8 = if (end < text.len) text[end] else 0;
                // A group that starts with a function is no condition: it
                // is written out as it is.
                if (before == .open and next == '(' and depth > 0 and depth <= conditions.len and
                    !std.ascii.eqlIgnoreCase(word, "not")) conditions[depth - 1] = false;
                // An unquoted URL is raw text that may hold `//`.
                if (unquotedUrlEnd(text, i, end)) |close| {
                    // The URL is written with a lower-case name and no
                    // space inside its parentheses.
                    const inner = trimUrlContents(text[end + 1 .. close]);
                    const in_value = if (depth == 0) top_is_value else (depth <= values.len and values[depth - 1]);
                    if (in_value and (!std.mem.eql(u8, word, "url") or inner.len != close - end - 1)) {
                        changed = true;
                        out.appendSlice(allocator, text[copied..i]) catch return error.OutOfMemory;
                        out.appendSlice(allocator, "url(") catch return error.OutOfMemory;
                        out.appendSlice(allocator, inner) catch return error.OutOfMemory;
                        out.append(allocator, ')') catch return error.OutOfMemory;
                        copied = close + 1;
                    }
                    i = close;
                    prev = .close;
                    continue;
                }
                defer i = end - 1;
                if (!in_condition) continue;
                const interpolation_next = next == '#' and end + 1 < text.len and text[end + 1] == '{';
                const comment_next = next == '/' and end + 1 < text.len and (text[end + 1] == '*' or text[end + 1] == '/');
                if (next != '(' and !interpolation_next and !comment_next and !std.ascii.isWhitespace(next)) continue;
                const keyword: []const u8 = if (std.ascii.eqlIgnoreCase(word, "not"))
                    "not"
                else if (std.ascii.eqlIgnoreCase(word, "and"))
                    "and"
                else if (std.ascii.eqlIgnoreCase(word, "or"))
                    "or"
                else
                    continue;
                const is_not = keyword.len == 3 and keyword[0] == 'n';
                if (is_not) {
                    if (before != .start and before != .open and before != .keyword) continue;
                } else if (before != .close and
                    !(before == .interpolation and separatedBefore(text, i))) continue;
                prev = .keyword;
                const space_before = !is_not and i > 0 and !std.ascii.isWhitespace(text[i - 1]);
                const space_after = next == '(' or interpolation_next or comment_next;
                if (!space_before and !space_after and std.mem.eql(u8, word, keyword)) continue;
                changed = true;
                out.appendSlice(allocator, text[copied..i]) catch return error.OutOfMemory;
                if (space_before) out.append(allocator, ' ') catch return error.OutOfMemory;
                out.appendSlice(allocator, keyword) catch return error.OutOfMemory;
                if (space_after) out.append(allocator, ' ') catch return error.OutOfMemory;
                copied = end;
            },
        }
    }
    if (!changed) return text;
    out.appendSlice(allocator, text[copied..]) catch return error.OutOfMemory;
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

/// The index of the `)` that closes the unquoted `url(` whose name is
/// `text[start..name_end]`, or null when that is no unquoted URL.
fn unquotedUrlEnd(text: []const u8, start: usize, name_end: usize) ?usize {
    if (!std.ascii.eqlIgnoreCase(text[start..name_end], "url")) return null;
    if (name_end >= text.len or text[name_end] != '(') return null;
    var i = name_end + 1;
    while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
    if (i < text.len and (text[i] == '"' or text[i] == '\'')) return null;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\\' => i = css_utils.escapeEnd(text, i) - 1,
            '#' => if (i + 1 < text.len and text[i + 1] == '{') {
                i = interpolationEnd(text, i + 2, 0) orelse return null;
            },
            ')' => return i,
            // These are in no unquoted URL: the name is a plain function's.
            '(', '"', '\'', '$' => return null,
            ' ', '\t', '\r', '\n', '\x0c' => {
                while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
                return if (i < text.len and text[i] == ')') i else null;
            },
            else => {},
        }
    }
    return null;
}

/// The index of the `}` that closes the interpolation whose expression
/// starts at `from`, past the strings, comments, and interpolations in it.
fn interpolationEnd(text: []const u8, from: usize, nesting: usize) ?usize {
    if (nesting >= 64) return null;
    var in_string: u8 = 0;
    var braces: usize = 1;
    var i = from;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '#' and i + 1 < text.len and text[i + 1] == '{') {
            i = interpolationEnd(text, i + 2, nesting + 1) orelse return null;
            continue;
        }
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '/' => if (i + 1 < text.len and text[i + 1] == '*') {
                const close = std.mem.indexOfPos(u8, text, i + 2, "*/") orelse return null;
                i = close + 1;
            } else if (i + 1 < text.len and text[i + 1] == '/') {
                i = std.mem.indexOfScalarPos(u8, text, i + 2, '\n') orelse return null;
            },
            '{' => braces += 1,
            '}' => {
                braces -= 1;
                if (braces == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// The contents of an unquoted URL without the whitespace around them; a
/// space that a backslash escapes is part of the URL.
fn trimUrlContents(contents: []const u8) []const u8 {
    const start_trimmed = std.mem.trimStart(u8, contents, " \t\r\n\x0c");
    var end = start_trimmed.len;
    while (end > 0 and std.ascii.isWhitespace(start_trimmed[end - 1])) {
        var backslashes: usize = 0;
        while (backslashes < end - 1 and start_trimmed[end - 2 - backslashes] == '\\') backslashes += 1;
        if (backslashes % 2 == 1) break;
        end -= 1;
    }
    return start_trimmed[0..end];
}

/// Whether `text` starts, past whitespace and comments, with the `--` of a
/// custom property's name.
fn startsCustomProperty(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (std.ascii.isWhitespace(text[i])) {
            i += 1;
        } else if (std.mem.startsWith(u8, text[i..], "/*")) {
            i = (std.mem.indexOfPos(u8, text, i + 2, "*/") orelse return false) + 2;
        } else break;
    }
    return std.mem.startsWith(u8, text[i..], "--");
}

/// Whether whitespace or a comment ends just before `pos`.
fn separatedBefore(text: []const u8, pos: usize) bool {
    if (pos == 0) return false;
    if (std.ascii.isWhitespace(text[pos - 1])) return true;
    return pos >= 2 and text[pos - 1] == '/' and text[pos - 2] == '*';
}

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
}

pub fn prepare(
    allocator: std.mem.Allocator,
    text: []const u8,
    normalize_parens: bool,
) Error![]const u8 {
    const stripped = comment_strip.stripSupportsComments(allocator, text) catch
        return error.OutOfMemory;
    defer if (stripped.ptr != text.ptr) allocator.free(stripped);

    const normalized = try normalizeSupportsPreludeInner(allocator, stripped, normalize_parens);
    defer allocator.free(normalized);

    const collapsed = try collapseTopLevelSupportsParens(allocator, normalized, normalize_parens);
    defer allocator.free(collapsed);

    const trimmed = std.mem.trim(u8, collapsed, " \t\n\r");
    if (trimmed.len == 0) return error.SassError;

    const owned = allocator.dupe(u8, trimmed) catch return error.OutOfMemory;
    errdefer allocator.free(owned);

    ir_validate.validateSupportsPrelude(owned) catch return error.SassError;
    return owned;
}

fn normalizeSupportsPreludeInner(
    allocator: std.mem.Allocator,
    text: []const u8,
    normalize_parens: bool,
) Error![]const u8 {
    try stack_guard.check();
    if (!stack_guard.chargeWork(text.len)) return error.OutOfMemory;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    var i: usize = 0;
    var in_string: u8 = 0;
    while (i < text.len) {
        const c = text[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < text.len) {
                result.append(allocator, c) catch return error.OutOfMemory;
                i += 1;
                result.append(allocator, text[i]) catch return error.OutOfMemory;
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            result.append(allocator, c) catch return error.OutOfMemory;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            result.append(allocator, c) catch return error.OutOfMemory;
            i += 1;
            continue;
        }
        if (c == '(') {
            const is_func = blk: {
                if (result.items.len == 0) break :blk false;
                const last = result.items[result.items.len - 1];
                break :blk std.ascii.isAlphanumeric(last) or last == '-' or last == '_';
            };
            if (!is_func) {
                if (findMatchingParen(text, i)) |close| {
                    const inner = text[i + 1 .. close];
                    if (findDeclarationColon(inner)) |colon_pos| {
                        const decl = try normalizeSupportsDeclarationAfterEval(allocator, inner, colon_pos);
                        defer allocator.free(decl);
                        result.append(allocator, '(') catch return error.OutOfMemory;
                        result.appendSlice(allocator, decl) catch return error.OutOfMemory;
                        result.append(allocator, ')') catch return error.OutOfMemory;
                        i = close + 1;
                        continue;
                    }

                    const trimmed_inner = std.mem.trim(u8, inner, " \t\n\r");
                    if (trimmed_inner.len >= 2 and trimmed_inner[0] == '(') {
                        if (findMatchingParen(trimmed_inner, 0)) |inner_close| {
                            if (inner_close == trimmed_inner.len - 1) {
                                const recursed = try normalizeSupportsPreludeInner(allocator, trimmed_inner, normalize_parens);
                                defer allocator.free(recursed);
                                if (normalize_parens) {
                                    // Parentheses around one parenthesized group add
                                    // nothing: `((x)) and ((y))` is `(x) and (y)`.
                                    const rec_trimmed = std.mem.trim(u8, recursed, " \t\n\r");
                                    if (rec_trimmed.len >= 2 and rec_trimmed[0] == '(') {
                                        if (findMatchingParen(rec_trimmed, 0)) |rec_close| {
                                            if (rec_close == rec_trimmed.len - 1) {
                                                result.appendSlice(allocator, rec_trimmed) catch return error.OutOfMemory;
                                                i = close + 1;
                                                continue;
                                            }
                                        }
                                    }
                                }
                                result.append(allocator, '(') catch return error.OutOfMemory;
                                result.appendSlice(allocator, recursed) catch return error.OutOfMemory;
                                result.append(allocator, ')') catch return error.OutOfMemory;
                                i = close + 1;
                                continue;
                            }
                        }
                    }

                    const inner_has_logic = supportsInnerHasTopLevelAndOr(inner) or
                        supportsInnerStartsWithNot(inner);
                    const at_outermost = std.mem.trim(u8, result.items, " \t\n\r").len == 0;
                    const nothing_after = std.mem.trim(u8, text[close + 1 ..], " \t\n\r").len == 0;
                    if (inner_has_logic and at_outermost and nothing_after) {
                        const evaled_inner = try normalizeSupportsPreludeInner(allocator, inner, normalize_parens);
                        defer allocator.free(evaled_inner);
                        result.appendSlice(allocator, evaled_inner) catch return error.OutOfMemory;
                        i = close + 1;
                        continue;
                    }
                }
            }
        }

        result.append(allocator, c) catch return error.OutOfMemory;
        i += 1;
    }

    return result.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

fn collapseTopLevelSupportsParens(
    allocator: std.mem.Allocator,
    text: []const u8,
    normalize_parens: bool,
) Error![]const u8 {
    if (!normalize_parens) {
        return allocator.dupe(u8, text) catch return error.OutOfMemory;
    }

    var current = std.mem.trim(u8, text, " \t\n\r");
    while (current.len >= 2 and current[0] == '(') {
        const close = findMatchingParen(current, 0) orelse break;
        if (close != current.len - 1) break;

        const inner = std.mem.trim(u8, current[1..close], " \t\n\r");
        if (inner.len == 0) break;

        if (supportsInnerHasTopLevelAndOr(inner) or supportsInnerStartsWithNot(inner)) {
            current = inner;
            continue;
        }
        if (findDeclarationColon(inner) != null) break;
        if (inner[0] == '(') {
            current = inner;
            continue;
        }
        break;
    }

    return allocator.dupe(u8, current) catch return error.OutOfMemory;
}

fn normalizeSupportsDeclarationAfterEval(
    allocator: std.mem.Allocator,
    inner: []const u8,
    colon_pos: usize,
) Error![]const u8 {
    const prop = std.mem.trim(u8, inner[0..colon_pos], " \t\n\r");
    const val_raw = inner[colon_pos + 1 ..];

    if (prop.len == 0) {
        error_format.setContextMessage("Expected identifier.");
        return error.SassError;
    }

    const is_custom = prop.len >= 2 and prop[0] == '-' and prop[1] == '-';
    if (is_custom) {
        if (val_raw.len == 0) {
            error_format.setContextMessage("Expected token.");
            return error.SassError;
        }
        return allocator.dupe(u8, inner) catch return error.OutOfMemory;
    }

    // `not a: b` is no declaration. Any other name is a Sass expression,
    // which a space may separate into a list.
    if (prop.len > 4 and std.ascii.eqlIgnoreCase(prop[0..4], "not ") and containsWhitespace(prop)) {
        error_format.setContextMessage("Expected @supports condition.");
        return error.SassError;
    }

    const val = std.mem.trim(u8, val_raw, " \t\n\r");
    if (val.len == 0) {
        error_format.setContextMessage("Expected expression.");
        return error.SassError;
    }

    return std.mem.concat(allocator, u8, &.{ prop, ": ", val }) catch
        return error.OutOfMemory;
}

fn containsWhitespace(text: []const u8) bool {
    for (text) |c| {
        if (std.ascii.isWhitespace(c)) return true;
    }
    return false;
}
