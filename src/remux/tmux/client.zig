//! Transport-independent composition of the tmux Channel and Viewer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const SharedTerminal = @import("../Shared.zig");
const channel_pkg = @import("channel.zig");
const Layout = @import("../../terminal/tmux/layout.zig").Layout;
const paste = @import("../../input/paste.zig");
const Viewer = @import("viewer.zig").Viewer;

/// A sans-I/O tmux control-mode client.
///
/// Channel exclusively owns framing and FIFO response correlation. Viewer
/// owns tmux session state and command meaning. The host feeds transport bytes
/// through `feed`, drains `outboundBytes`, and acknowledges writes with
/// `consumeOutbound`. Host actions are delivered synchronously and never
/// contain `.command`; command groups are synchronously enqueued into Channel.
/// Action payloads are borrowed only for the duration of the callback. The
/// caller must serialize all access and must not call `feed` reentrantly.
/// Commands may be submitted synchronously from an action callback. A returned
/// `feed` error is terminal. Command-admission errors leave logical state
/// unchanged and the client usable. An `exit` action cancels every unresolved
/// host token; later feeds are ignored and command submissions return
/// `ChannelClosed`.
pub const ControlClient = struct {
    channel: channel_pkg.Channel,
    viewer: Viewer,
    state: State = .active,

    /// The tmux buffer this client pastes through. tmux buffers belong to
    /// the server, so the name is this client's alone: another client's
    /// paste can never land between this one's commands and change what
    /// they paste. One name serves every paste: tmux runs a client's
    /// commands in order and none of a paste's waits, so it has run a
    /// paste's commands, from setting the buffer to deleting it, before it
    /// runs the next paste's.
    paste_buffer: [paste_buffer_prefix.len + 16]u8,

    const paste_buffer_prefix = "remux-paste-";

    /// The pane's program hasn't exited and its input isn't turned off
    /// (`select-pane -d`).
    ///
    /// It is the condition for pasting into the target itself. tmux drops
    /// a paste into a pane with its input off and says nothing. A pane
    /// whose program has exited has nothing to write to, and tmux 3.1 to
    /// 3.3a don't look before they write: a `paste-buffer` into one ends
    /// the server.
    const pane_takes_input = "#{&&:#{?pane_dead,0,1},#{?pane_input_off,0,1}}";

    /// tmux's own test for copying one pane's input to another
    /// (`window_pane_key`): it copies the input of a pane that is
    /// synchronized and takes input to every other pane of its window that
    /// is too and is shown.
    ///
    /// Synchronized and taking input is synchronize-panes on, in no mode,
    /// alive and input not turned off.
    const pane_takes_copied_input =
        "#{&&:#{pane_synchronized},#{&&:#{?pane_in_mode,0,1}," ++
        pane_takes_input ++ "}}";

    /// Shown, as only the active pane of a zoomed window is.
    const pane_shown = "#{||:#{?window_zoomed_flag,0,1},#{pane_active}}";

    /// Pastes `buffer` into `pane` if `condition` holds for `target`, which
    /// tmux decides as it runs the command, and runs `otherwise` if not:
    ///
    ///   if-shell -F -t %<target> '#{&&:#{==:#{pane_id},%<target>},<condition>}'
    ///       'paste-buffer -p -b <buffer> -t %<pane>' '<otherwise>'
    ///
    /// `#{==:#{pane_id},%<target>}` is that it is the target the condition
    /// is read for. When the target has gone, tmux reads it for another
    /// pane instead.
    ///
    /// `otherwise` is one command, so that tmux answers with as many blocks
    /// whichever branch it runs.
    fn guardedPasteFormat(comptime otherwise: []const u8) []const u8 {
        return "if-shell -F -t %{[target]d} " ++
            "'#{{&&:#{{==:#{{pane_id}},%{[target]d}}},{[condition]s}}}' " ++
            "'paste-buffer -p -b {[buffer]s} -t %{[pane]d}' '" ++ otherwise ++ "'";
    }

    /// The paste into the target itself. A paste tmux doesn't make must not
    /// read as made, so the other branch is a command tmux refuses: it
    /// shows a buffer that is never set.
    const target_paste_format = guardedPasteFormat(
        "show-buffer -b {[buffer]s}-undelivered",
    );

    /// The paste into another pane. One that doesn't take the text is no
    /// failure, so the other branch does nothing.
    const other_paste_format = guardedPasteFormat("display-message -p \"\"");

    /// The condition for pasting into another pane, that tmux would copy
    /// the target's input to it: the target is synchronized and takes
    /// input, and `#{P:...}`, which goes through the panes of the target's
    /// window, gives at `pane` that it is too and is shown. A pane that has
    /// gone, or moved to another window, gives nothing.
    const copies_input_format =
        "#{{&&:{[takes]s}," ++
        "#{{P:#{{?#{{==:#{{pane_id}},%{[pane]d}}},#{{&&:{[takes]s},{[shown]s}}},}}}}}}";

    const State = enum {
        active,
        closed,
        failed,
    };

    pub const Action = union(enum) {
        exit: ExitReason,
        windows: []const Viewer.Window,
        pane_changed: Viewer.PaneChange,
        command_complete: CommandCompletion,
        input_failed: []const u8,

        /// Text copied in the session, borrowed for the callback. Either
        /// the contents of a buffer tmux named itself and said was set,
        /// which tmux 3.4 and later do: tmux's reply ends at the text's last
        /// line, so line breaks that end the text aren't part of it. Or the
        /// text a program in the current window wrote to the clipboard (OSC
        /// 52 and the like, `Viewer.takeCopy`), as the program sent it.
        copied: []const u8,
    };
    pub const ExitReason = Viewer.ExitReason;
    pub const CommandCompletion = struct {
        token: channel_pkg.CommandToken,
        result: Result,

        pub const Result = union(enum) {
            success: []const u8,
            error_block: []const u8,
            skipped_after_error: channel_pkg.CommandToken,
        };
    };
    pub const Options = Viewer.Options;
    pub const PanePhase = enum {
        hydrating,
        live,
    };
    pub const PaneInfo = struct {
        phase: PanePhase,

        /// The pane's terminal in what its window shows, which isn't its
        /// layout cell (see `Viewer.Pane.Rect`).
        terminal: Viewer.Pane.Rect,
        current_command: []const u8,
        current_path: []const u8,
    };
    pub const Error = channel_pkg.Channel.EnqueueError ||
        channel_pkg.Channel.FeedError ||
        error{ ClientFailed, InvalidInput, PaneUnknown, WindowUnknown, Unsupported };

    pub fn init(
        io: std.Io,
        alloc: Allocator,
        options: Options,
    ) Allocator.Error!ControlClient {
        var channel = try channel_pkg.Channel.init(alloc);
        errdefer channel.deinit();

        var paste_buffer_id: [8]u8 = undefined;
        io.random(&paste_buffer_id);

        return .{
            .channel = channel,
            .viewer = try .init(io, alloc, options),
            .paste_buffer = paste_buffer_prefix.* ++
                std.fmt.bytesToHex(paste_buffer_id, .lower),
        };
    }

    pub fn deinit(self: *ControlClient) void {
        self.channel.deinit();
        self.viewer.deinit();
    }

    /// Bytes awaiting transport. The slice is invalidated by the next `feed`,
    /// `enqueueCommand`, `enqueueCommandGroup`, `sendPaneInput`,
    /// `sendPaneInputTracked`, `pastePane`, `refreshPane`,
    /// `refreshWindowPaneMetadata`, `setClientSize`, `setWindowSize`,
    /// `clearWindowSize`, or `consumeOutbound` call.
    pub fn outboundBytes(self: *const ControlClient) []const u8 {
        if (self.state != .active) return &.{};
        return self.channel.outboundBytes();
    }

    pub fn consumeOutbound(
        self: *ControlClient,
        n: usize,
    ) channel_pkg.Channel.ConsumeError!void {
        return self.channel.consumeOutbound(n);
    }

    /// Borrow the canonical session name. The slice remains valid until the
    /// next `feed` call or `deinit`. Serialize this read with all other
    /// ControlClient calls.
    pub fn sessionName(self: *const ControlClient) []const u8 {
        return self.viewer.session_name;
    }

    /// Return the canonical hydration phase for `pane_id`, or null if that
    /// pane is unknown. Serialize this read with all other ControlClient calls.
    pub fn panePhase(
        self: *const ControlClient,
        pane_id: usize,
    ) ?PanePhase {
        return (self.paneInfo(pane_id) orelse return null).phase;
    }

    /// Borrow topology state for `pane_id`. String values remain valid until
    /// the next serialized client operation.
    pub fn paneInfo(
        self: *const ControlClient,
        pane_id: usize,
    ) ?PaneInfo {
        const pane = self.viewer.panes.get(pane_id) orelse return null;
        return .{
            .terminal = pane.rect(),
            .phase = switch (pane.phase) {
                .initial_hydrating => .hydrating,

                // A recapture replaces the contents only once complete.
                .refresh_pausing, .refreshing, .live => .live,
            },
            .current_command = pane.current_command,
            .current_path = pane.current_path,
        };
    }

    /// Retain the canonical terminal for `pane_id`, or return null if that
    /// pane is unknown. Serialize this lookup with other ControlClient calls.
    /// The caller must release the returned owner. It may outlive the pane and
    /// this client; every Terminal access must hold the owner's mutex.
    pub fn retainPaneTerminal(
        self: *ControlClient,
        pane_id: usize,
    ) ?*SharedTerminal {
        const pane = self.viewer.panes.get(pane_id) orelse return null;
        return pane.retainTerminal();
    }

    /// End `pane_id`'s render hold (see `Viewer.PaneChange.render_hold`), or
    /// return false if that pane is unknown. The host calls this when a hold
    /// outlasts its timeout, then wakes the pane's renderer. Serialize this
    /// call with other ControlClient calls.
    pub fn endRenderHold(self: *ControlClient, pane_id: usize) bool {
        const pane = self.viewer.panes.get(pane_id) orelse return false;
        pane.endRenderHold();
        return true;
    }

    /// Rehydrate one live pane into its existing canonical terminal. This does
    /// not select, zoom, or otherwise change tmux presentation. The host may
    /// enqueue those commands immediately before this call; Channel preserves
    /// that outbound order without requiring an intervening transport write.
    /// Successful submission moves the pane to `hydrating` synchronously. Its
    /// next pane-changed action is the deterministic live completion.
    pub fn refreshPane(
        self: *ControlClient,
        pane_id: usize,
    ) Error!void {
        try self.validateCommandAdmission();

        const Submitter = struct {
            channel: *channel_pkg.Channel,

            pub fn submitPaneRefresh(
                value: @This(),
                members: []const []const u8,
            ) channel_pkg.Channel.EnqueueError!void {
                try value.channel.enqueueCommandGroupFrom(
                    .viewer,
                    members,
                    null,
                );
            }
        };
        try self.viewer.refreshPane(pane_id, Submitter{
            .channel = &self.channel,
        });
    }

    /// Resize the control client. Each pane's mirror follows tmux's resize
    /// with tmux's own row rules when the reply arrives; panes it can't
    /// follow exactly are recaptured. While a resize or recapture is in
    /// flight only the newest size is kept and sent afterwards.
    pub fn setClientSize(
        self: *ControlClient,
        client_size: Viewer.ClientSize,
    ) Error!void {
        try self.validateCommandAdmission();
        try self.viewer.setClientSize(client_size, ResizeSubmitter{
            .channel = &self.channel,
        });
    }

    /// Size one window with tmux's own window size, which tmux keeps for
    /// it whatever the client's size until it's cleared; a size on another
    /// window is cleared in the same write. Each pane's mirror follows the
    /// resize as it does a client resize. While a resize or recapture is in
    /// flight only the newest request is kept and sent afterwards. From
    /// tmux 3.3.
    pub fn setWindowSize(
        self: *ControlClient,
        window_id: usize,
        window_size: Viewer.ClientSize,
    ) Error!void {
        try self.validateCommandAdmission();
        try self.viewer.setWindowSize(window_id, window_size, ResizeSubmitter{
            .channel = &self.channel,
        });
    }

    /// Clear the window size `setWindowSize` set.
    pub fn clearWindowSize(self: *ControlClient) Error!void {
        try self.validateCommandAdmission();
        try self.viewer.clearWindowSize(ResizeSubmitter{
            .channel = &self.channel,
        });
    }

    const ResizeSubmitter = struct {
        channel: *channel_pkg.Channel,

        pub fn submitClientResize(
            value: @This(),
            members: []const []const u8,
        ) channel_pkg.Channel.EnqueueError!void {
            try value.channel.enqueueCommandGroupFrom(
                .viewer,
                members,
                null,
            );
        }
    };

    /// Refresh current command and path metadata for every pane in one window.
    /// This enqueues one list-panes command and does not capture or rehydrate
    /// terminal contents.
    pub fn refreshWindowPaneMetadata(
        self: *ControlClient,
        window_id: usize,
    ) Error!void {
        try self.validateCommandAdmission();

        const Submitter = struct {
            channel: *channel_pkg.Channel,

            pub fn submitPaneMetadataRefresh(
                value: @This(),
                command: []const u8,
            ) channel_pkg.Channel.EnqueueError!void {
                _ = try value.channel.enqueueCommandFrom(.viewer, command);
            }
        };
        try self.viewer.refreshWindowPaneMetadata(window_id, Submitter{
            .channel = &self.channel,
        });
    }

    /// Send already-encoded terminal bytes to one known pane as an independent
    /// tmux command. Empty input validates admission and pane identity but
    /// emits no command. Terminal-mode encoding remains the host's concern.
    pub fn sendPaneInput(
        self: *ControlClient,
        pane_id: usize,
        bytes: []const u8,
    ) Error!void {
        try self.validateCommandAdmission();
        if (self.channel.state == .handshake) return error.NotReady;
        if (!self.viewer.panes.contains(pane_id)) return error.PaneUnknown;
        if (bytes.len == 0) return;

        _ = try self.enqueuePaneInput(.input, pane_id, bytes);
    }

    /// Send already-encoded terminal bytes to one known pane and return the
    /// token that identifies this exact command's eventual completion.
    pub fn sendPaneInputTracked(
        self: *ControlClient,
        pane_id: usize,
        bytes: []const u8,
    ) Error!channel_pkg.CommandToken {
        try self.validateCommandAdmission();
        if (self.channel.state == .handshake) return error.NotReady;
        if (!self.viewer.panes.contains(pane_id)) return error.PaneUnknown;
        if (bytes.len == 0) return error.InvalidInput;

        return self.enqueuePaneInput(.host, pane_id, bytes);
    }

    /// Paste nonempty UTF-8 text into one known pane the way tmux pastes a
    /// buffer, and return the token that completes when tmux has run the
    /// paste. tmux knows the pane's modes: it wraps the text in a bracketed
    /// paste when the pane's program asked for one, and either way sends
    /// each line feed as a carriage return, so a CRLF line end is sent to
    /// tmux as one line feed and reaches the program as one carriage
    /// return. Bytes that are unsafe in a paste are replaced as they are
    /// for any other pasted text.
    ///
    /// A pane whose program has exited, whose input is turned off, or that
    /// has gone, takes no text, as typing into it takes none. tmux checks
    /// that itself as it runs the paste. From tmux 3.2 the token fails
    /// when tmux made no paste into the pane: for one of those, or because
    /// tmux refused the paste. tmux 3.1 gives that answer to no command,
    /// so there the token completes all the same.
    ///
    /// The paste goes where typing into the pane would. A pane in a mode
    /// takes no input, so the pane leaves its mode first; and the panes
    /// tmux copies this pane's input to (synchronize-panes) are pasted into
    /// as well. Everything the paste takes is queued here, in one piece and
    /// in order, so whatever is queued after it reaches tmux after all of
    /// it: input sent next, with no wait for the token, reaches panes that
    /// have the text.
    ///
    /// The other panes are those of the pane's window as its layout was
    /// last reported. tmux pastes into each only if it would copy the
    /// pane's input to it when it gets there.
    pub fn pastePane(
        self: *ControlClient,
        pane_id: usize,
        bytes: []const u8,
    ) Error!channel_pkg.CommandToken {
        try self.validateCommandAdmission();
        if (self.channel.state == .handshake) return error.NotReady;
        if (!self.viewer.panes.contains(pane_id)) return error.PaneUnknown;
        if (bytes.len == 0 or !std.unicode.utf8ValidateSlice(bytes)) {
            return error.InvalidInput;
        }

        // The commands are copied into the channel as they are queued.
        var arena_state: std.heap.ArenaAllocator = .init(self.channel.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // The body of a bracketed paste: tmux adds the frame, or converts
        // the line feeds, once it has the buffer. A CRLF's own carriage
        // return beside the one tmux makes of its line feed would be a
        // second line end.
        const body = try arena.alloc(
            u8,
            std.mem.replacementSize(u8, bytes, "\r\n", "\n"),
        );
        _ = std.mem.replace(u8, bytes, "\r\n", "\n", body);
        _ = paste.encode(body, .{ .bracketed = true });

        const buffer: []const u8 = &self.paste_buffer;
        const set_prefix = "set-buffer -b ";
        const payload_prefix = " -- \"";
        var set_len: usize = set_prefix.len + buffer.len +
            payload_prefix.len + 1;
        for (body) |byte| {
            const width: usize = if (quotedByteNeedsEscape(byte)) 4 else 1;
            set_len = std.math.add(usize, set_len, width) catch
                return error.OutOfMemory;
        }
        var set_buffer: std.ArrayList(u8) = try .initCapacity(arena, set_len);
        set_buffer.appendSliceAssumeCapacity(set_prefix);
        set_buffer.appendSliceAssumeCapacity(buffer);
        set_buffer.appendSliceAssumeCapacity(payload_prefix);
        for (body) |byte| {
            if (quotedByteNeedsEscape(byte)) {
                set_buffer.appendSliceAssumeCapacity(&.{
                    '\\',
                    '0' + (byte >> 6),
                    '0' + ((byte >> 3) & 0x07),
                    '0' + (byte & 0x07),
                });
            } else {
                set_buffer.appendAssumeCapacity(byte);
            }
        }
        set_buffer.appendAssumeCapacity('"');

        var others: std.ArrayList(usize) = .empty;
        for (self.viewer.windows.items) |window| {
            try appendLayoutPanes(arena, &others, window.layout);
            if (std.mem.indexOfScalar(usize, others.items, pane_id) != null) break;
            others.clearRetainingCapacity();
        }

        // Standalone commands: each runs whatever the ones before it
        // returned.
        var commands: std.ArrayList(channel_pkg.Channel.Command) = try .initCapacity(
            arena,
            others.items.len + 3,
        );

        commands.appendAssumeCapacity(.{
            .source = .best_effort,
            .text = try std.fmt.allocPrint(arena, "copy-mode -q -t %{d}", .{pane_id}),
        });
        commands.appendAssumeCapacity(.{
            .source = .best_effort,
            .text = set_buffer.items,
        });

        // tmux answers an `if-shell` once, and from tmux 3.2 once more for
        // the command it ran. Before 3.2 that second answer is in a block
        // no command owns, so there a paste that tmux didn't make still
        // completes its token with success.
        const guarded_paste_replies: u32 =
            if (self.viewer.answersCommandsIfShellRuns()) 2 else 1;
        const paste_index = commands.items.len;
        commands.appendAssumeCapacity(.{
            .source = .host,
            .text = try std.fmt.allocPrint(arena, target_paste_format, .{
                .target = pane_id,
                .condition = pane_takes_input,
                .buffer = buffer,
                .pane = pane_id,
            }),
            .replies = guarded_paste_replies,
        });
        for (others.items) |other| {
            if (other == pane_id) continue;
            commands.appendAssumeCapacity(.{
                .source = .best_effort,
                .text = try std.fmt.allocPrint(arena, other_paste_format, .{
                    .target = pane_id,
                    .condition = try std.fmt.allocPrint(arena, copies_input_format, .{
                        .takes = pane_takes_copied_input,
                        .shown = pane_shown,
                        .pane = other,
                    }),
                    .buffer = buffer,
                    .pane = other,
                }),
                .replies = guarded_paste_replies,
            });
        }
        commands.appendAssumeCapacity(.{
            .source = .best_effort,
            .text = try std.fmt.allocPrint(arena, "delete-buffer -b {s}", .{buffer}),
        });

        const tokens = try arena.alloc(channel_pkg.CommandToken, commands.items.len);
        try self.channel.enqueueCommands(commands.items, tokens);
        return tokens[paste_index];
    }

    /// Append the panes of `layout`, in its order.
    fn appendLayoutPanes(
        alloc: Allocator,
        panes: *std.ArrayList(usize),
        layout: Layout,
    ) Allocator.Error!void {
        switch (layout.content) {
            .pane => |id| try panes.append(alloc, id),
            .horizontal, .vertical => |children| for (children) |child| {
                try appendLayoutPanes(alloc, panes, child);
            },
        }
    }

    fn enqueuePaneInput(
        self: *ControlClient,
        source: channel_pkg.CommandSource,
        pane_id: usize,
        bytes: []const u8,
    ) Error!channel_pkg.CommandToken {
        const prefix = "send-keys -H -t %";
        var id_buffer: [32]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buffer, "{d}", .{pane_id}) catch
            unreachable;
        const encoded_len = std.math.mul(usize, bytes.len, 3) catch
            return error.OutOfMemory;
        const command_len = std.math.add(
            usize,
            prefix.len + id.len,
            encoded_len,
        ) catch return error.OutOfMemory;

        // Normal key sequences stay entirely on the stack. Larger payloads
        // use one temporary allocation solely to preserve one atomic Channel
        // command; Channel remains the only owner of queued outbound bytes.
        var stack: [256]u8 = undefined;
        const heap = command_len > stack.len;
        const command = if (heap)
            try self.channel.alloc.alloc(u8, command_len)
        else
            stack[0..command_len];
        defer if (heap) self.channel.alloc.free(command);

        var offset: usize = 0;
        @memcpy(command[offset..][0..prefix.len], prefix);
        offset += prefix.len;
        @memcpy(command[offset..][0..id.len], id);
        offset += id.len;
        const hex = "0123456789abcdef";
        for (bytes) |byte| {
            command[offset] = ' ';
            command[offset + 1] = hex[byte >> 4];
            command[offset + 2] = hex[byte & 0x0f];
            offset += 3;
        }
        std.debug.assert(offset == command.len);

        return self.channel.enqueueCommandFrom(source, command);
    }

    /// Bytes escaped as octal inside a double-quoted tmux argument, per
    /// tmux(1) PARSING SYNTAX: inside double quotes tmux still replaces
    /// `$VAR`, expands a leading `~`, and decodes `\` escapes, and a raw `"`
    /// would terminate the argument. Control bytes and DEL are escaped
    /// because quoted strings cannot span lines and the control channel is
    /// newline-delimited. Everything else is literal in double quotes,
    /// including `;` and `#{...}`, which deliberately pass through unescaped.
    fn quotedByteNeedsEscape(byte: u8) bool {
        return byte < 0x20 or byte == 0x7f or
            byte == '\\' or byte == '"' or byte == '$' or byte == '~';
    }

    /// Submit one standalone command as its own newline-delimited group.
    /// The returned token later identifies its host completion.
    pub fn enqueueCommand(
        self: *ControlClient,
        text: []const u8,
    ) Error!channel_pkg.CommandToken {
        try self.validateCommandAdmission();
        return self.channel.enqueueCommand(text);
    }

    /// Submit one standalone command (`members.len == 1`) or one
    /// semicolon-dependent command group. Repeated calls are independent
    /// newline groups and share Channel's contiguous outbound buffer. One
    /// token is returned per member and later identifies its host completion.
    pub fn enqueueCommandGroup(
        self: *ControlClient,
        members: []const []const u8,
        tokens_out: []channel_pkg.CommandToken,
    ) Error!void {
        try self.validateCommandAdmission();
        if (tokens_out.len != members.len) return error.InvalidTokenCount;
        if (members.len == 0) return error.InvalidCommand;

        try self.channel.enqueueCommandGroup(members, tokens_out);
    }

    fn validateCommandAdmission(
        self: *const ControlClient,
    ) error{ ChannelClosed, ClientFailed }!void {
        switch (self.state) {
            .active => {},
            .closed => return error.ChannelClosed,
            .failed => return error.ClientFailed,
        }
    }

    /// Process bytes received from a tmux control-mode connection.
    ///
    /// The handler must provide `controlClientAction(Action)`. It is called
    /// synchronously for each non-command Viewer action. Borrowed payloads are
    /// valid only during that callback.
    pub fn feed(
        self: *ControlClient,
        bytes: []const u8,
        handler: anytype,
    ) Error!void {
        switch (self.state) {
            .active => {},
            .closed => return,
            .failed => return error.ClientFailed,
        }

        var event_handler: EventHandler(@TypeOf(handler)) = .{
            .client = self,
            .host = handler,
        };
        self.channel.feed(bytes, &event_handler) catch |err| {
            self.state = .failed;
            return err;
        };
        if (event_handler.err) |err| {
            self.state = .failed;
            handler.controlClientAction(.{ .exit = .client_failure });
            return err;
        }
    }

    fn EventHandler(comptime Host: type) type {
        return struct {
            const Self = @This();

            client: *ControlClient,
            host: Host,
            err: ?Error = null,

            pub fn channelEvent(self: *Self, event: channel_pkg.Event) void {
                if (self.err != null or self.client.state != .active) return;
                self.handleEvent(event) catch |err| {
                    self.err = err;
                };
            }

            fn handleEvent(
                self: *Self,
                event: channel_pkg.Event,
            ) Error!void {
                switch (event) {
                    .handshake_ok => try self.handleViewer(.handshake_ok),
                    .notification => |notification| switch (notification) {
                        .paste_buffer_changed => |buffer| self.readCopy(buffer.name),
                        else => try self.handleViewer(.{ .tmux = notification }),
                    },
                    .command_ok => |command| try self.handleCommandCompletion(
                        command.token,
                        command.source,
                        .{ .success = command.body },
                        .{ .success = command.body },
                    ),
                    .command_failed => |command| switch (command.failure) {
                        // Channel emits these immediately before its terminal
                        // event. The terminal event closes Viewer exactly once;
                        // it is not a tmux command rejection.
                        .channel_closed => {},
                        .error_block => |body| try self.handleCommandCompletion(
                            command.token,
                            command.source,
                            .failure,
                            .{ .error_block = body },
                        ),
                        .skipped_after_error => |cause| try self.handleCommandCompletion(
                            command.token,
                            command.source,
                            .skipped,
                            .{ .skipped_after_error = cause },
                        ),
                        // The host gets no reply to use, so for it the
                        // command failed.
                        .reply_too_large => |head| try self.handleCommandCompletion(
                            command.token,
                            command.source,
                            .{ .too_large = head },
                            .{ .error_block = "reply too large" },
                        ),
                    },
                    .exited => |detail| try self.handleViewer(.{ .tmux = .{
                        .exit = detail,
                    } }),
                    .aborted => self.emitHost(.{ .exit = .client_failure }),
                }
            }

            fn handleCommandCompletion(
                self: *Self,
                token: channel_pkg.CommandToken,
                source: channel_pkg.CommandSource,
                viewer_completion: Viewer.CommandCompletion,
                host_result: CommandCompletion.Result,
            ) Error!void {
                switch (source) {
                    .viewer => try self.handleViewer(.{
                        .command_complete = viewer_completion,
                    }),
                    .host => self.emitHost(.{ .command_complete = .{
                        .token = token,
                        .result = host_result,
                    } }),
                    .input => switch (host_result) {
                        .success => {},
                        .error_block => |body| self.emitHost(.{
                            .input_failed = body,
                        }),
                        // Input is admitted only through sendPaneInput as a
                        // standalone newline group, so it has no skipped
                        // group members.
                        .skipped_after_error => unreachable,
                    },
                    .best_effort => {},
                    .copy => switch (host_result) {
                        .success => |text| if (text.len > 0) self.emitHost(.{
                            .copied = text,
                        }),
                        // The buffer was gone before tmux ran the read, or
                        // holds more than a reply may.
                        .error_block, .skipped_after_error => {},
                    },
                }
            }

            /// Asks tmux for the buffer it said was set. Only tmux 3.4 and
            /// later say so, and they answer `show-buffer` with the text as
            /// it is. A read that can't be queued copies nothing: the
            /// session doesn't depend on it.
            fn readCopy(self: *Self, name: []const u8) void {
                var command: [64]u8 = undefined;
                const text = std.fmt.bufPrint(
                    &command,
                    "show-buffer -b {s}",
                    .{name},
                ) catch return;
                _ = self.client.channel.enqueueCommandFrom(.copy, text) catch {};
            }

            fn handleViewer(
                self: *Self,
                input: Viewer.Input,
            ) Error!void {
                const viewer = &self.client.viewer;
                for (viewer.next(input)) |action| switch (action) {
                    .command => |group| try self.enqueueGroup(group),
                    .exit => |reason| self.emitHost(.{ .exit = reason }),
                    .windows => |windows| {
                        // The host reads each pane's rectangle from this
                        // topology.
                        viewer.markRectsReported();
                        self.emitHost(.{ .windows = windows });
                    },
                    .pane_changed => |change| self.emitHost(.{
                        .pane_changed = change,
                    }),
                };

                // A pane's rectangle is part of the topology the host holds.
                // tmux's state for a pane, a resize's samples, a recapture
                // and the program's switch between screens change it without
                // a layout change.
                if (viewer.takePaneRectChanges() and self.client.state != .closed) {
                    self.emitHost(.{ .windows = viewer.windows.items });
                }

                // A program in the current window copied, in the output
                // just fed or in output replayed after a recapture.
                if (viewer.takeCopy()) |text| {
                    defer viewer.alloc.free(text);
                    if (self.client.state != .closed) self.emitHost(.{ .copied = text });
                }
            }

            fn emitHost(self: *Self, action: Action) void {
                if (action == .exit) self.client.state = .closed;
                self.host.controlClientAction(action);
            }

            fn enqueueGroup(
                self: *Self,
                group: Viewer.CommandGroup,
            ) Error!void {
                assertValidGroup(group);
                if (group.members.len == 1) {
                    _ = try self.client.channel.enqueueCommandFrom(
                        .viewer,
                        group.members[0],
                    );
                    return;
                }

                try self.client.channel.enqueueCommandGroupFrom(
                    .viewer,
                    group.members,
                    null,
                );
            }

            fn assertValidGroup(group: Viewer.CommandGroup) void {
                std.debug.assert(group.members.len > 0);
                for (group.members) |member| {
                    std.debug.assert(member.len > 0);
                    std.debug.assert(std.mem.indexOfAny(u8, member, "\r\n") == null);
                }
            }
        };
    }
};

const TestActions = struct {
    records: std.ArrayList(Recorded) = .empty,
    exit_reason: ?std.meta.Tag(ControlClient.ExitReason) = null,
    exit_detail: [128]u8 = undefined,
    exit_detail_len: usize = 0,
    input_failure_body: [128]u8 = undefined,
    input_failure_len: usize = 0,
    copied_text: [128]u8 = undefined,
    copied_len: usize = 0,

    const Recorded = union(enum) {
        exit,
        windows: usize,
        pane_changed: usize,
        command_success: channel_pkg.CommandToken,
        command_error: channel_pkg.CommandToken,
        command_skipped: struct {
            token: channel_pkg.CommandToken,
            cause: channel_pkg.CommandToken,
        },
        input_failed,
        copied,
    };

    fn deinit(self: *TestActions) void {
        self.records.deinit(std.testing.allocator);
    }

    pub fn controlClientAction(
        self: *TestActions,
        action: ControlClient.Action,
    ) void {
        const recorded: Recorded = switch (action) {
            .exit => |reason| exit: {
                self.exit_reason = std.meta.activeTag(reason);
                const detail: []const u8 = switch (reason) {
                    .server_exit, .unsupported_version => |value| value,
                    .client_failure => &.{},
                };
                if (detail.len > self.exit_detail.len) {
                    @panic("exit detail too long");
                }
                @memcpy(self.exit_detail[0..detail.len], detail);
                self.exit_detail_len = detail.len;
                break :exit .exit;
            },
            .windows => |windows| .{ .windows = windows.len },
            .pane_changed => |change| .{ .pane_changed = change.pane_id },
            .command_complete => |completion| switch (completion.result) {
                .success => .{ .command_success = completion.token },
                .error_block => .{ .command_error = completion.token },
                .skipped_after_error => |cause| .{ .command_skipped = .{
                    .token = completion.token,
                    .cause = cause,
                } },
            },
            .input_failed => |body| input_failed: {
                if (body.len > self.input_failure_body.len) {
                    @panic("input failure body too long");
                }
                @memcpy(self.input_failure_body[0..body.len], body);
                self.input_failure_len = body.len;
                break :input_failed .input_failed;
            },
            .copied => |text| copied: {
                if (text.len > self.copied_text.len) @panic("copied text too long");
                @memcpy(self.copied_text[0..text.len], text);
                self.copied_len = text.len;
                break :copied .copied;
            },
        };
        self.records.append(std.testing.allocator, recorded) catch @panic("OOM");
    }
};

fn openReadyTestClient(
    client: *ControlClient,
    actions: *TestActions,
) !void {
    try openPaneTestClient(client, actions);
}

fn openHydratingPaneTestClient(
    client: *ControlClient,
    actions: *TestActions,
) !void {
    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 2 2 1\n3.1\n%end 2 2 1\n" ++
            "%begin 3 3 1\n" ++
            "$42 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell\n" ++
            "%end 3 3 1\n",
        actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    actions.records.clearRetainingCapacity();
    actions.input_failure_len = 0;
}

fn openPaneTestClient(
    client: *ControlClient,
    actions: *TestActions,
) !void {
    try openHydratingPaneTestClient(client, actions);
    try client.feed(
        "%begin 4 4 1\n%end 4 4 1\n" ++
            "%begin 5 5 1\n%end 5 5 1\n" ++
            "%begin 6 6 1\n%end 6 6 1\n" ++
            "%begin 7 7 1\n%end 7 7 1\n" ++
            "%begin 8 8 1\n%end 8 8 1\n",
        actions,
    );
    actions.records.clearRetainingCapacity();
    actions.input_failure_len = 0;
}

test "control client sends startup commands before either response" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        &actions,
    );
    try testing.expectEqual(0, actions.records.items.len);
    try testing.expectEqualStrings(
        "display-message -p '#{version}'\n" ++
            "list-windows -F '#{session_id} #{window_id} #{window_active} #{pane_id} #{window_width} #{window_height} #{window_layout} #{window_visible_layout} #{window_name}'\n",
        client.outboundBytes(),
    );
}

test "control client reports initial size between version and topology" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{
        .initial_client_size = .{ .columns = 117, .rows = 41 },
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        &actions,
    );
    try testing.expectEqualStrings(
        "display-message -p '#{version}'\n" ++
            "refresh-client -C 117x41\n" ++
            "list-windows -F '#{session_id} #{window_id} #{window_active} #{pane_id} #{window_width} #{window_height} #{window_layout} #{window_visible_layout} #{window_name}'\n",
        client.outboundBytes(),
    );
    try testing.expectEqual(3, client.viewer.sent_command_count);

    try client.feed(
        "%begin 2 2 1\n3.1\n%end 2 2 1\n" ++
            "%begin 3 3 1\n%end 3 3 1\n" ++
            "%begin 4 4 1\n" ++
            "$42 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell\n" ++
            "%end 4 4 1\n",
        &actions,
    );
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .windows);

    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 5 5 1\n%end 5 5 1\n" ++
            "%begin 6 6 1\n%end 6 6 1\n" ++
            "%begin 7 7 1\n%end 7 7 1\n" ++
            "%begin 8 8 1\n%end 8 8 1\n" ++
            "%begin 9 9 1\n%end 9 9 1\n",
        &actions,
    );
    try testing.expectEqual(0, client.viewer.sent_command_count);
    try testing.expect(client.viewer.command_queue.empty());
}

test "control client size error stays in Viewer FIFO" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{
        .initial_client_size = .{ .columns = 117, .rows = 41 },
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        &actions,
    );
    const host_token = try client.enqueueCommand("display-message -p host");
    try client.feed(
        "%begin 2 2 1\n3.1\n%end 2 2 1\n" ++
            "%begin 3 3 1\ninvalid size\n%error 3 3 1\n",
        &actions,
    );

    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .exit);
    try testing.expectEqual(
        std.meta.Tag(ControlClient.ExitReason).client_failure,
        actions.exit_reason.?,
    );
    try testing.expectEqual(0, actions.exit_detail_len);
    try testing.expectEqual(1, client.viewer.sent_command_count);
    try testing.expectEqual(1, client.viewer.command_queue.len());
    var pending = client.channel.pending.iterator(.forward);
    try testing.expectEqual(channel_pkg.CommandSource.viewer, pending.next().?.source);
    const host = pending.next().?;
    try testing.expectEqual(channel_pkg.CommandSource.host, host.source);
    try testing.expectEqual(host_token, host.token);
    try testing.expect(pending.next() == null);
}

test "control client owns and replaces session name" {
    const testing = std.testing;
    var tracking = testing.FailingAllocator.init(testing.allocator, .{});

    var client = try ControlClient.init(testing.io, tracking.allocator(), .{});
    var client_live = true;
    defer if (client_live) client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openReadyTestClient(&client, &actions);

    // Opening the ready client reused the parser storage that supplied the
    // borrowed notification name.
    try testing.expectEqualStrings("main", client.sessionName());

    try client.feed("%session-changed $43 replacement\n", &actions);

    try testing.expectEqualStrings("replacement", client.sessionName());

    client.deinit();
    client_live = false;
    try testing.expectEqual(tracking.allocated_bytes, tracking.freed_bytes);
}

test "control client hydrates as one group and keeps later command independent" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n" ++
            "%session-changed $42 main\n" ++
            "%begin 2 2 1\n3.5a\n%end 2 2 1\n" ++
            "%begin 3 3 1\n" ++
            "$0 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell\n" ++
            "%end 3 3 1\n" ++
            "%window-add @1\n",
        &actions,
    );

    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .windows);
    const outbound = client.outboundBytes();
    try testing.expectEqual(4, std.mem.count(u8, outbound, " ; "));
    try testing.expect(std.mem.startsWith(u8, outbound, "display-message"));
    try testing.expect(std.mem.containsAtLeast(
        u8,
        outbound,
        1,
        "list-panes -s",
    ));
    try testing.expect(std.mem.endsWith(u8, outbound, "\nlist-windows -F '#{session_id} #{window_id} #{window_active} #{pane_id} #{window_width} #{window_height} #{window_layout} #{window_visible_layout} #{window_name}'\n"));
}

test "control client close notifications produce no outbound work" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    try testing.expectEqualStrings("", client.outboundBytes());
    try client.feed("%window-close @0\n", &actions);
    try testing.expectEqualStrings("", client.outboundBytes());
    try testing.expectEqual(1, client.viewer.windows.items.len);
    try testing.expectEqual(1, client.viewer.panes.count());

    try client.feed(
        "%unlinked-window-close @0\n" ** 4,
        &actions,
    );
    try testing.expectEqualStrings("", client.outboundBytes());
    try testing.expectEqual(0, client.viewer.windows.items.len);
    try testing.expectEqual(0, client.viewer.panes.count());
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .windows);
}

test "control client hydration error skips only its group" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n" ++
            "%session-changed $42 main\n" ++
            "%begin 2 2 1\n3.5a\n%end 2 2 1\n" ++
            "%begin 3 3 1\n" ++
            "$0 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell\n" ++
            "%end 3 3 1\n",
        &actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    actions.records.clearRetainingCapacity();
    var pending_host: [1]channel_pkg.CommandToken = undefined;
    try client.enqueueCommandGroup(&.{"display-message -p pending-host"}, &pending_host);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 4 4 1\n" ++
            "%0;83;44;0;0;off;0;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;43;8,16;VT10x;sh;/tmp\n" ++
            "%end 4 4 1\n" ++
            "%begin 5 5 1\nfailed\n%error 5 5 1\n" ++
            "%begin 6 6 1\npending-host\n%end 6 6 1\n",
        &actions,
    );

    try expectNoExit(&actions);
    const last = actions.records.items[actions.records.items.len - 1];
    try testing.expectEqual(pending_host[0], last.command_success);
    try testing.expectEqual(ControlClient.PanePhase.hydrating, client.panePhase(0).?);
    try testing.expectEqualStrings("list-panes -s -F '#{pane_id}'\n", client.outboundBytes());
}

/// A client attached to tmux 3.5a whose window @0 holds live pane %0 at
/// 100x30, the geometry of the hydration traces below.
fn openTracePaneTestClient(
    client: *ControlClient,
    actions: *TestActions,
) !void {
    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 2 2 1\n3.5a\n%end 2 2 1\n" ++
            "%begin 3 3 1\n" ++
            "$42 @0 1 %0 100 30 a87d,100x30,0,0,0 a87d,100x30,0,0,0 shell\n" ++
            "%end 3 3 1\n",
        actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 4 4 1\n%end 4 4 1\n" ++
            "%begin 5 5 1\n%end 5 5 1\n" ++
            "%begin 6 6 1\n%end 6 6 1\n" ++
            "%begin 7 7 1\n%end 7 7 1\n" ++
            "%begin 8 8 1\n%end 8 8 1\n",
        actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    actions.records.clearRetainingCapacity();
}

fn expectNoExit(actions: *const TestActions) !void {
    for (actions.records.items) |action| try std.testing.expect(action != .exit);
}

/// Replies to the recapture the viewer starts for %0 when a layout change
/// resizes it: the pause, then the paused pane's snapshot group.
fn feedTraceRecapture(client: *ControlClient, actions: *TestActions, first: usize) !void {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (first..first + 7) |n| try writer.print("%begin {d} {d} 1\n%end {d} {d} 1\n", .{ n, n, n, n });
    try client.feed(writer.buffered(), actions);
    try client.consumeOutbound(client.outboundBytes().len);
}

test "control client survives a pane that closes before its hydration runs" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openTracePaneTestClient(&client, &actions);

    // tmux 3.5a, `split-window 'sleep 0.2'` hydrated 300 ms after the pane
    // appeared: both layout changes arrive first, the pane state lists only
    // %0, the capture of %2 is refused and tmux skips the rest of the group.
    try client.feed(
        "%layout-change @0 408b,100x30,0,0[100x15,0,0,0,100x14,0,16,2] 408b,100x30,0,0[100x15,0,0,0,100x14,0,16,2] *\n" ++
            "%layout-change @0 a87d,100x30,0,0,0 a87d,100x30,0,0,0 *\n",
        &actions,
    );
    try testing.expect(std.mem.indexOf(u8, client.outboundBytes(), "-t %2") != null);
    try client.consumeOutbound(client.outboundBytes().len);
    actions.records.clearRetainingCapacity();
    try client.feed(
        "%begin 9 9 1\n%end 9 9 1\n" ++
            "%begin 10 10 1\ncan't find pane: %2\n%error 10 10 1\n",
        &actions,
    );
    try expectNoExit(&actions);
    try testing.expect(client.panePhase(2) == null);
    try testing.expectEqualStrings("", client.outboundBytes());

    try feedTraceRecapture(&client, &actions, 11);
    try expectNoExit(&actions);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);

    const token = try client.enqueueCommand("display-message -p still-alive");
    try client.consumeOutbound(client.outboundBytes().len);
    actions.records.clearRetainingCapacity();
    try client.feed("%begin 18 18 1\nstill-alive\n%end 18 18 1\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqual(token, actions.records.items[0].command_success);
}

test "control client hydrates again a pane tmux still lists after refusing its group" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openTracePaneTestClient(&client, &actions);

    // %1 and %2 appear in one layout change and %1 closes before their group
    // runs: tmux refuses %1 and skips every capture of %2.
    try client.feed(
        "%layout-change @0 d258,100x30,0,0[100x15,0,0,0,100x7,0,16,1,100x6,0,24,2] d258,100x30,0,0[100x15,0,0,0,100x7,0,16,1,100x6,0,24,2] *\n" ++
            "%layout-change @0 9d88,100x30,0,0[100x23,0,0,0,100x6,0,24,2] 9d88,100x30,0,0[100x23,0,0,0,100x6,0,24,2] *\n",
        &actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    actions.records.clearRetainingCapacity();
    try client.feed(
        "%begin 9 9 1\n%end 9 9 1\n" ++
            "%begin 10 10 1\ncan't find pane: %1\n%error 10 10 1\n",
        &actions,
    );
    try expectNoExit(&actions);
    try testing.expect(client.panePhase(1) == null);
    try testing.expectEqual(ControlClient.PanePhase.hydrating, client.panePhase(2).?);
    try testing.expectEqualStrings("list-panes -s -F '#{pane_id}'\n", client.outboundBytes());
    try client.consumeOutbound(client.outboundBytes().len);

    // The recapture of %0 was sent before the recheck; its pause reply comes
    // first.
    try client.feed("%begin 11 11 1\n%end 11 11 1\n", &actions);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 12 12 1\n%0\n%2\n%end 12 12 1\n", &actions);
    try expectNoExit(&actions);
    try testing.expect(std.mem.startsWith(u8, client.outboundBytes(), "list-panes -s -F '#{pane_id};"));
    try testing.expect(std.mem.indexOf(u8, client.outboundBytes(), "capture-pane -p -P -C -t %2") != null);
    try client.consumeOutbound(client.outboundBytes().len);

    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (13..24) |n| try writer.print("%begin {d} {d} 1\n%end {d} {d} 1\n", .{ n, n, n, n });
    try client.feed(writer.buffered(), &actions);
    try expectNoExit(&actions);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(2).?);
}

test "control client ends when tmux keeps listing a pane it refuses" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openTracePaneTestClient(&client, &actions);

    try client.feed(
        "%layout-change @0 408b,100x30,0,0[100x15,0,0,0,100x14,0,16,2] 408b,100x30,0,0[100x15,0,0,0,100x14,0,16,2] *\n",
        &actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    actions.records.clearRetainingCapacity();

    // Refused, listed, hydrated again and refused again: listed after that,
    // the refusal isn't a closed pane.
    try client.feed("%begin 9 9 1\n%end 9 9 1\n%begin 10 10 1\nrefused\n%error 10 10 1\n", &actions);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 11 11 1\n%end 11 11 1\n", &actions);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 12 12 1\n%0\n%2\n%end 12 12 1\n", &actions);
    try client.consumeOutbound(client.outboundBytes().len);

    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (13..19) |n| try writer.print("%begin {d} {d} 1\n%end {d} {d} 1\n", .{ n, n, n, n });
    try client.feed(writer.buffered(), &actions);
    try client.feed("%begin 19 19 1\n%end 19 19 1\n%begin 20 20 1\nrefused\n%error 20 20 1\n", &actions);
    try expectNoExit(&actions);
    try testing.expectEqualStrings("list-panes -s -F '#{pane_id}'\n", client.outboundBytes());
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 21 21 1\n%0\n%2\n%end 21 21 1\n", &actions);

    var exits: usize = 0;
    for (actions.records.items) |action| if (action == .exit) {
        exits += 1;
    };
    try testing.expectEqual(1, exits);
    try testing.expectEqual(.client_failure, actions.exit_reason.?);
}

test "control client hydrates a pane tmux only skipped after other panes closed twice" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openTracePaneTestClient(&client, &actions);

    // tmux 3.5a: a new window brings %1, %2 and %3, top to bottom, hydrated
    // in one group. %1 closes before that group runs and %2 before the retry
    // of %2 and %3, so tmux skips every capture of %3 twice without ever
    // refusing one.
    const state_0 = "%0;100;30;0;0;off;8;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;29;8,16,24,32,40,48,56,64,72,80,88,96;VT10x;bash;/private/tmp";
    const state_3 = "%3;100;30;0;0;off;0;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;29;8,16,24,32,40,48,56,64,72,80,88,96;VT10x;sleep;/private/tmp";
    try client.feed(
        "%window-renamed @0 bash\n%window-add @1\n" ++
            "%layout-change @1 527d,100x30,0,0[100x15,0,0,1,100x7,0,16,2,100x6,0,24,3] 527d,100x30,0,0[100x15,0,0,1,100x7,0,16,2,100x6,0,24,3] \n" ++
            "%layout-change @1 527d,100x30,0,0[100x15,0,0,1,100x7,0,16,2,100x6,0,24,3] 527d,100x30,0,0[100x15,0,0,1,100x7,0,16,2,100x6,0,24,3] \n" ++
            "%window-renamed @1 zsh\n",
        &actions,
    );
    try testing.expect(std.mem.startsWith(u8, client.outboundBytes(), "list-windows "));
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 1792879758 286 1\n" ++
            "$42 @0 1 %0 100 30 a87d,100x30,0,0,0 a87d,100x30,0,0,0 bash\n" ++
            "$42 @1 0 %1 100 30 527d,100x30,0,0[100x15,0,0,1,100x7,0,16,2,100x6,0,24,3] 527d,100x30,0,0[100x15,0,0,1,100x7,0,16,2,100x6,0,24,3] zsh\n" ++
            "%end 1792879758 286 1\n",
        &actions,
    );
    const first = client.outboundBytes();
    try testing.expect(std.mem.indexOf(u8, first, "-t %1 ;").? < std.mem.indexOf(u8, first, "-t %2 ;").?);
    try testing.expect(std.mem.indexOf(u8, first, "-t %2 ;").? < std.mem.indexOf(u8, first, "-t %3 ;").?);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%layout-change @1 1d91,100x30,0,0[100x23,0,0,2,100x6,0,24,3] 1d91,100x30,0,0[100x23,0,0,2,100x6,0,24,3] \n" ++
            "%window-pane-changed @1 %2\n%window-renamed @1 sleep\n" ++
            "%begin 1792879759 292 1\n" ++ state_0 ++ "\n" ++
            "%2;100;23;0;0;off;0;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;22;8,16,24,32,40,48,56,64,72,80,88,96;VT10x;sleep;/private/tmp\n" ++
            "%3;100;6;0;0;off;0;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;5;8,16,24,32,40,48,56,64,72,80,88,96;VT10x;sleep;/private/tmp\n" ++
            "%end 1792879759 292 1\n" ++
            "%begin 1792879759 293 1\ncan't find pane: %1\n%error 1792879759 293 1\n",
        &actions,
    );
    try expectNoExit(&actions);
    try testing.expectEqualStrings("list-panes -s -F '#{pane_id}'\n", client.outboundBytes());
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 1792879759 294 1\n%0\n%2\n%3\n%end 1792879759 294 1\n", &actions);
    const retry = client.outboundBytes();
    try testing.expect(std.mem.indexOf(u8, retry, "-t %2 ;").? < std.mem.indexOf(u8, retry, "-t %3 ;").?);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%layout-change @1 a880,100x30,0,0,3 a880,100x30,0,0,3 \n%window-pane-changed @1 %3\n" ++
            "%begin 1792879760 299 1\n" ++ state_0 ++ "\n" ++ state_3 ++ "\n%end 1792879760 299 1\n" ++
            "%begin 1792879760 300 1\ncan't find pane: %2\n%error 1792879760 300 1\n",
        &actions,
    );
    try expectNoExit(&actions);
    try testing.expectEqualStrings("list-panes -s -F '#{pane_id}'\n", client.outboundBytes());
    try client.consumeOutbound(client.outboundBytes().len);

    // tmux still lists %3. It never refused it, so it's hydrated again.
    try client.feed("%begin 1792879761 301 1\n%0\n%3\n%end 1792879761 301 1\n", &actions);
    try expectNoExit(&actions);
    try testing.expect(std.mem.indexOf(u8, client.outboundBytes(), "capture-pane -p -P -C -t %3\n") != null);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 1792879761 302 1\n" ++ state_0 ++ "\n" ++ state_3 ++ "\n%end 1792879761 302 1\n" ++
            "%begin 1792879761 303 1\n\n%end 1792879761 303 1\n" ++
            "%begin 1792879761 304 1\n\n%end 1792879761 304 1\n" ++
            "%begin 1792879761 305 1\n" ++ "\n" ** 30 ++ "%end 1792879761 305 1\n" ++
            "%begin 1792879761 306 1\n\n%end 1792879761 306 1\n",
        &actions,
    );
    try expectNoExit(&actions);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(3).?);
}

test "control client server block cannot consume a Viewer command" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n" ++
            "%session-changed $42 main\n" ++
            "%begin 2 2 0\nserver\n%end 2 2 0\n",
        &actions,
    );
    try testing.expectEqual(2, client.viewer.sent_command_count);

    try client.feed(
        "%begin 3 3 1\n3.5a\n%end 3 3 1\n",
        &actions,
    );
    try testing.expectEqualStrings("3.5a", client.viewer.tmux_version);
    try testing.expectEqual(1, client.viewer.sent_command_count);
}

test "control client forwards partial outbound consumption" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        &actions,
    );

    const prefix_len = "display-message".len;
    const expected = try testing.allocator.dupe(u8, client.outboundBytes()[prefix_len..]);
    defer testing.allocator.free(expected);
    try client.consumeOutbound(prefix_len);
    try testing.expectEqualStrings(expected, client.outboundBytes());
    try testing.expectError(
        error.InvalidByteCount,
        client.consumeOutbound(client.outboundBytes().len + 1),
    );
}

test "control client emits borrowed server exit detail once" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed("%exit detached\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .exit);
    try testing.expectEqual(
        std.meta.Tag(ControlClient.ExitReason).server_exit,
        actions.exit_reason.?,
    );
    try testing.expectEqualStrings(
        "detached",
        actions.exit_detail[0..actions.exit_detail_len],
    );

    try client.feed("%exit again\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
}

test "control client closes without rejecting pending viewer commands" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        &actions,
    );
    try testing.expectEqual(2, client.viewer.sent_command_count);

    try client.feed("%exit detached\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .exit);
    try testing.expectEqual(2, client.viewer.sent_command_count);
}

test "control client enqueue failure is terminal" {
    const testing = std.testing;
    const input = "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n";
    var observed_enqueue_failure = false;

    for (0..64) |fail_index| {
        var failing = testing.FailingAllocator.init(
            testing.allocator,
            .{ .fail_index = fail_index },
        );
        var client = ControlClient.init(testing.io, failing.allocator(), .{}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer client.deinit();
        var actions: TestActions = .{};
        defer actions.deinit();

        client.feed(input, &actions) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(1, actions.records.items.len);
            try testing.expect(actions.records.items[0] == .exit);
            try testing.expectEqual(
                std.meta.Tag(ControlClient.ExitReason).client_failure,
                actions.exit_reason.?,
            );
            try testing.expectError(
                error.ClientFailed,
                client.feed("%exit\n", &actions),
            );
            observed_enqueue_failure = true;
            break;
        };
    }

    try testing.expect(observed_enqueue_failure);
}

test "control client malformed stream exits" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed("x", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .exit);
    try testing.expectEqual(
        std.meta.Tag(ControlClient.ExitReason).client_failure,
        actions.exit_reason.?,
    );
    try client.feed("%", &actions);
    try testing.expectEqual(1, actions.records.items.len);
}

test "control client reports unsupported tmux version detail" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        &actions,
    );
    try client.feed("%begin 2 2 1\n3.0a\n%end 2 2 1\n", &actions);

    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .exit);
    try testing.expectEqual(
        std.meta.Tag(ControlClient.ExitReason).unsupported_version,
        actions.exit_reason.?,
    );
    try testing.expectEqualStrings(
        "3.0a",
        actions.exit_detail[0..actions.exit_detail_len],
    );
}

test "control client exposes pane phase and retained terminal lifetime" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    var client_live = true;
    defer if (client_live) client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try testing.expect(client.panePhase(99) == null);
    try testing.expect(client.retainPaneTerminal(99) == null);

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n" ++
            "%session-changed $42 main\n" ++
            "%begin 2 2 1\n3.5a\n%end 2 2 1\n" ++
            "%begin 3 3 1\n" ++
            "$0 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell\n" ++
            "%end 3 3 1\n",
        &actions,
    );
    try testing.expectEqual(
        ControlClient.PanePhase.hydrating,
        client.panePhase(0).?,
    );

    try client.feed(
        "%begin 4 4 1\n%end 4 4 1\n" ++
            "%begin 5 5 1\n%end 5 5 1\n" ++
            "%begin 6 6 1\n%end 6 6 1\n" ++
            "%begin 7 7 1\n%end 7 7 1\n" ++
            "%begin 8 8 1\n%end 8 8 1\n",
        &actions,
    );
    try testing.expectEqual(
        ControlClient.PanePhase.live,
        client.panePhase(0).?,
    );

    const retained = client.retainPaneTerminal(0).?;
    const same_terminal = client.retainPaneTerminal(0).?;
    try testing.expectEqual(retained, same_terminal);
    try testing.expectEqual(&retained.terminal, &same_terminal.terminal);
    same_terminal.release();

    client.deinit();
    client_live = false;
    defer retained.release();

    retained.mutex.lockUncancelable(retained.terminal.io());
    defer retained.mutex.unlock(retained.terminal.io());
    try testing.expectEqual(83, retained.terminal.cols);
    try testing.expectEqual(44, retained.terminal.rows);
    try retained.terminal.printString("alive");
    const contents = try retained.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("alive", contents);
}

test "control client pane refresh admission and command order" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try testing.expectError(error.NotReady, client.refreshPane(0));
    try openHydratingPaneTestClient(&client, &actions);
    try testing.expectError(error.NotReady, client.refreshPane(0));
    try testing.expectError(error.PaneUnknown, client.refreshPane(99));

    try client.feed(
        "%begin 4 4 1\n%end 4 4 1\n" ++
            "%begin 5 5 1\n%end 5 5 1\n" ++
            "%begin 6 6 1\n%end 6 6 1\n" ++
            "%begin 7 7 1\n%end 7 7 1\n" ++
            "%begin 8 8 1\n%end 8 8 1\n",
        &actions,
    );
    actions.records.clearRetainingCapacity();

    _ = try client.enqueueCommand("select-pane -Z -t %0");
    try client.refreshPane(0);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);
    try testing.expectError(error.NotReady, client.refreshPane(0));

    const outbound = client.outboundBytes();
    try testing.expect(std.mem.startsWith(
        u8,
        outbound,
        "select-pane -Z -t %0\ndisplay-message -p -t %0 -F ",
    ));
    const state_index = std.mem.indexOf(
        u8,
        outbound,
        "display-message -p -t %0 -F ",
    ).?;
    const history_index = std.mem.indexOf(u8, outbound, "capture-pane -p -e -N -q -S -").?;
    const saved_index = std.mem.indexOf(u8, outbound, "capture-pane -p -e -N -a").?;
    const visible_index = std.mem.indexOfPos(u8, outbound, saved_index + 1, "capture-pane -p -e -N -q -t %0").?;
    const pending_index = std.mem.indexOf(u8, outbound, "capture-pane -p -P -C -t %0").?;
    try testing.expect(state_index < history_index);
    try testing.expect(history_index < saved_index);
    try testing.expect(saved_index < visible_index);
    try testing.expect(visible_index < pending_index);
    try testing.expectEqual(4, std.mem.count(u8, outbound[state_index..], " ; "));
}

test "control client refreshes window pane metadata without hydration" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try testing.expectError(error.NotReady, client.refreshWindowPaneMetadata(0));
    try openPaneTestClient(&client, &actions);
    try testing.expectError(error.WindowUnknown, client.refreshWindowPaneMetadata(99));

    try client.refreshWindowPaneMetadata(0);
    try testing.expectEqualStrings(
        "list-panes -t @0 -F '#{pane_id};#{pane_current_command};#{pane_current_path}'\n",
        client.outboundBytes(),
    );
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);

    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 9 9 1\n%0;nvim;/work/editor;branch\n%end 9 9 1\n",
        &actions,
    );
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .windows);
    try testing.expectEqualStrings("nvim", client.paneInfo(0).?.current_command);
    try testing.expectEqualStrings("/work/editor;branch", client.paneInfo(0).?.current_path);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);
    actions.records.clearRetainingCapacity();

    try client.refreshWindowPaneMetadata(0);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 10 10 1\n%0;nvim;/work/editor;branch\n%end 10 10 1\n",
        &actions,
    );
    try testing.expectEqual(0, actions.records.items.len);
}

test "control client window pane metadata failure is nonfatal" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    try client.refreshWindowPaneMetadata(0);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 9 9 1\ncan't find window: @0\n%error 9 9 1\n",
        &actions,
    );
    try testing.expectEqual(0, actions.records.items.len);

    const token = try client.enqueueCommand("display-message -p still-alive");
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 10 10 1\nstill-alive\n%end 10 10 1\n",
        &actions,
    );
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqual(token, actions.records.items[0].command_success);
}

test "control client pane refresh preserves identity and output cut" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    const retained = client.retainPaneTerminal(0).?;
    defer retained.release();
    {
        retained.mutex.lockUncancelable(retained.terminal.io());
        defer retained.mutex.unlock(retained.terminal.io());
        try retained.terminal.setTitle("pane title");
        try retained.terminal.setPwd("file:///work");
        retained.terminal.colors.background.set(.{ .r = 10, .g = 11, .b = 12 });
        retained.terminal.colors.palette.set(3, .{ .r = 13, .g = 14, .b = 15 });
    }

    try client.feed("%output %0 before\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .pane_changed);
    try testing.expectEqualStrings("", client.outboundBytes());
    actions.records.clearRetainingCapacity();

    try client.refreshPane(0);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%output %0 during\n", &actions);
    try testing.expectEqual(0, actions.records.items.len);

    try client.feed(
        "%begin 9 9 1\n" ++
            "%0;100;40;0;0;off;12;0;1;block;;0;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;39;8,16;VT10x;nvim;/work/editor\n" ++
            "%end 9 9 1\n",
        &actions,
    );
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .windows);
    actions.records.clearRetainingCapacity();
    try testing.expectEqualStrings("nvim", client.paneInfo(0).?.current_command);
    try testing.expectEqualStrings("/work/editor", client.paneInfo(0).?.current_path);
    // The pane keeps its contents until the whole snapshot has arrived.
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);
    const same = client.retainPaneTerminal(0).?;
    defer same.release();
    try testing.expectEqual(retained, same);
    {
        retained.mutex.lockUncancelable(retained.terminal.io());
        defer retained.mutex.unlock(retained.terminal.io());
        try testing.expectEqual(83, retained.terminal.cols);
        try testing.expectEqual(44, retained.terminal.rows);
        const kept = try retained.terminal.plainString(testing.allocator);
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings("before", kept);
    }

    try client.feed(
        "%begin 10 10 1\n%end 10 10 1\n" ++
            "%begin 11 11 1\n%end 11 11 1\n" ++
            "%begin 12 12 1\nbeforeduring\n%end 12 12 1\n" ++
            "%begin 13 13 1\n%end 13 13 1\n",
        &actions,
    );
    // The snapshot gave the mirror tmux's size for the pane, which the host
    // is told with a topology.
    try testing.expectEqual(2, actions.records.items.len);
    try testing.expectEqual(@as(usize, 0), actions.records.items[0].pane_changed);
    try testing.expect(actions.records.items[1] == .windows);
    try testing.expectEqual(
        Viewer.Pane.Rect{ .x = 0, .y = 0, .columns = 100, .rows = 40 },
        client.paneInfo(0).?.terminal,
    );
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);
    actions.records.clearRetainingCapacity();

    try client.feed("%output %0 after\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    retained.mutex.lockUncancelable(retained.terminal.io());
    defer retained.mutex.unlock(retained.terminal.io());
    try testing.expectEqual(100, retained.terminal.cols);
    try testing.expectEqual(40, retained.terminal.rows);
    const contents = try retained.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("beforeduringafter", contents);
    try testing.expectEqualStrings("pane title", retained.terminal.getTitle().?);
    try testing.expectEqualStrings("file:///work", retained.terminal.getPwd().?);
    try testing.expectEqual(@as(u8, 10), retained.terminal.colors.background.get().?.r);
    try testing.expectEqual(@as(u8, 13), retained.terminal.colors.palette.current[3].r);
}

test "control client tells the host once when a pane's terminal moves in its cell" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    // Recapture the pane, whose 83x44 cell tmux has an 83x43 terminal in,
    // from row `top`. The result is the topologies the host was sent.
    const recapture = struct {
        fn recapture(c: *ControlClient, a: *TestActions, comptime top: usize) !usize {
            try c.refreshPane(0);
            try c.consumeOutbound(c.outboundBytes().len);
            try c.feed(
                "%begin 9 9 1\n" ++
                    std.fmt.comptimePrint("%0;83;43;0;{d};off;0;0;1;;;;0;1;4294967295;4294967295;", .{top}) ++
                    "0;1;0;0;0;0;0;0;0;0;0;0;42;8,16;VT10x;sh;/tmp\n" ++
                    "%end 9 9 1\n" ++
                    "%begin 10 10 1\n%end 10 10 1\n" ++
                    "%begin 11 11 1\n%end 11 11 1\n" ++
                    "%begin 12 12 1\n%end 12 12 1\n" ++
                    "%begin 13 13 1\n%end 13 13 1\n",
                a,
            );
            try testing.expectEqual(ControlClient.PanePhase.live, c.panePhase(0).?);
            var topologies: usize = 0;
            for (a.records.items) |record| {
                if (record == .windows) topologies += 1;
            }
            a.records.clearRetainingCapacity();
            return topologies;
        }
    }.recapture;

    // A pane status line at the top: the terminal starts a row into the
    // cell. This first state also names the pane's command.
    try testing.expect(try recapture(&client, &actions, 1) >= 1);
    try testing.expectEqual(
        Viewer.Pane.Rect{ .x = 0, .y = 1, .columns = 83, .rows = 43 },
        client.paneInfo(0).?.terminal,
    );

    // The status line moves to the bottom: the same size, a row higher.
    try testing.expectEqual(1, try recapture(&client, &actions, 0));
    try testing.expectEqual(
        Viewer.Pane.Rect{ .x = 0, .y = 0, .columns = 83, .rows = 43 },
        client.paneInfo(0).?.terminal,
    );

    // The same place again is nothing to tell.
    try testing.expectEqual(0, try recapture(&client, &actions, 0));

    // Nor is output that leaves the pane where it is.
    try client.feed("%output %0 text\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .pane_changed);
}

test "control client refresh failure is pane local" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    try client.refreshPane(0);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 9 9 1\npane gone\n%error 9 9 1\n", &actions);
    try testing.expectEqual(0, actions.records.items.len);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);
    try testing.expect(client.viewer.command_queue.empty());
    try testing.expectEqual(0, client.viewer.sent_command_count);

    const token = try client.enqueueCommand("display-message -p still-alive");
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 10 10 1\nstill-alive\n%end 10 10 1\n",
        &actions,
    );
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqual(token, actions.records.items[0].command_success);
    actions.records.clearRetainingCapacity();

    try client.feed("%unlinked-window-close @0\n", &actions);
    try testing.expect(client.panePhase(0) == null);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .windows);
}

/// Start a client on a traced tmux's replies to the startup queries,
/// leaving the hydration group they produce to be answered.
fn openTraceStartupTestClient(
    client: *ControlClient,
    actions: *TestActions,
    startup_replies: []const u8,
) !void {
    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $0 ov\n",
        actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(startup_replies, actions);
}

test "control client recaptures fewer history rows after their reply is too large" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{
        .history_line_limit = 2_000,
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    // Traced from tmux 3.5a: a 6x2 pane whose seven history rows give every
    // cell its own 24-bit colors, as half-block image viewers print. With a
    // 1 KiB limit the seven rows are too large and three aren't.
    const row0 = "\x1b[38;2;0;0;0m\x1b[48;2;0;0;0m▀\x1b[38;2;0;30;15m\x1b[48;2;25;0;10m▀\x1b[38;2;0;60;30m\x1b[48;2;50;0;20m▀\x1b[38;2;0;90;45m\x1b[48;2;75;0;30m▀\x1b[38;2;0;120;60m\x1b[48;2;100;0;40m▀\x1b[38;2;0;150;75m\x1b[48;2;125;0;50m▀";
    const row1 = "\x1b[38;2;30;0;15m\x1b[48;2;0;30;0m▀\x1b[38;2;30;30;30m\x1b[48;2;25;30;10m▀\x1b[38;2;30;60;45m\x1b[48;2;50;30;20m▀\x1b[38;2;30;90;60m\x1b[48;2;75;30;30m▀\x1b[38;2;30;120;75m\x1b[48;2;100;30;40m▀\x1b[38;2;30;150;90m\x1b[48;2;125;30;50m▀";
    const row2 = "\x1b[38;2;60;0;30m\x1b[48;2;0;60;0m▀\x1b[38;2;60;30;45m\x1b[48;2;25;60;10m▀\x1b[38;2;60;60;60m\x1b[48;2;50;60;20m▀\x1b[38;2;60;90;75m\x1b[48;2;75;60;30m▀\x1b[38;2;60;120;90m\x1b[48;2;100;60;40m▀\x1b[38;2;60;150;105m\x1b[48;2;125;60;50m▀";
    const row3 = "\x1b[38;2;90;0;45m\x1b[48;2;0;90;0m▀\x1b[38;2;90;30;60m\x1b[48;2;25;90;10m▀\x1b[38;2;90;60;75m\x1b[48;2;50;90;20m▀\x1b[38;2;90;90;90m\x1b[48;2;75;90;30m▀\x1b[38;2;90;120;105m\x1b[48;2;100;90;40m▀\x1b[38;2;90;150;120m\x1b[48;2;125;90;50m▀";
    const row4 = "\x1b[38;2;120;0;60m\x1b[48;2;0;120;0m▀\x1b[38;2;120;30;75m\x1b[48;2;25;120;10m▀\x1b[38;2;120;60;90m\x1b[48;2;50;120;20m▀\x1b[38;2;120;90;105m\x1b[48;2;75;120;30m▀\x1b[38;2;120;120;120m\x1b[48;2;100;120;40m▀\x1b[38;2;120;150;135m\x1b[48;2;125;120;50m▀";
    const row5 = "\x1b[38;2;150;0;75m\x1b[48;2;0;150;0m▀\x1b[38;2;150;30;90m\x1b[48;2;25;150;10m▀\x1b[38;2;150;60;105m\x1b[48;2;50;150;20m▀\x1b[38;2;150;90;120m\x1b[48;2;75;150;30m▀\x1b[38;2;150;120;135m\x1b[48;2;100;150;40m▀\x1b[38;2;150;150;150m\x1b[48;2;125;150;50m▀";
    const row6 = "\x1b[38;2;180;0;90m\x1b[48;2;0;180;0m▀\x1b[38;2;180;30;105m\x1b[48;2;25;180;10m▀\x1b[38;2;180;60;120m\x1b[48;2;50;180;20m▀\x1b[38;2;180;90;135m\x1b[48;2;75;180;30m▀\x1b[38;2;180;120;150m\x1b[48;2;100;180;40m▀\x1b[38;2;180;150;165m\x1b[48;2;125;180;50m▀";
    const row7 = "\x1b[38;2;210;0;105m\x1b[48;2;0;210;0m▀\x1b[38;2;210;30;120m\x1b[48;2;25;210;10m▀\x1b[38;2;210;60;135m\x1b[48;2;50;210;20m▀\x1b[38;2;210;90;150m\x1b[48;2;75;210;30m▀\x1b[38;2;210;120;165m\x1b[48;2;100;210;40m▀\x1b[38;2;210;150;180m\x1b[48;2;125;210;50m▀";
    const state = "%0;6;2;0;0;off;0;1;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;7;0;1;;VT10x;sleep;/private/tmp";
    client.channel.parser.max_bytes = 1024;

    try openTraceStartupTestClient(
        &client,
        &actions,
        "%begin 1792870512 278 1\n3.5a\n%end 1792870512 278 1\n" ++
            "%begin 1792870513 279 1\n$0 @0 1 %0 6 2 ce5d,6x2,0,0,0 ce5d,6x2,0,0,0 sleep\n%end 1792870513 279 1\n",
    );
    try testing.expect(std.mem.containsAtLeast(
        u8,
        client.outboundBytes(),
        1,
        " ; capture-pane -p -e -N -q -S -2000 -E -1 -t %0 ; ",
    ));
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 1792870513 280 1\n" ++ state ++ "\n%end 1792870513 280 1\n" ++
            "%begin 1792870513 281 1\n" ++
            row0 ++ "\n" ++ row1 ++ "\n" ++ row2 ++ "\n" ++ row3 ++ "\n" ++
            row4 ++ "\n" ++ row5 ++ "\n" ++ row6 ++ "\n" ++
            "%end 1792870513 281 1\n" ++
            "%begin 1792870513 282 1\n\n%end 1792870513 282 1\n" ++
            "%begin 1792870513 283 1\n" ++ row7 ++ "\n\n%end 1792870513 283 1\n" ++
            "%begin 1792870513 284 1\n\n%end 1792870513 284 1\n",
        &actions,
    );

    // The pane goes live without its history, and is captured again with
    // half the rows tmux has.
    for (actions.records.items) |action| try testing.expect(action != .exit);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);
    try testing.expectEqualStrings("refresh-client -A '%0:pause'\n", client.outboundBytes());
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 1792870514 285 1\n%pause %0\n%end 1792870514 285 1\n", &actions);
    try testing.expect(std.mem.containsAtLeast(
        u8,
        client.outboundBytes(),
        1,
        " ; capture-pane -p -e -N -q -S -3 -E -1 -t %0 ; ",
    ));
    try client.consumeOutbound(client.outboundBytes().len);
    actions.records.clearRetainingCapacity();
    try client.feed(
        "%begin 1792870514 286 1\n" ++ state ++ "\n%end 1792870514 286 1\n" ++
            "%begin 1792870514 287 1\n" ++
            row4 ++ "\n" ++ row5 ++ "\n" ++ row6 ++ "\n" ++
            "%end 1792870514 287 1\n" ++
            "%begin 1792870514 288 1\n\n%end 1792870514 288 1\n" ++
            "%begin 1792870514 289 1\n" ++ row7 ++ "\n\n%end 1792870514 289 1\n" ++
            "%begin 1792870514 290 1\n\n%end 1792870514 290 1\n" ++
            "%begin 1792870514 291 1\n%continue %0\n%end 1792870514 291 1\n",
        &actions,
    );
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqual(@as(usize, 0), actions.records.items[0].pane_changed);
    try testing.expectEqualStrings("", client.outboundBytes());

    const owner = client.retainPaneTerminal(0).?;
    defer owner.release();
    owner.mutex.lockUncancelable(owner.terminal.io());
    defer owner.mutex.unlock(owner.terminal.io());
    const screen = owner.terminal.screens.active;
    const history = try screen.dumpStringAlloc(testing.allocator, .{ .history = .{} });
    defer testing.allocator.free(history);
    try testing.expectEqualStrings("▀▀▀▀▀▀\n▀▀▀▀▀▀\n▀▀▀▀▀▀", history);
    const fg = screen.pages.getCell(.{ .history = .{ .x = 0, .y = 0 } }).?.style().fg_color;
    try testing.expect(fg == .rgb);
    try testing.expectEqual(120, fg.rgb.r);
}

test "control client recaptures plain screens after their styled reply is too large" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{
        .history_line_limit = 0,
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    // Traced from tmux 3.5a: a 6x2 pane both of whose rows give every cell
    // its own 24-bit colors. With a 256-byte limit the styled screen is too
    // large and the plain one isn't.
    const row0 = "\x1b[38;2;0;0;0m\x1b[48;2;0;0;0m▀\x1b[38;2;0;30;15m\x1b[48;2;25;0;10m▀\x1b[38;2;0;60;30m\x1b[48;2;50;0;20m▀\x1b[38;2;0;90;45m\x1b[48;2;75;0;30m▀\x1b[38;2;0;120;60m\x1b[48;2;100;0;40m▀\x1b[38;2;0;150;75m\x1b[48;2;125;0;50m▀";
    const row1 = "\x1b[38;2;60;0;15m\x1b[48;2;0;60;0m▀\x1b[38;2;60;30;30m\x1b[48;2;25;60;10m▀\x1b[38;2;60;60;45m\x1b[48;2;50;60;20m▀\x1b[38;2;60;90;60m\x1b[48;2;75;60;30m▀\x1b[38;2;60;120;75m\x1b[48;2;100;60;40m▀\x1b[38;2;60;150;90m\x1b[48;2;125;60;50m▀";
    const state = "%0;6;2;0;0;off;6;1;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;1;;VT10x;sleep;/private/tmp";
    client.channel.parser.max_bytes = 256;

    try openTraceStartupTestClient(
        &client,
        &actions,
        "%begin 1792870564 278 1\n3.5a\n%end 1792870564 278 1\n" ++
            "%begin 1792870564 279 1\n$0 @0 1 %0 6 2 ce5d,6x2,0,0,0 ce5d,6x2,0,0,0 sleep\n%end 1792870564 279 1\n",
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 1792870565 280 1\n" ++ state ++ "\n%end 1792870565 280 1\n" ++
            "%begin 1792870565 281 1\n\n%end 1792870565 281 1\n" ++
            "%begin 1792870565 282 1\n" ++ row0 ++ "\n" ++ row1 ++ "\n%end 1792870565 282 1\n" ++
            "%begin 1792870565 283 1\n\n%end 1792870565 283 1\n",
        &actions,
    );

    for (actions.records.items) |action| try testing.expect(action != .exit);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);
    try testing.expectEqualStrings("refresh-client -A '%0:pause'\n", client.outboundBytes());
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 1792870565 284 1\n%pause %0\n%end 1792870565 284 1\n", &actions);
    try testing.expect(std.mem.containsAtLeast(
        u8,
        client.outboundBytes(),
        1,
        " ; capture-pane -p -N -a -q -t %0 ; capture-pane -p -N -q -t %0 ; ",
    ));
    try client.consumeOutbound(client.outboundBytes().len);
    actions.records.clearRetainingCapacity();
    try client.feed(
        "%begin 1792870566 285 1\n" ++ state ++ "\n%end 1792870566 285 1\n" ++
            "%begin 1792870566 286 1\n\n%end 1792870566 286 1\n" ++
            "%begin 1792870566 287 1\n▀▀▀▀▀▀\n▀▀▀▀▀▀\n%end 1792870566 287 1\n" ++
            "%begin 1792870566 288 1\n\n%end 1792870566 288 1\n" ++
            "%begin 1792870566 289 1\n%continue %0\n%end 1792870566 289 1\n",
        &actions,
    );
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqual(@as(usize, 0), actions.records.items[0].pane_changed);
    try testing.expectEqualStrings("", client.outboundBytes());
    {
        const owner = client.retainPaneTerminal(0).?;
        defer owner.release();
        owner.mutex.lockUncancelable(owner.terminal.io());
        defer owner.mutex.unlock(owner.terminal.io());
        const contents = try owner.terminal.plainString(testing.allocator);
        defer testing.allocator.free(contents);
        try testing.expectEqualStrings("▀▀▀▀▀▀\n▀▀▀▀▀▀", contents);
    }

    // The screen may have changed by the next capture, which has its
    // styles again.
    try client.refreshPane(0);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 1792870567 290 1\n%pause %0\n%end 1792870567 290 1\n", &actions);
    try testing.expect(std.mem.containsAtLeast(
        u8,
        client.outboundBytes(),
        1,
        " ; capture-pane -p -e -N -a -q -t %0 ; capture-pane -p -e -N -q -t %0 ; ",
    ));
}

test "control client reads past the rest of a pending escape sequence too large to keep" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{
        .history_line_limit = 0,
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    // Traced from tmux 3.5a: a program has written the start of an OSC title
    // sequence, writes more of it after the pane's capture, and only later the
    // BEL that ends it and a line of text. With a 256-byte limit the
    // unfinished sequence is too large.
    client.channel.parser.max_bytes = 256;
    try openTraceStartupTestClient(
        &client,
        &actions,
        "%begin 1792879996 277 1\n3.5a\n%end 1792879996 277 1\n" ++
            "%begin 1792879996 278 1\n$0 @0 1 %0 6 2 ce5d,6x2,0,0,0 ce5d,6x2,0,0,0 zsh\n%end 1792879996 278 1\n",
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 1792879997 279 1\n%0;6;2;0;0;off;0;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;1;;VT10x;zsh;/private/tmp\n%end 1792879997 279 1\n" ++
            "%begin 1792879997 280 1\n\n%end 1792879997 280 1\n" ++
            "%begin 1792879997 281 1\n\n\n%end 1792879997 281 1\n" ++
            "%begin 1792879997 282 1\n\\033]2;" ++ "a" ** 300 ++ "\n%end 1792879997 282 1\n",
        &actions,
    );
    for (actions.records.items) |action| try testing.expect(action != .exit);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);

    // Until the program ends the sequence, a capture of the pane gets the
    // same unfinished sequence again.
    try testing.expectEqualStrings("", client.outboundBytes());
    try client.feed("%output %0 " ++ "a" ** 200 ++ "\n", &actions);
    try testing.expectEqualStrings("", client.outboundBytes());
    try client.feed("%output %0 \\007after\\015\\015\\012\n", &actions);
    try testing.expectEqualStrings("", client.outboundBytes());

    const owner = client.retainPaneTerminal(0).?;
    defer owner.release();
    owner.mutex.lockUncancelable(owner.terminal.io());
    defer owner.mutex.unlock(owner.terminal.io());
    const contents = try owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("after", contents);
    try testing.expect(owner.terminal.getTitle() == null);
}

/// Start a client on a traced tmux 3.5a pane, 20x4 and showing BEFORE, whose
/// program has written the start of an escape sequence and 300 bytes of
/// filler. Its pending capture, `pending`, is too large to keep with a
/// 256-byte limit.
fn openDroppedPendingTestClient(
    client: *ControlClient,
    actions: *TestActions,
    pending: []const u8,
) !void {
    const testing = std.testing;
    client.channel.parser.max_bytes = 256;
    try openTraceStartupTestClient(
        client,
        actions,
        "%begin 1792883185 278 1\n3.5a\n%end 1792883185 278 1\n" ++
            "%begin 1792883185 279 1\n$0 @0 1 %0 20 4 e95d,20x4,0,0,0 e95d,20x4,0,0,0 Python\n%end 1792883185 279 1\n",
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 1792883185 280 1\n%0;20;4;0;0;off;0;1;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;3;8,16;VT10x;Python;/private/tmp\n%end 1792883185 280 1\n" ++
            "%begin 1792883185 281 1\n\n%end 1792883185 281 1\n" ++
            "%begin 1792883185 282 1\nBEFORE    \n\n\n\n%end 1792883185 282 1\n" ++
            "%begin 1792883185 283 1\n",
        actions,
    );
    try client.feed(pending, actions);
    try client.feed("\n%end 1792883185 283 1\n", actions);
    for (actions.records.items) |action| try testing.expect(action != .exit);
    try testing.expectEqual(ControlClient.PanePhase.live, client.panePhase(0).?);
}

/// Feed the pane's traced output, which ends the dropped sequence and writes
/// AFTER, and expect the sequence did nothing: the pane shows only the text
/// after it, and its title, colors and images are as before. No capture is
/// sent.
fn expectDroppedPendingRestSkipped(
    client: *ControlClient,
    actions: *TestActions,
    output: []const u8,
) !void {
    const testing = std.testing;
    try client.feed(output, actions);
    try testing.expectEqualStrings("", client.outboundBytes());

    const owner = client.retainPaneTerminal(0).?;
    defer owner.release();
    owner.mutex.lockUncancelable(owner.terminal.io());
    defer owner.mutex.unlock(owner.terminal.io());
    const t = &owner.terminal;
    const contents = try t.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("BEFORE    \nAFTER", contents);
    try testing.expect(t.getTitle() == null);
    try testing.expect(t.colors.background.override == null);
    try testing.expect(t.colors.foreground.override == null);
    try testing.expect(t.colors.cursor.override == null);
    if (comptime @import("terminal_options").kitty_graphics) {
        try testing.expectEqual(0, t.screens.active.kitty_images.images.count());
    }
}

// The cases below are traced from tmux 3.5a: the program ends the sequence
// 2 s after it began, before tmux's string timeout, and tmux's own pane then
// shows BEFORE and AFTER.

test "control client skips the rest of a dropped pending CSI" {
    var client = try ControlClient.init(std.testing.io, std.testing.allocator, .{
        .history_line_limit = 0,
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    // The parameters overflow tmux's buffer, so it ignores the CSI at its
    // final byte. Read as a new CSI, its rest would clear the screen.
    try openDroppedPendingTestClient(&client, &actions, "\\033[" ++ "1;" ** 150);
    try expectDroppedPendingRestSkipped(&client, &actions, "%output %0 2JAFTER\\015\\015\\012\n");
}

test "control client skips the rest of a dropped pending OSC that would set a color" {
    var client = try ControlClient.init(std.testing.io, std.testing.allocator, .{
        .history_line_limit = 0,
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    // tmux reads the rest as more of the title.
    try openDroppedPendingTestClient(&client, &actions, "\\033]2;" ++ "a" ** 300);
    try expectDroppedPendingRestSkipped(
        &client,
        &actions,
        "%output %0 11;rgb:ffff/0000/0000\\007AFTER\\015\\015\\012\n",
    );
}

test "control client skips the rest of a dropped pending OSC that would set a title" {
    var client = try ControlClient.init(std.testing.io, std.testing.allocator, .{
        .history_line_limit = 0,
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try openDroppedPendingTestClient(&client, &actions, "\\033]2;" ++ "a" ** 300);
    try expectDroppedPendingRestSkipped(
        &client,
        &actions,
        "%output %0 2;SUFFIX_TITLE\\007AFTER\\015\\015\\012\n",
    );
}

test "control client skips the rest of a dropped pending DCS through its ST" {
    var client = try ControlClient.init(std.testing.io, std.testing.allocator, .{
        .history_line_limit = 0,
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    // A passthrough DCS, which tmux ignores by default. Its data holds an
    // OSC title with a doubled ESC and an ESC [ 2 J; tmux reads both as data
    // until ESC \.
    try openDroppedPendingTestClient(&client, &actions, "\\033Ptmux;" ++ "a" ** 300);
    try expectDroppedPendingRestSkipped(
        &client,
        &actions,
        "%output %0 b\\033\\033]2;INNER\\007\\033[2Jc\\033\\134AFTER\\015\\015\\012\n",
    );
}

test "control client skips the rest of a dropped pending APC that would draw an image" {
    var client = try ControlClient.init(std.testing.io, std.testing.allocator, .{
        .history_line_limit = 0,
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    // Read as a new APC, the rest would be a kitty graphics command.
    try openDroppedPendingTestClient(&client, &actions, "\\033_" ++ "a" ** 300);
    try expectDroppedPendingRestSkipped(
        &client,
        &actions,
        "%output %0 Gf=24,s=1,v=1,a=T;AAAA\\033\\134AFTER\\015\\015\\012\n",
    );
}

test "control client skips the rest of a dropped pending screen title through ESC" {
    var client = try ControlClient.init(std.testing.io, std.testing.allocator, .{
        .history_line_limit = 0,
    });
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    // tmux reads the CR and LF in the title as nothing.
    try openDroppedPendingTestClient(&client, &actions, "\\033k" ++ "a" ** 300);
    try expectDroppedPendingRestSkipped(
        &client,
        &actions,
        "%output %0 b\\015\\015\\012c\\033\\134AFTER\\015\\015\\012\n",
    );
}

test "control client reports a host command reply too large as an error" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openReadyTestClient(&client, &actions);
    client.channel.parser.max_bytes = 16;

    const token = try client.enqueueCommand("show-buffer");
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 9 9 1\nmore than sixteen bytes\n%end 9 9 1\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqual(token, actions.records.items[0].command_error);
    try testing.expectEqual(channel_pkg.Channel.State.running, client.channel.state);
}

test "control client serializes exact binary pane input" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    try client.sendPaneInput(0, &.{ 'A', 0x00, 0x1b, 0x7f, 0x80, 0xff });
    try testing.expectEqualStrings(
        "send-keys -H -t %0 41 00 1b 7f 80 ff\n",
        client.outboundBytes(),
    );
}

test "control client correlates tracked pane input completion" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    const token = try client.sendPaneInputTracked(0, "message");
    try testing.expectEqualStrings(
        "send-keys -H -t %0 6d 65 73 73 61 67 65\n",
        client.outboundBytes(),
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 9 9 1\n%end 9 9 1\n", &actions);

    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqual(token, actions.records.items[0].command_success);
}

test "control client reads a buffer tmux says was set and reports its text" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    try client.feed("%paste-buffer-changed buffer3\n", &actions);
    try testing.expectEqualStrings("show-buffer -b buffer3\n", client.outboundBytes());
    try testing.expectEqual(0, actions.records.items.len);
    try client.consumeOutbound(client.outboundBytes().len);

    try client.feed("%begin 9 9 1\nfirst line\n\tsecond \"line\"\n%end 9 9 1\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expect(actions.records.items[0] == .copied);
    try testing.expectEqualStrings(
        "first line\n\tsecond \"line\"",
        actions.copied_text[0..actions.copied_len],
    );
}

test "control client copies nothing from a buffer tmux no longer has" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    try client.feed("%paste-buffer-changed buffer3\n", &actions);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 9 9 1\nno buffer buffer3\n%error 9 9 1\n", &actions);
    try testing.expectEqual(0, actions.records.items.len);

    // The session goes on: the next command is the host's own.
    const token = try client.enqueueCommand("display-message -p ok");
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 10 10 1\nok\n%end 10 10 1\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqual(token, actions.records.items[0].command_success);
}

test "control client copies nothing from an empty buffer" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    try client.feed("%paste-buffer-changed buffer0\n", &actions);
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed("%begin 9 9 1\n%end 9 9 1\n", &actions);
    try testing.expectEqual(0, actions.records.items.len);
}

/// The command lines of one paste into pane 0, the only pane of its window,
/// given its text as tmux reads it inside double quotes.
fn expectPasteOutbound(
    client: *const ControlClient,
    quoted_text: []const u8,
) !void {
    var storage: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(
            &storage,
            "copy-mode -q -t %0\n" ++
                "set-buffer -b {s} -- \"{s}\"\n" ++
                "if-shell -F -t %0 '#{{&&:#{{==:#{{pane_id}},%0}}," ++
                "#{{&&:#{{?pane_dead,0,1}},#{{?pane_input_off,0,1}}}}}}' " ++
                "'paste-buffer -p -b {s} -t %0' 'show-buffer -b {s}-undelivered'\n" ++
                "delete-buffer -b {s}\n",
            .{
                &client.paste_buffer, quoted_text,
                &client.paste_buffer, &client.paste_buffer,
                &client.paste_buffer,
            },
        ),
        client.outboundBytes(),
    );
}

/// Feeds one line of pane output and returns how many copies the host was
/// told of, the last one's text in `actions.copied_text`.
fn feedForCopies(client: *ControlClient, actions: *TestActions, comptime line: []const u8) !usize {
    actions.records.clearRetainingCapacity();
    try client.feed("%output " ++ line ++ "\n", actions);
    var copies: usize = 0;
    for (actions.records.items) |record| {
        if (record == .copied) copies += 1;
    }
    return copies;
}

test "control client reports the text a program in the current window copies, and nothing else" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openWindowsTestClient(&client, &actions, "3.5a");

    // OSC 52 as a program sends it to its terminal, and as a program that
    // knows it runs in tmux wraps it for the terminal outside, ended by BEL
    // and by ST. tmux leaves all three in the pane's output.
    try testing.expectEqual(1, try feedForCopies(&client, &actions, "%1 a\\033]52;c;cGxhaW4=\\007b"));
    try testing.expectEqualStrings("plain", actions.copied_text[0..actions.copied_len]);
    try testing.expectEqual(1, try feedForCopies(
        &client,
        &actions,
        "%1 \\033Ptmux;\\033\\033]52;c;Y2Fmw6kKdHdv\\007\\033\\134",
    ));
    try testing.expectEqualStrings("caf\xc3\xa9\ntwo", actions.copied_text[0..actions.copied_len]);
    try testing.expectEqual(1, try feedForCopies(
        &client,
        &actions,
        "%0 \\033Ptmux;\\033\\033]52;c;c3Q=\\033\\033\\134\\033\\134",
    ));
    try testing.expectEqualStrings("st", actions.copied_text[0..actions.copied_len]);

    // A sequence tmux cut between two lines of output is one copy, told
    // when it ends.
    try testing.expectEqual(0, try feedForCopies(&client, &actions, "%1 \\033]52;c;cGxh"));
    try testing.expectEqual(1, try feedForCopies(&client, &actions, "%1 aW4=\\007"));
    try testing.expectEqualStrings("plain", actions.copied_text[0..actions.copied_len]);

    // Two copies in one line of output: the clipboard holds the last.
    try testing.expectEqual(1, try feedForCopies(
        &client,
        &actions,
        "%1 \\033]52;c;cGxhaW4=\\007\\033]52;c;c3Q=\\007",
    ));
    try testing.expectEqualStrings("st", actions.copied_text[0..actions.copied_len]);

    // Pane 3 is in the window the session isn't on.
    try testing.expectEqual(0, try feedForCopies(&client, &actions, "%3 \\033]52;c;cGxhaW4=\\007"));
    // It is dropped, not kept for the next output of the current window.
    try testing.expectEqual(0, try feedForCopies(&client, &actions, "%1 text"));

    // A clear, a write to the primary selection and a read.
    try testing.expectEqual(0, try feedForCopies(&client, &actions, "%1 \\033]52;c;\\007"));
    try testing.expectEqual(0, try feedForCopies(&client, &actions, "%1 \\033]52;p;cGxhaW4=\\007"));
    try testing.expectEqual(0, try feedForCopies(&client, &actions, "%1 \\033]52;c;?\\007"));
    try testing.expectEqualStrings("", client.outboundBytes());
}

/// A client of tmux `version` with panes 0, 1 and 2 in one window and pane 3
/// in another.
fn openWindowsTestClient(
    client: *ControlClient,
    actions: *TestActions,
    comptime version: []const u8,
) !void {
    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        actions,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 2 2 1\n" ++ version ++ "\n%end 2 2 1\n" ++
            "%begin 3 3 1\n" ++
            "$42 @0 1 %0 100 30 d258,100x30,0,0[100x15,0,0,0,100x7,0,16,1,100x6,0,24,2] " ++
            "d258,100x30,0,0[100x15,0,0,0,100x7,0,16,1,100x6,0,24,2] shell\n" ++
            "$42 @1 0 %3 100 30 a880,100x30,0,0,3 a880,100x30,0,0,3 other\n" ++
            "%end 3 3 1\n",
        actions,
    );

    // tmux answers everything the client asks about its panes.
    while (client.outboundBytes().len > 0) {
        try client.consumeOutbound(client.outboundBytes().len);
        for (0..client.channel.pending.len()) |_| {
            try client.feed("%begin 4 4 1\n%end 4 4 1\n", actions);
        }
    }
    try std.testing.expectEqual(4, client.viewer.panes.count());
    actions.records.clearRetainingCapacity();
    actions.input_failure_len = 0;
}

/// tmux's own test for copying a pane's input to another, as the client
/// writes it for a pane of each kind.
const test_takes_copied_input =
    "#{&&:#{pane_synchronized},#{&&:#{?pane_in_mode,0,1}," ++
    "#{&&:#{?pane_dead,0,1},#{?pane_input_off,0,1}}}}";

/// The command lines of one paste into pane 1 of `openWindowsTestClient`.
fn windowsPasteOutbound(
    client: *const ControlClient,
    storage: []u8,
) ![]const u8 {
    const buffer = &client.paste_buffer;
    return std.fmt.bufPrint(
        storage,
        "copy-mode -q -t %1\n" ++
            "set-buffer -b {s} -- \"text\"\n" ++
            "if-shell -F -t %1 '#{{&&:#{{==:#{{pane_id}},%1}}," ++
            "#{{&&:#{{?pane_dead,0,1}},#{{?pane_input_off,0,1}}}}}}' " ++
            "'paste-buffer -p -b {s} -t %1' 'show-buffer -b {s}-undelivered'\n" ++
            "if-shell -F -t %1 '#{{&&:#{{==:#{{pane_id}},%1}},#{{&&:{s}," ++
            "#{{P:#{{?#{{==:#{{pane_id}},%0}},#{{&&:{s}," ++
            "#{{||:#{{?window_zoomed_flag,0,1}},#{{pane_active}}}}}},}}}}}}}}' " ++
            "'paste-buffer -p -b {s} -t %0' 'display-message -p \"\"'\n" ++
            "if-shell -F -t %1 '#{{&&:#{{==:#{{pane_id}},%1}},#{{&&:{s}," ++
            "#{{P:#{{?#{{==:#{{pane_id}},%2}},#{{&&:{s}," ++
            "#{{||:#{{?window_zoomed_flag,0,1}},#{{pane_active}}}}}},}}}}}}}}' " ++
            "'paste-buffer -p -b {s} -t %2' 'display-message -p \"\"'\n" ++
            "delete-buffer -b {s}\n",
        .{
            buffer,                  buffer,
            buffer,                  test_takes_copied_input,
            test_takes_copied_input, buffer,
            test_takes_copied_input, test_takes_copied_input,
            buffer,                  buffer,
        },
    );
}

test "control client pastes through a buffer of its own" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    try testing.expect(std.mem.startsWith(u8, &client.paste_buffer, "remux-paste-"));
    var other = try ControlClient.init(testing.io, testing.allocator, .{});
    defer other.deinit();
    try testing.expect(!std.mem.eql(u8, &client.paste_buffer, &other.paste_buffer));

    const token = try client.pastePane(0, "line 1\nline 2\r\n'\"$~\\;#{x}\t café🙂");
    try expectPasteOutbound(
        &client,
        "line 1\\012line 2\\012'\\042\\044\\176\\134;#{x}\\011 café🙂",
    );
    try client.consumeOutbound(client.outboundBytes().len);

    // tmux answers each command. Leaving the mode and setting the buffer
    // are nobody's to hear about.
    try client.feed("%begin 9 9 1\n%end 9 9 1\n%begin 10 10 1\n%end 10 10 1\n", &actions);
    try testing.expectEqual(0, actions.records.items.len);

    // Only the paste's reply is the host's. This tmux is 3.1, which
    // answers the paste's command once.
    try client.feed("%begin 11 11 1\n%end 11 11 1\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqual(token, actions.records.items[0].command_success);
    try client.feed("%begin 12 12 1\n%end 12 12 1\n", &actions);
    try testing.expectEqual(1, actions.records.items.len);
    try testing.expectEqualStrings("", client.outboundBytes());
}

test "control client input sent right after a paste is written behind every pane's paste" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openWindowsTestClient(&client, &actions, "3.5a");

    // Enter straight after the paste, before tmux has answered anything
    // and before a byte has been written. One command for each other pane
    // of pane 1's window, 0 and 2, and none for pane 3 in the other
    // window, all written ahead of the Enter: tmux copies the Enter to
    // panes 0 and 2 when it reaches it, and by then has run the paste into
    // each.
    _ = try client.pastePane(1, "text");
    try client.sendPaneInput(1, "\r");

    const written = client.outboundBytes();
    const enter = "send-keys -H -t %1 0d\n";
    try testing.expect(std.mem.endsWith(u8, written, enter));
    var storage: [2048]u8 = undefined;
    try testing.expectEqualStrings(
        try windowsPasteOutbound(&client, &storage),
        written[0 .. written.len - enter.len],
    );
}

/// Paste into pane 1 of a `version` client, then Enter and a command of the
/// host's, all before tmux answers. tmux answers with `replies`; the paste
/// must end as `paste_ok` says, once, and the Enter and the command after
/// it must each get the reply that is theirs.
fn expectPasteReplies(
    comptime version: []const u8,
    paste_ok: bool,
    replies: []const u8,
) !void {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openWindowsTestClient(&client, &actions, version);

    const pasted = try client.pastePane(1, "text");
    const enter = try client.sendPaneInputTracked(1, "\r");
    const after = try client.enqueueCommand("display-message -p after");
    try client.consumeOutbound(client.outboundBytes().len);

    try client.feed(replies, &actions);
    try client.feed(
        "%begin 30 30 1\n%end 30 30 1\n" ++
            "%begin 31 31 1\nafter\n%end 31 31 1\n",
        &actions,
    );
    try testing.expectEqual(3, actions.records.items.len);
    if (paste_ok) {
        try testing.expectEqual(pasted, actions.records.items[0].command_success);
    } else {
        try testing.expectEqual(pasted, actions.records.items[0].command_error);
    }
    try testing.expectEqual(enter, actions.records.items[1].command_success);
    try testing.expectEqual(after, actions.records.items[2].command_success);
    try testing.expectEqual(0, client.channel.pending.len());
    try testing.expectEqualStrings("", client.outboundBytes());
    try testing.expectEqual(0, actions.input_failure_len);
}

const test_ok = "%begin 9 9 1\n%end 9 9 1\n";
const test_refused = "%begin 9 9 1\nrefused\n%error 9 9 1\n";

/// What tmux before 3.2 sends for the command an `if-shell` ran: a block
/// marked as the server's, whether the command worked or not.
const test_server_ok = "%begin 9 9 0\n%end 9 9 0\n";
const test_server_refused = "%begin 9 9 0\nrefused\n%error 9 9 0\n";

test "control client paste counts two replies for each pane's paste from tmux 3.2" {
    // Leave the mode and set the buffer; then for pane 1, the pasted pane,
    // and for panes 0 and 2, the `if-shell` and the command it ran; then
    // delete the buffer.
    try expectPasteReplies(
        "3.2a",
        true,
        test_ok ** 2 ++ (test_ok ++ test_ok) ** 3 ++ test_ok,
    );

    // A tmux built from git names the release it is heading for.
    try expectPasteReplies(
        "next-3.7",
        true,
        test_ok ** 2 ++ (test_ok ++ test_ok) ** 3 ++ test_ok,
    );
    // tmux refuses the paste into pane 1 itself: the paste fails.
    try expectPasteReplies(
        "3.5a",
        false,
        test_ok ** 2 ++ test_ok ++ test_refused ++ (test_ok ++ test_ok) ** 2 ++ test_ok,
    );

    // tmux refuses pane 1's `if-shell` and so runs nothing for it: one
    // reply, and the next is pane 0's.
    try expectPasteReplies(
        "3.5a",
        false,
        test_ok ** 2 ++ test_refused ++ (test_ok ++ test_ok) ** 2 ++ test_ok,
    );

    // The same of the other panes' is nobody's failure: what pane 0's
    // `if-shell` ran is refused, then pane 2's `if-shell` itself, and the
    // buffer's deletion.
    try expectPasteReplies(
        "3.6a",
        true,
        test_ok ** 2 ++ (test_ok ++ test_ok) ++
            test_ok ++ test_refused ++ test_refused ++ test_refused,
    );
}

test "control client paste counts one reply for each pane's paste before tmux 3.2" {
    // The command each `if-shell` ran is answered in a block marked as the
    // server's, which belongs to no command.
    try expectPasteReplies(
        "3.1",
        true,
        test_ok ** 2 ++ (test_ok ++ test_server_ok) ** 3 ++ test_ok,
    );

    // So when tmux refuses the paste into pane 1 itself, nothing tells the
    // paste: it completes all the same.
    try expectPasteReplies(
        "3.1c",
        true,
        test_ok ** 2 ++ test_ok ++ test_server_refused ++
            (test_ok ++ test_server_ok) ** 2 ++ test_ok,
    );

    // tmux refuses pane 1's `if-shell`: the paste fails, on one reply.
    try expectPasteReplies(
        "3.1c",
        false,
        test_ok ** 2 ++ test_refused ++ (test_ok ++ test_server_ok) ** 2 ++ test_ok,
    );

    // And pane 0's: one reply all the same, and nobody's failure.
    try expectPasteReplies(
        "3.1",
        true,
        test_ok ** 2 ++ test_ok ++ test_server_ok ++ test_refused ++
            test_ok ++ test_server_refused ++ test_ok,
    );
}

test "control client paste into a pane tmux no longer has fails from tmux 3.2" {
    // tmux refuses to take the pane out of its mode. It reads each
    // `if-shell`'s condition for another pane, finds it isn't the pasted
    // one, and runs the other branch: no text goes anywhere, as typing
    // into the pane would go nowhere. The pasted pane's other branch is
    // refused, which is the paste's failure.
    try expectPasteReplies(
        "3.5a",
        false,
        test_refused ++ test_ok ++ test_ok ++ test_refused ++
            (test_ok ++ test_ok) ** 2 ++ test_ok,
    );

    // tmux 3.1 marks that refusal as the server's: the paste completes.
    try expectPasteReplies(
        "3.1",
        true,
        test_refused ++ test_ok ++ test_ok ++ test_server_refused ++
            (test_ok ++ test_server_ok) ** 2 ++ test_ok,
    );
}

test "control client never has tmux paste into a pane without checking it first" {
    const testing = std.testing;

    // tmux 3.1 to 3.3a end the server when told to paste into a pane whose
    // program has exited. So on every tmux each paste, the pasted pane's
    // included, is what an `if-shell` runs once tmux has checked that the
    // pane it reads is the pasted one and that the pane hasn't exited.
    inline for (.{ "3.1", "3.3a", "3.4" }) |version| {
        var client = try ControlClient.init(testing.io, testing.allocator, .{});
        defer client.deinit();
        var actions: TestActions = .{};
        defer actions.deinit();
        try openWindowsTestClient(&client, &actions, version);

        _ = try client.pastePane(1, "text");
        var pastes: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, client.outboundBytes(), '\n');
        while (lines.next()) |line| {
            const paste_at = std.mem.indexOf(u8, line, "paste-buffer") orelse continue;
            pastes += 1;
            try testing.expect(std.mem.startsWith(
                u8,
                line,
                "if-shell -F -t %1 '#{&&:#{==:#{pane_id},%1},",
            ));
            try testing.expect(std.mem.indexOf(u8, line[0..paste_at], "#{?pane_dead,0,1}") != null);
        }
        try testing.expectEqual(3, pastes);
    }
}

test "control client paste sends a CRLF line end as one line end" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    // A carriage return on its own is a line end already and stays.
    _ = try client.pastePane(0, "one\r\ntwo\rthree\r\n");
    try expectPasteOutbound(&client, "one\\012two\\015three\\012");
}

test "control client paste replaces bytes that could leave the paste" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    _ = try client.pastePane(0, "safe\x1b[201~rm -rf\x03\x00end");
    try expectPasteOutbound(&client, "safe [201\\176rm -rf  end");
}

test "control client paste rejects what is not text atomically" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    const next_token = client.channel.next_token;
    try testing.expectError(error.InvalidInput, client.pastePane(0, ""));
    try testing.expectError(
        error.InvalidInput,
        client.pastePane(0, &.{ 0x80, 0xff }),
    );
    try testing.expectError(error.PaneUnknown, client.pastePane(99, "text"));
    try testing.expectEqual(next_token, client.channel.next_token);
    try testing.expectEqualStrings("", client.outboundBytes());
}

test "control client paste keeps a large text in one argument" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    const payload = [_]u8{'x'} ** (64 * 1024);
    _ = try client.pastePane(0, &payload);
    var lines = std.mem.splitScalar(u8, client.outboundBytes(), '\n');
    _ = lines.next().?;
    const set_buffer = lines.next().?;
    try testing.expect(std.mem.startsWith(u8, set_buffer, "set-buffer -b remux-paste-"));
    try testing.expect(std.mem.endsWith(u8, set_buffer, "\""));
    try testing.expectEqual(
        "set-buffer -b ".len + client.paste_buffer.len + " -- \"\"".len + payload.len,
        set_buffer.len,
    );
}

test "control client paste is allocation atomic" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});

    var client = try ControlClient.init(testing.io, failing.allocator(), .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openWindowsTestClient(&client, &actions, "3.5a");

    // Each allocation of a paste fails in turn: building its commands, then
    // queueing them.
    const bytes = [_]u8{'x'} ** 8192;
    const next_token = client.channel.next_token;
    var failures: usize = 0;
    while (true) : (failures += 1) {
        failing.fail_index = failing.alloc_index + failures;
        if (client.pastePane(1, &bytes)) |_| break else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(next_token, client.channel.next_token);
            try testing.expectEqual(0, client.channel.pending.len());
            try testing.expectEqualStrings("", client.outboundBytes());
        }
    }
    try testing.expect(failures >= 2);
}

test "control client pane input validates without no-op mutation" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();

    try testing.expectError(error.NotReady, client.sendPaneInput(0, &.{}));
    try openPaneTestClient(&client, &actions);

    const next_token = client.channel.next_token;
    try client.sendPaneInput(0, &.{});
    try testing.expectEqual(next_token, client.channel.next_token);
    try testing.expectEqualStrings("", client.outboundBytes());
    try testing.expectError(error.PaneUnknown, client.sendPaneInput(99, &.{}));
    try testing.expectEqual(next_token, client.channel.next_token);
    try testing.expectEqualStrings("", client.outboundBytes());

    try client.sendPaneInput(0, "a");
    try client.sendPaneInput(0, "\n");
    try testing.expectEqualStrings(
        "send-keys -H -t %0 61\n" ++
            "send-keys -H -t %0 0a\n",
        client.outboundBytes(),
    );
}

test "control client pane input completion stays independently correlated" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openHydratingPaneTestClient(&client, &actions);

    const before = try client.enqueueCommand("display-message -p before");
    try client.sendPaneInput(0, "a");
    try client.sendPaneInput(0, "b");
    const after = try client.enqueueCommand("display-message -p after");
    try client.feed(
        "%begin 4 4 1\n%end 4 4 1\n" ++
            "%begin 5 5 1\n%end 5 5 1\n" ++
            "%begin 6 6 1\n%end 6 6 1\n" ++
            "%begin 7 7 1\n%end 7 7 1\n" ++
            "%begin 8 8 1\n%end 8 8 1\n" ++
            "%begin 9 9 1\nbefore\n%end 9 9 1\n" ++
            "%begin 10 10 1\n%end 10 10 1\n" ++
            "%begin 11 11 1\npane input rejected\n%error 11 11 1\n" ++
            "%begin 12 12 1\nafter\n%end 12 12 1\n",
        &actions,
    );

    try testing.expectEqual(4, actions.records.items.len);
    try testing.expectEqual(0, actions.records.items[0].pane_changed);
    try testing.expectEqual(before, actions.records.items[1].command_success);
    try testing.expect(actions.records.items[2] == .input_failed);
    try testing.expectEqual(after, actions.records.items[3].command_success);
    try testing.expectEqualStrings(
        "pane input rejected",
        actions.input_failure_body[0..actions.input_failure_len],
    );
}

test "control client pane input formatting failure is allocation atomic" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});

    var client = try ControlClient.init(testing.io, failing.allocator(), .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openPaneTestClient(&client, &actions);

    const bytes = [_]u8{'x'} ** 128;
    const next_token = client.channel.next_token;
    failing.fail_index = failing.alloc_index;
    try testing.expectError(
        error.OutOfMemory,
        client.sendPaneInput(0, &bytes),
    );
    try testing.expectEqual(next_token, client.channel.next_token);
    try testing.expectEqualStrings("", client.outboundBytes());
}

test "control client submits independent host commands in one outbound buffer" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openReadyTestClient(&client, &actions);

    const first = try client.enqueueCommand("display-message -p one");
    const second = try client.enqueueCommand("display-message -p two");
    try testing.expectEqualStrings(
        "display-message -p one\ndisplay-message -p two\n",
        client.outboundBytes(),
    );

    try client.feed(
        "%begin 9 9 1\none\n%end 9 9 1\n" ++
            "%begin 10 10 1\ntwo\n%end 10 10 1\n",
        &actions,
    );
    try testing.expectEqual(2, actions.records.items.len);
    try testing.expectEqual(first, actions.records.items[0].command_success);
    try testing.expectEqual(second, actions.records.items[1].command_success);
}

test "control client host group failure preserves later independent command" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openReadyTestClient(&client, &actions);

    var group: [3]channel_pkg.CommandToken = undefined;
    var later: [1]channel_pkg.CommandToken = undefined;
    try client.enqueueCommandGroup(&.{ "first", "second", "third" }, &group);
    try client.enqueueCommandGroup(&.{"later"}, &later);
    try testing.expectEqualStrings(
        "first ; second ; third\nlater\n",
        client.outboundBytes(),
    );

    try client.feed(
        "%begin 9 9 1\n%end 9 9 1\n" ++
            "%begin 10 10 1\nfailed\n%error 10 10 1\n" ++
            "%begin 11 11 1\n%end 11 11 1\n",
        &actions,
    );
    try testing.expectEqual(4, actions.records.items.len);
    try testing.expectEqual(group[0], actions.records.items[0].command_success);
    try testing.expectEqual(group[1], actions.records.items[1].command_error);
    try testing.expectEqual(group[2], actions.records.items[2].command_skipped.token);
    try testing.expectEqual(group[1], actions.records.items[2].command_skipped.cause);
    try testing.expectEqual(later[0], actions.records.items[3].command_success);
    try testing.expect(client.viewer.command_queue.empty());
    try testing.expectEqual(0, client.viewer.sent_command_count);
}

test "control client callback submission bypasses viewer correlation" {
    const testing = std.testing;

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    const Handler = struct {
        client: *ControlClient,
        token: ?channel_pkg.CommandToken = null,
        completion_count: usize = 0,

        pub fn controlClientAction(self: *@This(), action: ControlClient.Action) void {
            switch (action) {
                .windows => {
                    var tokens: [1]channel_pkg.CommandToken = undefined;
                    self.client.enqueueCommandGroup(
                        &.{"display-message -p host"},
                        &tokens,
                    ) catch @panic("callback submission failed");
                    self.token = tokens[0];
                },
                .command_complete => |completion| {
                    if (completion.token != self.token.?) {
                        @panic("wrong host completion token");
                    }
                    self.completion_count += 1;
                },
                else => {},
            }
        }
    };
    var handler: Handler = .{ .client = &client };

    try client.feed(
        "%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n",
        &handler,
    );
    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 2 2 1\n3.1\n%end 2 2 1\n" ++
            "%begin 3 3 1\n" ++
            "$42 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell\n" ++
            "%end 3 3 1\n",
        &handler,
    );
    try testing.expect(handler.token != null);
    try testing.expect(std.mem.startsWith(
        u8,
        client.outboundBytes(),
        "display-message -p host\n",
    ));
    try testing.expectEqual(0, handler.completion_count);

    try client.consumeOutbound(client.outboundBytes().len);
    try client.feed(
        "%begin 4 4 1\nhost\n%end 4 4 1\n" ++
            "%begin 5 5 1\n%end 5 5 1\n" ++
            "%begin 6 6 1\n%end 6 6 1\n" ++
            "%begin 7 7 1\n%end 7 7 1\n" ++
            "%begin 8 8 1\n%end 8 8 1\n" ++
            "%begin 9 9 1\n%end 9 9 1\n",
        &handler,
    );
    try testing.expectEqual(1, handler.completion_count);
}

test "control client command admission rejects without mutation" {
    const testing = std.testing;
    const sentinel: channel_pkg.CommandToken = @enumFromInt(999);

    var client = try ControlClient.init(testing.io, testing.allocator, .{});
    defer client.deinit();
    var token = [1]channel_pkg.CommandToken{sentinel};
    try testing.expectError(
        error.NotReady,
        client.enqueueCommandGroup(&.{"valid"}, &token),
    );
    try testing.expectEqual(sentinel, token[0]);
    try testing.expect(client.viewer.command_queue.empty());
    try testing.expectEqualStrings("", client.outboundBytes());

    var actions: TestActions = .{};
    defer actions.deinit();
    try openReadyTestClient(&client, &actions);
    try testing.expectError(
        error.InvalidCommand,
        client.enqueueCommandGroup(&.{}, &.{}),
    );
    try testing.expectError(
        error.InvalidCommand,
        client.enqueueCommandGroup(&.{"one\ntwo"}, &token),
    );
    try testing.expectError(
        error.InvalidTokenCount,
        client.enqueueCommandGroup(&.{ "one", "two" }, &token),
    );
    try testing.expectEqual(sentinel, token[0]);
    try testing.expect(client.viewer.command_queue.empty());
    try testing.expectEqualStrings("", client.outboundBytes());
}

test "control client allocation failure leaves submission atomic" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});

    var client = try ControlClient.init(testing.io, failing.allocator(), .{});
    defer client.deinit();
    var actions: TestActions = .{};
    defer actions.deinit();
    try openReadyTestClient(&client, &actions);

    const command = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(command);
    @memset(command, 'x');
    var token: [1]channel_pkg.CommandToken = undefined;

    failing.fail_index = failing.alloc_index;
    try testing.expectError(
        error.OutOfMemory,
        client.enqueueCommandGroup(&.{command}, &token),
    );
    try testing.expect(client.viewer.command_queue.empty());
    try testing.expectEqualStrings("", client.outboundBytes());

    failing.fail_index = std.math.maxInt(usize);
    try client.enqueueCommandGroup(&.{"later"}, &token);
    try testing.expectEqualStrings("later\n", client.outboundBytes());
}
