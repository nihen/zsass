/// CSS validation functions for plain-CSS passthrough, media queries,
/// @supports, and unicode ranges.
const std = @import("std");
const error_format = @import("../runtime/error_format.zig");
const stack_guard = @import("../runtime/stack_guard.zig");
const css_utils = @import("../runtime/css_utils.zig");

const EvalError = anyerror;

const isIdentChar = css_utils.isIdentChar;
const isIdentStart = @import("../runtime/expr_scan.zig").isIdentStart;
const isHexDigit = css_utils.isHexDigit;
const findDeclarationColon = css_utils.findDeclarationColon;
const containsSassCondition = css_utils.containsSassCondition;

/// Scan forward from `start` (one past the opening paren) to find the
/// matching close paren, respecting string literals and nested parens.
/// Returns the index one past the closing ')'.
fn scanMatchingParen(s: []const u8, start: usize) usize {
    var pos = start;
    var depth: u32 = 1;
    var in_str: u8 = 0;
    while (pos < s.len and depth > 0) : (pos += 1) {
        const c = s[pos];
        if (in_str != 0) {
            if (c == '\\' and pos + 1 < s.len) {
                pos += 1;
                continue;
            }
            if (c == in_str) in_str = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_str = c;
            continue;
        }
        if (c == '(') depth += 1;
        if (c == ')') depth -= 1;
    }
    return pos;
}

fn isWhitespace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
}

/// Returns true if the given function name is Sass-only (not valid in plain CSS).
/// Sass spec: only these built-in functions are allowed in plain CSS mode.
/// All other known Sass built-in functions are rejected.
/// Unknown/CSS-native functions (calc, var, env, min, max, clamp, etc.)
/// are allowed since they are valid CSS.
fn isCssAllowedBuiltinFunction(name: []const u8) bool {
    const allowed = comptime std.StaticStringMap(void).initComptime(.{
        .{ "rgb", {} },       .{ "rgba", {} },
        .{ "hsl", {} },       .{ "hsla", {} },
        .{ "grayscale", {} }, .{ "invert", {} },
        .{ "alpha", {} },     .{ "opacity", {} },
        .{ "saturate", {} },  .{ "if", {} },
    });
    return allowed.has(name);
}

/// Returns true if `name` is a known Sass built-in function (not a CSS function).
fn isKnownSassBuiltinFunction(name: []const u8) bool {
    const sass_funcs = comptime std.StaticStringMap(void).initComptime(.{
        // Color
        .{ "red", {} },             .{ "green", {} },            .{ "blue", {} },
        .{ "hue", {} },             .{ "saturation", {} },       .{ "lightness", {} },
        .{ "alpha", {} },           .{ "opacity", {} },          .{ "adjust-hue", {} },
        .{ "darken", {} },          .{ "lighten", {} },          .{ "saturate", {} },
        .{ "desaturate", {} },      .{ "opacify", {} },          .{ "fade-in", {} },
        .{ "transparentize", {} },  .{ "fade-out", {} },         .{ "mix", {} },
        .{ "complement", {} },      .{ "grayscale", {} },        .{ "invert", {} },
        .{ "adjust-color", {} },    .{ "scale-color", {} },      .{ "change-color", {} },
        .{ "ie-hex-str", {} },      .{ "blackness", {} },        .{ "whiteness", {} },
        .{ "rgb", {} },             .{ "rgba", {} },             .{ "hsl", {} },
        .{ "hsla", {} },            .{ "hwb", {} },
        // List
                     .{ "index", {} },
        .{ "length", {} },          .{ "nth", {} },              .{ "set-nth", {} },
        .{ "append", {} },          .{ "join", {} },             .{ "zip", {} },
        .{ "list-separator", {} },  .{ "is-bracketed", {} },
        // String
            .{ "quote", {} },
        .{ "unquote", {} },         .{ "str-length", {} },       .{ "str-insert", {} },
        .{ "str-index", {} },       .{ "str-slice", {} },        .{ "to-upper-case", {} },
        .{ "to-lower-case", {} },   .{ "unique-id", {} },
        // Type/inspection
               .{ "type-of", {} },
        .{ "unit", {} },            .{ "unitless", {} },         .{ "comparable", {} },
        .{ "inspect", {} },
        // Selector
                .{ "is-superselector", {} }, .{ "simple-selectors", {} },
        // Map
        .{ "map-get", {} },         .{ "map-merge", {} },        .{ "map-remove", {} },
        .{ "map-keys", {} },        .{ "map-values", {} },       .{ "map-has-key", {} },
        // Math
        .{ "percentage", {} },      .{ "random", {} },           .{ "abs", {} },
        .{ "ceil", {} },            .{ "floor", {} },            .{ "round", {} },
        // Meta
        .{ "feature-exists", {} },  .{ "variable-exists", {} },  .{ "global-variable-exists", {} },
        .{ "function-exists", {} }, .{ "mixin-exists", {} },     .{ "content-exists", {} },
        .{ "call", {} },            .{ "get-function", {} },
        // if()
            .{ "if", {} },
    });
    return sass_funcs.has(name);
}

/// Returns true if `name` is a Sass built-in function not allowed in plain CSS.
fn isSassOnlyFunction(name: []const u8) bool {
    return isKnownSassBuiltinFunction(name) and !isCssAllowedBuiltinFunction(name);
}

// ---------------------------------------------------------------------------
// Plain CSS value validation
// ---------------------------------------------------------------------------

/// Validate a property value in a plain CSS passthrough context.
/// Returns SassError if Sass-specific syntax is detected.
///
/// Detects:
/// - Parent selector & in value
/// - Sass spread operator (...)
/// - Sass variables ($foo)
/// - Namespace function calls (ns.func())
/// - Sass-only functions (index(), length(), etc.)
/// - sass() conditions inside CSS if()
/// - Parentheses used as Sass lists (not function calls)
/// - Sass binary operators (y + z, y * z, y == z, etc.)
/// The official CLI's error for Sass written in plain CSS.
fn plainCssError(comptime msg: []const u8) EvalError {
    error_format.setContextMessage(msg);
    return EvalError.SassError;
}

/// The official CLI's error for `...` at `dots` in a plain CSS value: after
/// an identifier the first `.` starts a module member, with no value before
/// it a number, and after any other value the expression ends there.
fn plainCssRestError(s: []const u8, dots: usize) EvalError {
    var start = dots;
    while (start > 0 and (isIdentChar(s[start - 1]) or s[start - 1] >= 0x80)) start -= 1;
    if (start < dots) {
        const first = s[start];
        const is_number = std.ascii.isDigit(first) or
            (first == '-' and start + 1 < dots and std.ascii.isDigit(s[start + 1])) or
            (start > 0 and s[start - 1] == '.');
        if (!is_number and !(start > 0 and s[start - 1] == '#')) return plainCssError("Expected identifier.");
    } else if (dots == 0 or std.mem.indexOfScalar(u8, ")\"'%", s[dots - 1]) == null) {
        return plainCssError("Expected digit.");
    }
    var depth: usize = 0;
    for (s[0..dots]) |c| switch (c) {
        '(' => depth += 1,
        ')' => depth -|= 1,
        else => {},
    };
    return if (depth > 0) plainCssError("expected \")\".") else plainCssError("expected \";\".");
}

/// Parentheses that are no function call's: the official CLI reads `()`
/// as a missing expression and `(a: b)` as a missing `)`.
fn plainCssParenthesesError(s: []const u8, open: usize) EvalError {
    const close = scanMatchingParen(s, open + 1);
    const inner = std.mem.trim(u8, s[open + 1 .. @max(open + 1, close -| 1)], " \t\r\n");
    if (inner.len == 0) return plainCssError("Expected expression.");
    var depth: u32 = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        const c = inner[i];
        if (quote != 0) {
            if (c == '\\') i += 1 else if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '\\' => i += 1,
            '(', '[' => depth += 1,
            ')', ']' => depth -|= 1,
            ':', ',' => if (depth == 0) return plainCssError("expected \")\"."),
            else => {},
        }
    }
    return plainCssError("Parentheses aren't allowed in plain CSS.");
}

/// Whether the text before `end` is a hex escape (`\` and 1-6 hex digits),
/// which a following space ends.
fn endsHexEscape(s: []const u8, end: usize) bool {
    var i = end;
    var digits: usize = 0;
    while (i > 0 and digits < 6 and std.ascii.isHex(s[i - 1])) : (i -= 1) digits += 1;
    if (digits == 0) return false;
    // An odd run of backslashes starts an escape; an even one is escaped
    // backslashes.
    var slashes: usize = 0;
    while (i > 0 and s[i - 1] == '\\') : (i -= 1) slashes += 1;
    return slashes % 2 == 1;
}

pub fn validatePlainCssValue(val: []const u8) EvalError!void {
    const s = std.mem.trim(u8, val, " \t\n\r");
    if (s.len == 0) return;

    // Parent selector & in value
    if (std.mem.findScalar(u8, s, '&') != null) {
        return plainCssError("The parent selector isn't allowed in plain CSS.");
    }

    // Sass spread operator: "..."
    if (std.mem.find(u8, s, "...")) |dots| return plainCssRestError(s, dots);

    var si: usize = 0;
    var in_str: u8 = 0;
    var paren_depth: u32 = 0;
    while (si < s.len) {
        const c = s[si];
        // Inside a string: skip until closing quote
        if (in_str != 0) {
            if (c == '\\' and si + 1 < s.len) {
                si += 2;
                continue;
            }
            if (c == in_str) in_str = 0;
            si += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_str = c;
            si += 1;
            continue;
        }
        // A comment is skipped, parentheses and all.
        if (c == '/' and si + 1 < s.len and s[si + 1] == '*') {
            const close = std.mem.indexOfPos(u8, s, si + 2, "*/") orelse s.len;
            si = @min(s.len, close + 2);
            continue;
        }

        // Check parentheses BEFORE incrementing depth so we can inspect the function name.
        if (c == '(') {
            // At any depth: detect "ns.func(" (namespace function call)
            {
                var fe = si;
                while (fe > 0 and (s[fe - 1] == ' ' or s[fe - 1] == '\t')) : (fe -= 1) {}
                var fs = fe;
                while (fs > 0 and isIdentChar(s[fs - 1])) : (fs -= 1) {}
                if (fs > 0 and s[fs - 1] == '.') {
                    return plainCssError("Module namespaces aren't allowed in plain CSS.");
                }
            }
            if (paren_depth == 0) {
                // Top-level parens must be a function call
                if (si == 0) return plainCssParenthesesError(s, si);
                var func_end = si;
                while (func_end > 0 and (s[func_end - 1] == ' ' or s[func_end - 1] == '\t')) : (func_end -= 1) {}
                // A function's name is written right before its parenthesis;
                // the space that ends a hex escape (`\6c `) is the name's.
                if (func_end != si and !(func_end + 1 == si and endsHexEscape(s, func_end))) {
                    return plainCssParenthesesError(s, si);
                }
                var func_start = func_end;
                while (func_start > 0 and isIdentChar(s[func_start - 1])) : (func_start -= 1) {}
                const func_name = s[func_start..func_end];
                const prev_nonws: u8 = if (func_end > 0) s[func_end - 1] else 0;
                if (prev_nonws == 0 or
                    (!isIdentChar(prev_nonws) and prev_nonws != ')'))
                {
                    return plainCssParenthesesError(s, si);
                }
                // Sass-only function names are not allowed in plain CSS
                if (isSassOnlyFunction(func_name)) {
                    return plainCssError("This function isn't allowed in plain CSS.");
                }
                if (std.ascii.eqlIgnoreCase(func_name, "var")) {
                    const args_end = scanMatchingParen(s, si + 1);
                    try validatePlainCssVarArgs(s[si + 1 .. args_end - 1]);
                }
                // For CSS if(), detect sass() conditions inside the argument list
                if (std.ascii.eqlIgnoreCase(func_name, "if")) {
                    const args_end = scanMatchingParen(s, si + 1);
                    const if_args = s[si + 1 .. args_end - 1];
                    // CSS if() has a colon at depth 0 separating condition from value
                    var has_colon_depth0 = false;
                    {
                        var cd: u32 = 0;
                        var ci2: usize = 0;
                        while (ci2 < if_args.len) : (ci2 += 1) {
                            const ac = if_args[ci2];
                            if (ac == '(') {
                                cd += 1;
                                continue;
                            }
                            if (ac == ')') {
                                if (cd > 0) cd -= 1;
                                continue;
                            }
                            if (ac == ':' and cd == 0) {
                                has_colon_depth0 = true;
                                break;
                            }
                        }
                    }
                    if (has_colon_depth0 and containsSassCondition(if_args)) {
                        return plainCssError("sass() conditions aren't allowed in plain CSS");
                    }
                }
                // Math functions with empty args are invalid in plain CSS
                if (si + 1 < s.len and s[si + 1] == ')') {
                    if (std.ascii.eqlIgnoreCase(func_name, "calc") or
                        std.ascii.eqlIgnoreCase(func_name, "min") or
                        std.ascii.eqlIgnoreCase(func_name, "max") or
                        std.ascii.eqlIgnoreCase(func_name, "clamp"))
                    {
                        return plainCssError("Missing argument.");
                    }
                }
            }
            paren_depth += 1;
            si += 1;
            continue;
        }
        if (c == ')') {
            if (paren_depth > 0) paren_depth -= 1;
            si += 1;
            continue;
        }

        if (c == '$') {
            return plainCssError("Sass variables aren't allowed in plain CSS.");
        }

        // Only check operators at top level (paren_depth == 0)
        if (paren_depth == 0) {
            if ((c == '+' or c == '-' or c == '*' or c == '%') and
                si > 0 and si + 1 < s.len)
            {
                const prev = s[si - 1];
                const next = s[si + 1];
                if ((prev == ' ' or prev == '\t') and (next == ' ' or next == '\t')) {
                    return plainCssError("Operators aren't allowed in plain CSS.");
                }
            }
            if ((c == '<' or c == '>') and si > 0) {
                const prev = s[si - 1];
                if (prev == ' ' or prev == '\t') {
                    return plainCssError("Operators aren't allowed in plain CSS.");
                }
            }
            if (c == '=' and si > 0 and si + 1 < s.len) {
                const prev = s[si - 1];
                const next = s[si + 1];
                if (next == '=' and (prev == ' ' or prev == '\t')) {
                    return plainCssError("Operators aren't allowed in plain CSS.");
                }
                if (si >= 1 and prev == '!' and si >= 2) {
                    const pprev = s[si - 2];
                    if (pprev == ' ' or pprev == '\t') {
                        return plainCssError("Operators aren't allowed in plain CSS.");
                    }
                }
            }
        }

        si += 1;
    }
}

fn validatePlainCssVarArgs(args: []const u8) EvalError!void {
    var first_comma: ?usize = null;
    var depth: u32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const c = args[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < args.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_string = c;
            continue;
        }
        if (c == '(' or c == '[') {
            depth += 1;
            continue;
        }
        if ((c == ')' or c == ']') and depth > 0) {
            depth -= 1;
            continue;
        }
        if (c == ',' and depth == 0) {
            first_comma = i;
            break;
        }
    }

    if (first_comma) |comma_pos| {
        const prop_name = std.mem.trim(u8, args[0..comma_pos], " \t\n\r");
        if (prop_name.len == 0) return EvalError.SassError;

        const fallback = std.mem.trim(u8, args[comma_pos + 1 ..], " \t\n\r");
        if (fallback.len == 0) return;
        if (fallback[0] == ',') return EvalError.SassError;

        depth = 0;
        in_string = 0;
        i = 0;
        while (i < fallback.len) : (i += 1) {
            const c = fallback[i];
            if (in_string != 0) {
                if (c == '\\' and i + 1 < fallback.len) {
                    i += 1;
                    continue;
                }
                if (c == in_string) in_string = 0;
                continue;
            }
            if (c == '"' or c == '\'') {
                in_string = c;
                continue;
            }
            if (c == '(' or c == '[') {
                depth += 1;
                continue;
            }
            if ((c == ')' or c == ']') and depth > 0) {
                depth -= 1;
                continue;
            }
            if (depth == 0 and (c == '{' or c == '}')) return EvalError.SassError;
        }
    }
}

fn selectorCharIsEscaped(sel: []const u8, idx: usize) bool {
    if (idx == 0 or idx >= sel.len) return false;
    var backslash_count: usize = 0;
    var cursor = idx;
    while (cursor > 0) {
        cursor -= 1;
        if (sel[cursor] != '\\') break;
        backslash_count += 1;
    }
    return (backslash_count & 1) == 1;
}

/// Validate a CSS selector in a plain CSS passthrough context.
/// Returns SassError if any SCSS-specific syntax is detected.
/// is_top_level: true if the selector is at the top level of the CSS file.
/// Leading combinators are only errors at the top level.
pub fn validatePlainCssSelector(sel: []const u8, is_top_level: bool) EvalError!void {
    const s = std.mem.trim(u8, sel, " \t\n\r");
    if (s.len == 0) return;

    // Interpolation is not allowed in plain CSS selectors.
    if (std.mem.find(u8, s, "#{") != null) {
        return plainCssError("Interpolation isn't allowed in plain CSS.");
    }

    // Placeholder selectors (%foo) are not allowed in plain CSS.
    // Check each comma-separated part.
    var part_start: usize = 0;
    while (part_start < s.len) {
        var part_end = part_start;
        while (part_end < s.len and s[part_end] != ',') : (part_end += 1) {}
        const part = std.mem.trim(u8, s[part_start..part_end], " \t\n\r");
        if (part.len > 0 and part[0] == '%') {
            return plainCssError("Placeholder selectors aren't allowed in plain CSS.");
        }
        // Leading combinator at top level only: selector starts with >, ~, +
        if (is_top_level and part.len > 0 and (part[0] == '>' or part[0] == '~' or part[0] == '+')) {
            return plainCssError("Top-level leading combinators aren't allowed in plain CSS.");
        }
        part_start = part_end + 1;
    }

    // Check for "nested property" pattern: selector contains a colon that is
    // followed by a space (not part of a pseudo-class like `:hover`).
    //This catches both `x: {` (colon at end  ->  selector = "x:") and
    //`b: c {` (colon with space  ->  selector = "b: c").
    // In valid CSS, pseudo-classes have `:identifier` with no space after colon.
    {
        var ci: usize = 0;
        while (ci < s.len) {
            if (s[ci] == ':') {
                //Colon at end  ->  nested property
                if (ci + 1 >= s.len) {
                    return plainCssError("Nested declarations aren't allowed in plain CSS.");
                }
                // Colon followed by space or another colon (::pseudo-element is ok,
                // but `: ` is a nested property indicator)
                if (s[ci + 1] == ' ' or s[ci + 1] == '\t') {
                    return plainCssError("Nested declarations aren't allowed in plain CSS.");
                }
            }
            ci += 1;
        }
    }

    // Check for trailing combinator: selector ends with >, ~, + (possibly
    // preceded by whitespace). This is `a > ` before `{`.
    const last_non_ws = blk: {
        var i = s.len;
        while (i > 0) {
            i -= 1;
            if (s[i] != ' ' and s[i] != '\t' and s[i] != '\n' and s[i] != '\r') {
                break :blk s[i];
            }
        }
        break :blk @as(u8, 0);
    };
    if (last_non_ws == '>' or last_non_ws == '~' or last_non_ws == '+') {
        return plainCssError("expected selector.");
    }

    // Parent selector with suffix: `&foo` (& followed by non-whitespace/non-special)
    // This is an SCSS-specific extension not allowed in plain CSS.
    var si: usize = 0;
    while (si < s.len) {
        if (s[si] == '&') {
            if (selectorCharIsEscaped(s, si)) {
                si += 1;
                continue;
            }
            si += 1;
            // Skip over whitespace
            while (si < s.len and (s[si] == ' ' or s[si] == '\t')) : (si += 1) {}
            // If followed by a non-{ non-space non-end char, it's a suffix
            if (si < s.len and s[si] != '{' and s[si] != ',' and s[si] != ' ' and
                s[si] != '\t' and s[si] != '\n' and s[si] != '\r' and
                s[si] != ':' and s[si] != '.' and s[si] != '#' and
                s[si] != '[' and s[si] != '>' and s[si] != '~' and s[si] != '+')
            {
                return plainCssError("Parent selectors can't have suffixes in plain CSS.");
            }
            continue;
        }
        si += 1;
    }
}

test "validate: plain css selector allows escaped ampersand literal" {
    try validatePlainCssSelector(".\\[\\.component-button\\:hover_\\&\\]\\:u-opacity-100", true);
}

// ---------------------------------------------------------------------------
// Media query validation
// ---------------------------------------------------------------------------

/// Validate a single parenthesized media feature for range syntax errors.
/// Checks:
/// - More than 2 comparison operators (invalid triple-range)
/// - Mismatched direction (e.g., (1px > width < 2px))
/// - Spaced operators like "< =" (should be "<=")
const missing_media_condition = "expected media condition in parentheses.";

fn validateMediaRangeFeature(inner: []const u8) EvalError!void {
    const s = std.mem.trim(u8, inner, " \t\r\n");
    if (s.len == 0) return;

    // Count comparison operators at top level (not inside nested parens)
    const Op = enum { lt, lte, gt, gte, eq };
    var ops: [4]Op = undefined;
    var op_count: usize = 0;
    var i: usize = 0;
    var depth: u32 = 0;
    var saw_comparison = false;

    while (i < s.len) {
        if (s[i] == '(') {
            depth += 1;
            i += 1;
            continue;
        }
        if (s[i] == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        if (depth > 0) {
            i += 1;
            continue;
        }

        if (s[i] == ':' and saw_comparison) {
            return conditionError("expected \")\".");
        }

        // Check for spaced operator: "< =" or "> ="
        if ((s[i] == '<' or s[i] == '>') and i + 2 < s.len) {
            const next = std.mem.trimStart(u8, s[i + 1 ..], " \t");
            if (next.len > 0 and next[0] == '=' and
                (s[i + 1] == ' ' or s[i + 1] == '\t'))
            {
                return conditionError("Expected expression.");
            }
        }

        var op: ?Op = null;
        if (s[i] == '<') {
            if (i + 1 < s.len and s[i + 1] == '=') {
                op = .lte;
                i += 2;
            } else {
                op = .lt;
                i += 1;
            }
        } else if (s[i] == '>') {
            if (i + 1 < s.len and s[i + 1] == '=') {
                op = .gte;
                i += 2;
            } else {
                op = .gt;
                i += 1;
            }
        } else if (s[i] == '=') {
            op = .eq;
            i += 1;
        } else {
            i += 1;
            continue;
        }

        if (op) |o| {
            if (op_count >= 4) return conditionError("expected \")\".");
            ops[op_count] = o;
            op_count += 1;
            saw_comparison = true;
        }
    }

    // More than 2 comparison operators is invalid
    if (op_count > 2) return conditionError("expected \")\".");

    // 2 operators: check they are in the same direction (both < family or both > family)
    if (op_count == 2) {
        const is_lt = ops[0] == .lt or ops[0] == .lte;
        const is_gt = ops[0] == .gt or ops[0] == .gte;
        const second_lt = ops[1] == .lt or ops[1] == .lte;
        const second_gt = ops[1] == .gt or ops[1] == .gte;
        // Both must be in the same direction (or second is eq which is error anyway)
        if (is_lt and !second_lt) return conditionError("expected \")\".");
        if (is_gt and !second_gt) return conditionError("expected \")\".");
        // eq = eq is also invalid (two = operators)
        if (ops[0] == .eq or ops[1] == .eq) return conditionError("expected \")\".");
    }
}

/// Validate @media query prelude for invalid syntax patterns.
/// Called after normalization (lowercase keywords, whitespace collapse).
pub fn validateMediaQueryPrelude(prelude: []const u8, had_interpolation: bool) EvalError!void {
    const t = std.mem.trim(u8, prelude, " \t\n\r");
    if (t.len == 0) return;

    // Check for missing space: not(, and(, or( without space between keyword and paren
    var vi: usize = 0;
    while (vi < t.len) {
        if (t[vi] == '"' or t[vi] == '\'') {
            const q = t[vi];
            vi += 1;
            while (vi < t.len and t[vi] != q) : (vi += 1) {
                if (t[vi] == '\\') vi += 1;
            }
            vi += 1;
            continue;
        }
        if (t[vi] == '(') {
            // Find the matching closing paren
            var depth: u32 = 1;
            const paren_start = vi;
            vi += 1;
            while (vi < t.len and depth > 0) {
                if (css_utils.mediaOpaqueEnd(t, vi)) |end| {
                    vi = end;
                    continue;
                }
                if (t[vi] == '(') depth += 1 else if (t[vi] == ')') depth -= 1;
                vi += 1;
            }
            // Validate the content of this paren group as a potential
            // range-format media feature (e.g., (value < ident < value))
            if (paren_start + 1 < vi and vi <= t.len) {
                const paren_inner = t[paren_start + 1 .. vi - 1];
                try validateMediaRangeFeature(paren_inner);
            }
            continue;
        }
        const before_ok = vi == 0 or !isIdentChar(t[vi - 1]);
        if (before_ok) {
            if (vi + 4 <= t.len and
                t[vi] == 'n' and t[vi + 1] == 'o' and t[vi + 2] == 't' and t[vi + 3] == '(')
            {
                return conditionError("Expected whitespace.");
            }
            if (vi + 4 <= t.len and
                t[vi] == 'a' and t[vi + 1] == 'n' and t[vi + 2] == 'd' and t[vi + 3] == '(')
            {
                return conditionError("Expected whitespace.");
            }
            if (vi + 3 <= t.len and
                t[vi] == 'o' and t[vi + 1] == 'r' and t[vi + 2] == '(')
            {
                return conditionError("Expected whitespace.");
            }
        }
        vi += 1;
    }
    try validateMediaQueryLogic(t, had_interpolation);
}

fn skipParenGroupMedia(text: []const u8) []const u8 {
    if (text.len == 0) return text;
    if (text[0] != '(') {
        var j: usize = 0;
        while (j < text.len and text[j] != ' ' and text[j] != '\t' and
            text[j] != '(' and text[j] != ')') : (j += 1)
        {}
        return text[j..];
    }
    var depth: u32 = 1;
    var idx: usize = 1;
    // A parenthesis in a string, in a comment, or after a backslash is text.
    while (idx < text.len and depth > 0) {
        if (css_utils.mediaOpaqueEnd(text, idx)) |end| {
            idx = end;
            continue;
        }
        if (text[idx] == '(') depth += 1 else if (text[idx] == ')') depth -= 1;
        idx += 1;
    }
    return text[@min(idx, text.len)..];
}

/// Validate @media query logic: detect and/or mixing, trailing keywords, etc.
/// had_interpolation: true when the prelude contained #{...} interpolation.
fn validateMediaQueryLogic(t: []const u8, had_interpolation: bool) EvalError!void {
    const s = std.mem.trim(u8, t, " \t\n\r");
    if (s.len == 0) return;

    // Split by top-level commas and validate each media query independently.
    // Media query lists are comma-separated, and each query is independent
    // (e.g., "@media screen and (foo: 1), not print" has two queries).
    {
        var start: usize = 0;
        var depth: u32 = 0;
        var in_string: u8 = 0;
        var ci: usize = 0;
        while (ci < s.len) : (ci += 1) {
            const ch = s[ci];
            if (in_string != 0) {
                if (ch == '\\' and ci + 1 < s.len) {
                    ci += 1;
                    continue;
                }
                if (ch == in_string) in_string = 0;
                continue;
            }
            if (ch == '"' or ch == '\'') {
                in_string = ch;
                continue;
            }
            if (ch == '(') {
                depth += 1;
                continue;
            }
            if (ch == ')' and depth > 0) {
                depth -= 1;
                continue;
            }
            if (ch == ',' and depth == 0) {
                const part = std.mem.trim(u8, s[start..ci], " \t\n\r");
                if (part.len > 0) {
                    try validateSingleMediaQuery(part, had_interpolation);
                }
                start = ci + 1;
            }
        }
        // Validate last part
        const last = std.mem.trim(u8, s[start..], " \t\n\r");
        if (last.len > 0) {
            try validateSingleMediaQuery(last, had_interpolation);
        }
        return;
    }
}

fn validateSingleMediaQuery(t: []const u8, had_interpolation: bool) EvalError!void {
    const s = std.mem.trim(u8, t, " \t\n\r");
    if (s.len == 0) return;

    // Standalone "not" without anything - invalid (e.g. @media not {...})
    if (s.len == 3 and s[0] == 'n' and s[1] == 'o' and s[2] == 't') {
        return conditionError(missing_media_condition);
    }

    var pos: usize = 0;
    var found_and: bool = false;
    var found_or: bool = false;
    var has_type_query: bool = false;
    //Whether we just consumed a "not (cond)" -- any following and/or is invalid.
    var after_not_cond: bool = false;
    // Whether the immediately preceding token was from interpolation.
    // "or" after interpolation is disallowed in Sass.
    // True when had_interpolation and the query starts with a paren (the interp result).
    var prev_was_interp: bool = had_interpolation and (s.len > 0 and s[0] == '(');

    const first_tok = std.mem.trimStart(u8, s, " \t");
    if (first_tok.len > 0 and first_tok[0] != '(') {
        has_type_query = true;
    }

    pos = 0;
    while (pos < s.len) {
        if (s[pos] == ' ' or s[pos] == '\t') {
            pos += 1;
            continue;
        }
        if (s[pos] == '(') {
            const rest_slice = skipParenGroupMedia(s[pos..]);
            pos = s.len - rest_slice.len;
            after_not_cond = false;
            // When the paren group is the result of an interpolation (prev_was_interp),
            // keep the flag so that "or"/"and" after it is detected as an error.
            // Otherwise clear the flag.
            if (!prev_was_interp) {
                prev_was_interp = false;
            }
            // Note: prev_was_interp stays true until consumed by or/and check
            continue;
        }
        const rem = s[pos..];
        if (rem.len >= 3 and rem[0] == 'a' and rem[1] == 'n' and rem[2] == 'd' and
            (rem.len == 3 or rem[3] == ' ' or rem[3] == '(' or rem[3] == '{'))
        {
            const after = if (rem.len > 3) std.mem.trimStart(u8, rem[3..], " \t") else "";
            if (after.len == 0) return conditionError(missing_media_condition);
            if (found_or) return conditionError("expected \"{\".");
            // "and" after "not (cond)" is not valid
            if (after_not_cond) return conditionError("expected \"{\".");
            found_and = true;
            after_not_cond = false;
            prev_was_interp = false;
            pos += 3;
            continue;
        }
        if (rem.len >= 2 and rem[0] == 'o' and rem[1] == 'r' and
            (rem.len == 2 or rem[2] == ' ' or rem[2] == '(' or rem[2] == '{'))
        {
            const after = if (rem.len > 2) std.mem.trimStart(u8, rem[2..], " \t") else "";
            if (after.len == 0) return conditionError(missing_media_condition);
            if (found_and) return conditionError("expected \"{\".");
            if (has_type_query) return conditionError("expected \"{\".");
            // "or" after interpolation is not allowed
            if (prev_was_interp) return conditionError("expected \"{\".");
            // "or" after "not (cond)" is not valid
            if (after_not_cond) return conditionError("expected \"{\".");
            found_or = true;
            after_not_cond = false;
            prev_was_interp = false;
            pos += 2;
            continue;
        }
        if (rem.len >= 3 and rem[0] == 'n' and rem[1] == 'o' and rem[2] == 't' and
            (rem.len == 3 or rem[3] == ' ' or rem[3] == '{'))
        {
            // "not" after "and" is valid: "a and not (b)"
            // "not" after "or" is NOT valid (Sass restriction)
            if (found_or) return conditionError(missing_media_condition);
            // Check what follows "not":
            // - If followed by ( then it's "not (...)" - valid
            // - If followed by a word then it's "not media-type" which is valid at top level
            //   (e.g. "not print") but not after "and"
            const after_nt = if (rem.len > 3) std.mem.trimStart(u8, rem[3..], " \t") else "";
            if (after_nt.len == 0) return conditionError(missing_media_condition); // trailing "not"
            if (after_nt[0] != '(' and found_and) return conditionError(missing_media_condition);
            // If "not (cond)" pattern: consume the paren group now so the
            // subsequent paren-handling code does not reset after_not_cond.
            if (after_nt.len > 0 and after_nt[0] == '(') {
                const paren_rest = skipParenGroupMedia(after_nt);
                const after_cond = std.mem.trimStart(u8, paren_rest, " \t");
                if (after_cond.len > 0 and after_cond[0] != '{') {
                    after_not_cond = true;
                }
                // Advance pos past "not" and the paren group
                // after_nt starts at rem[3..] trimmed, so compute its offset in s
                const after_nt_start = pos + 3 + (rem[3..].len - after_nt.len);
                // paren_rest is after the paren group in after_nt
                const consumed = after_nt.len - paren_rest.len;
                pos = after_nt_start + consumed;
            } else {
                pos += 3;
            }
            prev_was_interp = false;
            continue;
        }
        after_not_cond = false;
        prev_was_interp = false;
        while (pos < s.len and s[pos] != ' ' and s[pos] != '\t' and
            s[pos] != '(' and s[pos] != ')')
        {
            pos += 1;
        }
        // A parenthesis that closes nothing ends the query, and nothing
        // may follow it. Without this the scan would never move on.
        if (pos < s.len and s[pos] == ')') return conditionError("expected no more input.");
    }
}

// ---------------------------------------------------------------------------
// @supports validation
// ---------------------------------------------------------------------------

/// Validate @supports prelude for invalid syntax.
/// The official CLI's message for a malformed condition.
fn conditionError(comptime msg: []const u8) EvalError {
    error_format.setContextMessage(msg);
    return EvalError.SassError;
}

/// Set while a condition that has been evaluated is checked: a name or a
/// value may then be empty, as `null` is written. In the source it may not,
/// which the resolver checks.
pub threadlocal var supports_text_is_evaluated: bool = false;

pub fn validateSupportsPrelude(prelude: []const u8) EvalError!void {
    const t = std.mem.trim(u8, prelude, " \t\n\r");
    if (t.len == 0) return conditionError("expected \"(\".");

    if (t[0] == '(') {
        try validateSupportsConditionListOp(t, 0, false);
        return;
    }
    if (std.ascii.eqlIgnoreCase(t, "not")) return conditionError("expected \"(\".");

    // "not " - valid start if followed by ( group or function call; the
    // space may be left out before a group.
    if (t.len >= 4 and t[0] == 'n' and t[1] == 'o' and t[2] == 't' and (t[3] == ' ' or t[3] == '(')) {
        const after = std.mem.trimStart(u8, t[3..], " \t");
        if (after.len == 0) return conditionError("expected \"(\".");
        if (after[0] == '(') {
            // "not" takes exactly one condition - no trailing and/or
            const not_idx = matchingParenEnd(after, 0) orelse after.len;
            try validateSupportsParenCondition(after[0..not_idx]);
            const not_rest = std.mem.trim(u8, after[not_idx..], " \t\n\r");
            if (not_rest.len > 0) return conditionError("expected \"{\".");
            return;
        }
        // "not ident(...)" - function call form
        const not_ident_end = supportsNameEnd(after);
        if (not_ident_end > 0 and not_ident_end < after.len and after[not_ident_end] == '(') {
            return;
        }
        return conditionError("Expected @supports condition.");
    }

    // Could be a function call: ident(...)
    const ident_end = supportsNameEnd(t);
    if (ident_end > 0 and ident_end < t.len and t[ident_end] == '(') {
        return;
    }

    return conditionError("Expected @supports condition.");
}

/// The end of the name at the start of `s`, in which a character may be
/// escaped.
fn supportsNameEnd(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            if (isHexDigit(s[i])) {
                // Up to six digits, and one whitespace that ends them.
                var digits: usize = 0;
                while (i < s.len and digits < 6 and isHexDigit(s[i])) : (digits += 1) i += 1;
                if (i < s.len and isWhitespace(s[i])) i += 1;
            } else i += 1;
        } else if (isIdentChar(s[i]) or s[i] == '-' or s[i] >= 0x80) {
            i += 1;
        } else break;
    }
    return i;
}

/// The index after the `)` that closes the `(` at `open`, skipping strings
/// and escapes.
fn matchingParenEnd(s: []const u8, open: usize) ?usize {
    var depth: u32 = 0;
    var in_string: u8 = 0;
    // A URL is text only in the value of a declaration; as a condition
    // its parentheses hold comments.
    var in_value = false;
    var i = open;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            continue;
        }
        if (c == '/' and i + 1 < s.len and s[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, s, i + 2, "*/") orelse return null;
            i = close + 1;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => {
                // The contents of an unquoted URL are text.
                if (in_value) if (css_utils.unquotedUrlClose(s, i)) |url_close| {
                    if (depth == 0) return url_close + 1;
                    i = url_close;
                    continue;
                };
                depth += 1;
            },
            ':' => if (depth == 1) {
                in_value = true;
            },
            ')' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        }
    }
    return null;
}

/// Validate the content inside a @supports paren group.
fn validateSupportsParenCondition(text: []const u8) EvalError!void {
    if (text.len < 2 or text[0] != '(' or text[text.len - 1] != ')') return EvalError.SassError;
    const inner_raw = text[1 .. text.len - 1];
    const inner = std.mem.trim(u8, inner_raw, " \t\n\r");
    if (inner.len == 0) return conditionError("Expected identifier.");

    if (inner[0] == '(') {
        try validateSupportsConditionListOp(inner, 0, true);
        return;
    }

    // "not " inside parens
    if (inner.len >= 4 and inner[0] == 'n' and inner[1] == 'o' and inner[2] == 't' and inner[3] == ' ') {
        const after_not = std.mem.trimStart(u8, inner[4..], " \t\n\r");
        // `not` takes one condition, a group or a function, which ends the group.
        const open = supportsNameEnd(after_not);
        // A function's name is an identifier.
        const name_ok = open == 0 or (isIdentStart(after_not[0]) and
            !(after_not[0] == '-' and (open == 1 or std.ascii.isDigit(after_not[1]))));
        if (!name_ok) return conditionError("expected \"(\".");
        if (open >= after_not.len or after_not[open] != '(') {
            return conditionError("Expected @supports condition.");
        }
        const close = matchingParenEnd(after_not, open) orelse return;
        if (std.mem.trim(u8, after_not[close..], " \t\n\r").len > 0) {
            return conditionError("expected \")\".");
        }
        return;
    }

    // "not(" without space - invalid
    if (inner.len >= 4 and inner[0] == 'n' and inner[1] == 'o' and inner[2] == 't' and inner[3] == '(') {
        return EvalError.SassError;
    }

    // Declaration conditions need a syntactically valid property/value pair.
    // This intentionally allows dynamic property names like `(1 + 1: b)` while
    // still rejecting malformed forms such as `(a !:$)` and `(--a:)`.
    if (findDeclarationColon(inner_raw) != null) {
        try validateSupportsDeclarationText(inner_raw);
        return;
    }

    // CSS @supports accepts "general-enclosed" which is any non-empty content
    // in parens, EXCEPT content that starts with a digit (not a valid identifier).
    if (std.ascii.isDigit(inner[0])) {
        return conditionError("Expected identifier.");
    }
}

/// The name of a declaration condition is a Sass expression: `!` may only
/// start `!important`, and an operator needs an operand after it.
pub fn validateSupportsDeclarationName(prop: []const u8) EvalError!void {
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < prop.len) : (i += 1) {
        const c = prop[i];
        if (in_string != 0) {
            if (c == '\\') {
                i += 1;
            } else if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            // An escaped character is part of a name.
            '\\' => i += 1,
            '/' => if (i + 1 < prop.len and prop[i + 1] == '*') {
                const close = std.mem.indexOfPos(u8, prop, i + 2, "*/") orelse prop.len;
                i = @min(prop.len, close + 2) - 1;
            },
            '!' => {
                var j = i + 1;
                while (j < prop.len and isWhitespace(prop[j])) j += 1;
                if (j == prop.len) return conditionError("expected \":\".");
                var k = j;
                while (k < prop.len and isIdentChar(prop[k])) k += 1;
                if (!std.ascii.eqlIgnoreCase(prop[j..k], "important")) return conditionError("Expected \"important\".");
                i = k - 1;
            },
            else => {},
        }
    }
    var word_start = prop.len;
    while (word_start > 0 and isIdentChar(prop[word_start - 1])) word_start -= 1;
    // An operator is a word of its own, after a space.
    if (word_start > 0 and isWhitespace(prop[word_start - 1])) {
        const word = prop[word_start..];
        if (std.ascii.eqlIgnoreCase(word, "not") or std.ascii.eqlIgnoreCase(word, "and") or std.ascii.eqlIgnoreCase(word, "or")) {
            return conditionError("Expected expression.");
        }
    }
}

fn validateSupportsDeclarationText(inner: []const u8) EvalError!void {
    const colon_pos = findDeclarationColon(inner) orelse return EvalError.SassError;
    const prop = std.mem.trim(u8, inner[0..colon_pos], " \t\n\r");
    const value_raw = inner[colon_pos + 1 ..];

    if (prop.len == 0) {
        if (supports_text_is_evaluated) return;
        return conditionError("Expected identifier.");
    }

    const is_custom = prop.len >= 2 and prop[0] == '-' and prop[1] == '-';
    if (is_custom) {
        if (value_raw.len == 0) return conditionError("Expected token.");
        return;
    }

    // The name's syntax is checked in the source, before interpolation.

    const value = std.mem.trim(u8, value_raw, " \t\n\r");
    if (value.len == 0 and !supports_text_is_evaluated) return EvalError.SassError;
}

/// Validate a @supports condition list; `prev_op` is the `and` (`a`) or
/// `or` (`r`) that came before, and `nested` whether it is in parentheses.
fn validateSupportsConditionListOp(t: []const u8, prev_op: u8, nested: bool) EvalError!void {
    try stack_guard.check();
    const s = std.mem.trim(u8, t, " \t\n\r");
    if (s.len == 0) return conditionError("expected \"(\".");

    if (s[0] != '(') {
        const ident_end = supportsNameEnd(s);
        if (ident_end == 3 and std.ascii.eqlIgnoreCase(s[0..3], "not")) {
            return conditionError("\"not\" is not a valid identifier here.");
        }
        if (ident_end == 0 or ident_end >= s.len or s[ident_end] != '(') {
            return conditionError("expected \"(\".");
        }
        return;
    }

    const idx = matchingParenEnd(s, 0) orelse return EvalError.SassError;

    try validateSupportsParenCondition(s[0..idx]);

    const rest = std.mem.trim(u8, s[idx..], " \t\n\r");
    if (rest.len == 0) return;
    if (std.ascii.eqlIgnoreCase(rest, "and") or std.ascii.eqlIgnoreCase(rest, "or")) return conditionError("expected \"(\".");

    if (rest.len >= 4 and std.ascii.eqlIgnoreCase(rest[0..3], "and") and isWhitespace(rest[3])) {
        if (prev_op == 'r') return conditionError("Expected \"or\".");
        const rest_after = std.mem.trimStart(u8, rest[4..], " \t\n\r");
        if (rest_after.len >= 4 and rest_after[0] == 'n' and rest_after[1] == 'o' and
            rest_after[2] == 't' and rest_after[3] == '(')
        {
            return conditionError("\"not\" is not a valid identifier here.");
        }
        try validateSupportsConditionListOp(rest_after, 'a', nested);
        return;
    }
    if (rest.len >= 3 and std.ascii.eqlIgnoreCase(rest[0..2], "or") and isWhitespace(rest[2])) {
        if (prev_op == 'a') return conditionError("Expected \"and\".");
        const rest_after = std.mem.trimStart(u8, rest[3..], " \t\n\r");
        try validateSupportsConditionListOp(rest_after, 'r', nested);
        return;
    }

    // A word after a condition was meant as its operator.
    if (isIdentStart(rest[0])) {
        if (prev_op == 'r') return conditionError("Expected \"or\".");
        return conditionError("Expected \"and\".");
    }
    if (nested) return conditionError("expected \")\".");
    return conditionError("expected \"{\".");
}

// ---------------------------------------------------------------------------
// Unicode range validation
// ---------------------------------------------------------------------------

/// Validate a unicode range token (U+XXXX, U+XXXX-YYYY, U+XX??).
pub fn validateUnicodeRange(text: []const u8) EvalError!void {
    if (text.len < 2) return EvalError.SassError;
    if (text[0] != 'U' and text[0] != 'u') return EvalError.SassError;
    if (text[1] != '+') return EvalError.SassError;

    var uri: usize = 2;
    if (uri >= text.len or (!isHexDigit(text[uri]) and text[uri] != '?')) return conditionError("Expected hex digit or \"?\".");

    var hex_count: usize = 0;
    while (uri < text.len and isHexDigit(text[uri])) : (uri += 1) {
        hex_count += 1;
    }
    var q_count: usize = 0;
    while (uri < text.len and text[uri] == '?') : (uri += 1) {
        q_count += 1;
    }
    const total_first = hex_count + q_count;
    if (total_first > 6) return conditionError("Expected at most 6 digits.");
    if (total_first == 0) return EvalError.SassError;

    if (uri >= text.len) return;

    if (q_count > 0) {
        return EvalError.SassError;
    }

    if (text[uri] != '-') return EvalError.SassError;
    uri += 1;

    if (uri >= text.len or !isHexDigit(text[uri])) return conditionError("Expected hex digit.");

    var hex2_count: usize = 0;
    while (uri < text.len and isHexDigit(text[uri])) : (uri += 1) {
        hex2_count += 1;
    }
    if (hex2_count > 6) return conditionError("Expected at most 6 digits.");

    // `u+123-abc-def` goes on as an identifier would.
    if (uri < text.len and (text[uri] == '-' or std.ascii.isAlphanumeric(text[uri]) or text[uri] == '_')) return conditionError("Expected end of identifier.");
    if (uri < text.len) return conditionError("expected \";\".");
}
