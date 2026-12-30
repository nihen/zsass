//! The first syntax error in a style rule's selector, as the official CLI
//! reports it: its message and the offset it is reported at.
//!
//! Only what the official CLI was seen to reject is reported; text this
//! check does not understand is left to the selector parser.

const std = @import("std");
const stack_guard = @import("../runtime/stack_guard.zig");

pub const Problem = struct {
    message: []const u8,
    offset: usize,
};

/// Two compound selectors with no whitespace between them, `[a]b`: where
/// the first starts, the second starts, and the second ends.
pub const Adjacent = struct { start: usize, split: usize, end: usize };

pub const max_adjacent = 16;

const expected_identifier = "Expected identifier.";
const expected_selector = "expected selector.";

const Parser = struct {
    text: []const u8,
    i: usize = 0,
    problem: ?Problem = null,
    /// Text read as a selector alone, not as a statement of a stylesheet.
    text_only: bool = false,
    adjacent: [max_adjacent]Adjacent = undefined,
    adjacent_len: usize = 0,

    /// A character that would end the statement a selector is in.
    fn statementEnd(self: *Parser) error{Invalid} {
        if (self.text_only) return self.fail(expected_selector, self.i);
        if (self.peek(0) == '!') return self.fail("expected \"{\".", self.i);
        return error.Invalid;
    }

    fn fail(self: *Parser, message: []const u8, offset: usize) error{Invalid} {
        self.problem = .{ .message = message, .offset = offset };
        return error.Invalid;
    }

    fn peek(self: *const Parser, ahead: usize) u8 {
        const at = self.i + ahead;
        return if (at < self.text.len) self.text[at] else 0;
    }

    fn atEnd(self: *const Parser) bool {
        return self.i >= self.text.len;
    }

    fn skipWhitespace(self: *Parser) bool {
        const start = self.i;
        while (self.i < self.text.len and isWhitespace(self.text[self.i])) self.i += 1;
        return self.i > start;
    }

    /// An identifier, or the offset at which one fails to start.
    fn identifier(self: *Parser) error{Invalid}!void {
        if (self.peek(0) == '-') {
            self.i += 1;
            if (self.peek(0) == '-') {
                self.i += 1;
                self.nameRest();
                return;
            }
        }
        if (!self.nameStart()) return self.fail(expected_identifier, self.i);
        self.nameRest();
    }

    fn nameStart(self: *Parser) bool {
        const c = self.peek(0);
        if (c == '\\') {
            self.escape();
            return true;
        }
        if (std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80) {
            self.i += 1;
            return true;
        }
        return false;
    }

    fn nameRest(self: *Parser) void {
        while (!self.atEnd()) {
            const c = self.peek(0);
            if (c == '\\') {
                self.escape();
            } else if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c >= 0x80) {
                self.i += 1;
            } else break;
        }
    }

    fn escape(self: *Parser) void {
        self.i += 1;
        if (self.atEnd()) return;
        if (std.ascii.isHex(self.peek(0))) {
            var n: usize = 0;
            while (n < 6 and std.ascii.isHex(self.peek(0))) : (n += 1) self.i += 1;
            if (isWhitespace(self.peek(0))) self.i += 1;
        } else self.i += 1;
    }

    fn startsName(self: *const Parser, ahead: usize) bool {
        const c = self.peek(ahead);
        return std.ascii.isAlphabetic(c) or c == '_' or c == '\\' or c >= 0x80 or
            (c == '-' and (self.peek(ahead + 1) == '-' or std.ascii.isAlphabetic(self.peek(ahead + 1)) or
                self.peek(ahead + 1) == '_' or self.peek(ahead + 1) == '\\' or self.peek(ahead + 1) >= 0x80));
    }

    /// A list of complex selectors up to `)` or the end.
    fn selectorList(self: *Parser, in_parens: bool) error{Invalid}!void {
        // Pseudo-class arguments nest without bound.
        if (stack_guard.overflowed()) return error.Invalid;
        var first = true;
        while (true) {
            _ = self.skipWhitespace();
            const start = self.i;
            try self.complex(in_parens);
            // Only a list's first selector may not be left out.
            if ((in_parens or first) and self.i == start and !(first and !in_parens and self.atEnd()))
                return self.fail(expected_selector, self.i);
            first = false;
            _ = self.skipWhitespace();
            if (self.peek(0) != ',') return;
            self.i += 1;
        }
    }

    fn complex(self: *Parser, in_parens: bool) error{Invalid}!void {
        var pending: ?Adjacent = null;
        while (!self.atEnd()) {
            _ = self.skipWhitespace();
            const c = self.peek(0);
            switch (c) {
                0, ',' => return,
                ')' => {
                    if (in_parens) return;
                    return error.Invalid;
                },
                '>', '+', '~' => self.i += 1,
                '{', '}', ';', '!' => return self.statementEnd(),
                else => {
                    const before = self.i;
                    try self.compound();
                    if (self.i == before) return self.fail(expected_selector, self.i);
                    if (pending) |p| {
                        if (self.adjacent_len < max_adjacent) {
                            self.adjacent[self.adjacent_len] = .{ .start = p.start, .split = p.split, .end = self.i };
                            self.adjacent_len += 1;
                        }
                        pending = null;
                    }
                    // A type selector or a namespace right after a compound
                    // selector starts another one.
                    if (self.startsName(0) or self.peek(0) == '|') pending = .{ .start = before, .split = self.i, .end = self.i };
                    // A compound selector ends at whitespace, a combinator,
                    // a comma or a parenthesis.
                    switch (self.peek(0)) {
                        0, ',', '>', '+', '~' => {},
                        ')' => if (!in_parens) return error.Invalid,
                        '{', '}', ';', '!' => return self.statementEnd(),
                        // A type selector after an attribute starts another
                        // compound: `[a]b` is `[a] b`.
                        else => if (!isWhitespace(self.peek(0)) and !self.startsName(0) and self.peek(0) != '*' and self.peek(0) != '|') return self.fail(expected_selector, self.i),
                    }
                },
            }
        }
    }

    fn compound(self: *Parser) error{Invalid}!void {
        var first = true;
        while (!self.atEnd()) : (first = false) {
            const c = self.peek(0);
            switch (c) {
                '&' => {
                    if (!first) return self.fail("\"&\" may only used at the beginning of a compound selector.", self.i);
                    self.i += 1;
                    // A suffix: `&-a`, `&__b`.
                    self.nameRest();
                },
                // After a compound, a type or universal selector starts
                // another: `.a*` is `.a *`.
                '*' => {
                    if (!first) return;
                    self.i += 1;
                    try self.namespaceRest();
                },
                '|' => {
                    if (!first) return;
                    self.i += 1;
                    if (self.peek(0) == '*') self.i += 1 else try self.identifier();
                },
                '.', '%' => {
                    self.i += 1;
                    try self.identifier();
                },
                '#' => {
                    self.i += 1;
                    try self.identifier();
                },
                '[' => try self.attribute(),
                ':' => try self.pseudo(),
                else => {
                    if (!first) return;
                    if (!self.startsName(0)) return;
                    try self.identifier();
                    try self.namespaceRest();
                },
            }
        }
    }

    /// `|name` or `|*` after a namespace.
    fn namespaceRest(self: *Parser) error{Invalid}!void {
        if (self.peek(0) != '|' or self.peek(1) == '=') return;
        self.i += 1;
        if (self.peek(0) == '*') {
            self.i += 1;
            return;
        }
        try self.identifier();
    }

    fn attribute(self: *Parser) error{Invalid}!void {
        self.i += 1;
        _ = self.skipWhitespace();
        // The attribute's name, with its namespace.
        if (self.peek(0) == '*' and self.peek(1) == '|') {
            self.i += 2;
            try self.identifier();
        } else if (self.peek(0) == '|' and self.peek(1) != '=') {
            self.i += 1;
            try self.identifier();
        } else {
            try self.identifier();
            if (self.peek(0) == '|' and self.peek(1) != '=') {
                self.i += 1;
                try self.identifier();
            }
        }
        _ = self.skipWhitespace();
        if (self.atEnd()) return self.fail("expected more input.", self.i);
        if (self.peek(0) == ']') {
            self.i += 1;
            return;
        }
        const op = self.peek(0);
        if (op == '=') {
            self.i += 1;
        } else if ((op == '~' or op == '|' or op == '^' or op == '$' or op == '*') and self.peek(1) == '=') {
            self.i += 2;
        } else return self.fail("Expected \"]\".", self.i);
        _ = self.skipWhitespace();
        const q = self.peek(0);
        if (q == '"' or q == '\'') {
            self.i += 1;
            while (!self.atEnd() and self.peek(0) != q) {
                if (self.peek(0) == '\\') self.i += 1;
                self.i += 1;
            }
            if (self.atEnd()) return error.Invalid;
            self.i += 1;
        } else try self.identifier();
        _ = self.skipWhitespace();
        if (self.startsName(0)) {
            self.nameRest();
            _ = self.skipWhitespace();
        }
        if (self.peek(0) != ']') return self.fail("expected \"]\".", self.i);
        self.i += 1;
    }

    fn pseudo(self: *Parser) error{Invalid}!void {
        self.i += 1;
        const element = self.peek(0) == ':';
        if (element) self.i += 1;
        const name_start = self.i;
        try self.identifier();
        const name = self.text[name_start..self.i];
        if (self.peek(0) != '(') return;
        self.i += 1;
        const unprefixed = unvendored(name);
        if (selectorArgument(unprefixed, element)) {
            _ = self.skipWhitespace();
            try self.selectorList(true);
        } else if (nthArgument(unprefixed, element)) {
            _ = self.skipWhitespace();
            try self.anPlusB();
            _ = self.skipWhitespace();
            if (std.ascii.eqlIgnoreCase(unprefixed, "nth-child") or std.ascii.eqlIgnoreCase(unprefixed, "nth-last-child")) {
                if (self.peek(0) == 'o' or self.peek(0) == 'O') {
                    self.i += 2;
                    _ = self.skipWhitespace();
                    try self.selectorList(true);
                }
            }
        } else {
            // Any tokens up to the parenthesis that closes them.
            var depth: usize = 1;
            while (!self.atEnd()) {
                const c = self.peek(0);
                if (c == '"' or c == '\'') {
                    self.i += 1;
                    while (!self.atEnd() and self.peek(0) != c) {
                        if (self.peek(0) == '\\') self.i += 1;
                        self.i += 1;
                    }
                    self.i += 1;
                    continue;
                }
                if (c == '\\') {
                    self.i += 2;
                    continue;
                }
                if (c == '(') depth += 1;
                if (c == ')') {
                    depth -= 1;
                    if (depth == 0) break;
                }
                self.i += 1;
            }
        }
        _ = self.skipWhitespace();
        if (self.peek(0) != ')') {
            if (self.atEnd()) return self.fail("expected \")\".", self.i);
            return error.Invalid;
        }
        self.i += 1;
    }

    /// `An+B`, `odd` or `even`.
    fn anPlusB(self: *Parser) error{Invalid}!void {
        if (self.matchWord("odd") or self.matchWord("even")) return;
        // Escaped text is left to the selector parser.
        const close = std.mem.indexOfScalarPos(u8, self.text, self.i, ')') orelse self.text.len;
        if (std.mem.indexOfScalar(u8, self.text[self.i..close], '\\') != null) {
            self.i = close;
            return;
        }
        if (self.peek(0) == '+' or self.peek(0) == '-') self.i += 1;
        var digits = false;
        while (std.ascii.isDigit(self.peek(0))) : (digits = true) self.i += 1;
        if (self.peek(0) != 'n' and self.peek(0) != 'N') {
            if (digits) return;
            return self.fail("Expected \"n\".", self.i);
        }
        self.i += 1;
        _ = self.skipWhitespace();
        if (self.peek(0) != '+' and self.peek(0) != '-') return;
        self.i += 1;
        _ = self.skipWhitespace();
        if (!std.ascii.isDigit(self.peek(0))) return self.fail("Expected a number.", self.i);
        while (std.ascii.isDigit(self.peek(0))) self.i += 1;
    }

    fn matchWord(self: *Parser, word: []const u8) bool {
        if (self.i + word.len > self.text.len) return false;
        if (!std.ascii.eqlIgnoreCase(self.text[self.i..][0..word.len], word)) return false;
        const after = self.peek(word.len);
        if (std.ascii.isAlphanumeric(after) or after == '-' or after == '_') return false;
        self.i += word.len;
        return true;
    }
};

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

/// A pseudo name without a vendor prefix such as `-moz-`.
pub fn unvendored(name: []const u8) []const u8 {
    if (name.len < 2 or name[0] != '-' or name[1] == '-') return name;
    const dash = std.mem.indexOfScalarPos(u8, name, 1, '-') orelse return name;
    return name[dash + 1 ..];
}

pub fn selectorArgument(name: []const u8, element: bool) bool {
    if (element) return std.ascii.eqlIgnoreCase(name, "slotted");
    const names = [_][]const u8{ "not", "is", "matches", "where", "any", "current", "host", "host-context" };
    for (names) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return true;
    }
    return false;
}

fn nthArgument(name: []const u8, element: bool) bool {
    if (element) return false;
    const names = [_][]const u8{ "nth-child", "nth-last-child", "nth-of-type", "nth-last-of-type" };
    for (names) |n| {
        if (std.ascii.eqlIgnoreCase(name, n)) return true;
    }
    return false;
}

/// The first syntax error in `text`, a style rule's selector after
/// interpolation, with any whitespace after it. Null when none is found or
/// the text has something this check does not read (comments,
/// interpolation, quotes outside attributes).
/// The compound selectors of `text` with no whitespace between them, when
/// it reads as a selector, into `out`; how many there are.
pub fn adjacentCompounds(text: []const u8, out: *[max_adjacent]Adjacent) usize {
    if (std.mem.indexOf(u8, text, "/*") != null or std.mem.indexOf(u8, text, "//") != null) return 0;
    var p: Parser = .{ .text = text, .text_only = true };
    p.selectorList(false) catch return 0;
    if (!p.atEnd()) return 0;
    @memcpy(out[0..p.adjacent_len], p.adjacent[0..p.adjacent_len]);
    return p.adjacent_len;
}

test "selector check: adjacent compound selectors" {
    var out: [max_adjacent]Adjacent = undefined;
    try std.testing.expectEqual(@as(usize, 1), adjacentCompounds("[a]b", &out));
    try std.testing.expectEqual(Adjacent{ .start = 0, .split = 3, .end = 4 }, out[0]);
    try std.testing.expectEqual(@as(usize, 2), adjacentCompounds("y, [a]b.c d [e]f", &out));
    try std.testing.expectEqual(Adjacent{ .start = 3, .split = 6, .end = 9 }, out[0]);
    try std.testing.expectEqual(@as(usize, 1), adjacentCompounds("a|b|c", &out));
    try std.testing.expectEqual(Adjacent{ .start = 0, .split = 3, .end = 5 }, out[0]);
    try std.testing.expectEqual(@as(usize, 0), adjacentCompounds(".a*", &out));
    try std.testing.expectEqual(@as(usize, 0), adjacentCompounds("[a] b", &out));
}

pub fn check(text: []const u8) ?Problem {
    return checkAs(text, false);
}

/// `check` for text read as a selector alone, as a function's argument or
/// what an interpolation wrote.
pub fn checkText(text: []const u8) ?Problem {
    return checkAs(text, true);
}

fn checkAs(text: []const u8, text_only: bool) ?Problem {
    if (std.mem.indexOf(u8, text, "/*") != null or std.mem.indexOf(u8, text, "//") != null) return null;
    if (!text_only and std.mem.indexOf(u8, text, "#{") != null) return null;
    var p: Parser = .{ .text = text, .text_only = text_only };
    p.selectorList(false) catch return p.problem;
    if (!p.atEnd()) {
        const c = p.peek(0);
        if (c == ')') return null;
        return .{ .message = expected_selector, .offset = p.i };
    }
    return null;
}

test "selector check" {
    const T = struct {
        fn expect(text: []const u8, message: ?[]const u8, offset: usize) !void {
            const got = check(text);
            if (message) |m| {
                const g = got orelse return error.TestExpectedProblem;
                try std.testing.expectEqualStrings(m, g.message);
                try std.testing.expectEqual(offset, g.offset);
            } else try std.testing.expect(got == null);
        }
    };
    try T.expect("a b > c, d ", null, 0);
    try T.expect("a % ", expected_identifier, 3);
    try T.expect("a[1] ", expected_identifier, 2);
    try T.expect("1a ", expected_selector, 0);
    try T.expect("a/b ", expected_selector, 1);
    try T.expect("a:nth-child(2n+1 of .b) ", null, 0);
}
