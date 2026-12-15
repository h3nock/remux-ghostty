//! This file contains the implementation for tmux control mode. See
//! tmux(1) for more information on control mode. Some basics are documented
//! here but this is not meant to be a comprehensive source of protocol
//! documentation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../../quirks.zig").inlineAssert;
const oni = @import("oniguruma");

const log = std.log.scoped(.terminal_tmux);

/// A tmux control mode parser. This takes in output from tmux control
/// mode and parses it into a structured notifications.
///
/// It is up to the caller to establish the connection to the tmux
/// control mode session in some way (e.g. via exec, a network socket,
/// whatever). This is fully agnostic to how the data is received and sent.
pub const Parser = struct {
    /// Current state of the client.
    state: State = .idle,

    /// The buffer used to store in-progress notifications, output, etc.
    buffer: std.Io.Writer.Allocating,

    /// The maximum size in bytes of the buffer. This is used to limit
    /// memory usage. If a notification exceeds this size, the client will
    /// enter a broken state (the control mode session will be forcibly
    /// exited and future data dropped). A block's data that exceeds it is
    /// dropped instead, and the block reported as `block_overflow`.
    max_bytes: usize = 1024 * 1024,

    /// Metadata from the `%begin` guard for the active block. Valid only
    /// while `state` is `.block` or `.block_overflow`.
    block_meta: Notification.Block.Meta = undefined,

    /// The start of an overflowed block's data. Valid only while `state` is
    /// `.block_overflow`.
    block_head: [block_head_capacity]u8 = undefined,
    block_head_len: usize = 0,

    /// Bytes kept from the start of a block whose data is dropped.
    pub const block_head_capacity = 16;

    const State = enum {
        /// Outside of any active notifications. This should drop any output
        /// unless it is '%' on the first byte of a line. The buffer will be
        /// cleared when it sees '%', this is so that the previous notification
        /// data is valid until we receive/process new data.
        idle,

        /// We experienced unexpected input and are in a broken state
        /// so we cannot continue processing. When this state is set,
        /// the buffer has been deinited and must not be accessed.
        broken,

        /// Inside an active notification (started with '%').
        notification,

        /// Inside a begin/end block.
        block,

        /// Inside a begin/end block whose data exceeded `max_bytes`. The
        /// buffer holds only the start of the current line, enough to
        /// recognize the block's guard.
        block_overflow,
    };

    /// The longest `%end` or `%error` guard line tmux prints: two u64
    /// fields, a u32 field and a CR.
    const max_guard_len = "%error ".len + 20 + 1 + 20 + 1 + 10 + 1;

    pub fn deinit(self: *Parser) void {
        // If we're in a broken state, we already deinited
        // the buffer, so we don't need to do anything.
        if (self.state == .broken) return;

        self.buffer.deinit();
    }

    /// True when parsing stopped because the input violated control-mode
    /// framing. In that case the parser reports `.exit` once as the terminal
    /// notification; a clean tmux `%exit` leaves this false.
    pub fn isBroken(self: *const Parser) bool {
        return self.state == .broken;
    }

    // Handle a byte of input.
    //
    // If a notification reaches our byte limit this will return OutOfMemory.
    // It only does this on the first time we exceed the limit; subsequent
    // calls will return null as we drop all input in a broken state.
    pub fn put(self: *Parser, byte: u8) Allocator.Error!?Notification {
        // If we're in a broken state, just do nothing.
        //
        // We have to do this check here before we check the buffer, because if
        // we're in a broken state then we'd have already deinited the buffer.
        if (self.state == .broken) return null;

        switch (self.state) {
            // Drop because we're in a broken state.
            .broken => return null,

            // Waiting for a notification so if the byte is not '%' then
            // we're in a broken state. Control mode output should always
            // be wrapped in '%begin/%end' orelse we expect a notification.
            // Return an exit notification.
            .idle => if (byte != '%') {
                self.broken();
                return .{ .exit = &.{} };
            } else {
                self.buffer.clearRetainingCapacity();
                self.state = .notification;
            },

            // If we're in a notification and its not a newline then
            // we accumulate. If it is a newline then we have a
            // complete notification we need to parse.
            .notification => if (byte == '\n') {
                // We have a complete notification, parse it.
                return self.parseNotification() catch {
                    // If parsing failed, then we do not mark the state
                    // as broken because we may be able to continue parsing
                    // other types of notifications.
                    //
                    // In the future we may want to emit a notification
                    // here about unknown or unsupported notifications.
                    return null;
                };
            },

            // If we're in a block then we accumulate until we see a newline
            // and then we check to see if that line ended the block.
            .block => if (byte == '\n') {
                const written = self.buffer.written();
                const idx = if (std.mem.lastIndexOfScalar(
                    u8,
                    written,
                    '\n',
                )) |v| v + 1 else 0;
                const line = written[idx..];

                if (parseBlockGuard(line)) |guard| if (guard.kind != .begin and
                    std.meta.eql(guard.meta, self.block_meta))
                {
                    const output = std.mem.trimEnd(
                        u8,
                        written[0..idx],
                        "\r\n",
                    );

                    // Important: do not clear buffer since the notification
                    // contains it.
                    self.state = .idle;
                    const block: Notification.Block = .{
                        .data = output,
                        .meta = guard.meta,
                    };
                    switch (guard.kind) {
                        .begin => unreachable,
                        .end => return .{ .block_end = block },
                        .err => {
                            log.warn("tmux control mode error={s}", .{output});
                            return .{ .block_err = block };
                        },
                    }
                };

                // Didn't end the block, continue accumulating.
            },

            .block_overflow => return self.putBlockOverflow(byte),
        }

        // Only enforce the limit on bytes we actually store, so a line
        // filling the buffer exactly can still be terminated.
        if (self.buffer.written().len >= self.max_bytes) {
            if (self.state == .block) {
                self.overflowBlock();
                return self.putBlockOverflow(byte);
            }

            self.broken();
            return error.OutOfMemory;
        }

        self.buffer.writer.writeByte(byte) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };

        return null;
    }

    /// Drop the active block's data. A block is framed by its guard lines,
    /// so the stream can still be followed. The current line is kept, as it
    /// may be the start of the guard.
    fn overflowBlock(self: *Parser) void {
        assert(self.state == .block);
        log.warn("tmux control mode block exceeded max_bytes={}", .{self.max_bytes});
        const written = self.buffer.written();
        const head = written[0..@min(written.len, block_head_capacity)];
        @memcpy(self.block_head[0..head.len], head);
        self.block_head_len = head.len;

        const line_start = if (std.mem.lastIndexOfScalar(
            u8,
            written,
            '\n',
        )) |v| v + 1 else 0;
        const line = written[line_start..];
        const kept = line[0..@min(line.len, max_guard_len + 1)];
        std.mem.copyForwards(u8, written[0..kept.len], kept);
        self.buffer.shrinkRetainingCapacity(kept.len);
        self.state = .block_overflow;
    }

    /// Drop a byte of an overflowed block's data until the block's guard.
    fn putBlockOverflow(self: *Parser, byte: u8) Allocator.Error!?Notification {
        assert(self.state == .block_overflow);
        const line = self.buffer.written();
        if (byte != '\n') {
            // A longer line can't be the guard, so only its start is kept.
            if (line.len <= max_guard_len) {
                self.buffer.writer.writeByte(byte) catch |err| switch (err) {
                    error.WriteFailed => return error.OutOfMemory,
                };
            }
            return null;
        }

        defer self.buffer.clearRetainingCapacity();
        if (line.len > max_guard_len) return null;
        const guard = parseBlockGuard(line) orelse return null;
        if (guard.kind == .begin or !std.meta.eql(guard.meta, self.block_meta)) return null;
        self.state = .idle;
        return .{ .block_overflow = .{
            .meta = guard.meta,
            .is_error = guard.kind == .err,
            .head = self.block_head[0..self.block_head_len],
        } };
    }

    const ParseError = error{RegexError};

    const BlockGuard = struct {
        kind: Kind,
        meta: Notification.Block.Meta,

        const Kind = enum { begin, end, err };
    };

    /// Block payload is raw data, so a line only terminates a block if it
    /// exactly matches tmux's `%end`/`%error` guard-line shape.
    fn parseBlockGuard(line_raw: []const u8) ?BlockGuard {
        var line = line_raw;
        if (line.len > 0 and line[line.len - 1] == '\r') {
            line = line[0 .. line.len - 1];
        }

        var fields = std.mem.splitScalar(u8, line, ' ');
        const cmd = fields.next() orelse return null;
        const kind: BlockGuard.Kind = if (std.mem.eql(u8, cmd, "%begin"))
            .begin
        else if (std.mem.eql(u8, cmd, "%end"))
            .end
        else if (std.mem.eql(u8, cmd, "%error"))
            .err
        else
            return null;

        const time = fields.next() orelse return null;
        const command_id = fields.next() orelse return null;
        const flags = fields.next() orelse return null;
        const extra = fields.next();

        if (extra != null) return null;

        return .{
            .kind = kind,
            .meta = .{
                .time = std.fmt.parseInt(u64, time, 10) catch return null,
                .number = std.fmt.parseInt(u64, command_id, 10) catch return null,
                .flags = std.fmt.parseInt(u32, flags, 10) catch return null,
            },
        };
    }

    /// The names tmux gives buffers itself: `buffer` and a number
    /// (`paste_add`). A name is sent back to tmux in a command, so nothing
    /// else passes.
    fn isAutomaticBufferName(name: []const u8) bool {
        const prefix = "buffer";
        if (!std.mem.startsWith(u8, name, prefix)) return false;
        const digits = name[prefix.len..];
        if (digits.len == 0 or digits.len > max_buffer_digits) return false;
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return false;
        return true;
    }

    fn parseNotification(self: *Parser) ParseError!?Notification {
        assert(self.state == .notification);

        const line = line: {
            var line = self.buffer.written();
            if (line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            break :line line;
        };
        const cmd = cmd: {
            const idx = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
            break :cmd line[0..idx];
        };

        // The notification MUST exist because we guard entering the notification
        // state on seeing at least a '%'.
        if (std.mem.eql(u8, cmd, "%begin")) {
            const guard = parseBlockGuard(line) orelse {
                log.warn("invalid tmux block guard line=\"{s}\"", .{line});
                self.broken();
                return .{ .exit = &.{} };
            };
            assert(guard.kind == .begin);

            // Move to block state because we expect a corresponding end/error
            // and want to accumulate the data.
            self.block_meta = guard.meta;
            self.state = .block;
            self.buffer.clearRetainingCapacity();
            return null;
        } else if (std.mem.eql(u8, cmd, "%exit")) {
            const detail = std.mem.trimStart(u8, line[cmd.len..], " \t");

            // Important: do not clear the buffer because detail points into it.
            self.state = .idle;
            return .{ .exit = detail };
        } else if (std.mem.eql(u8, cmd, "%output")) cmd: {
            // Pane output is an opaque byte stream. Tmux may split UTF-8
            // sequences across notifications, so only parse the ASCII header.
            const prefix = "%output %";
            if (!std.mem.startsWith(u8, line, prefix)) {
                log.warn("failed to match notification cmd={s} line=\"{s}\"", .{ cmd, line });
                break :cmd;
            }

            const rest = line[prefix.len..];
            const id_end = std.mem.indexOfScalar(u8, rest, ' ') orelse {
                log.warn("failed to match notification cmd={s} line=\"{s}\"", .{ cmd, line });
                break :cmd;
            };
            const id = std.fmt.parseInt(usize, rest[0..id_end], 10) catch {
                log.warn("failed to parse output pane id line=\"{s}\"", .{line});
                break :cmd;
            };
            const data = rest[id_end + 1 ..];

            // Important: do not clear the buffer because data points into it.
            self.state = .idle;
            return .{ .output = .{ .pane_id = id, .data = data } };
        } else if (std.mem.eql(u8, cmd, "%session-changed")) cmd: {
            var re = oni.Regex.init(
                "^%session-changed \\$([0-9]+) (.+)$",
                .{ .capture_group = true },
                oni.Encoding.utf8,
                oni.Syntax.default,
                null,
            ) catch |err| {
                log.warn("regex init failed error={}", .{err});
                return error.RegexError;
            };
            defer re.deinit();

            var region = re.search(line, .{}) catch |err| {
                log.warn("failed to match notification cmd={s} line=\"{s}\" err={}", .{ cmd, line, err });
                break :cmd;
            };
            defer region.deinit();
            const starts = region.starts();
            const ends = region.ends();

            const id = std.fmt.parseInt(
                usize,
                line[@intCast(starts[1])..@intCast(ends[1])],
                10,
            ) catch unreachable;
            const name = line[@intCast(starts[2])..@intCast(ends[2])];

            // Important: do not clear buffer here since name points to it
            self.state = .idle;
            return .{ .session_changed = .{ .id = id, .name = name } };
        } else if (std.mem.eql(u8, cmd, "%sessions-changed")) cmd: {
            if (!std.mem.eql(u8, line, "%sessions-changed")) {
                log.warn("failed to match notification cmd={s} line=\"{s}\"", .{ cmd, line });
                break :cmd;
            }

            self.buffer.clearRetainingCapacity();
            self.state = .idle;
            return .{ .sessions_changed = {} };
        } else if (std.mem.eql(u8, cmd, "%session-window-changed")) cmd: {
            var re = oni.Regex.init(
                "^%session-window-changed \\$([0-9]+) @([0-9]+)$",
                .{ .capture_group = true },
                oni.Encoding.utf8,
                oni.Syntax.default,
                null,
            ) catch |err| {
                log.warn("regex init failed error={}", .{err});
                return error.RegexError;
            };
            defer re.deinit();

            var region = re.search(line, .{}) catch |err| {
                log.warn("failed to match notification cmd={s} line=\"{s}\" err={}", .{ cmd, line, err });
                break :cmd;
            };
            defer region.deinit();
            const starts = region.starts();
            const ends = region.ends();

            const session_id = std.fmt.parseInt(
                usize,
                line[@intCast(starts[1])..@intCast(ends[1])],
                10,
            ) catch unreachable;
            const window_id = std.fmt.parseInt(
                usize,
                line[@intCast(starts[2])..@intCast(ends[2])],
                10,
            ) catch unreachable;

            self.buffer.clearRetainingCapacity();
            self.state = .idle;
            return .{ .session_window_changed = .{
                .session_id = session_id,
                .window_id = window_id,
            } };
        } else if (std.mem.eql(u8, cmd, "%layout-change")) cmd: {
            var re = oni.Regex.init(
                "^%layout-change @([0-9]+) (.+) (.+) (.*)$",
                .{ .capture_group = true },
                oni.Encoding.utf8,
                oni.Syntax.default,
                null,
            ) catch |err| {
                log.warn("regex init failed error={}", .{err});
                return error.RegexError;
            };
            defer re.deinit();

            var region = re.search(line, .{}) catch |err| {
                log.warn("failed to match notification cmd={s} line=\"{s}\" err={}", .{ cmd, line, err });
                break :cmd;
            };
            defer region.deinit();
            const starts = region.starts();
            const ends = region.ends();

            const id = std.fmt.parseInt(
                usize,
                line[@intCast(starts[1])..@intCast(ends[1])],
                10,
            ) catch unreachable;
            const layout = line[@intCast(starts[2])..@intCast(ends[2])];
            const visible_layout = line[@intCast(starts[3])..@intCast(ends[3])];
            const raw_flags = line[@intCast(starts[4])..@intCast(ends[4])];

            // Important: do not clear buffer here since layout strings point to it
            self.state = .idle;
            return .{ .layout_change = .{
                .window_id = id,
                .layout = layout,
                .visible_layout = visible_layout,
                .raw_flags = raw_flags,
            } };
        } else if (std.mem.eql(u8, cmd, "%window-add")) cmd: {
            var re = oni.Regex.init(
                "^%window-add @([0-9]+)$",
                .{ .capture_group = true },
                oni.Encoding.utf8,
                oni.Syntax.default,
                null,
            ) catch |err| {
                log.warn("regex init failed error={}", .{err});
                return error.RegexError;
            };
            defer re.deinit();

            var region = re.search(line, .{}) catch |err| {
                log.warn("failed to match notification cmd={s} line=\"{s}\" err={}", .{ cmd, line, err });
                break :cmd;
            };
            defer region.deinit();
            const starts = region.starts();
            const ends = region.ends();

            const id = std.fmt.parseInt(
                usize,
                line[@intCast(starts[1])..@intCast(ends[1])],
                10,
            ) catch unreachable;

            self.buffer.clearRetainingCapacity();
            self.state = .idle;
            return .{ .window_add = .{ .id = id } };
        } else if (std.mem.eql(u8, cmd, "%window-close") or
            std.mem.eql(u8, cmd, "%unlinked-window-close"))
        cmd: {
            if (line.len <= cmd.len + 2 or
                line[cmd.len] != ' ' or
                line[cmd.len + 1] != '@')
            {
                log.warn("failed to match notification cmd={s} line=\"{s}\"", .{ cmd, line });
                break :cmd;
            }

            const id_text = line[cmd.len + 2 ..];
            for (id_text) |byte| if (!std.ascii.isDigit(byte)) {
                log.warn("failed to parse window close id line=\"{s}\"", .{line});
                break :cmd;
            };
            const id = std.fmt.parseInt(
                usize,
                id_text,
                10,
            ) catch {
                log.warn("failed to parse window close id line=\"{s}\"", .{line});
                break :cmd;
            };

            self.buffer.clearRetainingCapacity();
            self.state = .idle;
            return if (std.mem.eql(u8, cmd, "%window-close"))
                .{ .window_close = .{ .id = id } }
            else
                .{ .unlinked_window_close = .{ .id = id } };
        } else if (std.mem.eql(u8, cmd, "%window-renamed") or
            std.mem.eql(u8, cmd, "%unlinked-window-renamed"))
        cmd: {
            const prefix_len = cmd.len + " @".len;
            if (line.len < prefix_len or
                !std.mem.eql(u8, line[cmd.len..prefix_len], " @"))
            {
                log.warn("failed to match notification cmd={s} line=\"{s}\"", .{ cmd, line });
                break :cmd;
            }

            const rest = line[prefix_len..];
            const id_end = std.mem.indexOfScalar(u8, rest, ' ') orelse {
                log.warn("failed to match notification cmd={s} line=\"{s}\"", .{ cmd, line });
                break :cmd;
            };
            const id = std.fmt.parseInt(
                usize,
                rest[0..id_end],
                10,
            ) catch {
                log.warn("failed to parse window rename id line=\"{s}\"", .{line});
                break :cmd;
            };
            const name = rest[id_end + 1 ..];

            // Important: do not clear buffer here since name points to it
            self.state = .idle;
            return if (std.mem.eql(u8, cmd, "%window-renamed"))
                .{ .window_renamed = .{ .id = id, .name = name } }
            else
                .{ .unlinked_window_renamed = .{ .id = id, .name = name } };
        } else if (std.mem.eql(u8, cmd, "%window-pane-changed")) cmd: {
            var re = oni.Regex.init(
                "^%window-pane-changed @([0-9]+) %([0-9]+)$",
                .{ .capture_group = true },
                oni.Encoding.utf8,
                oni.Syntax.default,
                null,
            ) catch |err| {
                log.warn("regex init failed error={}", .{err});
                return error.RegexError;
            };
            defer re.deinit();

            var region = re.search(line, .{}) catch |err| {
                log.warn("failed to match notification cmd={s} line=\"{s}\" err={}", .{ cmd, line, err });
                break :cmd;
            };
            defer region.deinit();
            const starts = region.starts();
            const ends = region.ends();

            const window_id = std.fmt.parseInt(
                usize,
                line[@intCast(starts[1])..@intCast(ends[1])],
                10,
            ) catch unreachable;
            const pane_id = std.fmt.parseInt(
                usize,
                line[@intCast(starts[2])..@intCast(ends[2])],
                10,
            ) catch unreachable;

            self.buffer.clearRetainingCapacity();
            self.state = .idle;
            return .{ .window_pane_changed = .{ .window_id = window_id, .pane_id = pane_id } };
        } else if (std.mem.eql(u8, cmd, "%client-detached")) cmd: {
            var re = oni.Regex.init(
                "^%client-detached (.+)$",
                .{ .capture_group = true },
                oni.Encoding.utf8,
                oni.Syntax.default,
                null,
            ) catch |err| {
                log.warn("regex init failed error={}", .{err});
                return error.RegexError;
            };
            defer re.deinit();

            var region = re.search(line, .{}) catch |err| {
                log.warn("failed to match notification cmd={s} line=\"{s}\" err={}", .{ cmd, line, err });
                break :cmd;
            };
            defer region.deinit();
            const starts = region.starts();
            const ends = region.ends();

            const client = line[@intCast(starts[1])..@intCast(ends[1])];

            // Important: do not clear buffer here since client points to it
            self.state = .idle;
            return .{ .client_detached = .{ .client = client } };
        } else if (std.mem.eql(u8, cmd, "%client-session-changed")) cmd: {
            var re = oni.Regex.init(
                "^%client-session-changed (.+) \\$([0-9]+) (.+)$",
                .{ .capture_group = true },
                oni.Encoding.utf8,
                oni.Syntax.default,
                null,
            ) catch |err| {
                log.warn("regex init failed error={}", .{err});
                return error.RegexError;
            };
            defer re.deinit();

            var region = re.search(line, .{}) catch |err| {
                log.warn("failed to match notification cmd={s} line=\"{s}\" err={}", .{ cmd, line, err });
                break :cmd;
            };
            defer region.deinit();
            const starts = region.starts();
            const ends = region.ends();

            const client = line[@intCast(starts[1])..@intCast(ends[1])];
            const session_id = std.fmt.parseInt(
                usize,
                line[@intCast(starts[2])..@intCast(ends[2])],
                10,
            ) catch unreachable;
            const name = line[@intCast(starts[3])..@intCast(ends[3])];

            // Important: do not clear buffer here since client/name point to it
            self.state = .idle;
            return .{ .client_session_changed = .{ .client = client, .session_id = session_id, .name = name } };
        } else if (std.mem.eql(u8, cmd, "%paste-buffer-changed")) {
            // tmux 3.4 and later say so whenever a buffer is set, this
            // client's own paste buffer included. Only a buffer tmux named
            // itself is a copy. Every other name is dropped here.
            const name = std.mem.trimStart(u8, line[cmd.len..], " ");
            if (isAutomaticBufferName(name)) {
                // Important: do not clear buffer here since name points to it
                self.state = .idle;
                return .{ .paste_buffer_changed = .{ .name = name } };
            }
        } else if (std.mem.eql(u8, cmd, "%paste-buffer-deleted")) {
            // Nothing here follows a buffer after it has been read.
        } else {
            // Unknown notification, log it and return to idle state.
            log.warn("unknown tmux control mode notification={s}", .{cmd});
        }

        // Unknown command. Clear the buffer and return to idle state.
        self.buffer.clearRetainingCapacity();
        self.state = .idle;

        return null;
    }

    // Mark the tmux state as broken.
    fn broken(self: *Parser) void {
        self.state = .broken;
        self.buffer.deinit();
    }
};

/// Decode tmux control-mode octal escaping in place. Tmux encodes
/// non-printable bytes and `\` as `\ooo` in `%output` notifications. The
/// decoded output never exceeds the input length, so the parser buffer can be
/// compacted without another allocation.
pub fn decodeEscapedOutput(data: []u8) []const u8 {
    var read_idx: usize = 0;
    var write_idx: usize = 0;

    while (std.mem.indexOfScalarPos(u8, data, read_idx, '\\')) |slash_idx| {
        const plain = data[read_idx..slash_idx];
        if (plain.len > 0) {
            if (write_idx != read_idx) {
                std.mem.copyForwards(
                    u8,
                    data[write_idx .. write_idx + plain.len],
                    plain,
                );
            }
            write_idx += plain.len;
        }
        read_idx = slash_idx;

        if (read_idx + 3 < data.len and
            isOctalDigit(data[read_idx + 1]) and
            isOctalDigit(data[read_idx + 2]) and
            isOctalDigit(data[read_idx + 3]) and
            data[read_idx + 1] <= '3')
        {
            data[write_idx] =
                ((data[read_idx + 1] - '0') << 6) |
                ((data[read_idx + 2] - '0') << 3) |
                (data[read_idx + 3] - '0');
            read_idx += 4;
            write_idx += 1;
            continue;
        }

        // Tmux should never emit a malformed escape. Preserve it literally
        // rather than inventing replacement bytes.
        data[write_idx] = data[read_idx];
        read_idx += 1;
        write_idx += 1;
    }

    const tail = data[read_idx..];
    if (tail.len > 0) {
        if (write_idx != read_idx) {
            std.mem.copyForwards(
                u8,
                data[write_idx .. write_idx + tail.len],
                tail,
            );
        }
        write_idx += tail.len;
    }

    return data[0..write_idx];
}

fn isOctalDigit(byte: u8) bool {
    return byte >= '0' and byte <= '7';
}

/// Possible notification types from tmux control mode. These are documented
/// in tmux(1). A lot of the simple documentation was copied from that man
/// page here.
/// The most digits a buffer name is accepted with. tmux numbers buffers
/// with a `u_int`.
pub const max_buffer_digits = 10;

pub const Notification = union(enum) {
    /// Entering tmux control mode. This isn't an actual event sent by
    /// tmux but is one sent by us to indicate that we have detected that
    /// tmux control mode is starting.
    enter,

    /// Exit with tmux's optional human-readable detail. The slice borrows
    /// parser storage until the next input byte.
    exit: []const u8,

    /// Dispatched at the end of a begin/end block with the raw data and the
    /// guard metadata needed to distinguish client responses from blocks
    /// produced by the server.
    /// The control mode parser can't parse the data because it is unaware
    /// of the command that was sent to trigger this output.
    block_end: Block,
    block_err: Block,

    /// A begin/end block whose data exceeded the parser's `max_bytes`. The
    /// data was dropped; parsing continues after the block's guard.
    block_overflow: BlockOverflow,

    /// Raw tmux-escaped output from a pane. Consumers that feed a terminal
    /// must decode `data` exactly once with `decodeEscapedOutput`.
    output: Output,

    /// The client is now attached to the session with ID session-id, which is
    /// named name.
    session_changed: struct {
        id: usize,
        name: []const u8,
    },

    /// A session was created or destroyed.
    sessions_changed,

    /// The current window in the session with ID session-id changed to the
    /// window with ID window-id.
    session_window_changed: struct {
        session_id: usize,
        window_id: usize,
    },

    /// The layout of the window with ID window-id changed.
    layout_change: struct {
        window_id: usize,
        layout: []const u8,
        visible_layout: []const u8,
        raw_flags: []const u8,
    },

    /// The window with ID window-id was linked to the current session.
    window_add: struct {
        id: usize,
    },

    /// A window still linked to the current session was unlinked elsewhere.
    window_close: struct {
        id: usize,
    },

    /// The window with ID window-id was unlinked from the current session.
    unlinked_window_close: struct {
        id: usize,
    },

    /// The window with ID window-id was renamed to name.
    window_renamed: struct {
        id: usize,
        name: []const u8,
    },

    /// A window not linked to the current session was renamed.
    unlinked_window_renamed: struct {
        id: usize,
        name: []const u8,
    },

    /// The active pane in the window with ID window-id changed to the pane
    /// with ID pane-id.
    window_pane_changed: struct {
        window_id: usize,
        pane_id: usize,
    },

    /// The client has detached.
    client_detached: struct {
        client: []const u8,
    },

    /// A buffer tmux named itself (`buffer` and a number) was set: something
    /// was copied. tmux 3.4 and later send it, to every control client of
    /// the server. The name borrows parser storage until the next input
    /// byte.
    paste_buffer_changed: struct {
        name: []const u8,
    },

    /// The client is now attached to the session with ID session-id, which is
    /// named name.
    client_session_changed: struct {
        client: []const u8,
        session_id: usize,
        name: []const u8,
    },

    pub const Output = struct {
        pane_id: usize,
        data: []u8,
    };

    pub const BlockOverflow = struct {
        meta: Block.Meta,

        /// The block ended with `%error` rather than `%end`.
        is_error: bool,

        /// The start of the dropped data, at most
        /// `Parser.block_head_capacity` bytes. Borrows parser storage until
        /// the next input byte.
        head: []const u8,
    };

    pub const Block = struct {
        data: []const u8,
        meta: Meta,

        pub const Meta = struct {
            time: u64,
            number: u64,
            flags: u32,

            pub fn isClient(self: Meta) bool {
                return self.flags & 1 != 0;
            }
        };
    };

    pub fn format(self: Notification, writer: *std.Io.Writer) !void {
        const T = Notification;
        const info = @typeInfo(T).@"union";

        try writer.writeAll(@typeName(T));
        if (info.tag_type) |TagType| {
            try writer.writeAll("{ .");
            try writer.writeAll(@tagName(@as(TagType, self)));
            try writer.writeAll(" = ");

            inline for (info.fields) |u_field| {
                if (self == @field(TagType, u_field.name)) {
                    const value = @field(self, u_field.name);
                    switch (u_field.type) {
                        []const u8 => try writer.print("\"{s}\"", .{std.mem.trim(u8, value, " \t\r\n")}),
                        else => try writer.print("{any}", .{value}),
                    }
                }
            }

            try writer.writeAll(" }");
        }
    }
};

test "tmux begin/end empty" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin 1578922740 269 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 1578922740 269 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_end);
    try testing.expectEqualStrings("", n.block_end.data);
    try testing.expectEqualDeep(
        Notification.Block.Meta{ .time = 1578922740, .number = 269, .flags = 1 },
        n.block_end.meta,
    );
}

test "tmux exit preserves optional detail until later input" {
    const testing = std.testing;
    const alloc = testing.allocator;

    for ([_]struct { input: []const u8, detail: []const u8 }{
        .{ .input = "%exit\n", .detail = "" },
        .{ .input = "%exit detached\r\n", .detail = "detached" },
    }) |case| {
        var c: Parser = .{ .buffer = .init(alloc) };
        defer c.deinit();

        var notification: ?Notification = null;
        for (case.input) |byte| {
            if (try c.put(byte)) |value| notification = value;
        }

        try testing.expect(notification.? == .exit);
        try testing.expectEqualStrings(case.detail, notification.?.exit);

        // The next notification may reuse parser storage only after the
        // synchronous consumer has finished with the exit detail.
        for ("%sessions-changed\n") |byte| _ = try c.put(byte);
    }
}

test "tmux begin/error empty" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin 1578922740 269 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%error 1578922740 269 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_err);
    try testing.expectEqualStrings("", n.block_err.data);
}

test "tmux notification exactly max_bytes" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const line = "%sessions-changed";
    var c: Parser = .{ .buffer = .init(alloc), .max_bytes = line.len };
    defer c.deinit();

    // Twice, because the second '%' arrives while the buffer is still
    // full from the first notification.
    for (0..2) |_| {
        for (line) |byte| try testing.expect(try c.put(byte) == null);
        const n = (try c.put('\n')).?;
        try testing.expect(n == .sessions_changed);
    }
}

test "tmux block terminator exactly max_bytes" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const block = "hello\n%end 1578922740 269 1";
    var c: Parser = .{ .buffer = .init(alloc), .max_bytes = block.len };
    defer c.deinit();
    for ("%begin 1578922740 269 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for (block) |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_end);
    try testing.expectEqualStrings("hello", n.block_end.data);
}

test "tmux exceeding max_bytes" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const line = "%sessions-changed";
    var c: Parser = .{ .buffer = .init(alloc), .max_bytes = line.len - 1 };
    defer c.deinit();
    for (line[0 .. line.len - 1]) |byte| try testing.expect(try c.put(byte) == null);
    try testing.expectError(error.OutOfMemory, c.put(line[line.len - 1]));
    try testing.expect(try c.put('\n') == null);
}

test "tmux block exceeding max_bytes is dropped up to its guard" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc), .max_bytes = 32 };
    defer c.deinit();
    for ("%begin 1578922740 269 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("a line longer than the limit of 32\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 1578922740 268 1 a payload line, not the guard\n") |byte| {
        try testing.expect(try c.put(byte) == null);
    }
    for ("%end 1578922740 269 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_overflow);
    try testing.expect(!n.block_overflow.is_error);
    try testing.expectEqualStrings("a line longer th", n.block_overflow.head);
    try testing.expectEqualDeep(
        Notification.Block.Meta{ .time = 1578922740, .number = 269, .flags = 1 },
        n.block_overflow.meta,
    );

    // The stream is followed past the dropped block.
    for ("%sessions-changed") |byte| try testing.expect(try c.put(byte) == null);
    try testing.expect((try c.put('\n')).? == .sessions_changed);
    for ("%begin 1578922740 270 1\nfits\n%end 1578922740 270 1") |byte| {
        try testing.expect(try c.put(byte) == null);
    }
    const next = (try c.put('\n')).?;
    try testing.expect(next == .block_end);
    try testing.expectEqualStrings("fits", next.block_end.data);
}

test "tmux block exceeding max_bytes within its guard keeps the guard" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const data = "hello, more data\n";
    var c: Parser = .{ .buffer = .init(alloc), .max_bytes = data.len + 4 };
    defer c.deinit();
    for ("%begin 1 1 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for (data ++ "%error 1 1 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_overflow);
    try testing.expect(n.block_overflow.is_error);
}

test "tmux begin/end data" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin 1578922740 269 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("hello\nworld\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 1578922740 269 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_end);
    try testing.expectEqualStrings("hello\nworld", n.block_end.data);
}

test "tmux block payload may start with %end" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin 1 1 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end not really\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("hello\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 1 1 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_end);
    try testing.expectEqualStrings("%end not really\nhello", n.block_end.data);
}

test "tmux block payload may start with %error" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin 1 1 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%error not really\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("hello\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 1 1 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_end);
    try testing.expectEqualStrings("%error not really\nhello", n.block_end.data);
}

test "tmux block may terminate with real %error after misleading payload" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin 1 1 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%error not really\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("hello\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%error 1 1 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_err);
    try testing.expectEqualStrings("%error not really\nhello", n.block_err.data);
}

test "tmux block terminator requires exact token count" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin 1 1 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 1 1 1 trailing\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 1 1 1 \n") |byte| try testing.expect(try c.put(byte) == null);
    for ("hello\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 1 1 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_end);
    try testing.expectEqualStrings(
        "%end 1 1 1 trailing\n%end 1 1 1 \nhello",
        n.block_end.data,
    );
}

test "tmux block terminator requires numeric metadata" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin 1 1 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end foo bar baz\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("hello\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 1 1 1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_end);
    try testing.expectEqualStrings("%end foo bar baz\nhello", n.block_end.data);
}

test "tmux block terminator must echo begin metadata" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin 10 20 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 10 21 1\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 10 20 0\n") |byte| try testing.expect(try c.put(byte) == null);
    for ("%end 10 20 1") |byte| try testing.expect(try c.put(byte) == null);

    const n = (try c.put('\n')).?;
    try testing.expect(n == .block_end);
    try testing.expectEqualStrings(
        "%end 10 21 1\n%end 10 20 0",
        n.block_end.data,
    );
    try testing.expectEqualDeep(
        Notification.Block.Meta{ .time = 10, .number = 20, .flags = 1 },
        n.block_end.meta,
    );
}

test "tmux malformed begin guard breaks the parser" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%begin missing metadata") |byte| {
        try testing.expect(try c.put(byte) == null);
    }
    const notification = (try c.put('\n')).?;
    try testing.expect(notification == .exit);
    try testing.expectEqualStrings("", notification.exit);
    try testing.expect(c.isBroken());
    try testing.expect(try c.put('%') == null);
}

test "tmux output" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%output %42 foo bar baz") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .output);
    try testing.expectEqual(42, n.output.pane_id);
    try testing.expectEqualStrings("foo bar baz", n.output.data);
}

test "tmux output accepts non-utf8 payload" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%output %42 ") |byte| try testing.expect(try c.put(byte) == null);
    try testing.expect(try c.put(0xE2) == null);
    const n = (try c.put('\n')).?;

    try testing.expect(n == .output);
    try testing.expectEqual(42, n.output.pane_id);
    try testing.expectEqualSlices(u8, &.{0xE2}, n.output.data);
}

test "tmux decode escaped output" {
    const testing = std.testing;

    var input = "a\\033plain\\134tail".*;
    const got = decodeEscapedOutput(input[0..]);

    try testing.expectEqualStrings("a\x1bplain\\tail", got);
}

test "tmux decode escaped output preserves plain and malformed bytes" {
    const testing = std.testing;

    var plain = "plain output without escapes".*;
    try testing.expectEqualStrings(
        "plain output without escapes",
        decodeEscapedOutput(plain[0..]),
    );

    var malformed = "\\0x3\\400\\12".*;
    try testing.expectEqualStrings(
        "\\0x3\\400\\12",
        decodeEscapedOutput(malformed[0..]),
    );
}

test "tmux parser leaves output escaped" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%output %42 \\134040") |byte| {
        try testing.expect(try c.put(byte) == null);
    }
    const n = (try c.put('\n')).?;

    try testing.expect(n == .output);
    try testing.expectEqualStrings("\\134040", n.output.data);
}

test "tmux session-changed" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%session-changed $42 foo") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .session_changed);
    try testing.expectEqual(42, n.session_changed.id);
    try testing.expectEqualStrings("foo", n.session_changed.name);
}

test "tmux sessions-changed" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%sessions-changed") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .sessions_changed);
}

test "tmux sessions-changed carriage return" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%sessions-changed\r") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .sessions_changed);
}

test "tmux session-window-changed" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%session-window-changed $42 @7") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .session_window_changed);
    try testing.expectEqual(42, n.session_window_changed.session_id);
    try testing.expectEqual(7, n.session_window_changed.window_id);
}

test "tmux layout-change" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%layout-change @2 1234x791,0,0{617x791,0,0,0,617x791,618,0,1} 1234x791,0,0{617x791,0,0,0,617x791,618,0,1} *-") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .layout_change);
    try testing.expectEqual(2, n.layout_change.window_id);
    try testing.expectEqualStrings("1234x791,0,0{617x791,0,0,0,617x791,618,0,1}", n.layout_change.layout);
    try testing.expectEqualStrings("1234x791,0,0{617x791,0,0,0,617x791,618,0,1}", n.layout_change.visible_layout);
    try testing.expectEqualStrings("*-", n.layout_change.raw_flags);
}

test "tmux window-add" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%window-add @14") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .window_add);
    try testing.expectEqual(14, n.window_add.id);
}

test "tmux window-close notifications are distinct" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();

    for ("%window-close @14") |byte| {
        try testing.expect(try c.put(byte) == null);
    }
    var n = (try c.put('\n')).?;
    try testing.expect(n == .window_close);
    try testing.expectEqual(14, n.window_close.id);

    for ("%unlinked-window-close @15") |byte| {
        try testing.expect(try c.put(byte) == null);
    }
    n = (try c.put('\n')).?;
    try testing.expect(n == .unlinked_window_close);
    try testing.expectEqual(15, n.unlinked_window_close.id);
}

test "tmux malformed window-close notifications are ignored" {
    const testing = std.testing;
    const alloc = testing.allocator;

    for ([_][]const u8{
        "%window-close",
        "%window-close 14",
        "%window-close @invalid",
        "%window-close @+14",
        "%window-close @14 trailing",
        "%unlinked-window-close",
        "%unlinked-window-close 14",
        "%unlinked-window-close @invalid",
        "%unlinked-window-close @+14",
        "%unlinked-window-close @14 trailing",
    }) |input| {
        var c: Parser = .{ .buffer = .init(alloc) };
        defer c.deinit();

        for (input) |byte| try testing.expect(try c.put(byte) == null);
        try testing.expect(try c.put('\n') == null);
        try testing.expect(!c.isBroken());

        for ("%sessions-changed") |byte| {
            try testing.expect(try c.put(byte) == null);
        }
        const n = (try c.put('\n')).?;
        try testing.expect(n == .sessions_changed);
    }
}

test "tmux window-renamed" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%window-renamed @42 bar") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .window_renamed);
    try testing.expectEqual(42, n.window_renamed.id);
    try testing.expectEqualStrings("bar", n.window_renamed.name);

    for ("%window-renamed @42 ") |byte| try testing.expect(try c.put(byte) == null);
    const empty = (try c.put('\n')).?;
    try testing.expect(empty == .window_renamed);
    try testing.expectEqual(42, empty.window_renamed.id);
    try testing.expectEqualStrings("", empty.window_renamed.name);

    for ("%unlinked-window-renamed @43 other") |byte| {
        try testing.expect(try c.put(byte) == null);
    }
    const unlinked = (try c.put('\n')).?;
    try testing.expect(unlinked == .unlinked_window_renamed);
    try testing.expectEqual(43, unlinked.unlinked_window_renamed.id);
    try testing.expectEqualStrings("other", unlinked.unlinked_window_renamed.name);
}

test "tmux window-pane-changed" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%window-pane-changed @42 %2") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .window_pane_changed);
    try testing.expectEqual(42, n.window_pane_changed.window_id);
    try testing.expectEqual(2, n.window_pane_changed.pane_id);
}

test "tmux client-detached" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%client-detached /dev/pts/1") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .client_detached);
    try testing.expectEqualStrings("/dev/pts/1", n.client_detached.client);
}

test "tmux paste buffer notifications are dropped unless tmux named the buffer" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%paste-buffer-changed remux-paste-0123456789abcdef\n" ++
        "%paste-buffer-deleted remux-paste-0123456789abcdef\n" ++
        "%paste-buffer-changed clip0\n" ++
        "%paste-buffer-changed buffer\n" ++
        "%paste-buffer-changed buffer12x\n" ++
        "%paste-buffer-changed buffer12345678901\n" ++
        "%paste-buffer-changed\n" ++
        "%paste-buffer-deleted buffer3\n" ++
        "%client-detached /dev/pts/1") |byte|
    {
        try testing.expect(try c.put(byte) == null);
    }
    const n = (try c.put('\n')).?;
    try testing.expect(n == .client_detached);
}

test "tmux paste buffer changed names a buffer tmux named itself" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%paste-buffer-changed buffer42") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .paste_buffer_changed);
    try testing.expectEqualStrings("buffer42", n.paste_buffer_changed.name);
}

test "tmux client-session-changed" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Parser = .{ .buffer = .init(alloc) };
    defer c.deinit();
    for ("%client-session-changed /dev/pts/1 $2 mysession") |byte| try testing.expect(try c.put(byte) == null);
    const n = (try c.put('\n')).?;
    try testing.expect(n == .client_session_changed);
    try testing.expectEqualStrings("/dev/pts/1", n.client_session_changed.client);
    try testing.expectEqual(2, n.client_session_changed.session_id);
    try testing.expectEqualStrings("mysession", n.client_session_changed.name);
}
