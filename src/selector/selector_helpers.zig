//! Selector validation and post-processing helpers for extend and placeholder flows.

const std = @import("std");
const stack_guard = @import("../runtime/stack_guard.zig");
const selector_mod = @import("selector.zig");
const selector_check = @import("selector_check.zig");
const SelectorPart = struct {
    text: []const u8,
    separator_has_newline: bool = false,
};

// Misc helpers
const css_utils = @import("../runtime/css_utils.zig");
const isEscapedCharacter = css_utils.isEscapedCharacter;
const isHexDigit = css_utils.isHexDigit;

fn consumeStringQuoting(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    text: []const u8,
    i: *usize,
    in_string: *u8,
) !bool {
    const c = text[i.*];
    if (in_string.* != 0) {
        if (c == '\\' and i.* + 1 < text.len) {
            try buf.append(allocator, c);
            i.* += 1;
            try buf.append(allocator, text[i.*]);
            i.* += 1;
            return true;
        }
        if (c == in_string.*) in_string.* = 0;
        try buf.append(allocator, c);
        i.* += 1;
        return true;
    }
    if (c == '"' or c == '\'') {
        in_string.* = c;
        try buf.append(allocator, c);
        i.* += 1;
        return true;
    }
    return false;
}

/// Strip comments from selector text while preserving selector token boundaries.
pub fn stripSelectorComments(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.find(u8, text, "/*") == null and std.mem.find(u8, text, "//") == null) return text;

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var i: usize = 0;
    var in_string: u8 = 0;

    while (i < text.len) {
        if (try consumeStringQuoting(allocator, &buf, text, &i, &in_string)) continue;
        const c = text[i];
        if (c == '/' and i + 1 < text.len) {
            if (text[i + 1] == '*') {
                var saw_newline = false;
                while (buf.items.len > 0 and !css_utils.endsWithEscapeWhitespace(buf.items) and
                    (buf.items[buf.items.len - 1] == ' ' or
                        buf.items[buf.items.len - 1] == '\t' or
                        buf.items[buf.items.len - 1] == '\n' or
                        buf.items[buf.items.len - 1] == '\r'))
                {
                    const last = buf.items[buf.items.len - 1];
                    if (last == '\n' or last == '\r') saw_newline = true;
                    _ = buf.pop();
                }
                // A comment ends a hex escape the way whitespace does.
                if (css_utils.endsWithHexEscape(buf.items)) try buf.append(allocator, ' ');
                i += 2;
                while (i + 1 < text.len) {
                    if (text[i] == '\n' or text[i] == '\r') saw_newline = true;
                    if (text[i] == '*' and text[i + 1] == '/') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                while (i < text.len and (text[i] == ' ' or text[i] == '\t' or
                    text[i] == '\n' or text[i] == '\r'))
                {
                    if (text[i] == '\n' or text[i] == '\r') saw_newline = true;
                    i += 1;
                }
                if (i < text.len and buf.items.len > 0) {
                    const last = buf.items[buf.items.len - 1];
                    const next_char = text[i];
                    if (last != '(' and last != '[' and next_char != ')' and next_char != ']') {
                        try buf.append(allocator, if (saw_newline) '\n' else ' ');
                    }
                }
                continue;
            } else if (text[i + 1] == '/') {
                var saw_newline = false;
                while (buf.items.len > 0 and !css_utils.endsWithEscapeWhitespace(buf.items) and
                    (buf.items[buf.items.len - 1] == ' ' or
                        buf.items[buf.items.len - 1] == '\t' or
                        buf.items[buf.items.len - 1] == '\n' or
                        buf.items[buf.items.len - 1] == '\r'))
                {
                    const last = buf.items[buf.items.len - 1];
                    if (last == '\n' or last == '\r') saw_newline = true;
                    _ = buf.pop();
                }
                // A comment ends a hex escape the way whitespace does.
                if (css_utils.endsWithHexEscape(buf.items)) try buf.append(allocator, ' ');
                i += 2;
                while (i < text.len and text[i] != '\n' and text[i] != '\r') {
                    i += 1;
                }
                while (i < text.len and (text[i] == ' ' or text[i] == '\t' or
                    text[i] == '\n' or text[i] == '\r'))
                {
                    if (text[i] == '\n' or text[i] == '\r') saw_newline = true;
                    i += 1;
                }
                if (i < text.len and buf.items.len > 0) {
                    const last = buf.items[buf.items.len - 1];
                    const next_char = text[i];
                    if (last != '(' and last != '[' and next_char != ')' and next_char != ']') {
                        try buf.append(allocator, if (saw_newline) '\n' else ' ');
                    }
                }
                continue;
            }
        }
        try buf.append(allocator, c);
        i += 1;
    }

    return buf.toOwnedSlice(allocator);
}

fn isSelectorCommaWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// Whether the comma at `comma_i` sits next to a newline (before or after whitespace padding).
fn commaSeparatorHasNewline(selector: []const u8, start: usize, comma_i: usize) bool {
    var j = comma_i + 1;
    while (j < selector.len and isSelectorCommaWhitespace(selector[j])) : (j += 1) {
        if (selector[j] == '\n' or selector[j] == '\r') return true;
    }
    var k = comma_i;
    while (k > start and isSelectorCommaWhitespace(selector[k - 1])) : (k -= 1) {
        if (selector[k - 1] == '\n' or selector[k - 1] == '\r') return true;
    }
    return false;
}

fn splitSelectorPartsAlloc(allocator: std.mem.Allocator, selector: []const u8) !std.ArrayList(SelectorPart) {
    var parts: std.ArrayList(SelectorPart) = .empty;
    errdefer parts.deinit(allocator);

    var depth: i32 = 0;
    var in_string: u8 = 0;
    var start: usize = 0;
    var i: usize = 0;

    while (i < selector.len) : (i += 1) {
        const c = selector[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < selector.len) {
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
        if (c == '(' or c == '[') depth += 1;
        if (c == ')' or c == ']') depth -= 1;
        if (c == ',' and depth == 0) {
            const sep_has_newline = commaSeparatorHasNewline(selector, start, i);
            try parts.append(allocator, .{
                .text = selector[start..i],
                .separator_has_newline = sep_has_newline,
            });
            start = i + 1;
        }
    }

    if (start < selector.len) {
        try parts.append(allocator, .{ .text = selector[start..] });
    }
    return parts;
}

pub fn simplePlaceholderSelectorKey(sel: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, sel, " \t\n\r");
    if (trimmed.len < 2 or trimmed[0] != '%') return null;
    for (trimmed[1..]) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') continue;
        return null;
    }
    return trimmed;
}

fn compactNonEmptySelectorParts(
    allocator: std.mem.Allocator,
    original_parts: []const SelectorPart,
) !std.ArrayList(SelectorPart) {
    var compacted_original_parts: std.ArrayList(SelectorPart) = .empty;
    errdefer compacted_original_parts.deinit(allocator);
    try compacted_original_parts.ensureTotalCapacity(allocator, original_parts.len);
    var pending_separator_has_newline = false;
    for (original_parts) |part| {
        const trimmed = trimSelectorPartPreservingEscapedWhitespace(part.text);
        if (trimmed.len == 0) {
            pending_separator_has_newline = pending_separator_has_newline or part.separator_has_newline;
            continue;
        }
        if (compacted_original_parts.items.len > 0) {
            const last = compacted_original_parts.items.len - 1;
            compacted_original_parts.items[last].separator_has_newline =
                compacted_original_parts.items[last].separator_has_newline or
                pending_separator_has_newline;
            pending_separator_has_newline = false;
        }
        try compacted_original_parts.append(allocator, .{
            .text = part.text,
            .separator_has_newline = part.separator_has_newline,
        });
    }
    return compacted_original_parts;
}

fn matchOriginalPartsToExtendedIndices(
    original_items: []const SelectorPart,
    extended_items: []const SelectorPart,
    matched_ext_indices: []usize,
) usize {
    var next_ext_idx: usize = 0;
    var matched_count: usize = 0;
    for (original_items, 0..) |orig_part, orig_idx| {
        const orig_trimmed = trimSelectorPartPreservingEscapedWhitespace(orig_part.text);
        var ext_idx = next_ext_idx;
        while (ext_idx < extended_items.len) : (ext_idx += 1) {
            const ext_trimmed = trimSelectorPartPreservingEscapedWhitespace(extended_items[ext_idx].text);
            if (std.mem.eql(u8, ext_trimmed, orig_trimmed)) {
                matched_ext_indices[orig_idx] = ext_idx;
                matched_count += 1;
                next_ext_idx = ext_idx + 1;
                break;
            }
        }
    }
    return matched_count;
}

fn applyCommaNewlineSeparatorsFromExtendMatch(
    original_items: []const SelectorPart,
    extended_len: usize,
    original_parts_uncollapsed: []const SelectorPart,
    matched_ext_indices: []usize,
    matched_count: usize,
    separators: []bool,
) bool {
    var changed = false;
    if (matched_count != 0) {
        var last_matched_part_idx: ?usize = null;
        for (matched_ext_indices, 0..) |mi, oi| {
            if (mi != std.math.maxInt(usize)) last_matched_part_idx = oi;
        }
        for (original_items, 0..) |part, part_idx| {
            const group_start = matched_ext_indices[part_idx];
            if (group_start == std.math.maxInt(usize)) continue;

            var next_matched_part_idx = part_idx + 1;
            while (next_matched_part_idx < matched_ext_indices.len and
                matched_ext_indices[next_matched_part_idx] == std.math.maxInt(usize))
            {
                next_matched_part_idx += 1;
            }
            const group_end = if (next_matched_part_idx < matched_ext_indices.len)
                matched_ext_indices[next_matched_part_idx]
            else
                extended_len;

            if (group_end <= group_start) continue;

            if (part.separator_has_newline) {
                const boundary_idx = group_end - 1;
                if (boundary_idx < separators.len and !separators[boundary_idx]) {
                    separators[boundary_idx] = true;
                    changed = true;
                }
            }

            if (last_matched_part_idx) |last_idx| {
                if (part_idx == last_idx and group_end > group_start + 1 and part_idx > 0) {
                    const preceding_sep_newline = original_items[part_idx - 1].separator_has_newline;
                    if (preceding_sep_newline) {
                        var tail_sep_idx = group_start;
                        while (tail_sep_idx + 1 < group_end and tail_sep_idx < separators.len) : (tail_sep_idx += 1) {
                            if (!separators[tail_sep_idx]) {
                                separators[tail_sep_idx] = true;
                                changed = true;
                            }
                        }
                    }
                }
            }
        }
    } else if (extended_len == original_parts_uncollapsed.len) {
        for (original_parts_uncollapsed[0 .. original_parts_uncollapsed.len - 1], 0..) |p, idx| {
            if (p.separator_has_newline and !separators[idx]) {
                separators[idx] = true;
                changed = true;
            }
        }
    }
    return changed;
}

/// Preserve comma-newline separators from the original selector list when possible.
pub fn preserveOriginalSelectorCommaNewlinesAlloc(
    allocator: std.mem.Allocator,
    original_selector: []const u8,
    extended_selector: []const u8,
) ![]const u8 {
    if (std.mem.findScalar(u8, original_selector, '\n') == null and
        std.mem.findScalar(u8, original_selector, '\r') == null)
    {
        return extended_selector;
    }

    var original_parts = try splitSelectorPartsAlloc(allocator, original_selector);
    defer original_parts.deinit(allocator);
    var compacted_original_parts = try compactNonEmptySelectorParts(allocator, original_parts.items);
    defer compacted_original_parts.deinit(allocator);
    const original_items = compacted_original_parts.items;
    if (original_items.len <= 1) return extended_selector;

    var extended_parts = try splitSelectorPartsAlloc(allocator, extended_selector);
    defer extended_parts.deinit(allocator);
    if (extended_parts.items.len <= 1) {
        return extended_selector;
    }

    var separators = try allocator.alloc(bool, extended_parts.items.len - 1);
    defer allocator.free(separators);
    for (extended_parts.items[0 .. extended_parts.items.len - 1], 0..) |part, idx| {
        separators[idx] = part.separator_has_newline;
    }

    const matched_ext_indices = try allocator.alloc(usize, original_items.len);
    defer allocator.free(matched_ext_indices);
    @memset(matched_ext_indices, std.math.maxInt(usize));

    //For each original item, search forward on the extended side to find the minimum matching ext_idx.
    //The extended word in between is included in the "extend-added group" as a sibling derived from @extend.
    //Original for which no matching extended is found is treated as dropped by placeholder etc. (maxInt remains).
    //In older implementations that advanced `next_orig_idx` in a per-extended loop, before orig[1]=`.btn-flat`
    //When ext[1]=`.btn-small` comes, orig[1] is skipped and the .btn-flat match is lost.
    // There was a bug with multi-line original selectors and extend-added siblings.
    const matched_count = matchOriginalPartsToExtendedIndices(
        original_items,
        extended_parts.items,
        matched_ext_indices,
    );

    const changed = applyCommaNewlineSeparatorsFromExtendMatch(
        original_items,
        extended_parts.items.len,
        original_parts.items,
        matched_ext_indices,
        matched_count,
        separators,
    );

    if (!changed) return extended_selector;

    var rebuilt: std.ArrayList(u8) = .empty;
    errdefer rebuilt.deinit(allocator);
    for (extended_parts.items, 0..) |part, idx| {
        const trimmed = trimSelectorPartPreservingEscapedWhitespace(part.text);
        try rebuilt.appendSlice(allocator, trimmed);
        if (idx + 1 < extended_parts.items.len) {
            try rebuilt.appendSlice(allocator, if (separators[idx]) ",\n" else ", ");
        }
    }
    return rebuilt.toOwnedSlice(allocator);
}

test "preserveOriginalSelectorCommaNewlinesAlloc keeps multiline separators after dropping leading placeholder branch" {
    const allocator = std.testing.allocator;
    const preserved = try preserveOriginalSelectorCommaNewlinesAlloc(
        allocator,
        "%hidden-text, .button-left,\n.button-right,\n.button-plus,\n.button-min",
        ".button-left, .button-right, .button-plus, .button-min",
    );
    defer allocator.free(preserved);

    try std.testing.expectEqualStrings(
        ".button-left,\n.button-right,\n.button-plus,\n.button-min",
        preserved,
    );
}

test "preserveOriginalSelectorCommaNewlinesAlloc keeps only boundary newline for extend-added siblings" {
    // When extend adds sibling selectors between original items, the added
    // siblings stay on one line and the original newline is preserved only at
    // the boundary.
    const allocator = std.testing.allocator;
    const original = ".btn,\n.btn-flat";
    const extended = ".btn, .btn-small, .btn-large, .btn-flat";
    const preserved = try preserveOriginalSelectorCommaNewlinesAlloc(
        allocator,
        original,
        extended,
    );
    defer if (preserved.ptr != extended.ptr) allocator.free(preserved);

    try std.testing.expectEqualStrings(
        ".btn, .btn-small, .btn-large,\n.btn-flat",
        preserved,
    );
}

fn trimSelectorPartPreservingEscapedWhitespace(part: []const u8) []const u8 {
    var start: usize = 0;
    while (start < part.len and (part[start] == ' ' or part[start] == '\t' or part[start] == '\n' or part[start] == '\r')) {
        start += 1;
    }

    var end = part.len;
    while (end > start) {
        const ch = part[end - 1];
        if (ch != ' ' and ch != '\t' and ch != '\n' and ch != '\r') break;

        // Check for directly escaped whitespace: `\ `
        var slash_count: usize = 0;
        var j = end - 1;
        while (j > start and part[j - 1] == '\\') {
            slash_count += 1;
            j -= 1;
        }
        if (slash_count % 2 == 1) break;

        // Check for hex escape delimiter: `\XXXX ` where trailing space terminates a hex escape.
        // Walk backwards over hex digits; if preceded by `\`, the space is a hex escape delimiter.
        if (end >= 3) {
            var hex_j = end - 2; // position before the trailing space
            var hex_count: usize = 0;
            while (hex_j > start and hex_count < 6 and isHexDigit(part[hex_j])) {
                hex_count += 1;
                if (hex_j == 0) break;
                hex_j -= 1;
            }
            if (hex_count > 0 and hex_j < end and part[hex_j] == '\\') {
                break; // Space is a hex escape delimiter, preserve it
            }
        }

        end -= 1;
    }

    return part[start..end];
}

/// The complex selectors of a selector list, as written.
const ComplexIterator = struct {
    list: []const u8,
    pos: usize = 0,

    fn next(self: *ComplexIterator) ?[]const u8 {
        if (self.pos > self.list.len) return null;
        const start = self.pos;
        var i = start;
        while (i < self.list.len and self.list[i] != ',') i = skipSelectorToken(self.list, i);
        i = @min(i, self.list.len);
        self.pos = i + 1;
        return self.list[start..i];
    }
};

/// Where the compound selector at the start of `text` ends.
pub fn compoundEnd(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len) {
        switch (text[i]) {
            ' ', '\t', '\n', '\r', '\x0c', ',', '>', '+', '~', '&', '/' => break,
            else => i = skipSelectorToken(text, i),
        }
    }
    return i;
}

/// The index after the escape, string, or bracketed text that starts at
/// `i`, or after the one character there.
fn skipSelectorToken(text: []const u8, i: usize) usize {
    switch (text[i]) {
        '\\' => return @min(i + @max(selector_mod.cssEscapeSequenceLen(text, i), 1), text.len),
        '"', '\'' => |quote| {
            var j = i + 1;
            while (j < text.len and text[j] != quote) j += if (text[j] == '\\') 2 else 1;
            return @min(j + 1, text.len);
        },
        '(', '[' => {
            var depth: u32 = 0;
            var j = i;
            while (j < text.len) {
                switch (text[j]) {
                    '(', '[' => depth += 1,
                    ')', ']' => {
                        depth -= 1;
                        if (depth == 0) return j + 1;
                    },
                    '"', '\'', '\\' => {
                        j = skipSelectorToken(text, j);
                        continue;
                    },
                    else => {},
                }
                j += 1;
            }
            return text.len;
        },
        else => return i + 1,
    }
}

/// The selector list in the parentheses of a pseudo selector.
const PseudoSelectorArgument = struct {
    start: usize,
    end: usize,
    /// `:has()`, whose selectors may start with a combinator.
    relative: bool,
};

/// The selector list in the parentheses that `text[open]` opens; null when
/// they are not those of a pseudo selector that takes one.
fn pseudoSelectorArgument(text: []const u8, open: usize) ?PseudoSelectorArgument {
    if (text[open] != '(') return null;
    var name_start = open;
    while (name_start > 0 and (std.ascii.isAlphanumeric(text[name_start - 1]) or text[name_start - 1] == '-')) name_start -= 1;
    if (name_start == 0 or text[name_start - 1] != ':') return null;
    const element = name_start > 1 and text[name_start - 2] == ':';
    const name = selector_check.unvendored(text[name_start..open]);
    var end = skipSelectorToken(text, open);
    if (text[end - 1] == ')' and end > open + 1) end -= 1;
    const relative = !element and std.ascii.eqlIgnoreCase(name, "has");
    if (relative or selector_check.selectorArgument(name, element)) return .{ .start = open + 1, .end = end, .relative = relative };
    if (element or !(std.ascii.eqlIgnoreCase(name, "nth-child") or std.ascii.eqlIgnoreCase(name, "nth-last-child"))) return null;
    // `2n + 1 of` comes before the selectors.
    const of = std.mem.indexOf(u8, text[open + 1 .. end], " of ") orelse return null;
    return .{ .start = open + 1 + of + " of ".len, .end = end, .relative = false };
}

/// How a complex selector misuses combinators, worst first.
pub const BogusCombinators = enum { none, leading, trailing, repeated };

/// A complex selector that misuses combinators, with whitespace around its
/// combinators, and how it does. `index` is its position in a list of `count`.
pub const BogusReport = struct { kind: BogusCombinators, text: []u8, index: usize, count: usize };

/// The complex selectors of a selector list that misuse combinators.
pub const BogusReports = struct {
    it: ComplexIterator,
    index: usize = 0,
    count: usize = 0,

    pub fn init(list: []const u8) BogusReports {
        var self: BogusReports = .{ .it = .{ .list = list } };
        var all = self.it;
        while (all.next() != null) self.count += 1;
        return self;
    }

    /// The caller owns the text.
    pub fn next(self: *BogusReports, allocator: std.mem.Allocator) error{OutOfMemory}!?BogusReport {
        while (self.it.next()) |complex| {
            const index = self.index;
            self.index += 1;
            if (!stack_guard.chargeWork(complex.len / 4)) return error.OutOfMemory;
            const kind = complexBogusCombinators(complex);
            if (kind == .none) continue;
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(allocator);
            try appendSpacedCombinators(allocator, &out, complex);
            return .{ .kind = kind, .text = try out.toOwnedSlice(allocator), .index = index, .count = self.count };
        }
        return null;
    }
};

/// Whether a complex selector of `list` misuses combinators in any way.
pub fn misusesCombinators(list: []const u8) bool {
    if (std.mem.indexOfAny(u8, list, ">+~") == null) return false;
    var it: ComplexIterator = .{ .list = list };
    while (it.next()) |complex| {
        if (complexBogusCombinators(complex) != .none) return true;
    }
    return false;
}

/// `list` with whitespace around its combinators when one of its complex
/// selectors misuses them.
pub fn bogusSelectorList(allocator: std.mem.Allocator, list: []const u8) !?[]u8 {
    if (!misusesCombinators(list)) return null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendSpacedList(allocator, &out, list);
    return try out.toOwnedSlice(allocator);
}

/// Misused ones in a pseudo selector's argument, where only `:has()` takes
/// a leading one, are as bad as repeated ones.
fn complexBogusCombinators(complex: []const u8) BogusCombinators {
    // The nesting is refused elsewhere; the compilation fails.
    stack_guard.check() catch return .none;
    var run: u32 = 0;
    var seen_compound = false;
    var repeated = false;
    var leading = false;
    var i: usize = 0;
    while (i < complex.len) {
        const c = complex[i];
        switch (c) {
            ' ', '\t', '\n', '\r', '\x0c' => {},
            '>', '+', '~' => {
                run += 1;
                if (run >= 2) repeated = true;
                if (!seen_compound) leading = true;
            },
            else => {
                run = 0;
                seen_compound = true;
                if (pseudoSelectorArgument(complex, i)) |argument| {
                    var it: ComplexIterator = .{ .list = complex[argument.start..argument.end] };
                    while (it.next()) |inner| switch (complexBogusCombinators(inner)) {
                        .none => {},
                        .leading => if (!argument.relative) return .repeated,
                        .trailing, .repeated => return .repeated,
                    };
                }
            },
        }
        i = skipSelectorToken(complex, i);
    }
    if (repeated) return .repeated;
    if (run > 0) return if (seen_compound) .trailing else .repeated;
    if (leading) return .leading;
    return .none;
}

fn appendSpacedList(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), list: []const u8) error{OutOfMemory}!void {
    var it: ComplexIterator = .{ .list = list };
    var first = true;
    while (it.next()) |complex| : (first = false) {
        if (!first) try out.appendSlice(allocator, ", ");
        try appendSpacedCombinators(allocator, out, complex);
    }
}

/// `complex` with one space around each combinator and between compounds,
/// also in the selectors that its pseudo selectors take.
fn appendSpacedCombinators(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), complex: []const u8) error{OutOfMemory}!void {
    try stack_guard.check();
    const begin = out.items.len;
    var space = false;
    var i: usize = 0;
    while (i < complex.len) {
        const c = complex[i];
        const end = skipSelectorToken(complex, i);
        switch (c) {
            ' ', '\t', '\n', '\r', '\x0c' => space = true,
            '>', '+', '~' => {
                if (out.items.len > begin) try out.append(allocator, ' ');
                try out.append(allocator, c);
                space = true;
            },
            else => {
                if (space and out.items.len > begin) try out.append(allocator, ' ');
                space = false;
                if (pseudoSelectorArgument(complex, i)) |argument| {
                    try out.appendSlice(allocator, complex[i..argument.start]);
                    try appendSpacedList(allocator, out, complex[argument.start..argument.end]);
                    try out.appendSlice(allocator, complex[argument.end..end]);
                } else try out.appendSlice(allocator, complex[i..end]);
            },
        }
        i = end;
    }
}

test "selector helpers: bogus combinator report" {
    const a = std.testing.allocator;
    var reports: BogusReports = .init("a, b >, a >> b, > a, a > b, [c=\">\"], a:is(b,c  >)");
    for ([_]BogusReport{
        .{ .kind = .trailing, .text = @constCast("b >"), .index = 1, .count = 7 },
        .{ .kind = .repeated, .text = @constCast("a > > b"), .index = 2, .count = 7 },
        .{ .kind = .leading, .text = @constCast("> a"), .index = 3, .count = 7 },
        .{ .kind = .repeated, .text = @constCast("a:is(b, c >)"), .index = 6, .count = 7 },
    }) |want| {
        const got = (try reports.next(a)).?;
        defer a.free(got.text);
        try std.testing.expectEqualDeep(want, got);
    }
    try std.testing.expect(try reports.next(a) == null);
    try std.testing.expect(!misusesCombinators("a > b, [c=\">\"]"));
}

test "selector helpers: bogus combinators in a pseudo selector" {
    for ([_][]const u8{ ":is(> a)", ":-webkit-any(> a)", ":host(> a)", "::slotted(> a)", ":nth-child(2n + 1 of > a)", ":is(:not(> a))", ":has(:is(> a))", ":has(> a, b +)", ":has(> > a)", "a, b >" }) |text| {
        try std.testing.expect(hasBogusCombinatorsSimple(text));
    }
    for ([_][]const u8{ "> a", ":has(> a)", ":is(:has(> a))", "::cue(> a)", ":foo(> a)", ":nth-child(2n + 1)", ":is([a='>'], b\\>)" }) |text| {
        try std.testing.expect(!hasBogusCombinatorsSimple(text));
    }
}

/// Whether a complex selector of `list` misuses combinators so that it is
/// left out of the CSS. A single leading combinator (`> a`) is kept.
pub fn hasBogusCombinatorsSimple(list: []const u8) bool {
    if (std.mem.indexOfAny(u8, list, ">+~") == null) return false;
    var it: ComplexIterator = .{ .list = list };
    while (it.next()) |complex| switch (complexBogusCombinators(complex)) {
        .none, .leading => {},
        .trailing, .repeated => return true,
    };
    return false;
}

/// Whether the complex selector has combinators nothing can be between.
pub fn repeatsCombinators(complex: []const u8) bool {
    return complexBogusCombinators(complex) == .repeated;
}

test "selector helpers: escaped plus is not a bogus combinator" {
    try std.testing.expect(!hasBogusCombinatorsSimple(
        "body:is(:not(.css-settings-manager), .code-language) pre:is(.language-c\\+\\+, .language-cpp)",
    ));
}

const SelectorArgumentPart = struct {
    text: []const u8,
    separator_has_newline: bool = false,
};

fn argsListCommaHasNewlineNear(args: []const u8, part_start: usize, comma_i: usize) bool {
    var separator_has_newline = false;
    var j = comma_i + 1;
    while (j < args.len and std.ascii.isWhitespace(args[j])) : (j += 1) {
        if (args[j] == '\n' or args[j] == '\r') separator_has_newline = true;
    }
    if (!separator_has_newline) {
        var k = comma_i;
        while (k > part_start and std.ascii.isWhitespace(args[k - 1])) : (k -= 1) {
            if (args[k - 1] == '\n' or args[k - 1] == '\r') separator_has_newline = true;
        }
    }
    return separator_has_newline;
}

fn splitSelectorArgumentsWithSeparators(allocator: std.mem.Allocator, args: []const u8) !std.ArrayList(SelectorArgumentPart) {
    var parts: std.ArrayList(SelectorArgumentPart) = .empty;
    errdefer parts.deinit(allocator);

    var start: usize = 0;
    var depth_paren: u32 = 0;
    var depth_bracket: u32 = 0;
    var depth_brace: u32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < args.len) {
        const c = args[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < args.len) {
                i += 2;
                continue;
            }
            if (c == in_string) in_string = 0;
            i += 1;
            continue;
        }

        switch (c) {
            '\\' => {
                if (i + 1 < args.len) {
                    i += 2;
                } else {
                    i += 1;
                }
                continue;
            },
            '"', '\'' => {
                in_string = c;
                i += 1;
                continue;
            },
            '[' => {
                depth_bracket += 1;
                i += 1;
                continue;
            },
            ']' => {
                if (depth_bracket > 0) depth_bracket -= 1;
                i += 1;
                continue;
            },
            '{' => {
                depth_brace += 1;
                i += 1;
                continue;
            },
            '}' => {
                if (depth_brace > 0) depth_brace -= 1;
                i += 1;
                continue;
            },
            '(' => {
                depth_paren += 1;
                i += 1;
                continue;
            },
            ')' => {
                if (depth_paren > 0) depth_paren -= 1;
                i += 1;
                continue;
            },
            ',' => {
                if (depth_paren == 0 and depth_bracket == 0 and depth_brace == 0) {
                    const separator_has_newline = argsListCommaHasNewlineNear(args, start, i);
                    try parts.append(allocator, .{
                        .text = args[start..i],
                        .separator_has_newline = separator_has_newline,
                    });
                    start = i + 1;
                }
                i += 1;
                continue;
            },
            else => {
                i += 1;
                continue;
            },
        }
    }

    try parts.append(allocator, .{ .text = args[start..] });
    return parts;
}

fn matchPseudoDefAt(selector: []const u8, i: usize, defs: []const []const u8) ?[]const u8 {
    for (defs) |name| {
        if (i + name.len <= selector.len and std.ascii.eqlIgnoreCase(selector[i..][0..name.len], name)) {
            return name;
        }
    }
    return null;
}

fn findPseudoArgumentListEnd(selector: []const u8, args_start: usize) ?usize {
    var depth: u32 = 1;
    var j = args_start;
    while (j < selector.len and depth > 0) {
        if (selector[j] == '(') {
            depth += 1;
        } else if (selector[j] == ')') {
            depth -= 1;
        }
        if (depth > 0) j += 1;
    }
    if (depth != 0) return null;
    return j;
}

fn rebuildUniqueCommaSeparatedPseudoArgs(
    allocator: std.mem.Allocator,
    arg_parts: []const SelectorArgumentPart,
) !struct { owned: []const u8, had_duplicate: bool } {
    var rebuilt: std.ArrayList(u8) = .empty;
    errdefer rebuilt.deinit(allocator);
    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(allocator);
    try seen.ensureTotalCapacity(allocator, arg_parts.len);
    var first = true;
    var last_kept_idx: usize = 0;
    var had_duplicate = false;
    for (arg_parts, 0..) |arg_part, arg_idx| {
        const trimmed = std.mem.trim(u8, arg_part.text, " \t\n\r");
        if (trimmed.len == 0) continue;
        var duplicate = false;
        for (seen.items) |prev| {
            if (std.mem.eql(u8, prev, trimmed)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) {
            had_duplicate = true;
            continue;
        }
        try seen.append(allocator, trimmed);
        if (!first) {
            var separator_has_newline = false;
            var check_idx = last_kept_idx;
            while (check_idx < arg_idx) : (check_idx += 1) {
                if (arg_parts[check_idx].separator_has_newline) {
                    separator_has_newline = true;
                    break;
                }
            }
            try rebuilt.appendSlice(allocator, if (separator_has_newline) ",\n" else ", ");
        }
        first = false;
        last_kept_idx = arg_idx;
        try rebuilt.appendSlice(allocator, trimmed);
    }
    return .{
        .owned = try rebuilt.toOwnedSlice(allocator),
        .had_duplicate = had_duplicate,
    };
}

fn dedupeSelectorPseudoArguments(allocator: std.mem.Allocator, selector: []const u8) std.mem.Allocator.Error![]const u8 {
    try stack_guard.check();
    const pseudo_defs = [_][]const u8{
        ":is(",   ":where(",        ":matches(", ":any(",      ":not(", ":has(",
        ":host(", ":host-context(", ":slotted(", "::slotted(",
    };
    const defs_slice: []const []const u8 = &pseudo_defs;

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    var i: usize = 0;
    var changed = false;
    while (i < selector.len) {
        if (matchPseudoDefAt(selector, i, defs_slice)) |name| {
            const args_start = i + name.len;
            const j = findPseudoArgumentListEnd(selector, args_start) orelse {
                try result.appendSlice(allocator, selector[i..]);
                changed = true;
                break;
            };

            const args = selector[args_start..j];
            const deduped_args = try dedupeSelectorPseudoArguments(allocator, args);
            defer if (deduped_args.ptr != args.ptr) allocator.free(deduped_args);

            var arg_parts = try splitSelectorArgumentsWithSeparators(allocator, deduped_args);
            defer arg_parts.deinit(allocator);

            const rb = try rebuildUniqueCommaSeparatedPseudoArgs(allocator, arg_parts.items);
            defer allocator.free(rb.owned);

            try result.appendSlice(allocator, name);
            try result.appendSlice(allocator, rb.owned);
            try result.append(allocator, ')');
            if (!std.mem.eql(u8, rb.owned, args) or deduped_args.ptr != args.ptr or rb.had_duplicate) changed = true;
            i = j + 1;
            continue;
        }

        try result.append(allocator, selector[i]);
        i += 1;
    }

    if (!changed) {
        result.deinit(allocator);
        return selector;
    }
    return result.toOwnedSlice(allocator);
}

pub fn containsReferenceCombinator(selector: []const u8) bool {
    var i: usize = 0;
    var in_string: u8 = 0;
    var bracket_depth: u32 = 0;
    var paren_depth: u32 = 0;
    while (i < selector.len) : (i += 1) {
        const c = selector[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < selector.len) {
                i += 1;
            } else if (c == in_string) {
                in_string = 0;
            }
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '[' => bracket_depth += 1,
            ']' => {
                if (bracket_depth > 0) bracket_depth -= 1;
            },
            '(' => paren_depth += 1,
            ')' => {
                if (paren_depth > 0) paren_depth -= 1;
            },
            '/' => {
                if (bracket_depth > 0 or paren_depth > 0) continue;
                var j = i + 1;
                if (j >= selector.len or !isCssIdentStart(selector[j])) continue;
                j += 1;
                while (j < selector.len and isCssIdentChar(selector[j])) : (j += 1) {}
                if (j < selector.len and selector[j] == '/') return true;
            },
            else => {},
        }
    }
    return false;
}

fn isCssIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '-';
}

fn isCssIdentChar(c: u8) bool {
    return isCssIdentStart(c) or std.ascii.isDigit(c);
}

fn validateDelimitersOnCloseParen(bracket_depth: u32, paren_depth: *u32) !void {
    if (bracket_depth != 0) return;
    if (paren_depth.* == 0) return error.SassError;
    paren_depth.* -= 1;
}

fn validateDelimitersOnCloseBracket(bracket_depth: *u32) !void {
    if (bracket_depth.* == 0) return error.SassError;
    bracket_depth.* -= 1;
}

fn delimiterScanInsideString(c: u8, in_string: *u8) bool {
    if (in_string.* == 0) return false;
    if (c == in_string.*) in_string.* = 0;
    return true;
}

fn skipSelectorComment(selector: []const u8, i: *usize) bool {
    if (i.* + 1 >= selector.len or selector[i.*] != '/') return false;
    const next = selector[i.* + 1];
    if (next == '/') {
        i.* += 2;
        while (i.* < selector.len and selector[i.*] != '\n' and selector[i.*] != '\r') : (i.* += 1) {}
        return true;
    }
    if (next == '*') {
        i.* += 2;
        while (i.* + 1 < selector.len) : (i.* += 1) {
            if (selector[i.*] == '*' and selector[i.* + 1] == '/') {
                i.* += 2;
                return true;
            }
        }
        i.* = selector.len;
        return true;
    }
    return false;
}

fn delimiterScanOneChar(selector: []const u8, i: usize, paren_depth: *u32, bracket_depth: *u32, in_string: *u8) !void {
    const c = selector[i];
    if (isEscapedCharacter(selector, i)) return;
    if (delimiterScanInsideString(c, in_string)) return;
    switch (c) {
        '"', '\'' => in_string.* = c,
        '(' => paren_depth.* += 1,
        ')' => try validateDelimitersOnCloseParen(bracket_depth.*, paren_depth),
        '[' => bracket_depth.* += 1,
        ']' => try validateDelimitersOnCloseBracket(bracket_depth),
        else => {},
    }
}

fn validateDelimitersNoUnclosedDepth(paren_depth: u32, bracket_depth: u32, in_string: u8) !void {
    if (paren_depth != 0 or bracket_depth != 0 or in_string != 0) {
        return error.SassError;
    }
}

pub fn validateSelectorDelimiters(selector: []const u8) anyerror!void {
    var paren_depth: u32 = 0;
    var bracket_depth: u32 = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < selector.len) {
        if (in_string == 0 and skipSelectorComment(selector, &i)) continue;
        try delimiterScanOneChar(selector, i, &paren_depth, &bracket_depth, &in_string);
        i += 1;
    }
    try validateDelimitersNoUnclosedDepth(paren_depth, bracket_depth, in_string);
}

/// Check if a selector contains an unescaped '@' outside of strings and brackets.
/// '@' is not valid in CSS selectors and indicates interpolation produced invalid output.
/// Escaped '@' (i.e., '\@') is valid CSS and should not trigger this check.
pub fn selectorHasAtSign(selector: []const u8) bool {
    var in_string: u8 = 0;
    var bracket_depth: u32 = 0;
    var paren_depth: u32 = 0;
    var i: usize = 0;
    while (i < selector.len) : (i += 1) {
        const c = selector[i];
        if (in_string != 0) {
            if (c == '\\' and i + 1 < selector.len) {
                i += 1;
                continue;
            }
            if (c == in_string) in_string = 0;
            continue;
        }
        if (skipSelectorComment(selector, &i)) continue;
        switch (c) {
            '"', '\'' => in_string = c,
            '\\' => {
                // Skip escaped character
                if (i + 1 < selector.len) i += 1;
            },
            '[' => bracket_depth += 1,
            ']' => {
                if (bracket_depth > 0) bracket_depth -= 1;
            },
            '(' => paren_depth += 1,
            ')' => {
                if (paren_depth > 0) paren_depth -= 1;
            },
            '@' => {
                if (bracket_depth == 0 and paren_depth == 0) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Validate that pseudo-classes requiring arguments have non-empty args.
/// E.g., `:nth-child()` is invalid (must have An+B expression).
pub fn validatePseudoClassArgs(selector: []const u8) anyerror!void {
    // Pseudo-classes that require An+B arguments
    const nth_pseudos = [_][]const u8{
        ":nth-child(",
        ":nth-last-child(",
        ":nth-of-type(",
        ":nth-last-of-type(",
    };
    for (nth_pseudos) |pseudo| {
        var pos: usize = 0;
        var in_string: u8 = 0;
        while (pos < selector.len) {
            if (in_string != 0) {
                if (selector[pos] == '\\' and pos + 1 < selector.len) {
                    pos += 2;
                    continue;
                }
                if (selector[pos] == in_string) in_string = 0;
                pos += 1;
                continue;
            }
            if (skipSelectorComment(selector, &pos)) continue;
            if (selector[pos] == '"' or selector[pos] == '\'') {
                in_string = selector[pos];
                pos += 1;
                continue;
            }
            if (std.ascii.toLower(selector[pos]) == pseudo[0] and
                pos + pseudo.len <= selector.len)
            {
                // Case-insensitive match
                var match = true;
                for (pseudo, 0..) |pc, pi| {
                    if (pos + pi >= selector.len or
                        std.ascii.toLower(selector[pos + pi]) != pc)
                    {
                        match = false;
                        break;
                    }
                }
                if (match) {
                    var after = pos + pseudo.len;
                    while (after < selector.len and
                        (selector[after] == ' ' or selector[after] == '\t' or selector[after] == '\n' or selector[after] == '\r'))
                    {
                        after += 1;
                    }
                    if (after < selector.len and selector[after] == ')') {
                        return error.SassError;
                    }
                }
            }
            pos += 1;
        }
    }
}

/// The official CLI's message for a selector that `validateSelectorDelimiters`,
/// `validateSelectorParentheses` or `validatePseudoClassArgs` rejects.
pub fn invalidSelectorMessage(selector: []const u8) []const u8 {
    var paren_depth: u32 = 0;
    var bracket_depth: u32 = 0;
    var bracket_open: usize = 0;
    var in_string: u8 = 0;
    var i: usize = 0;
    while (i < selector.len) : (i += 1) {
        if (in_string == 0 and skipSelectorComment(selector, &i)) {
            if (i >= selector.len) break;
        }
        const c = selector[i];
        if (isEscapedCharacter(selector, i)) continue;
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => in_string = c,
            '(' => {
                if (bracket_depth == 0) {
                    var j = i;
                    while (j > 0 and std.ascii.isWhitespace(selector[j - 1])) j -= 1;
                    if (j == i and j > 0 and selector[j - 1] == ':') return "Expected identifier.";
                }
                paren_depth += 1;
            },
            ')' => {
                if (paren_depth == 0) return "Unexpected \")\".";
                paren_depth -= 1;
            },
            '[' => {
                if (bracket_depth == 0) bracket_open = i;
                bracket_depth += 1;
            },
            ']' => {
                if (bracket_depth == 0) return "Unexpected \"]\".";
                bracket_depth -= 1;
            },
            else => {},
        }
    }
    if (bracket_depth > 0) return unclosedAttributeMessage(selector[bracket_open + 1 ..]);
    if (paren_depth > 0) return "expected \")\".";
    if (std.meta.isError(validatePseudoClassArgs(selector))) return "Expected \"n\".";
    return "expected selector.";
}

/// `from` or `to` when `part` names one, in any case and with escapes.
pub fn keyframeKeyword(part: []const u8) ?[]const u8 {
    for ([_][]const u8{ "from", "to" }) |keyword| {
        var i: usize = 0;
        var k: usize = 0;
        while (i < part.len and k < keyword.len) : (k += 1) {
            var c: u32 = part[i];
            i += 1;
            if (c == '\\' and i < part.len) {
                if (std.ascii.isHex(part[i])) {
                    c = 0;
                    var digits: usize = 0;
                    while (i < part.len and digits < 6 and std.ascii.isHex(part[i])) : (digits += 1) {
                        c = c * 16 + (std.fmt.charToDigit(part[i], 16) catch 0);
                        i += 1;
                    }
                    if (i < part.len and std.ascii.isWhitespace(part[i])) i += 1;
                } else {
                    c = part[i];
                    i += 1;
                }
            }
            if (c > 0x7f or std.ascii.toLower(@intCast(c)) != keyword[k]) break;
        } else if (i == part.len and k == keyword.len) return keyword;
    }
    return null;
}

/// The `{` that opens the block of what is written from `start`, past
/// strings and interpolations.
pub fn selectorBlockStart(source: []const u8, start: usize, end: usize) ?usize {
    var i = start;
    while (i < end) : (i += 1) {
        const c = source[i];
        switch (c) {
            '\\' => i += 1,
            '"', '\'' => {
                i += 1;
                while (i < end and source[i] != c) : (i += 1) {
                    if (source[i] == '\\') i += 1;
                }
            },
            '#' => if (i + 1 < end and source[i + 1] == '{') {
                i = css_utils.interpolationEnd(source, i + 2, 1) orelse return null;
            },
            '/' => if (i + 1 < end and source[i + 1] == '*') {
                const close = std.mem.indexOfPos(u8, source[0..end], i + 2, "*/") orelse return null;
                i = close + 1;
            } else if (i + 1 < end and source[i + 1] == '/') {
                while (i < end and std.mem.indexOfScalar(u8, "\n\r\x0c", source[i]) == null) : (i += 1) {}
            },
            '{' => return i,
            else => {},
        }
    }
    return null;
}

/// The expression, as `[start, end)` in `written`, of the interpolation
/// that wrote the text at `offset` of `text`, what `written` evaluates to.
/// Null when the text there is not an interpolation's.
pub fn interpolationWriting(written: []const u8, text: []const u8, offset: usize) ?[2]usize {
    var wi: usize = 0;
    var ti: usize = 0;
    while (wi < written.len) {
        if (written[wi] == '#' and wi + 1 < written.len and written[wi + 1] == '{') {
            const close = css_utils.interpolationEnd(written, wi + 2, 1) orelse return null;
            const next_start = close + 1;
            const next_end = std.mem.indexOfPos(u8, written, next_start, "#{") orelse written.len;
            const literal = written[next_start..next_end];
            // What the interpolation wrote runs up to the text after it.
            const out_end = if (literal.len == 0)
                text.len
            else if (next_end == written.len)
                (if (std.mem.endsWith(u8, text, literal) and text.len - literal.len >= ti) text.len - literal.len else return null)
            else
                std.mem.indexOfPos(u8, text, ti, literal) orelse return null;
            if (offset >= ti and offset < out_end) {
                var s = wi + 2;
                var e = close;
                while (s < e and std.ascii.isWhitespace(written[s])) s += 1;
                while (e > s and std.ascii.isWhitespace(written[e - 1])) e -= 1;
                return .{ s, e };
            }
            ti = out_end;
            wi = next_start;
            continue;
        }
        if (ti >= text.len or written[wi] != text[ti]) return null;
        if (ti == offset) return null;
        wi += 1;
        ti += 1;
    }
    return null;
}

/// Where in `written` the character at `offset` of `text` is, when it is
/// written there and not by an interpolation.
pub fn literalWriting(written: []const u8, text: []const u8, offset: usize) ?usize {
    var wi: usize = 0;
    var ti: usize = 0;
    while (wi < written.len) {
        if (written[wi] == '#' and wi + 1 < written.len and written[wi + 1] == '{') {
            const close = css_utils.interpolationEnd(written, wi + 2, 1) orelse return null;
            const next_start = close + 1;
            const next_end = std.mem.indexOfPos(u8, written, next_start, "#{") orelse written.len;
            const literal = written[next_start..next_end];
            const out_end = if (literal.len == 0)
                text.len
            else if (next_end == written.len)
                (if (std.mem.endsWith(u8, text, literal) and text.len - literal.len >= ti) text.len - literal.len else return null)
            else
                std.mem.indexOfPos(u8, text, ti, literal) orelse return null;
            if (offset >= ti and offset < out_end) return null;
            ti = out_end;
            wi = next_start;
            continue;
        }
        if (ti >= text.len or written[wi] != text[ti]) return null;
        if (ti == offset) return wi;
        wi += 1;
        ti += 1;
    }
    return if (ti == offset) wi else null;
}

/// A `/*` comment, outside strings, that does not end.
pub fn hasUnterminatedComment(selector: []const u8) bool {
    var i: usize = 0;
    while (i < selector.len) : (i += 1) {
        const c = selector[i];
        switch (c) {
            '"', '\'' => {
                i += 1;
                while (i < selector.len and selector[i] != c) : (i += 1) {
                    if (selector[i] == '\\') i += 1;
                }
            },
            '\\' => i += 1,
            '/' => if (i + 1 < selector.len and selector[i + 1] == '*') {
                const close = std.mem.indexOfPos(u8, selector, i + 2, "*/") orelse return true;
                i = close + 1;
            } else if (i + 1 < selector.len and selector[i + 1] == '/') {
                // What a silent comment holds is no comment of its own.
                i = std.mem.indexOfAnyPos(u8, selector, i, "\n\r\x0c") orelse return false;
            },
            else => {},
        }
    }
    return false;
}

/// Where a selector stops being one: a parenthesis that is no pseudo
/// selector's, or a brace or semicolon. Null when there is none.
pub fn selectorErrorOffset(selector: []const u8) ?usize {
    const offset = selectorErrorOffsetRaw(selector) orelse return null;
    // After a silent comment and only whitespace, the error is where the
    // comment ends.
    var j = offset;
    while (j > 0 and std.ascii.isWhitespace(selector[j - 1])) j -= 1;
    if (j == offset) return offset;
    const nl = std.mem.indexOfAnyPos(u8, selector, j, "\n\r\x0c") orelse return offset;
    if (nl >= offset) return offset;
    const line_start = if (std.mem.lastIndexOfAny(u8, selector[0..j], "\n\r\x0c")) |p| p + 1 else 0;
    if (std.mem.indexOf(u8, selector[line_start..j], "//") == null) return offset;
    return nl;
}

/// `selectorErrorOffset` at the character that is no selector's.
pub fn selectorErrorOffsetRaw(selector: []const u8) ?usize {
    var i: usize = 0;
    var bracket_depth: usize = 0;
    while (i < selector.len) : (i += 1) {
        const c = selector[i];
        switch (c) {
            '"', '\'' => {
                i += 1;
                while (i < selector.len and selector[i] != c) : (i += 1) {
                    if (selector[i] == '\\') i += 1;
                }
            },
            '\\' => i += 1,
            // A comment's text is no part of the selector.
            '/' => if (i + 1 < selector.len and selector[i + 1] == '*') {
                const close = std.mem.indexOfPos(u8, selector, i + 2, "*/") orelse return null;
                i = close + 1;
            } else if (i + 1 < selector.len and selector[i + 1] == '/') {
                // A silent comment runs to the end of its line.
                i = (std.mem.indexOfAnyPos(u8, selector, i, "\n\r\x0c") orelse return null) - 1;
            },
            '[' => bracket_depth += 1,
            ']' => bracket_depth -|= 1,
            '{', '}', ';' => return i,
            ')' => if (bracket_depth == 0) return i,
            '(' => {
                if (bracket_depth > 0) continue;
                // A pseudo selector's arguments: `:name(...)`.
                var j = i;
                while (j > 0 and (std.ascii.isAlphanumeric(selector[j - 1]) or selector[j - 1] == '-' or selector[j - 1] == '_')) j -= 1;
                if (j == i or j == 0 or selector[j - 1] != ':') return i;
                var depth: usize = 1;
                i += 1;
                while (i < selector.len and depth > 0) : (i += 1) {
                    if (selector[i] == '(') depth += 1;
                    if (selector[i] == ')') depth -= 1;
                }
                if (depth > 0) return null;
                i -= 1;
            },
            else => {},
        }
    }
    return null;
}

/// The official CLI's message for a selector of a keyframe block, which is a
/// list of `from`, `to`, and percentages; null when it is one.
pub fn keyframeSelectorMessage(selector: []const u8) ?[]const u8 {
    var part: []const u8 = "";
    var at: usize = 0;
    return keyframeSelectorProblem(selector, &part, &at);
}

/// `keyframeSelectorMessage`, with the part of the selector it is about in
/// `part_out` and where in that part the error is in `at_out`.
pub fn keyframeSelectorProblem(selector: []const u8, part_out: *[]const u8, at_out: *usize) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, selector, ',');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t\r\n");
        part_out.* = part;
        at_out.* = 0;
        if (keyframeKeyword(part) != null) continue;
        var i: usize = 0;
        if (i < part.len and (part[i] == '+' or part[i] == '-')) i += 1;
        const starts_number = i < part.len and (std.ascii.isDigit(part[i]) or
            (part[i] == '.' and i + 1 < part.len and std.ascii.isDigit(part[i + 1])));
        if (!starts_number) {
            // A name is read as a keyword; anything else, as a number.
            const c0: u8 = if (part.len > 0) part[0] else 0;
            const c1: u8 = if (part.len > 1) part[1] else 0;
            const name_start = struct {
                fn f(c: u8) bool {
                    return std.ascii.isAlphabetic(c) or c == '_' or c == '\\' or c >= 0x80;
                }
            }.f;
            const starts_name = name_start(c0) or (c0 == '-' and (name_start(c1) or c1 == '-'));
            if (starts_name) return "Expected \"to\" or \"from\".";
            // After a plus sign; a minus sign may start a name.
            at_out.* = @intFromBool(c0 == '+');
            return "Expected number.";
        }
        while (i < part.len and std.ascii.isDigit(part[i])) i += 1;
        if (i + 1 < part.len and part[i] == '.' and std.ascii.isDigit(part[i + 1])) {
            i += 1;
            while (i < part.len and std.ascii.isDigit(part[i])) i += 1;
        }
        if (i < part.len and (part[i] == 'e' or part[i] == 'E')) {
            var j = i + 1;
            if (j < part.len and (part[j] == '+' or part[j] == '-')) j += 1;
            if (j < part.len and std.ascii.isDigit(part[j])) {
                while (j < part.len and std.ascii.isDigit(part[j])) j += 1;
                i = j;
            }
        }
        if (i >= part.len or part[i] != '%') {
            at_out.* = i;
            return "expected \"%\".";
        }
        if (i + 1 != part.len) {
            var j = i + 1;
            while (j < part.len and std.ascii.isWhitespace(part[j])) j += 1;
            at_out.* = j;
            return "expected no more input.";
        }
    }
    return null;
}

/// The message for an attribute selector whose `[` is never closed;
/// `rest` follows the `[`.
fn unclosedAttributeMessage(rest: []const u8) []const u8 {
    var i: usize = 0;
    while (i < rest.len and std.ascii.isWhitespace(rest[i])) i += 1;
    const name_start = i;
    while (i < rest.len and (isCssIdentChar(rest[i]) or rest[i] == '\\')) {
        if (rest[i] == '\\') i += 1;
        i += 1;
    }
    if (i == name_start) return "Expected identifier.";
    if (i >= rest.len) return "expected more input.";
    while (i < rest.len and std.ascii.isWhitespace(rest[i])) i += 1;
    if (i >= rest.len) return "Expected \"]\".";
    return if (std.mem.indexOfScalar(u8, "=~|^$*", rest[i]) != null) "expected \"]\"." else "Expected \"]\".";
}

pub fn validateSelectorParentheses(selector: []const u8) anyerror!void {
    var i: usize = 0;
    var in_string: u8 = 0;
    var bracket_depth: u32 = 0;
    while (i < selector.len) : (i += 1) {
        const c = selector[i];
        if (isEscapedCharacter(selector, i)) continue;
        if (in_string != 0) {
            if (c == in_string) in_string = 0;
            continue;
        }
        if (skipSelectorComment(selector, &i)) continue;

        switch (c) {
            '"', '\'' => in_string = c,
            '[' => bracket_depth += 1,
            ']' => {
                if (bracket_depth > 0) bracket_depth -= 1;
            },
            '(' => {
                if (bracket_depth > 0) continue;

                var j = i;
                while (j > 0 and (selector[j - 1] == ' ' or selector[j - 1] == '\t' or selector[j - 1] == '\n' or selector[j - 1] == '\r')) {
                    j -= 1;
                }
                if (j == 0) return error.SassError;

                var name_start = j;
                while (name_start > 0 and isCssIdentChar(selector[name_start - 1])) {
                    name_start -= 1;
                }
                if (name_start == j) return error.SassError;

                if (name_start == 0 or selector[name_start - 1] != ':') {
                    if (!(name_start > 1 and selector[name_start - 2] == ':')) {
                        return error.SassError;
                    }
                }
            },
            else => {},
        }
    }
}

test "selector validation ignores Sass and CSS comments" {
    const with_line_comment =
        "button,\n" ++
        "html input[type=\"button\"], // comment with (2) and `audio`\n" ++
        "input[type=\"reset\"],\n" ++
        "input[type=\"submit\"]";
    try validateSelectorDelimiters(with_line_comment);
    try validateSelectorParentheses(with_line_comment);
    try validatePseudoClassArgs(with_line_comment);

    const with_block_comment = "a/* :nth-child() ( */:hover";
    try validateSelectorDelimiters(with_block_comment);
    try validateSelectorParentheses(with_block_comment);
    try validatePseudoClassArgs(with_block_comment);
}
