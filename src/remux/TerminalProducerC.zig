//! Generic libghostty C boundary for producing terminal state without a PTY.
//!
//! A producer owns one shared terminal and one persistent VT stream. It is a
//! writer/lifetime boundary only: rendering and transport remain host concerns.

const std = @import("std");
const global = @import("../global.zig");
const SharedTerminal = @import("Shared.zig");
const stream_terminal = @import("../terminal/stream_terminal.zig");
const TerminalStream = stream_terminal.Stream;
const Handler = stream_terminal.Handler;
const size_report = @import("../terminal/size_report.zig");
const Terminal = @import("../terminal/Terminal.zig");
const clipboard = @import("../terminal/clipboard.zig");
const kitty_clipboard = @import("../terminal/kitty/clipboard.zig");
const build_options = @import("terminal_options");

pub const Result = enum(c_int) {
    ok,
    invalid_input,
    out_of_memory,
    semantic_failure,
};

pub const Config = extern struct {
    columns: u16 = 80,
    rows: u16 = 24,
    max_scrollback: usize = 10_000,
    /// Whether the terminal takes kitty graphics. Off, it keeps no images and
    /// answers no image query, as a terminal without the protocol does.
    kitty_graphics: bool = true,
    /// Called with the bytes the terminal writes back to the program by
    /// itself: answers to the queries the program sends it, mode 2048 size
    /// reports and, with kitty graphics on, image replies. Without it the
    /// terminal answers nothing.
    write: ?WriteFn = null,
    userdata: ?*anyopaque = null,
    /// Called with each write a program makes to a clipboard. Without it the
    /// terminal takes none: OSC 52 and OSC 1337 Copy writes are dropped and a
    /// kitty clipboard protocol (OSC 5522) write is refused.
    clipboard_write: ?ClipboardWriteFn = null,
    /// The most decoded bytes one kitty clipboard protocol write may gather;
    /// more fails it (EFBIG) before it reaches clipboard_write. OSC 52 writes
    /// are bounded by the length of an escape sequence instead.
    clipboard_write_max_bytes: usize = kitty_clipboard.max_write_size,
};

/// Runs during a feed, resize or resize and feed, under the terminal's lock.
/// The bytes are borrowed for the call.
pub const WriteFn = *const fn (?*anyopaque, [*]const u8, usize) callconv(.c) void;

/// One form of what a program writes to a clipboard: its MIME type and its
/// data, neither NUL-terminated.
pub const ClipboardContent = extern struct {
    mime: [*]const u8,
    mime_len: usize,
    data: [*]const u8,
    data_len: usize,
};

/// Receives a program's write to a clipboard: the clipboard it names and the
/// forms it sent, borrowed for the call. OSC 52 and OSC 1337 Copy send one,
/// text/plain; a kitty clipboard protocol write sends one per MIME type; none
/// clears the clipboard. Returns whether the host took the write, which a
/// kitty clipboard protocol program is told through the write callback. It
/// runs during a feed, under the terminal's lock.
pub const ClipboardWriteFn = *const fn (
    ?*anyopaque,
    clipboard.Location,
    [*]const ClipboardContent,
    usize,
) callconv(.c) bool;

pub const Producer = struct {
    alloc: std.mem.Allocator,
    terminal: *SharedTerminal,
    stream: TerminalStream,

    /// Set once the terminal may no longer reflect the fed sequence: the
    /// stream reported a semantic failure or a resize failed partway. A
    /// poisoned producer rejects further feeds and resizes; its terminal
    /// stays valid for display until the host replaces the producer.
    poisoned: bool = false,

    write: ?WriteFn,
    userdata: ?*anyopaque,
    clipboard_write: ?ClipboardWriteFn,

    /// The host's last resize. Size reports state it, whatever column count
    /// the program switched the grid to, and a resize that repeats it tells
    /// the program nothing new. Unknown until the first resize: the
    /// configuration carries no pixel geometry.
    host_size: ?HostSize = null,

    const HostSize = struct { columns: u16, rows: u16, cell_width: u32, cell_height: u32 };

    fn init(
        alloc: std.mem.Allocator,
        config: Config,
    ) std.mem.Allocator.Error!*Producer {
        const self = try alloc.create(Producer);
        errdefer alloc.destroy(self);

        const terminal = try SharedTerminal.init(global.io(), alloc, .{
            .cols = config.columns,
            .rows = config.rows,
            .max_scrollback_bytes = config.max_scrollback,
        });
        errdefer terminal.release();

        self.* = .{
            .alloc = alloc,
            .terminal = terminal,
            .stream = terminal.terminal.vtStream(),
            .write = config.write,
            .userdata = config.userdata,
            .clipboard_write = config.clipboard_write,
        };
        // Off, an image command is dropped as its bytes arrive: none of it is
        // buffered, decoded or answered.
        if (!config.kitty_graphics) self.stream.handler.apc_handler.enable(.kitty, false);
        // Without a host to write to, the stream stays read-only.
        if (config.write != null) {
            self.stream.handler.effects.write_pty = &writeTrampoline;
            self.stream.handler.effects.size = &sizeTrampoline;
        }
        // No clipboard_read effect: a program never reads the host's clipboard.
        if (config.clipboard_write != null) {
            self.stream.handler.effects.clipboard_write = &clipboardWriteTrampoline;
            self.stream.handler.kitty_clipboard_write_max_bytes = config.clipboard_write_max_bytes;
        }
        return self;
    }

    fn fromHandler(handler: *Handler) *Producer {
        const stream: *TerminalStream = @fieldParentPtr("handler", handler);
        return @alignCast(@fieldParentPtr("stream", stream));
    }

    fn writeTrampoline(handler: *Handler, data: []const u8) void {
        const self = fromHandler(handler);
        const func = self.write orelse return;
        // Once the stream has failed to apply input, the terminal may not
        // reflect what the program wrote, so neither may its answers.
        if (handler.semantic_failure or data.len == 0) return;
        func(self.userdata, data.ptr, data.len);
    }

    fn clipboardWriteTrampoline(handler: *Handler, write: clipboard.Write) void {
        const self = fromHandler(handler);
        const func = self.clipboard_write orelse return write.reply(.unsupported);
        // As for answers: the terminal may not reflect what the program wrote.
        if (handler.semantic_failure) return write.reply(.denied);
        // A write holds at most one form per MIME type and alias.
        var forms: [kitty_clipboard.max_write_mimes + kitty_clipboard.max_write_aliases]ClipboardContent = undefined;
        if (write.contents.len > forms.len) return write.reply(.io_error);
        for (forms[0..write.contents.len], write.contents) |*form, content| {
            form.* = .{
                .mime = content.mime.ptr,
                .mime_len = content.mime.len,
                .data = content.data.ptr,
                .data_len = content.data.len,
            };
        }
        if (func(self.userdata, write.location, &forms, write.contents.len)) {
            write.reply(.{ .success = .{} });
        } else {
            write.reply(.denied);
        }
    }

    fn sizeTrampoline(handler: *Handler) ?size_report.Size {
        const self = fromHandler(handler);
        const host = self.host_size orelse return null;
        return .{
            .rows = host.rows,
            .columns = host.columns,
            .cell_width = host.cell_width,
            .cell_height = host.cell_height,
        };
    }

    fn deinit(self: *Producer) void {
        const alloc = self.alloc;
        self.stream.deinit();
        self.terminal.release();
        alloc.destroy(self);
    }

    fn feed(self: *Producer, bytes: []const u8) Result {
        self.terminal.mutex.lockUncancelable(self.terminal.terminal.io());
        defer self.terminal.mutex.unlock(self.terminal.terminal.io());
        return self.feedLocked(bytes);
    }

    fn resize(
        self: *Producer,
        columns: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
    ) Result {
        self.terminal.mutex.lockUncancelable(self.terminal.terminal.io());
        defer self.terminal.mutex.unlock(self.terminal.terminal.io());
        return self.resizeLocked(columns, rows, cell_width_px, cell_height_px);
    }

    /// Resizes and feeds under one hold of the terminal lock, so a renderer
    /// never observes the resized terminal before the bytes written for the
    /// new size.
    fn resizeAndFeed(
        self: *Producer,
        columns: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
        bytes: []const u8,
    ) Result {
        self.terminal.mutex.lockUncancelable(self.terminal.terminal.io());
        defer self.terminal.mutex.unlock(self.terminal.terminal.io());
        const resized = self.resizeLocked(columns, rows, cell_width_px, cell_height_px);
        if (resized != .ok) return resized;
        return self.feedLocked(bytes);
    }

    fn feedLocked(self: *Producer, bytes: []const u8) Result {
        if (self.poisoned) return .semantic_failure;
        self.stream.nextSlice(bytes);
        if (self.stream.handler.semantic_failure) {
            self.poisoned = true;
            return .semantic_failure;
        }
        return .ok;
    }

    fn resizeLocked(
        self: *Producer,
        columns: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
    ) Result {
        if (self.poisoned) return .semantic_failure;
        const terminal = &self.terminal.terminal;
        const size: Terminal.Resize = .{
            .cols = columns,
            .rows = rows,
            .cell_size_px = .{ .width = cell_width_px, .height = cell_height_px },
        };
        // A change goes through the stream's handler, which writes the mode 2048
        // report. The host's last size again tells the program nothing new; the
        // grid may still differ from it, since a program can switch its own
        // column count.
        const host: HostSize = .{
            .columns = columns,
            .rows = rows,
            .cell_width = cell_width_px,
            .cell_height = cell_height_px,
        };
        const unchanged = if (self.host_size) |last| std.meta.eql(last, host) else false;
        (if (unchanged)
            terminal.resize(terminal.gpa(), size)
        else
            self.stream.handler.resize(size)) catch |err| switch (err) {
            // Rejected before any terminal state changes.
            error.InvalidValue => return .invalid_input,
            // The grid may not match the requested size, so later input
            // written for that size can't be applied safely.
            error.OutOfMemory => {
                self.poisoned = true;
                return .semantic_failure;
            },
        };
        self.host_size = host;
        return .ok;
    }
};

pub export fn ghostty_terminal_producer_config_new() Config {
    return .{};
}

pub export fn ghostty_terminal_producer_new(
    config_ptr: ?*const Config,
    out_ptr: ?*?*Producer,
) Result {
    const out = out_ptr orelse return .invalid_input;
    out.* = null;
    const config = config_ptr orelse return .invalid_input;
    if (config.columns == 0 or config.rows == 0) return .invalid_input;

    out.* = Producer.init(global.alloc(), config.*) catch return .out_of_memory;
    return .ok;
}

pub export fn ghostty_terminal_producer_retain_terminal(
    producer: ?*Producer,
    out_ptr: ?*?*SharedTerminal,
) Result {
    const out = out_ptr orelse return .invalid_input;
    out.* = null;
    const value = producer orelse return .invalid_input;
    out.* = value.terminal.retain();
    return .ok;
}

pub export fn ghostty_terminal_producer_feed(
    producer: ?*Producer,
    data_ptr: ?[*]const u8,
    len: usize,
) Result {
    const value = producer orelse return .invalid_input;
    const bytes: []const u8 = if (len == 0)
        &.{}
    else
        (data_ptr orelse return .invalid_input)[0..len];
    return value.feed(bytes);
}

pub export fn ghostty_terminal_producer_resize(
    producer: ?*Producer,
    columns: u16,
    rows: u16,
    cell_width_px: u32,
    cell_height_px: u32,
) Result {
    const value = producer orelse return .invalid_input;
    if (columns == 0 or rows == 0 or cell_width_px == 0 or cell_height_px == 0) {
        return .invalid_input;
    }
    return value.resize(columns, rows, cell_width_px, cell_height_px);
}

pub export fn ghostty_terminal_producer_resize_and_feed(
    producer: ?*Producer,
    columns: u16,
    rows: u16,
    cell_width_px: u32,
    cell_height_px: u32,
    data_ptr: ?[*]const u8,
    len: usize,
) Result {
    const value = producer orelse return .invalid_input;
    if (columns == 0 or rows == 0 or cell_width_px == 0 or cell_height_px == 0) {
        return .invalid_input;
    }
    const bytes: []const u8 = if (len == 0)
        &.{}
    else
        (data_ptr orelse return .invalid_input)[0..len];
    return value.resizeAndFeed(columns, rows, cell_width_px, cell_height_px, bytes);
}

pub export fn ghostty_terminal_producer_free(producer: ?*Producer) void {
    if (producer) |value| value.deinit();
}

pub export fn ghostty_terminal_release(terminal: ?*SharedTerminal) void {
    if (terminal) |value| value.release();
}

fn expectStructLayout(comptime Zig: type, comptime C: type) !void {
    try std.testing.expectEqual(@sizeOf(Zig), @sizeOf(C));
    try std.testing.expectEqual(@alignOf(Zig), @alignOf(C));
    inline for (std.meta.fields(Zig)) |field| {
        try std.testing.expectEqual(
            @offsetOf(Zig, field.name),
            @offsetOf(C, field.name),
        );
    }
}

test "terminal producer C ABI matches ghostty header" {
    const testing = std.testing;
    const c = @import("ghostty.h");

    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_config_new"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_new"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_retain_terminal"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_feed"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_resize"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_resize_and_feed"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_free"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_release"));
    try testing.expectEqual(
        @sizeOf(c_int),
        @sizeOf(c.ghostty_terminal_producer_result_e),
    );
    try testing.expectEqual(
        @as(c_int, @intFromEnum(Result.ok)),
        @as(c_int, c.GHOSTTY_TERMINAL_PRODUCER_RESULT_OK),
    );
    try testing.expectEqual(
        @as(c_int, @intFromEnum(Result.invalid_input)),
        @as(c_int, c.GHOSTTY_TERMINAL_PRODUCER_RESULT_INVALID_INPUT),
    );
    try testing.expectEqual(
        @as(c_int, @intFromEnum(Result.out_of_memory)),
        @as(c_int, c.GHOSTTY_TERMINAL_PRODUCER_RESULT_OUT_OF_MEMORY),
    );
    try testing.expectEqual(
        @as(c_int, @intFromEnum(Result.semantic_failure)),
        @as(c_int, c.GHOSTTY_TERMINAL_PRODUCER_RESULT_SEMANTIC_FAILURE),
    );
    try expectStructLayout(Config, c.ghostty_terminal_producer_config_s);
    try expectStructLayout(ClipboardContent, c.ghostty_terminal_producer_clipboard_content_s);
    // The callback is handed the stream's location as the header's enum.
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(c.ghostty_clipboard_e));
    inline for (.{
        .{ clipboard.Location.standard, c.GHOSTTY_CLIPBOARD_STANDARD },
        .{ clipboard.Location.selection, c.GHOSTTY_CLIPBOARD_SELECTION },
        .{ clipboard.Location.primary, c.GHOSTTY_CLIPBOARD_PRIMARY },
    }) |pair| {
        try testing.expectEqual(@as(c_int, @intFromEnum(pair[0])), @as(c_int, pair[1]));
    }
}

test "terminal producer C defaults and validation" {
    const testing = std.testing;

    const defaults = ghostty_terminal_producer_config_new();
    try testing.expectEqual(@as(u16, 80), defaults.columns);
    try testing.expectEqual(@as(u16, 24), defaults.rows);
    try testing.expectEqual(@as(usize, 10_000), defaults.max_scrollback);
    try testing.expect(defaults.clipboard_write == null);
    try testing.expectEqual(@as(usize, 64 * 1024 * 1024), defaults.clipboard_write_max_bytes);

    var out: ?*Producer = undefined;
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_new(null, &out),
    );
    try testing.expect(out == null);
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_new(&defaults, null),
    );

    var invalid = defaults;
    invalid.columns = 0;
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_new(&invalid, &out),
    );
    try testing.expect(out == null);
    invalid.columns = defaults.columns;
    invalid.rows = 0;
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_new(&invalid, &out),
    );
    try testing.expect(out == null);

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_new(&defaults, &out));
    const producer = out.?;
    defer ghostty_terminal_producer_free(producer);

    var retained: ?*SharedTerminal = undefined;
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_retain_terminal(null, &retained),
    );
    try testing.expect(retained == null);
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_retain_terminal(producer, null),
    );
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_feed(null, null, 0),
    );
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_feed(producer, null, 1),
    );
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_feed(producer, null, 0),
    );
    ghostty_terminal_producer_free(null);
    ghostty_terminal_release(null);
}

test "terminal producer records the modifyOtherKeys level" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 10, .rows = 2 });
    defer producer.deinit();
    const flags = &producer.terminal.terminal.flags;

    try testing.expectEqual(Result.ok, producer.feed("\x1b[>4;1m"));
    try testing.expect(flags.modify_other_keys_1 and !flags.modify_other_keys_2);
    try testing.expectEqual(Result.ok, producer.feed("\x1b[>4;2m"));
    try testing.expect(!flags.modify_other_keys_1 and flags.modify_other_keys_2);
    // Each way a program turns it off, and both resets.
    for ([_][]const u8{ "\x1b[>4m", "\x1b[>4;0m", "\x1b[>4;m", "\x1b[>m", "\x1b[>4n", "\x1b[!p", "\x1bc" }) |off| {
        try testing.expectEqual(Result.ok, producer.feed("\x1b[>4;1m"));
        try testing.expect(flags.modify_other_keys_1);
        try testing.expectEqual(Result.ok, producer.feed(off));
        try testing.expect(!flags.modify_other_keys_1 and !flags.modify_other_keys_2);
    }
}

test "terminal producer modifyOtherKeys level survives a snapshot" {
    const testing = std.testing;
    const snapshot = @import("../terminal/snapshot/main.zig");
    for ([_]struct { feed: []const u8, level_1: bool, level_2: bool }{
        .{ .feed = "", .level_1 = false, .level_2 = false },
        .{ .feed = "\x1b[>4;1m", .level_1 = true, .level_2 = false },
        .{ .feed = "\x1b[>4;2m", .level_1 = false, .level_2 = true },
    }) |c| {
        const producer = try Producer.init(testing.allocator, .{ .columns = 10, .rows = 2 });
        defer producer.deinit();
        try testing.expectEqual(Result.ok, producer.feed(c.feed));

        var destination: std.Io.Writer.Allocating = .init(testing.allocator);
        defer destination.deinit();
        var stream: snapshot.record.Writer = .init(testing.allocator, &destination.writer);
        defer stream.deinit();
        try snapshot.terminal.encode(&producer.terminal.terminal, &stream);

        var source: std.Io.Reader = .fixed(destination.written());
        var restored = try snapshot.terminal.decode(&source, testing.io, testing.allocator);
        defer restored.deinit(testing.allocator);
        try testing.expectEqual(c.level_1, restored.flags.modify_other_keys_1);
        try testing.expectEqual(c.level_2, restored.flags.modify_other_keys_2);
    }
}

test "terminal producer preserves parser state across feeds" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{
        .columns = 8,
        .rows = 3,
    });
    defer producer.deinit();

    try std.testing.expectEqual(Result.ok, producer.feed("\x1b[2;"));
    try testing.expectEqual(@as(usize, 0), producer.terminal.terminal.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), producer.terminal.terminal.screens.active.cursor.y);

    try std.testing.expectEqual(Result.ok, producer.feed("3HX"));
    try testing.expectEqual(@as(usize, 3), producer.terminal.terminal.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 1), producer.terminal.terminal.screens.active.cursor.y);
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("\n  X", contents);
}

test "terminal producer feed preserves embedded NUL and explicit length" {
    const testing = std.testing;
    const config: Config = .{
        .columns = 8,
        .rows = 2,
    };
    var producer: ?*Producer = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_new(&config, &producer),
    );
    defer ghostty_terminal_producer_free(producer);

    const bytes = "a\x00bignored";
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_feed(producer, bytes.ptr, 3),
    );
    const contents = try producer.?.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("ab", contents);
}

test "terminal producer config controls size and scrollback" {
    const testing = std.testing;

    const without_scrollback = try Producer.init(testing.allocator, .{
        .columns = 7,
        .rows = 2,
        .max_scrollback = 0,
    });
    defer without_scrollback.deinit();
    try testing.expectEqual(@as(u16, 7), without_scrollback.terminal.terminal.cols);
    try testing.expectEqual(@as(u16, 2), without_scrollback.terminal.terminal.rows);
    try testing.expect(without_scrollback.terminal.terminal.screens.active.no_scrollback);
    try std.testing.expectEqual(Result.ok, without_scrollback.feed("one\r\ntwo\r\nthree"));
    try testing.expectEqual(
        @as(usize, 2),
        without_scrollback.terminal.terminal.screens.active.pages.scrollbar().total,
    );

    const with_scrollback = try Producer.init(testing.allocator, .{
        .columns = 7,
        .rows = 2,
        .max_scrollback = 64 * 1024,
    });
    defer with_scrollback.deinit();
    try testing.expect(!with_scrollback.terminal.terminal.screens.active.no_scrollback);
    try std.testing.expectEqual(Result.ok, with_scrollback.feed("one\r\ntwo\r\nthree"));
    try testing.expect(
        with_scrollback.terminal.terminal.screens.active.pages.scrollbar().total > 2,
    );
}

test "terminal producer and retained terminal have independent lifetimes" {
    const testing = std.testing;

    const producer_first = try Producer.init(testing.allocator, .{});
    var retained_after: ?*SharedTerminal = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_retain_terminal(producer_first, &retained_after),
    );
    try std.testing.expectEqual(Result.ok, producer_first.feed("producer first"));
    ghostty_terminal_producer_free(producer_first);
    {
        defer ghostty_terminal_release(retained_after);
        retained_after.?.mutex.lockUncancelable(testing.io);
        defer retained_after.?.mutex.unlock(testing.io);
        const contents = try retained_after.?.terminal.plainString(testing.allocator);
        defer testing.allocator.free(contents);
        try testing.expectEqualStrings("producer first", contents);
    }

    const producer_last = try Producer.init(testing.allocator, .{});
    var retained_before: ?*SharedTerminal = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_retain_terminal(producer_last, &retained_before),
    );
    ghostty_terminal_release(retained_before);
    try std.testing.expectEqual(Result.ok, producer_last.feed("producer last"));
    const contents = try producer_last.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("producer last", contents);
    ghostty_terminal_producer_free(producer_last);
}

test "terminal producer partial initialization is allocation safe" {
    const testing = std.testing;
    var observed_success = false;

    for (0..256) |fail_index| {
        var failing = testing.FailingAllocator.init(
            testing.allocator,
            .{ .fail_index = fail_index },
        );
        const producer = Producer.init(failing.allocator(), .{}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        producer.deinit();
        observed_success = true;
        break;
    }

    try testing.expect(observed_success);
}

test "terminal producer resize keeps ownership, parser state and pixel geometry" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    var retained: ?*SharedTerminal = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_retain_terminal(producer, &retained),
    );
    defer ghostty_terminal_release(retained);

    // A sequence split across a resize still completes on the same parser.
    try testing.expectEqual(Result.ok, producer.feed("\x1b[2;"));
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_resize(producer, 12, 4, 9, 18),
    );
    try testing.expect(retained.? == producer.terminal);
    try testing.expectEqual(Result.ok, producer.feed("3HX"));

    const terminal = &retained.?.terminal;
    try testing.expectEqual(@as(u16, 12), terminal.cols);
    try testing.expectEqual(@as(u16, 4), terminal.rows);
    try testing.expectEqual(@as(u32, 108), terminal.width_px);
    try testing.expectEqual(@as(u32, 72), terminal.height_px);
    const contents = try terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("\n  X", contents);

    // A same-size resize still applies new cell pixel geometry.
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_resize(producer, 12, 4, 10, 20),
    );
    try testing.expectEqual(@as(u32, 120), terminal.width_px);
    try testing.expectEqual(@as(u32, 80), terminal.height_px);
}

test "terminal producer resize validates input without poisoning" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3 });
    defer producer.deinit();

    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_resize(null, 8, 3, 9, 18),
    );
    for ([_][4]u32{
        .{ 0, 3, 9, 18 },
        .{ 8, 0, 9, 18 },
        .{ 8, 3, 0, 18 },
        .{ 8, 3, 9, 0 },
    }) |args| {
        try testing.expectEqual(
            Result.invalid_input,
            ghostty_terminal_producer_resize(
                producer,
                @intCast(args[0]),
                @intCast(args[1]),
                args[2],
                args[3],
            ),
        );
    }
    try testing.expectEqual(@as(u16, 8), producer.terminal.terminal.cols);
    try testing.expectEqual(@as(u16, 3), producer.terminal.terminal.rows);
    try testing.expectEqual(Result.ok, producer.feed("still live"));
}

test "terminal producer failed resize rejects later mutations" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const producer = try Producer.init(failing.allocator(), .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    try testing.expectEqual(Result.ok, producer.feed("before"));

    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize(producer, 1000, 1000, 9, 18),
    );
    failing.fail_index = std.math.maxInt(usize);

    try testing.expectEqual(Result.semantic_failure, producer.feed("after"));
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize(producer, 8, 3, 9, 18),
    );

    // The terminal stays readable for display; it just doesn't advance.
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("before", contents);
}

test "terminal producer reports a stream semantic failure and stays poisoned" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const producer = try Producer.init(failing.allocator(), .{ .columns = 10, .rows = 2 });
    defer producer.deinit();

    // Setting the title is a terminal-owned update; force its allocation
    // to fail, as upstream's stream_terminal test does.
    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(
        Result.semantic_failure,
        producer.feed("\x1B]2;unavailable\x1B\\"),
    );
    failing.fail_index = std.math.maxInt(usize);

    try testing.expectEqual(Result.semantic_failure, producer.feed("ignored"));
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize(producer, 10, 2, 9, 18),
    );
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("", contents);
}

test "terminal producer resize and feed applies content written for the new size" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    var retained: ?*SharedTerminal = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_retain_terminal(producer, &retained),
    );
    defer ghostty_terminal_release(retained);

    // A sequence split before the call completes on the same parser.
    try testing.expectEqual(Result.ok, producer.feed("\x1b[3;"));
    const repaint = "5Hnew";
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_resize_and_feed(producer, 12, 4, 9, 18, repaint.ptr, repaint.len),
    );

    const terminal = &retained.?.terminal;
    try testing.expectEqual(@as(u16, 12), terminal.cols);
    try testing.expectEqual(@as(u16, 4), terminal.rows);
    try testing.expectEqual(@as(u32, 108), terminal.width_px);
    try testing.expectEqual(@as(u32, 72), terminal.height_px);
    const contents = try terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("\n\n    new", contents);

    // Empty data resizes only.
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_resize_and_feed(producer, 12, 4, 10, 20, null, 0),
    );
    try testing.expectEqual(@as(u32, 120), terminal.width_px);
}

test "terminal producer resize and feed validates input without changing the terminal" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    try testing.expectEqual(Result.ok, producer.feed("before"));

    const data = "after";
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_resize_and_feed(null, 8, 3, 9, 18, data.ptr, data.len),
    );
    for ([_][4]u32{
        .{ 0, 3, 9, 18 },
        .{ 8, 0, 9, 18 },
        .{ 8, 3, 0, 18 },
        .{ 8, 3, 9, 0 },
    }) |args| {
        try testing.expectEqual(
            Result.invalid_input,
            ghostty_terminal_producer_resize_and_feed(
                producer,
                @intCast(args[0]),
                @intCast(args[1]),
                args[2],
                args[3],
                data.ptr,
                data.len,
            ),
        );
    }
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_resize_and_feed(producer, 12, 4, 9, 18, null, 1),
    );

    try testing.expectEqual(@as(u16, 8), producer.terminal.terminal.cols);
    try testing.expectEqual(@as(u16, 3), producer.terminal.terminal.rows);
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("before", contents);
    try testing.expectEqual(Result.ok, producer.feed(" still live"));
}

test "terminal producer resize and feed feeds nothing when the resize fails" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const producer = try Producer.init(failing.allocator(), .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    try testing.expectEqual(Result.ok, producer.feed("before"));

    const data = "\x1b[H\x1b[2Jafter";
    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize_and_feed(producer, 1000, 1000, 9, 18, data.ptr, data.len),
    );
    failing.fail_index = std.math.maxInt(usize);

    try testing.expectEqual(Result.semantic_failure, producer.feed("ignored"));
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize_and_feed(producer, 8, 3, 9, 18, data.ptr, data.len),
    );
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("before", contents);
}

test "terminal producer resize and feed poisons on a feed failure after the resize" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const producer = try Producer.init(failing.allocator(), .{ .columns = 10, .rows = 2 });
    defer producer.deinit();

    // A same-size resize allocates nothing, so the forced failure lands on the
    // title update in the feed, as in the plain feed test above.
    const data = "\x1B]2;unavailable\x1B\\";
    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize_and_feed(producer, 10, 2, 11, 22, data.ptr, data.len),
    );
    failing.fail_index = std.math.maxInt(usize);

    // The resize applied before the feed failed.
    try testing.expectEqual(@as(u32, 110), producer.terminal.terminal.width_px);
    try testing.expectEqual(Result.semantic_failure, producer.feed("ignored"));
}

test "terminal producer resize and feed is never observed between its steps" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{
        .columns = 10,
        .rows = 3,
        .max_scrollback = 0,
    });
    defer producer.deinit();
    try testing.expectEqual(Result.ok, producer.feed("ten"));

    // Plays the renderer: takes the terminal lock and checks that the content
    // on screen is the content written for the size on screen.
    const Observer = struct {
        shared: *SharedTerminal,
        stop: std.atomic.Value(bool) = .init(false),
        observed: std.atomic.Value(usize) = .init(0),
        mismatches: std.atomic.Value(usize) = .init(0),

        fn run(self: *@This()) void {
            const io = self.shared.terminal.io();
            while (!self.stop.load(.acquire)) {
                self.shared.mutex.lockUncancelable(io);
                defer self.shared.mutex.unlock(io);
                const contents = self.shared.terminal.plainString(std.testing.allocator) catch continue;
                defer std.testing.allocator.free(contents);
                const expected: []const u8 = if (self.shared.terminal.cols == 10) "ten" else "twelve";
                if (!std.mem.eql(u8, contents, expected)) _ = self.mismatches.fetchAdd(1, .monotonic);
                _ = self.observed.fetchAdd(1, .monotonic);
            }
        }
    };
    var observer: Observer = .{ .shared = producer.terminal };
    const thread = try std.Thread.spawn(.{}, Observer.run, .{&observer});
    // A failed assertion must not free the producer under the running observer.
    errdefer {
        observer.stop.store(true, .release);
        thread.join();
    }
    while (observer.observed.load(.monotonic) == 0) {}

    const twelve = "\x1b[H\x1b[2Jtwelve";
    const ten = "\x1b[H\x1b[2Jten";
    for (0..2_000) |_| {
        try testing.expectEqual(
            Result.ok,
            ghostty_terminal_producer_resize_and_feed(producer, 12, 3, 9, 18, twelve.ptr, twelve.len),
        );
        try testing.expectEqual(
            Result.ok,
            ghostty_terminal_producer_resize_and_feed(producer, 10, 3, 9, 18, ten.ptr, ten.len),
        );
    }
    observer.stop.store(true, .release);
    thread.join();

    try testing.expect(observer.observed.load(.monotonic) > 0);
    try testing.expectEqual(@as(usize, 0), observer.mismatches.load(.monotonic));
}

const ReplyRecorder = struct {
    bytes: std.ArrayList(u8) = .empty,
    calls: usize = 0,

    fn write(userdata: ?*anyopaque, data: [*]const u8, len: usize) callconv(.c) void {
        const self: *ReplyRecorder = @ptrCast(@alignCast(userdata.?));
        self.calls += 1;
        self.bytes.appendSlice(std.testing.allocator, data[0..len]) catch @panic("out of memory");
    }

    fn config(self: *ReplyRecorder) Config {
        return .{ .columns = 80, .rows = 24, .write = &write, .userdata = self };
    }

    fn clear(self: *ReplyRecorder) void {
        self.bytes.clearRetainingCapacity();
        self.calls = 0;
    }

    fn deinit(self: *ReplyRecorder) void {
        self.bytes.deinit(std.testing.allocator);
    }
};

fn newProducer(config: Config) !*Producer {
    var out: ?*Producer = null;
    try std.testing.expectEqual(Result.ok, ghostty_terminal_producer_new(&config, &out));
    return out.?;
}

fn feedText(producer: *Producer, text: []const u8) Result {
    return ghostty_terminal_producer_feed(producer, text.ptr, text.len);
}

test "terminal producer writes the terminal's replies through its callback" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, feedText(producer, "\x1B[?2048$p"));
    try testing.expectEqualStrings("\x1B[?2048;2$y", recorder.bytes.items);
}

test "terminal producer without a write callback stays read-only" {
    const testing = std.testing;
    const producer = try newProducer(ghostty_terminal_producer_config_new());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, feedText(producer, "\x1B[?2048$p\x1B[?2048h"));
    try testing.expect(producer.stream.handler.effects.write_pty == null);
    try testing.expect(producer.stream.handler.effects.size == null);
}

test "terminal producer reports its size when a program turns mode 2048 on" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 80, 24, 9, 18));
    try testing.expectEqual(@as(usize, 0), recorder.calls);
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B[?2048h"));
    try testing.expectEqualStrings("\x1B[48;24;80;432;720t", recorder.bytes.items);
}

test "terminal producer reports no size before it has pixel geometry" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, feedText(producer, "\x1B[?2048h"));
    try testing.expectEqual(@as(usize, 0), recorder.calls);
}

test "terminal producer reports a resize while mode 2048 is on" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 80, 24, 9, 18));
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B[?2048h"));
    recorder.clear();

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 100, 30, 9, 18));
    try testing.expectEqualStrings("\x1B[48;30;100;540;900t", recorder.bytes.items);
}

test "terminal producer resize and feed reports the size before the fed bytes' replies" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 80, 24, 9, 18));
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B[?2048h"));
    recorder.clear();

    const query = "\x1B[?2048$p";
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_resize_and_feed(producer, 100, 30, 9, 18, query.ptr, query.len),
    );
    try testing.expectEqualStrings("\x1B[48;30;100;540;900t\x1B[?2048;1$y", recorder.bytes.items);
}

test "terminal producer writes nothing once poisoned" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const producer = try Producer.init(failing.allocator(), recorder.config());
    defer producer.deinit();
    try testing.expectEqual(Result.ok, producer.resize(80, 24, 9, 18));
    try testing.expectEqual(Result.ok, producer.feed("\x1B[?2048h"));
    recorder.clear();

    // The query after the failure, in the same feed, goes unanswered too.
    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(Result.semantic_failure, producer.feed("\x1B]2;unavailable\x1B\\\x1B[?2048$p"));
    failing.fail_index = std.math.maxInt(usize);

    try testing.expectEqual(Result.semantic_failure, producer.feed("\x1B[?2048$p"));
    try testing.expectEqual(Result.semantic_failure, ghostty_terminal_producer_resize(producer, 80, 24, 9, 18));
    try testing.expectEqual(@as(usize, 0), recorder.calls);
}

test "terminal producer answers an image query by default" {
    if (comptime !build_options.kitty_graphics) return error.SkipZigTest;
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, feedText(producer, "\x1b_Ga=q,t=d,f=24,i=31,s=1,v=1;AAAA\x1b\\"));
    try testing.expectEqualStrings("\x1b_Gi=31;OK\x1b\\", recorder.bytes.items);
}

test "terminal producer without kitty graphics answers no image query" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    var config = recorder.config();
    config.kitty_graphics = false;
    const producer = try newProducer(config);
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, feedText(producer, "\x1b_Ga=q,t=d,f=24,i=31,s=1,v=1;AAAA\x1b\\"));
    try testing.expectEqual(@as(usize, 0), recorder.calls);
}

test "terminal producer without kitty graphics holds none of an image command" {
    const testing = std.testing;
    var config: Config = .{};
    config.kitty_graphics = false;
    const producer = try newProducer(config);
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, feedText(producer, "\x1b_Ga=t,f=24,i=31,s=1,v=1;AAAA"));
    try testing.expect(producer.stream.handler.apc_handler.state == .ignore);
}

test "terminal producer reports a resize to the columns a program switched to" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 80, 24, 9, 18));
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B[?2048h\x1B[?40h\x1B[?3h"));
    try testing.expectEqual(@as(u16, 132), producer.terminal.terminal.cols);
    recorder.clear();

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 132, 24, 9, 18));
    try testing.expectEqualStrings("\x1B[48;24;132;432;1188t", recorder.bytes.items);
}

test "terminal producer reports the host's size after a program switched columns" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 80, 24, 9, 18));
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B[?40h\x1B[?3h\x1B[?2048h"));
    try testing.expectEqual(@as(u16, 132), producer.terminal.terminal.cols);
    try testing.expectEqualStrings("\x1B[48;24;80;432;720t", recorder.bytes.items);
}

test "terminal producer reports no size for a resize to the same size" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 80, 24, 9, 18));
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B[?2048h"));
    recorder.clear();

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 80, 24, 9, 18));
    try testing.expectEqual(@as(usize, 0), recorder.calls);
    try testing.expectEqual(Result.ok, ghostty_terminal_producer_resize(producer, 80, 24, 10, 20));
    try testing.expectEqualStrings("\x1B[48;24;80;480;800t", recorder.bytes.items);
}

/// Records what a producer's terminal writes back and each clipboard write it
/// passes on: the clipboard named, and each form as "mime=data", joined by "|".
const ClipboardRecorder = struct {
    replies: std.ArrayList(u8) = .empty,
    writes: usize = 0,
    location: clipboard.Location = .standard,
    forms: std.ArrayList(u8) = .empty,
    /// What the host answers.
    takes: bool = true,

    fn write(userdata: ?*anyopaque, data: [*]const u8, len: usize) callconv(.c) void {
        const self: *ClipboardRecorder = @ptrCast(@alignCast(userdata.?));
        self.replies.appendSlice(std.testing.allocator, data[0..len]) catch @panic("out of memory");
    }

    fn clipboardWrite(
        userdata: ?*anyopaque,
        location: clipboard.Location,
        forms: [*]const ClipboardContent,
        count: usize,
    ) callconv(.c) bool {
        const self: *ClipboardRecorder = @ptrCast(@alignCast(userdata.?));
        self.writes += 1;
        self.location = location;
        self.forms.clearRetainingCapacity();
        for (forms[0..count], 0..) |form, index| {
            if (index > 0) self.append("|");
            self.append(form.mime[0..form.mime_len]);
            self.append("=");
            self.append(form.data[0..form.data_len]);
        }
        return self.takes;
    }

    fn append(self: *ClipboardRecorder, bytes: []const u8) void {
        self.forms.appendSlice(std.testing.allocator, bytes) catch @panic("out of memory");
    }

    fn config(self: *ClipboardRecorder) Config {
        return .{ .write = &write, .userdata = self, .clipboard_write = &clipboardWrite };
    }

    fn clear(self: *ClipboardRecorder) void {
        self.replies.clearRetainingCapacity();
        self.forms.clearRetainingCapacity();
        self.writes = 0;
    }

    fn deinit(self: *ClipboardRecorder) void {
        self.replies.deinit(std.testing.allocator);
        self.forms.deinit(std.testing.allocator);
    }
};

test "terminal producer passes a program's clipboard writes to its host" {
    const testing = std.testing;
    var recorder: ClipboardRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    for ([_]struct { sequence: []const u8, location: clipboard.Location, forms: []const u8 }{
        .{ .sequence = "\x1B]52;c;aGVsbG8=\x07", .location = .standard, .forms = "text/plain=hello" },
        .{ .sequence = "\x1B]52;0;aGk=\x1B\\", .location = .standard, .forms = "text/plain=hi" },
        .{ .sequence = "\x1B]52;p;aGk=\x07", .location = .primary, .forms = "text/plain=hi" },
        .{ .sequence = "\x1B]52;s;aGk=\x07", .location = .selection, .forms = "text/plain=hi" },
        // Bytes that aren't text are the host's to judge.
        .{ .sequence = "\x1B]52;c;/w==\x07", .location = .standard, .forms = "text/plain=\xff" },
        .{ .sequence = "\x1B]1337;Copy=:aVRlcm0y\x1B\\", .location = .standard, .forms = "text/plain=iTerm2" },
        // An empty payload clears the clipboard: no form.
        .{ .sequence = "\x1B]52;c;\x07", .location = .standard, .forms = "" },
    }) |case| {
        recorder.clear();
        try testing.expectEqual(Result.ok, feedText(producer, case.sequence));
        try testing.expectEqual(@as(usize, 1), recorder.writes);
        try testing.expectEqual(case.location, recorder.location);
        try testing.expectEqualStrings(case.forms, recorder.forms.items);
        // OSC 52 has no answer.
        try testing.expectEqualStrings("", recorder.replies.items);
    }

    // Every write in a feed is passed on, in order.
    recorder.clear();
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B]52;c;YQ==\x07\x1B]52;c;Yg==\x07"));
    try testing.expectEqual(@as(usize, 2), recorder.writes);
    try testing.expectEqualStrings("text/plain=b", recorder.forms.items);
}

test "terminal producer never answers a program's clipboard read" {
    const testing = std.testing;
    var recorder: ClipboardRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expectEqual(Result.ok, feedText(producer, "\x1B]52;c;?\x07\x1B]52;p;?\x1B\\"));
    try testing.expectEqual(@as(usize, 0), recorder.writes);
    try testing.expectEqualStrings("", recorder.replies.items);
    // The kitty clipboard protocol has a status for it, the refusal.
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B]5522;type=read;dGV4dC9wbGFpbg==\x1B\\"));
    try testing.expectEqual(@as(usize, 0), recorder.writes);
    try testing.expectEqualStrings("\x1B]5522;type=read:status=EPERM\x1B\\", recorder.replies.items);
}

test "terminal producer tells a kitty clipboard program whether its host took the write" {
    const testing = std.testing;
    var recorder: ClipboardRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    const text = "\x1B]5522;type=write\x1B\\" ++
        "\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3R0eQ==\x1B\\" ++ // text/plain "Ghostty"
        "\x1B]5522;type=wdata\x1B\\";
    try testing.expectEqual(Result.ok, feedText(producer, text));
    try testing.expectEqual(@as(usize, 1), recorder.writes);
    try testing.expectEqual(clipboard.Location.standard, recorder.location);
    try testing.expectEqualStrings("text/plain=Ghostty", recorder.forms.items);
    try testing.expectEqualStrings("\x1B]5522;type=write:status=DONE\x1B\\", recorder.replies.items);

    recorder.clear();
    recorder.takes = false;
    try testing.expectEqual(Result.ok, feedText(producer, text));
    try testing.expectEqual(@as(usize, 1), recorder.writes);
    try testing.expectEqualStrings("\x1B]5522;type=write:status=EPERM\x1B\\", recorder.replies.items);

    // Each MIME type is a form of its own, in the order sent.
    recorder.clear();
    recorder.takes = true;
    try testing.expectEqual(Result.ok, feedText(
        producer,
        "\x1B]5522;type=write\x1B\\" ++
            "\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;YQ==\x1B\\" ++ // text/plain "a"
            "\x1B]5522;type=wdata:mime=dGV4dC9odG1s;PGI+aGk8L2I+\x1B\\" ++ // text/html "<b>hi</b>"
            "\x1B]5522;type=wdata\x1B\\",
    ));
    try testing.expectEqualStrings("text/plain=a|text/html=<b>hi</b>", recorder.forms.items);
}

test "terminal producer refuses a kitty clipboard write over its limit" {
    const testing = std.testing;
    var recorder: ClipboardRecorder = .{};
    defer recorder.deinit();
    var config = recorder.config();
    config.clipboard_write_max_bytes = 7;
    const producer = try newProducer(config);
    defer ghostty_terminal_producer_free(producer);

    const write = "\x1B]5522;type=write\x1B\\";
    const commit = "\x1B]5522;type=wdata\x1B\\";
    try testing.expectEqual(Result.ok, feedText(producer, write ++ "\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3R0eQ==\x1B\\" ++ commit));
    try testing.expectEqualStrings("text/plain=Ghostty", recorder.forms.items);

    recorder.clear();
    // "Ghostty!", one byte over.
    try testing.expectEqual(Result.ok, feedText(producer, write ++ "\x1B]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3R0eSE=\x1B\\" ++ commit));
    try testing.expectEqual(@as(usize, 0), recorder.writes);
    try testing.expectEqualStrings("\x1B]5522;type=write:status=EFBIG\x1B\\", recorder.replies.items);
}

test "terminal producer without a clipboard callback takes no clipboard write" {
    const testing = std.testing;
    var recorder: ReplyRecorder = .{};
    defer recorder.deinit();
    const producer = try newProducer(recorder.config());
    defer ghostty_terminal_producer_free(producer);

    try testing.expect(producer.stream.handler.effects.clipboard_write == null);
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B]52;c;aGVsbG8=\x07"));
    try testing.expectEqual(@as(usize, 0), recorder.calls);
    try testing.expectEqual(Result.ok, feedText(producer, "\x1B]5522;type=write\x1B\\"));
    try testing.expectEqualStrings("\x1B]5522;type=write:status=ENOSYS\x1B\\", recorder.bytes.items);
}
