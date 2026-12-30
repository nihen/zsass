//! User-facing error message formatting. Zig internal error tag  ->  converted to official Sass CLI compatible English text.
//!
//! CLI-FIX-E Step 1: Format the driver's error output with a dart-compatible `Error: {message}.` prefix.
//! source frame (`| | |`) and stack trace line (`{path} {line}:{col} root stylesheet`) are
//! Scheduled to be added after span pluming in Step 2.

const std = @import("std");
const zsass_io = @import("io.zig");
const resource_budget = @import("resource_budget.zig");
const stack_guard = @import("stack_guard.zig");

/// While set, diagnostics are kept here instead of written: the warnings
/// of a file loaded before its turn, written when the compile reaches it.
pub threadlocal var stderr_capture: ?*std.Io.Writer.Allocating = null;

/// Set once a compile writes a diagnostic: its CSS alone does not replay it.
pub threadlocal var diagnostics_written: bool = false;

/// Held for each write, so that what threads write is not mixed up.
pub var stderr_mutex: std.Io.Mutex = .init;

pub fn stderrPrint(comptime fmt: []const u8, args: anytype) void {
    diagnostics_written = true;
    if (stderr_capture) |capture| {
        capture.writer.print(fmt, args) catch {};
        return;
    }
    stderr_mutex.lockUncancelable(zsass_io.io);
    defer stderr_mutex.unlock(zsass_io.io);
    var buf: [8192]u8 = undefined;
    var err_file = std.Io.File.stderr();
    // Streaming (write(2)) honors the kernel stdio file position so
    // back-to-back diagnostic prints append. The default `writer(...)`
    // initializes positional with `pos = 0`, which silently rewinds when
    // stderr is redirected to a regular file.
    var w = err_file.writerStreaming(zsass_io.io, buf[0..]);
    w.interface.print(fmt, args) catch return;
    w.interface.flush() catch return;
}

threadlocal var cli_diag_ansi: bool = false;
threadlocal var cli_diag_unicode: bool = true;

/// Configure stderr diagnostics for the current compile (CLI `--color` / `--unicode`).
pub fn setCliDiagnostics(ansi: bool, unicode: bool) void {
    cli_diag_ansi = ansi;
    cli_diag_unicode = unicode;
}

pub fn ansiDiagnosticsEnabled() bool {
    return cli_diag_ansi;
}

/// The heading of a warning: `WARNING` without color, `Warning` in bold
/// yellow with it.
pub fn warningHeading() []const u8 {
    return if (cli_diag_ansi) "\x1b[33m\x1b[1mWarning\x1b[0m" else "WARNING";
}

/// The heading of a @debug message.
pub fn debugHeading() []const u8 {
    return if (cli_diag_ansi) "\x1b[1mDebug\x1b[0m" else "DEBUG";
}

fn unicodeDiagnosticsEnabled() bool {
    return cli_diag_unicode;
}

/// User-facing diagnostics (dart-compatible frames). Avoid std.debug.print (zlint no-print).
fn eprint(comptime fmt: []const u8, args: anytype) void {
    diagnostics_written = true;
    if (stderr_capture) |capture| {
        capture.writer.print(fmt, args) catch {};
        return;
    }
    var buf: [16384]u8 = undefined;
    var err_file = std.Io.File.stderr();
    // See `stderrPrint` -- positional mode rewinds on regular files.
    var w = err_file.writerStreaming(zsass_io.io, buf[0..]);
    w.interface.print(fmt, args) catch return;
    w.interface.flush() catch return;
}

/// `ch` written `n` times, a buffer at a time: a caret line under a long
/// source line would otherwise cost one write per column.
fn eprintRepeat(ch: u8, n: usize) void {
    var chunk: [4096]u8 = undefined;
    @memset(&chunk, ch);
    var left = n;
    if (stderr_capture) |capture| {
        capture.writer.splatByteAll(ch, n) catch {};
        return;
    }
    var buf: [256]u8 = undefined;
    var err_file = std.Io.File.stderr();
    var w = err_file.writerStreaming(zsass_io.io, buf[0..]);
    while (left > 0) {
        const take = @min(left, chunk.len);
        w.interface.writeAll(chunk[0..take]) catch return;
        left -= take;
    }
    w.interface.flush() catch return;
}

/// CLI-FIX-E Step 2c+ Phase 2: context-aware error message. with callsite (builtin / VM exec)
/// Thread-local rich messages such as `setContextMessage("1px and 1em have incompatible units.")`
/// Save it in buffer, and `errorToUserMessage` returns this with priority. If not set
/// Table fallback for `error tag  ->  static message`.
pub fn setContextMessage(msg: []const u8) void {
    var n = @min(msg.len, error_state.context_message_buf.len);
    // A message cut short ends on a whole UTF-8 character.
    if (n < msg.len) {
        while (n > 0 and (msg[n] & 0xC0) == 0x80) n -= 1;
    }
    @memcpy(error_state.context_message_buf[0..n], msg[0..n]);
    error_state.context_message_len = n;
}

pub fn contextMessageCapacity() usize {
    return error_state.context_message_buf.len;
}

pub fn clearContextMessage() void {
    error_state.context_message_len = 0;
}

pub fn currentContextMessage() ?[]const u8 {
    if (error_state.context_message_len == 0) return null;
    return error_state.context_message_buf[0..error_state.context_message_len];
}

pub fn missingArgumentMessage() []const u8 {
    return "Missing argument.";
}

pub fn formatTooManyArguments(buf: []u8, expected: usize, got: usize) ![]u8 {
    const arg_noun = if (expected == 1) "argument" else "arguments";
    const verb = if (got == 1) "was" else "were";
    return std.fmt.bufPrint(buf, "Only {d} {s} allowed, but {d} {s} passed.", .{ expected, arg_noun, got, verb });
}

/// The same for a call that also passes arguments by name, which counts
/// only those passed by position.
pub fn formatTooManyPositional(buf: []u8, expected: usize, positional: usize, named: bool) ![]u8 {
    if (!named) return formatTooManyArguments(buf, expected, positional);
    const arg_noun = if (expected == 1) "argument" else "arguments";
    const verb = if (positional == 1) "was" else "were";
    return std.fmt.bufPrint(buf, "Only {d} positional {s} allowed, but {d} {s} passed.", .{ expected, arg_noun, positional, verb });
}

/// Zig error tag  ->  official Sass CLI compatible user-facing message.
/// tag that is not in table returns generic `An error occurred.`.
/// Include the period (`.`) at the end to match dart.
/// Callers who want to prioritize thread-local context messages (rich error messages)
/// Use `errorToUserMessageWithContext`.
fn errorToUserMessage(err: anyerror) []const u8 {
    if (resource_budget.limitMessage(err)) |m| return m;
    return switch (err) {
        // resolver / scope
        error.UnknownVar => "Undefined variable.",
        error.UnknownMixin => "Undefined mixin.",
        error.UnknownFunctionInBuiltinNs,
        error.UnknownFunctionInUserNs,
        error.UnknownFunctionNsMissing,
        => "Undefined function.",
        error.AmbiguousImport => "It's not clear which file to import.",

        // user module loader
        error.UsermoduleNotFound,
        error.UsermoduleIoFailure,
        error.UsermoduleBasePathMissing,
        error.UsermodulePathEmpty,
        => "Can't find stylesheet to import.",
        error.UsermoduleCircular => "This file is already being loaded.",
        error.UsermoduleLexFailure,
        error.UsermoduleParseFailure,
        => "Failed to parse imported file.",
        error.UsermoduleRootMismatch => "Imported file root mismatch.",

        // syntax / parser
        error.SyntaxError,
        error.SassSyntaxError,
        error.HardSyntaxError,
        error.UnexpectedEof,
        => "Invalid CSS syntax.",

        // builtin
        error.BuiltinArity => "Wrong number of arguments.",
        error.BuiltinType => "Argument type mismatch.",
        error.BuiltinUnsupported => "This function is not supported.",

        // value / runtime
        error.NonStaticExpr => "This value is not statically resolvable.",
        error.InvalidParentSelector => "Invalid parent selector.",

        // VM execution
        error.StackOverflow,
        error.FrameOverflow,
        error.ProgramTooLarge,
        => "Internal: stack/frame overflow.",
        error.StackUnderflow,
        error.BadJump,
        error.InternalError,
        error.CrossAssignOverflow,
        => "Internal compiler error.",

        // generic compile / sass error
        error.CompileFailed,
        error.SassError,
        => "Compilation failed.",

        // deprecation
        error.FatalDeprecation => "Fatal deprecation.",

        // memory / io
        error.OutOfMemory => "Out of memory.",

        // entry / file IO failures (e.g. CLI input path missing, unreadable).
        // Module-loader IO errors have their own UsermoduleIoFailure tag above;
        // these are the raw std.fs errors that escape to the driver.
        error.FileNotFound,
        error.AccessDenied,
        error.PermissionDenied,
        error.IsDir,
        error.NotDir,
        error.BadPathName,
        error.NameTooLong,
        error.SymLinkLoop,
        error.SharingViolation,
        error.PipeBusy,
        error.NoDevice,
        error.DeviceBusy,
        error.FileBusy,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.WouldBlock,
        error.InputOutput,
        => "Cannot open file.",

        else => "An error occurred.",
    };
}

/// Wrapper used for error output of driver. If thread-local context message is set
/// Return it, otherwise fallback to static table (errorToUserMessage).
/// Callers such as test are not contaminated by context message by using errorToUserMessage.
pub fn errorToUserMessageWithContext(err: anyerror) []const u8 {
    // A limit error keeps its fixed message even when an inner layer left a
    // context message behind while unwinding.
    if (resource_budget.limitMessage(err)) |m| return m;
    // Whatever error a tripped stack guard turned into, it is the cause.
    if (stack_guard.tripped()) return resource_budget.nesting_message;
    if (currentContextMessage()) |m| return m;
    const by_tag = errorToUserMessage(err);
    // The guess only stands in for the generic syntax error.
    if (fallback_message) |m| {
        // A loaded file's syntax error reaches here as the load's.
        if (std.mem.eql(u8, by_tag, "Invalid CSS syntax.") or
            std.mem.eql(u8, by_tag, "Failed to parse imported file.") or
            std.mem.eql(u8, by_tag, "Compilation failed.")) return m;
    }
    return by_tag;
}

/// A message for an error no layer explained, such as the parser's guess
/// that a selector lacks its block.
threadlocal var fallback_message: ?[]const u8 = null;

/// `message` has to outlive the compile (a string literal).
pub fn setFallbackMessage(message: ?[]const u8) void {
    fallback_message = message;
}

/// CLI-FIX-E Step 1: Gate the debug line for each phase/VM with `ZSASS_VERBOSE_ERRORS` env var.
/// official Sass CLI doesn't output any debug lines, so you can set it to default suppress. Cache once per-thread.
/// `threadlocal` here means each batch worker reads / writes its own slot, so
/// the previous process-global cache that could race when several workers
/// hit `verboseErrorsEnabled()` for the first time concurrently is gone.
threadlocal var verbose_errors_cached: ?bool = null;
pub fn verboseErrorsEnabled() bool {
    if (verbose_errors_cached) |v| return v;
    const enabled = std.c.getenv("ZSASS_VERBOSE_ERRORS") != null;
    verbose_errors_cached = enabled;
    return enabled;
}

/// CLI-FIX-E Step 2: Mechanism to record span of the most recent error occurrence using thread-local.
/// With VM step error etc., extract the record and driver's catch route and construct the source frame.
pub const ErrorContext = struct {
    span_start: u32 = 0,
    span_end: u32 = 0,
    file_id: u32 = 0,
    has_value: bool = false,
    /// Zig error tag of the most recent error (optionally set from upper layer). without using `|err|` with errdefer
    /// To handle error type as thread-local.
    last_err: ?anyerror = null,
};

pub fn recordErrorSpan(start: u32, end: u32, file_id: u32) void {
    error_state.last_error_ctx.span_start = start;
    error_state.last_error_ctx.span_end = end;
    error_state.last_error_ctx.file_id = file_id;
    error_state.last_error_ctx.has_value = true;
    // To enable the stack frame format trace, update + snapshot also confirms the span of the current frame.
    // No-op if the stack is empty so that callers that don't use the Stack route (such as test) are not affected.
    if (error_state.error_stack_len > 0) {
        var f = &error_state.error_stack[error_state.error_stack_len - 1];
        f.span_start = start;
        f.span_end = end;
        f.has_span = true;
        snapshotErrorStack();
    }
}

/// Where a declaration that ends at `end` in `src` reads as a selector
/// missing its `{`: at its `;`, or at what follows the whitespace after it.
pub fn missingBraceOffset(src: []const u8, end: u32) u32 {
    if (end == 0 or end > src.len) return end;
    if (src[end - 1] == ';') return end - 1;
    var i: usize = end;
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c') {
            i += 1;
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, src, i + 2, "*/") orelse return @intCast(src.len);
            i = close + 2;
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
        } else break;
    }
    // At the end of the file, the end of the line the last thing in it
    // is on.
    if (i == src.len) {
        while (i > end and std.ascii.isWhitespace(src[i - 1])) i -= 1;
        while (i < src.len and (src[i] == ' ' or src[i] == '\t')) i += 1;
    }
    return @intCast(i);
}

/// Where a declaration ends: before its `;`, or, with none, before the
/// `}` that closes its block, whitespace and comments included.
pub fn declarationEndOffset(src: []const u8, end: u32) u32 {
    if (end == 0 or end > src.len) return end;
    if (src[end - 1] == ';') return end - 1;
    var i: usize = end;
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c') {
            i += 1;
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, src, i + 2, "*/") orelse return end;
            i = close + 2;
        } else break;
    }
    if (i < src.len and (src[i] == '}' or src[i] == ';')) return @intCast(i);
    return end;
}

pub fn recordErrorTag(err: anyerror) void {
    error_state.last_error_ctx.last_err = err;
}

/// If span is already recorded, it will not be overwritten. In the `errdefer` route of resolver/compiler
/// Used to hold the span of the innermost error frame (upper frames respect recorded ones).
/// What an "expected" error names is missing, so the error has no width;
/// a missing expression after `#{` takes that in.
pub fn collapseExpectedErrorSpan(message: []const u8) void {
    if (!std.ascii.startsWithIgnoreCase(message, "expected ") or std.mem.eql(u8, message, "Expected expression.")) return;
    // "Expected 2s to have a length unit." says what a value should be;
    // the value is there, so the error keeps its width.
    for ([_][]const u8{ " to have ", " to contain ", " to be " }) |phrase| {
        if (std.mem.indexOf(u8, message, phrase) != null) return;
    }
    // One shown in text an interpolation wrote is at the interpolation;
    // one in text a function read, at the call.
    if (error_state.custom_labels or error_state.has_text_frame) return;
    error_state.last_error_ctx.span_end = error_state.last_error_ctx.span_start;
    const slen = error_state.error_stack_snapshot_len;
    if (slen == 0) return;
    const inner = &error_state.error_stack_snapshot[slen - 1];
    inner.end_line_no = inner.line_no;
    inner.end_col_no = inner.col_no;
}

/// Makes the recorded span of the error start and end at its start.
pub fn collapseErrorSpan() void {
    if (!error_state.last_error_ctx.has_value) return;
    recordErrorSpan(error_state.last_error_ctx.span_start, error_state.last_error_ctx.span_start, error_state.last_error_ctx.file_id);
}

pub fn recordErrorSpanIfUnset(start: u32, end: u32, file_id: u32) void {
    if (error_state.last_error_ctx.has_value) return;
    recordErrorSpan(start, end, file_id);
}

/// Forgets the current error, which its code raises when it runs, and returns
/// where it was.
pub fn takeErrorForRuntime() ?ErrorContext {
    const at = error_state.last_error_ctx;
    error_state.last_error_ctx = .{};
    error_state.context_message_len = 0;
    error_state.error_stack_snapshot_len = 0;
    return if (at.has_value) at else null;
}

pub fn clearErrorContext() void {
    dropDeferredError();
    error_origin = null;
    error_state.last_error_ctx = .{};
    error_state.error_stack_len = 0;
    error_state.error_stack_overflow = 0;
    error_state.error_stack_snapshot_len = 0;
    error_state.snippet_frame_from_end = 0;
    fallback_message = null;
    error_state.context_message_len = 0;
    error_state.reported = false;
    error_state.has_text_frame = false;
    error_state.text_frame_is_location = false;
    clearSecondarySpan();
}

/// CLI-FIX-E Step 2c+: dart compatible multi-level stack trace (`{inner} {l}:{c} @use\n {entry} {l}:{c} root stylesheet`)
/// per-frame state for drawing. push at the entrance of resolveSingleAst (common to entry/imported),
/// Pop on exit. During the @use/@forward statement that resolves the imported, the caller frame (= parent)
/// By updating span to @use statement span with `setCurrentSpan`, trace line `{entry} 1:1 @use` is
/// Can be drawn.
pub const ErrorStackFrame = struct {
    /// File path (absolute or entry_path passed from driver) to which this frame's source belongs.
    path: []const u8,
    /// Same source bytes (for frame drawing, line_starts is recalculated on the driver side).
    source: []const u8,
    /// Label at the end of stack trace line (`root stylesheet` / `@use` / `@forward` / `@import`).
    label: []const u8,
    /// The last recorded error position within this frame (updated with recordErrorSpan/setCurrentSpan).
    span_start: u32 = 0,
    span_end: u32 = 0,
    has_span: bool = false,
};

/// max 16 stages. The actual stack for dart is usually 4-8 layers, so 16 is enough. If over, keep inner-most
/// (silently drop new push).
pub const max_error_stack: usize = 64;

/// snapshot inline the **pre-extracted** information of error_stack at the time of calling recordErrorSpan
/// Fixed to buffer. The slice pointer in source/path has been resolved (= scratch arena deinit /
/// To dangling with owned source free), line_text / line_no / col_no / path/label
/// Dup and save everything to fixed-size buffer. Now it's safe until it reaches the driver catch path.
pub const ErrorTraceFrame = struct {
    /// Path string (absolute or passed by driver). Truncate (rare path) if the 256 bytes limit is exceeded.
    path_buf: [256]u8 = @splat(0),
    path_len: usize = 0,
    /// stack trace end-of-line labels (`root stylesheet` / `@use`, etc.). 32 is enough.
    label_buf: [32]u8 = @splat(0),
    label_len: usize = 0,
    /// 1-base line / 1-base column (value already +1 for drawing).
    line_no: u32 = 1,
    col_no: u32 = 1,
    /// caret end (= span_end line/col). If they are on the same line, draw caret to that column.
    end_line_no: u32 = 1,
    end_col_no: u32 = 1,
    /// text of frame line (bytes of the line pointed to by line_no). truncate at 512 limit.
    line_text_buf: [512]u8 = @splat(0),
    line_text_len: usize = 0,
    /// Whether this frame had a span (= recordErrorSpan or @use updated).
    /// If false, trace line will be output with fallback of line=1 col=1.
    has_span: bool = false,
};

/// Single thread-local bundle for error context / resolver stack / snapshot (avoids torn reads across fields).
pub const ErrorState = struct {
    context_message_buf: [512]u8 = @splat(0),
    /// Which frame of the snapshot, counted from the innermost, the trace's
    /// source excerpt shows: an @error in a content block shows the
    /// @include that passed it.
    snippet_frame_from_end: usize = 0,
    context_message_len: usize = 0,
    last_error_ctx: ErrorContext = .{},
    error_stack: [max_error_stack]ErrorStackFrame = @splat(.{ .path = "", .source = "", .label = "" }),
    error_stack_len: usize = 0,
    /// Frames dropped by `pushFrame` because the stack was full. `popFrame`
    /// consumes this before touching `error_stack_len` so callers'
    /// unconditional `defer popFrame()` stays balanced past max depth.
    error_stack_overflow: usize = 0,
    error_stack_snapshot: [max_error_stack]ErrorTraceFrame = @splat(.{}),
    error_stack_snapshot_len: usize = 0,
    /// Set once the current error has been written to stderr, so the
    /// caller that receives it does not write it again.
    reported: bool = false,
    /// A second span the excerpt shows, labeled "declaration", with the
    /// error's own labeled "invocation".
    secondary: ErrorTraceFrame = .{},
    has_secondary: bool = false,
    /// A frame the trace has for the callable, at its call.
    callee_label_buf: [64]u8 = @splat(0),
    callee_label_len: usize = 0,
    /// Labels of the two spans in place of "invocation" and "declaration",
    /// each span then in a box of its own.
    primary_label_buf: [128]u8 = @splat(0),
    primary_label_len: usize = 0,
    secondary_label_buf: [128]u8 = @splat(0),
    secondary_label_len: usize = 0,
    custom_labels: bool = false,
    /// The labeled spans of one file are in one box all the same.
    shared_box: bool = false,
    /// Text a function read, shown before the trace where it failed,
    /// with a trace of its own: `- 1:2  root stylesheet`.
    text_frame: ErrorTraceFrame = .{},
    has_text_frame: bool = false,
    /// The text frame is where the error is: it takes the place of the
    /// innermost frame of the trace, the call then shown beside it when
    /// spans are labeled.
    text_frame_is_location: bool = false,
};

pub fn setTextFrameIsLocation(at: bool) void {
    error_state.text_frame_is_location = at;
}

/// Puts the text frame in place of the innermost of `frames`, keeping its
/// label; the call it replaces is the second labeled span when there are
/// labels. False when there is no text frame to place so.
pub fn placeTextFrame(frames: []ErrorTraceFrame) bool {
    if (!error_state.has_text_frame or !error_state.text_frame_is_location or frames.len == 0) return false;
    const inner = &frames[frames.len - 1];
    const call = inner.*;
    inner.* = error_state.text_frame;
    inner.label_buf = call.label_buf;
    inner.label_len = call.label_len;
    if (error_state.custom_labels) {
        error_state.secondary = call;
        error_state.has_secondary = true;
    }
    error_state.has_text_frame = false;
    error_state.text_frame_is_location = false;
    return true;
}

/// Shows `text` before the trace of the current error, at `offset` for
/// `width` bytes, as text a function failed to read.
pub fn setTextFrame(text: []const u8, offset: usize, width: usize) void {
    const at = @min(offset, text.len);
    const line_start = lineStartBefore(text, at);
    const line_end = lineTextEnd(text, at);
    const line_no: u32 = @intCast(lineNumberAt(text, line_start));
    const col: u32 = @intCast(at - line_start + 1);
    fillTraceFrame(&error_state.text_frame, "-", "root stylesheet", line_no, col, line_no, col + @as(u32, @intCast(width)), text[line_start..line_end]);
    error_state.has_text_frame = true;
}

/// The values a calculation error is about, and how its message writes
/// them, for the caller to find where they were written.
pub const CalcErrorValues = struct {
    a: u64,
    b: ?u64,
    a_text: [128]u8 = @splat(0),
    a_len: usize = 0,
    b_text: [128]u8 = @splat(0),
    b_len: usize = 0,
};
pub threadlocal var calc_error_values: ?CalcErrorValues = null;

pub fn setCalcErrorValues(a: u64, b: ?u64, a_text: []const u8, b_text: []const u8) void {
    var v: CalcErrorValues = .{ .a = a, .b = b };
    v.a_len = @min(a_text.len, v.a_text.len);
    @memcpy(v.a_text[0..v.a_len], a_text[0..v.a_len]);
    v.b_len = @min(b_text.len, v.b_text.len);
    @memcpy(v.b_text[0..v.b_len], b_text[0..v.b_len]);
    calc_error_values = v;
}

pub fn setSpanLabels(primary: []const u8, secondary: []const u8) void {
    const st = &error_state;
    st.primary_label_len = @min(primary.len, st.primary_label_buf.len);
    @memcpy(st.primary_label_buf[0..st.primary_label_len], primary[0..st.primary_label_len]);
    st.secondary_label_len = @min(secondary.len, st.secondary_label_buf.len);
    @memcpy(st.secondary_label_buf[0..st.secondary_label_len], secondary[0..st.secondary_label_len]);
    st.custom_labels = true;
    st.shared_box = false;
}

/// Puts away the second span and the labels of both.
pub fn clearSecondarySpan() void {
    const st = &error_state;
    st.has_secondary = false;
    st.primary_label_len = 0;
    st.secondary_label_len = 0;
    st.custom_labels = false;
    st.shared_box = false;
}

/// `setSpanLabels` for spans one box shows when they are in one file.
pub fn setSpanLabelsSharedBox(primary: []const u8, secondary: []const u8) void {
    setSpanLabels(primary, secondary);
    error_state.shared_box = true;
}

pub threadlocal var error_state: ErrorState = std.mem.zeroes(ErrorState);

/// The origin of code an error found after the run is in, when that is
/// not the code running last: the trace is the one frame of its file.
pub threadlocal var error_origin: ?u32 = null;

/// An error found before the compile ran, raised when it reaches the code
/// that failed: what was written before it comes first.
threadlocal var deferred_error: ?*ErrorState = null;

/// Keep the current error, `err`, to raise later; false when it is no
/// error of the stylesheet or one is kept already.
pub fn deferCurrentError(err: anyerror) bool {
    if (deferred_error != null) return false;
    if (err == error.OutOfMemory or err == error.FileImportDenied or resource_budget.limitMessage(err) != null or stack_guard.tripped()) return false;
    if (currentContextMessage() == null) setContextMessage(errorToUserMessageWithContext(err));
    const saved = std.heap.c_allocator.create(ErrorState) catch return false;
    saved.* = error_state;
    deferred_error = saved;
    return true;
}

/// Make the kept error the current one again.
pub fn restoreDeferredError() bool {
    const saved = deferred_error orelse return false;
    error_state = saved.*;
    // Its frames point into what the resolver freed; the snapshot stays.
    error_state.error_stack_len = 0;
    error_state.error_stack_overflow = 0;
    std.heap.c_allocator.destroy(saved);
    deferred_error = null;
    return true;
}

fn dropDeferredError() void {
    if (deferred_error) |saved| std.heap.c_allocator.destroy(saved);
    deferred_error = null;
}

pub fn pushFrame(path: []const u8, source: []const u8, label: []const u8) void {
    if (error_state.error_stack_len >= max_error_stack) {
        // Keep push/pop balanced for callers' `defer popFrame()`: count the
        // dropped frame so the matching pop doesn't remove an unrelated one.
        error_state.error_stack_overflow += 1;
        return;
    }
    error_state.error_stack[error_state.error_stack_len] = .{ .path = path, .source = source, .label = label };
    error_state.error_stack_len += 1;
}

pub fn popFrame() void {
    if (error_state.error_stack_overflow > 0) {
        error_state.error_stack_overflow -= 1;
        return;
    }
    if (error_state.error_stack_len > 0) error_state.error_stack_len -= 1;
}

/// Record the caller-side span that triggered a child load on the current
/// top frame before pushing the child frame. Pass the span dart-sass points
/// its parent trace line at -- for `@import` that is the URL token span
/// (quote start), not the statement head. The trace line for the parent then
/// reads `{parent} {l}:{c} {label}` instead of the 1:1 fallback. No-op when
/// the stack is empty.
pub fn setTopFrameSpan(start: u32, end: u32) void {
    if (error_state.error_stack_len == 0) return;
    var f = &error_state.error_stack[error_state.error_stack_len - 1];
    f.span_start = start;
    f.span_end = end;
    f.has_span = true;
}

/// Copy the current error_stack to snapshot. Automatically called with recordErrorSpan. caller is
/// Not expected to be called directly (published for testing purposes). Since slice pointer of path/source is short-lived,
/// Dup path/label/line_text into fixed-size buffer for each frame.
fn snapshotErrorStack() void {
    var i: usize = 0;
    while (i < error_state.error_stack_len) : (i += 1) {
        const src = error_state.error_stack[i];
        var dst = ErrorTraceFrame{};

        // path dup (truncate if > 256)
        const shown_path = displayPath(src.path);
        const plen = @min(shown_path.len, dst.path_buf.len);
        @memcpy(dst.path_buf[0..plen], shown_path[0..plen]);
        dst.path_len = plen;

        // label dup
        const llen = @min(src.label.len, dst.label_buf.len);
        @memcpy(dst.label_buf[0..llen], src.label[0..llen]);
        dst.label_len = llen;

        if (src.has_span and src.source.len > 0) {
            const start_pos = offsetToLineColFromSource(src.source, src.span_start);
            const end_pos = offsetToLineColFromSource(src.source, src.span_end);
            dst.line_no = start_pos.line + 1;
            dst.col_no = start_pos.col + 1;
            dst.end_line_no = end_pos.line + 1;
            dst.end_col_no = end_pos.col + 1;
            dst.has_span = true;

            // Extract the corresponding line  ->  dup to line_text_buf (truncate if > 512)
            const line_text = extractLineFromSource(src.source, start_pos.line);
            const tlen = @min(line_text.len, dst.line_text_buf.len);
            @memcpy(dst.line_text_buf[0..tlen], line_text[0..tlen]);
            dst.line_text_len = tlen;
        } else {
            dst.has_span = false;
        }

        error_state.error_stack_snapshot[i] = dst;
    }
    error_state.error_stack_snapshot_len = error_state.error_stack_len;
}

/// Helper to extract the corresponding line (excluding newline) from source bytes using line index (0-base).
/// Where the line holding `offset` starts, a carriage return not before a
/// line feed ending a line as Sass counts them.
pub fn lineStartBefore(source: []const u8, offset: usize) usize {
    var i = @min(offset, source.len);
    while (i > 0) : (i -= 1) {
        if (endsLineAt(source, i - 1)) return i;
    }
    return 0;
}

/// The number, from 1, of the line that starts at `line_start`.
pub fn lineNumberAt(source: []const u8, line_start: usize) u32 {
    var n: u32 = 1;
    for (0..@min(line_start, source.len)) |i| {
        if (endsLineAt(source, i)) n += 1;
    }
    return n;
}

/// Where the text Sass shows of the line holding `offset` ends: with the
/// carriage return that ends it, before a line feed.
pub fn lineTextEnd(source: []const u8, offset: usize) usize {
    var i = @min(offset, source.len);
    while (i < source.len and !endsLineAt(source, i)) i += 1;
    if (i < source.len and source[i] == '\r') i += 1;
    return i;
}

/// Whether a line ends at `i`: a line feed, or a carriage return not
/// before one, as Sass counts lines.
pub fn endsLineAt(source: []const u8, i: usize) bool {
    return source[i] == '\n' or (source[i] == '\r' and (i + 1 >= source.len or source[i + 1] != '\n'));
}

fn extractLineFromSource(source: []const u8, line: u32) []const u8 {
    var current_line: u32 = 0;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        if (current_line == line) break;
        if (endsLineAt(source, i)) {
            current_line += 1;
            line_start = i + 1;
        }
    }
    if (current_line < line) return "";
    // A line is shown with the carriage return that ends it.
    var line_end: usize = line_start;
    while (line_end < source.len and !endsLineAt(source, line_end)) : (line_end += 1) {}
    if (line_end < source.len and source[line_end] == '\r') line_end += 1;
    return source[line_start..line_end];
}

/// Return last_error_ctx.last_err (fallback if not set).
pub fn lastErrorOr(fallback: anyerror) anyerror {
    return error_state.last_error_ctx.last_err orelse fallback;
}

/// Write official Sass CLI compatible source frame to stderr.
/// Example output:
/// |
/// 1 | .foo { color: 1px + 1em; }
/// | ^^^^^^^^^^
/// |
///   path/to/file.scss 1:15  root stylesheet
///
/// If span spans multiple lines, indicate only the first line with a caret indicator (dart compatible, truncate).
pub fn writeSourceFrame(
    source: []const u8,
    line_starts: []const u32,
    span_start: u32,
    span_end: u32,
    path: []const u8,
) void {
    writeSourceFrameWithLabel(source, line_starts, span_start, span_end, path, "root stylesheet");
}

/// Single frame drawing + optional label (`root stylesheet` / `@use` / function name etc).
fn writeSourceFrameWithLabel(
    source: []const u8,
    line_starts: []const u32,
    span_start: u32,
    span_end: u32,
    path: []const u8,
    label: []const u8,
) void {
    const start_pos = offsetToLineCol(line_starts, source.len, span_start);
    const end_pos = offsetToLineCol(line_starts, source.len, span_end);
    var lines: [max_snippet_lines][]const u8 = undefined;
    var count: usize = 0;
    var line = start_pos.line;
    while (line <= end_pos.line and count < lines.len) : (line += 1) {
        lines[count] = extractLine(source, line_starts, line);
        count += 1;
    }
    writeSnippetToStderr(start_pos.line + 1, start_pos.col, end_pos.line + 1, end_pos.col, lines[0..count]);
    eprint("  {s} {d}:{d}  {s}\n", .{
        displayPath(path),
        start_pos.line + 1,
        (if (count > 0) displayCol(lines[0], start_pos.col) else start_pos.col) + 1,
        label,
    });
}

/// Lines of a span past the first that a drawing shows at most; a longer
/// span is drawn on its first line.
const max_snippet_lines = 256;

const SnippetStyle = struct {
    unicode: bool,
    ansi: bool,
};

const ansi_blue = "\x1b[34m";
const ansi_red = "\x1b[31m";
const ansi_reset = "\x1b[0m";

fn decimalWidth(n: u32) usize {
    var width: usize = 1;
    var v = n;
    while (v >= 10) : (v /= 10) width += 1;
    return width;
}

fn writeColored(w: *std.Io.Writer, on: bool, color: []const u8, text: []const u8) !void {
    if (on) try w.writeAll(color);
    try w.writeAll(text);
    if (on) try w.writeAll(ansi_reset);
}

/// The line number (or the room for one) and the bar after it.
fn writeSnippetGutter(w: *std.Io.Writer, style: SnippetStyle, width: usize, line_no: ?u32) !void {
    if (style.ansi) try w.writeAll(ansi_blue);
    if (line_no) |n| {
        try w.print("{d}", .{n});
        try w.splatByteAll(' ', width - decimalWidth(n));
    } else {
        try w.splatByteAll(' ', width);
    }
    try w.writeAll(if (style.unicode) " \u{2502}" else " |");
    if (style.ansi) try w.writeAll(ansi_reset);
    try w.writeByte(' ');
}

fn writeSnippetBar(w: *std.Io.Writer, style: SnippetStyle, width: usize, bar: []const u8) !void {
    if (style.ansi) try w.writeAll(ansi_blue);
    try w.splatByteAll(' ', width + 1);
    try w.writeAll(bar);
    if (style.ansi) try w.writeAll(ansi_reset);
    try w.writeByte('\n');
}

/// The excerpt of the source a span covers, as Sass draws it: the line it
/// is on with carets under it, or, when `lines` holds every line of a span
/// over several, those lines with a line from its start to its end.
/// Lines are 1-based, columns 0-based; `end_col` is past the span.
fn writeSnippet(w: *std.Io.Writer, style: SnippetStyle, line_no: u32, start_col: u32, end_line_no: u32, end_col: u32, lines: []const []const u8) !void {
    if (lines.len == 0) return;
    const multi = end_line_no > line_no and lines.len == end_line_no - line_no + 1;
    const width = decimalWidth(if (multi) end_line_no else line_no);
    try writeSnippetBar(w, style, width, if (style.unicode) "\u{2577}" else ",");
    const first = lines[0];
    const s: usize = @min(start_col, first.len);
    if (!multi) {
        const caret_end: u32 = if (end_line_no == line_no) @max(end_col, start_col) else @intCast(@max(first.len, start_col));
        const e: usize = @min(@max(caret_end, s), first.len);
        try writeSnippetGutter(w, style, width, line_no);
        try w.writeAll(first[0..s]);
        try writeColored(w, style.ansi, ansi_red, first[s..e]);
        try w.writeAll(first[e..]);
        try w.writeByte('\n');
        try writeSnippetGutter(w, style, width, null);
        if (style.ansi) try w.writeAll(ansi_red);
        const shown_start = displayCol(first, start_col);
        try w.splatByteAll(' ', shown_start);
        try w.splatByteAll('^', @max(displayCol(first, caret_end) -| shown_start, 1));
        if (style.ansi) try w.writeAll(ansi_reset);
        try w.writeByte('\n');
    } else {
        const dash = if (style.unicode) "\u{2500}" else "-";
        const bar = if (style.unicode) "\u{2502}" else "|";
        const corner_start = if (style.unicode) "\u{250C}" else ",";
        const corner_end = if (style.unicode) "\u{2514}" else "'";
        // A span from the start of its first line's text is marked on that
        // line, and one to the end of its last line's text, on that line.
        const from_line_start = std.mem.trim(u8, first[0..s], " \t").len == 0;
        // Lines of a span over several are shown without a carriage return.
        const last = std.mem.trimEnd(u8, lines[lines.len - 1], "\r");
        const last_end: usize = @min(end_col, last.len);
        const to_line_end = last_end >= std.mem.trimEnd(u8, last, " \t\r").len;
        const first_text = std.mem.trimEnd(u8, first, "\r");
        try writeSnippetGutter(w, style, width, line_no);
        if (from_line_start) {
            try writeColored(w, style.ansi, ansi_red, corner_start);
            try w.writeByte(' ');
        } else try w.writeAll("  ");
        try w.writeAll(first_text[0..@min(s, first_text.len)]);
        try writeColored(w, style.ansi, ansi_red, first_text[@min(s, first_text.len)..]);
        try w.writeByte('\n');
        if (!from_line_start) {
            try writeSnippetGutter(w, style, width, null);
            try writeColored(w, style.ansi, ansi_red, corner_start);
            if (style.ansi) try w.writeAll(ansi_red);
            for (0..displayCol(first_text, start_col) + 1) |_| try w.writeAll(dash);
            try w.writeByte('^');
            if (style.ansi) try w.writeAll(ansi_reset);
            try w.writeByte('\n');
        }
        for (lines[1..], 1..) |raw_text, k| {
            const text = std.mem.trimEnd(u8, raw_text, "\r");
            const is_last = k == lines.len - 1;
            const e: usize = if (is_last) last_end else text.len;
            try writeSnippetGutter(w, style, width, line_no + @as(u32, @intCast(k)));
            try writeColored(w, style.ansi, ansi_red, if (is_last and to_line_end) corner_end else bar);
            try w.writeByte(' ');
            try writeColored(w, style.ansi, ansi_red, text[0..e]);
            try w.writeAll(text[e..]);
            try w.writeByte('\n');
        }
        if (to_line_end) {
            try writeSnippetBar(w, style, width, if (style.unicode) "\u{2575}" else "'");
            return;
        }
        try writeSnippetGutter(w, style, width, null);
        try writeColored(w, style.ansi, ansi_red, if (style.unicode) "\u{2514}" else "'");
        if (style.ansi) try w.writeAll(ansi_red);
        for (0..displayCol(last, end_col)) |_| try w.writeAll(dash);
        try w.writeByte('^');
        if (style.ansi) try w.writeAll(ansi_reset);
        try w.writeByte('\n');
    }
    try writeSnippetBar(w, style, width, if (style.unicode) "\u{2575}" else "'");
}

fn writeSnippetToStderr(line_no: u32, start_col: u32, end_line_no: u32, end_col: u32, lines: []const []const u8) void {
    var aw = std.Io.Writer.Allocating.init(std.heap.c_allocator);
    defer aw.deinit();
    const style: SnippetStyle = .{ .unicode = unicodeDiagnosticsEnabled(), .ansi = ansiDiagnosticsEnabled() };
    writeSnippet(&aw.writer, style, line_no, start_col, end_line_no, end_col, lines) catch return;
    eprint("{s}", .{aw.written()});
}

/// The source the entry was read from, for drawing a span over several
/// lines of it; other files are read again by their path.
threadlocal var snippet_entry_path: []u8 = &.{};
threadlocal var snippet_entry_source: []u8 = &.{};

/// Keeps a copy of the entry's path, as traces show it, and source.
pub fn setSnippetEntrySource(path: []const u8, source: []const u8) void {
    clearColumnSources();
    std.heap.c_allocator.free(snippet_entry_path);
    std.heap.c_allocator.free(snippet_entry_source);
    snippet_entry_path = std.heap.c_allocator.dupe(u8, displayPath(path)) catch &.{};
    snippet_entry_source = std.heap.c_allocator.dupe(u8, source) catch &.{};
}

/// The entry's source when `path` names it, as traces show it.
pub fn snippetEntrySourceFor(path: []const u8) ?[]const u8 {
    if (snippet_entry_source.len == 0) return null;
    if (!std.mem.eql(u8, withoutDotSlash(displayPath(path)), withoutDotSlash(snippet_entry_path))) return null;
    return snippet_entry_source;
}

/// Columns are counted as Sass counts them, in UTF-16 code units: the
/// width of `text` so counted.
pub fn utf16Width(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (len == 1 or i + len > text.len) {
            n += 1;
            i += 1;
            continue;
        }
        n += if (len == 4) 2 else 1;
        i += len;
    }
    return n;
}

/// The column, from 0, that byte column `col` (from 0) of `line` is at.
fn displayCol(line: []const u8, col: usize) usize {
    const within = @min(col, line.len);
    return utf16Width(line[0..within]) + (col - within);
}

/// Sources read again to count the columns of a trace's outer frames,
/// by path; cleared for each compile.
threadlocal var column_sources: std.StringHashMapUnmanaged([]u8) = .empty;

fn clearColumnSources() void {
    var it = column_sources.iterator();
    while (it.next()) |entry| {
        std.heap.c_allocator.free(entry.key_ptr.*);
        std.heap.c_allocator.free(entry.value_ptr.*);
    }
    column_sources.clearRetainingCapacity();
}

/// Line `line_no` (from 1) of the file at `path`, as diagnostics name it.
fn sourceLine(path: []const u8, line_no: u32) ?[]const u8 {
    const src = snippetEntrySourceFor(path) orelse blk: {
        if (column_sources.get(path)) |s| break :blk s;
        if (path.len == 0 or std.mem.eql(u8, path, "-")) return null;
        const read = std.Io.Dir.cwd().readFileAlloc(zsass_io.io, path, std.heap.c_allocator, .limited(64 << 20)) catch return null;
        const key = std.heap.c_allocator.dupe(u8, path) catch {
            std.heap.c_allocator.free(read);
            return null;
        };
        column_sources.put(std.heap.c_allocator, key, read) catch {
            std.heap.c_allocator.free(key);
            std.heap.c_allocator.free(read);
            return null;
        };
        break :blk read;
    };
    var line: u32 = 1;
    var start: usize = 0;
    var i: usize = 0;
    while (i < src.len and line < line_no) : (i += 1) {
        if (endsLineAt(src, i)) {
            line += 1;
            start = i + 1;
        }
    }
    if (line != line_no) return null;
    return src[start..lineTextEnd(src, start)];
}

/// The column, from 1, a trace shows for `f`.
fn frameDisplayCol(f: *const ErrorTraceFrame) u32 {
    if (f.col_no <= 1) return f.col_no;
    const line = if (f.line_text_len != 0) f.line_text_buf[0..f.line_text_len] else sourceLine(f.path_buf[0..f.path_len], f.line_no) orelse return f.col_no;
    return @intCast(displayCol(line, f.col_no - 1) + 1);
}

/// A path as diagnostics show it: standard input is `-`.
threadlocal var display_bufs: [8][1024]u8 = undefined;
threadlocal var display_next: usize = 0;

/// `path` as Sass shows it. The result lasts for eight more calls.
pub fn displayPath(path: []const u8) []const u8 {
    if (std.mem.eql(u8, path, "<stdin>")) return "-";
    const buf = &display_bufs[display_next];
    display_next = (display_next + 1) % display_bufs.len;
    return prettyPath(path, buf);
}

fn withoutDotSlash(path: []const u8) []const u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    return p;
}

/// Writes the excerpt of `frame` to stderr.
pub fn writeFrameExcerpt(frame: *const ErrorTraceFrame) void {
    var aw = std.Io.Writer.Allocating.init(std.heap.c_allocator);
    defer aw.deinit();
    const style: SnippetStyle = .{ .unicode = unicodeDiagnosticsEnabled(), .ansi = ansiDiagnosticsEnabled() };
    writeFrameSnippet(&aw.writer, style, frame) catch return;
    eprint("{s}", .{aw.written()});
}

/// Draws the excerpt of `frame`, with every line of its span when the
/// source of its file can be had.
fn writeFrameSnippet(w: *std.Io.Writer, style: SnippetStyle, frame: *const ErrorTraceFrame) !void {
    const first_line = frame.line_text_buf[0..frame.line_text_len];
    const start_col = frame.col_no -| 1;
    const end_col = frame.end_col_no -| 1;
    if (frame.end_line_no > frame.line_no and frame.end_line_no - frame.line_no < max_snippet_lines) {
        const path = frame.path_buf[0..frame.path_len];
        var owned: ?[]u8 = null;
        defer if (owned) |o| std.heap.c_allocator.free(o);
        const source: ?[]const u8 = snippetEntrySourceFor(path) orelse blk: {
            owned = std.Io.Dir.cwd().readFileAlloc(zsass_io.io, path, std.heap.c_allocator, .limited(64 << 20)) catch null;
            break :blk owned;
        };
        if (source) |src| {
            // Lines are counted at a carriage return too, but shown up to
            // a line feed: a span over lines a carriage return parts is
            // drawn over the lines a line feed does.
            var start: usize = 0;
            var end: usize = src.len;
            var current: u32 = 1;
            for (0..src.len) |i| {
                if (!endsLineAt(src, i)) continue;
                current += 1;
                if (current == frame.line_no) start = i + 1;
                if (current == frame.end_line_no + 1) {
                    end = i;
                    break;
                }
            }
            if (std.mem.lastIndexOfScalar(u8, src[0..start], '\n')) |nl| start = nl + 1 else start = 0;
            if (std.mem.indexOfScalarPos(u8, src, end, '\n')) |nl| end = nl else end = src.len;
            var lines: [max_snippet_lines][]const u8 = undefined;
            var count: usize = 0;
            var it = std.mem.splitScalar(u8, src[start..end], '\n');
            while (it.next()) |text| {
                if (count == lines.len) break;
                lines[count] = text;
                count += 1;
            }
            if (count == frame.end_line_no - frame.line_no + 1) {
                return writeSnippet(w, style, frame.line_no, start_col, frame.end_line_no, end_col, lines[0..count]);
            }
            if (count < frame.end_line_no - frame.line_no + 1 and std.mem.trim(u8, lines[0][0..@min(start_col, lines[0].len)], " \t").len == 0) {
                return writeSpanLinesOnly(w, style, frame.line_no, frame.end_line_no, lines[0..count]);
            }
        }
    }
    try writeSnippet(w, style, frame.line_no, start_col, frame.end_line_no, end_col, &.{first_line});
}

/// A span from the start of its line over lines a carriage return parts,
/// as Sass draws it: the lines a line feed parts, marked, with no end.
fn writeSpanLinesOnly(w: *std.Io.Writer, style: SnippetStyle, line_no: u32, end_line_no: u32, lines: []const []const u8) !void {
    const width = decimalWidth(end_line_no);
    try writeSnippetBar(w, style, width, if (style.unicode) "\u{2577}" else ",");
    for (lines, 0..) |text, k| {
        try writeSnippetGutter(w, style, width, line_no + @as(u32, @intCast(k)));
        try writeColored(w, style.ansi, ansi_red, if (k == 0) (if (style.unicode) "\u{250C}" else ",") else (if (style.unicode) "\u{2502}" else "|"));
        try w.writeByte(' ');
        try writeColored(w, style.ansi, ansi_red, text);
        try w.writeByte('\n');
    }
    try writeSnippetBar(w, style, width, if (style.unicode) "\u{2575}" else "'");
}

/// Draw a multi-level stack trace from error_stack_snapshot. If snapshot is empty, do nothing,
/// The caller (driver) issues a one-stage trace (entry only) via a separate route.
///
/// Output layout:
/// |
/// 1 | ...
/// | ^^^...
/// |
///   {inner} l:c  {label_inner}
///   {next}  l:c  {label_next}
///   ...
///   {outer} l:c  root stylesheet
///
/// Align the width of path+pos across the entire stack and column-align the label column (dart compatible).
/// The inner-most (path,source,span,label) traces the top of the stack, and the outer traces the stack toward the bottom.
pub fn writeStackTrace(allocator: std.mem.Allocator) !void {
    if (error_state.error_stack_snapshot_len == 0) return;
    try writeTraceFrames(allocator, error_state.error_stack_snapshot[0..error_state.error_stack_snapshot_len], true, "  ");
}

/// Writes `frames` (outermost first) as Sass does: the innermost frame's
/// source line with a caret when `with_snippet`, then one `path l:c  label`
/// line per frame, innermost first, each after `indent`.
pub fn writeTraceFrames(allocator: std.mem.Allocator, frames: []const ErrorTraceFrame, with_snippet: bool, indent: []const u8) !void {
    const slen = frames.len;
    if (slen == 0) return;
    const pieces = try allocator.alloc([]u8, slen);
    defer allocator.free(pieces);
    var filled: usize = 0;
    defer for (pieces[0..filled]) |piece| allocator.free(piece);

    var max_width: usize = 0;
    for (frames, 0..) |f, idx| {
        pieces[idx] = try allocator.print("{s} {d}:{d}", .{ displayPath(f.path_buf[0..f.path_len]), f.line_no, frameDisplayCol(&f) });
        filled += 1;
        if (pieces[idx].len > max_width) max_width = pieces[idx].len;
    }

    // The text a function failed to read comes first, with its own trace.
    if (with_snippet and error_state.has_text_frame) {
        error_state.has_text_frame = false;
        const tf = &error_state.text_frame;
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        const style: SnippetStyle = .{ .unicode = unicodeDiagnosticsEnabled(), .ansi = ansiDiagnosticsEnabled() };
        try writeFrameSnippet(&aw.writer, style, tf);
        eprint("{s}{s}- {d}:{d}  root stylesheet\n", .{ aw.written(), indent, tf.line_no, tf.col_no });
    }
    const labeled = with_snippet and error_state.has_secondary;
    defer if (labeled) {
        clearSecondarySpan();
        error_state.callee_label_len = 0;
    };
    if (with_snippet) {
        const from_end = if (error_state.snippet_frame_from_end < slen) error_state.snippet_frame_from_end else 0;
        const inner = frames[slen - 1 - from_end];
        if (inner.has_span and inner.line_text_len > 0) {
            var aw = std.Io.Writer.Allocating.init(allocator);
            defer aw.deinit();
            const style: SnippetStyle = .{ .unicode = unicodeDiagnosticsEnabled(), .ansi = ansiDiagnosticsEnabled() };
            if (labeled) {
                try writeLabeledSnippets(&aw.writer, style, &inner, &error_state.secondary);
            } else {
                try writeFrameSnippet(&aw.writer, style, &inner);
            }
            eprint("{s}", .{aw.written()});
        }
    }

    // A callable's frame, with or without its declaration shown.
    const callee_frame = with_snippet and error_state.callee_label_len > 0;
    defer if (callee_frame) {
        error_state.callee_label_len = 0;
    };
    if (callee_frame) {
        const idx = slen - 1;
        eprint("{s}{s}", .{ indent, pieces[idx] });
        eprintRepeat(' ', max_width - pieces[idx].len + 2);
        eprint("{s}\n", .{error_state.callee_label_buf[0..error_state.callee_label_len]});
    }
    var j: usize = 0;
    while (j < slen) : (j += 1) {
        const idx = slen - 1 - j;
        const f = frames[idx];
        const label = f.label_buf[0..f.label_len];
        const pad = max_width - pieces[idx].len + 2;
        eprint("{s}{s}", .{ indent, pieces[idx] });
        eprintRepeat(' ', pad);
        eprint("{s}\n", .{label});
    }
}

/// One labeled span of an excerpt: the error's in red, a second in blue.
const LabeledSpan = struct {
    frame: *const ErrorTraceFrame,
    primary: bool,

    fn line(self: LabeledSpan) u32 {
        return self.frame.line_no;
    }
};

fn writeLabeledCaret(w: *std.Io.Writer, style: SnippetStyle, width: usize, span: LabeledSpan) !void {
    const f = span.frame;
    // The line text is cut short, so a column past it is at its end.
    const line_len: u32 = @intCast(f.line_text_len);
    const start = @min(f.col_no -| 1, line_len);
    const end = if (f.end_line_no == f.line_no) @min(@max(f.end_col_no -| 1, start), line_len) else line_len;
    const color = if (span.primary) ansi_red else ansi_blue;
    if (style.ansi) try w.writeAll(color);
    const text = f.line_text_buf[0..f.line_text_len];
    const shown_start = displayCol(text, start);
    try w.splatByteAll(' ', shown_start);
    const n = @max(displayCol(text, end) -| shown_start, 1);
    if (span.primary) {
        try w.splatByteAll('^', n);
    } else {
        for (0..n) |_| try w.writeAll(if (style.unicode) "\u{2501}" else "=");
    }
    if (style.ansi) try w.writeAll(ansi_reset);
    const st = &error_state;
    const custom = if (span.primary) st.primary_label_buf[0..st.primary_label_len] else st.secondary_label_buf[0..st.secondary_label_len];
    if (st.custom_labels) {
        // Each further line of a label starts where its first did.
        var lines = std.mem.splitScalar(u8, custom, '\n');
        var first = true;
        while (lines.next()) |label_line| {
            if (!first) {
                try w.writeByte('\n');
                try writeSnippetGutter(w, style, width, null);
                try w.splatByteAll(' ', shown_start + n);
            }
            first = false;
            if (style.ansi) try w.writeAll(color);
            try w.writeByte(' ');
            try w.writeAll(label_line);
            if (style.ansi) try w.writeAll(ansi_reset);
        }
    } else {
        try writeColored(w, style.ansi, color, if (span.primary) " invocation" else " declaration");
    }
    try w.writeByte('\n');
}

fn writeLabeledSourceLine(w: *std.Io.Writer, style: SnippetStyle, width: usize, f: *const ErrorTraceFrame, highlight: bool) !void {
    const text = f.line_text_buf[0..f.line_text_len];
    try writeSnippetGutter(w, style, width, f.line_no);
    if (!highlight) {
        try w.writeAll(text);
    } else {
        const s: usize = @min(f.col_no -| 1, text.len);
        const e: usize = if (f.end_line_no == f.line_no) @min(@max(f.end_col_no -| 1, s), text.len) else text.len;
        try w.writeAll(text[0..s]);
        try writeColored(w, style.ansi, ansi_red, text[s..e]);
        try w.writeAll(text[e..]);
    }
    try w.writeByte('\n');
}

fn writeFileHeader(w: *std.Io.Writer, style: SnippetStyle, width: usize, path: []const u8) !void {
    if (style.ansi) try w.writeAll(ansi_blue);
    try w.splatByteAll(' ', width + 1);
    try w.writeAll(if (style.unicode) "\u{250C}" else ",");
    if (style.ansi) try w.writeAll(ansi_reset);
    try writeColored(w, style.ansi, ansi_blue, if (style.unicode) "\u{2500}\u{2500}>" else "-->");
    try w.print(" {s}\n", .{path});
}

/// The excerpt of an error at a call with the callable's declaration: in
/// one box, in line order, when both are in one file; in a box each,
/// headed by its file, when not.
fn writeLabeledSnippets(w: *std.Io.Writer, style: SnippetStyle, primary: *const ErrorTraceFrame, secondary: *const ErrorTraceFrame) !void {
    const close = if (style.unicode) "\u{2575}" else "'";
    const p: LabeledSpan = .{ .frame = primary, .primary = true };
    const s: LabeledSpan = .{ .frame = secondary, .primary = false };
    const p_path = primary.path_buf[0..primary.path_len];
    const s_path = secondary.path_buf[0..secondary.path_len];
    // A span with no URL (standard input, or a built-in function with more
    // than one signature) is a box of its own, with no file named; the
    // other box names its own.
    const p_url = displayPath(p_path);
    const s_url = displayPath(s_path);
    const p_none = std.mem.eql(u8, p_url, "-") or p_url.len == 0;
    const s_none = std.mem.eql(u8, s_url, "-") or s_url.len == 0;
    // Spans labeled by their values are a box each.
    const separate = error_state.custom_labels and !error_state.shared_box;
    if (separate or p_none or s_none or !std.mem.eql(u8, p_url, s_url)) {
        for ([_]LabeledSpan{ p, s }) |span| {
            const width = decimalWidth(span.line());
            const none = if (span.primary) p_none else s_none;
            if (none or (separate and std.mem.eql(u8, p_url, s_url))) {
                try writeSnippetBar(w, style, width, if (style.unicode) "\u{2577}" else ",");
            } else {
                try writeFileHeader(w, style, width, if (span.primary) p_url else s_url);
            }
            try writeLabeledSourceLine(w, style, width, span.frame, span.primary);
            try writeSnippetGutter(w, style, width, null);
            try writeLabeledCaret(w, style, width, span);
            try writeSnippetBar(w, style, width, close);
        }
        return;
    }
    if (p.line() == s.line()) {
        const width = decimalWidth(p.line());
        try writeSnippetBar(w, style, width, if (style.unicode) "\u{2577}" else ",");
        try writeLabeledSourceLine(w, style, width, primary, true);
        try writeSnippetGutter(w, style, width, null);
        try writeLabeledCaret(w, style, width, p);
        try writeSnippetGutter(w, style, width, null);
        try writeLabeledCaret(w, style, width, s);
        try writeSnippetBar(w, style, width, close);
        return;
    }
    const first = if (p.line() < s.line()) p else s;
    const second = if (p.line() < s.line()) s else p;
    const gap = second.line() - first.line() > 1;
    const width = @max(decimalWidth(second.line()), @as(usize, if (gap) 3 else 0));
    try writeSnippetBar(w, style, width, if (style.unicode) "\u{2577}" else ",");
    for ([_]LabeledSpan{ first, second }, 0..) |span, k| {
        if (k == 1 and gap) {
            if (style.ansi) try w.writeAll(ansi_blue);
            try w.writeAll("...");
            try w.splatByteAll(' ', width - 3);
            try w.writeAll(if (style.unicode) " \u{2502}" else " |");
            if (style.ansi) try w.writeAll(ansi_reset);
            try w.writeByte('\n');
        }
        try writeLabeledSourceLine(w, style, width, span.frame, span.primary);
        try writeSnippetGutter(w, style, width, null);
        try writeLabeledCaret(w, style, width, span);
    }
    try writeSnippetBar(w, style, width, close);
}

threadlocal var cwd_buf: [4096]u8 = undefined;
threadlocal var cwd_len: ?usize = null;

/// An absolute `path` relative to the working directory when that is
/// shorter, as Sass shows a path.
pub fn prettyPath(path: []const u8, out: []u8) []const u8 {
    if (path.len == 0 or path[0] != '/') return path;
    const cwd = blk: {
        if (cwd_len) |n| break :blk cwd_buf[0..n];
        const real = zsass_io.realPathAlloc(std.Io.Dir.cwd(), ".", std.heap.c_allocator) catch return path;
        defer std.heap.c_allocator.free(real);
        if (real.len > cwd_buf.len) return path;
        @memcpy(cwd_buf[0..real.len], real);
        cwd_len = real.len;
        break :blk cwd_buf[0..real.len];
    };
    return relativePath(cwd, path, out) orelse path;
}

/// `path` from the directory `from`, both absolute, when it is shorter.
fn relativePath(from: []const u8, path: []const u8, out: []u8) ?[]const u8 {
    var a = std.mem.tokenizeScalar(u8, from, '/');
    var b = std.mem.tokenizeScalar(u8, path, '/');
    while (true) {
        const ia = a.index;
        const ib = b.index;
        const x = a.next() orelse {
            b.index = ib;
            break;
        };
        const y = b.next() orelse {
            a.index = ia;
            b.index = ib;
            break;
        };
        if (!std.mem.eql(u8, x, y)) {
            a.index = ia;
            b.index = ib;
            break;
        }
    }
    var len: usize = 0;
    while (a.next()) |_| {
        if (len + 3 > out.len) return null;
        @memcpy(out[len..][0..3], "../");
        len += 3;
    }
    const rest = std.mem.trimStart(u8, path[b.index..], "/");
    if (rest.len == 0 or len + rest.len > out.len) return null;
    @memcpy(out[len..][0..rest.len], rest);
    len += rest.len;
    if (len >= path.len) return null;
    return out[0..len];
}

test "error format: relative path when shorter" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("../selc/t.scss", relativePath("/a/b/p10", "/a/b/selc/t.scss", &buf).?);
    try std.testing.expectEqualStrings("c/t.scss", relativePath("/a/b", "/a/b/c/t.scss", &buf).?);
    try std.testing.expect(relativePath("/home/u", "/tmp/x.scss", &buf) == null);
}

/// Fills a trace frame.
pub fn fillTraceFrame(frame: *ErrorTraceFrame, path_in: []const u8, label: []const u8, line_no: u32, col_no: u32, end_line_no: u32, end_col_no: u32, line_text: []const u8) void {
    frame.* = .{};
    const path = displayPath(path_in);
    const p_len = @min(path.len, frame.path_buf.len);
    @memcpy(frame.path_buf[0..p_len], path[0..p_len]);
    frame.path_len = p_len;
    const l_len = @min(label.len, frame.label_buf.len);
    @memcpy(frame.label_buf[0..l_len], label[0..l_len]);
    frame.label_len = l_len;
    frame.line_no = line_no;
    frame.col_no = col_no;
    frame.end_line_no = end_line_no;
    frame.end_col_no = end_col_no;
    const t_len = @min(line_text.len, frame.line_text_buf.len);
    @memcpy(frame.line_text_buf[0..t_len], line_text[0..t_len]);
    frame.line_text_len = t_len;
    frame.has_span = true;
}

/// Render the current diagnostic (message + inner-most source frame + stack
/// trace from `error_stack_snapshot`) into an `allocator`-owned string.
/// Embedding-API counterpart of the stderr renderers above (writeSourceFrame /
/// writeStackTrace): batch compiles (`embed_batch.zig`) attach this to the
/// per-file result so watchers can show dart-style diagnostics instead of a
/// bare error tag. Returns null when allocation fails.
pub fn formatDiagnosticAlloc(allocator: std.mem.Allocator, err: anyerror) ?[]u8 {
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    formatDiagnosticToWriter(&aw.writer, err) catch return null;
    return aw.toOwnedSlice() catch null;
}

fn writeSpaces(w: *std.Io.Writer, n: usize) !void {
    try w.splatByteAll(' ', n);
}

fn formatDiagnosticToWriter(w: *std.Io.Writer, err: anyerror) !void {
    try w.print("Error: {s}\n", .{errorToUserMessageWithContext(err)});
    collapseExpectedErrorSpan(errorToUserMessageWithContext(err));
    const slen = error_state.error_stack_snapshot_len;
    if (slen == 0) return;

    // Inner-most source frame, honoring the unicode/ASCII diagnostics toggle.
    const inner = &error_state.error_stack_snapshot[slen - 1];
    if (inner.has_span and inner.line_text_len > 0) {
        try writeFrameSnippet(w, .{ .unicode = unicodeDiagnosticsEnabled(), .ansi = false }, inner);
    }

    // Trace lines, inner -> outer, with the label column aligned (dart compatible).
    var piece_bufs: [max_error_stack][300]u8 = undefined;
    var pieces: [max_error_stack][]const u8 = undefined;
    var max_width: usize = 0;
    var i: usize = 0;
    while (i < slen) : (i += 1) {
        const f = &error_state.error_stack_snapshot[i];
        pieces[i] = std.fmt.bufPrint(&piece_bufs[i], "{s} {d}:{d}", .{
            displayPath(f.path_buf[0..f.path_len]),
            f.line_no,
            frameDisplayCol(f),
        }) catch "?";
        if (pieces[i].len > max_width) max_width = pieces[i].len;
    }
    var j: usize = 0;
    while (j < slen) : (j += 1) {
        const idx = slen - 1 - j;
        const f = &error_state.error_stack_snapshot[idx];
        try w.print("  {s}", .{pieces[idx]});
        try writeSpaces(w, max_width - pieces[idx].len + 2);
        try w.print("{s}\n", .{f.label_buf[0..f.label_len]});
    }
}

/// Simple helper to calculate LineCol directly from source bytes (no need for line_starts, for stack trace).
fn offsetToLineColFromSource(source: []const u8, offset: u32) LineCol {
    var line: u32 = 0;
    var col_base: u32 = 0;
    var i: u32 = 0;
    const limit = if (offset > source.len) @as(u32, @intCast(source.len)) else offset;
    while (i < limit) : (i += 1) {
        if (endsLineAt(source, i)) {
            line += 1;
            col_base = i + 1;
        }
    }
    return .{ .line = line, .col = limit - col_base };
}

const LineCol = struct { line: u32, col: u32 };

fn offsetToLineCol(line_starts: []const u32, source_len: usize, offset: u32) LineCol {
    if (line_starts.len == 0) return .{ .line = 0, .col = offset };
    var lo: usize = 0;
    var hi: usize = line_starts.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (line_starts[mid] <= offset) lo = mid else hi = mid;
    }
    const line: u32 = @intCast(lo);
    const col_base = line_starts[lo];
    const safe_offset = if (offset > source_len) @as(u32, @intCast(source_len)) else offset;
    const col: u32 = if (safe_offset > col_base) safe_offset - col_base else 0;
    return .{ .line = line, .col = col };
}

fn extractLine(source: []const u8, line_starts: []const u32, line: u32) []const u8 {
    if (line_starts.len == 0) {
        const newline = std.mem.indexOfScalar(u8, source, '\n') orelse source.len;
        return source[0..newline];
    }
    const idx: usize = @intCast(line);
    if (idx >= line_starts.len) return "";
    const start: usize = line_starts[idx];
    if (start > source.len) return "";
    // Shown with the carriage return that ends it.
    var line_end: usize = if (idx + 1 < line_starts.len) line_starts[idx + 1] else source.len;
    if (line_end > start and line_end <= source.len and source[line_end - 1] == '\n') line_end -= 1;
    if (line_end > source.len) line_end = source.len;
    if (line_end < start) line_end = start;
    return source[start..line_end];
}

threadlocal var lineno_buf: [16]u8 = undefined;
fn formatLinenoText(lineno: u32) []const u8 {
    return std.fmt.bufPrint(&lineno_buf, "{d}", .{lineno}) catch "?";
}

/// CLI-FIX-E Step 3 (C-6): error CSS template to write to the output file when an error occurs in file output mode.
/// official Sass CLI compatible: CSS comment block (frame ASCII fallback `,/|/'`) + body::before content
// Embed frame in /// with Unicode escape (`\2577 ` `\2502 ` `\2575 ` `\a `).
///
/// If there is an error without input (such as an error before parse), only message and path are output without frame.
pub fn writeErrorCssTemplate(
    writer: *std.Io.Writer,
    err: anyerror,
    path: []const u8,
    source: ?[]const u8,
    line_starts: ?[]const u32,
    span_start: u32,
    span_end: u32,
    has_frame: bool,
) !void {
    const msg = errorToUserMessage(err);

    // CSS comment block: ASCII frame fallback.
    try writer.print("/* Error: {s}\n", .{msg});
    if (has_frame and source != null and line_starts != null) {
        const src = source.?;
        const ls = line_starts.?;
        const start_pos = offsetToLineCol(ls, src.len, span_start);
        const end_pos = offsetToLineCol(ls, src.len, span_end);
        const line_text = extractLine(src, ls, start_pos.line);
        const lineno = start_pos.line + 1;
        try writer.writeAll(" *   ,\n");
        try writer.print(" * {d} | {s}\n", .{ lineno, line_text });
        try writer.writeAll(" *   | ");
        var col: usize = 0;
        while (col < start_pos.col) : (col += 1) try writer.writeByte(' ');
        const caret_len: usize = if (start_pos.line == end_pos.line)
            @max(end_pos.col -| start_pos.col, 1)
        else
            @max(line_text.len -| start_pos.col, 1);
        var ci: usize = 0;
        while (ci < caret_len) : (ci += 1) try writer.writeByte('^');
        try writer.writeByte('\n');
        try writer.writeAll(" *   '\n");
        try writer.print(" *   {s} {d}:{d}  root stylesheet */\n\n", .{ path, lineno, start_pos.col + 1 });
    } else {
        try writer.print(" *   {s} */\n\n", .{path});
    }

    try writer.writeAll(
        \\body::before {
        \\  font-family: "Source Code Pro", "SF Mono", Monaco, Inconsolata, "Fira Mono",
        \\      "Droid Sans Mono", monospace, monospace;
        \\  white-space: pre;
        \\  display: block;
        \\  padding: 1em;
        \\  margin-bottom: 1em;
        \\  border-bottom: 2px solid black;
        \\  content: "
    );
    // CSS string content. Unicode escape for frame characters (such as `\2577 `) and newline as `\a `.
    try writeEscapedErrorContent(writer, err, path, source, line_starts, span_start, span_end, has_frame);
    try writer.writeAll("\";\n}\n");
}

fn writeEscapedErrorContent(
    writer: *std.Io.Writer,
    err: anyerror,
    path: []const u8,
    source: ?[]const u8,
    line_starts: ?[]const u32,
    span_start: u32,
    span_end: u32,
    has_frame: bool,
) !void {
    const msg = errorToUserMessage(err);
    try writer.print("Error: {s}", .{msg});
    if (has_frame and source != null and line_starts != null) {
        const src = source.?;
        const ls = line_starts.?;
        const start_pos = offsetToLineCol(ls, src.len, span_start);
        const end_pos = offsetToLineCol(ls, src.len, span_end);
        const line_text = extractLine(src, ls, start_pos.line);
        const lineno = start_pos.line + 1;
        try writer.writeAll("\\a   \\2577 ");
        try writer.print("\\a {d} \\2502  ", .{lineno});
        try writeCssEscapedString(writer, line_text);
        try writer.writeAll("\\a   \\2502  ");
        var col: usize = 0;
        while (col < start_pos.col) : (col += 1) try writer.writeByte(' ');
        const caret_len: usize = if (start_pos.line == end_pos.line)
            @max(end_pos.col -| start_pos.col, 1)
        else
            @max(line_text.len -| start_pos.col, 1);
        var ci: usize = 0;
        while (ci < caret_len) : (ci += 1) try writer.writeByte('^');
        try writer.writeAll("\\a   \\2575 ");
        try writer.print("\\a   {s} {d}:{d}  root stylesheet", .{ path, lineno, start_pos.col + 1 });
    } else {
        try writer.print("\\a   {s}", .{path});
    }
}

fn writeCssEscapedString(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            else => try writer.writeByte(c),
        }
    }
}

/// Embedding-API counterpart of `writeErrorCssTemplate`: wraps an already
/// rendered diagnostic (see `formatDiagnosticAlloc`) into the same error CSS
/// shape (diagnostic as a CSS comment plus a `body::before` rule that
/// displays it on the page). Only needs the rendered text, so it stays valid
/// after the per-entry compile arenas are torn down. Returns null when
/// allocation fails.
pub fn formatErrorCssFromDiagnosticAlloc(allocator: std.mem.Allocator, diagnostic: []const u8) ?[]u8 {
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    writeErrorCssFromDiagnostic(&aw.writer, diagnostic) catch return null;
    return aw.toOwnedSlice() catch null;
}

fn writeErrorCssFromDiagnostic(writer: *std.Io.Writer, diagnostic: []const u8) !void {
    const text = std.mem.trimEnd(u8, diagnostic, "\n");

    // The comment shows the report as `--no-unicode` writes it.
    try writer.writeAll("/* ");
    var comment_lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    var ascii_line: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer ascii_line.deinit();
    while (comment_lines.next()) |line| {
        if (!first) try writer.writeAll("\n * ");
        first = false;
        ascii_line.clearRetainingCapacity();
        try writeAsciiSnippetLine(&ascii_line.writer, line);
        try writeCommentSafe(writer, ascii_line.written());
    }
    try writer.writeAll(" */\n\n");

    try writer.writeAll(
        \\body::before {
        \\  font-family: "Source Code Pro", "SF Mono", Monaco, Inconsolata, "Fira Mono",
        \\      "Droid Sans Mono", monospace, monospace;
        \\  white-space: pre;
        \\  display: block;
        \\  padding: 1em;
        \\  margin-bottom: 1em;
        \\  border-bottom: 2px solid black;
        \\  content:
    );
    try writer.writeByte(' ');
    // A quoted string as Sass writes one in ASCII: in double quotes unless
    // only single quotes are free, each other character escaped.
    const quote: u8 = if (std.mem.indexOfScalar(u8, text, '"') != null and std.mem.indexOfScalar(u8, text, '\'') == null) '\'' else '"';
    try writer.writeByte(quote);
    const view = std.unicode.Utf8View.init(text) catch std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == quote or cp == '\\') {
            try writer.writeByte('\\');
            try writer.writeByte(@intCast(cp));
        } else if (cp < 0x20 or cp >= 0x7f) {
            try writer.print("\\{x} ", .{cp});
        } else {
            try writer.writeByte(@intCast(cp));
        }
    }
    try writer.writeByte(quote);
    try writer.writeAll(";\n}\n");
}

/// A line of a report with the box-drawing glyphs of its snippet written as
/// the ASCII ones `--no-unicode` uses; a source line keeps its text.
fn writeAsciiSnippetLine(w: *std.Io.Writer, line: []const u8) !void {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') i += 1;
    var digits = i;
    while (digits < line.len and std.ascii.isDigit(line[digits])) digits += 1;
    const numbered = digits > i and std.mem.startsWith(u8, line[digits..], " \u{2502}");
    if (!numbered and asciiGlyph(line[i..]) == null) return w.writeAll(line);
    // A numbered line's glyphs end where its source text starts.
    var mapping = true;
    var j: usize = 0;
    while (j < line.len) {
        if (mapping) {
            if (asciiGlyph(line[j..])) |g| {
                try w.writeAll(g.ascii);
                j += g.len;
                continue;
            }
            if (numbered and j > digits and line[j] != ' ') mapping = false;
        }
        try w.writeByte(line[j]);
        j += 1;
    }
}

const AsciiGlyph = struct { ascii: []const u8, len: usize };

fn asciiGlyph(s: []const u8) ?AsciiGlyph {
    const pairs = [_]struct { []const u8, []const u8 }{
        .{ "\u{2577}", "," }, .{ "\u{2575}", "'" }, .{ "\u{2502}", "|" }, .{ "\u{250C}", "," },
        .{ "\u{2514}", "'" }, .{ "\u{2500}", "-" }, .{ "\u{2501}", "=" },
    };
    for (pairs) |p| {
        if (std.mem.startsWith(u8, s, p[0])) return .{ .ascii = p[1], .len = p[0].len };
    }
    return null;
}

pub fn computeLineStarts(allocator: std.mem.Allocator, source: []const u8) ![]u32 {
    var nl_count: usize = 1;
    for (0..source.len) |i| {
        if (endsLineAt(source, i)) nl_count += 1;
    }
    var list: std.ArrayListUnmanaged(u32) = .empty;
    defer list.deinit(allocator);
    try list.ensureTotalCapacity(allocator, nl_count);
    list.appendAssumeCapacity(0);
    for (0..source.len) |i| {
        if (endsLineAt(source, i)) {
            list.appendAssumeCapacity(@intCast(i + 1));
        }
    }
    return try list.toOwnedSlice(allocator);
}

/// `*/` inside a diagnostic line (e.g. quoted source text) would terminate
/// the wrapping comment early; Sass writes its slash as U+2215.
fn writeCommentSafe(writer: *std.Io.Writer, line: []const u8) !void {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '*' and i + 1 < line.len and line[i + 1] == '/') {
            try writer.writeAll("*\u{2215}");
            i += 1;
        } else {
            try writer.writeByte(line[i]);
        }
    }
}

test "formatErrorCssFromDiagnosticAlloc wraps diagnostic as comment and body::before" {
    const alloc = std.testing.allocator;
    const css = formatErrorCssFromDiagnosticAlloc(alloc, "Error: \"boom\" */\n  a.scss 1:1  root stylesheet\n").?;
    defer alloc.free(css);
    try std.testing.expect(std.mem.indexOf(u8, css, "/* Error: \"boom\" *\u{2215}\n *   a.scss 1:1  root stylesheet */\n\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, "body::before {") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, "content: 'Error: \"boom\" */\\a   a.scss 1:1  root stylesheet';\n}\n") != null);
}

test "columns are counted in UTF-16 code units" {
    try std.testing.expectEqual(@as(usize, 3), utf16Width("a\u{e9}b"));
    try std.testing.expectEqual(@as(usize, 2), utf16Width("\u{1F600}"));
    try std.testing.expectEqual(@as(usize, 1), utf16Width("\u{65E5}"));
    // A byte column past the line keeps its distance past the end.
    try std.testing.expectEqual(@as(usize, 4), displayCol("\u{1F600}", 6));
}

test "error CSS shows the report in ASCII and escapes its content" {
    const alloc = std.testing.allocator;
    const report = "Error: x\n  \u{2577}\n1 \u{2502} a {b: \"\u{e9}\u{2502}\"}\n  \u{2502}    \u{2501}\u{2501} original\n  \u{2575}\n  a.scss 1:1  root stylesheet\n";
    const css = formatErrorCssFromDiagnosticAlloc(alloc, report).?;
    defer alloc.free(css);
    try std.testing.expect(std.mem.indexOf(u8, css, "/* Error: x\n *   ,\n * 1 | a {b: \"\u{e9}\u{2502}\"}\n *   |    == original\n *   '\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, "content: 'Error: x\\a   \\2577 \\a 1 \\2502  a {b: \"\\e9 \\2502 \"}\\a   \\2502     \\2501 \\2501  original\\a   \\2575 \\a   a.scss 1:1  root stylesheet';") != null);
}

test "errorToUserMessage covers main resolver errors" {
    try std.testing.expectEqualStrings("Undefined variable.", errorToUserMessage(error.UnknownVar));
    try std.testing.expectEqualStrings("Undefined mixin.", errorToUserMessage(error.UnknownMixin));
    try std.testing.expectEqualStrings("Undefined function.", errorToUserMessage(error.UnknownFunctionInBuiltinNs));
    try std.testing.expectEqualStrings("Invalid CSS syntax.", errorToUserMessage(error.SyntaxError));
    try std.testing.expectEqualStrings("Compilation failed.", errorToUserMessage(error.SassError));
}

test "errorToUserMessage falls back to generic" {
    try std.testing.expectEqualStrings("An error occurred.", errorToUserMessage(error.SkipZigTest));
}

test "errorToUserMessage maps file IO errors" {
    try std.testing.expectEqualStrings("Cannot open file.", errorToUserMessage(error.FileNotFound));
    try std.testing.expectEqualStrings("Cannot open file.", errorToUserMessage(error.AccessDenied));
    try std.testing.expectEqualStrings("Cannot open file.", errorToUserMessage(error.IsDir));
    try std.testing.expectEqualStrings("Cannot open file.", errorToUserMessage(error.BadPathName));
}

test "snippet: a span over several lines is drawn from its start to its end" {
    var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer aw.deinit();
    try writeSnippet(&aw.writer, .{ .unicode = false, .ansi = false }, 2, 5, 3, 5, &.{ "  b: 1px +", "  1em;" });
    try std.testing.expectEqualStrings(
        \\  ,
        \\2 |     b: 1px +
        \\  | ,------^
        \\3 | |   1em;
        \\  | '-----^
        \\  '
        \\
    , aw.written());
}

test "snippet: the gutter is as wide as the line number, and color marks the span" {
    var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer aw.deinit();
    try writeSnippet(&aw.writer, .{ .unicode = true, .ansi = true }, 12, 8, 12, 8, &.{"a {b: c(}"});
    try std.testing.expectEqualStrings(
        "\x1b[34m   \u{2577}\x1b[0m\n" ++
            "\x1b[34m12 \u{2502}\x1b[0m a {b: c(\x1b[31m\x1b[0m}\n" ++
            "\x1b[34m   \u{2502}\x1b[0m \x1b[31m        ^\x1b[0m\n" ++
            "\x1b[34m   \u{2575}\x1b[0m\n",
        aw.written(),
    );
}

test "a carriage return not before a line feed ends a line" {
    // Verified with the official CLI.
    const src = "a {\rb: $u}\r\nc\n";
    try std.testing.expectEqual(@as(usize, 4), lineStartBefore(src, 7));
    try std.testing.expectEqual(@as(u32, 2), lineNumberAt(src, 4));
    try std.testing.expectEqualStrings("b: $u}\r", src[4..lineTextEnd(src, 4)]);
    try std.testing.expectEqualStrings("a {\r", src[0..lineTextEnd(src, 0)]);
    try std.testing.expectEqual(@as(u32, 3), lineNumberAt(src, 12));
}
