const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const testing = std.testing;
const assert = @import("../../quirks.zig").inlineAssert;
const size = @import("../../terminal/size.zig");
const CircBuf = @import("../../datastruct/main.zig").CircBuf;
const CursorStyle = @import("../../terminal/cursor.zig").Style;
const Hyperlink = @import("../../terminal/hyperlink.zig").Hyperlink;
const Screen = @import("../../terminal/Screen.zig");
const ScreenSet = @import("../../terminal/ScreenSet.zig");
const Style = @import("../../terminal/style.zig").Style;
const SharedTerminal = @import("../Shared.zig");
const Terminal = @import("../../terminal/Terminal.zig");
const TerminalStream = @import("../../terminal/stream_terminal.zig").Stream;
const mouse = @import("../../terminal/mouse.zig");
const RGB = @import("../../terminal/color.zig").RGB;
const Layout = @import("../../terminal/tmux/layout.zig").Layout;
const control = @import("control.zig");
const output = @import("output.zig");
const PendingRemainder = @import("pending.zig").Remainder;
const resize = @import("resize.zig");

const log = std.log.scoped(.terminal_tmux_viewer);

/// An incomplete UTF-8 sequence at the end of ignored hydration output.
/// A valid sequence can have at most three bytes before its final byte.
const Utf8Carry = struct {
    bytes: [3]u8 = undefined,
    len: u2 = 0,

    fn update(self: *Utf8Carry, data: []const u8) void {
        var tail: [6]u8 = undefined;
        var tail_len: usize = 0;

        if (data.len < self.bytes.len) {
            const carry = self.slice();
            @memcpy(tail[0..carry.len], carry);
            tail_len = carry.len;
        }

        const data_tail = data[data.len -| self.bytes.len..];
        @memcpy(tail[tail_len..][0..data_tail.len], data_tail);
        tail_len += data_tail.len;

        const suffix = incompleteUtf8Suffix(tail[0..tail_len]);
        @memcpy(self.bytes[0..suffix.len], suffix);
        self.len = @intCast(suffix.len);
    }

    fn slice(self: *const Utf8Carry) []const u8 {
        return self.bytes[0..self.len];
    }

    fn clear(self: *Utf8Carry) void {
        self.len = 0;
    }

    fn incompleteUtf8Suffix(data: []const u8) []const u8 {
        if (data.len == 0) return &.{};

        var start = data.len - 1;
        while (start > 0 and isContinuation(data[start])) start -= 1;

        const expected_len: usize = switch (data[start]) {
            0xC2...0xDF => 2,
            0xE0...0xEF => 3,
            0xF0...0xF4 => 4,
            else => return &.{},
        };
        const actual_len = data.len - start;
        if (actual_len >= expected_len) return &.{};
        for (data[start + 1 ..]) |byte| {
            if (!isContinuation(byte)) return &.{};
        }

        return data[start..];
    }

    fn isContinuation(byte: u8) bool {
        return byte >= 0x80 and byte <= 0xBF;
    }
};

/// Terminal state that must not affect replay of a captured grid. The pen,
/// the character sets and an open hyperlink are the program's, and tmux
/// reports none of them: the replay runs without them, and they're put back
/// on the screen the program is on.
const SnapshotReplayState = struct {
    modes: @FieldType(Terminal, "modes"),
    scrolling_region: Terminal.ScrollingRegion,

    /// The screen active when the replay began, and the program's state on
    /// it. Owns `hyperlink`.
    screen_key: ScreenSet.Key,
    pen: Style,
    charset: Screen.CharsetState,
    hyperlink: ?Hyperlink,

    /// The pen of the replayed screen, when it isn't that one.
    replayed_pen: ?Style,

    /// Make `key`'s screen active for the replay of its grid.
    fn begin(terminal: *Terminal, key: ScreenSet.Key) !SnapshotReplayState {
        const screen = terminal.screens.active;
        const hyperlink: ?Hyperlink = if (screen.cursor.hyperlink) |link| try link.dupe(screen.alloc) else null;
        errdefer if (hyperlink) |link| link.deinit(screen.alloc);
        const screen_key = terminal.screens.active_key;
        screen.endHyperlink();
        _ = try terminal.switchScreen(key);

        const replayed = terminal.screens.active;
        const saved: SnapshotReplayState = .{
            .modes = terminal.modes,
            .scrolling_region = terminal.scrolling_region,
            .screen_key = screen_key,
            .pen = screen.cursor.style,
            .charset = screen.charset,
            .hyperlink = hyperlink,
            .replayed_pen = if (replayed == screen) null else replayed.cursor.style,
        };
        replayed.charset = .{};
        try terminal.setAttribute(.unset);
        terminal.modes.set(.insert, false);
        terminal.modes.set(.origin, false);
        terminal.modes.set(.linefeed, true);
        terminal.modes.set(.wraparound, true);
        terminal.modes.set(.enable_left_and_right_margin, false);
        terminal.scrolling_region = .{
            .top = 0,
            .bottom = terminal.rows - 1,
            .left = 0,
            .right = terminal.cols - 1,
        };
        return saved;
    }

    fn restore(self: SnapshotReplayState, terminal: *Terminal) void {
        terminal.modes = self.modes;
        terminal.scrolling_region = self.scrolling_region;
        if (self.replayed_pen) |pen| restorePen(terminal.screens.active, pen);

        // The screen exists, so switching back to it can't fail. The switch
        // ends a hyperlink the replay left open and brings the replay's
        // character sets along, so they're put back after it.
        _ = terminal.switchScreen(self.screen_key) catch unreachable;
        const screen = terminal.screens.active;
        screen.charset = self.charset;
        restorePen(screen, self.pen);
        if (self.hyperlink) |link| {
            defer link.deinit(screen.alloc);
            reopenHyperlink(screen, link);
        }
    }

    /// As DECRC does, a pen that can't be restored is lost, not the cells.
    fn restorePen(screen: *Screen, pen: Style) void {
        screen.cursor.style = pen;
        screen.manualStyleUpdate() catch |err| {
            log.warn("failed to restore the pen after a replay err={}", .{err});
            screen.cursor.style = .{};
            screen.manualStyleUpdate() catch unreachable;
        };
    }

    /// Open the hyperlink again with its own id, so cells printed after the
    /// replay belong to the same link as those before it.
    fn reopenHyperlink(screen: *Screen, link: Hyperlink) void {
        const result = switch (link.id) {
            .explicit => |id| screen.startHyperlink(link.uri, id),
            .implicit => |id| implicit: {
                const next = screen.cursor.hyperlink_implicit_id;
                screen.cursor.hyperlink_implicit_id = id;
                defer screen.cursor.hyperlink_implicit_id = next;
                break :implicit screen.startHyperlink(link.uri, null);
            },
        };
        result catch |err| log.warn("failed to reopen a hyperlink after a replay err={}", .{err});
    }
};

// TODO: A list of TODOs as I think about them.
// - We need to make startup more robust so session and block can happen
//   out of order.
// - We should note what the active window pane is on the tmux side;
//   we can use this at least for initial focus.

// NOTE: There is some fragility here that can possibly break if tmux
// changes their implementation. In particular, the order of notifications
// and assurances about what is sent when are based on reading the tmux
// source code as of Dec, 2025. These aren't documented as fixed.
//
// I've tried not to depend on anything that seems like it'd change
// in the future. For example, it seems reasonable that command output
// always comes before session attachment. But, I am noting this here
// in case something breaks in the future we can consider it. We should
// be able to easily unit test all variations seen in the real world.

/// The initial capacity of the command queue. We dynamically resize
/// as necessary so the initial value isn't that important, but if we
/// want to feel good about it we should make it large enough to support
/// our most realistic use cases without resizing.
const COMMAND_QUEUE_INITIAL = 8;

/// A viewer is a tmux control mode client that attempts to create
/// a remote view of a tmux session, including providing the ability to send
/// new input to the session.
///
/// This is the primary use case for tmux control mode, but technically
/// tmux control mode clients can do anything a normal tmux client can do,
/// so the `control.zig` and other files in this folder are more general
/// purpose.
///
/// This struct helps move through a state machine of connecting to a tmux
/// session, negotiating capabilities, listing window state, etc.
///
/// ## Viewer Lifecycle
///
/// The viewer waits for tmux's initial response and session notification,
/// then enters its command queue. It queries the tmux version and the complete
/// window layout. Every newly discovered pane is hydrated by one ordered
/// command group:
///
/// ```
/// pane state -> primary history -> saved primary -> current screen -> pending
/// ```
///
/// Tmux returns one FIFO response block for each command. Output received
/// before a pane's final pending response is covered by the snapshots and is
/// not rendered independently. The pane becomes live only after its canonical
/// screen, cursors, modes, and retained VT parser state are restored.
///
/// tmux refuses a capture for a pane that closed before its group ran and
/// skips the rest of the group. The panes of that group it still lists
/// afterwards are hydrated again by a new group.
///
/// ## Error Handling
///
/// At any point, if an unrecoverable error occurs or tmux sends `%exit`,
/// the viewer transitions to the `defunct` state and emits an `.exit` action.
///
/// A capture whose reply is too large for the control parser is taken again
/// with less once the pane is live: half the history rows tmux has, or the
/// screens without styles. Pending output too large to keep is the start of
/// an escape sequence the program hasn't finished; the rest of it, arriving
/// as output, is read past by tmux's rules and never reaches the pane's
/// parser.
///
/// ## Session Changes
///
/// When `%session-changed` is received during `command_queue` state, the
/// viewer resets itself completely: clears all windows/panes, emits an
/// empty windows action, and restarts the `list_windows` flow for the new
/// session.
///
pub const Viewer = struct {
    /// Oldest tmux release with every command required by pane hydration.
    pub const minimum_tmux_version = "3.1";

    /// I/O implementation used for all internal state.
    io: std.Io,

    /// Allocator used for all internal state.
    alloc: Allocator,

    options: Options,

    /// Current state of the state machine.
    state: State,

    /// The current session ID we're attached to.
    session_id: usize,

    /// The owned name of the current session.
    session_name: []const u8,

    /// The tmux server version string (e.g., "3.5a"). We capture this
    /// on startup because it will allow us to change behavior between
    /// versions as necessary.
    tmux_version: []const u8,

    /// Commands waiting for their FIFO-correlated response blocks.
    command_queue: CommandQueue,

    /// Commands at the front of `command_queue` that have been emitted but
    /// have not received their correlated completion yet.
    sent_command_count: usize,

    /// The windows in the current session.
    windows: std.ArrayList(Window),

    /// The panes in the current session, mapped by pane ID.
    panes: PanesMap,

    /// Incomplete UTF-8 prefixes received before their pane is discovered.
    untracked_utf8: std.AutoArrayHashMapUnmanaged(usize, Utf8Carry),

    /// The resize group waiting for its reply, and the newest client size
    /// asked for since. Each group's samples bracket exactly one tmux
    /// resize.
    resize_inflight: ?ResizeInflight = null,

    /// A pane's rectangle isn't the one the host was last told
    /// (`takePaneRectChanges`).
    rects_changed: bool = false,
    resize_pending: ?ClientSize = null,

    /// The resize sent behind `resize_inflight` in the same write: a window
    /// size moving to another window is cleared and set in two groups, so
    /// each still brackets one tmux resize, for one round trip.
    resize_next: ?ResizeInflight = null,

    /// The window size the host asked for last, and the one tmux last
    /// accepted. tmux keeps a window's size until it's cleared, also after
    /// the client moves to another session, so `window_size_applied` is
    /// carried across a session change.
    window_size_wanted: ?WindowSize = null,
    window_size_applied: ?WindowSize = null,

    /// A `hydration_recheck` is queued and hasn't been answered.
    hydration_recheck_queued: bool = false,

    /// The arena used for the prior action allocated state. This contains
    /// the contents for the actions as well as the actions slice itself.
    action_arena: ArenaAllocator.State,

    /// A single action pre-allocated that we use for single-action
    /// returns (common). This ensures that we can never get allocation
    /// errors on single-action returns, especially those such as `.exit`.
    action_single: [1]Action,

    pub const CommandQueue = CircBuf(QueuedCommand, undefined);
    pub const PanesMap = std.AutoArrayHashMapUnmanaged(usize, *Pane);

    const ResizeInflight = struct {
        /// Owns `before` and `after`.
        arena: ArenaAllocator,
        before: []const resize.Sample = &.{},

        /// Panes whose output arrived while the resize was in flight. tmux
        /// sends each pane's output in order and holds a reply only behind
        /// output queued before it, so one pane's later output can pass the
        /// reply only while another pane's earlier output is still queued.
        /// That output also arrives before the reply. With output from at
        /// most one pane, nothing was reordered around the resize.
        output_panes: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,

        failed: bool = false,

        /// The panes whose screens the group captures after the after
        /// sample, in the group's order (see `beginResize`), and the after
        /// sample's reply, kept until the last capture's.
        screens: []ScreenCapture = &.{},
        after: ?[]const u8 = null,

        const ScreenCapture = struct {
            capture: Command.CaptureScreen,

            /// Null until the capture succeeds.
            reply: ?[]const u8 = null,
        };

        fn deinit(self: *ResizeInflight, alloc: Allocator) void {
            self.output_panes.deinit(alloc);
            self.arena.deinit();
        }

        /// The pane's captured screen, if the group captured it.
        fn screenReply(self: *const ResizeInflight, pane_id: usize) ?[]const u8 {
            for (self.screens) |screen| {
                if (screen.capture.id == pane_id) return screen.reply;
            }
            return null;
        }

        /// Whether this capture is the group's last member.
        fn lastScreen(self: *const ResizeInflight, pane_id: usize) bool {
            return self.screens.len > 0 and self.screens[self.screens.len - 1].capture.id == pane_id;
        }
    };

    pub const ClientSize = struct {
        columns: size.CellCountInt,
        rows: size.CellCountInt,
    };

    /// One window's size, which tmux uses for it instead of the client's.
    pub const WindowSize = struct {
        window_id: usize,
        size: ClientSize,
    };

    pub const Options = struct {
        /// Byte limit forwarded directly to each newly created pane Terminal's
        /// local scrollback. Zero disables retained scrollback. This is
        /// independent of `history_line_limit`, which controls the number of
        /// remote tmux history rows requested.
        max_scrollback: usize = 10_000,

        /// Maximum history rows requested when a pane is first discovered.
        /// Null captures all available history; zero skips the history
        /// capture. This is independent of Terminal's byte-based scrollback
        /// storage limit.
        history_line_limit: ?usize = null,

        /// Initial control-client grid reported before the first topology
        /// query. Null leaves sizing to tmux.
        initial_client_size: ?ClientSize = null,
    };

    pub const ExitReason = union(enum) {
        server_exit: []const u8,
        unsupported_version: []const u8,
        client_failure,
    };

    /// What a `pane_changed` action reports about the pane.
    pub const PaneChange = struct {
        pane_id: usize,

        /// The pane's program set synchronized output (mode 2026) and hasn't
        /// reset it, so the pane's renderer draws nothing new. The terminal
        /// has no clock: a hold whose reset never arrives, because the
        /// program died mid-frame or tmux dropped the output, lasts until
        /// the host ends it with `endRenderHold` after a timeout.
        render_hold: bool,

        /// Counts the holds the pane's output has begun. A hold that ends
        /// and begins again between two reports, even within one output, is
        /// a new hold, so a host timing holds starts its timeout again.
        render_hold_generation: u64,
    };

    pub const Action = union(enum) {
        /// Tmux has closed the control mode connection, we should end
        /// our viewer session in some way.
        exit: ExitReason,

        /// Send one explicit command group to tmux. Member text is already
        /// serialized without transport delimiters and is borrowed until the
        /// next Viewer input. Call `CommandGroup.write` to produce the exact
        /// tmux wire form when using Viewer without ControlClient.
        command: CommandGroup,

        /// Windows changed. This may add, remove or change windows. The
        /// caller is responsible for diffing the new window list against
        /// the prior one. Remember that for a given Viewer, window IDs
        /// are guaranteed to be stable. Additionally, tmux (as of Dec 2025)
        /// never reuses window IDs within a server process lifetime.
        windows: []const Window,

        /// A pane's canonical terminal became live or received live output.
        /// The pane exists in `Viewer.panes` and is already updated when this
        /// action is emitted.
        pane_changed: PaneChange,

        pub fn format(self: Action, writer: *std.Io.Writer) !void {
            const T = Action;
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
                            // Window embeds ArenaAllocator.State; dumping
                            // `{any}` walks freed/poisoned arena nodes.
                            []const Window => try writer.print("[{d} windows]", .{value.len}),
                            else => try writer.print("{any}", .{value}),
                        }
                    }
                }

                try writer.writeAll(" }");
            }
        }
    };

    pub const CommandGroup = struct {
        members: []const []const u8,

        /// Serialize one tmux command line: members joined by ` ; ` and one
        /// trailing newline. Member text itself never contains CR or LF.
        pub fn write(
            self: CommandGroup,
            writer: *std.Io.Writer,
        ) std.Io.Writer.Error!void {
            assert(self.members.len > 0);
            for (self.members, 0..) |member, i| {
                assert(member.len > 0);
                assert(std.mem.indexOfAny(u8, member, "\r\n") == null);
                if (i != 0) try writer.writeAll(" ; ");
                try writer.writeAll(member);
            }
            try writer.writeByte('\n');
        }
    };

    pub const CommandCompletion = union(enum) {
        success: []const u8,

        /// Tmux ran the command and returned `%error`.
        failure,

        /// Tmux didn't run the command: an earlier member of its group
        /// failed.
        skipped,

        /// Tmux ran the command, but its reply exceeded the control parser's
        /// limit and was dropped, save its start.
        too_large: []const u8,
    };

    pub const Input = union(enum) {
        /// The implicit control-mode attach command completed successfully.
        handshake_ok,

        /// Completion of exactly one previously emitted command member.
        command_complete: CommandCompletion,

        /// Raw tmux input. This is retained as a thin adapter for callers
        /// using Viewer directly; ControlClient uses the canonical inputs.
        tmux: control.Notification,
    };

    pub const Window = struct {
        id: usize,
        name: []const u8,
        width: usize,
        height: usize,
        is_zoomed: bool,
        is_active: bool,
        active_pane_id: usize,
        layout_arena: ArenaAllocator.State,
        layout: Layout,
        visible_layout: Layout,

        /// The edge where tmux draws the window's pane status lines
        /// (`pane-border-status`), as the panes' sizes last showed it.
        pane_status: PaneStatus = .none,

        pub const PaneStatus = enum { none, top, bottom };

        pub fn deinit(self: *Window, alloc: Allocator) void {
            if (self.name.len > 0) alloc.free(self.name);
            self.layout_arena.promote(alloc).deinit();
        }
    };

    pub const Pane = struct {
        alloc: Allocator,
        terminal_owner: *SharedTerminal,
        stream: TerminalStream,
        current_command: []const u8 = "",
        current_path: []const u8 = "",
        phase: Phase = .initial_hydrating,
        active_screen: ScreenSet.Key = .primary,
        has_history: bool = false,
        cursor: ?CursorPosition = null,
        saved_primary_cursor: ?CursorPosition = null,
        utf8_carry: Utf8Carry = .{},

        /// The rest of an escape sequence whose pending capture was too
        /// large to keep. The program's output is read past it before the
        /// pane's parser gets any.
        pending_remainder: ?PendingRemainder = null,

        /// Output that arrived after tmux paused this pane for a recapture.
        /// It postdates the snapshot and is applied after it.
        replay: std.ArrayList(u8) = .empty,

        /// Whether output while `.refreshing` is kept for replay (a paused
        /// recapture) or already covered by the snapshot (tmux 3.1, which
        /// can't pause a pane).
        replay_output: bool = false,

        /// The replies of a recapture. The pane stays shown while it's
        /// recaptured, so they're applied together when the last arrives.
        snapshot: Snapshot = .{},

        /// `Terminal.region_rows_scrolled_out` when the mirror last matched
        /// tmux. A later scroll of a region below the top row put rows into
        /// tmux's history but not the mirror's, so rows pulled back by a
        /// resize would differ.
        region_rows_baseline: u64 = 0,

        /// The pane's window isn't shown and the mirror no longer matches
        /// tmux. It's recaptured when its window becomes active.
        stale: bool = false,

        /// Resized while the alternate screen was active. tmux keeps the
        /// normal screen at its old size until the program leaves the
        /// alternate screen, so the pane is recaptured then.
        primary_stale: bool = false,

        /// Rows of tmux's normal screen in the last snapshot taken while the
        /// alternate screen was active: the height tmux keeps it at until
        /// the program leaves.
        saved_primary_rows: usize = 0,

        /// tmux's history rows in the pane's latest state reply.
        history_size: usize = 0,

        /// History rows captured in place of `Options.history_line_limit`,
        /// fewer than a capture whose reply was too large to keep.
        history_line_limit: ?usize = null,

        /// The last styled screen capture's reply was too large to keep, so
        /// the next capture is plain.
        plain_screens: bool = false,

        /// The pane's size in tmux's latest layout. A live mirror of another
        /// size was resized by something other than a resize this Viewer
        /// sent, and can't follow it exactly.
        layout_cols: size.CellCountInt = 0,
        layout_rows: size.CellCountInt = 0,

        /// The pane's cell in the layout that last sized it.
        cell: Cell = .{},

        /// Where the pane's terminal is in its cell: computed from the
        /// layout when it changes, and tmux's own once a reply has it.
        inset: Inset = .{},

        /// The scrollbar tmux keeps part of the cell for while the program
        /// shows its normal screen (`pane-scrollbars`), as tmux's place for
        /// the pane last showed it. None for a pane whose option is off.
        /// Null for one whose option may give it a scrollbar, until tmux has
        /// reported its place with its normal screen showing.
        bar: ?Bar = null,

        /// The pane's `alternate-screen` option in its last state from tmux.
        /// With it off tmux stays on the normal screen, at the normal
        /// screen's size, when the program asks for the alternate one.
        alternate_screen: bool = true,

        /// Whether the mirror showed the alternate screen when
        /// `unlockTerminal` last ran.
        shows_alternate: bool = false,

        /// The mirror's grid, as `unlockTerminal` last found it.
        grid: Grid,

        /// The rectangle the host was last told
        /// (`Viewer.takePaneRectChanges`).
        reported: Rect = .{},

        /// See `PaneChange.render_hold_generation`.
        render_hold_generation: u64 = 0,

        /// Times tmux refused one of this pane's own first-hydration
        /// captures. A pane it refuses has closed and isn't listed again, so
        /// one it lists after refusing it twice is a real failure. A capture
        /// tmux skipped after refusing another pane says nothing about this
        /// one and isn't counted.
        hydration_refusals: u2 = 0,

        /// tmux refused or skipped one of this pane's first-hydration
        /// captures, and the pane waits for tmux to list the session's panes.
        awaiting_recheck: bool = false,

        pub const Phase = enum {
            initial_hydrating,

            /// Waiting for tmux to pause this pane's output before a
            /// recapture. Output until then is covered by the snapshot.
            refresh_pausing,

            refreshing,
            live,
        };

        const CursorPosition = struct {
            x: size.CellCountInt,
            y: size.CellCountInt,

            /// tmux reports a cursor waiting to wrap at the right edge one
            /// column past the last; Ghostty keeps it on the last column.
            pending_wrap: bool = false,
        };

        const Snapshot = struct {
            parts: std.EnumArray(Part, ?[]u8) = .initFill(null),

            const Part = enum { state, history, saved_visible, visible };

            fn keep(
                self: *Snapshot,
                alloc: Allocator,
                part: Part,
                content: []const u8,
            ) Allocator.Error!void {
                const copy = try alloc.dupe(u8, content);
                if (self.parts.get(part)) |old| alloc.free(old);
                self.parts.set(part, copy);
            }

            fn deinit(self: *Snapshot, alloc: Allocator) void {
                for (&self.parts.values) |*part| {
                    if (part.*) |content| alloc.free(content);
                    part.* = null;
                }
            }
        };

        fn restoreCursor(screen: *Screen, position: ?CursorPosition) void {
            const pos = position orelse return;
            if (pos.x >= screen.pages.cols or pos.y >= screen.pages.rows) return;
            screen.cursorAbsolute(pos.x, pos.y);
            screen.cursor.pending_wrap = pos.pending_wrap;
        }

        fn init(
            io: std.Io,
            alloc: Allocator,
            terminal_opts: Terminal.Options,
        ) Allocator.Error!*Pane {
            const self = try alloc.create(Pane);
            errdefer alloc.destroy(self);

            const terminal_owner = try SharedTerminal.init(io, alloc, terminal_opts);
            errdefer terminal_owner.release();

            self.* = .{
                .alloc = alloc,
                .terminal_owner = terminal_owner,
                .stream = terminalStream(&terminal_owner.terminal),
                .grid = .{ .columns = terminal_opts.cols, .rows = terminal_opts.rows },
            };
            return self;
        }

        /// A stream over the pane's terminal that counts the holds its output
        /// begins. Whether a hold is on comes from the terminal's mode: the
        /// mirror's resizes and recaptures end holds without telling the
        /// stream.
        fn terminalStream(terminal: *Terminal) TerminalStream {
            var stream = terminal.vtStream();
            stream.handler.effects.render_hold = &renderHold;
            stream.handler.effects.screen_switched = &screenSwitched;
            return stream;
        }

        /// The mirror switched screens. tmux shows a scrollbar beside the
        /// normal screen only, and resizes the pane as it parses the
        /// program's switch, so the bytes after it are drawn for the new
        /// width. The mirror takes that width here, before it parses them.
        fn screenSwitched(handler: *TerminalStream.Handler, cause: TerminalStream.Handler.ScreenSwitch) void {
            const stream: *TerminalStream = @fieldParentPtr("handler", handler);
            const pane: *Pane = @fieldParentPtr("stream", stream);
            switch (cause) {
                .mode => {},

                // tmux's reset leaves a pane on its alternate screen, with
                // the normal screen and its history kept for the program's
                // return. The mirror's reset has dropped them, so the pane
                // is loaded from tmux again.
                .reset => {
                    pane.stale = true;
                    return;
                },
            }

            // tmux passes the request on without switching, and the pane
            // keeps its size.
            if (!pane.alternate_screen) return;

            const t = &pane.terminal_owner.terminal;
            const alternate = t.screens.active_key == .alternate;
            const bar = pane.bar orelse {
                // The pane's option may give it a scrollbar, and it has only
                // been seen on its alternate screen, which shows none.
                // Leaving the alternate screen recaptures the pane, and
                // that measures it.
                if (!alternate) pane.primary_stale = true;
                return;
            };
            if (bar.columns == 0 or pane.cell.columns == 0) return;
            const columns = paneColumns(pane.cell.columns, bar, alternate);
            if (columns.count != t.cols) {
                t.resize(pane.alloc, .{ .cols = columns.count, .rows = t.rows }) catch return;
                pane.layout_cols = columns.count;
            }
            pane.inset.left = columns.left;
        }

        fn renderHold(handler: *TerminalStream.Handler, held: bool) void {
            if (!held) return;
            const stream: *TerminalStream = @fieldParentPtr("handler", handler);
            const pane: *Pane = @fieldParentPtr("stream", stream);
            pane.render_hold_generation +%= 1;
        }

        /// Feed the program's output to the pane's parser, past the rest of
        /// a dropped pending sequence. The caller holds the pane's terminal
        /// lock.
        fn nextOutput(self: *Pane, data: []const u8) void {
            const remainder = if (self.pending_remainder) |*r| r else return self.stream.nextSlice(data);
            const rest = for (data, 0..) |c, i| switch (remainder.next(c)) {
                .skip => {},
                .execute => self.stream.nextSlice(data[i..][0..1]),
                .end => break data[i + 1 ..],
                .escape => break data[i..],
            } else return;
            self.pending_remainder = null;
            self.stream.nextSlice(rest);
        }

        /// The grid of a pane's terminal. It is tmux's own size for the
        /// pane, as tmux's state and resizes give it to the mirror, and not
        /// the size of the pane's layout cell: tmux keeps part of a cell for
        /// itself where it draws a pane-border-status line or a scrollbar,
        /// and a zoomed pane has the window's size.
        pub const Grid = struct {
            columns: size.CellCountInt = 0,
            rows: size.CellCountInt = 0,
        };

        /// A pane's cell in what its window shows: its place in the window's
        /// layout, or the whole window for the pane a zoomed window shows.
        /// `at_top` and `at_bottom` say whether the cell reaches those edges.
        pub const Cell = struct {
            x: usize = 0,
            y: usize = 0,
            columns: size.CellCountInt = 0,
            rows: size.CellCountInt = 0,
            at_top: bool = false,
            at_bottom: bool = false,
        };

        /// Where a pane's terminal starts in its cell: the columns tmux
        /// keeps left of it (a scrollbar on the left) and the rows above it
        /// (a pane status line at the top).
        pub const Inset = struct {
            left: size.CellCountInt = 0,
            top: size.CellCountInt = 0,
        };

        /// A pane's scrollbar: the columns it takes with its padding, and
        /// the side of the pane it is on.
        pub const Bar = struct {
            columns: size.CellCountInt = 0,
            left: bool = false,
        };

        /// A pane's terminal in what its window shows, which the host places
        /// and sizes the pane's view for.
        pub const Rect = struct {
            x: usize = 0,
            y: usize = 0,
            columns: size.CellCountInt = 0,
            rows: size.CellCountInt = 0,
        };

        pub fn rect(self: *const Pane) Rect {
            return .{
                .x = self.cell.x + self.inset.left,
                .y = self.cell.y + self.inset.top,
                .columns = self.grid.columns,
                .rows = self.grid.rows,
            };
        }

        /// Whether tmux has the pane on its alternate screen.
        fn onAlternate(self: *const Pane) bool {
            return switch (self.phase) {
                .live => self.shows_alternate and self.alternate_screen,
                .initial_hydrating, .refresh_pausing, .refreshing => self.active_screen == .alternate,
            };
        }

        /// Lock the pane's mirror. The Viewer reaches the mirror only between
        /// this and `unlockTerminal`, which is what keeps `grid` the mirror's.
        fn lockTerminal(self: *Pane) *Terminal {
            const owner = self.terminal_owner;
            owner.mutex.lockUncancelable(owner.terminal.io());
            return &owner.terminal;
        }

        fn unlockTerminal(self: *Pane) void {
            const owner = self.terminal_owner;
            self.grid = .{ .columns = owner.terminal.cols, .rows = owner.terminal.rows };
            self.shows_alternate = owner.terminal.screens.active_key == .alternate;
            owner.mutex.unlock(owner.terminal.io());
        }

        /// The pane's report for a `pane_changed` action. The caller holds
        /// the pane's terminal lock.
        fn changeLocked(self: *const Pane, pane_id: usize) PaneChange {
            return .{
                .pane_id = pane_id,
                .render_hold = self.terminal_owner.terminal.modes.get(.synchronized_output),
                .render_hold_generation = self.render_hold_generation,
            };
        }

        fn change(self: *Pane, pane_id: usize) PaneChange {
            _ = self.lockTerminal();
            defer self.unlockTerminal();
            return self.changeLocked(pane_id);
        }

        /// End the pane's render hold, as a terminal's process runtime does
        /// when its timeout expires. Ending no hold changes nothing.
        pub fn endRenderHold(self: *Pane) void {
            const t = self.lockTerminal();
            defer self.unlockTerminal();
            t.modes.set(.synchronized_output, false);
        }

        /// Retain the pane's canonical terminal for use beyond this Pane's
        /// lifetime. The caller must release the returned owner.
        pub fn retainTerminal(self: *const Pane) *SharedTerminal {
            return self.terminal_owner.retain();
        }

        pub fn deinit(self: *Pane, alloc: Allocator) void {
            if (self.current_command.len > 0) alloc.free(self.current_command);
            if (self.current_path.len > 0) alloc.free(self.current_path);
            self.replay.deinit(alloc);
            self.snapshot.deinit(alloc);
            self.stream.deinit();
            self.terminal_owner.release();
            alloc.destroy(self);
        }
    };

    /// Initialize a new viewer.
    ///
    /// The given allocator is used for all internal state. You must
    /// call deinit when you're done with the viewer to free it.
    pub fn init(
        io: std.Io,
        alloc: Allocator,
        options: Options,
    ) Allocator.Error!Viewer {
        // Create our initial command queue
        var command_queue: CommandQueue = try .init(alloc, COMMAND_QUEUE_INITIAL);
        errdefer command_queue.deinit(alloc);

        return .{
            .io = io,
            .alloc = alloc,
            .options = options,
            .state = .startup_block,
            // The default value here is meaningless. We don't get started
            // until we receive a session-changed notification which will
            // set this to a real value.
            .session_id = 0,
            .session_name = "",
            .tmux_version = "",
            .command_queue = command_queue,
            .sent_command_count = 0,
            .windows = .empty,
            .panes = .empty,
            .untracked_utf8 = .empty,
            .action_arena = .{},
            .action_single = undefined,
        };
    }

    pub fn deinit(self: *Viewer) void {
        {
            for (self.windows.items) |*window| window.deinit(self.alloc);
            self.windows.deinit(self.alloc);
        }
        {
            var it = self.command_queue.iterator(.forward);
            while (it.next()) |queued| queued.command.deinit(self.alloc);
            self.command_queue.deinit(self.alloc);
        }
        {
            var it = self.panes.iterator();
            while (it.next()) |kv| kv.value_ptr.*.deinit(self.alloc);
            self.panes.deinit(self.alloc);
        }
        self.untracked_utf8.deinit(self.alloc);
        if (self.resize_inflight) |*inflight| inflight.deinit(self.alloc);
        if (self.resize_next) |*inflight| inflight.deinit(self.alloc);
        if (self.session_name.len > 0) {
            self.alloc.free(self.session_name);
        }
        if (self.tmux_version.len > 0) {
            self.alloc.free(self.tmux_version);
        }
        self.action_arena.promote(self.alloc).deinit();
    }

    /// Rehydrate one live pane into its existing terminal. The caller owns
    /// tmux presentation policy and must enqueue any selection or layout
    /// command before this call. `submitter.submitPaneRefresh` is invoked
    /// synchronously after the pane enters the hydration barrier and must
    /// atomically enqueue the supplied semicolon-dependent command group.
    /// All access to Viewer and the submitter must be caller-serialized.
    pub fn refreshPane(
        self: *Viewer,
        pane_id: usize,
        submitter: anytype,
    ) !void {
        if (self.state != .command_queue) return error.NotReady;
        const pane = self.panes.get(pane_id) orelse return error.PaneUnknown;
        if (pane.phase != .live) return error.NotReady;

        // A recapture pauses the pane's output, which would void the
        // ordering a resize group relies on.
        if (self.resize_inflight != null) return error.NotReady;

        // ControlClient submits every Viewer group synchronously. Refusing a
        // refresh while a group is not yet submitted preserves one FIFO cut
        // between Viewer semantics and Channel framing.
        if (self.sent_command_count != self.command_queue.len()) {
            return error.NotReady;
        }

        var command_storage: [recapture_command_capacity]Command = undefined;
        const commands = self.recaptureCommands(pane_id, pane, &command_storage);

        // The formatted members live only through the synchronous submit.
        // The arena is independent of the action arena because refresh is
        // also valid from a host action callback.
        var arena = ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var members: [recapture_command_capacity][]const u8 = undefined;
        for (commands, 0..) |command, i| {
            var builder: std.Io.Writer.Allocating = .init(arena.allocator());
            command.formatCommand(&builder.writer) catch
                return error.OutOfMemory;
            members[i] = builder.writer.buffered();
        }

        // Reserve Viewer storage before changing the observable phase. The
        // Channel submit reserves all of its storage before mutation, so an
        // enqueue failure can restore the pane without a half-queued group.
        try self.command_queue.ensureUnusedCapacity(self.alloc, commands.len);
        const prior = pane.*;
        self.beginRecapture(pane);
        submitter.submitPaneRefresh(members[0..commands.len]) catch |err| {
            pane.phase = prior.phase;
            pane.utf8_carry = prior.utf8_carry;
            pane.stale = prior.stale;
            return err;
        };

        for (commands, 0..) |command, i| {
            self.command_queue.appendAssumeCapacity(.{
                .command = command,
                .group_end = i + 1 == commands.len,
                .refresh_pane_id = pane_id,
            });
        }
        self.sent_command_count += commands.len;
    }

    /// Resize the control client. When the reply arrives, tmux's resize of
    /// every pane is applied to its mirror with tmux's own row rules. While
    /// a resize or a recapture is in flight only the newest size is kept, and
    /// it's sent once they finish. `submitter.submitClientResize` must
    /// synchronously enqueue the supplied command group.
    pub fn setClientSize(
        self: *Viewer,
        client_size: ClientSize,
        submitter: anytype,
    ) !void {
        if (client_size.columns == 0 or client_size.rows == 0) return error.InvalidInput;
        switch (self.state) {
            .defunct => return error.NotReady,

            // Sent with the startup commands.
            .startup_block, .startup_session => {
                self.resize_pending = client_size;
                return;
            },

            .command_queue => {},
        }
        if (self.resize_inflight != null or self.recaptureInFlight()) {
            self.resize_pending = client_size;
            return;
        }
        if (self.sent_command_count != self.command_queue.len()) {
            return error.NotReady;
        }
        try self.submitResize(.{ .resize_client = client_size }, submitter);
        self.resize_pending = null;
    }

    /// Size one window with `refresh-client -C @window:size`, which tmux
    /// keeps for that window until it's cleared, whatever the client's
    /// size. One window is sized at a time: a size on another window is
    /// cleared in the same write. Each resize is sampled and followed as a
    /// client resize is. While a resize or a recapture is in flight only
    /// the newest request is kept, and it's sent once they finish, after a
    /// pending client size. A request tmux refuses isn't sent again.
    /// `submitter.submitClientResize` must synchronously enqueue each
    /// supplied command group.
    pub fn setWindowSize(
        self: *Viewer,
        window_id: usize,
        window_size: ClientSize,
        submitter: anytype,
    ) !void {
        if (window_size.columns == 0 or window_size.rows == 0) return error.InvalidInput;
        try self.windowSizeReady();
        for (self.windows.items) |window| {
            if (window.id == window_id) break;
        } else return error.WindowUnknown;
        try self.wantWindowSize(.{ .window_id = window_id, .size = window_size }, submitter);
    }

    /// Clear the size `setWindowSize` set, by its window's id, also after
    /// the client moved to another session.
    pub fn clearWindowSize(self: *Viewer, submitter: anytype) !void {
        try self.windowSizeReady();
        try self.wantWindowSize(null, submitter);
    }

    /// `refresh-client -C @window:size` exists from tmux 3.3.
    fn windowSizeReady(self: *const Viewer) error{ NotReady, Unsupported }!void {
        if (self.state != .command_queue or self.tmux_version.len == 0) return error.NotReady;
        if (!self.isAtLeastTmux(3, 3)) return error.Unsupported;
    }

    fn wantWindowSize(self: *Viewer, wanted: ?WindowSize, submitter: anytype) !void {
        if (self.resize_inflight != null or self.recaptureInFlight()) {
            self.window_size_wanted = wanted;
            return;
        }
        if (self.sent_command_count != self.command_queue.len()) {
            return error.NotReady;
        }

        // If a move's set can't be submitted after its clear was, the
        // earlier request stays, and the clear's reply sends it again.
        const prior = self.window_size_wanted;
        self.window_size_wanted = wanted;
        errdefer self.window_size_wanted = prior;
        var storage: [2]Command.WindowResize = undefined;
        for (self.windowResizes(&storage)) |window_resize| {
            try self.submitResize(.{ .resize_window = window_resize }, submitter);
        }
    }

    /// The window resizes that make tmux's window size the one asked for:
    /// none, a set, a clear, or on a move to another window a clear and
    /// then a set.
    fn windowResizes(
        self: *const Viewer,
        storage: *[2]Command.WindowResize,
    ) []const Command.WindowResize {
        const wanted = self.window_size_wanted;
        const applied = self.window_size_applied;
        if (std.meta.eql(wanted, applied)) return storage[0..0];
        var count: usize = 0;
        if (applied) |old| if (wanted == null or wanted.?.window_id != old.window_id) {
            storage[count] = .{ .window_id = old.window_id, .size = null };
            count += 1;
        };
        if (wanted) |new| {
            storage[count] = .{ .window_id = new.window_id, .size = new.size };
            count += 1;
        }
        return storage[0..count];
    }

    /// Send a resize group around `middle` now.
    fn submitResize(self: *Viewer, middle: Command, submitter: anytype) !void {
        var inflight = try self.beginResize();
        errdefer inflight.deinit(self.alloc);
        const count = resize_samples_len + inflight.screens.len;
        var arena = ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const members = try arena.allocator().alloc([]const u8, count);
        for (members, 0..) |*member, i| {
            var builder: std.Io.Writer.Allocating = .init(arena.allocator());
            resizeCommand(middle, inflight.screens, i).formatCommand(&builder.writer) catch
                return error.OutOfMemory;
            member.* = builder.writer.buffered();
        }

        try self.command_queue.ensureUnusedCapacity(self.alloc, count);
        try submitter.submitClientResize(members);
        self.appendResize(middle, inflight);
        self.sent_command_count += count;
    }

    /// The samples and the resize between them.
    const resize_samples_len = 3;

    /// Member `index` of a resize group around `middle`, a client or window
    /// resize: every pane sampled before and after it, then the screens the
    /// resize captures. In the same command line each is tmux's screen at
    /// the after sample, and a capture that fails can't make tmux skip the
    /// sample.
    fn resizeCommand(
        middle: Command,
        screens: []const ResizeInflight.ScreenCapture,
        index: usize,
    ) Command {
        return switch (index) {
            0 => .resize_sample_before,
            1 => middle,
            2 => .resize_sample_after,
            else => .{ .resize_screen = screens[index - resize_samples_len].capture },
        };
    }

    /// A resize group about to be sent. It captures the screen of the
    /// current window's pane that tmux narrows to its layout cell and widens
    /// again, which rows can't follow. A hidden window's pane is recaptured
    /// when its window is shown instead: a hidden pane that prints during a
    /// resize can't use its screen, and drawing it delays the shown window.
    fn beginResize(self: *const Viewer) Allocator.Error!ResizeInflight {
        var inflight: ResizeInflight = .{ .arena = .init(self.alloc) };
        errdefer inflight.deinit(self.alloc);
        const window = for (self.windows.items) |*window| {
            if (window.is_active) break window;
        } else return inflight;
        const pane_id = self.detouredPane(window) orelse return inflight;

        inflight.screens = try inflight.arena.allocator().alloc(ResizeInflight.ScreenCapture, 1);
        inflight.screens[0] = .{ .capture = .{
            .id = pane_id,
            .styled = !self.panes.get(pane_id).?.plain_screens,
        } };
        return inflight;
    }

    /// Queue a resize group, with room for its commands reserved.
    fn appendResize(self: *Viewer, middle: Command, inflight: ResizeInflight) void {
        const count = resize_samples_len + inflight.screens.len;
        for (0..count) |i| self.command_queue.appendAssumeCapacity(.{
            .command = resizeCommand(middle, inflight.screens, i),
            .group_end = i + 1 == count,
        });
        if (self.resize_inflight == null) {
            self.resize_inflight = inflight;
        } else {
            assert(self.resize_next == null);
            self.resize_next = inflight;
        }
    }

    /// The window's live zoomed pane, if its layout cell's width isn't the
    /// window's: every client resize narrows it to the cell and widens it
    /// again.
    fn detouredPane(self: *const Viewer, window: *const Window) ?usize {
        if (!window.is_zoomed) return null;
        const pane_id = switch (window.visible_layout.content) {
            .pane => |id| id,
            .horizontal, .vertical => return null,
        };
        const cell = resize.findCell(window.layout, pane_id) orelse return null;
        if (cell.cols == window.visible_layout.width) return null;
        const pane = self.panes.get(pane_id) orelse return null;
        if (pane.phase != .live or pane.stale) return null;
        return pane_id;
    }

    /// Queue a resize group from inside an input. It's emitted with that
    /// input's other commands.
    fn queueResize(self: *Viewer, middle: Command) Allocator.Error!void {
        var inflight = try self.beginResize();
        errdefer inflight.deinit(self.alloc);
        try self.command_queue.ensureUnusedCapacity(self.alloc, resize_samples_len + inflight.screens.len);
        self.appendResize(middle, inflight);
    }

    fn flushPendingResize(self: *Viewer) Allocator.Error!void {
        if (self.resize_inflight != null or self.recaptureInFlight()) return;
        if (self.resize_pending) |pending| {
            self.resize_pending = null;
            return self.queueResize(.{ .resize_client = pending });
        }
        var storage: [2]Command.WindowResize = undefined;
        for (self.windowResizes(&storage)) |window_resize| {
            try self.queueResize(.{ .resize_window = window_resize });
        }
    }

    fn recaptureInFlight(self: *const Viewer) bool {
        for (self.panes.values()) |pane| switch (pane.phase) {
            .refresh_pausing, .refreshing => return true,
            .initial_hydrating, .live => {},
        };
        return false;
    }

    /// A refresh state query, the hydration captures and a continue.
    const recapture_command_capacity = hydration_command_capacity + 2;

    /// The commands that start a recapture: a pause, whose reply sends the
    /// snapshot, or on tmux 3.1, which can't pause a pane, the snapshot
    /// itself.
    fn recaptureCommands(
        self: *const Viewer,
        pane_id: usize,
        pane: *const Pane,
        storage: *[recapture_command_capacity]Command,
    ) []const Command {
        if (self.supportsPanePause()) {
            storage[0] = .{ .pane_pause = pane_id };
            return storage[0..1];
        }
        storage[0] = .{ .pane_refresh_state = pane_id };
        const hydration = self.paneHydrationCommands(pane_id, pane, storage[1..]);
        return storage[0 .. hydration.len + 1];
    }

    fn beginRecapture(self: *const Viewer, pane: *Pane) void {
        pane.phase = if (self.supportsPanePause()) .refresh_pausing else .refreshing;
        pane.replay_output = false;
        pane.replay.clearRetainingCapacity();
        pane.snapshot.deinit(self.alloc);
        pane.utf8_carry.clear();
        pane.stale = false;
    }

    fn queueRecapture(self: *Viewer, pane_id: usize, pane: *Pane) Allocator.Error!void {
        var storage: [recapture_command_capacity]Command = undefined;
        const commands = self.recaptureCommands(pane_id, pane, &storage);
        try self.command_queue.ensureUnusedCapacity(self.alloc, commands.len);
        self.beginRecapture(pane);
        for (commands, 0..) |command, i| {
            self.command_queue.appendAssumeCapacity(.{
                .command = command,
                .group_end = i + 1 == commands.len,
                .refresh_pane_id = pane_id,
            });
        }
    }

    /// tmux paused the pane. Nothing it sends for the pane from now on is in
    /// the snapshot, so it's kept and applied after it.
    fn receivedPanePaused(self: *Viewer, pane_id: usize) Allocator.Error!void {
        const pane = self.panes.get(pane_id) orelse return;
        if (pane.phase != .refresh_pausing) return;

        var storage: [recapture_command_capacity]Command = undefined;
        storage[0] = .{ .pane_refresh_state = pane_id };
        const hydration = self.paneHydrationCommands(pane_id, pane, storage[1..]);
        storage[hydration.len + 1] = .{ .pane_continue = pane_id };
        const commands = storage[0 .. hydration.len + 2];

        try self.command_queue.ensureUnusedCapacity(self.alloc, commands.len);
        pane.phase = .refreshing;
        pane.replay_output = true;
        for (commands, 0..) |command, i| {
            self.command_queue.appendAssumeCapacity(.{
                .command = command,
                .group_end = i + 1 == commands.len,
                .refresh_pane_id = pane_id,
            });
        }
    }

    /// `refresh-client -A` exists from tmux 3.2.
    fn supportsPanePause(self: *const Viewer) bool {
        return self.isAtLeastTmux(3, 2);
    }

    /// From tmux 3.2 the command an `if-shell` runs is answered in a block
    /// of its own that is marked as the client's, after the `if-shell`'s.
    /// Before that the block is marked as the server's, which no command
    /// waits for.
    pub fn answersCommandsIfShellRuns(self: *const Viewer) bool {
        return self.isAtLeastTmux(3, 2);
    }

    fn isAtLeastTmux(self: *const Viewer, major: usize, minor: usize) bool {
        const version = parseTmuxVersion(self.tmux_version) orelse return false;
        return version.major > major or (version.major == major and version.minor >= minor);
    }

    /// Refresh the lightweight metadata for every pane in one known window.
    /// This does not enter a pane hydration barrier or capture terminal
    /// contents. The caller must synchronously enqueue the supplied command so
    /// Viewer and transport response ordering remain identical.
    pub fn refreshWindowPaneMetadata(
        self: *Viewer,
        window_id: usize,
        submitter: anytype,
    ) !void {
        if (self.state != .command_queue) return error.NotReady;
        for (self.windows.items) |window| {
            if (window.id == window_id) break;
        } else return error.WindowUnknown;

        const command: Command = .{ .pane_metadata = window_id };
        var builder: std.Io.Writer.Allocating = .init(self.alloc);
        defer builder.deinit();
        command.formatCommand(&builder.writer) catch
            return error.OutOfMemory;

        try self.command_queue.ensureUnusedCapacity(self.alloc, 1);
        try submitter.submitPaneMetadataRefresh(builder.writer.buffered());
        self.command_queue.appendAssumeCapacity(.{
            .command = command,
            .group_end = true,
        });
        self.sent_command_count += 1;
    }

    /// Send in an input event (such as a tmux protocol notification,
    /// keyboard input for a pane, etc.) and process it. The returned
    /// list is a set of actions to take as a result of the input prior
    /// to the next input. This list may be empty.
    pub fn next(self: *Viewer, input: Input) []const Action {
        // Developer note: this function must never return an error. If
        // an error occurs we must go into a defunct state or some other
        // state to gracefully handle it.
        const actions = switch (input) {
            .handshake_ok => self.nextHandshakeOk(),
            .command_complete => |completion| self.nextCommandCompletion(completion),
            .tmux => self.nextTmux(input.tmux),
        };

        // Output reaches one pane, whose rectangle `receivedOutput` has
        // checked. Any other input can move any pane.
        const is_output = input == .tmux and input.tmux == .output;
        if (!is_output) for (self.panes.values()) |pane| self.noteRect(pane);
        return actions;
    }

    fn nextHandshakeOk(self: *Viewer) []const Action {
        return switch (self.state) {
            .startup_block => handshake: {
                self.state = .startup_session;
                break :handshake &.{};
            },
            .defunct => &.{},
            .startup_session, .command_queue => self.defunct(),
        };
    }

    fn nextTmux(
        self: *Viewer,
        n: control.Notification,
    ) []const Action {
        return switch (self.state) {
            .defunct => defunct: {
                log.info("received notification in defunct state, ignoring", .{});
                break :defunct &.{};
            },

            .startup_block => self.nextStartupBlock(n),
            .startup_session => self.nextStartupSession(n),
            .command_queue => switch (n) {
                .block_end => |block| if (block.meta.isClient())
                    self.nextCommandCompletion(.{ .success = block.data })
                else
                    &.{},
                .block_err => |block| if (block.meta.isClient())
                    self.nextDirectCommandError()
                else
                    &.{},
                .block_overflow => |block| if (!block.meta.isClient())
                    &.{}
                else if (block.is_error)
                    self.nextDirectCommandError()
                else
                    self.nextCommandCompletion(.{ .too_large = block.head }),
                else => self.nextCommandNotification(n),
            },
        };
    }

    fn nextStartupBlock(
        self: *Viewer,
        n: control.Notification,
    ) []const Action {
        assert(self.state == .startup_block);

        switch (n) {
            // This is only sent by the DCS parser when we first get
            // DCS 1000p, it should never reach us here.
            .enter => unreachable,

            // I don't think this is technically possible (reading the
            // tmux source code), but if we see an exit we can semantically
            // handle this without issue.
            .exit => |detail| return self.defunctWith(.{
                .server_exit = detail,
            }),

            // The implicit attach response is always server-originated. A
            // client block here is unsolicited and must not advance startup.
            .block_end => |block| return if (block.meta.flags == 0)
                self.nextHandshakeOk()
            else
                self.defunct(),
            .block_err, .block_overflow => return self.defunct(),

            // I don't like catch-all else branches but startup is such
            // a special case of looking for very specific things that
            // are unlikely to expand.
            else => return &.{},
        }
    }

    fn nextStartupSession(
        self: *Viewer,
        n: control.Notification,
    ) []const Action {
        assert(self.state == .startup_session);

        switch (n) {
            .enter => unreachable,

            .exit => |detail| return self.defunctWith(.{
                .server_exit = detail,
            }),

            .session_changed => |info| {
                const session_name = self.alloc.dupe(u8, info.name) catch {
                    log.warn("failed to retain session name, becoming defunct", .{});
                    return self.defunct();
                };

                var arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = arena.state;
                _ = arena.reset(.free_all);

                const startup_size = self.resize_pending orelse self.options.initial_client_size;
                self.resize_pending = null;
                const commands: []const Command = if (startup_size) |client_size|
                    &.{ .tmux_version, .{ .client_size = client_size }, .list_windows }
                else
                    &.{ .tmux_version, .list_windows };
                const actions = self.enterCommandQueue(
                    arena.allocator(),
                    commands,
                ) catch {
                    self.alloc.free(session_name);
                    log.warn("failed to queue command, becoming defunct", .{});
                    return self.defunct();
                };

                self.session_id = info.id;
                self.session_name = session_name;
                return actions;
            },

            else => return &.{},
        }
    }

    fn nextCommandNotification(
        self: *Viewer,
        n: control.Notification,
    ) []const Action {
        assert(self.state == .command_queue);

        // If commands are queued between Viewer calls, their current group is
        // already in flight. Pane output therefore never needs to dispatch a
        // command and can bypass the action arena entirely. Active topology
        // notifications likewise update only Viewer-owned window state.
        var left_alternate: ?PaneChange = null;
        var shown_stale = false;
        switch (n) {
            .output => |out| {
                const result = self.receivedOutput(out) catch |err| {
                    log.warn(
                        "failed to process output for pane id={}, becoming defunct: {}",
                        .{ out.pane_id, err },
                    );
                    return self.defunct();
                };
                const changed = result orelse return &.{};
                if (!changed.recapture) {
                    return self.singleAction(.{ .pane_changed = changed.change });
                }
                left_alternate = changed.change;
            },
            .window_pane_changed => |info| return if (self.windowPaneChanged(
                info.window_id,
                info.pane_id,
            ))
                self.singleAction(.{ .windows = self.windows.items })
            else
                &.{},
            .session_window_changed => |info| {
                if (!self.sessionWindowChanged(info.session_id, info.window_id)) return &.{};
                if (!self.hasStaleShownPane()) {
                    return self.singleAction(.{ .windows = self.windows.items });
                }
                shown_stale = true;
            },
            .window_renamed => |info| {
                const changed = self.windowRenamed(info.id, info.name) catch {
                    log.warn("failed to retain window name, becoming defunct", .{});
                    return self.defunct();
                };
                return if (changed)
                    self.singleAction(.{ .windows = self.windows.items })
                else
                    &.{};
            },
            else => {},
        }

        // Clear our prior arena so it is ready to be used for any
        // actions immediately.
        {
            var arena = self.action_arena.promote(self.alloc);
            _ = arena.reset(.free_all);
            self.action_arena = arena.state;
        }

        // Setup our empty actions list that commands can populate.
        var actions: std.ArrayList(Action) = .empty;

        // A pane left the alternate screen after a resize, or a window with
        // out-of-date panes became visible: recapture them.
        if (left_alternate != null or shown_stale) {
            {
                var arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = arena.state;
                const action: Action = if (left_alternate) |change|
                    .{ .pane_changed = change }
                else
                    .{ .windows = self.windows.items };
                actions.append(arena.allocator(), action) catch return self.defunct();
            }
            self.recaptureStaleShownPanes() catch return self.defunct();
            self.appendQueuedCommandActions(&actions) catch return self.defunct();
            return actions.items;
        }

        switch (n) {
            .enter => unreachable,
            .exit => |detail| return self.defunctWith(.{
                .server_exit = detail,
            }),

            .block_end, .block_err, .block_overflow => unreachable,

            .output,
            .window_pane_changed,
            .session_window_changed,
            .window_renamed,
            => unreachable,

            // Session changed means we switched to a different tmux session.
            // We need to reset our state and start fresh with list-windows.
            // This completely replaces the viewer, so treat it like a fresh start.
            .session_changed => |info| {
                // Supported tmux releases queue this notification after the
                // response blocks of every command that preceded the session
                // switch. Replacing Viewer with outstanding semantic commands
                // would silently destroy FIFO correlation, so fail closed if
                // a future server violates that ordering.
                if (self.sent_command_count != 0 or !self.command_queue.empty()) {
                    log.warn(
                        "session changed with pending commands, becoming defunct sent={} queued={}",
                        .{ self.sent_command_count, self.command_queue.len() },
                    );
                    return self.defunct();
                }
                self.sessionChanged(
                    &actions,
                    info.id,
                    info.name,
                ) catch {
                    log.warn("failed to handle session change, becoming defunct", .{});
                    return self.defunct();
                };
            },

            // Layout changed of a single window.
            .layout_change => |info| self.layoutChanged(
                &actions,
                info.window_id,
                info.layout,
                info.visible_layout,
            ) catch {
                // Note: in the future, we can probably handle a failure
                // here with a fallback to remove this one window, list
                // windows again, and try again.
                log.warn("failed to handle layout change, becoming defunct", .{});
                return self.defunct();
            },

            // A window was added to this session.
            .window_add => |info| self.windowAdd(info.id) catch {
                log.warn("failed to handle window add, becoming defunct", .{});
                return self.defunct();
            },

            // Another session unlinked a window that is still linked here.
            .window_close => {},

            // This session no longer links the window. Removing known state
            // is local and idempotent because duplicate notifications are
            // normal tmux behavior.
            .unlinked_window_close => |info| self.unlinkedWindowClosed(
                &actions,
                info.id,
            ) catch {
                log.warn("failed to remove unlinked window, becoming defunct", .{});
                return self.defunct();
            },

            // We ignore this one. It means a session was created or
            // destroyed. If it was our own session we will get an exit
            // notification very soon. If it is another session we don't
            // care.
            .sessions_changed => {},

            // This window is not linked to our current session.
            .unlinked_window_renamed => {},

            // This is for other clients, which we don't do anything about.
            // For us, we'll get `exit` or `session_changed`, respectively.
            .client_detached,
            .client_session_changed,
            => {},
        }

        if (self.state == .command_queue) {
            self.appendQueuedCommandActions(&actions) catch return self.defunct();
        }

        return actions.items;
    }

    fn windowPaneChanged(
        self: *Viewer,
        window_id: usize,
        pane_id: usize,
    ) bool {
        for (self.windows.items) |*window| {
            if (window.id != window_id) continue;
            if (window.active_pane_id == pane_id) return false;
            window.active_pane_id = pane_id;
            return true;
        }
        return false;
    }

    fn sessionWindowChanged(
        self: *Viewer,
        session_id: usize,
        window_id: usize,
    ) bool {
        if (session_id != self.session_id) return false;

        for (self.windows.items) |window| {
            if (window.id == window_id) break;
        } else return false;

        var changed = false;
        for (self.windows.items) |*window| {
            const is_active = window.id == window_id;
            if (window.is_active == is_active) continue;
            window.is_active = is_active;
            changed = true;
        }
        return changed;
    }

    fn windowRenamed(
        self: *Viewer,
        window_id: usize,
        name: []const u8,
    ) Allocator.Error!bool {
        for (self.windows.items) |*window| {
            if (window.id != window_id) continue;
            if (std.mem.eql(u8, window.name, name)) return false;

            const retained: []const u8 = if (name.len == 0)
                ""
            else
                try self.alloc.dupe(u8, name);
            if (window.name.len > 0) self.alloc.free(window.name);
            window.name = retained;
            return true;
        }
        return false;
    }

    fn nextCommandCompletion(
        self: *Viewer,
        completion: CommandCompletion,
    ) []const Action {
        if (self.state == .defunct) return &.{};
        if (self.state != .command_queue) return self.defunct();

        self.resetActionArena();
        var actions: std.ArrayList(Action) = .empty;
        const exit_reason = self.receivedCommandCompletion(
            &actions,
            completion,
        ) catch |err| {
            log.warn("failed to process command completion, becoming defunct: {}", .{err});
            return self.defunct();
        };
        if (exit_reason) |reason| return self.defunctWith(reason);
        self.appendQueuedCommandActions(&actions) catch return self.defunct();
        return actions.items;
    }

    /// Raw tmux emits only one `%error` block for a failed command group.
    /// Consume the failed member, then the remaining members of that same
    /// group as skipped. The canonical ControlClient path receives those as
    /// separate correlated completion events from Channel instead.
    fn nextDirectCommandError(self: *Viewer) []const Action {
        if (self.sent_command_count == 0 or self.command_queue.empty()) {
            log.warn("unexpected client error block, becoming defunct", .{});
            return self.defunct();
        }

        self.resetActionArena();
        var actions: std.ArrayList(Action) = .empty;
        var terminal_failure = false;
        var completion: CommandCompletion = .failure;
        while (true) {
            const ends_group = self.command_queue.first().?.group_end;
            _ = self.receivedCommandCompletion(&actions, completion) catch |err| switch (err) {
                error.CommandFailed, error.HydrationFailed => terminal_failure = true,
                else => {
                    log.warn("failed to process command error, becoming defunct: {}", .{err});
                    return self.defunct();
                },
            };
            if (ends_group) break;
            completion = .skipped;
        }

        if (terminal_failure) return self.defunct();
        self.appendQueuedCommandActions(&actions) catch return self.defunct();
        return actions.items;
    }

    fn resetActionArena(self: *Viewer) void {
        var arena = self.action_arena.promote(self.alloc);
        _ = arena.reset(.free_all);
        self.action_arena = arena.state;
    }

    /// When the layout changes for a single window, a pane may be added
    /// or removed that we've never seen, in addition to the layout itself
    /// physically changing.
    ///
    /// To handle this, its similar to list-windows except we expect the
    /// window to already exist. We update the layout, do the initLayout
    /// call for any diffs, setup commands to capture any new panes,
    /// prune any removed panes.
    fn layoutChanged(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        window_id: usize,
        layout_str: []const u8,
        visible_layout_str: []const u8,
    ) !void {
        // Find the window this layout change is for.
        const window: *Window = window: for (self.windows.items) |*w| {
            if (w.id == window_id) break :window w;
        } else {
            log.info("layout change for unknown window id={}", .{window_id});
            return;
        };
        try self.setWindowLayout(window, layout_str, visible_layout_str);

        // Reset our arena so we can build up actions.
        var arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = arena.state;
        const arena_alloc = arena.allocator();

        // Our initial action is to definitely let the caller know that
        // some windows changed.
        try actions.append(arena_alloc, .{ .windows = self.windows.items });

        // Sync up our panes
        try self.syncLayouts(self.windows.items, .{ .windows = &.{window_id} });
        try self.afterTopologyChange();
    }

    /// Replace a window's layout, parsing both topology and canonical visible
    /// geometry from the same pair of layout strings.
    fn setWindowLayout(
        self: *Viewer,
        window: *Window,
        layout_str: []const u8,
        visible_layout_str: []const u8,
    ) !void {
        var arena = window.layout_arena.promote(self.alloc);
        defer window.layout_arena = arena.state;
        _ = arena.reset(.retain_capacity);
        const layout = Layout.parseWithChecksum(
            arena.allocator(),
            layout_str,
        ) catch |err| {
            log.info(
                "failed to parse window layout id={} layout={s}",
                .{ window.id, layout_str },
            );
            return err;
        };
        const is_zoomed = !std.mem.eql(u8, layout_str, visible_layout_str);
        const visible_layout = if (is_zoomed)
            Layout.parseWithChecksum(
                arena.allocator(),
                visible_layout_str,
            ) catch |err| {
                log.info(
                    "failed to parse visible window layout id={} layout={s}",
                    .{ window.id, visible_layout_str },
                );
                return err;
            }
        else
            layout;
        const active_pane_id = if (is_zoomed) switch (visible_layout.content) {
            .pane => |id| id,
            .horizontal, .vertical => return error.InvalidVisibleLayout,
        } else window.active_pane_id;
        window.width = layout.width;
        window.height = layout.height;
        window.is_zoomed = is_zoomed;
        window.active_pane_id = active_pane_id;
        window.layout = layout;
        window.visible_layout = visible_layout;
    }

    /// When a window is added to the session, we need to refresh our window
    /// list to get the new window's information.
    fn windowAdd(
        self: *Viewer,
        window_id: usize,
    ) !void {
        _ = window_id; // We refresh all windows via list-windows

        // Queue list-windows to get the updated window list
        try self.queueCommands(&.{.list_windows});
    }

    fn unlinkedWindowClosed(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        window_id: usize,
    ) !void {
        const index = for (self.windows.items, 0..) |window, i| {
            if (window.id == window_id) break i;
        } else return;

        var arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = arena.state;
        try actions.ensureUnusedCapacity(arena.allocator(), 1);

        var removed = self.windows.orderedRemove(index);
        errdefer self.windows.insertAssumeCapacity(index, removed);
        try self.syncLayouts(self.windows.items, .{ .windows = &.{} });

        removed.deinit(self.alloc);
        actions.appendAssumeCapacity(.{ .windows = self.windows.items });
        try self.afterTopologyChange();
    }

    /// The windows whose layouts tmux just sent. Only their panes take their
    /// layout's size: tmux notifies a window's layout after every reply it
    /// is sending, so another window's stored layout can be older than its
    /// panes' sizes from a pane-state reply or a resize sample.
    const FreshLayouts = union(enum) {
        all,
        windows: []const usize,

        fn contains(self: FreshLayouts, window_id: usize) bool {
            return switch (self) {
                .all => true,
                .windows => |ids| std.mem.indexOfScalar(usize, ids, window_id) != null,
            };
        }
    };

    fn syncLayouts(
        self: *Viewer,
        windows: []const Window,
        fresh: FreshLayouts,
    ) !void {
        // Go through the window layout and setup all our panes. We move
        // this into a new panes map so that we can easily prune our old
        // list.
        var panes: PanesMap = .empty;
        errdefer {
            // Clear out all the new panes.
            var panes_it = panes.iterator();
            while (panes_it.next()) |kv| {
                if (!self.panes.contains(kv.key_ptr.*)) {
                    kv.value_ptr.*.deinit(self.alloc);
                }
            }
            panes.deinit(self.alloc);
        }
        for (windows) |window| {
            var visible_found = false;
            const visible_pane: ?PaneGeometry = if (window.is_zoomed) switch (window.visible_layout.content) {
                .pane => |id| .{
                    .id = id,
                    .x = window.visible_layout.x,
                    .y = window.visible_layout.y,
                    .width = window.visible_layout.width,
                    .height = window.visible_layout.height,
                },
                .horizontal, .vertical => return error.InvalidVisibleLayout,
            } else null;

            try initLayout(
                self.io,
                self.alloc,
                &self.panes,
                &panes,
                window.layout,
                &window.layout,
                window.pane_status,
                self.options.max_scrollback,
                fresh.contains(window.id),
                visible_pane,
                &visible_found,
            );
            if (visible_pane != null and !visible_found) {
                return error.InvalidVisibleLayout;
            }
        }

        // Build up the list of removed panes.
        var removed: std.ArrayList(usize) = removed: {
            var removed: std.ArrayList(usize) = .empty;
            errdefer removed.deinit(self.alloc);
            var panes_it = self.panes.iterator();
            while (panes_it.next()) |kv| {
                if (panes.contains(kv.key_ptr.*)) continue;
                try removed.append(self.alloc, kv.key_ptr.*);
            }

            break :removed removed;
        };
        defer removed.deinit(self.alloc);

        // Ensure we can add the windows
        try self.windows.ensureTotalCapacity(self.alloc, windows.len);

        // Hydrate all newly discovered panes in one explicit command group,
        // the shown window's first: tmux answers in order down one stream,
        // and a pane draws only once its own captures are in.
        var added: std.ArrayList(usize) = .empty;
        defer added.deinit(self.alloc);
        {
            var panes_it = panes.iterator();
            while (panes_it.next()) |kv| {
                if (!self.panes.contains(kv.key_ptr.*)) try added.append(self.alloc, kv.key_ptr.*);
            }
        }
        orderForHydration(windows, added.items);
        try self.queueHydrationGroup(&panes, added.items);

        // Transfer only the bounded UTF-8 suffixes that belong to newly
        // discovered panes in this topology snapshot.
        {
            var panes_it = panes.iterator();
            while (panes_it.next()) |kv| {
                if (self.panes.contains(kv.key_ptr.*)) continue;
                if (self.untracked_utf8.fetchSwapRemove(kv.key_ptr.*)) |entry| {
                    kv.value_ptr.*.utf8_carry = entry.value;
                }
            }
        }

        // No more errors after this point. We're about to replace all
        // our owned state with our temporary state, and our errdefers
        // above will double-free if there is an error.
        errdefer comptime unreachable;

        // Replace our window list if it changed. We assume it didn't
        // change if our pointer is pointing to the same data.
        if (windows.ptr != self.windows.items.ptr) {
            for (self.windows.items) |*window| window.deinit(self.alloc);
            self.windows.clearRetainingCapacity();
            self.windows.appendSliceAssumeCapacity(windows);
        }

        // Replace our panes
        {
            // First remove our old panes
            for (removed.items) |id| if (self.panes.fetchSwapRemove(
                id,
            )) |entry_const| {
                entry_const.value.deinit(self.alloc);
            };
            // We can now deinit self.panes because the existing
            // entries are preserved.
            self.panes.deinit(self.alloc);
            self.panes = panes;
        }
    }

    /// Live mirrors whose size differs from tmux's layout were resized by
    /// something other than a resize this Viewer sent. Their geometry
    /// follows the layout and their contents are recaptured.
    fn reconcileGeometry(self: *Viewer) Terminal.ResizeError!void {
        if (self.resize_inflight != null) return;
        for (self.panes.values()) |pane| {
            if (pane.phase != .live or pane.layout_cols == 0) continue;
            const t = pane.lockTerminal();
            defer pane.unlockTerminal();
            if (t.cols == pane.layout_cols and t.rows == pane.layout_rows) continue;
            try t.resize(self.alloc, .{ .cols = pane.layout_cols, .rows = pane.layout_rows });
            pane.stale = true;
            if (t.screens.active_key == .alternate) pane.primary_stale = true;
        }
    }

    fn noteRect(self: *Viewer, pane: *const Pane) void {
        if (!std.meta.eql(pane.rect(), pane.reported)) self.rects_changed = true;
    }

    /// Whether a pane's rectangle differs from the one the host was last
    /// told, which this call makes the rectangles now. The caller sends the
    /// host a topology if none it sent since the change carries them.
    pub fn takePaneRectChanges(self: *Viewer) bool {
        if (!self.rects_changed) return false;
        self.markRectsReported();
        return true;
    }

    /// The host is being sent a topology, which carries every pane's
    /// rectangle.
    pub fn markRectsReported(self: *Viewer) void {
        for (self.panes.values()) |pane| pane.reported = pane.rect();
        self.rects_changed = false;
    }

    fn recaptureStaleShownPanes(self: *Viewer) Allocator.Error!void {
        if (self.resize_inflight != null) return;
        var it = self.panes.iterator();
        while (it.next()) |kv| {
            const pane = kv.value_ptr.*;
            if (!pane.stale or pane.phase != .live) continue;
            if (!self.paneShown(kv.key_ptr.*)) continue;
            try self.queueRecapture(kv.key_ptr.*, pane);
        }
    }

    fn hasStaleShownPane(self: *const Viewer) bool {
        var it = self.panes.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.*.stale and self.paneShown(kv.key_ptr.*)) return true;
        }
        return false;
    }

    /// Whether the pane is in the session's current window.
    fn paneShown(self: *const Viewer, pane_id: usize) bool {
        for (self.windows.items) |window| {
            if (window.is_active) return layoutContains(window.layout, pane_id);
        }
        return false;
    }

    /// Puts `pane_ids` in hydration order, in place: the current window's
    /// active pane, then the rest of the current window, then every other
    /// pane, each group in the order given.
    fn orderForHydration(windows: []const Window, pane_ids: []usize) void {
        if (pane_ids.len < 2) return;
        const current = for (windows) |window| {
            if (window.is_active) break window;
        } else return;
        // The current window's panes move to the front, keeping their order.
        var front: usize = 0;
        for (0..pane_ids.len) |i| {
            const id = pane_ids[i];
            if (!layoutContains(current.layout, id)) continue;
            std.mem.copyBackwards(usize, pane_ids[front + 1 .. i + 1], pane_ids[front..i]);
            pane_ids[front] = id;
            front += 1;
        }
        // Then its active pane goes first of all.
        for (pane_ids[0..front], 0..) |id, i| {
            if (id != current.active_pane_id) continue;
            std.mem.copyBackwards(usize, pane_ids[1 .. i + 1], pane_ids[0..i]);
            pane_ids[0] = id;
            break;
        }
    }

    fn layoutContains(layout: Layout, pane_id: usize) bool {
        return switch (layout.content) {
            .pane => |id| id == pane_id,
            .horizontal, .vertical => |children| for (children) |child| {
                if (layoutContains(child, pane_id)) break true;
            } else false,
        };
    }

    fn afterTopologyChange(self: *Viewer) !void {
        try self.reconcileGeometry();
        try self.recaptureStaleShownPanes();

        // A removed pane may have been the recapture a pending resize waited
        // for.
        try self.flushPendingResize();
    }

    fn parseResizeSamples(
        alloc: Allocator,
        content: []const u8,
    ) ![]const resize.Sample {
        var samples: std.ArrayList(resize.Sample) = .empty;
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            if (line.len == 0) continue;
            const data = output.parseFormatStruct(
                Format.resize_sample.Struct(),
                line,
                Format.resize_sample.delim,
            ) catch |err| {
                log.info("failed to parse resize sample line: {s}", .{line});
                return err;
            };
            try samples.append(alloc, .{
                .pane_id = data.pane_id,
                .width = screenCells(data.pane_width),
                .height = screenCells(data.pane_height),
                .left = data.pane_left,
                .top = data.pane_top,
                .cursor_x = data.cursor_x,
                .cursor_y = data.cursor_y,
                .history = data.history_size,
                .alternate = data.alternate_on,
                .layout = try alloc.dupe(u8, data.window_layout),
                .visible_layout = try alloc.dupe(u8, data.window_visible_layout),
            });
        }
        return samples.items;
    }

    /// Apply the resize's after sample, with the screens it captured.
    fn finishResize(
        self: *Viewer,
        arena_alloc: Allocator,
        actions: *std.ArrayList(Action),
        after_content: ?[]const u8,
    ) !void {
        var inflight = self.resize_inflight orelse return;
        self.resize_inflight = self.resize_next;
        self.resize_next = null;
        defer inflight.deinit(self.alloc);

        if (after_content) |content| if (!inflight.failed) {
            try self.applyResize(arena_alloc, actions, &inflight, content);
        };
        try self.afterTopologyChange();
    }

    fn applyResize(
        self: *Viewer,
        arena_alloc: Allocator,
        actions: *std.ArrayList(Action),
        inflight: *const ResizeInflight,
        content: []const u8,
    ) !void {
        const after_samples = try parseResizeSamples(arena_alloc, content);

        // tmux sends each window's %layout-change after this reply. Until
        // then a window would keep its old layout, and the notification for
        // another window would size this window's panes back to it.
        var adopted: std.ArrayList(usize) = .empty;
        for (self.windows.items) |*window| {
            const sample = for (after_samples) |sample| {
                if (sample.layout.len > 0 and layoutContains(window.layout, sample.pane_id)) break sample;
            } else continue;
            const visible = if (sample.visible_layout.len > 0) sample.visible_layout else sample.layout;
            try self.setWindowLayout(window, sample.layout, visible);
            try adopted.append(arena_alloc, window.id);
        }
        if (adopted.items.len > 0) {
            // A command read together with a split runs before tmux notifies
            // the split, so the samples can hold a pane this viewer hasn't
            // seen. Adopting the layouts as a layout change does keeps every
            // published pane tracked, a new one behind its hydration.
            try self.syncLayouts(self.windows.items, .{ .windows = adopted.items });
            try actions.append(arena_alloc, .{ .windows = self.windows.items });
        }

        const reordered = inflight.output_panes.count() > 1;
        for (after_samples) |after| {
            const pane = self.panes.get(after.pane_id) orelse continue;
            if (pane.phase != .live) continue;
            const cols = std.math.cast(size.CellCountInt, after.width) orelse
                return error.InvalidPaneGeometry;
            const rows = std.math.cast(size.CellCountInt, after.height) orelse
                return error.InvalidPaneGeometry;
            pane.layout_cols = cols;
            pane.layout_rows = rows;
            self.measurePlace(after.pane_id, pane, .{
                .left = after.left,
                .top = after.top,
                .grid = .{ .columns = cols, .rows = rows },
                .alternate = after.alternate,
            });

            const before = for (inflight.before) |sample| {
                if (sample.pane_id == after.pane_id) break sample;
            } else null;
            const outcome: PaneResize = if (before) |b|
                try self.resizePane(
                    pane,
                    b,
                    after,
                    reordered and inflight.output_panes.contains(after.pane_id),
                    inflight.screenReply(after.pane_id),
                )
            else
                .mismatch;

            switch (outcome) {
                .unchanged => {},
                .applied => try actions.append(arena_alloc, .{
                    .pane_changed = pane.change(after.pane_id),
                }),
                .mismatch => {
                    // Keep the geometry current; the contents are recaptured
                    // once the pane is shown.
                    const t = pane.lockTerminal();
                    defer pane.unlockTerminal();
                    try t.resize(self.alloc, .{ .cols = cols, .rows = rows });
                    pane.stale = true;
                    try actions.append(arena_alloc, .{
                        .pane_changed = pane.changeLocked(after.pane_id),
                    });
                },
            }
        }
    }

    const PaneResize = enum { unchanged, applied, mismatch };

    /// Repeat tmux's resize of one pane on its mirror. `screen` is the
    /// pane's screen captured at the after sample, if it was.
    fn resizePane(
        self: *Viewer,
        pane: *Pane,
        before: resize.Sample,
        after: resize.Sample,
        reordered: bool,
        screen: ?[]const u8,
    ) !PaneResize {
        const p = try resize.plan(self.alloc, before, after) orelse {
            const content = screen orelse return .mismatch;
            return self.resizeDetour(pane, before, after, reordered, content);
        };
        if (p.len == 0) return .unchanged;
        if (pane.stale or reordered) return .mismatch;

        const t = pane.lockTerminal();
        defer pane.unlockTerminal();

        // The mirror must be where tmux was when the resize ran.
        if (t.cols != before.width or t.rows != before.height) return .mismatch;
        if ((t.screens.active_key == .alternate) != before.alternate) return .mismatch;
        if (!resize.cursorMatches(t, before.cursor_x, before.cursor_y)) return .mismatch;
        if (p.pulled() > 0 and t.region_rows_scrolled_out != pane.region_rows_baseline) {
            return .mismatch;
        }
        if (!resize.canApply(t, &p)) return .mismatch;

        if (!try resize.apply(self.alloc, t, &p)) return .mismatch;
        if (!resize.cursorMatches(t, after.cursor_x, after.cursor_y)) return .mismatch;
        if (before.alternate) pane.primary_stale = true;
        return .applied;
    }

    /// Repeat tmux's detour of a zoomed pane on its mirror: keep the
    /// mirror's history, moved by the rows tmux moved, and draw tmux's
    /// screen captured at the after sample.
    fn resizeDetour(
        self: *Viewer,
        pane: *Pane,
        before: resize.Sample,
        after: resize.Sample,
        reordered: bool,
        screen: []const u8,
    ) !PaneResize {
        const d = try resize.detour(self.alloc, before, after) orelse return .mismatch;
        if (pane.stale or reordered) return .mismatch;

        // tmux may move the cursor even when no row moves, so the after
        // sample is the only source for it.
        if (after.cursor_y >= after.height or after.cursor_x > after.width) return .mismatch;
        const rows: size.CellCountInt = @intCast(after.height);

        const t = pane.lockTerminal();
        defer pane.unlockTerminal();

        // The mirror must be where tmux was when the resize ran.
        if (t.cols != before.width or t.rows != before.height) return .mismatch;
        if ((t.screens.active_key == .alternate) != before.alternate) return .mismatch;
        if (!resize.cursorMatches(t, before.cursor_x, before.cursor_y)) return .mismatch;
        if (d.history < 0 and t.region_rows_scrolled_out != pane.region_rows_baseline) {
            return .mismatch;
        }
        if (!resize.canApplyDetour(t, d)) return .mismatch;

        if (!try resize.applyDetour(self.alloc, t, d, rows)) return .mismatch;
        try hydrateScreen(t, t.screens.active_key, screen);

        const wrap = after.cursor_x == after.width;
        Pane.restoreCursor(t.screens.active, .{
            .x = @intCast(if (wrap) after.cursor_x - 1 else after.cursor_x),
            .y = @intCast(after.cursor_y),
            .pending_wrap = wrap,
        });
        if (before.alternate) pane.primary_stale = true;
        return .applied;
    }

    /// When a session changes, we have to basically reset our whole state.
    /// To do this, we emit an empty windows event (so callers can clear all
    /// windows), reset ourself, and start all over.
    fn sessionChanged(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        session_id: usize,
        session_name: []const u8,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        // Build up a new viewer. Its the easiest way to reset ourselves.
        var replacement: Viewer = try .init(self.io, self.alloc, self.options);
        errdefer replacement.deinit();

        replacement.session_name = try replacement.alloc.dupe(
            u8,
            session_name,
        );
        replacement.session_id = session_id;

        // Our actions must start out empty so we don't mix arenas
        assert(actions.items.len == 0);
        errdefer actions.* = .empty;

        // Build actions: empty windows notification + list-windows command
        var arena = replacement.action_arena.promote(replacement.alloc);
        const arena_alloc = arena.allocator();
        try actions.append(arena_alloc, .{ .windows = &.{} });

        // Setup our command queue and put ourselves in the command queue
        // state.
        try replacement.queueCommands(&.{.list_windows});
        replacement.state = .command_queue;

        // Transfer preserved version to replacement
        replacement.tmux_version = try replacement.alloc.dupe(u8, self.tmux_version);

        // Nothing is asked for in the new session, so the topology reply
        // clears the size tmux still keeps for a window of the old one.
        replacement.window_size_applied = self.window_size_applied;

        // Save arena state back before swap
        replacement.action_arena = arena.state;

        // Swap our self, no more error handling after this.
        errdefer comptime unreachable;
        self.deinit();
        self.* = replacement;

        assert(self.state == .command_queue);
    }

    fn receivedCommandCompletion(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        completion: CommandCompletion,
    ) !?ExitReason {
        if (self.sent_command_count == 0) return error.UnexpectedCommandCompletion;

        // Get the command we're expecting output for. We need to get the
        // non-pointer value because we are deleting it from the circular
        // buffer immediately. This shallow copy is all we need since
        // all the memory in Command is owned by GPA.
        const queued = self.command_queue.first() orelse
            return error.UnexpectedCommandCompletion;
        const refresh_pane_id = queued.refresh_pane_id;
        const command: Command = switch (queued.command) {
            // I truly can't explain this. A simple `ptr.*` copy will cause
            // our memory to become undefined when deleteOldest is called
            // below. I logged all the pointers and they don't match so I
            // don't know how its being set to undefined. But a copy like
            // this does work.
            inline else => |v, tag| @unionInit(
                Command,
                @tagName(tag),
                v,
            ),
        };
        self.command_queue.deleteOldest(1);
        self.sent_command_count -= 1;
        defer command.deinit(self.alloc);

        const content = switch (completion) {
            .success => |body| body,
            .failure, .skipped => return self.receivedCommandFailure(
                actions,
                command,
                refresh_pane_id,
                completion,
            ),

            // A capture's reply depends on the pane's contents, so the pane
            // is captured again with less once it's live.
            .too_large => switch (command) {
                .pane_history => |capture| {
                    if (self.panes.get(capture.id)) |pane| {
                        const rows = @min(
                            capture.line_limit orelse pane.history_size,
                            pane.history_size,
                        );
                        pane.history_line_limit = rows / 2;
                        pane.stale = true;
                    }
                    return null;
                },
                .pane_saved_visible, .pane_visible => |capture| {
                    if (!capture.styled) return self.receivedCommandFailure(
                        actions,
                        command,
                        refresh_pane_id,
                        completion,
                    );
                    if (self.panes.get(capture.id)) |pane| {
                        pane.plain_screens = true;
                        pane.stale = true;
                    }
                    return null;
                },

                // The start of an escape sequence the program hasn't
                // finished; its rest arrives as output, and the start the
                // parser kept tells how it ends. What the sequence does is
                // lost, and a capture can't restore it, so the pane isn't
                // captured again: until the program ends the sequence, that
                // capture would be this one again.
                .pane_pending => "",
                else => return self.receivedCommandFailure(
                    actions,
                    command,
                    refresh_pane_id,
                    completion,
                ),
            },
        };

        // We'll use our arena for the return value here so we can
        // easily accumulate actions.
        var arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = arena.state;
        const arena_alloc = arena.allocator();

        // Process our command
        switch (command) {
            .user => {},

            .pane_state => if (try self.receivedPaneState(null, content)) {
                try actions.append(arena_alloc, .{ .windows = self.windows.items });
            },

            .pane_refresh_state => |id| if (try self.receivedPaneState(id, content)) {
                try actions.append(arena_alloc, .{ .windows = self.windows.items });
            },

            .pane_metadata => if (try self.receivedPaneMetadata(content)) {
                try actions.append(arena_alloc, .{ .windows = self.windows.items });
            },

            .list_windows => try self.receivedListWindows(
                arena_alloc,
                actions,
                content,
            ),

            .pane_history => |capture| try self.receivedPaneHistory(capture.id, content),

            .pane_saved_visible => |capture| try self.receivedPaneSavedVisible(capture.id, content),

            .pane_visible => |capture| {
                try self.receivedPaneVisible(capture.id, content);

                // The screen may fit with its styles by the next capture.
                if (!capture.styled) if (self.panes.get(capture.id)) |pane| {
                    pane.plain_screens = false;
                };
            },

            .pane_pending => |id| {
                const reply: PendingReply = switch (completion) {
                    .too_large => |head| droppedPendingReply(head),
                    else => .{ .captured = content },
                };
                if (try self.receivedPanePending(id, reply)) {
                    try actions.append(arena_alloc, .{ .pane_changed = self.panes.get(id).?.change(id) });
                    try self.recaptureStaleShownPanes();
                    try self.flushPendingResize();
                }
            },

            .pane_pause => |id| try self.receivedPanePaused(id),

            .pane_continue => {},

            .hydration_recheck => try self.receivedHydrationRecheck(content),

            .tmux_version => if (try self.receivedTmuxVersion(content)) |reason| {
                return reason;
            },

            .client_size, .resize_client => {},

            .resize_window => |window_resize| self.window_size_applied = window_resize.applied(),

            .resize_sample_before => if (self.resize_inflight) |*inflight| {
                inflight.before = parseResizeSamples(
                    inflight.arena.allocator(),
                    content,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => failed: {
                        inflight.failed = true;
                        break :failed &.{};
                    },
                };
            },

            // The group's last member finishes the resize.
            .resize_sample_after => if (self.resize_inflight) |*inflight| {
                if (inflight.screens.len == 0) {
                    try self.finishResize(arena_alloc, actions, content);
                } else {
                    inflight.after = try inflight.arena.allocator().dupe(u8, content);
                }
            },

            .resize_screen => |capture| if (self.resize_inflight) |*inflight| {
                for (inflight.screens) |*screen| {
                    if (screen.capture.id == capture.id) {
                        screen.reply = try inflight.arena.allocator().dupe(u8, content);
                    }
                }
                if (inflight.lastScreen(capture.id)) {
                    try self.finishResize(arena_alloc, actions, inflight.after);
                }
            },
        }
        return null;
    }

    /// A pane's pending capture: the start of an escape sequence its program
    /// hasn't finished.
    const PendingReply = union(enum) {
        /// The capture's octal-escaped reply.
        captured: []const u8,

        /// The reply was too large to keep, and the program's output carries
        /// on the sequence it starts. Null if its start leaves none.
        dropped: ?PendingRemainder,
    };

    /// The reply of a pending capture too large to keep, from its
    /// octal-escaped start.
    fn droppedPendingReply(head: []const u8) PendingReply {
        // tmux escapes backslashes too, so every backslash starts an escape,
        // and the last one may be cut off.
        var end: usize = @min(head.len, control.Parser.block_head_capacity);
        if (std.mem.lastIndexOfScalar(u8, head[0..end], '\\')) |i| {
            if (end - i < 4) end = i;
        }
        var buffer: [control.Parser.block_head_capacity]u8 = undefined;
        @memcpy(buffer[0..end], head[0..end]);
        return .{ .dropped = PendingRemainder.after(control.decodeEscapedOutput(buffer[0..end])) };
    }

    /// The command left no reply to apply: tmux refused it, skipped it, or
    /// its reply was too large to keep.
    fn receivedCommandFailure(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        command: Command,
        refresh_pane_id: ?usize,
        completion: CommandCompletion,
    ) !?ExitReason {
        // A refresh targets an already-published pane. A capture can fail if
        // that pane disappears while the group is in flight; keep the rest of
        // the client alive and leave the pane behind the hydration barrier
        // until authoritative topology removes it. Channel supplies a
        // completion for every skipped member, so FIFO correlation remains
        // intact without emitting a false pane-changed completion.
        if (refresh_pane_id != null) return null;

        // tmux ran a capture whose reply was too large, so its pane exists
        // and the rest of its group ran; listing the session's panes can't
        // help it.
        if (completion != .too_large) if (command.hydrationPane()) |pane_id| {
            try self.hydrationNotRun(pane_id, completion == .failure);
            return null;
        };
        if (command.isHydration()) return error.HydrationFailed;
        switch (command) {
            .pane_metadata, .user => return null,

            // tmux skips the rest of a group after a failed member, so the
            // after sample always reports the outcome.
            .resize_sample_before, .resize_client => {
                if (self.resize_inflight) |*inflight| inflight.failed = true;
                return null;
            },
            .resize_window => |window_resize| {
                if (self.resize_inflight) |*inflight| inflight.failed = true;

                // Nothing sends the refused request again. One asked for
                // since it was sent still goes out.
                if (std.meta.eql(self.window_size_wanted, window_resize.applied())) {
                    self.window_size_wanted = self.window_size_applied;
                }
                return null;
            },
            .resize_sample_after => {
                // tmux skips the screen captures after it, and the last
                // finishes the resize.
                if (self.resize_inflight) |inflight| if (inflight.screens.len > 0) return null;
                var arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = arena.state;
                try self.finishResize(arena.allocator(), actions, null);
                return null;
            },

            // A pane without its screen resizes as if none was asked for.
            .resize_screen => |capture| {
                const inflight = self.resize_inflight orelse return null;
                if (!inflight.lastScreen(capture.id)) return null;
                var arena = self.action_arena.promote(self.alloc);
                defer self.action_arena = arena.state;
                try self.finishResize(arena.allocator(), actions, inflight.after);
                return null;
            },
            else => return error.CommandFailed,
        }
    }

    fn receivedTmuxVersion(
        self: *Viewer,
        content: []const u8,
    ) !?ExitReason {
        const line = std.mem.trim(u8, content, " \t\r\n");
        if (line.len == 0) return null;

        const data = output.parseFormatStruct(
            Format.tmux_version.Struct(),
            line,
            Format.tmux_version.delim,
        ) catch |err| {
            log.info("failed to parse tmux version: {s}", .{line});
            return err;
        };

        if (!supportsTmuxVersion(data.version)) {
            log.warn(
                "unsupported tmux version={s}; minimum supported version={s}",
                .{ data.version, minimum_tmux_version },
            );
            return .{ .unsupported_version = data.version };
        }

        if (self.tmux_version.len > 0) {
            self.alloc.free(self.tmux_version);
        }
        self.tmux_version = try self.alloc.dupe(u8, data.version);
        return null;
    }

    fn supportsTmuxVersion(version_raw: []const u8) bool {
        const version = parseTmuxVersion(version_raw) orelse return false;
        const minimum = parseTmuxVersion(minimum_tmux_version).?;
        return version.major > minimum.major or
            (version.major == minimum.major and version.minor >= minimum.minor);
    }

    const TmuxVersion = struct {
        major: usize,
        minor: usize,
    };

    fn parseTmuxVersion(version_raw: []const u8) ?TmuxVersion {
        var version = std.mem.trim(u8, version_raw, " \t\r\n");
        if (std.mem.startsWith(u8, version, "next-")) version = version[5..];

        const dot = std.mem.indexOfScalar(u8, version, '.') orelse return null;
        const major = std.fmt.parseInt(usize, version[0..dot], 10) catch return null;

        var minor_end = dot + 1;
        while (minor_end < version.len and std.ascii.isDigit(version[minor_end])) {
            minor_end += 1;
        }
        if (minor_end == dot + 1) return null;
        const minor = std.fmt.parseInt(
            usize,
            version[dot + 1 .. minor_end],
            10,
        ) catch return null;

        return .{ .major = major, .minor = minor };
    }

    const WindowListData = struct {
        session_id: usize,
        window_id: usize,
        window_active: bool,
        pane_id: usize,
        window_width: usize,
        window_height: usize,
        window_layout: []const u8,
        window_visible_layout: []const u8,
        window_name: []const u8,
    };

    fn parseWindowListPrefix(
        line: []const u8,
    ) error{InvalidWindowRecord}!WindowListData {
        const data = output.parseFormatStruct(
            Format.list_windows_prefix.Struct(),
            line,
            Format.list_windows_prefix.delim,
        ) catch return error.InvalidWindowRecord;
        return .{
            .session_id = data.session_id,
            .window_id = data.window_id,
            .window_active = data.window_active,
            .pane_id = data.pane_id,
            .window_width = data.window_width,
            .window_height = data.window_height,
            .window_layout = data.window_layout,
            .window_visible_layout = data.window_visible_layout,
            .window_name = "",
        };
    }

    fn parseWindowListLine(
        line: []const u8,
    ) error{InvalidWindowRecord}!WindowListData {
        var field_start: usize = 0;
        var prefix_end: ?usize = null;
        for (0..Format.list_windows_prefix.vars.len) |field_index| {
            const relative = std.mem.indexOfScalar(
                u8,
                line[field_start..],
                Format.list_windows.delim,
            ) orelse break;
            const delimiter_index = field_start + relative;
            if (field_index + 1 == Format.list_windows_prefix.vars.len) {
                prefix_end = delimiter_index;
                break;
            }
            field_start = delimiter_index + 1;
        }

        const end = prefix_end orelse return error.InvalidWindowRecord;
        var data = try parseWindowListPrefix(line[0..end]);
        data.window_name = line[end + 1 ..];
        return data;
    }

    fn receivedListWindows(
        self: *Viewer,
        arena_alloc: Allocator,
        actions: *std.ArrayList(Action),
        content: []const u8,
    ) !void {
        // Reserve the action before mutating our model so a failure can't
        // publish new state without its corresponding notification.
        try actions.ensureUnusedCapacity(arena_alloc, 1);

        // This stores our new window state from this list-windows output.
        var windows: std.ArrayList(Window) = .empty;
        var owns_windows = true;
        defer {
            if (owns_windows) {
                for (windows.items) |*window| window.deinit(self.alloc);
            }
            windows.deinit(self.alloc);
        }

        var pending: ?WindowListData = null;
        var pending_name: std.ArrayList(u8) = .empty;
        defer pending_name.deinit(self.alloc);

        // The name is the final field and may contain newlines. A line that
        // is not a complete record therefore continues the preceding name.
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            const data = parseWindowListLine(line) catch {
                if (pending == null) {
                    log.info("list-windows response does not begin with a record", .{});
                    return error.InvalidWindowRecord;
                }
                try pending_name.append(self.alloc, '\n');
                try pending_name.appendSlice(self.alloc, line);
                continue;
            };

            if (pending) |previous| {
                try self.appendWindowListRecord(
                    &windows,
                    previous,
                    &pending_name,
                );
            }
            pending = data;
            try pending_name.appendSlice(self.alloc, data.window_name);
        }

        const final = pending orelse return error.InvalidWindowRecord;
        try self.appendWindowListRecord(&windows, final, &pending_name);

        // Sync up our layouts. This will populate unknown panes, prune, etc.
        try self.syncLayouts(windows.items, .all);
        owns_windows = false;

        // A complete list-windows response is the authoritative topology cut.
        // Carries not claimed by one of its panes cannot belong to this
        // session. Partial layout-change notifications must not clear them.
        self.untracked_utf8.clearRetainingCapacity();

        // Publish the Viewer-owned slice. `windows` is temporary and its
        // backing allocation is freed when this function returns.
        actions.appendAssumeCapacity(.{ .windows = self.windows.items });
        try self.afterTopologyChange();
    }

    fn appendWindowListRecord(
        self: *Viewer,
        windows: *std.ArrayList(Window),
        data: WindowListData,
        pending_name: *std.ArrayList(u8),
    ) !void {
        var arena: ArenaAllocator = .init(self.alloc);
        errdefer arena.deinit();
        const window_alloc = arena.allocator();
        const layout: Layout = Layout.parseWithChecksum(
            window_alloc,
            data.window_layout,
        ) catch |err| {
            log.info(
                "failed to parse window layout id={} layout={s}",
                .{ data.window_id, data.window_layout },
            );
            return err;
        };
        const is_zoomed = !std.mem.eql(
            u8,
            data.window_layout,
            data.window_visible_layout,
        );
        const visible_layout: Layout = if (is_zoomed)
            Layout.parseWithChecksum(
                window_alloc,
                data.window_visible_layout,
            ) catch |err| {
                log.info(
                    "failed to parse visible window layout id={} layout={s}",
                    .{ data.window_id, data.window_visible_layout },
                );
                return err;
            }
        else
            layout;

        const name: []const u8 = if (pending_name.items.len == 0)
            ""
        else
            try pending_name.toOwnedSlice(self.alloc);
        errdefer if (name.len > 0) self.alloc.free(name);

        try windows.append(self.alloc, .{
            .id = data.window_id,
            .name = name,
            .width = data.window_width,
            .height = data.window_height,
            .is_zoomed = is_zoomed,
            .is_active = data.window_active,
            .active_pane_id = data.pane_id,
            .layout_arena = arena.state,
            .layout = layout,
            .visible_layout = visible_layout,
            .pane_status = for (self.windows.items) |window| {
                if (window.id == data.window_id) break window.pane_status;
            } else .none,
        });
    }

    fn receivedPaneState(
        self: *Viewer,
        refresh_id: ?usize,
        content: []const u8,
    ) !bool {
        var metadata_changed = false;
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            if (line.len == 0) continue;

            const data = output.parseFormatStructFinalRemainder(
                Format.list_panes.Struct(),
                line,
                Format.list_panes.delim,
            ) catch |err| {
                log.info("failed to parse list-panes line: {s}", .{line});
                return err;
            };
            // Get the pane for this ID
            const entry = self.panes.getEntry(data.pane_id) orelse {
                log.info("received pane state for untracked pane id={}", .{data.pane_id});
                continue;
            };
            const pane: *Pane = entry.value_ptr.*;
            const hydrate_terminal = if (refresh_id) |id| hydrate: {
                if (data.pane_id != id or pane.phase != .refreshing) continue;
                break :hydrate true;
            } else pane.phase == .initial_hydrating;

            metadata_changed = try self.updatePaneMetadata(
                pane,
                data.pane_current_command,
                data.pane_current_path,
            ) or metadata_changed;
            pane.history_size = data.history_size;

            if (!hydrate_terminal) continue;
            if (pane.phase == .refreshing) {
                try pane.snapshot.keep(self.alloc, .state, line);
                continue;
            }

            const t = pane.lockTerminal();
            defer pane.unlockTerminal();
            try self.hydratePaneState(pane, t, data);
        }

        return metadata_changed;
    }

    /// Apply a pane's tmux state to its locked terminal.
    fn hydratePaneState(
        self: *Viewer,
        pane: *Pane,
        t: *Terminal,
        data: Format.list_panes.Struct(),
    ) !void {
        const cols = std.math.cast(
            size.CellCountInt,
            screenCells(data.pane_width),
        ) orelse return error.InvalidPaneGeometry;
        const rows = std.math.cast(
            size.CellCountInt,
            screenCells(data.pane_height),
        ) orelse return error.InvalidPaneGeometry;
        pane.layout_cols = cols;
        pane.layout_rows = rows;
        pane.alternate_screen = data.alternate_screen;

        // A pane on its alternate screen shows no scrollbar to measure, and
        // one whose option is off has none on either screen.
        if (!data.pane_scrollbars) pane.bar = .{};
        self.measurePlace(data.pane_id, pane, .{
            .left = data.pane_left,
            .top = data.pane_top,
            .grid = .{ .columns = cols, .rows = rows },
            .alternate = data.alternate_on,
        });

        if (pane.phase == .refreshing) {
            // Replace only content that the snapshots reconstruct. A DEC
            // RIS/fullReset would also discard live protocol state that
            // tmux does not expose, including charset and Kitty keyboard
            // state. Title, pwd, colors, palette, and terminal modes stay
            // intact until the pane-state fields below overwrite the
            // subset tmux reports.
            const active_key = t.screens.active_key;
            for ([_]ScreenSet.Key{ .primary, .alternate }) |key| {
                const screen = t.screens.get(key) orelse continue;
                t.screens.switchTo(key);
                t.eraseDisplay(.scroll_complete, false);
                screen.eraseHistory(null);
                screen.clearSelection();
            }
            t.screens.switchTo(active_key);
            try t.resize(self.alloc, .{ .cols = cols, .rows = rows });

            // Snapshot replay starts at a fresh protocol boundary. The
            // canonical Terminal and SharedTerminal identities remain
            // unchanged; only the private parser state is replaced.
            pane.stream.deinit();
            pane.stream = Pane.terminalStream(t);
        } else if (t.cols != cols or t.rows != rows) {
            try t.resize(self.alloc, .{ .cols = cols, .rows = rows });
        }

        pane.active_screen = if (data.alternate_on) .alternate else .primary;
        pane.has_history = data.history_size > 0;
        _ = try t.switchScreen(pane.active_screen);

        // Set cursor position on the appropriate screen (tmux uses 0-based)
        const screen = t.screens.active;
        pane.cursor = position: {
            const x = std.math.cast(
                size.CellCountInt,
                data.cursor_x,
            ) orelse break :position null;
            const y = std.math.cast(
                size.CellCountInt,
                data.cursor_y,
            ) orelse break :position null;
            if (y >= screen.pages.rows) break :position null;

            // tmux reports a cursor waiting to wrap one column past the
            // last.
            if (x == screen.pages.cols) {
                break :position .{ .x = x - 1, .y = y, .pending_wrap = true };
            }
            if (x > screen.pages.cols) break :position null;
            break :position .{ .x = x, .y = y };
        };

        // Set cursor shape on the canonical screen.
        if (std.mem.eql(u8, data.cursor_shape, "block")) {
            screen.cursor.cursor_style = .block;
        } else if (std.mem.eql(u8, data.cursor_shape, "underline")) {
            screen.cursor.cursor_style = .underline;
        } else if (std.mem.eql(u8, data.cursor_shape, "bar")) {
            screen.cursor.cursor_style = .bar;
        }

        // Tmux's alternate_saved coordinates are the primary cursor
        // saved while the alternate screen is active.
        const primary = t.screens.get(.primary).?;
        pane.saved_primary_cursor = position: {
            const x = std.math.cast(
                size.CellCountInt,
                data.alternate_saved_x,
            ) orelse break :position null;
            const y = std.math.cast(
                size.CellCountInt,
                data.alternate_saved_y,
            ) orelse break :position null;

            // If our coordinates are outside our screen we ignore it.
            // tmux actually sends MAX_INT for when there isn't a set
            // cursor position, so this isn't theoretical.
            if (x >= primary.pages.cols or y >= primary.pages.rows) {
                break :position null;
            }

            break :position .{ .x = x, .y = y };
        };

        // Set cursor visibility
        t.modes.set(.cursor_visible, data.cursor_flag);

        // Set cursor blinking
        t.modes.set(.cursor_blinking, data.cursor_blinking);

        // Terminal modes
        t.modes.set(.insert, data.insert_flag);
        t.modes.set(.wraparound, data.wrap_flag);
        t.modes.set(.keypad_keys, data.keypad_flag);
        t.modes.set(.cursor_keys, data.keypad_cursor_flag);
        t.modes.set(.origin, data.origin_flag);

        // Mouse modes
        reconcileMouseState(t, data);

        // tmux reports neither focus reporting nor bracketed paste, so
        // those two modes stay as the pane's own output last set them.

        // The program's modifyOtherKeys level as tmux holds it, which this
        // client may not have seen the program set or reset. Empty is no
        // evidence (tmux isn't tracking the mode, the pane shows a mode's
        // screen, or the server predates 3.5), so the pane keeps what its own
        // output showed.
        if (std.mem.eql(u8, data.pane_key_mode, "VT10x")) {
            t.flags.modify_other_keys_2 = false;
            t.flags.modify_other_keys_1 = false;
        } else if (std.mem.eql(u8, data.pane_key_mode, "Ext 2")) {
            t.flags.modify_other_keys_2 = true;
            t.flags.modify_other_keys_1 = false;
        } else if (std.mem.eql(u8, data.pane_key_mode, "Ext 1")) {
            t.flags.modify_other_keys_2 = false;
            t.flags.modify_other_keys_1 = true;
        }

        // Scroll region (tmux uses 0-based values)
        scroll: {
            const scroll_top = std.math.cast(
                size.CellCountInt,
                data.scroll_region_upper,
            ) orelse break :scroll;
            const scroll_bottom = std.math.cast(
                size.CellCountInt,
                data.scroll_region_lower,
            ) orelse break :scroll;

            // Ignore invalid regions. The terminal assumes the scroll
            // region is always within the screen bounds.
            if (scroll_top >= scroll_bottom or
                scroll_bottom >= t.rows) break :scroll;

            t.scrolling_region.top = scroll_top;
            t.scrolling_region.bottom = scroll_bottom;
        }

        // Tab stops - parse comma-separated list and set
        t.tabstops.reset(0); // Clear all tabstops first
        if (data.pane_tabs.len > 0) {
            var tabs_it = std.mem.splitScalar(u8, data.pane_tabs, ',');
            while (tabs_it.next()) |tab_str| {
                const col = std.fmt.parseInt(usize, tab_str, 10) catch continue;
                const col_cell = std.math.cast(size.CellCountInt, col) orelse continue;
                if (col_cell >= t.cols) continue;
                t.tabstops.set(col_cell);
            }
        }
    }

    fn receivedPaneMetadata(
        self: *Viewer,
        content: []const u8,
    ) !bool {
        var changed = false;
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            if (line.len == 0) continue;

            const data = output.parseFormatStructFinalRemainder(
                Format.pane_metadata.Struct(),
                line,
                Format.pane_metadata.delim,
            ) catch |err| {
                log.info("failed to parse pane metadata line: {s}", .{line});
                return err;
            };
            const pane = self.panes.get(data.pane_id) orelse continue;
            changed = try self.updatePaneMetadata(
                pane,
                data.pane_current_command,
                data.pane_current_path,
            ) or changed;
        }
        return changed;
    }

    fn updatePaneMetadata(
        self: *Viewer,
        pane: *Pane,
        current_command: []const u8,
        current_path: []const u8,
    ) Allocator.Error!bool {
        var changed = false;
        if (!std.mem.eql(u8, pane.current_command, current_command)) {
            const value = if (current_command.len == 0)
                ""
            else
                try self.alloc.dupe(u8, current_command);
            if (pane.current_command.len > 0) self.alloc.free(pane.current_command);
            pane.current_command = value;
            changed = true;
        }
        if (!std.mem.eql(u8, pane.current_path, current_path)) {
            const value = if (current_path.len == 0)
                ""
            else
                try self.alloc.dupe(u8, current_path);
            if (pane.current_path.len > 0) self.alloc.free(pane.current_path);
            pane.current_path = value;
            changed = true;
        }
        return changed;
    }

    /// Reconcile the subset of mouse state exposed by a tmux pane snapshot.
    /// ModeState retains independently enabled DEC modes while the flags hold
    /// their effective order. Tmux supplies new ordering for reported modes,
    /// but no disable evidence for X10 events or URXVT/SGR-pixels formats, so
    /// those raw bits must remain untouched.
    fn reconcileMouseState(
        terminal: *Terminal,
        data: Format.list_panes.Struct(),
    ) void {
        const event_any = data.mouse_all_flag;
        const event_button = !event_any and data.mouse_button_flag;
        const event_normal = !event_any and
            !event_button and
            data.mouse_standard_flag;
        terminal.modes.set(.mouse_event_any, event_any);
        terminal.modes.set(.mouse_event_button, event_button);
        terminal.modes.set(.mouse_event_normal, event_normal);
        if (event_any) {
            terminal.flags.mouse_event = .any;
        } else if (event_button) {
            terminal.flags.mouse_event = .button;
        } else if (event_normal) {
            terminal.flags.mouse_event = .normal;
        } else if (terminal.flags.mouse_event != .x10) {
            terminal.flags.mouse_event = .none;
        }

        const format_sgr = data.mouse_sgr_flag;
        const format_utf8 = !format_sgr and data.mouse_utf8_flag;
        terminal.modes.set(.mouse_format_sgr, format_sgr);
        terminal.modes.set(.mouse_format_utf8, format_utf8);
        if (format_sgr) {
            terminal.flags.mouse_format = .sgr;
        } else if (format_utf8) {
            terminal.flags.mouse_format = .utf8;
        } else switch (terminal.flags.mouse_format) {
            .urxvt, .sgr_pixels => {},
            else => terminal.flags.mouse_format = .x10,
        }
    }

    fn receivedPaneHistory(
        self: *Viewer,
        id: usize,
        content: []const u8,
    ) !void {
        const pane = self.panes.get(id) orelse {
            log.info("received pane history for untracked pane id={}", .{id});
            return;
        };
        if (pane.phase == .refreshing) return pane.snapshot.keep(self.alloc, .history, content);
        const t = pane.lockTerminal();
        defer pane.unlockTerminal();
        try hydratePaneHistory(pane, t, content);
    }

    fn hydratePaneHistory(pane: *const Pane, t: *Terminal, content: []const u8) !void {
        if (!pane.has_history) return;
        const replay_state = try SnapshotReplayState.begin(t, .primary);
        defer replay_state.restore(t);
        const screen: *Screen = t.screens.active;

        // Get a VT stream from the terminal so we can send data as-is into
        // it. This will populate the active area too so it won't be exactly
        // correct but we'll get the active contents soon.
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice(content);

        try t.setAttribute(.unset);

        // Populate the active area to be empty since this is only history.
        // We'll fill it with blanks and move the cursor to the top-left.
        t.carriageReturn();
        for (0..t.rows) |_| try t.index();
        t.setCursorPos(1, 1);

        // Our active area should be empty
        if (comptime std.debug.runtime_safety) {
            var discarding: std.Io.Writer.Discarding = .init(&.{});
            screen.dumpString(&discarding.writer, .{
                .tl = screen.pages.getTopLeft(.active),
                .unwrap = false,
            }) catch unreachable;
            assert(discarding.count == 0);
        }
    }

    fn receivedPaneSavedVisible(
        self: *Viewer,
        id: usize,
        content: []const u8,
    ) !void {
        const pane = self.panes.get(id) orelse {
            log.info("received saved pane content for untracked pane id={}", .{id});
            return;
        };
        if (pane.phase == .refreshing) return pane.snapshot.keep(self.alloc, .saved_visible, content);
        const t = pane.lockTerminal();
        defer pane.unlockTerminal();
        try hydratePaneSavedVisible(pane, t, content);
    }

    fn hydratePaneSavedVisible(pane: *Pane, t: *Terminal, content: []const u8) !void {
        if (pane.active_screen != .alternate) return;
        // tmux prints one line per row; the reply drops the last newline.
        pane.saved_primary_rows = if (content.len == 0) 0 else std.mem.count(u8, content, "\n") + 1;
        try hydrateScreen(t, .primary, content);
    }

    fn receivedPaneVisible(
        self: *Viewer,
        id: usize,
        content: []const u8,
    ) !void {
        const pane = self.panes.get(id) orelse {
            log.info("received pane visible for untracked pane id={}", .{id});
            return;
        };
        if (pane.phase == .refreshing) return pane.snapshot.keep(self.alloc, .visible, content);
        const t = pane.lockTerminal();
        defer pane.unlockTerminal();
        try hydrateScreen(t, pane.active_screen, content);
    }

    fn hydrateScreen(
        t: *Terminal,
        screen_key: ScreenSet.Key,
        content: []const u8,
    ) !void {
        const replay_state = try SnapshotReplayState.begin(t, screen_key);
        defer replay_state.restore(t);

        // Erase the active area and reset the cursor to the top-left
        // before writing the visible content.
        t.eraseDisplay(.complete, false);
        t.setCursorPos(1, 1);

        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice(content);
    }

    fn receivedPanePending(
        self: *Viewer,
        id: usize,
        reply: PendingReply,
    ) !bool {
        const pane = self.panes.get(id) orelse {
            log.info("received pending pane content for untracked pane id={}", .{id});
            return false;
        };

        const t = pane.lockTerminal();
        defer pane.unlockTerminal();
        if (pane.phase == .refreshing) try self.hydrateSnapshot(pane, t);

        const primary = t.screens.get(.primary).?;
        Pane.restoreCursor(primary, pane.saved_primary_cursor);
        if (pane.active_screen == .alternate) {
            // A program that leaves the alternate screen by mode 1049 has
            // its cursor put back where it was on the normal screen: by tmux
            // from the place it saved, and by the mirror from the normal
            // screen's saved cursor. A mirror that saw the program enter has
            // the attributes saved with it, which tmux's state doesn't carry.
            if (pane.saved_primary_cursor) |saved| {
                if (primary.saved_cursor) |*cursor| {
                    cursor.x = saved.x;
                    cursor.y = saved.y;
                } else primary.saved_cursor = .{
                    .x = saved.x,
                    .y = saved.y,
                    .style = .{},
                    .protected = false,
                    .pending_wrap = false,
                    .origin = false,
                    .charset = .{},
                };
            }
        }
        _ = try t.switchScreen(pane.active_screen);
        Pane.restoreCursor(t.screens.active, pane.cursor);

        pane.pending_remainder = null;
        switch (reply) {
            .captured => |content| if (content.len > 0) {
                const encoded = try self.alloc.dupe(u8, content);
                defer self.alloc.free(encoded);
                pane.stream.nextSlice(control.decodeEscapedOutput(encoded));
            } else {
                pane.stream.nextSlice(pane.utf8_carry.slice());
            },

            // Output the capture covers, and so its carry, is part of the
            // dropped sequence.
            .dropped => |remainder| pane.pending_remainder = remainder,
        }

        // Output tmux sent after pausing the pane postdates the snapshot.
        if (pane.replay_output) {
            pane.nextOutput(pane.replay.items);
            pane.replay.clearRetainingCapacity();
            pane.replay_output = false;
        }

        pane.utf8_carry.clear();
        pane.region_rows_baseline = t.region_rows_scrolled_out;
        pane.phase = .live;

        // tmux keeps the normal screen at the size it had when the program
        // entered the alternate screen and resizes it when the program
        // leaves. If that size differs from the pane's, the snapshot can't
        // hold it as tmux will, so it's recaptured when the program leaves,
        // or now if it left in the output after the snapshot.
        const snapshot_alternate = pane.active_screen == .alternate;
        const primary_stale = snapshot_alternate and
            (pane.primary_stale or pane.saved_primary_rows != t.rows);
        const left_alternate = snapshot_alternate and t.screens.active_key == .primary;
        pane.primary_stale = primary_stale and !left_alternate;
        if (primary_stale and left_alternate) pane.stale = true;
        return true;
    }

    /// Apply a recapture's kept replies to the pane's locked terminal.
    fn hydrateSnapshot(self: *Viewer, pane: *Pane, t: *Terminal) !void {
        defer pane.snapshot.deinit(self.alloc);
        const parts = &pane.snapshot.parts;
        if (parts.get(.state)) |line| {
            const data = output.parseFormatStructFinalRemainder(
                Format.list_panes.Struct(),
                line,
                Format.list_panes.delim,
            ) catch |err| {
                log.info("failed to parse pane state line: {s}", .{line});
                return err;
            };
            try self.hydratePaneState(pane, t, data);
        }
        if (parts.get(.history)) |content| try hydratePaneHistory(pane, t, content);
        if (parts.get(.saved_visible)) |content| try hydratePaneSavedVisible(pane, t, content);
        if (parts.get(.visible)) |content| try hydrateScreen(t, pane.active_screen, content);
    }

    const OutputResult = struct {
        change: PaneChange,

        /// The pane left the alternate screen after a resize, and its normal
        /// screen must be recaptured.
        recapture: bool = false,
    };

    fn receivedOutput(
        self: *Viewer,
        out: control.Notification.Output,
    ) !?OutputResult {
        if (self.resize_inflight) |*inflight| {
            try inflight.output_panes.put(self.alloc, out.pane_id, {});
        }
        if (self.resize_next) |*inflight| {
            try inflight.output_panes.put(self.alloc, out.pane_id, {});
        }

        const entry = self.panes.getEntry(out.pane_id) orelse {
            var carry = self.untracked_utf8.get(out.pane_id) orelse Utf8Carry{};
            carry.update(out.data);
            if (carry.len == 0) {
                _ = self.untracked_utf8.swapRemove(out.pane_id);
            } else {
                try self.untracked_utf8.put(self.alloc, out.pane_id, carry);
            }
            return null;
        };
        const pane: *Pane = entry.value_ptr.*;
        const data = control.decodeEscapedOutput(out.data);
        return switch (pane.phase) {
            .initial_hydrating, .refresh_pausing => hydrating: {
                pane.utf8_carry.update(data);
                break :hydrating null;
            },
            .refreshing => refreshing: {
                if (pane.replay_output) {
                    try pane.replay.appendSlice(self.alloc, data);
                } else {
                    pane.utf8_carry.update(data);
                }
                break :refreshing null;
            },
            .live => live: {
                const result: OutputResult = result: {
                    const t = pane.lockTerminal();
                    defer pane.unlockTerminal();
                    const was_stale = pane.stale;
                    pane.nextOutput(data);
                    if (pane.primary_stale and t.screens.active_key == .primary) {
                        pane.primary_stale = false;
                        pane.stale = true;
                    }
                    break :result .{
                        .change = pane.changeLocked(out.pane_id),
                        // The output left the alternate screen for a normal
                        // screen the mirror can't hold, or reset the terminal
                        // on it (`Pane.screenSwitched`).
                        .recapture = pane.stale and !was_stale,
                    };
                };

                // A switch between screens moves a pane that has a scrollbar.
                self.noteRect(pane);
                break :live result;
            },
        };
    }

    const Place = struct {
        inset: Pane.Inset,
        grid: Pane.Grid,
    };

    /// Where tmux puts a pane's terminal in `cell`, without asking tmux. tmux
    /// takes a row from the panes at the edge where it draws pane status
    /// lines, and a scrollbar's columns from a pane whose program shows its
    /// normal screen (`layout_fix_panes` in tmux's layout.c, from 3.1 to
    /// 3.8). A cell with one row keeps it for the pane's screen, though
    /// tmux counts the pane no rows there before 3.8 (`screenCells`).
    /// `status` and `bar` are measured from tmux's own replies
    /// (`measurePlace`), so this needs no option names and no version table;
    /// a reply that disagrees corrects the mirror as any outside resize does.
    fn panePlace(
        cell: Pane.Cell,
        status: Window.PaneStatus,
        bar: Pane.Bar,
        alternate: bool,
    ) Place {
        const top = status == .top and cell.at_top;
        const status_row = top or (status == .bottom and cell.at_bottom);
        const columns = paneColumns(cell.columns, bar, alternate);
        return .{
            // tmux moves the pane below a top status line even where the
            // cell has no row to give.
            .inset = .{ .left = columns.left, .top = @intFromBool(top) },
            .grid = .{
                .columns = columns.count,
                .rows = if (status_row and cell.rows > 1) cell.rows - 1 else cell.rows,
            },
        };
    }

    const Columns = struct {
        left: size.CellCountInt,
        count: size.CellCountInt,
    };

    /// The columns of a pane's terminal in a cell `cell_columns` wide, and
    /// the columns tmux keeps left of it. A cell too narrow for the
    /// scrollbar leaves the pane one column.
    fn paneColumns(cell_columns: size.CellCountInt, bar: Pane.Bar, alternate: bool) Columns {
        if (alternate or bar.columns == 0) return .{ .left = 0, .count = cell_columns };
        const count = if (cell_columns > bar.columns) cell_columns - bar.columns else 1;
        return .{ .left = if (bar.left) cell_columns - count else 0, .count = count };
    }

    /// The rows or columns of a pane's screen for the count tmux reports for
    /// the pane. tmux reports no rows for a pane whose cell has one row that
    /// a pane status line takes (before 3.8, `layout_fix_panes`), but a
    /// pane's screen never has less than one row and column
    /// (`screen_resize`), and that screen is what the mirror holds.
    fn screenCells(reported: usize) usize {
        return @max(1, reported);
    }

    /// A pane's terminal as a reply from tmux has it.
    const TmuxPlace = struct {
        /// `pane_left` and `pane_top`: the terminal's top-left cell in the
        /// window.
        left: isize,
        top: isize,
        grid: Pane.Grid,
        alternate: bool,
    };

    /// Take a pane's place in its cell from tmux's reply, and measure from
    /// it the window's pane status edge and the pane's scrollbar.
    fn measurePlace(
        self: *Viewer,
        pane_id: usize,
        pane: *Pane,
        tmux: TmuxPlace,
    ) void {
        const cell = pane.cell;
        const grid = tmux.grid;

        // tmux has scrollbars from 3.6.
        const scrollbars = self.isAtLeastTmux(3, 6);

        // A reply can be of a layout tmux hasn't notified yet, and tmux
        // notifies no layout when `rotate-window` moves panes. Only a place
        // in the pane's cell that tmux's decorations explain is taken: a
        // status row at an edge the cell reaches, and a scrollbar on one
        // side.
        const left = std.math.cast(size.CellCountInt, tmux.left - @as(isize, @intCast(cell.x))) orelse return;
        const top = std.math.cast(size.CellCountInt, tmux.top - @as(isize, @intCast(cell.y))) orelse return;
        if (grid.columns > cell.columns or grid.rows > cell.rows) return;
        const taken_columns = cell.columns - grid.columns;
        const taken_rows = cell.rows - grid.rows;
        if (taken_columns != 0 and !scrollbars) return;
        if (left != 0 and left != taken_columns) return;
        if (top > 1 or taken_rows > 1) return;

        // A status line at the top takes the row it moves the pane by,
        // unless the row is the cell's only one.
        if (top == 1 and taken_rows == 0 and cell.rows > 1) return;
        const status: Window.PaneStatus = if (top == 1) .top else if (taken_rows == 1) .bottom else .none;
        switch (status) {
            .none => {},
            .top => if (!cell.at_top) return,
            .bottom => if (!cell.at_bottom) return,
        }
        pane.inset = .{ .left = left, .top = top };

        // An alternate screen has no scrollbar to measure, and a pane at
        // tmux's minimum width may have had its scrollbar squeezed out.
        if (!tmux.alternate and grid.columns > 1) {
            pane.bar = .{ .columns = taken_columns, .left = left > 0 };
        }

        const window = for (self.windows.items) |*window| {
            if (layoutContains(window.layout, pane_id)) break window;
        } else return;
        window.pane_status = switch (status) {
            .top, .bottom => status,

            // The pane has all its cell's rows. That says there is no status
            // line at an edge its cell reaches, unless the cell had only the
            // one row, which tmux leaves it.
            .none => if (cell.rows < 2) window.pane_status else switch (window.pane_status) {
                .none => .none,
                .top => if (cell.at_top) .none else .top,
                .bottom => if (cell.at_bottom) .none else .bottom,
            },
        };
    }

    const PaneGeometry = struct {
        id: usize,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
    };

    fn initLayout(
        io: std.Io,
        gpa_alloc: Allocator,
        panes_old: *const PanesMap,
        panes_new: *PanesMap,
        layout: Layout,
        root: *const Layout,
        status: Window.PaneStatus,
        max_scrollback: usize,
        fresh: bool,
        visible_pane: ?PaneGeometry,
        visible_found: *bool,
    ) !void {
        switch (layout.content) {
            // Nested layouts, continue going.
            .horizontal, .vertical => |layouts| {
                for (layouts) |l| {
                    try initLayout(
                        io,
                        gpa_alloc,
                        panes_old,
                        panes_new,
                        l,
                        root,
                        status,
                        max_scrollback,
                        fresh,
                        visible_pane,
                        visible_found,
                    );
                }
            },

            // A leaf! Initialize.
            .pane => |id| pane: {
                var zoomed = false;
                const geometry = if (visible_pane) |visible| geometry: {
                    if (visible.id == id) {
                        visible_found.* = true;
                        zoomed = true;
                        break :geometry visible;
                    }
                    break :geometry PaneGeometry{
                        .id = id,
                        .x = layout.x,
                        .y = layout.y,
                        .width = layout.width,
                        .height = layout.height,
                    };
                } else PaneGeometry{
                    .id = id,
                    .x = layout.x,
                    .y = layout.y,
                    .width = layout.width,
                    .height = layout.height,
                };
                const cols = std.math.cast(
                    size.CellCountInt,
                    geometry.width,
                ) orelse return error.InvalidPaneGeometry;
                const rows = std.math.cast(
                    size.CellCountInt,
                    geometry.height,
                ) orelse return error.InvalidPaneGeometry;
                if (cols == 0 or rows == 0) return error.InvalidPaneGeometry;

                // A zoomed pane is all the window shows.
                const cell: Pane.Cell = .{
                    .x = geometry.x,
                    .y = geometry.y,
                    .columns = cols,
                    .rows = rows,
                    .at_top = zoomed or layout.y == root.y,
                    .at_bottom = zoomed or layout.y + layout.height == root.y + root.height,
                };

                const gop = try panes_new.getOrPut(gpa_alloc, id);
                if (gop.found_existing) break :pane;
                errdefer _ = panes_new.swapRemove(gop.key_ptr.*);

                // If we already have this pane, it is already initialized
                // so just copy it over. Only a layout tmux just sent changes
                // its size. A live mirror keeps its size: either a resize
                // this Viewer sent has already applied tmux's rows, or
                // `reconcileGeometry` handles a resize from elsewhere. A
                // snapshot in progress replaces the contents anyway.
                if (panes_old.getEntry(id)) |entry| {
                    const pane = entry.value_ptr.*;
                    gop.value_ptr.* = pane;
                    if (!fresh) break :pane;
                    const place = panePlace(cell, status, pane.bar orelse .{}, pane.onAlternate());
                    pane.cell = cell;
                    pane.inset = place.inset;
                    pane.layout_cols = place.grid.columns;
                    pane.layout_rows = place.grid.rows;
                    if (pane.phase != .live) {
                        const t = pane.lockTerminal();
                        defer pane.unlockTerminal();
                        try t.resize(gpa_alloc, .{ .cols = place.grid.columns, .rows = place.grid.rows });
                        if (pane.active_screen == .alternate) pane.primary_stale = true;
                    }
                    break :pane;
                }

                // A new pane's scrollbar isn't known until tmux reports the
                // pane's size, which its first load does.
                const place = panePlace(cell, status, .{}, false);
                const pane = try Pane.init(io, gpa_alloc, .{
                    .cols = place.grid.columns,
                    .rows = place.grid.rows,
                    .max_scrollback_bytes = max_scrollback,
                });
                pane.cell = cell;
                pane.inset = place.inset;
                pane.layout_cols = place.grid.columns;
                pane.layout_rows = place.grid.rows;
                gop.value_ptr.* = pane;
            },
        }
    }

    /// History, saved and current screens, and pending output.
    const hydration_command_capacity = 4;

    /// Build the canonical snapshot sequence used by both first hydration and
    /// in-place refresh. The pane-state command is shared across new panes and
    /// is prepended separately by each caller.
    fn paneHydrationCommands(
        self: *const Viewer,
        pane_id: usize,
        pane: *const Pane,
        storage: []Command,
    ) []const Command {
        assert(storage.len >= hydration_command_capacity);
        var len: usize = 0;
        const history_line_limit = pane.history_line_limit orelse
            self.options.history_line_limit;
        if (history_line_limit == null or history_line_limit.? > 0) {
            storage[len] = .{ .pane_history = .{
                .id = pane_id,
                .line_limit = history_line_limit,
            } };
            len += 1;
        }
        const screen: Command.CaptureScreen = .{
            .id = pane_id,
            .styled = !pane.plain_screens,
        };
        storage[len] = .{ .pane_saved_visible = screen };
        len += 1;
        storage[len] = .{ .pane_visible = screen };
        len += 1;
        storage[len] = .{ .pane_pending = pane_id };
        len += 1;
        return storage[0..len];
    }

    /// Queue one command group hydrating `pane_ids`, each held in `panes`:
    /// the shared pane state, then each pane's captures. Nothing is queued if
    /// allocation fails.
    fn queueHydrationGroup(
        self: *Viewer,
        panes: *const PanesMap,
        pane_ids: []const usize,
    ) Allocator.Error!void {
        if (pane_ids.len == 0) return;
        try self.command_queue.ensureUnusedCapacity(
            self.alloc,
            1 + hydration_command_capacity * pane_ids.len,
        );
        self.command_queue.appendAssumeCapacity(.{
            .command = .pane_state,
            .group_end = false,
        });
        for (pane_ids, 0..) |pane_id, pane_index| {
            var storage: [hydration_command_capacity]Command = undefined;
            const hydration = self.paneHydrationCommands(
                pane_id,
                panes.get(pane_id).?,
                &storage,
            );
            for (hydration, 0..) |command, command_index| {
                self.command_queue.appendAssumeCapacity(.{
                    .command = command,
                    .group_end = pane_index + 1 == pane_ids.len and
                        command_index + 1 == hydration.len,
                });
            }
        }
    }

    /// tmux refused one of a pane's first-hydration captures, or skipped it
    /// after refusing an earlier command of the group. A pane topology
    /// already removed needs nothing; the others wait for tmux to list the
    /// session's panes.
    fn hydrationNotRun(self: *Viewer, pane_id: usize, refused: bool) Allocator.Error!void {
        const pane = self.panes.get(pane_id) orelse return;
        if (refused) pane.hydration_refusals +|= 1;
        pane.awaiting_recheck = true;
        if (self.hydration_recheck_queued) return;
        try self.queueCommands(&.{.hydration_recheck});
        self.hydration_recheck_queued = true;
    }

    /// Hydrate again the panes of a refused group that tmux still lists. A
    /// pane it doesn't list closed, and topology removes it.
    fn receivedHydrationRecheck(self: *Viewer, content: []const u8) !void {
        self.hydration_recheck_queued = false;

        var listed: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
        defer listed.deinit(self.alloc);
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line_raw| {
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            if (line.len == 0) continue;
            if (line[0] != '%') return error.InvalidPaneId;
            const id = std.fmt.parseInt(usize, line[1..], 10) catch
                return error.InvalidPaneId;
            try listed.put(self.alloc, id, {});
        }

        var retry: std.ArrayList(usize) = .empty;
        defer retry.deinit(self.alloc);
        var it = self.panes.iterator();
        while (it.next()) |kv| {
            const pane = kv.value_ptr.*;
            if (!pane.awaiting_recheck) continue;
            if (!listed.contains(kv.key_ptr.*)) continue;
            if (pane.hydration_refusals >= 2) return error.HydrationFailed;
            try retry.append(self.alloc, kv.key_ptr.*);
        }
        orderForHydration(self.windows.items, retry.items);
        try self.queueHydrationGroup(&self.panes, retry.items);
        for (retry.items) |id| self.panes.get(id).?.awaiting_recheck = false;
    }

    /// Enters the command queue state from any other state, queueing and
    /// emitting every complete command group.
    fn enterCommandQueue(
        self: *Viewer,
        arena_alloc: Allocator,
        commands: []const Command,
    ) (Allocator.Error || std.Io.Writer.Error)![]const Action {
        assert(self.state != .command_queue);
        assert(commands.len > 0);

        try self.queueCommands(commands);

        // Move into the command queue state
        self.state = .command_queue;

        var actions: std.ArrayList(Action) = .empty;
        try self.appendQueuedCommandActionsWithAllocator(&actions, arena_alloc);
        return actions.items;
    }

    /// Queue multiple independent commands. A caller must finish its current
    /// input by calling `appendQueuedCommandActions` so newly complete groups
    /// are emitted immediately.
    fn queueCommands(
        self: *Viewer,
        commands: []const Command,
    ) Allocator.Error!void {
        try self.command_queue.ensureUnusedCapacity(
            self.alloc,
            commands.len,
        );
        for (commands) |command| {
            self.command_queue.appendAssumeCapacity(.{
                .command = command,
                .group_end = true,
            });
        }
    }

    /// Format and emit every complete group that has not already been sent.
    fn appendQueuedCommandActions(
        self: *Viewer,
        actions: *std.ArrayList(Action),
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        var arena = self.action_arena.promote(self.alloc);
        defer self.action_arena = arena.state;
        try self.appendQueuedCommandActionsWithAllocator(actions, arena.allocator());
    }

    fn appendQueuedCommandActionsWithAllocator(
        self: *Viewer,
        actions: *std.ArrayList(Action),
        arena_alloc: Allocator,
    ) (Allocator.Error || std.Io.Writer.Error)!void {
        assert(self.sent_command_count <= self.command_queue.len());
        var it = self.command_queue.iterator(.forward);
        it.seekBy(@intCast(self.sent_command_count));

        while (it.idx < self.command_queue.len()) {
            var members: std.ArrayList([]const u8) = .empty;
            var command_count: usize = 0;
            var ended_group = false;
            while (it.next()) |queued| {
                var builder: std.Io.Writer.Allocating = .init(arena_alloc);
                try queued.command.formatCommand(&builder.writer);
                const member = builder.writer.buffered();
                assert(member.len > 0);
                assert(std.mem.indexOfAny(u8, member, "\r\n") == null);
                try members.append(arena_alloc, member);
                command_count += 1;
                if (queued.group_end) {
                    ended_group = true;
                    break;
                }
            }

            assert(members.items.len > 0);
            assert(ended_group);

            // The sent watermark advances only after both the borrowed group
            // and its action have been built successfully.
            try actions.append(arena_alloc, .{ .command = .{
                .members = members.items,
            } });
            self.sent_command_count += command_count;
        }
    }

    /// Helper to return a single action. The input action may use the arena
    /// for allocated memory; this will not touch the arena.
    fn singleAction(self: *Viewer, action: Action) []const Action {
        // Make our single action slice.
        self.action_single[0] = action;
        return &self.action_single;
    }

    fn defunct(self: *Viewer) []const Action {
        return self.defunctWith(.client_failure);
    }

    fn defunctWith(
        self: *Viewer,
        reason: ExitReason,
    ) []const Action {
        self.state = .defunct;
        return self.singleAction(.{ .exit = reason });
    }
};

const State = enum {
    /// We start in this state just after receiving the initial
    /// DCS 1000p opening sequence. We wait for an initial
    /// begin/end block that is guaranteed to be sent by tmux for
    /// the initial control mode command. (See tmux server-client.c
    /// where control mode starts).
    startup_block,

    /// After receiving the initial block, we wait for a session-changed
    /// notification to record the initial session ID.
    startup_session,

    /// Tmux has closed the control mode connection
    defunct,

    /// We're sitting on the command queue waiting for command output
    /// in the order provided in the `command_queue` field. This field
    /// isn't part of the state because it can be queued at any state.
    ///
    /// Precondition: if self.command_queue.len > 0, then the first
    /// command in the queue has already been sent to tmux (via a
    /// `command` Action). The next output is assumed to be the result
    /// of this command.
    ///
    /// To satisfy the above, any transitions INTO this state should
    /// send a command Action for the first command in the queue.
    command_queue,
};

const QueuedCommand = struct {
    command: Command,
    group_end: bool,
    refresh_pane_id: ?usize = null,
};

const Command = union(enum) {
    /// List all windows so we can sync our window state.
    list_windows,

    /// Capture history for the given pane ID.
    pane_history: CaptureHistory,

    /// Capture the primary screen saved behind an active alternate screen.
    pane_saved_visible: CaptureScreen,

    /// Capture the current visible area for the given pane ID.
    pane_visible: CaptureScreen,

    /// Capture output queued while the pane snapshots were taken.
    pane_pending: usize,

    /// Capture the pane terminal state as best we can. The pane ID(s)
    /// are part of the output so we can map it back to our panes.
    pane_state,

    /// Capture authoritative state for one in-place pane refresh. A targeted
    /// display-message returns only this pane, keeping the response small and
    /// binding its geometry to this group without enumerating siblings.
    pane_refresh_state: usize,

    /// Refresh pane labels for one window without touching terminal state.
    pane_metadata: usize,

    /// Get the tmux server version.
    tmux_version,

    /// Report the initial control-client grid before querying topology.
    client_size: Viewer.ClientSize,

    /// A resize Remux applies itself: every pane sampled before and after
    /// `refresh-client -C` in one command line, which tmux runs without
    /// parsing pane output in between.
    resize_sample_before,
    resize_client: Viewer.ClientSize,
    resize_sample_after,

    /// A window resize, sampled as a client resize is.
    resize_window: WindowResize,

    /// The screen of a pane that a client resize narrows and widens again,
    /// captured after its after sample.
    resize_screen: CaptureScreen,

    /// Stop and resume tmux's output for one pane around a recapture, so
    /// output the snapshot already contains is never applied again.
    pane_pause: usize,
    pane_continue: usize,

    /// List the session's panes after tmux refused a hydration, to tell the
    /// refused panes that still exist from the ones that closed.
    hydration_recheck,

    /// User command. This is a command provided by the user. Since
    /// this is user provided, we can't be sure what it is.
    user: []const u8,

    const CaptureHistory = struct {
        id: usize,
        line_limit: ?usize,
    };

    const CaptureScreen = struct {
        id: usize,

        /// With the cells' styles. A screen whose styled reply was too
        /// large is captured again without them.
        styled: bool,
    };

    const WindowResize = struct {
        window_id: usize,

        /// Null clears the window's size.
        size: ?Viewer.ClientSize,

        /// The window size tmux keeps once it has run this.
        fn applied(self: WindowResize) ?Viewer.WindowSize {
            const window_size = self.size orelse return null;
            return .{ .window_id = self.window_id, .size = window_size };
        }
    };

    pub fn deinit(self: Command, alloc: Allocator) void {
        return switch (self) {
            .list_windows,
            .pane_history,
            .pane_saved_visible,
            .pane_visible,
            .pane_pending,
            .pane_state,
            .pane_refresh_state,
            .pane_metadata,
            .tmux_version,
            .client_size,
            .resize_sample_before,
            .resize_client,
            .resize_sample_after,
            .resize_window,
            .resize_screen,
            .pane_pause,
            .pane_continue,
            .hydration_recheck,
            => {},
            .user => |v| alloc.free(v),
        };
    }

    /// The pane whose first hydration this capture is part of.
    fn hydrationPane(self: Command) ?usize {
        return switch (self) {
            .pane_history => |capture| capture.id,
            .pane_saved_visible, .pane_visible => |capture| capture.id,
            .pane_pending => |id| id,
            else => null,
        };
    }

    fn isHydration(self: Command) bool {
        return switch (self) {
            .pane_state,
            .pane_refresh_state,
            .pane_history,
            .pane_saved_visible,
            .pane_visible,
            .pane_pending,
            .pane_pause,
            .pane_continue,
            => true,
            .list_windows,
            .pane_metadata,
            .tmux_version,
            .client_size,
            .resize_sample_before,
            .resize_client,
            .resize_sample_after,
            .resize_window,
            .resize_screen,
            .hydration_recheck,
            .user,
            => false,
        };
    }

    /// Format one command member without transport framing.
    pub fn formatCommand(
        self: Command,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        switch (self) {
            .list_windows => try writer.writeAll(std.fmt.comptimePrint(
                "list-windows -F '{s}'",
                .{comptime Format.list_windows.comptimeFormat()},
            )),

            .pane_history => |capture| {
                // -S - starts at the oldest retained row. A negative number
                // requests at most that many rows before the visible area.
                if (capture.line_limit) |limit| {
                    assert(limit > 0);
                    try writer.print(
                        "capture-pane -p -e -N -q -S -{d} -E -1 -t %{d}",
                        .{ limit, capture.id },
                    );
                } else {
                    try writer.print(
                        "capture-pane -p -e -N -q -S - -E -1 -t %{d}",
                        .{capture.id},
                    );
                }
            },

            .pane_saved_visible => |capture| try writer.print(
                // -p = output to stdout instead of buffer
                // -e = output escape sequences for SGR
                // -N = preserve trailing cells and their styles
                // -a = capture the saved primary screen behind alternate
                // -q = return empty if no saved screen exists
                "capture-pane -p{s} -N -a -q -t %{d}",
                .{ if (capture.styled) " -e" else "", capture.id },
            ),

            .pane_visible, .resize_screen => |capture| try writer.print(
                // -N preserves styled trailing cells in the current grid.
                "capture-pane -p{s} -N -q -t %{d}",
                .{ if (capture.styled) " -e" else "", capture.id },
            ),

            .pane_pending => |id| try writer.print(
                // -P = pending output not yet written to the pane
                // -C = octal-escape non-printable bytes
                "capture-pane -p -P -C -t %{d}",
                .{id},
            ),

            .pane_state => try writer.writeAll(std.fmt.comptimePrint(
                "list-panes -s -F '{s}'",
                .{comptime Format.list_panes.comptimeFormat()},
            )),

            .pane_refresh_state => |id| try writer.print(
                "display-message -p -t %{d} -F '{s}'",
                .{ id, comptime Format.list_panes.comptimeFormat() },
            ),

            .pane_metadata => |window_id| try writer.print(
                "list-panes -t @{d} -F '{s}'",
                .{ window_id, comptime Format.pane_metadata.comptimeFormat() },
            ),

            .tmux_version => try writer.writeAll(std.fmt.comptimePrint(
                "display-message -p '{s}'",
                .{comptime Format.tmux_version.comptimeFormat()},
            )),

            .client_size, .resize_client => |client_size| try writer.print(
                "refresh-client -C {d}x{d}",
                .{ client_size.columns, client_size.rows },
            ),

            .resize_window => |window_resize| if (window_resize.size) |window_size| try writer.print(
                "refresh-client -C @{d}:{d}x{d}",
                .{ window_resize.window_id, window_size.columns, window_size.rows },
            ) else try writer.print("refresh-client -C @{d}:", .{window_resize.window_id}),

            .resize_sample_before, .resize_sample_after => try writer.writeAll(std.fmt.comptimePrint(
                "list-panes -s -F '{s}'",
                .{Format.resize_sample_format},
            )),

            .pane_pause => |id| try writer.print("refresh-client -A '%{d}:pause'", .{id}),

            .pane_continue => |id| try writer.print("refresh-client -A '%{d}:continue'", .{id}),

            .hydration_recheck => try writer.writeAll("list-panes -s -F '#{pane_id}'"),

            .user => |v| try writer.writeAll(v),
        }
    }
};

/// Format strings used for commands in our viewer.
const Format = struct {
    /// The variables included in this format, in order.
    vars: []const output.Variable,

    /// The delimiter to use between variables. Formats whose final field may
    /// contain it must use the final-remainder parser.
    delim: u8,

    const list_panes: Format = .{
        .delim = ';',
        .vars = &.{
            .pane_id,
            .pane_width,
            .pane_height,
            .pane_left,
            .pane_top,
            .pane_scrollbars,
            // Cursor position & appearance
            .cursor_x,
            .cursor_y,
            .cursor_flag,
            .cursor_shape,
            .cursor_colour,
            .cursor_blinking,
            // Alternate screen
            .alternate_on,
            .alternate_screen,
            .alternate_saved_x,
            .alternate_saved_y,
            // Terminal modes
            .insert_flag,
            .wrap_flag,
            .keypad_flag,
            .keypad_cursor_flag,
            .origin_flag,
            // Mouse modes
            .mouse_all_flag,
            .mouse_button_flag,
            .mouse_standard_flag,
            .mouse_utf8_flag,
            .mouse_sgr_flag,
            .history_size,
            // Scroll region
            .scroll_region_upper,
            .scroll_region_lower,
            // Tab stops
            .pane_tabs,
            .pane_key_mode,
            .pane_current_command,
            .pane_current_path,
        },
    };

    const pane_metadata: Format = .{
        .delim = ';',
        .vars = &.{
            .pane_id,
            .pane_current_command,
            .pane_current_path,
        },
    };

    const resize_sample: Format = .{
        .delim = ';',
        .vars = &.{
            .pane_id,
            .pane_width,
            .pane_height,
            .pane_left,
            .pane_top,
            .cursor_x,
            .cursor_y,
            .history_size,
            .alternate_on,
            .window_layout,
            .window_visible_layout,
        },
    };

    /// The `resize_sample` fields, sent on every resize for every pane in
    /// the session. A window's layout is needed once, and its visible
    /// layout only while it's zoomed, so tmux prints them only for the
    /// window's top-left pane and its zoomed (active) pane and leaves both
    /// fields empty elsewhere.
    const resize_sample_format = format: {
        const pane_fields: Format = .{
            .delim = ';',
            .vars = resize_sample.vars[0 .. resize_sample.vars.len - 2],
        };
        break :format pane_fields.comptimeFormat() ++
            ";#{?#{||:#{&&:#{window_zoomed_flag},#{pane_active}},#{&&:#{pane_at_top},#{pane_at_left}}}," ++
            "#{window_layout};#{?window_zoomed_flag,#{window_visible_layout},},;}";
    };

    const list_windows: Format = .{
        .delim = ' ',
        .vars = &.{
            .session_id,
            .window_id,
            .window_active,
            .pane_id,
            .window_width,
            .window_height,
            .window_layout,
            .window_visible_layout,
            .window_name,
        },
    };

    const list_windows_prefix: Format = .{
        .delim = ' ',
        .vars = Format.list_windows.vars[0 .. Format.list_windows.vars.len - 1],
    };

    const tmux_version: Format = .{
        .delim = ' ',
        .vars = &.{.version},
    };

    /// The format string, available at comptime.
    pub fn comptimeFormat(comptime self: Format) []const u8 {
        return output.comptimeFormat(self.vars, self.delim);
    }

    /// The struct that can contain the parsed output.
    pub fn Struct(comptime self: Format) type {
        return output.FormatStruct(self.vars);
    }
};

fn testClientBlock(data: []const u8) control.Notification.Block {
    return .{
        .data = data,
        .meta = .{ .time = 0, .number = 0, .flags = 1 },
    };
}

const TestPaneState = struct {
    pane_id: usize = 1,
    pane_current_command: []const u8 = "zsh",
    pane_current_path: []const u8 = "/Users/test/project",
    cursor_y: usize = 0,
    alternate_on: bool = false,
    mouse_all: bool = false,
    mouse_button: bool = false,
    mouse_standard: bool = false,
    mouse_utf8: bool = false,
    mouse_sgr: bool = false,
    scroll_region_upper: usize = 0,
    scroll_region_lower: usize = 2,
    pane_key_mode: []const u8 = "VT10x",
};

fn testPaneState(
    buffer: []u8,
    state: TestPaneState,
) std.fmt.BufPrintError![]const u8 {
    return std.fmt.bufPrint(
        buffer,
        "%{d};10;3;0;0;off;0;{d};1;block;;0;{d};1;4294967295;4294967295;" ++
            "0;1;0;0;0;{d};{d};{d};{d};{d};0;{d};{d};;{s};{s};{s}",
        .{
            state.pane_id,
            state.cursor_y,
            @intFromBool(state.alternate_on),
            @intFromBool(state.mouse_all),
            @intFromBool(state.mouse_button),
            @intFromBool(state.mouse_standard),
            @intFromBool(state.mouse_utf8),
            @intFromBool(state.mouse_sgr),
            state.scroll_region_upper,
            state.scroll_region_lower,
            state.pane_key_mode,
            state.pane_current_command,
            state.pane_current_path,
        },
    );
}

fn addTestPane(viewer: *Viewer) Allocator.Error!*Viewer.Pane {
    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 3,
    });
    errdefer pane.deinit(testing.allocator);
    try viewer.panes.put(testing.allocator, 1, pane);
    return pane;
}

const TestStep = struct {
    input: Viewer.Input,
    contains_tags: []const std.meta.Tag(Viewer.Action) = &.{},
    contains_command: []const u8 = "",
    check: ?*const fn (viewer: *Viewer, []const Viewer.Action) anyerror!void = null,
    check_command: ?*const fn (viewer: *Viewer, []const u8) anyerror!void = null,

    fn run(self: TestStep, viewer: *Viewer) !void {
        const actions = viewer.next(self.input);

        // Member text is unframed; the group writer owns separators and the
        // single transport newline.
        for (actions) |action| {
            if (action == .command) {
                for (action.command.members) |member| {
                    try testing.expect(member.len > 0);
                    try testing.expect(std.mem.indexOfAny(u8, member, "\r\n") == null);
                }
                var serialized: std.Io.Writer.Allocating = .init(testing.allocator);
                defer serialized.deinit();
                try action.command.write(&serialized.writer);
                try testing.expect(std.mem.endsWith(
                    u8,
                    serialized.writer.buffered(),
                    "\n",
                ));
            }
        }

        for (self.contains_tags) |tag| {
            var found = false;
            for (actions) |action| {
                if (action == tag) {
                    found = true;
                    break;
                }
            }
            try testing.expect(found);
        }

        if (self.contains_command.len > 0) {
            var found = false;
            for (actions) |action| {
                if (action == .command and
                    std.mem.startsWith(
                        u8,
                        action.command.members[0],
                        self.contains_command,
                    ))
                {
                    found = true;
                    break;
                }
            }
            try testing.expect(found);
        }

        if (self.check) |check_fn| {
            try check_fn(viewer, actions);
        }

        if (self.check_command) |check_fn| {
            var found = false;
            for (actions) |action| {
                if (action == .command) {
                    found = true;
                    var serialized: std.Io.Writer.Allocating = .init(testing.allocator);
                    defer serialized.deinit();
                    try action.command.write(&serialized.writer);
                    try check_fn(viewer, serialized.writer.buffered());
                }
            }
            try testing.expect(found);
        }
    }
};

/// A helper to run a series of test steps against a viewer and assert
/// that the expected actions are produced.
///
/// I'm generally not a fan of these types of abstracted tests because
/// it makes diagnosing failures harder, but being able to construct
/// simulated tmux inputs and verify outputs is going to be extremely
/// important since the tmux control mode protocol is very complex and
/// fragile.
fn testViewer(viewer: *Viewer, steps: []const TestStep) !void {
    for (steps, 0..) |step, i| {
        step.run(viewer) catch |err| {
            log.warn("testViewer step failed i={} step={}", .{ i, step });
            return err;
        };
    }
}

test "retained terminal outlives concurrent pane removal" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 2,
    });
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    const Context = struct {
        terminal: *SharedTerminal,
        locked: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,
        done: std.Io.Event = .unset,
        observed_cols: size.CellCountInt = 0,

        fn run(self: *@This()) void {
            self.terminal.mutex.lockUncancelable(self.terminal.terminal.io());
            self.locked.set(testing.io);
            self.proceed.waitUncancelable(testing.io);
            self.observed_cols = self.terminal.terminal.cols;
            self.terminal.mutex.unlock(self.terminal.terminal.io());
            self.terminal.release();
            self.done.set(testing.io);
        }
    };
    var context: Context = .{ .terminal = pane.retainTerminal() };
    const thread = std.Thread.spawn(.{}, Context.run, .{&context}) catch |err| {
        context.terminal.release();
        return err;
    };
    defer {
        context.proceed.set(testing.io);
        thread.join();
    }

    try context.locked.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try viewer.syncLayouts(&.{}, .all);
    try testing.expectEqual(0, viewer.panes.count());
    context.proceed.set(testing.io);
    try context.done.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try testing.expectEqual(10, context.observed_cols);
}

test "minimum tmux version" {
    try testing.expect(!Viewer.supportsTmuxVersion("2.9a"));
    try testing.expect(!Viewer.supportsTmuxVersion("3.0a"));
    try testing.expect(Viewer.supportsTmuxVersion("3.1"));
    try testing.expect(Viewer.supportsTmuxVersion("3.1c"));
    try testing.expect(Viewer.supportsTmuxVersion("3.2a"));
    try testing.expect(Viewer.supportsTmuxVersion("next-3.1"));
    try testing.expect(Viewer.supportsTmuxVersion("4.0"));
    try testing.expect(!Viewer.supportsTmuxVersion("3"));
    try testing.expect(!Viewer.supportsTmuxVersion("3.x"));
    try testing.expect(!Viewer.supportsTmuxVersion("unknown"));
}

test "list-windows parses the complete final window name" {
    const prefix =
        "$42 @7 1 %3 83 44 b7dd,83x44,0,0,3 b7dd,83x44,0,0,3";

    const named = try Viewer.parseWindowListLine(prefix ++ " editor window");
    try testing.expectEqual(42, named.session_id);
    try testing.expectEqual(7, named.window_id);
    try testing.expectEqualStrings("editor window", named.window_name);

    const padded = try Viewer.parseWindowListLine(prefix ++ "  padded name  ");
    try testing.expectEqualStrings(" padded name  ", padded.window_name);

    const empty = try Viewer.parseWindowListLine(prefix ++ " ");
    try testing.expectEqualStrings("", empty.window_name);

    const escaped_control = try Viewer.parseWindowListLine(prefix ++ " a\\001b");
    try testing.expectEqualStrings("a\\001b", escaped_control.window_name);

    const escaped_sequence = try Viewer.parseWindowListLine(prefix ++ " e\\033]x");
    try testing.expectEqualStrings("e\\033]x", escaped_sequence.window_name);

    const escaped_invalid = try Viewer.parseWindowListLine(prefix ++ " f\\377g");
    try testing.expectEqualStrings("f\\377g", escaped_invalid.window_name);

    const raw_tab = try Viewer.parseWindowListLine(prefix ++ " tab\tname");
    try testing.expectEqualStrings("tab\tname", raw_tab.window_name);

    try testing.expectError(
        error.InvalidWindowRecord,
        Viewer.parseWindowListLine(prefix),
    );
}

test "list-windows command requests the standard tmux window name" {
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    defer builder.deinit();
    const command: Command = .list_windows;
    try command.formatCommand(&builder.writer);
    try testing.expect(std.mem.endsWith(
        u8,
        builder.writer.buffered(),
        " #{window_name}'",
    ));
}

test "pane state query requests specific tmux mouse flags" {
    // The aggregate mouse_any_flag is not an output variable, so the query
    // can only request the specific selector and format flags.
    for ([_]output.Variable{
        .mouse_all_flag,
        .mouse_button_flag,
        .mouse_standard_flag,
        .mouse_utf8_flag,
        .mouse_sgr_flag,
    }) |variable| {
        try testing.expect(std.mem.indexOfScalar(output.Variable, Format.list_panes.vars, variable) != null);
    }
}

test "pane hydration restores tmux mouse modes and effective flags" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try addTestPane(&viewer);
    const terminal = &pane.terminal_owner.terminal;
    var state_buffer: [256]u8 = undefined;

    const cases = [_]struct {
        state: TestPaneState,
        event: mouse.Event,
        format: mouse.Format,
        screen: ScreenSet.Key = .primary,
    }{
        .{
            .state = .{ .mouse_standard = true, .mouse_utf8 = true },
            .event = .normal,
            .format = .utf8,
        },
        .{
            // The alternate-screen case proves routing observes the hydrated
            // effective mode before the application emits any live output.
            .state = .{
                .alternate_on = true,
                .mouse_button = true,
                .mouse_sgr = true,
            },
            .event = .button,
            .format = .sgr,
            .screen = .alternate,
        },
        .{
            // Conflicting input also proves all-motion and SGR precedence.
            .state = .{
                .mouse_all = true,
                .mouse_button = true,
                .mouse_standard = true,
                .mouse_utf8 = true,
                .mouse_sgr = true,
            },
            .event = .any,
            .format = .sgr,
        },
        .{ .state = .{}, .event = .none, .format = .x10 },
    };

    for (cases) |case| {
        _ = try viewer.receivedPaneState(null, try testPaneState(&state_buffer, case.state));
        try testing.expectEqual(case.screen, pane.active_screen);
        try testing.expectEqual(terminal.screens.get(case.screen).?, terminal.screens.active);
        try testing.expectEqual(case.event, terminal.flags.mouse_event);
        try testing.expectEqual(case.event == .normal, terminal.modes.get(.mouse_event_normal));
        try testing.expectEqual(case.event == .button, terminal.modes.get(.mouse_event_button));
        try testing.expectEqual(case.event == .any, terminal.modes.get(.mouse_event_any));
        try testing.expect(!terminal.modes.get(.mouse_event_x10));
        try testing.expectEqual(case.format, terminal.flags.mouse_format);
        try testing.expectEqual(case.format == .utf8, terminal.modes.get(.mouse_format_utf8));
        try testing.expectEqual(case.format == .sgr, terminal.modes.get(.mouse_format_sgr));
        try testing.expect(!terminal.modes.get(.mouse_format_urxvt));
        try testing.expect(!terminal.modes.get(.mouse_format_sgr_pixels));
    }
}

test "pane state ignores out of bounds scroll regions" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    const pane = try addTestPane(&viewer);
    const terminal = &pane.terminal_owner.terminal;
    var state_buffer: [256]u8 = undefined;

    // An empty region, then one far past the screen. The rest of the line
    // still applies.
    for ([_][2]usize{ .{ 2, 1 }, .{ 0, 60000 } }) |region| {
        _ = try viewer.receivedPaneState(null, try testPaneState(&state_buffer, .{
            .cursor_y = 2,
            .scroll_region_upper = region[0],
            .scroll_region_lower = region[1],
        }));
        try testing.expectEqual(2, pane.cursor.?.y);
        try testing.expectEqual(0, terminal.scrolling_region.top);
        try testing.expectEqual(terminal.rows - 1, terminal.scrolling_region.bottom);
    }

    // Vertical tabs act as linefeeds and must scroll within the screen.
    pane.phase = .live;
    var vertical_tabs = [_]u8{0x0b} ** 30;
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 1,
        .data = &vertical_tabs,
    } } });
    try testing.expectEqual(terminal.rows - 1, terminal.screens.active.cursor.y);
}

test "pane state seeds the modifyOtherKeys level tmux reports" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    const pane = try addTestPane(&viewer);
    const terminal = &pane.terminal_owner.terminal;
    var state_buffer: [256]u8 = undefined;

    const Case = struct { mode: []const u8, level_1: bool, level_2: bool };
    // In order: each line applies to the terminal the one before left.
    for ([_]Case{
        .{ .mode = "VT10x", .level_1 = false, .level_2 = false },
        .{ .mode = "", .level_1 = false, .level_2 = false },
        .{ .mode = "Ext 1", .level_1 = true, .level_2 = false },
        .{ .mode = "Ext 2", .level_1 = false, .level_2 = true },
        // Empty, or a value this client doesn't know, is no evidence: the
        // mirror keeps what it holds.
        .{ .mode = "", .level_1 = false, .level_2 = true },
        .{ .mode = "Ext 3", .level_1 = false, .level_2 = true },
        // tmux knows the program holds no level, as after a reset this
        // client didn't see.
        .{ .mode = "VT10x", .level_1 = false, .level_2 = false },
        .{ .mode = "Ext 1", .level_1 = true, .level_2 = false },
    }) |case| {
        _ = try viewer.receivedPaneState(null, try testPaneState(&state_buffer, .{
            .pane_key_mode = case.mode,
        }));
        try testing.expectEqual(case.level_1, terminal.flags.modify_other_keys_1);
        try testing.expectEqual(case.level_2, terminal.flags.modify_other_keys_2);
    }

    // A re-read keeps a level the pane's own output set while tmux, with
    // extended-keys off, doesn't know it; and takes a level tmux reports.
    terminal.flags.modify_other_keys_1 = false;
    terminal.flags.modify_other_keys_2 = false;
    pane.stream.nextSlice("\x1b[>4;2m");
    try testing.expect(terminal.flags.modify_other_keys_2);
    pane.phase = .refreshing;
    _ = try viewer.receivedPaneState(1, try testPaneState(&state_buffer, .{ .pane_key_mode = "" }));
    _ = try viewer.receivedPanePending(1, .{ .captured = "" });
    try testing.expect(terminal.flags.modify_other_keys_2);

    pane.stream.nextSlice("\x1b[>4m");
    try testing.expect(!terminal.flags.modify_other_keys_2);
    pane.phase = .refreshing;
    _ = try viewer.receivedPaneState(1, try testPaneState(&state_buffer, .{ .pane_key_mode = "Ext 2" }));
    _ = try viewer.receivedPanePending(1, .{ .captured = "" });
    try testing.expect(terminal.flags.modify_other_keys_2);

    // The program's reset is lost while the pane is paused for a recapture,
    // and tmux, which tracks the mode, reports none.
    pane.phase = .refreshing;
    _ = try viewer.receivedPaneState(1, try testPaneState(&state_buffer, .{ .pane_key_mode = "VT10x" }));
    _ = try viewer.receivedPanePending(1, .{ .captured = "" });
    try testing.expect(!terminal.flags.modify_other_keys_2 and !terminal.flags.modify_other_keys_1);
}

test "pane refresh preserves parser-only mouse modes" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try addTestPane(&viewer);
    const terminal = &pane.terminal_owner.terminal;
    var state_buffer: [256]u8 = undefined;

    _ = try viewer.receivedPaneState(null, try testPaneState(&state_buffer, .{}));
    pane.stream.nextSlice("\x1b[?9h\x1b[?1015h");
    pane.phase = .refreshing;
    _ = try viewer.receivedPaneState(1, try testPaneState(&state_buffer, .{}));
    _ = try viewer.receivedPanePending(1, .{ .captured = "" });
    try testing.expectEqual(.x10, terminal.flags.mouse_event);
    try testing.expect(terminal.modes.get(.mouse_event_x10));
    try testing.expectEqual(.urxvt, terminal.flags.mouse_format);
    try testing.expect(terminal.modes.get(.mouse_format_urxvt));

    pane.stream.nextSlice("\x1b[?1016h");
    pane.phase = .refreshing;
    _ = try viewer.receivedPaneState(1, try testPaneState(&state_buffer, .{}));
    _ = try viewer.receivedPanePending(1, .{ .captured = "" });
    try testing.expectEqual(.x10, terminal.flags.mouse_event);
    try testing.expect(terminal.modes.get(.mouse_event_x10));
    try testing.expectEqual(.sgr_pixels, terminal.flags.mouse_format);
    try testing.expect(terminal.modes.get(.mouse_format_urxvt));
    try testing.expect(terminal.modes.get(.mouse_format_sgr_pixels));
}

test "active topology creates configured pane terminals" {
    const max_scrollback: usize = 123_456;
    var viewer = try Viewer.init(testing.io, testing.allocator, .{
        .max_scrollback = max_scrollback,
    });
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.session_id = 42;

    const topology =
        \\$42 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 zero
        \\$42 @1 0 %1 83 44 b7de,83x44,0,0,1 b7de,83x44,0,0,1 one
    ;
    {
        var arena = viewer.action_arena.promote(viewer.alloc);
        defer viewer.action_arena = arena.state;
        var actions: std.ArrayList(Viewer.Action) = .empty;
        try viewer.receivedListWindows(
            arena.allocator(),
            &actions,
            topology,
        );
        try testing.expectEqual(1, actions.items.len);
        try testing.expect(actions.items[0] == .windows);
    }

    try testing.expectEqual(2, viewer.windows.items.len);
    try testing.expect(viewer.windows.items[0].is_active);
    try testing.expectEqual(0, viewer.windows.items[0].active_pane_id);
    try testing.expect(!viewer.windows.items[1].is_active);
    try testing.expectEqual(1, viewer.windows.items[1].active_pane_id);
    {
        const terminal_owner = viewer.panes.get(0).?.terminal_owner;
        terminal_owner.mutex.lockUncancelable(terminal_owner.terminal.io());
        defer terminal_owner.mutex.unlock(terminal_owner.terminal.io());
        try testing.expectEqual(
            max_scrollback,
            terminal_owner.terminal.screens.get(.primary).?.pages.limits.bytes.explicit,
        );
    }

    const queue_len = viewer.command_queue.len();
    const sent_command_count = viewer.sent_command_count;
    const pane_count = viewer.panes.count();
    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        failing.fail_index = failing.alloc_index;
        const original_alloc = viewer.alloc;
        defer viewer.alloc = original_alloc;
        viewer.alloc = failing.allocator();

        const pane_changed = viewer.next(.{ .tmux = .{
            .window_pane_changed = .{ .window_id = 1, .pane_id = 7 },
        } });
        try testing.expectEqual(1, pane_changed.len);
        try testing.expect(pane_changed[0] == .windows);
        try testing.expectEqual(viewer.windows.items.ptr, pane_changed[0].windows.ptr);
        try testing.expectEqual(7, viewer.windows.items[1].active_pane_id);

        try testing.expectEqual(0, viewer.next(.{ .tmux = .{
            .window_pane_changed = .{ .window_id = 1, .pane_id = 7 },
        } }).len);
        try testing.expectEqual(0, viewer.next(.{ .tmux = .{
            .window_pane_changed = .{ .window_id = 99, .pane_id = 9 },
        } }).len);
        try testing.expectEqual(0, viewer.next(.{ .tmux = .{
            .session_window_changed = .{ .session_id = 99, .window_id = 1 },
        } }).len);
        try testing.expectEqual(0, viewer.next(.{ .tmux = .{
            .session_window_changed = .{ .session_id = 42, .window_id = 99 },
        } }).len);

        const window_changed = viewer.next(.{ .tmux = .{
            .session_window_changed = .{ .session_id = 42, .window_id = 1 },
        } });
        try testing.expectEqual(1, window_changed.len);
        try testing.expect(window_changed[0] == .windows);
        try testing.expect(!viewer.windows.items[0].is_active);
        try testing.expect(viewer.windows.items[1].is_active);
        try testing.expectEqual(0, viewer.next(.{ .tmux = .{
            .session_window_changed = .{ .session_id = 42, .window_id = 1 },
        } }).len);
    }

    try testing.expectEqual(queue_len, viewer.command_queue.len());
    try testing.expectEqual(sent_command_count, viewer.sent_command_count);
    try testing.expectEqual(pane_count, viewer.panes.count());

    viewer.resetActionArena();
    var layout_actions: std.ArrayList(Viewer.Action) = .empty;
    try viewer.layoutChanged(
        &layout_actions,
        1,
        "b7de,83x44,0,0,1",
        "b7de,83x44,0,0,1",
    );
    try testing.expectEqual(1, layout_actions.items.len);
    try testing.expect(viewer.windows.items[1].is_active);
    try testing.expectEqual(7, viewer.windows.items[1].active_pane_id);

    viewer.resetActionArena();
    {
        var arena = viewer.action_arena.promote(viewer.alloc);
        defer viewer.action_arena = arena.state;
        var actions: std.ArrayList(Viewer.Action) = .empty;
        try viewer.receivedListWindows(
            arena.allocator(),
            &actions,
            topology,
        );
        try testing.expectEqual(1, actions.items.len);
    }
    try testing.expect(viewer.windows.items[0].is_active);
    try testing.expectEqual(0, viewer.windows.items[0].active_pane_id);
    try testing.expect(!viewer.windows.items[1].is_active);
    try testing.expectEqual(1, viewer.windows.items[1].active_pane_id);
}

test "unsupported tmux exits before topology hydration" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "old",
            } } },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.0a") } },
            .contains_tags = &.{.exit},
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, actions.len);
                    try testing.expectEqual(State.defunct, v.state);
                    try testing.expectEqualStrings("", v.tmux_version);
                }
            }).check,
        },
    });
}

test "first hydration fetches the current window's active pane first" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    // The current window is listed last and is split; its active pane, %2,
    // is the second leaf of its layout.
    const split = "9c1f,83x44,0,0{41x44,0,0,1,41x44,42,0,2}";
    try testViewer(&viewer, &.{
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "order",
            } } },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.5a") } },
        },
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock(
                    "$1 @0 0 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell\n" ++
                        "$1 @1 1 %2 83 44 " ++ split ++ " " ++ split ++ " work",
                ),
            } },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    const group = for (actions) |action| switch (action) {
                        .command => |g| if (std.mem.startsWith(u8, g.members[0], "list-panes -s -F '#{pane_id};")) break g,
                        else => {},
                    } else return error.TestExpectedHydrationGroup;
                    // Every capture after the pane state, in order, with each
                    // pane's captures (its pending one last) together.
                    var targets: [12]usize = undefined;
                    try testing.expectEqual(1 + 3 * 4, group.members.len);
                    for (group.members[1..], 0..) |member, i| {
                        const at = std.mem.lastIndexOf(u8, member, "-t %").?;
                        targets[i] = try std.fmt.parseInt(usize, member[at + 4 ..], 10);
                    }
                    try testing.expectEqualSlices(usize, &.{ 2, 2, 2, 2, 1, 1, 1, 1, 0, 0, 0, 0 }, &targets);
                }
            }).check,
        },
    });
}

test "a hydration recheck fetches the current window's pane first" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try viewer.windows.append(testing.allocator, try testResizeWindow(0, "b7dd,83x44,0,0,0", false));
    var current = try testResizeWindow(1, "b7de,83x44,0,0,1", true);
    current.active_pane_id = 1;
    viewer.windows.append(testing.allocator, current) catch |err| {
        current.deinit(testing.allocator);
        return err;
    };
    for ([_]usize{ 0, 1 }) |id| {
        const pane = try testResizePane(&viewer, id, 10, "");
        pane.phase = .initial_hydrating;
        pane.awaiting_recheck = true;
    }

    try viewer.receivedHydrationRecheck("%0\n%1\n");
    var order: std.ArrayList(usize) = .empty;
    defer order.deinit(testing.allocator);
    var it = viewer.command_queue.iterator(.forward);
    while (it.next()) |queued| {
        if (queued.command.hydrationPane()) |id| try order.append(testing.allocator, id);
    }
    try testing.expectEqualSlices(usize, &.{ 1, 1, 1, 1, 0, 0, 0, 0 }, order.items);
}

test "hydration order puts the current window's active pane, then its other panes, first" {
    var background = try testResizeWindow(0, "b7dd,83x44,0,0,0", false);
    defer background.deinit(testing.allocator);
    var current = try testResizeWindow(1, "862b,83x44,0,0{27x44,0,0,1,27x44,28,0,4,27x44,56,0,2}", true);
    defer current.deinit(testing.allocator);
    current.active_pane_id = 2;
    var later = try testResizeWindow(2, "b7e0,83x44,0,0,3", false);
    defer later.deinit(testing.allocator);
    const windows = [_]Viewer.Window{ background, current, later };

    var ids = [_]usize{ 0, 1, 2, 3, 4 };
    Viewer.orderForHydration(&windows, &ids);
    try testing.expectEqualSlices(usize, &.{ 2, 1, 4, 0, 3 }, &ids);

    // An active pane listed for another window doesn't jump ahead.
    current.active_pane_id = 3;
    const stale = [_]Viewer.Window{ background, current, later };
    var others = [_]usize{ 0, 3, 1 };
    Viewer.orderForHydration(&stale, &others);
    try testing.expectEqualSlices(usize, &.{ 1, 0, 3 }, &others);

    // With no current window, the order is kept.
    var unchanged = [_]usize{ 3, 0, 1 };
    Viewer.orderForHydration(windows[0..1], &unchanged);
    try testing.expectEqualSlices(usize, &.{ 3, 0, 1 }, &unchanged);
}

test "zero history limit omits initial history capture" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{
        .history_line_limit = 0,
    });
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "no-history",
            } } },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.1") } },
        },
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock("$1 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell"),
            } },
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.startsWith(u8, command, "list-panes -s"));
                    try testing.expectEqual(3, std.mem.count(u8, command, "capture-pane"));
                    try testing.expectEqual(3, std.mem.count(u8, command, " ; "));
                    try testing.expectEqual(3, std.mem.count(u8, command, "-t %0"));
                    try testing.expect(!std.mem.containsAtLeast(u8, command, 1, " -S "));
                }
            }).check,
        },
    });
}

test "immediate exit" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        .{
            .input = .{ .tmux = .{ .exit = "" } },
            .contains_tags = &.{.exit},
        },
        .{
            .input = .{ .tmux = .{ .exit = "" } },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(0, actions.len);
                }
            }).check,
        },
    });
}

test "direct viewer accepts only the server attach block" {
    var server_viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer server_viewer.deinit();
    var server_block = testClientBlock("");
    server_block.meta.flags = 0;
    try testing.expectEqual(
        0,
        server_viewer.next(.{ .tmux = .{ .block_end = server_block } }).len,
    );
    try testing.expectEqual(State.startup_session, server_viewer.state);

    var client_viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer client_viewer.deinit();
    const actions = client_viewer.next(.{ .tmux = .{
        .block_end = testClientBlock(""),
    } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .exit);
    try testing.expectEqual(State.defunct, client_viewer.state);
}

test "session changed resets state" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{
        .history_line_limit = 2_000,
    });
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "first",
            } } },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.5a") } },
        },
        // Receive window layout with two panes (same format as "initial flow" test)
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock(
                    \\$1 @0 1 %0 83 44 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] shell
                    ,
                ),
            } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, v.session_id);
                    try testing.expectEqualStrings("first", v.session_name);
                    try testing.expectEqual(1, v.windows.items.len);
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expectEqualStrings("3.5a", v.tmux_version);

                    for (actions) |action| switch (action) {
                        .windows => |windows| {
                            // The action must reference viewer-owned state,
                            // not the temporary list used while parsing.
                            try testing.expectEqual(v.windows.items.ptr, windows.ptr);
                            try testing.expectEqual(v.windows.items.len, windows.len);
                            try testing.expectEqual(@as(usize, 0), windows[0].id);
                            return;
                        },
                        else => {},
                    };
                    return error.TestExpectedWindowsAction;
                }
            }).check,
        },
        // tmux queues session-change notifications after all command response
        // blocks that preceded the switch. Drain the pane hydration group
        // before injecting the notification below.
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock(
                \\%0;83;20;0;0;off;0;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;19;8,16;VT10x;0;shell
                \\%1;83;23;0;0;off;0;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;22;8,16;VT10x;1;editor
                ,
            ) } },
        },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        // Now session changes - should reset everything but keep version
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 2,
                .name = "second",
            } } },
            .contains_tags = &.{ .windows, .command },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    // Session ID should be updated
                    try testing.expectEqual(2, v.session_id);
                    try testing.expectEqualStrings("second", v.session_name);
                    // Windows should be cleared (empty windows action sent)
                    var found_empty_windows = false;
                    for (actions) |action| {
                        if (action == .windows and action.windows.len == 0) {
                            found_empty_windows = true;
                        }
                    }
                    try testing.expect(found_empty_windows);
                    // Old windows should be cleared
                    try testing.expectEqual(0, v.windows.items.len);
                    // Old panes should be cleared
                    try testing.expectEqual(0, v.panes.count());
                    // Version should still be preserved
                    try testing.expectEqualStrings("3.5a", v.tmux_version);
                    try testing.expectEqual(2_000, v.options.history_line_limit.?);
                }
            }).check,
        },
        // Receive new window layout for new session (same layout, different session/window)
        // Uses same pane IDs 0,1 - they should be re-created since old panes were cleared
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock(
                    \\$2 @1 1 %0 83 44 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] shell
                    ,
                ),
            } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(2, v.session_id);
                    try testing.expectEqual(1, v.windows.items.len);
                    try testing.expectEqual(1, v.windows.items[0].id);
                    // Panes 0 and 1 should be created (fresh, since old ones were cleared)
                    try testing.expectEqual(2, v.panes.count());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .exit = "" } },
            .contains_tags = &.{.exit},
        },
    });
}

test "session changed with pending commands fails closed" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    _ = viewer.next(.handshake_ok);
    const startup = viewer.next(.{ .tmux = .{ .session_changed = .{
        .id = 1,
        .name = "first",
    } } });
    try testing.expectEqual(2, startup.len);
    try testing.expect(startup[0] == .command);
    try testing.expect(startup[1] == .command);
    try testing.expectEqual(2, viewer.sent_command_count);

    const actions = viewer.next(.{ .tmux = .{ .session_changed = .{
        .id = 2,
        .name = "second",
    } } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .exit);
    try testing.expectEqual(State.defunct, viewer.state);
}

test "initial session name allocation failure is atomic" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var viewer = try Viewer.init(testing.io, failing.allocator(), .{});
    var viewer_live = true;
    defer if (viewer_live) viewer.deinit();

    _ = viewer.next(.handshake_ok);
    failing.fail_index = failing.alloc_index;
    const actions = viewer.next(.{ .tmux = .{ .session_changed = .{
        .id = 42,
        .name = "not-retained",
    } } });

    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .exit);
    try testing.expectEqual(State.defunct, viewer.state);
    try testing.expectEqual(0, viewer.session_id);
    try testing.expectEqualStrings("", viewer.session_name);

    viewer.deinit();
    viewer_live = false;
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "initial flow" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{
        .history_line_limit = 2_000,
    });
    defer viewer.deinit();
    var pre_topology_prefix = [_]u8{0xE2};

    try testViewer(&viewer, &.{
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 42,
                .name = "main",
            } } },
            .contains_command = "display-message",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(42, v.session_id);
                    try testing.expectEqualStrings("main", v.session_name);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.5a") } },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqualStrings("3.5a", v.tmux_version);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .output = .{
                .pane_id = 1,
                .data = &pre_topology_prefix,
            } } },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(0, actions.len);
                    try testing.expectEqual(1, v.untracked_utf8.get(1).?.len);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock(
                    \\$0 @0 1 %0 83 44 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] 027b,83x44,0,0[83x20,0,0,0,83x23,0,21,1] shell
                    ,
                ),
            } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    var found_command = false;
                    for (actions) |action| switch (action) {
                        .windows => |windows| {
                            try testing.expectEqual(v.windows.items.ptr, windows.ptr);
                            try testing.expectEqual(v.windows.items.len, windows.len);
                        },
                        .command => found_command = true,
                        else => {},
                    };
                    try testing.expect(found_command);
                }
            }).check,
            .check_command = (struct {
                fn check(_: *Viewer, command: []const u8) anyerror!void {
                    try testing.expect(std.mem.startsWith(u8, command, "list-panes -s"));
                    try testing.expectEqual(8, std.mem.count(u8, command, "capture-pane"));
                    try testing.expectEqual(8, std.mem.count(u8, command, " ; "));
                    try testing.expectEqual(4, std.mem.count(u8, command, "-t %0"));
                    try testing.expectEqual(4, std.mem.count(u8, command, "-t %1"));
                    try testing.expectEqual(6, std.mem.count(u8, command, " -N"));
                    try testing.expectEqual(2, std.mem.count(u8, command, " -S -2000 "));
                }
            }).check,
        },
    });

    const pane_state =
        \\%0;83;20;0;0;off;8;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;1;0;19;8,16;VT10x;zsh;/Users/test/shell;one
        \\%1;83;23;0;0;off;0;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;22;8,16;VT10x;nvim;/Users/test/editor
    ;
    const first_responses = [_][]const u8{
        pane_state,
        "Hello, world!",
        "",
    };
    for (first_responses, 0..) |response, index| {
        const actions = viewer.next(.{ .tmux = .{ .block_end = testClientBlock(response) } });
        if (index == 0) {
            try testing.expectEqual(1, actions.len);
            try testing.expect(actions[0] == .windows);
            try testing.expectEqualStrings("zsh", viewer.panes.get(0).?.current_command);
            try testing.expectEqualStrings("/Users/test/shell;one", viewer.panes.get(0).?.current_path);
            try testing.expectEqualStrings("nvim", viewer.panes.get(1).?.current_command);
            try testing.expectEqualStrings("/Users/test/editor", viewer.panes.get(1).?.current_path);
        } else {
            try testing.expectEqual(0, actions.len);
        }
    }

    // This output predates the canonical visible snapshot, so it must not be
    // rendered independently and duplicated by that snapshot.
    var superseded_output = "superseded".*;
    try testing.expectEqual(0, viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = &superseded_output,
    } } }).len);

    const remaining_responses = [_][]const u8{
        "snapshot",
        "",
        "first visible row",
        "",
        "first visible row",
        "",
    };
    const expected_changes = [_]?usize{ null, 0, null, null, null, 1 };
    for (remaining_responses, expected_changes) |response, expected_change| {
        const actions = viewer.next(.{ .tmux = .{ .block_end = testClientBlock(response) } });
        if (expected_change) |id| {
            try testing.expectEqual(1, actions.len);
            try testing.expectEqual(id, actions[0].pane_changed.pane_id);
            try testing.expectEqual(Viewer.Pane.Phase.live, viewer.panes.get(id).?.phase);
        } else {
            try testing.expectEqual(0, actions.len);
        }
    }

    try testing.expect(viewer.command_queue.empty());
    try testing.expectEqual(0, viewer.sent_command_count);
    const pane = viewer.panes.get(0).?;
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    try testing.expectEqual(ScreenSet.Key.primary, pane.active_screen);
    const history = try pane.terminal_owner.terminal.screens.active.dumpStringAlloc(
        testing.allocator,
        .{ .history = .{} },
    );
    defer testing.allocator.free(history);
    try testing.expect(std.mem.containsAtLeast(u8, history, 1, "Hello, world!"));

    var new_output = "new\\134output".*;
    const changed = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 0,
        .data = &new_output,
    } } });
    try testing.expectEqual(1, changed.len);
    try testing.expectEqual(0, changed[0].pane_changed.pane_id);
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    const active = try pane.terminal_owner.terminal.screens.active.dumpStringAlloc(
        testing.allocator,
        .{ .active = .{} },
    );
    defer testing.allocator.free(active);
    try testing.expect(!std.mem.containsAtLeast(u8, active, 1, "superseded"));
    try testing.expect(std.mem.containsAtLeast(u8, active, 1, "new\\output"));

    const fresh_pane = viewer.panes.get(1).?;
    try testing.expect(
        fresh_pane.terminal_owner.terminal.screens.active.pages.getBottomRight(.history) == null,
    );
    const fresh_active = try fresh_pane.terminal_owner.terminal.screens.active.dumpStringAlloc(
        testing.allocator,
        .{ .active = .{} },
    );
    defer testing.allocator.free(fresh_active);
    try testing.expectEqualStrings("first visible row", fresh_active);

    var pre_topology_suffix = [_]u8{ 0x82, 0xAC };
    const fresh_changed = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 1,
        .data = &pre_topology_suffix,
    } } });
    try testing.expectEqual(1, fresh_changed.len);
    try testing.expectEqual(1, fresh_changed[0].pane_changed.pane_id);
    const fresh_after_suffix = try fresh_pane.terminal_owner.terminal.screens.active.dumpStringAlloc(
        testing.allocator,
        .{ .active = .{} },
    );
    defer testing.allocator.free(fresh_after_suffix);
    try testing.expect(std.mem.containsAtLeast(u8, fresh_after_suffix, 1, "€"));

    var ignored_output = "ignored\\134output".*;
    try testing.expectEqual(0, viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 999,
        .data = &ignored_output,
    } } }).len);
    try testing.expectEqualStrings("ignored\\134output", &ignored_output);
}

test "untracked UTF-8 allocation failure exits the viewer" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    failing.fail_index = failing.alloc_index;
    const original_alloc = viewer.alloc;
    defer viewer.alloc = original_alloc;
    viewer.alloc = failing.allocator();

    var prefix = [_]u8{0xE2};
    const actions = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 1,
        .data = &prefix,
    } } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .exit);
    try testing.expectEqual(State.defunct, viewer.state);
}

test "live output preserves UTF-8 split across notifications" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 5,
        .rows = 1,
    });
    pane.phase = .live;
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    var first = [_]u8{0xE2};
    var second = [_]u8{0x82};
    var third = [_]u8{0xAC};
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &first } } });
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &second } } });
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &third } } });

    const actual = try pane.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings("€", actual);
}

test "live output action does not allocate" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 5,
        .rows = 1,
    });
    pane.phase = .live;
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    failing.fail_index = failing.alloc_index;
    const original_alloc = viewer.alloc;
    viewer.alloc = failing.allocator();
    defer viewer.alloc = original_alloc;

    var bytes = "X".*;
    const actions = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 1,
        .data = &bytes,
    } } });
    try testing.expectEqual(1, actions.len);
    try testing.expectEqual(1, actions[0].pane_changed.pane_id);
    const actual = try pane.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings("X", actual);
}

test "live output preserves CSI split across notifications" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 5,
        .rows = 1,
    });
    pane.phase = .live;
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    var first = [_]u8{0x1B};
    var second = "[1".*;
    var third = "mX".*;
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &first } } });
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &second } } });
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &third } } });

    const cell = pane.terminal_owner.terminal.screens.active.pages.getCell(.{
        .screen = .{ .x = 0, .y = 0 },
    }).?.cell;
    try testing.expectEqual(@as(u21, 'X'), cell.codepoint());
    try testing.expect(cell.style_id != 0);
    try testing.expect(pane.terminal_owner.terminal.screens.active.cursor.style.flags.bold);
}

test "hydration seeds pending VT state before live output" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 5,
        .rows = 1,
    });
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    try testing.expect(try viewer.receivedPanePending(1, .{ .captured = "\\033[1" }));
    var suffix = "mX".*;
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 1,
        .data = &suffix,
    } } });

    const cell = pane.terminal_owner.terminal.screens.active.pages.getCell(.{
        .screen = .{ .x = 0, .y = 0 },
    }).?.cell;
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    try testing.expectEqual(@as(u21, 'X'), cell.codepoint());
    try testing.expect(cell.style_id != 0);
}

test "hydration carries split UTF-8 past an empty pending capture" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 5,
        .rows = 1,
    });
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    var prefix = [_]u8{0xE2};
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 1,
        .data = &prefix,
    } } });
    try testing.expect(try viewer.receivedPanePending(1, .{ .captured = "" }));

    var suffix = [_]u8{ 0x82, 0xAC };
    _ = viewer.next(.{ .tmux = .{ .output = .{
        .pane_id = 1,
        .data = &suffix,
    } } });

    const actual = try pane.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings("€", actual);
}

test "hydration command errors do not become terminal content" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 2,
    });
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    try viewer.queueCommands(&.{.{ .pane_history = .{
        .id = 1,
        .line_limit = null,
    } }});
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var queued_actions: std.ArrayList(Viewer.Action) = .empty;
    try viewer.appendQueuedCommandActionsWithAllocator(
        &queued_actions,
        arena.allocator(),
    );

    const actions = viewer.next(.{ .tmux = .{ .block_err = testClientBlock("no such pane") } });
    try testing.expectEqual(1, actions.len);
    try testing.expectEqual(1, actions[0].command.members.len);
    try testing.expectEqualStrings("list-panes -s -F '#{pane_id}'", actions[0].command.members[0]);
    try testing.expectEqual(Viewer.Pane.Phase.initial_hydrating, pane.phase);
    try testing.expectEqual(1, pane.hydration_refusals);
    try testing.expect(pane.awaiting_recheck);
    const actual = try pane.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings("", actual);
}

test "direct viewer history reply too large asks for half the rows tmux has" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{
        .history_line_limit = 2_000,
    });
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 2,
    });
    pane.history_size = 7;
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    try viewer.queueCommands(&.{.{ .pane_history = .{
        .id = 1,
        .line_limit = 2_000,
    } }});
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var queued_actions: std.ArrayList(Viewer.Action) = .empty;
    try viewer.appendQueuedCommandActionsWithAllocator(
        &queued_actions,
        arena.allocator(),
    );

    const actions = viewer.next(.{ .tmux = .{ .block_overflow = .{
        .meta = testClientBlock("").meta,
        .is_error = false,
        .head = "\\033[38;2;0;0;0",
    } } });
    try testing.expectEqual(0, actions.len);
    try testing.expectEqual(State.command_queue, viewer.state);
    try testing.expectEqual(3, pane.history_line_limit.?);
    try testing.expect(pane.stale);

    var storage: [Viewer.hydration_command_capacity]Command = undefined;
    const commands = viewer.paneHydrationCommands(1, pane, &storage);
    try testing.expectEqual(3, commands[0].pane_history.line_limit.?);
}

test "direct viewer server block does not consume a command" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    _ = viewer.next(.handshake_ok);
    _ = viewer.next(.{ .tmux = .{ .session_changed = .{
        .id = 1,
        .name = "main",
    } } });
    try testing.expectEqual(2, viewer.sent_command_count);

    var server_block = testClientBlock("server");
    server_block.meta.flags = 0;
    try testing.expectEqual(
        0,
        viewer.next(.{ .tmux = .{ .block_end = server_block } }).len,
    );
    try testing.expectEqual(2, viewer.sent_command_count);
}

test "direct viewer group error preserves later group" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    try viewer.command_queue.ensureUnusedCapacity(testing.allocator, 3);
    for ([_]bool{ false, true, true }, 0..) |group_end, i| {
        const text = try testing.allocator.dupe(
            u8,
            if (i == 2) "later" else "group",
        );
        viewer.command_queue.appendAssumeCapacity(.{
            .command = .{ .user = text },
            .group_end = group_end,
        });
    }
    viewer.sent_command_count = 3;

    try testing.expectEqual(
        0,
        viewer.next(.{ .tmux = .{
            .block_err = testClientBlock("failed"),
        } }).len,
    );
    try testing.expectEqual(State.command_queue, viewer.state);
    try testing.expectEqual(1, viewer.command_queue.len());
    try testing.expectEqual(1, viewer.sent_command_count);

    try testing.expectEqual(
        0,
        viewer.next(.{ .tmux = .{
            .block_end = testClientBlock("ok"),
        } }).len,
    );
    try testing.expect(viewer.command_queue.empty());
    try testing.expectEqual(0, viewer.sent_command_count);
}

test "zoomed geometry follows visible layout" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    const full_layout = "607b,83x44,0,0[83x22,0,0,0,83x21,0,23,1]";
    try testViewer(&viewer, &.{
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "zoomed",
            } } },
            .contains_command = "display-message",
        },
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.1") } },
        },
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock("$1 @0 1 %0 83 44 " ++ full_layout ++ " b7dd,83x44,0,0,0 shell"),
            } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.windows.items[0].is_zoomed);
                    try testing.expectEqual(83, v.panes.get(0).?.terminal_owner.terminal.cols);
                    try testing.expectEqual(44, v.panes.get(0).?.terminal_owner.terminal.rows);
                    try testing.expectEqual(83, v.panes.get(1).?.terminal_owner.terminal.cols);
                    try testing.expectEqual(21, v.panes.get(1).?.terminal_owner.terminal.rows);
                }
            }).check,
        },
    });

    for (0..9) |index| {
        const actions = viewer.next(.{ .tmux = .{ .block_end = testClientBlock("") } });
        const expected_change: ?usize = switch (index) {
            4 => 0,
            8 => 1,
            else => null,
        };
        if (expected_change) |id| {
            try testing.expectEqual(1, actions.len);
            try testing.expectEqual(id, actions[0].pane_changed.pane_id);
        } else {
            try testing.expectEqual(0, actions.len);
        }
    }

    const pane_0 = viewer.panes.get(0).?;
    const pane_1 = viewer.panes.get(1).?;
    const terminal_0 = &pane_0.terminal_owner.terminal;
    const terminal_1 = &pane_1.terminal_owner.terminal;
    try testing.expectEqual(Viewer.Pane.Phase.live, pane_0.phase);
    try testing.expectEqual(Viewer.Pane.Phase.live, pane_1.phase);

    const actions = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 0,
        .layout = full_layout,
        .visible_layout = "b7de,83x44,0,0,1",
        .raw_flags = "*",
    } } });

    // Zoom moved to pane 1 without a client resize from this Viewer, so both
    // shown panes take the new geometry and are recaptured. tmux 3.1 can't
    // pause a pane, so each recapture is the snapshot group itself.
    try testing.expectEqual(3, actions.len);
    try testing.expect(actions[0] == .windows);
    try testing.expect(actions[1] == .command);
    try testing.expect(actions[2] == .command);
    try testing.expect(viewer.windows.items[0].is_zoomed);
    try testing.expectEqual(1, viewer.windows.items[0].active_pane_id);
    try testing.expectEqual(83, viewer.windows.items[0].width);
    try testing.expectEqual(44, viewer.windows.items[0].height);
    try testing.expectEqual(83, viewer.panes.get(0).?.terminal_owner.terminal.cols);
    try testing.expectEqual(22, viewer.panes.get(0).?.terminal_owner.terminal.rows);
    try testing.expectEqual(83, viewer.panes.get(1).?.terminal_owner.terminal.cols);
    try testing.expectEqual(44, viewer.panes.get(1).?.terminal_owner.terminal.rows);
    try testing.expectEqual(pane_0, viewer.panes.get(0).?);
    try testing.expectEqual(pane_1, viewer.panes.get(1).?);
    try testing.expectEqual(terminal_0, &viewer.panes.get(0).?.terminal_owner.terminal);
    try testing.expectEqual(terminal_1, &viewer.panes.get(1).?.terminal_owner.terminal);
    try testing.expectEqual(Viewer.Pane.Phase.refreshing, pane_0.phase);
    try testing.expectEqual(Viewer.Pane.Phase.refreshing, pane_1.phase);

    const successor_actions = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 0,
        .layout = "9c1f,83x44,0,0{41x44,0,0,1,41x44,42,0,2}",
        .visible_layout = "b7de,83x44,0,0,1",
        .raw_flags = "*",
    } } });
    try testing.expect(successor_actions.len > 0);
    try testing.expect(successor_actions[0] == .windows);
    try testing.expect(!viewer.panes.contains(0));
    try testing.expect(viewer.panes.contains(1));
    try testing.expect(viewer.panes.contains(2));
    try testing.expectEqual(1, viewer.windows.items[0].active_pane_id);

    const duplicate_active = viewer.next(.{ .tmux = .{ .window_pane_changed = .{
        .window_id = 0,
        .pane_id = 1,
    } } });
    try testing.expectEqual(0, duplicate_active.len);
}

test "layout change" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    var undiscovered_prefix = [_]u8{0xE2};

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.5a") } },
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock(
                    \\$0 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell
                    ,
                ),
            } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, v.windows.items.len);
                    try testing.expectEqual(1, v.panes.count());
                    try testing.expect(v.panes.contains(0));
                }
            }).check,
        },
        // Complete all capture-pane commands for pane 0 (primary and alternate)
        // plus pane_state
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        // A partial layout notification cannot prove that output for an
        // undiscovered pane is stale; only a full list-windows cut can.
        .{
            .input = .{ .tmux = .{ .output = .{
                .pane_id = 99,
                .data = &undiscovered_prefix,
            } } },
        },
        // Now send a layout_change that splits into two panes
        .{
            .input = .{ .tmux = .{ .layout_change = .{
                .window_id = 0,
                .layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .visible_layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .raw_flags = "*",
            } } },
            .contains_tags = &.{.windows},
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Should still have 1 window
                    try testing.expectEqual(1, v.windows.items.len);
                    // Should now have 2 panes (0 and 2)
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expect(v.panes.contains(0));
                    try testing.expect(v.panes.contains(2));
                    // Commands should be queued for the new pane (4
                    // capture-pane + 1 pane_state), and pane 0, which the
                    // split resized, is recaptured starting with a pause.
                    try testing.expectEqual(6, v.command_queue.len());
                    try testing.expectEqual(
                        Viewer.Pane.Phase.refresh_pausing,
                        v.panes.get(0).?.phase,
                    );
                    try testing.expectEqual(1, v.untracked_utf8.get(99).?.len);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .exit = "" } },
            .contains_tags = &.{.exit},
        },
    });
}

test "layout_change emits a new group while another group is pending" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.5a") } },
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock(
                    \\$0 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell
                    ,
                ),
            } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        // Do NOT complete capture-pane commands. A new pane still produces an
        // independent hydration group immediately.
        .{
            .input = .{ .tmux = .{ .layout_change = .{
                .window_id = 0,
                .layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .visible_layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .raw_flags = "*",
            } } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expectEqual(2, actions.len);
                    try testing.expectEqual(v.command_queue.len(), v.sent_command_count);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .exit = "" } },
            .contains_tags = &.{.exit},
        },
    });
}

test "layout_change returns command when queue was empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.5a") } },
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock(
                    \\$0 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell
                    ,
                ),
            } },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete all capture-pane commands for pane 0
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("") } },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Now send a layout_change that splits into two panes.
        // This should return a command action since we're queuing commands
        // for the new pane and the queue was empty.
        .{
            .input = .{ .tmux = .{ .layout_change = .{
                .window_id = 0,
                .layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .visible_layout = "e07b,83x44,0,0[83x22,0,0,0,83x21,0,23,2]",
                .raw_flags = "*",
            } } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(2, v.panes.count());
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .exit = "" } },
            .contains_tags = &.{.exit},
        },
    });
}

fn seedWindowCloseTestViewer(viewer: *Viewer) !void {
    viewer.state = .command_queue;
    viewer.session_id = 42;
    const initial_topology =
        \\$42 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 zero
        \\$42 @1 0 %1 83 44 b7de,83x44,0,0,1 b7de,83x44,0,0,1 one
    ;
    {
        var arena = viewer.action_arena.promote(viewer.alloc);
        defer viewer.action_arena = arena.state;
        var actions: std.ArrayList(Viewer.Action) = .empty;
        try viewer.receivedListWindows(
            arena.allocator(),
            &actions,
            initial_topology,
        );
    }
    viewer.command_queue.clear();
    viewer.sent_command_count = 0;
}

test "window rename replaces the owned name and publishes topology" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try seedWindowCloseTestViewer(&viewer);

    var actions = viewer.next(.{ .tmux = .{ .window_renamed = .{
        .id = 0,
        .name = "editor window",
    } } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .windows);
    try testing.expectEqualStrings("editor window", viewer.windows.items[0].name);

    actions = viewer.next(.{ .tmux = .{ .window_renamed = .{
        .id = 0,
        .name = "editor window",
    } } });
    try testing.expectEqual(0, actions.len);

    actions = viewer.next(.{ .tmux = .{ .window_renamed = .{
        .id = 0,
        .name = "",
    } } });
    try testing.expectEqual(1, actions.len);
    try testing.expectEqualStrings("", viewer.windows.items[0].name);

    actions = viewer.next(.{ .tmux = .{ .window_renamed = .{
        .id = 99,
        .name = "unknown",
    } } });
    try testing.expectEqual(0, actions.len);
}

test "list-windows reconstructs multiline names without another command" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try seedWindowCloseTestViewer(&viewer);

    try viewer.queueCommands(&.{.list_windows});
    {
        var arena = viewer.action_arena.promote(viewer.alloc);
        defer viewer.action_arena = arena.state;
        var queued_actions: std.ArrayList(Viewer.Action) = .empty;
        try viewer.appendQueuedCommandActionsWithAllocator(
            &queued_actions,
            arena.allocator(),
        );
    }

    const rich =
        "$42 @0 1 %0 83 44 b7dd,83x44,0,0,0 " ++
        "b7dd,83x44,0,0,0 editor\nworkspace\n\n" ++
        "$42 @1 0 %1 83 44 b7de,83x44,0,0,1 " ++
        "b7de,83x44,0,0,1 logs";
    const actions = viewer.next(.{ .command_complete = .{ .success = rich } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .windows);
    try testing.expectEqual(2, viewer.windows.items.len);
    try testing.expectEqualStrings(
        "editor\nworkspace\n",
        viewer.windows.items[0].name,
    );
    try testing.expectEqualStrings("logs", viewer.windows.items[1].name);
}

test "invalid list-windows response fails without publishing topology" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try seedWindowCloseTestViewer(&viewer);

    try viewer.queueCommands(&.{.list_windows});
    {
        var arena = viewer.action_arena.promote(viewer.alloc);
        defer viewer.action_arena = arena.state;
        var queued_actions: std.ArrayList(Viewer.Action) = .empty;
        try viewer.appendQueuedCommandActionsWithAllocator(
            &queued_actions,
            arena.allocator(),
        );
    }

    const actions = viewer.next(.{
        .command_complete = .{ .success = "garbage" },
    });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .exit);
    try testing.expectEqual(State.defunct, viewer.state);
    try testing.expectEqual(2, viewer.windows.items.len);
    try testing.expectEqualStrings("zero", viewer.windows.items[0].name);
    try testing.expectEqualStrings("one", viewer.windows.items[1].name);
}

test "window_close from another session does not change current topology" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try seedWindowCloseTestViewer(&viewer);

    const actions = viewer.next(.{ .tmux = .{ .window_close = .{ .id = 1 } } });
    try testing.expectEqual(0, actions.len);
    try testing.expectEqual(2, viewer.windows.items.len);
    try testing.expectEqual(2, viewer.panes.count());
    try testing.expectEqual(0, viewer.command_queue.len());
    try testing.expectEqual(0, viewer.sent_command_count);
}

test "unlinked_window_close removes once without commands" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try seedWindowCloseTestViewer(&viewer);

    var actions = viewer.next(.{ .tmux = .{ .unlinked_window_close = .{ .id = 1 } } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .windows);
    try testing.expectEqual(1, viewer.windows.items.len);
    try testing.expectEqual(0, viewer.windows.items[0].id);
    try testing.expectEqual(1, viewer.panes.count());
    try testing.expect(viewer.panes.contains(0));
    try testing.expect(!viewer.panes.contains(1));
    try testing.expectEqual(0, viewer.command_queue.len());
    try testing.expectEqual(0, viewer.sent_command_count);

    actions = viewer.next(.{ .tmux = .{ .unlinked_window_close = .{ .id = 1 } } });
    try testing.expectEqual(0, actions.len);
    try testing.expectEqual(1, viewer.windows.items.len);
    try testing.expectEqual(1, viewer.panes.count());
    try testing.expectEqual(0, viewer.command_queue.len());
}

test "session active-window change precedes unlinked_window_close" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try seedWindowCloseTestViewer(&viewer);

    var actions = viewer.next(.{ .tmux = .{ .session_window_changed = .{
        .session_id = 42,
        .window_id = 1,
    } } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .windows);
    try testing.expect(!viewer.windows.items[0].is_active);
    try testing.expect(viewer.windows.items[1].is_active);

    actions = viewer.next(.{ .tmux = .{ .unlinked_window_close = .{ .id = 0 } } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .windows);
    try testing.expectEqual(1, viewer.windows.items.len);
    try testing.expectEqual(1, viewer.windows.items[0].id);
    try testing.expect(viewer.windows.items[0].is_active);
    try testing.expectEqual(1, viewer.panes.count());
    try testing.expect(viewer.panes.contains(1));
    try testing.expectEqual(0, viewer.command_queue.len());
}

test "unlinked_window_close preserves an in-flight command group" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try seedWindowCloseTestViewer(&viewer);

    try viewer.queueCommands(&.{.list_windows});
    {
        var actions: std.ArrayList(Viewer.Action) = .empty;
        try viewer.appendQueuedCommandActions(&actions);
    }
    try testing.expectEqual(1, viewer.command_queue.len());
    try testing.expectEqual(1, viewer.sent_command_count);

    const actions = viewer.next(.{ .tmux = .{ .unlinked_window_close = .{ .id = 1 } } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0] == .windows);
    for (actions) |action| try testing.expect(action != .command);
    try testing.expectEqual(1, viewer.command_queue.len());
    try testing.expectEqual(1, viewer.sent_command_count);
}

test "window_add queues list_windows when queue empty" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.5a") } },
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock(
                    \\$0 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell
                    ,
                ),
            } },
            .contains_tags = &.{ .windows, .command },
        },
        // Complete all capture-pane commands for pane 0
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        // Queue should now be empty
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("") } },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    try testing.expect(v.command_queue.empty());
                }
            }).check,
        },
        // Now send window_add - should trigger list-windows command
        .{
            .input = .{ .tmux = .{ .window_add = .{ .id = 1 } } },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Command queue should have list_windows
                    try testing.expect(!v.command_queue.empty());
                    try testing.expectEqual(1, v.command_queue.len());
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .exit = "" } },
            .contains_tags = &.{.exit},
        },
    });
}

test "window_add emits list_windows while another group is pending" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    try testViewer(&viewer, &.{
        // Initial startup
        .{ .input = .handshake_ok },
        .{
            .input = .{ .tmux = .{ .session_changed = .{
                .id = 1,
                .name = "test",
            } } },
            .contains_command = "display-message",
        },
        // Receive version response, which triggers list-windows
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("3.5a") } },
        },
        // Receive initial window layout with one pane
        .{
            .input = .{ .tmux = .{
                .block_end = testClientBlock(
                    \\$0 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 shell
                    ,
                ),
            } },
            .contains_tags = &.{ .windows, .command },
            .check = (struct {
                fn check(v: *Viewer, _: []const Viewer.Action) anyerror!void {
                    // Queue should have capture-pane commands
                    try testing.expect(!v.command_queue.empty());
                }
            }).check,
        },
        // Do NOT complete capture-pane commands. The independent window
        // refresh is still emitted immediately.
        .{
            .input = .{ .tmux = .{ .window_add = .{ .id = 1 } } },
            .contains_command = "list-windows",
            .check = (struct {
                fn check(v: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, actions.len);
                    try testing.expectEqual(v.command_queue.len(), v.sent_command_count);
                }
            }).check,
        },
        // Finish hydration. The already-emitted window refresh is not emitted
        // a second time.
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{ .input = .{ .tmux = .{ .block_end = testClientBlock("") } } },
        .{
            .input = .{ .tmux = .{ .block_end = testClientBlock("") } },
            .check = (struct {
                fn check(_: *Viewer, actions: []const Viewer.Action) anyerror!void {
                    try testing.expectEqual(1, actions.len);
                    try testing.expectEqual(0, actions[0].pane_changed.pane_id);
                }
            }).check,
        },
        .{
            .input = .{ .tmux = .{ .exit = "" } },
            .contains_tags = &.{.exit},
        },
    });
}

test "alternate pane hydration restores canonical screens" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 20,
        .rows = 4,
    });
    viewer.panes.put(testing.allocator, 7, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    _ = try viewer.receivedPaneState(
        null,
        "%7;20;4;0;0;off;5;2;1;bar;;1;1;1;3;1;0;1;0;0;1;0;0;0;0;0;1;1;3;8,16;VT10x;nvim;/work/editor",
    );
    try testing.expectEqual(5, pane.cursor.?.x);
    try testing.expectEqual(2, pane.cursor.?.y);
    try viewer.receivedPaneHistory(7, "older");
    try viewer.receivedPaneSavedVisible(7, "primary");
    try viewer.receivedPaneVisible(7, "alternate\nsecond");
    try testing.expectEqual(5, pane.cursor.?.x);
    try testing.expectEqual(2, pane.cursor.?.y);
    try testing.expect(try viewer.receivedPanePending(7, .{ .captured = "" }));

    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    try testing.expectEqual(ScreenSet.Key.alternate, pane.active_screen);
    try testing.expectEqual(pane.terminal_owner.terminal.screens.get(.alternate).?, pane.terminal_owner.terminal.screens.active);
    try testing.expectEqual(5, pane.terminal_owner.terminal.screens.active.cursor.x);
    try testing.expectEqual(2, pane.terminal_owner.terminal.screens.active.cursor.y);
    try testing.expectEqual(3, pane.terminal_owner.terminal.screens.get(.primary).?.cursor.x);
    try testing.expectEqual(1, pane.terminal_owner.terminal.screens.get(.primary).?.cursor.y);
    try testing.expect(pane.terminal_owner.terminal.modes.get(.origin));

    const primary = try pane.terminal_owner.terminal.screens.get(.primary).?.dumpStringAlloc(
        testing.allocator,
        .{ .active = .{} },
    );
    defer testing.allocator.free(primary);
    try testing.expectEqualStrings("primary", primary);

    const alternate = try pane.terminal_owner.terminal.screens.get(.alternate).?.dumpStringAlloc(
        testing.allocator,
        .{ .active = .{} },
    );
    defer testing.allocator.free(alternate);
    try testing.expectEqualStrings("alternate\nsecond", alternate);

    // A program that leaves by mode 1049 has its cursor put back where tmux
    // saved it on the normal screen.
    pane.stream.nextSlice("\x1b[?1049l");
    try testing.expectEqual(ScreenSet.Key.primary, pane.terminal_owner.terminal.screens.active_key);
    try testing.expectEqual(3, pane.terminal_owner.terminal.screens.active.cursor.x);
    try testing.expectEqual(1, pane.terminal_owner.terminal.screens.active.cursor.y);
}

test "visible snapshot preserves styled trailing cells" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 5,
        .rows = 1,
    });
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    try viewer.receivedPaneVisible(1, "\x1b[41mABC  ");
    try testing.expect(try viewer.receivedPanePending(1, .{ .captured = "" }));

    const screen = pane.terminal_owner.terminal.screens.active;
    const first = screen.pages.getCell(.{ .screen = .{ .x = 0, .y = 0 } }).?.cell;
    const last = screen.pages.getCell(.{ .screen = .{ .x = 4, .y = 0 } }).?.cell;
    try testing.expect(first.style_id != 0);
    try testing.expectEqual(first.style_id, last.style_id);
}

test "history capture style does not seed visible snapshot blanks" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 5,
        .rows = 2,
    });
    pane.has_history = true;
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    try viewer.receivedPaneHistory(1, "\x1b[48;2;30;30;30mH");
    try viewer.receivedPaneVisible(1, "A");

    const screen = pane.terminal_owner.terminal.screens.active;
    const written = screen.pages.getCell(.{ .active = .{ .x = 0, .y = 0 } }).?.cell;
    const trailing = screen.pages.getCell(.{ .active = .{ .x = 1, .y = 0 } }).?.cell;
    const blank = screen.pages.getCell(.{ .active = .{ .x = 0, .y = 1 } }).?.cell;
    try testing.expectEqual(@as(u21, 'A'), written.codepoint());
    try testing.expect(trailing.isZero());
    try testing.expect(blank.isZero());
}

test "pane refresh is atomic when transport submission fails" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 2,
    });
    pane.phase = .live;
    viewer.panes.put(testing.allocator, 1, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };

    const Reject = struct {
        pane: *Viewer.Pane,

        pub fn submitPaneRefresh(
            self: @This(),
            members: []const []const u8,
        ) !void {
            try testing.expectEqual(Viewer.Pane.Phase.refreshing, self.pane.phase);
            try testing.expectEqual(5, members.len);
            return error.OutOfMemory;
        }
    };

    try testing.expectError(
        error.OutOfMemory,
        viewer.refreshPane(1, Reject{ .pane = pane }),
    );
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    try testing.expect(viewer.command_queue.empty());
    try testing.expectEqual(0, viewer.sent_command_count);
}

test "targeted pane refresh preserves protocol state and isolates concurrent groups" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;

    const pane_1 = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 10,
        .rows = 2,
    });
    pane_1.phase = .live;
    viewer.panes.put(testing.allocator, 1, pane_1) catch |err| {
        pane_1.deinit(testing.allocator);
        return err;
    };
    const pane_2 = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 11,
        .rows = 2,
    });
    pane_2.phase = .live;
    viewer.panes.put(testing.allocator, 2, pane_2) catch |err| {
        pane_2.deinit(testing.allocator);
        return err;
    };

    const expected_background: RGB = .{ .r = 10, .g = 11, .b = 12 };
    const expected_palette: RGB = .{ .r = 13, .g = 14, .b = 15 };
    {
        const t = &pane_1.terminal_owner.terminal;
        try t.printString("stale-one");
        try t.setTitle("pane title");
        try t.setPwd("file:///work");
        t.colors.background.set(expected_background);
        t.colors.palette.set(3, expected_palette);
        pane_1.stream.nextSlice("\x1b[31");
        t.screens.active.kitty_keyboard.push(.{
            .disambiguate = true,
            .report_events = false,
            .report_alternates = true,
            .report_all = true,
            .report_associated = true,
        });
    }
    try pane_2.terminal_owner.terminal.printString("stale-two");
    const expected_keyboard = pane_1.terminal_owner.terminal
        .screens.active.kitty_keyboard.current().int();

    const Accept = struct {
        expected_id: usize,

        pub fn submitPaneRefresh(
            self: @This(),
            members: []const []const u8,
        ) !void {
            try testing.expectEqual(5, members.len);
            var target: [32]u8 = undefined;
            const prefix = try std.fmt.bufPrint(
                &target,
                "display-message -p -t %{d} -F ",
                .{self.expected_id},
            );
            try testing.expect(std.mem.startsWith(u8, members[0], prefix));
            try testing.expect(std.mem.containsAtLeast(
                u8,
                members[0],
                1,
                "#{pane_width};#{pane_height}",
            ));
            try testing.expect(std.mem.startsWith(u8, members[1], "capture-pane -p -e -N -q -S -"));
            try testing.expect(std.mem.startsWith(u8, members[2], "capture-pane -p -e -N -a"));
            try testing.expect(std.mem.startsWith(u8, members[3], "capture-pane -p -e -N -q"));
            try testing.expect(std.mem.startsWith(u8, members[4], "capture-pane -p -P -C"));
        }
    };

    try viewer.refreshPane(1, Accept{ .expected_id = 1 });
    try viewer.refreshPane(2, Accept{ .expected_id = 2 });
    try testing.expectEqual(Viewer.Pane.Phase.refreshing, pane_1.phase);
    try testing.expectEqual(Viewer.Pane.Phase.refreshing, pane_2.phase);

    // A later global state query for newly discovered panes must not mutate
    // either already-refreshing terminal.
    _ = try viewer.receivedPaneState(
        null,
        "%1;5;1;0;0;off;0;0;1;block;;0;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;0;;VT10x;0;one",
    );
    try testing.expectEqual(10, pane_1.terminal_owner.terminal.cols);
    try testing.expectEqual(11, pane_2.terminal_owner.terminal.cols);

    _ = try viewer.receivedPaneState(
        1,
        "%1;12;3;0;0;off;0;0;1;block;;0;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;2;8;VT10x;0;one",
    );

    // The shown terminal changes only once the whole snapshot is in.
    try testing.expectEqual(10, pane_1.terminal_owner.terminal.cols);
    const kept_contents = try pane_1.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(kept_contents);
    try testing.expectEqualStrings("stale-one", kept_contents);

    try testing.expect(try viewer.receivedPanePending(1, .{ .captured = "" }));
    try testing.expectEqual(12, pane_1.terminal_owner.terminal.cols);
    try testing.expectEqual(3, pane_1.terminal_owner.terminal.rows);
    try testing.expectEqual(11, pane_2.terminal_owner.terminal.cols);
    const refreshed_contents = try pane_1.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(refreshed_contents);
    try testing.expectEqualStrings("", refreshed_contents);
    try testing.expectEqualStrings("pane title", pane_1.terminal_owner.terminal.getTitle().?);
    try testing.expectEqualStrings("file:///work", pane_1.terminal_owner.terminal.getPwd().?);
    try testing.expectEqual(expected_background, pane_1.terminal_owner.terminal.colors.background.get().?);
    try testing.expectEqual(expected_palette, pane_1.terminal_owner.terminal.colors.palette.current[3]);
    try testing.expectEqual(
        expected_keyboard,
        pane_1.terminal_owner.terminal.screens.active.kitty_keyboard.current().int(),
    );
    try testing.expect(pane_1.terminal_owner.terminal.tabstops.get(8));
    try testing.expect(!pane_1.terminal_owner.terminal.tabstops.get(7));
    pane_1.stream.nextSlice("mX");
    const parser_reset_contents = try pane_1.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(parser_reset_contents);
    try testing.expectEqualStrings("mX", parser_reset_contents);

    _ = try viewer.receivedPaneState(
        2,
        "%2;14;4;0;0;off;0;0;1;block;;0;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;3;8;VT10x;1;two",
    );
    try testing.expect(try viewer.receivedPanePending(2, .{ .captured = "" }));
    try testing.expectEqual(14, pane_2.terminal_owner.terminal.cols);
    try testing.expectEqual(4, pane_2.terminal_owner.terminal.rows);
}

fn testResizeWindow(id: usize, layout_str: []const u8, active: bool) !Viewer.Window {
    var arena = ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const layout = try Layout.parseWithChecksum(arena.allocator(), layout_str);
    return .{
        .id = id,
        .name = "",
        .width = layout.width,
        .height = layout.height,
        .is_zoomed = false,
        .is_active = active,
        .active_pane_id = 0,
        .layout_arena = arena.state,
        .layout = layout,
        .visible_layout = layout,
    };
}

fn testResizePane(
    viewer: *Viewer,
    id: usize,
    rows: size.CellCountInt,
    bytes: []const u8,
) !*Viewer.Pane {
    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = 20,
        .rows = rows,
        .max_scrollback_bytes = 1_000_000,
    });
    pane.phase = .live;
    pane.layout_cols = 20;
    pane.layout_rows = rows;
    viewer.panes.put(testing.allocator, id, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };
    pane.stream.nextSlice(bytes);
    return pane;
}

const TestAcceptResize = struct {
    pub fn submitClientResize(_: @This(), members: []const []const u8) !void {
        try testing.expectEqual(3, members.len);
        try testing.expect(std.mem.startsWith(u8, members[0], "list-panes -s -F '#{pane_id};"));
        try testing.expect(std.mem.startsWith(u8, members[1], "refresh-client -C "));
        try testing.expectEqualStrings(members[0], members[2]);
    }
};

fn testComplete(viewer: *Viewer, body: []const u8) []const Viewer.Action {
    return viewer.next(.{ .command_complete = .{ .success = body } });
}

fn testOutput(viewer: *Viewer, pane_id: usize, comptime data: []const u8) void {
    var buffer: [data.len]u8 = data[0..data.len].*;
    _ = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = pane_id, .data = &buffer } } });
}

fn testCommandWith(actions: []const Viewer.Action, member: []const u8) ?Viewer.CommandGroup {
    for (actions) |action| switch (action) {
        .command => |group| for (group.members) |m| {
            if (std.mem.eql(u8, m, member)) return group;
        },
        else => {},
    };
    return null;
}

test "client resize applies tmux's row rules in place" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));
    const pane = try testResizePane(
        &viewer,
        1,
        10,
        "L0\r\nL1\r\nL2\r\nL3\r\nL4\x1b[7;1HF6\r\nF7\r\nF8\r\nF9\x1b[6;1H",
    );

    try viewer.setClientSize(.{ .columns = 20, .rows = 6 }, TestAcceptResize{});

    // A size asked for while the resize is in flight waits for its reply.
    try viewer.setClientSize(.{ .columns = 20, .rows = 10 }, TestAcceptResize{});
    try testing.expectEqual(Viewer.ClientSize{ .columns = 20, .rows = 10 }, viewer.resize_pending.?);

    _ = testComplete(&viewer, "%1;20;10;0;0;0;5;0;0;9ede,20x10,0,0,1;9ede,20x10,0,0,1");
    _ = testComplete(&viewer, "");
    const actions = testComplete(&viewer, "%1;20;6;0;0;0;5;0;0;f15e,20x6,0,0,1;f15e,20x6,0,0,1");

    // tmux deleted the four rows below the cursor and moved nothing into
    // history; the mirror matches.
    const t = &pane.terminal_owner.terminal;
    try testing.expectEqual(6, t.rows);
    try testing.expectEqual(0, resize.localHistory(t));
    const contents = try t.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("L0\nL1\nL2\nL3\nL4", contents);
    try testing.expect(!pane.stale);
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);

    // The pending size goes out with the reply's actions.
    try testing.expect(testCommandWith(actions, "refresh-client -C 20x10") != null);
    try testing.expect(viewer.resize_inflight != null);
    try testing.expect(viewer.resize_pending == null);
}

test "pane changes report the render holds a pane's output begins" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    const pane = try addTestPane(&viewer);
    pane.phase = .live;

    const steps = [_]struct { data: []const u8, held: bool, generation: u64 }{
        // The output leaves a hold on.
        .{ .data = "\\033[?2026hA", .held = true, .generation = 1 },
        // Setting the mode during a hold begins no new hold.
        .{ .data = "\\033[?2026hB", .held = true, .generation = 1 },
        .{ .data = "C\\033[?2026l", .held = false, .generation = 1 },
        // A whole frame within one output.
        .{ .data = "\\033[?2026hD\\033[?2026l", .held = false, .generation = 2 },
        // A frame ends and the next begins within one output: a new hold,
        // and the renderer never sees the pane released.
        .{ .data = "\\033[?2026hE\\033[?2026l\\033[?2026hF", .held = true, .generation = 4 },
    };
    for (steps) |step| {
        var buffer: [64]u8 = undefined;
        @memcpy(buffer[0..step.data.len], step.data);
        const actions = viewer.next(.{ .tmux = .{ .output = .{
            .pane_id = 1,
            .data = buffer[0..step.data.len],
        } } });
        try testing.expectEqual(1, actions.len);
        try testing.expectEqual(Viewer.PaneChange{
            .pane_id = 1,
            .render_hold = step.held,
            .render_hold_generation = step.generation,
        }, actions[0].pane_changed);
    }
}

test "ending a pane's render hold resets synchronized output" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    const pane = try addTestPane(&viewer);
    pane.phase = .live;
    testOutput(&viewer, 1, "\\033[?2026hA");
    try testing.expect(pane.terminal_owner.terminal.modes.get(.synchronized_output));

    pane.endRenderHold();
    try testing.expect(!pane.terminal_owner.terminal.modes.get(.synchronized_output));
    var more = "B".*;
    const actions = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &more } } });
    try testing.expectEqual(1, actions.len);
    try testing.expectEqual(Viewer.PaneChange{
        .pane_id = 1,
        .render_hold = false,
        .render_hold_generation = 1,
    }, actions[0].pane_changed);
}

test "a resize applied in place reports the render hold it ended" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));
    const pane = try testResizePane(
        &viewer,
        1,
        10,
        "L0\r\nL1\r\nL2\r\nL3\r\nL4\x1b[7;1HF6\r\nF7\r\nF8\r\nF9\x1b[6;1H\x1b[?2026h",
    );
    try testing.expect(pane.terminal_owner.terminal.modes.get(.synchronized_output));

    try viewer.setClientSize(.{ .columns = 20, .rows = 6 }, TestAcceptResize{});
    _ = testComplete(&viewer, "%1;20;10;0;0;0;5;0;0;9ede,20x10,0,0,1;9ede,20x10,0,0,1");
    _ = testComplete(&viewer, "");
    const actions = testComplete(&viewer, "%1;20;6;0;0;0;5;0;0;f15e,20x6,0,0,1;f15e,20x6,0,0,1");

    try testing.expect(!pane.stale);
    try testing.expectEqual(6, pane.terminal_owner.terminal.rows);
    const change = for (actions) |action| switch (action) {
        .pane_changed => |c| break c,
        else => {},
    } else return error.TestExpectedPaneChange;
    try testing.expectEqual(Viewer.PaneChange{
        .pane_id = 1,
        .render_hold = false,
        .render_hold_generation = 1,
    }, change);
}

test "a resize the mirror can't follow reports the render hold it ended" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));
    const pane = try testResizePane(&viewer, 1, 10, "L0\r\nL1\x1b[?2026h");

    // tmux's cursor before the resize isn't the mirror's.
    try viewer.setClientSize(.{ .columns = 20, .rows = 6 }, TestAcceptResize{});
    _ = testComplete(&viewer, "%1;20;10;0;0;7;7;0;0;9ede,20x10,0,0,1;9ede,20x10,0,0,1");
    _ = testComplete(&viewer, "");
    const actions = testComplete(&viewer, "%1;20;6;0;0;7;5;0;0;f15e,20x6,0,0,1;f15e,20x6,0,0,1");

    // The shown pane is recaptured at once.
    try testing.expect(testCommandWith(actions, "refresh-client -A '%1:pause'") != null);
    try testing.expectEqual(Viewer.Pane.Phase.refresh_pausing, pane.phase);
    try testing.expectEqual(6, pane.terminal_owner.terminal.rows);
    const change = for (actions) |action| switch (action) {
        .pane_changed => |c| break c,
        else => {},
    } else return error.TestExpectedPaneChange;
    try testing.expectEqual(Viewer.PaneChange{
        .pane_id = 1,
        .render_hold = false,
        .render_hold_generation = 1,
    }, change);
}

test "a recaptured pane's new stream keeps counting render holds" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testAlternateRecapture(&viewer);
    _ = testFinishAlternateRecapture(&viewer, "N0\nN1");
    _ = testComplete(&viewer, "");
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    const before = pane.render_hold_generation;

    var hold = "\\033[?2026hX".*;
    const actions = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &hold } } });
    try testing.expectEqual(1, actions.len);
    try testing.expect(actions[0].pane_changed.render_hold);
    try testing.expectEqual(before + 1, actions[0].pane_changed.render_hold_generation);
}

test "client resize keeps panes in place when tmux's layout notifications follow the reply" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", false));
    try viewer.windows.append(testing.allocator, try testResizeWindow(2, "9edf,20x10,0,0,2", true));
    const hidden = try testResizePane(&viewer, 1, 10, "a");
    const shown = try testResizePane(&viewer, 2, 10, "b");

    try viewer.setClientSize(.{ .columns = 20, .rows = 6 }, TestAcceptResize{});
    _ = testComplete(&viewer, "%1;20;10;0;0;1;0;0;0;9ede,20x10,0,0,1;9ede,20x10,0,0,1\n" ++
        "%2;20;10;0;0;1;0;0;0;9edf,20x10,0,0,2;9edf,20x10,0,0,2");
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "%1;20;6;0;0;1;0;0;0;f15e,20x6,0,0,1;f15e,20x6,0,0,1\n" ++
        "%2;20;6;0;0;1;0;0;0;f15f,20x6,0,0,2;f15f,20x6,0,0,2");

    // tmux's notification for each window arrives after the reply, the
    // shown window's last.
    const first = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 1,
        .layout = "f15e,20x6,0,0,1",
        .visible_layout = "f15e,20x6,0,0,1",
        .raw_flags = "-",
    } } });
    for (first) |action| try testing.expect(action != .command);
    for ([_]*Viewer.Pane{ hidden, shown }) |pane| {
        try testing.expect(!pane.stale);
        try testing.expectEqual(6, pane.terminal_owner.terminal.rows);
    }
}

test "client resize of a pane under a status line keeps it in place when its layout change follows" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    // pane-border-status: 40 rows in a 41-row cell.
    try testAttach(
        &viewer,
        "3.5a",
        "$1 @0 1 %0 50 41 a99d,50x41,0,0,0 a99d,50x41,0,0,0 zero",
        testStateLine(0, 50, 40),
    );
    const pane = viewer.panes.get(0).?;

    try viewer.setClientSize(.{ .columns = 50, .rows = 30 }, TestAcceptResize{});
    _ = testComplete(&viewer, "%0;50;40;0;0;1;0;0;0;a99d,50x41,0,0,0;a99d,50x41,0,0,0");
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "%0;50;29;0;0;1;0;0;0;a39d,50x30,0,0,0;a39d,50x30,0,0,0");
    try testing.expectEqual(29, pane.terminal_owner.terminal.rows);

    // The notification's cell has 30 rows. The pane's size is still 29,
    // so nothing is resized and nothing is recaptured.
    const actions = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 0,
        .layout = "a39d,50x30,0,0,0",
        .visible_layout = "a39d,50x30,0,0,0",
        .raw_flags = "*",
    } } });
    try expectNoCommand(actions);
    try testing.expect(!pane.stale);
    try testing.expectEqual(29, pane.terminal_owner.terminal.rows);
    try testing.expectEqual(Viewer.Pane.Grid{ .columns = 50, .rows = 29 }, pane.grid);
}

fn expectLayoutPanesTracked(viewer: *const Viewer, layout: Layout) !void {
    switch (layout.content) {
        .pane => |id| try testing.expect(viewer.panes.contains(id)),
        .horizontal, .vertical => |children| for (children) |child| {
            try expectLayoutPanesTracked(viewer, child);
        },
    }
}

test "client resize tracks a pane its samples show before its layout change" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(0, "9edd,20x10,0,0,0", true));
    _ = try testResizePane(&viewer, 0, 10, "");

    // tmux 3.5a, `split-window -d` and the resize read in one write: tmux
    // runs both before notifying the split, so both samples already hold
    // the new pane %1 and its %layout-change follows the reply.
    try viewer.setClientSize(.{ .columns = 20, .rows = 6 }, TestAcceptResize{});
    _ = testComplete(&viewer, "%0;20;5;0;0;8;0;0;0;3962,20x10,0,0[20x5,0,0,0,20x4,0,6,1];\n" ++
        "%1;20;4;0;0;0;0;0;0;;");
    _ = testComplete(&viewer, "");
    const actions = testComplete(&viewer, "%0;20;3;0;0;8;0;0;0;77f5,20x6,0,0[20x3,0,0,0,20x2,0,4,1];\n" ++
        "%1;20;2;0;0;0;0;0;0;;");

    for (viewer.windows.items) |window| try expectLayoutPanesTracked(&viewer, window.layout);
    try testing.expectEqual(Viewer.Pane.Phase.initial_hydrating, viewer.panes.get(1).?.phase);
    try testing.expect(testCommandWith(actions, "capture-pane -p -P -C -t %1") != null);

    const notified = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 0,
        .layout = "77f5,20x6,0,0[20x3,0,0,0,20x2,0,4,1]",
        .visible_layout = "77f5,20x6,0,0[20x3,0,0,0,20x2,0,4,1]",
        .raw_flags = "*",
    } } });
    try testing.expect(testCommandWith(notified, "capture-pane -p -P -C -t %1") == null);
}

test "client resize follows panes whose sample line has no layout" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(
        1,
        "b972,20x10,0,0[20x5,0,0,1,20x4,0,6,2]",
        true,
    ));
    const top = try testResizePane(&viewer, 1, 5, "");
    const bottom = try testResizePane(&viewer, 2, 4, "");

    // tmux prints the window's layout once, on its top-left pane.
    try viewer.setClientSize(.{ .columns = 20, .rows = 6 }, TestAcceptResize{});
    _ = testComplete(&viewer, "%1;20;5;0;0;0;0;0;0;b972,20x10,0,0[20x5,0,0,1,20x4,0,6,2];\n" ++
        "%2;20;4;0;0;0;0;0;0;;");
    _ = testComplete(&viewer, "");
    const actions = testComplete(&viewer, "%1;20;3;0;0;0;0;0;0;f805,20x6,0,0[20x3,0,0,1,20x2,0,4,2];\n" ++
        "%2;20;2;0;0;0;0;0;0;;");

    for (actions) |action| try testing.expect(action != .command);
    try testing.expectEqual(3, top.terminal_owner.terminal.rows);
    try testing.expectEqual(2, bottom.terminal_owner.terminal.rows);
    try testing.expect(!top.stale and !bottom.stale);
    try testing.expectEqual(6, viewer.windows.items[0].height);
    try testing.expect(!viewer.windows.items[0].is_zoomed);
}

test "client resize recaptures panes whose output may have passed the reply" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));
    try viewer.windows.append(testing.allocator, try testResizeWindow(2, "9edf,20x10,0,0,2", false));
    const shown = try testResizePane(&viewer, 1, 10, "");
    const hidden = try testResizePane(&viewer, 2, 10, "");

    try viewer.setClientSize(.{ .columns = 20, .rows = 6 }, TestAcceptResize{});
    testOutput(&viewer, 1, "a");
    testOutput(&viewer, 2, "b");
    _ = testComplete(&viewer, "%1;20;10;0;0;1;0;0;0;9ede,20x10,0,0,1;9ede,20x10,0,0,1\n" ++
        "%2;20;10;0;0;1;0;0;0;9edf,20x10,0,0,2;9edf,20x10,0,0,2");
    _ = testComplete(&viewer, "");
    const actions = testComplete(&viewer, "%1;20;6;0;0;1;0;0;0;f15e,20x6,0,0,1;f15e,20x6,0,0,1\n" ++
        "%2;20;6;0;0;1;0;0;0;f15f,20x6,0,0,2;f15f,20x6,0,0,2");

    // Both panes printed during the resize, so either could be out of order.
    // The shown pane is recaptured now; the hidden one when it's shown.
    try testing.expect(testCommandWith(actions, "refresh-client -A '%1:pause'") != null);
    try testing.expectEqual(Viewer.Pane.Phase.refresh_pausing, shown.phase);
    try testing.expectEqual(Viewer.Pane.Phase.live, hidden.phase);
    try testing.expect(hidden.stale);
    try testing.expectEqual(6, hidden.terminal_owner.terminal.rows);

    const switched = viewer.next(.{ .tmux = .{ .session_window_changed = .{
        .session_id = viewer.session_id,
        .window_id = 2,
    } } });
    try testing.expect(testCommandWith(switched, "refresh-client -A '%2:pause'") != null);
    try testing.expectEqual(Viewer.Pane.Phase.refresh_pausing, hidden.phase);
}

test "paused recapture replays output that postdates the snapshot" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    const pane = try testResizePane(&viewer, 1, 3, "stale");

    const AcceptPause = struct {
        pub fn submitPaneRefresh(_: @This(), members: []const []const u8) !void {
            try testing.expectEqual(1, members.len);
            try testing.expectEqualStrings("refresh-client -A '%1:pause'", members[0]);
        }
    };
    try viewer.refreshPane(1, AcceptPause{});
    try testing.expectEqual(Viewer.Pane.Phase.refresh_pausing, pane.phase);

    // Output before the pause took effect is in the snapshot.
    testOutput(&viewer, 1, "early");
    const paused = testComplete(&viewer, "");
    const group = testCommandWith(paused, "refresh-client -A '%1:continue'").?;
    try testing.expectEqual(6, group.members.len);
    try testing.expect(std.mem.startsWith(u8, group.members[0], "display-message -p -t %1 "));
    try testing.expectEqual(Viewer.Pane.Phase.refreshing, pane.phase);

    // Output after it postdates the snapshot, even if it arrives first.
    testOutput(&viewer, 1, "LATE");
    _ = testComplete(&viewer, "%1;20;3;0;0;off;4;0;1;block;;0;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;2;;VT10x;zsh;/tmp");
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "SNAP");

    // The shown terminal keeps its contents until the snapshot is whole.
    {
        const kept = try pane.terminal_owner.terminal.plainString(testing.allocator);
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings("stale", kept);
    }

    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "");

    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    const contents = try pane.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("SNAPLATE", contents);
}

test "a recapture keeps the modes tmux doesn't report as the pane's output set them" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    const pane = try testResizePane(&viewer, 1, 3, "\x1b[?2004h\x1b[?1004hprompt");
    const modes = &pane.terminal_owner.terminal.modes;
    try testing.expect(modes.get(.bracketed_paste));
    try testing.expect(modes.get(.focus_event));

    try viewer.refreshPane(1, TestAcceptPause{});
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "%1;20;3;0;0;off;6;0;1;block;;0;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;2;;VT10x;zsh;/tmp");
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "prompt");
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "");

    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    try testing.expect(modes.get(.bracketed_paste));
    try testing.expect(modes.get(.focus_event));
}

const TestAcceptPause = struct {
    pub fn submitPaneRefresh(_: @This(), members: []const []const u8) !void {
        try testing.expectEqual(1, members.len);
        try testing.expectEqualStrings("refresh-client -A '%1:pause'", members[0]);
    }
};

const test_alternate_state =
    "%1;20;3;0;0;off;0;0;1;block;;0;1;1;0;0;0;1;0;0;0;0;0;0;0;0;0;0;2;;VT10x;vim;/tmp";

/// Recapture pane 1 (3 rows) while its program is on the alternate screen,
/// up to the snapshot, and return the pane.
fn testAlternateRecapture(viewer: *Viewer) !*Viewer.Pane {
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));
    const pane = try testResizePane(viewer, 1, 3, "stale");
    try viewer.refreshPane(1, TestAcceptPause{});
    _ = testComplete(viewer, "");
    return pane;
}

fn testFinishAlternateRecapture(viewer: *Viewer, saved: []const u8) []const Viewer.Action {
    _ = testComplete(viewer, test_alternate_state);
    _ = testComplete(viewer, "");
    _ = testComplete(viewer, saved);
    _ = testComplete(viewer, "ALT");
    return testComplete(viewer, "");
}

test "the normal screen tmux kept at another height is recaptured when the program leaves" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testAlternateRecapture(&viewer);
    _ = testFinishAlternateRecapture(&viewer, "N0\nN1");
    _ = testComplete(&viewer, "");
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    try testing.expect(pane.primary_stale);
    try testing.expect(!pane.stale);

    var leave = "\x1b[?1049l".*;
    const left = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &leave } } });
    try testing.expect(testCommandWith(left, "refresh-client -A '%1:pause'") != null);
    try testing.expect(!pane.primary_stale);
}

test "a recapture on the alternate screen keeps the attributes the mirror saved with the cursor" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));

    // The mirror saw the program enter the alternate screen in red, two
    // columns in. tmux's state gives the saved cursor's place as 0,0.
    const pane = try testResizePane(&viewer, 1, 3, "ab\x1b[31m\x1b[?1049h");
    try viewer.refreshPane(1, TestAcceptPause{});
    _ = testComplete(&viewer, "");
    _ = testFinishAlternateRecapture(&viewer, "N0\nN1\nN2");
    _ = testComplete(&viewer, "");
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);

    testOutput(&viewer, 1, "\x1b[?1049l");
    const screen = pane.terminal_owner.terminal.screens.active;
    try testing.expectEqual(0, screen.cursor.x);
    try testing.expectEqual(0, screen.cursor.y);
    try testing.expectEqual(
        @as(@import("../../terminal/style.zig").Style.Color, .{ .palette = 1 }),
        screen.cursor.style.fg_color,
    );
}

test "the normal screen tmux kept at the pane's size needs no recapture" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testAlternateRecapture(&viewer);
    _ = testFinishAlternateRecapture(&viewer, "N0\nN1\nN2");
    _ = testComplete(&viewer, "");
    try testing.expect(!pane.primary_stale);

    var leave = "\x1b[?1049l".*;
    const left = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 1, .data = &leave } } });
    for (left) |action| try testing.expect(action != .command);
    try testing.expect(!pane.stale);
    const contents = try pane.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("N0\nN1\nN2", contents);
}

test "leaving the alternate screen in the replayed output recaptures at once" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testAlternateRecapture(&viewer);
    testOutput(&viewer, 1, "\x1b[?1049l");
    const pending = testFinishAlternateRecapture(&viewer, "N0\nN1");
    try testing.expect(testCommandWith(pending, "refresh-client -A '%1:pause'") != null);
    try testing.expect(!pane.primary_stale);
    try testing.expectEqual(Viewer.Pane.Phase.refresh_pausing, pane.phase);
}

test "pane state restores a cursor waiting to wrap" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    const pane = try testResizePane(&viewer, 1, 3, "");

    const Accept = struct {
        pub fn submitPaneRefresh(_: @This(), _: []const []const u8) !void {}
    };
    try viewer.refreshPane(1, Accept{});
    _ = testComplete(&viewer, "%1;20;3;0;0;off;20;0;1;block;;0;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;2;;VT10x;zsh;/tmp");
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "");
    _ = testComplete(&viewer, "XXXXXXXXXXXXXXXXXXXX\r\nZ");
    _ = testComplete(&viewer, "");

    testOutput(&viewer, 1, "Y");
    const contents = try pane.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("XXXXXXXXXXXXXXXXXXXX\nY", contents);
}

/// Attach and hydrate every pane from tmux's list-windows and list-panes
/// replies; every capture reply is empty.
fn testAttach(
    viewer: *Viewer,
    version: []const u8,
    list_windows: []const u8,
    pane_state: []const u8,
) !void {
    _ = viewer.next(.handshake_ok);
    _ = viewer.next(.{ .tmux = .{ .session_changed = .{ .id = 1, .name = "s" } } });
    _ = testComplete(viewer, version);
    _ = testComplete(viewer, list_windows);
    _ = testComplete(viewer, pane_state);
    for (0..viewer.panes.count() * 4) |_| _ = testComplete(viewer, "");
    try testing.expect(viewer.command_queue.empty());
    for (viewer.panes.values()) |pane| try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
}

/// A pane's list-panes line with its cursor at the top left and no history,
/// for a pane whose terminal is at the window's top left.
inline fn testStateLine(comptime pane_id: usize, comptime cols: usize, comptime rows: usize) []const u8 {
    return testStateLineAt(pane_id, 0, 0, cols, rows, .{});
}

const TestStateScreen = struct {
    /// The program is on its alternate screen.
    alternate: bool = false,
    /// The pane's `alternate-screen` option.
    option: bool = true,
    /// The pane's `pane-scrollbars` option, which a tmux before 3.6 expands
    /// to nothing.
    scrollbars: []const u8 = "on",
};

/// A pane's list-panes line with its terminal at `left`, `top` in the window.
inline fn testStateLineAt(
    comptime pane_id: usize,
    comptime left: isize,
    comptime top: isize,
    comptime cols: usize,
    comptime rows: usize,
    comptime screen: TestStateScreen,
) []const u8 {
    return comptime std.fmt.comptimePrint(
        "%{d};{d};{d};{d};{d};{s};0;0;1;block;;0;{d};{d};0;0;0;1;0;0;0;0;0;0;0;0;0;0;{d};;VT10x;{s};/tmp",
        .{
            pane_id,           cols,                           rows,                        left,     top,
            screen.scrollbars, @intFromBool(screen.alternate), @intFromBool(screen.option), rows - 1, if (screen.alternate) "vim" else "zsh",
        },
    );
}

/// 50x41 windows split left/right: panes 2i (25 columns) and 2i+1.
const test_split_layouts = [_][]const u8{
    "c74c,50x41,0,0{25x41,0,0,0,24x41,26,0,1}",
    "c755,50x41,0,0{25x41,0,0,2,24x41,26,0,3}",
    "c75e,50x41,0,0{25x41,0,0,4,24x41,26,0,5}",
};
const test_zoomed_layouts = [_][]const u8{
    "a99d,50x41,0,0,0",
    "a99f,50x41,0,0,2",
    "a9a1,50x41,0,0,4",
};

fn testLayoutChange(viewer: *Viewer, window_id: usize, visible: []const u8) []const Viewer.Action {
    return viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = window_id,
        .layout = test_split_layouts[window_id],
        .visible_layout = visible,
        .raw_flags = "*Z",
    } } });
}

fn testSelectWindow(viewer: *Viewer, window_id: usize) []const Viewer.Action {
    return viewer.next(.{ .tmux = .{ .session_window_changed = .{
        .session_id = viewer.session_id,
        .window_id = window_id,
    } } });
}

fn expectNoCommand(actions: []const Viewer.Action) !void {
    for (actions) |action| try testing.expect(action != .command);
}

/// Panes 0.. are live, not stale, and at these sizes.
fn expectPanesInPlace(viewer: *const Viewer, sizes: []const [2]size.CellCountInt) !void {
    for (sizes, 0..) |expected, id| {
        const pane = viewer.panes.get(id).?;
        try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
        try testing.expect(!pane.stale);
        try testing.expectEqual(expected[0], pane.terminal_owner.terminal.cols);
        try testing.expectEqual(expected[1], pane.terminal_owner.terminal.rows);
    }
}

test "zooming every split window in one batch leaves each window's panes to its own notification" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    // tmux's order for the app's attach: list-windows ran before the zooms,
    // the pane states after them, and the windows' notifications follow
    // every reply.
    try testAttach(
        &viewer,
        "3.5a",
        "$1 @0 1 %0 50 41 " ++ test_split_layouts[0] ++ " " ++ test_split_layouts[0] ++ " zero\n" ++
            "$1 @1 0 %2 50 41 " ++ test_split_layouts[1] ++ " " ++ test_split_layouts[1] ++ " one",
        testStateLine(0, 50, 41) ++ "\n" ++ testStateLine(1, 24, 41) ++ "\n" ++
            testStateLine(2, 50, 41) ++ "\n" ++ testStateLine(3, 24, 41),
    );
    const zoomed = [_][2]size.CellCountInt{ .{ 50, 41 }, .{ 24, 41 }, .{ 50, 41 }, .{ 24, 41 } };
    try expectPanesInPlace(&viewer, &zoomed);

    try expectNoCommand(testLayoutChange(&viewer, 0, test_zoomed_layouts[0]));
    try expectPanesInPlace(&viewer, &zoomed);
    try expectNoCommand(testLayoutChange(&viewer, 1, test_zoomed_layouts[1]));
    try expectPanesInPlace(&viewer, &zoomed);

    try expectNoCommand(testSelectWindow(&viewer, 1));
    try expectNoCommand(testSelectWindow(&viewer, 0));
    try expectPanesInPlace(&viewer, &zoomed);
}

test "zooming three split windows in one batch leaves the current window's panes in place" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    try testAttach(
        &viewer,
        "3.1",
        "$1 @0 0 %0 50 41 " ++ test_split_layouts[0] ++ " " ++ test_split_layouts[0] ++ " zero\n" ++
            "$1 @1 1 %2 50 41 " ++ test_split_layouts[1] ++ " " ++ test_split_layouts[1] ++ " one\n" ++
            "$1 @2 0 %4 50 41 " ++ test_split_layouts[2] ++ " " ++ test_split_layouts[2] ++ " two",
        testStateLine(0, 50, 41) ++ "\n" ++ testStateLine(1, 24, 41) ++ "\n" ++
            testStateLine(2, 50, 41) ++ "\n" ++ testStateLine(3, 24, 41) ++ "\n" ++
            testStateLine(4, 50, 41) ++ "\n" ++ testStateLine(5, 24, 41),
    );
    const zoomed = [_][2]size.CellCountInt{
        .{ 50, 41 }, .{ 24, 41 }, .{ 50, 41 }, .{ 24, 41 }, .{ 50, 41 }, .{ 24, 41 },
    };
    try expectPanesInPlace(&viewer, &zoomed);

    // The current window's notification comes between the others.
    for ([_]usize{ 0, 1, 2 }) |window_id| {
        try expectNoCommand(testLayoutChange(&viewer, window_id, test_zoomed_layouts[window_id]));
        try expectPanesInPlace(&viewer, &zoomed);
    }
    for ([_]usize{ 0, 2, 1 }) |window_id| try expectNoCommand(testSelectWindow(&viewer, window_id));
    try expectPanesInPlace(&viewer, &zoomed);
}

test "a layout change of one window alone still resizes its panes" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    try testAttach(
        &viewer,
        "3.5a",
        "$1 @0 1 %0 50 41 " ++ test_split_layouts[0] ++ " " ++ test_zoomed_layouts[0] ++ " zero\n" ++
            "$1 @1 0 %2 50 41 " ++ test_split_layouts[1] ++ " " ++ test_zoomed_layouts[1] ++ " one",
        testStateLine(0, 50, 41) ++ "\n" ++ testStateLine(1, 24, 41) ++ "\n" ++
            testStateLine(2, 50, 41) ++ "\n" ++ testStateLine(3, 24, 41),
    );

    // Another client unzooms the hidden window.
    try expectNoCommand(testLayoutChange(&viewer, 1, test_split_layouts[1]));
    const unzoomed = viewer.panes.get(2).?;
    try testing.expect(unzoomed.stale);
    try testing.expectEqual(25, unzoomed.terminal_owner.terminal.cols);
    try testing.expectEqual(41, unzoomed.terminal_owner.terminal.rows);
    try expectPanesInPlace(&viewer, &.{ .{ 50, 41 }, .{ 24, 41 } });
    try testing.expect(!viewer.panes.get(3).?.stale);

    const selected = testSelectWindow(&viewer, 1);
    try testing.expect(testCommandWith(selected, "refresh-client -A '%2:pause'") != null);
    try testing.expectEqual(Viewer.Pane.Phase.refresh_pausing, unzoomed.phase);
}

test "a pane's terminal is its cell less tmux's status row and scrollbar" {
    const Cell = Viewer.Pane.Cell;
    const Place = Viewer.Place;
    const whole: Cell = .{ .columns = 50, .rows = 41, .at_top = true, .at_bottom = true };
    const upper: Cell = .{ .columns = 50, .rows = 20, .at_top = true };
    const lower: Cell = .{ .y = 21, .columns = 50, .rows = 20, .at_bottom = true };
    const middle: Cell = .{ .y = 21, .columns = 50, .rows = 20 };
    const place = struct {
        fn place(left: size.CellCountInt, top: size.CellCountInt, columns: size.CellCountInt, rows: size.CellCountInt) Place {
            return .{ .inset = .{ .left = left, .top = top }, .grid = .{ .columns = columns, .rows = rows } };
        }
    }.place;

    try testing.expectEqual(place(0, 0, 50, 41), Viewer.panePlace(whole, .none, .{}, false));
    try testing.expectEqual(place(0, 1, 50, 40), Viewer.panePlace(whole, .top, .{}, false));
    try testing.expectEqual(place(0, 0, 50, 40), Viewer.panePlace(whole, .bottom, .{}, false));

    // Only the panes at the status edge give a row, and only a top status
    // line moves the terminal.
    try testing.expectEqual(place(0, 1, 50, 19), Viewer.panePlace(upper, .top, .{}, false));
    try testing.expectEqual(place(0, 0, 50, 20), Viewer.panePlace(lower, .top, .{}, false));
    try testing.expectEqual(place(0, 0, 50, 20), Viewer.panePlace(upper, .bottom, .{}, false));
    try testing.expectEqual(place(0, 0, 50, 19), Viewer.panePlace(lower, .bottom, .{}, false));
    try testing.expectEqual(place(0, 0, 50, 20), Viewer.panePlace(middle, .top, .{}, false));

    // A scrollbar's columns go while the normal screen shows, and one on the
    // left moves the terminal. tmux takes a scrollbar of any width.
    try testing.expectEqual(place(0, 1, 48, 40), Viewer.panePlace(whole, .top, .{ .columns = 2 }, false));
    try testing.expectEqual(place(2, 1, 48, 40), Viewer.panePlace(whole, .top, .{ .columns = 2, .left = true }, false));
    try testing.expectEqual(place(10, 0, 40, 41), Viewer.panePlace(whole, .none, .{ .columns = 10, .left = true }, false));
    try testing.expectEqual(place(0, 1, 50, 40), Viewer.panePlace(whole, .top, .{ .columns = 2, .left = true }, true));

    // tmux keeps a pane's last row and column, and still moves the pane
    // below a top status line and right of a left scrollbar.
    const sliver: Cell = .{ .columns = 2, .rows = 1, .at_top = true, .at_bottom = true };
    try testing.expectEqual(place(0, 0, 1, 1), Viewer.panePlace(sliver, .bottom, .{ .columns = 2 }, false));
    try testing.expectEqual(place(1, 1, 1, 1), Viewer.panePlace(sliver, .top, .{ .columns = 2, .left = true }, false));
}

const test_stacked_layout = "b5dc,50x41,0,0[50x20,0,0,0,50x20,0,21,1]";

test "panes under a pane status line take tmux's size from a layout change without asking" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    // pane-border-status bottom, top/bottom split: the lower pane has a
    // row less than its cell.
    try testAttach(
        &viewer,
        "3.8",
        "$1 @0 1 %0 50 41 " ++ test_stacked_layout ++ " " ++ test_stacked_layout ++ " zero",
        testStateLine(0, 50, 20) ++ "\n" ++ testStateLineAt(1, 0, 21, 50, 19, .{}),
    );
    try testing.expectEqual(Viewer.Window.PaneStatus.bottom, viewer.windows.items[0].pane_status);

    // tmux notifies the same layout again, as it does when another client
    // attaches. The panes already have tmux's sizes, so nothing is sent.
    const same = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 0,
        .layout = test_stacked_layout,
        .visible_layout = test_stacked_layout,
        .raw_flags = "*",
    } } });
    try expectNoCommand(same);
    try expectPanesInPlace(&viewer, &.{ .{ 50, 20 }, .{ 50, 19 } });

    // Another client zooms the upper pane. The pane now reaches the bottom
    // edge, so it has the window's rows less the status row, before tmux
    // has been asked anything.
    const zoomed = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 0,
        .layout = test_stacked_layout,
        .visible_layout = test_zoomed_layouts[0],
        .raw_flags = "*Z",
    } } });
    const pane = viewer.panes.get(0).?;
    try testing.expectEqual(50, pane.terminal_owner.terminal.cols);
    try testing.expectEqual(40, pane.terminal_owner.terminal.rows);
    try testing.expectEqual(Viewer.Pane.Grid{ .columns = 50, .rows = 40 }, pane.grid);

    // What is sent is build 19's recapture of the resized pane, and no
    // other read.
    var sent: usize = 0;
    for (zoomed) |action| switch (action) {
        .command => |group| {
            sent += group.members.len;
            try testing.expectEqualStrings("refresh-client -A '%0:pause'", group.members[0]);
        },
        else => {},
    };
    try testing.expectEqual(1, sent);
}

test "a pane with a scrollbar takes the alternate screen's width before the program draws on it" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    // pane-scrollbars on: 49 columns in a 50-column cell.
    try testAttach(
        &viewer,
        "3.8",
        "$1 @0 1 %0 50 41 " ++ test_zoomed_layouts[0] ++ " " ++ test_zoomed_layouts[0] ++ " zero",
        testStateLine(0, 49, 41),
    );
    const pane = viewer.panes.get(0).?;
    const t = &pane.terminal_owner.terminal;
    testOutput(&viewer, 0, "wrapped at 49");

    // tmux hides the scrollbar on the alternate screen: the program's next
    // bytes are 50 columns wide, and they arrive with the switch.
    testOutput(&viewer, 0, "\\033[?1049h\\033[H" ++ ("A" ** 50));
    try testing.expect(viewer.command_queue.empty());
    try testing.expectEqual(50, t.cols);
    try testing.expectEqual(Viewer.Pane.Grid{ .columns = 50, .rows = 41 }, pane.grid);
    try testing.expectEqual(0, t.screens.active.cursor.y);
    try testing.expect(t.screens.active.cursor.pending_wrap);

    // Back on the normal screen the scrollbar returns.
    testOutput(&viewer, 0, "\\033[?1049l");
    try testing.expect(viewer.command_queue.empty());
    try testing.expectEqual(49, t.cols);
    try testing.expect(!pane.stale);
    const screen = try t.plainString(testing.allocator);
    defer testing.allocator.free(screen);
    try testing.expectEqualStrings("wrapped at 49", screen);
}

test "a pane first seen on its alternate screen is recaptured when the program leaves it only if it may have a scrollbar" {
    const single = "$1 @0 1 %0 50 41 " ++ test_zoomed_layouts[0] ++ " " ++ test_zoomed_layouts[0] ++ " zero";

    // With pane-scrollbars on, tmux gives the normal screen a scrollbar, and
    // the alternate screen doesn't show how wide or on which side.
    {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        try testAttach(&viewer, "3.8", single, testStateLineAt(0, 0, 0, 50, 41, .{ .alternate = true }));
        const pane = viewer.panes.get(0).?;
        try testing.expectEqual(@as(?Viewer.Pane.Bar, null), pane.bar);
        // This attach captured no saved normal screen, which is a reason of
        // its own to recapture. Take it away to leave the scrollbar's.
        pane.primary_stale = false;

        var leave = "\\033[?1049l".*;
        const actions = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = &leave } } });
        try testing.expect(testCommandWith(actions, "refresh-client -A '%0:pause'") != null);
    }

    // With the option off, or on a tmux before 3.6, which has none, there
    // is no scrollbar on either screen and nothing to ask.
    inline for (.{ .{ "3.8", "off" }, .{ "3.5a", "" } }) |case| {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        const state = testStateLineAt(0, 0, 0, 50, 41, .{ .alternate = true, .scrollbars = case[1] });
        try testAttach(&viewer, case[0], single, state);
        const pane = viewer.panes.get(0).?;
        try testing.expectEqual(@as(?Viewer.Pane.Bar, .{}), pane.bar);
        pane.primary_stale = false;

        var leave = "\\033[?1049l".*;
        try expectNoCommand(viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = &leave } } }));
        try testing.expect(!pane.stale);
    }
}

test "a reset on the alternate screen reloads the pane from tmux" {
    const single = "$1 @0 1 %0 50 41 " ++ test_zoomed_layouts[0] ++ " " ++ test_zoomed_layouts[0] ++ " zero";
    const Case = struct {
        /// The program's output, in the chunks tmux sends it.
        output: []const []const u8,
        /// The chunk that makes the client recapture the pane, if one does.
        reloads: ?usize,
    };
    const cases = [_]Case{
        // tmux stays on the alternate screen, at its width, and keeps the
        // normal screen and its history for the program's return. The
        // mirror's reset has dropped them.
        .{ .output = &.{ "\\033[?1049h", "\\033c" }, .reloads = 1 },
        .{ .output = &.{"\\033[?1049h\\033c\\033[?1049l"}, .reloads = 0 },
        // The mirror ends on the screen it began the chunk on.
        .{ .output = &.{ "\\033[?1049h", "\\033c\\033[?1049h" }, .reloads = 1 },
        // A reset on the normal screen leaves both on it.
        .{ .output = &.{ "\\033c", "\\033[?1049h\\033[?1049l\\033c" }, .reloads = null },
    };
    for (cases) |case| {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        // A scrollbar on the left: 49 columns from column 1.
        try testAttach(&viewer, "3.8", single, testStateLineAt(0, 1, 0, 49, 41, .{}));
        const pane = viewer.panes.get(0).?;

        for (case.output, 0..) |chunk, i| {
            const data = try testing.allocator.dupe(u8, chunk);
            defer testing.allocator.free(data);
            const actions = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = data } } });
            if (case.reloads == i) {
                try testing.expect(testCommandWith(actions, "refresh-client -A '%0:pause'") != null);
                try testing.expectEqual(Viewer.Pane.Phase.refresh_pausing, pane.phase);
            } else {
                try expectNoCommand(actions);
            }
        }
        if (case.reloads == null) {
            try testing.expect(!pane.stale);
            try testing.expectEqual(Viewer.Pane.Rect{ .x = 1, .y = 0, .columns = 49, .rows = 41 }, pane.rect());
        }
    }
}

test "a pane tmux counts no rows for has its screen's one row" {
    // Before 3.8 a pane status line takes the only row of a one-row cell at
    // its edge, and tmux reports the pane zero rows high, a row down.
    const stacked = "$1 @0 1 %1 50 12 9e79,50x12,0,0[50x1,0,0,0,50x10,0,2,1] 9e79,50x12,0,0[50x1,0,0,0,50x10,0,2,1] zero";
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try testAttach(
        &viewer,
        "3.5a",
        stacked,
        "%0;50;0;0;1;;0;0;1;block;;0;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;0;;VT10x;zsh;/tmp\n" ++
            testStateLineAt(1, 0, 2, 50, 10, .{ .scrollbars = "" }),
    );
    const pane = viewer.panes.get(0).?;
    try testing.expectEqual(Viewer.Pane.Rect{ .x = 0, .y = 1, .columns = 50, .rows = 1 }, pane.rect());
    try testing.expectEqual(1, pane.terminal_owner.terminal.rows);
    try testing.expect(!pane.stale);
    try testing.expectEqual(
        Viewer.Pane.Rect{ .x = 0, .y = 2, .columns = 50, .rows = 10 },
        viewer.panes.get(1).?.rect(),
    );
}

test "a place tmux reports outside the pane's cell is another layout's, and measures nothing" {
    const single = "$1 @0 1 %0 50 41 " ++ test_zoomed_layouts[0] ++ " " ++ test_zoomed_layouts[0] ++ " zero";
    const split = "$1 @0 1 %0 50 41 " ++ test_split_layouts[0] ++ " " ++ test_split_layouts[0] ++ " zero";

    // The reply is of a layout tmux hasn't notified yet, where the pane is
    // 24 columns from column 13: no scrollbar leaves columns on both sides.
    // tmux's size is the mirror's all the same.
    {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        try testAttach(&viewer, "3.8", single, testStateLineAt(0, 13, 0, 24, 41, .{}));
        const pane = viewer.panes.get(0).?;
        try testing.expectEqual(@as(?Viewer.Pane.Bar, null), pane.bar);
        try testing.expectEqual(Viewer.Pane.Rect{ .x = 0, .y = 0, .columns = 24, .rows = 41 }, pane.rect());
    }

    // Another client's `rotate-window` swapped the panes, and tmux notifies
    // no layout for it. Each pane's view stays in the cell this viewer has
    // for it, where two views would otherwise share a cell.
    {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        try testAttach(
            &viewer,
            "3.8",
            split,
            testStateLineAt(0, 26, 0, 24, 41, .{}) ++ "\n" ++ testStateLineAt(1, 0, 0, 25, 41, .{}),
        );
        try testing.expectEqual(
            Viewer.Pane.Rect{ .x = 0, .y = 0, .columns = 24, .rows = 41 },
            viewer.panes.get(0).?.rect(),
        );
        try testing.expectEqual(
            Viewer.Pane.Rect{ .x = 26, .y = 0, .columns = 25, .rows = 41 },
            viewer.panes.get(1).?.rect(),
        );
    }

    // A floating pane's place can be left of and above the window. It is
    // tmux's data, for a pane this viewer tracks and for one it doesn't.
    {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        try testAttach(
            &viewer,
            "3.8",
            single,
            testStateLineAt(0, -17, -3, 50, 41, .{}) ++ "\n" ++ testStateLineAt(9, -17, 3, 30, 10, .{}),
        );
        const pane = viewer.panes.get(0).?;
        try testing.expectEqual(Viewer.Pane.Rect{ .x = 0, .y = 0, .columns = 50, .rows = 41 }, pane.rect());
        try testing.expect(viewer.panes.get(9) == null);
    }
}

test "a pane's terminal is placed where tmux has it: below a top status line and right of a left scrollbar" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    // pane-border-status top, pane-scrollbars on at the left: tmux has the
    // 49x40 terminal at column 1, row 1 of the 50x41 window.
    try testAttach(
        &viewer,
        "3.8",
        "$1 @0 1 %0 50 41 " ++ test_zoomed_layouts[0] ++ " " ++ test_zoomed_layouts[0] ++ " zero",
        testStateLineAt(0, 1, 1, 49, 40, .{}),
    );
    const pane = viewer.panes.get(0).?;
    try testing.expectEqual(Viewer.Pane.Rect{ .x = 1, .y = 1, .columns = 49, .rows = 40 }, pane.rect());
    try testing.expectEqual(Viewer.Window.PaneStatus.top, viewer.windows.items[0].pane_status);
    try testing.expectEqual(@as(?Viewer.Pane.Bar, .{ .columns = 1, .left = true }), pane.bar);

    // Another client splits the window left and right. Both terminals are
    // placed from the layout alone: the first keeps its scrollbar, and the
    // new pane's isn't known until its first state.
    _ = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 0,
        .layout = test_split_layouts[0],
        .visible_layout = test_split_layouts[0],
        .raw_flags = "*",
    } } });
    try testing.expectEqual(Viewer.Pane.Rect{ .x = 1, .y = 1, .columns = 24, .rows = 40 }, pane.rect());
    try testing.expectEqual(
        Viewer.Pane.Rect{ .x = 26, .y = 1, .columns = 24, .rows = 40 },
        viewer.panes.get(1).?.rect(),
    );
}

test "a lone pane's size says which edge the pane status line is at" {
    // The pane reaches both edges of the window, and a row less than the
    // window says only that there is a status line. Where tmux has the pane
    // says which edge.
    inline for (.{
        .{ Viewer.Window.PaneStatus.top, 1, [2]size.CellCountInt{ 19, 20 } },
        .{ Viewer.Window.PaneStatus.bottom, 0, [2]size.CellCountInt{ 20, 19 } },
    }) |case| {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        try testAttach(
            &viewer,
            "3.8",
            "$1 @0 1 %0 50 41 " ++ test_zoomed_layouts[0] ++ " " ++ test_zoomed_layouts[0] ++ " zero",
            testStateLineAt(0, 0, case[1], 50, 40, .{}),
        );
        try testing.expectEqual(case[0], viewer.windows.items[0].pane_status);

        // Another client splits the window top and bottom: the pane at the
        // status edge has the row less.
        _ = viewer.next(.{ .tmux = .{ .layout_change = .{
            .window_id = 0,
            .layout = test_stacked_layout,
            .visible_layout = test_stacked_layout,
            .raw_flags = "*",
        } } });
        try testing.expectEqual(case[2][0], viewer.panes.get(0).?.grid.rows);
        try testing.expectEqual(case[2][1], viewer.panes.get(1).?.grid.rows);
        try testing.expectEqual(@as(usize, case[1]), viewer.panes.get(0).?.rect().y);
    }
}

test "a scrollbar of any width is measured, and the pane follows the program between screens" {
    // pane-scrollbars-style width=5,pad=5: tmux keeps ten columns, on the
    // left or the right of the pane.
    inline for (.{ true, false }) |left| {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        try testAttach(
            &viewer,
            "3.8",
            "$1 @0 1 %0 50 41 " ++ test_zoomed_layouts[0] ++ " " ++ test_zoomed_layouts[0] ++ " zero",
            testStateLineAt(0, if (left) 10 else 0, 0, 40, 41, .{}),
        );
        const pane = viewer.panes.get(0).?;
        try testing.expectEqual(@as(?Viewer.Pane.Bar, .{ .columns = 10, .left = left }), pane.bar);
        const normal: Viewer.Pane.Rect = .{ .x = if (left) 10 else 0, .y = 0, .columns = 40, .rows = 41 };
        try testing.expectEqual(normal, pane.rect());
        viewer.markRectsReported();

        // Output that switches no screen moves nothing.
        testOutput(&viewer, 0, "plain");
        try testing.expect(!viewer.takePaneRectChanges());

        // The alternate screen has the whole cell.
        testOutput(&viewer, 0, "\\033[?1049h");
        try testing.expect(viewer.command_queue.empty());
        try testing.expectEqual(Viewer.Pane.Rect{ .x = 0, .y = 0, .columns = 50, .rows = 41 }, pane.rect());
        try testing.expect(viewer.takePaneRectChanges());
        try testing.expect(!viewer.takePaneRectChanges());

        testOutput(&viewer, 0, "\\033[?1049l");
        try testing.expect(viewer.command_queue.empty());
        try testing.expectEqual(normal, pane.rect());
        try testing.expect(viewer.takePaneRectChanges());
    }
}

test "a pane whose alternate-screen option is off keeps its size when the program asks for the alternate screen" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    // pane-scrollbars on, alternate-screen off: tmux passes the program's
    // request on and stays on its 49-column normal screen.
    try testAttach(
        &viewer,
        "3.8",
        "$1 @0 1 %0 50 41 " ++ test_zoomed_layouts[0] ++ " " ++ test_zoomed_layouts[0] ++ " zero",
        testStateLineAt(0, 0, 0, 49, 41, .{ .option = false }),
    );
    const pane = viewer.panes.get(0).?;
    const t = &pane.terminal_owner.terminal;
    viewer.markRectsReported();

    testOutput(&viewer, 0, "\\033[?1049h");
    try testing.expect(viewer.command_queue.empty());
    try testing.expectEqual(49, t.cols);
    try testing.expect(!viewer.takePaneRectChanges());

    // Another client's split is sized for tmux's normal screen, with its
    // scrollbar.
    _ = viewer.next(.{ .tmux = .{ .layout_change = .{
        .window_id = 0,
        .layout = test_split_layouts[0],
        .visible_layout = test_split_layouts[0],
        .raw_flags = "*",
    } } });
    try testing.expectEqual(24, t.cols);

    testOutput(&viewer, 0, "\\033[?1049l");
    try testing.expectEqual(24, t.cols);
}

/// Rows R`first` to R`last`, each followed by `sep`.
inline fn testRows(comptime first: usize, comptime last: usize, comptime sep: []const u8) []const u8 {
    return comptime rows: {
        @setEvalBranchQuota(100_000);
        var bytes: []const u8 = "";
        for (first..last + 1) |i| bytes = bytes ++ std.fmt.comptimePrint("R{d:0>2}", .{i}) ++ sep;
        break :rows bytes;
    };
}

fn testZoomedWindow(id: usize, layout_str: []const u8, visible_str: []const u8, active: bool) !Viewer.Window {
    var arena = ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const layout = try Layout.parseWithChecksum(arena.allocator(), layout_str);
    const visible = try Layout.parseWithChecksum(arena.allocator(), visible_str);
    return .{
        .id = id,
        .name = "",
        .width = layout.width,
        .height = layout.height,
        .is_zoomed = true,
        .is_active = active,
        .active_pane_id = visible.content.pane,
        .layout_arena = arena.state,
        .layout = layout,
        .visible_layout = visible,
    };
}

fn testLivePane(
    viewer: *Viewer,
    id: usize,
    cols: size.CellCountInt,
    rows: size.CellCountInt,
    bytes: []const u8,
) !*Viewer.Pane {
    const pane = try Viewer.Pane.init(testing.io, testing.allocator, .{
        .cols = cols,
        .rows = rows,
        .max_scrollback_bytes = 1_000_000,
    });
    pane.phase = .live;
    pane.layout_cols = cols;
    pane.layout_rows = rows;
    viewer.panes.put(testing.allocator, id, pane) catch |err| {
        pane.deinit(testing.allocator);
        return err;
    };
    pane.stream.nextSlice(bytes);
    return pane;
}

/// The current window, 50x41 split left/right with pane 0 zoomed: R00-R49
/// in pane 0 leave R00-R09 in history and the cursor on the last row.
fn testZoomedSplit(viewer: *Viewer, version: []const u8, rows: size.CellCountInt) !*Viewer.Pane {
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, version);
    try viewer.windows.append(testing.allocator, try testZoomedWindow(
        0,
        test_split_layouts[0],
        test_zoomed_layouts[0],
        true,
    ));
    _ = try testLivePane(viewer, 1, 24, rows, "");
    return testLivePane(viewer, 0, 50, rows, testRows(0, 49, "\r\n"));
}

/// Accepts a client resize that captures these panes' screens.
const TestAcceptCaptures = struct {
    panes: []const usize,

    pub fn submitClientResize(self: @This(), members: []const []const u8) !void {
        try testing.expectEqual(3 + self.panes.len, members.len);
        try testing.expect(std.mem.startsWith(u8, members[0], "list-panes -s -F '#{pane_id};"));
        try testing.expect(std.mem.startsWith(u8, members[1], "refresh-client -C "));
        try testing.expectEqualStrings(members[0], members[2]);
        for (self.panes, members[3..]) |id, member| {
            var buffer: [64]u8 = undefined;
            const expected = try std.fmt.bufPrint(&buffer, "capture-pane -p -e -N -q -t %{d}", .{id});
            try testing.expectEqualStrings(expected, member);
        }
    }
};

const test_show_before = "%0;50;41;0;0;0;40;10;0;" ++ test_split_layouts[0] ++ ";" ++ test_zoomed_layouts[0] ++
    "\n%1;24;41;0;0;0;0;0;0;;";
const test_show_after = "%0;50;25;0;0;1;24;26;0;fa58,50x25,0,0{25x25,0,0,0,24x25,26,0,1};b59d,50x25,0,0,0" ++
    "\n%1;24;25;0;0;0;0;0;0;;";
const test_hide_before = "%0;50;25;0;0;1;24;26;0;fa58,50x25,0,0{25x25,0,0,0,24x25,26,0,1};b59d,50x25,0,0,0" ++
    "\n%1;24;25;0;0;0;0;0;0;;";
const test_hide_after = "%0;50;41;0;0;1;40;10;0;" ++ test_split_layouts[0] ++ ";" ++ test_zoomed_layouts[0] ++
    "\n%1;24;41;0;0;0;0;0;0;;";

/// Reply to a resize group: the samples, then the screen captures. Returns
/// the last reply's actions.
fn testCompleteResize(
    viewer: *Viewer,
    before: []const u8,
    after: []const u8,
    screens: []const Viewer.CommandCompletion,
) []const Viewer.Action {
    _ = testComplete(viewer, before);
    _ = testComplete(viewer, "");
    var actions = testComplete(viewer, after);
    for (screens) |screen| actions = viewer.next(.{ .command_complete = screen });
    return actions;
}

/// No member of the actions' commands recaptures a pane.
fn expectNoRecapture(actions: []const Viewer.Action) !void {
    for (actions) |action| switch (action) {
        .command => |group| for (group.members) |member| {
            try testing.expect(std.mem.indexOf(u8, member, " -S ") == null);
            try testing.expect(std.mem.indexOf(u8, member, ":pause'") == null);
            try testing.expect(!std.mem.startsWith(u8, member, "display-message -p -t %"));
        },
        else => {},
    };
}

/// Pane 0 is recaptured: paused first from tmux 3.2, captured at once on
/// tmux 3.1.
fn expectRecapture(viewer: *const Viewer, actions: []const Viewer.Action) !void {
    const pane = viewer.panes.get(0).?;
    if (std.mem.eql(u8, viewer.tmux_version, "3.1")) {
        try testing.expectEqual(Viewer.Pane.Phase.refreshing, pane.phase);
        for (actions) |action| switch (action) {
            .command => |group| if (std.mem.startsWith(u8, group.members[0], "display-message -p -t %0 ")) return,
            else => {},
        };
        return error.TestExpectedRecapture;
    }
    try testing.expectEqual(Viewer.Pane.Phase.refresh_pausing, pane.phase);
    try testing.expect(testCommandWith(actions, "refresh-client -A '%0:pause'") != null);
}

fn expectScreen(pane: *Viewer.Pane, history: []const u8, active: []const u8) !void {
    const screen = pane.terminal_owner.terminal.screens.active;
    if (history.len == 0) {
        try testing.expectEqual(0, resize.localHistory(&pane.terminal_owner.terminal));
    } else {
        const history_dump = try screen.dumpStringAlloc(testing.allocator, .{ .history = .{} });
        defer testing.allocator.free(history_dump);
        try testing.expectEqualStrings(history, history_dump);
    }
    const active_dump = try screen.dumpStringAlloc(testing.allocator, .{ .active = .{} });
    defer testing.allocator.free(active_dump);
    try testing.expectEqualStrings(active, active_dump);
}

test "a zoomed left/right pane follows the keyboard with tmux's screen and its own history" {
    for ([_][]const u8{ "3.1", "3.5a" }) |version| {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        const pane = try testZoomedSplit(&viewer, version, 41);
        const t = &pane.terminal_owner.terminal;

        // The keyboard shows, and hides again before tmux replies: the
        // hide is sent from the reply, also with the capture.
        try viewer.setClientSize(.{ .columns = 50, .rows = 25 }, TestAcceptCaptures{ .panes = &.{0} });
        try viewer.setClientSize(.{ .columns = 50, .rows = 41 }, TestAcceptCaptures{ .panes = &.{0} });
        const shown = testCompleteResize(&viewer, test_show_before, test_show_after, &.{.{
            .success = testRows(26, 49, "\n") ++ "$",
        }});
        try expectNoRecapture(shown);
        try testing.expect(for (shown) |action| {
            if (action == .pane_changed and action.pane_changed.pane_id == 0) break true;
        } else false);
        const hide = testCommandWith(shown, "refresh-client -C 50x41").?;
        try testing.expectEqual(4, hide.members.len);
        try testing.expectEqualStrings("capture-pane -p -e -N -q -t %0", hide.members[3]);

        try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
        try testing.expect(!pane.stale);
        try testing.expectEqual(25, t.rows);
        try testing.expectEqual(26, resize.localHistory(t));
        try expectScreen(pane, testRows(0, 24, "\n") ++ "R25", testRows(26, 49, "\n") ++ "$");
        try testing.expect(resize.cursorMatches(t, 1, 24));

        const hidden = testCompleteResize(&viewer, test_hide_before, test_hide_after, &.{.{
            .success = testRows(10, 49, "\n") ++ "$",
        }});
        try expectNoRecapture(hidden);
        try testing.expect(!pane.stale);
        try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
        try testing.expectEqual(41, t.rows);
        try testing.expectEqual(10, resize.localHistory(t));
        try expectScreen(pane, testRows(0, 8, "\n") ++ "R09", testRows(10, 49, "\n") ++ "$");
        try testing.expect(resize.cursorMatches(t, 1, 40));
        try testing.expect(viewer.resize_inflight == null);
        try testing.expect(viewer.command_queue.empty());
    }
}

test "a zoomed pane's resize keeps a cursor waiting to wrap" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testZoomedSplit(&viewer, "3.5a", 41);
    try viewer.setClientSize(.{ .columns = 50, .rows = 25 }, TestAcceptCaptures{ .panes = &.{0} });
    _ = testCompleteResize(
        &viewer,
        test_show_before,
        "%0;50;25;0;0;50;24;26;0;fa58,50x25,0,0{25x25,0,0,0,24x25,26,0,1};b59d,50x25,0,0,0\n%1;24;25;0;0;0;0;0;0;;",
        &.{.{ .success = testRows(26, 49, "\n") ++ "$" ** 50 }},
    );
    try testing.expect(!pane.stale);
    try testing.expect(resize.cursorMatches(&pane.terminal_owner.terminal, 50, 24));
    testOutput(&viewer, 0, "X");
    try expectScreen(pane, testRows(0, 25, "\n") ++ "R26", testRows(27, 49, "\n") ++ "$" ** 50 ++ "\nX");
}

const TestDetourFallback = enum {
    reordered,
    cursor,
    capture_failed,
    capture_too_large,
    unzoomed,
    rotated,
    region_scroll,
};

/// Each takes the canonical path: the pane is stale and recaptured, and
/// the capture is ignored.
fn testDetourFallback(version: []const u8, fallback: TestDetourFallback) !void {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();

    const hiding = fallback == .region_scroll;
    const pane = try testZoomedSplit(&viewer, version, if (hiding) 25 else 41);
    if (hiding) {
        // A region below the top row scrolls a row into tmux's history but
        // not the mirror's.
        pane.stream.nextSlice("\x1b[5;10r\x1b[10;1H\n\x1b[r\x1b[25;2H");
    }

    try viewer.setClientSize(switch (fallback) {
        .rotated => .{ .columns = 41, .rows = 50 },
        .region_scroll => .{ .columns = 50, .rows = 41 },
        else => .{ .columns = 50, .rows = 25 },
    }, TestAcceptCaptures{ .panes = &.{0} });
    if (fallback == .reordered) {
        testOutput(&viewer, 0, "\x1b[0m");
        testOutput(&viewer, 1, "\x1b[0m");
    }
    const before = switch (fallback) {
        .cursor => "%0;50;41;0;0;0;39;10;0;" ++ test_split_layouts[0] ++ ";" ++ test_zoomed_layouts[0] ++
            "\n%1;24;41;0;0;0;0;0;0;;",
        .region_scroll => test_hide_before,
        else => test_show_before,
    };
    const after = switch (fallback) {
        .unzoomed => "%0;25;25;0;0;0;24;26;0;fa58,50x25,0,0{25x25,0,0,0,24x25,26,0,1};\n%1;24;25;0;0;0;0;0;0;;",
        .rotated => "%0;41;50;0;0;0;40;10;0;cc4a,41x50,0,0{20x50,0,0,0,20x50,21,0,1};a7dd,41x50,0,0,0" ++
            "\n%1;20;50;0;0;0;0;0;0;;",
        .region_scroll => test_hide_after,
        else => test_show_after,
    };
    const screen: Viewer.CommandCompletion = switch (fallback) {
        .capture_failed => .failure,
        .capture_too_large => .{ .too_large = "\x1b[31mCAPTURED" },
        else => .{ .success = "CAPTURED" },
    };
    const actions = testCompleteResize(&viewer, before, after, &.{screen});

    try expectRecapture(&viewer, actions);
    const contents = try pane.terminal_owner.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expect(std.mem.indexOf(u8, contents, "CAPTURED") == null);
}

test "a zoomed pane's resize falls back to a recapture whenever the capture can't be trusted" {
    for (std.enums.values(TestDetourFallback)) |fallback| {
        testDetourFallback("3.5a", fallback) catch |err| {
            log.warn("fallback={s}", .{@tagName(fallback)});
            return err;
        };
    }
    try testDetourFallback("3.1", .capture_failed);
    try testDetourFallback("3.1", .cursor);
}

test "a zoomed top/bottom split and a single pane resize by rows without a capture" {
    {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        viewer.state = .command_queue;
        viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
        try viewer.windows.append(testing.allocator, try testZoomedWindow(
            0,
            "b5dc,50x41,0,0[50x20,0,0,0,50x20,0,21,1]",
            test_zoomed_layouts[0],
            true,
        ));
        _ = try testLivePane(&viewer, 1, 50, 20, "");
        const pane = try testLivePane(&viewer, 0, 50, 41, testRows(0, 49, "\r\n"));

        try viewer.setClientSize(.{ .columns = 50, .rows = 25 }, TestAcceptResize{});
        _ = testComplete(&viewer, "%0;50;41;0;0;0;40;10;0;b5dc,50x41,0,0[50x20,0,0,0,50x20,0,21,1];a99d,50x41,0,0,0\n" ++
            "%1;50;20;0;0;0;0;0;0;;");
        _ = testComplete(&viewer, "");
        const actions = testComplete(&viewer, "%0;50;25;0;0;0;24;26;0;ff68,50x25,0,0[50x12,0,0,0,50x12,0,13,1];" ++
            "b59d,50x25,0,0,0\n%1;50;12;0;0;0;0;0;0;;");
        try expectNoRecapture(actions);
        try testing.expect(!pane.stale);
        try expectScreen(pane, testRows(0, 24, "\n") ++ "R25", testRows(26, 48, "\n") ++ "R49");
    }
    {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        viewer.state = .command_queue;
        viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
        try viewer.windows.append(testing.allocator, try testResizeWindow(0, test_zoomed_layouts[0], true));
        const pane = try testLivePane(&viewer, 0, 50, 41, testRows(0, 49, "\r\n"));

        try viewer.setClientSize(.{ .columns = 50, .rows = 25 }, TestAcceptResize{});
        _ = testComplete(&viewer, "%0;50;41;0;0;0;40;10;0;a99d,50x41,0,0,0;");
        _ = testComplete(&viewer, "");
        const actions = testComplete(&viewer, "%0;50;25;0;0;0;24;26;0;b59d,50x25,0,0,0;");
        try expectNoRecapture(actions);
        try testing.expect(!pane.stale);
        try expectScreen(pane, testRows(0, 24, "\n") ++ "R25", testRows(26, 48, "\n") ++ "R49");
    }
}

test "a zoomed pane's resize on the alternate screen draws tmux's screen and leaves the normal one stale" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testZoomedSplit(&viewer, "3.5a", 41);
    pane.stream.nextSlice("\x1b[?1049h\x1b[HALT");

    try viewer.setClientSize(.{ .columns = 50, .rows = 25 }, TestAcceptCaptures{ .panes = &.{0} });
    const actions = testCompleteResize(
        &viewer,
        "%0;50;41;0;0;3;0;10;1;" ++ test_split_layouts[0] ++ ";" ++ test_zoomed_layouts[0] ++ "\n%1;24;41;0;0;0;0;0;0;;",
        "%0;50;25;0;0;3;0;10;1;fa58,50x25,0,0{25x25,0,0,0,24x25,26,0,1};b59d,50x25,0,0,0\n%1;24;25;0;0;0;0;0;0;;",
        &.{.{ .success = "ALT\n\nredrawn" }},
    );
    try expectNoRecapture(actions);
    try testing.expect(!pane.stale);
    try testing.expect(pane.primary_stale);
    try testing.expectEqual(25, pane.terminal_owner.terminal.rows);
    try expectScreen(pane, "", "ALT\n\nredrawn");
    try testing.expect(resize.cursorMatches(&pane.terminal_owner.terminal, 3, 0));

    var leave = "\x1b[?1049l".*;
    const left = viewer.next(.{ .tmux = .{ .output = .{ .pane_id = 0, .data = &leave } } });
    try testing.expect(testCommandWith(left, "refresh-client -A '%0:pause'") != null);
}

/// `count` windows 50x41, each split left/right with pane 2i zoomed and
/// holding R00-R49 (history R00-R09, the cursor on the last row).
fn testZoomedSplits(viewer: *Viewer, count: usize, current: usize) !void {
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    for (0..count) |i| {
        try viewer.windows.append(testing.allocator, try testZoomedWindow(
            i,
            test_split_layouts[i],
            test_zoomed_layouts[i],
            i == current,
        ));
        _ = try testLivePane(viewer, 2 * i + 1, 24, 41, "");
        _ = try testLivePane(viewer, 2 * i, 50, 41, testRows(0, 49, "\r\n"));
    }
}

const test_split_after_layouts = [_][]const u8{
    "fa58,50x25,0,0{25x25,0,0,0,24x25,26,0,1};b59d,50x25,0,0,0",
    "fa61,50x25,0,0{25x25,0,0,2,24x25,26,0,3};b59f,50x25,0,0,2",
    "fa6a,50x25,0,0{25x25,0,0,4,24x25,26,0,5};b5a1,50x25,0,0,4",
};

/// The samples around the keyboard showing (rows 41 to 25) in
/// `testZoomedSplits`' windows.
inline fn testSplitSamples(comptime count: usize, comptime after: bool) []const u8 {
    return comptime samples: {
        var text: []const u8 = "";
        for (0..count) |i| {
            if (i > 0) text = text ++ "\n";
            text = text ++ if (after) std.fmt.comptimePrint(
                "%{d};50;25;0;0;1;24;26;0;{s}\n%{d};24;25;0;0;0;0;0;0;;",
                .{ 2 * i, test_split_after_layouts[i], 2 * i + 1 },
            ) else std.fmt.comptimePrint(
                "%{d};50;41;0;0;0;40;10;0;{s};{s}\n%{d};24;41;0;0;0;0;0;0;;",
                .{ 2 * i, test_split_layouts[i], test_zoomed_layouts[i], 2 * i + 1 },
            );
        }
        break :samples text;
    };
}

const test_show_screen: Viewer.CommandCompletion = .{ .success = testRows(26, 49, "\n") ++ "$" };

fn expectShownKeyboard(pane: *Viewer.Pane) !void {
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    try testing.expect(!pane.stale);
    try expectScreen(pane, testRows(0, 24, "\n") ++ "R25", testRows(26, 49, "\n") ++ "$");
    try testing.expect(resize.cursorMatches(&pane.terminal_owner.terminal, 1, 24));
}

test "a client resize captures only the current window's zoomed pane and leaves hidden ones to a recapture" {
    inline for ([_]usize{ 2, 3 }) |count| {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        try testZoomedSplits(&viewer, count, 1);

        try viewer.setClientSize(.{ .columns = 50, .rows = 25 }, TestAcceptCaptures{ .panes = &.{2} });
        const actions = testCompleteResize(
            &viewer,
            testSplitSamples(count, false),
            testSplitSamples(count, true),
            &.{test_show_screen},
        );
        try expectNoRecapture(actions);
        try expectShownKeyboard(viewer.panes.get(2).?);
        for (0..count) |i| {
            try testing.expect(!viewer.panes.get(2 * i + 1).?.stale);
            if (i == 1) continue;
            const hidden = viewer.panes.get(2 * i).?;
            try testing.expect(hidden.stale);
            try testing.expectEqual(25, hidden.terminal_owner.terminal.rows);
        }

        for (0..count) |i| {
            if (i == 1) continue;
            var buffer: [32]u8 = undefined;
            const pause = try std.fmt.bufPrint(&buffer, "refresh-client -A '%{d}:pause'", .{2 * i});
            try testing.expect(testCommandWith(testSelectWindow(&viewer, i), pause) != null);
        }
    }
}

const test_resize_sample = "list-panes -s -F '#{pane_id};#{pane_width};#{pane_height};#{pane_left};#{pane_top};#{cursor_x};#{cursor_y};" ++
    "#{history_size};#{alternate_on};#{?#{||:#{&&:#{window_zoomed_flag},#{pane_active}},#{&&:#{pane_at_top}," ++
    "#{pane_at_left}}},#{window_layout};#{?window_zoomed_flag,#{window_visible_layout},},;}'";

/// Accepts only the client resize Remux sent before it captured screens.
const TestAcceptPlainResize = struct {
    pub fn submitClientResize(_: @This(), members: []const []const u8) !void {
        var wire: std.Io.Writer.Allocating = .init(testing.allocator);
        defer wire.deinit();
        try (Viewer.CommandGroup{ .members = members }).write(&wire.writer);
        try testing.expectEqualStrings(
            test_resize_sample ++ " ; refresh-client -C 50x25 ; " ++ test_resize_sample ++ "\n",
            wire.writer.buffered(),
        );
    }
};

test "a current top/bottom or single-pane window sends today's resize whatever the hidden windows are" {
    for ([_]usize{ 1, 2 }) |current| {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        viewer.state = .command_queue;
        viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
        try viewer.windows.append(testing.allocator, try testZoomedWindow(
            0,
            test_split_layouts[0],
            test_zoomed_layouts[0],
            false,
        ));
        try viewer.windows.append(testing.allocator, try testZoomedWindow(
            1,
            "b5e5,50x41,0,0[50x20,0,0,2,50x20,0,21,3]",
            test_zoomed_layouts[1],
            current == 1,
        ));
        try viewer.windows.append(testing.allocator, try testResizeWindow(2, test_zoomed_layouts[2], current == 2));
        _ = try testLivePane(&viewer, 1, 24, 41, "");
        _ = try testLivePane(&viewer, 3, 50, 20, "");
        for ([_]usize{ 0, 2, 4 }) |id| _ = try testLivePane(&viewer, id, 50, 41, testRows(0, 49, "\r\n"));

        try viewer.setClientSize(.{ .columns = 50, .rows = 25 }, TestAcceptPlainResize{});
        _ = testComplete(&viewer, testSplitSamples(1, false) ++
            "\n%2;50;41;0;0;0;40;10;0;b5e5,50x41,0,0[50x20,0,0,2,50x20,0,21,3];a99f,50x41,0,0,2" ++
            "\n%3;50;20;0;0;0;0;0;0;;\n%4;50;41;0;0;0;40;10;0;a9a1,50x41,0,0,4;");
        _ = testComplete(&viewer, "");
        const actions = testComplete(&viewer, testSplitSamples(1, true) ++
            "\n%2;50;25;0;0;0;24;26;0;ff71,50x25,0,0[50x12,0,0,2,50x12,0,13,3];b59f,50x25,0,0,2" ++
            "\n%3;50;12;0;0;0;0;0;0;;\n%4;50;25;0;0;0;24;26;0;b5a1,50x25,0,0,4;");
        try expectNoRecapture(actions);
        try testing.expect(viewer.resize_inflight == null);
        for ([_]usize{ 2, 4 }) |id| {
            const pane = viewer.panes.get(id).?;
            try testing.expect(!pane.stale);
            try expectScreen(pane, testRows(0, 24, "\n") ++ "R25", testRows(26, 48, "\n") ++ "R49");
        }
        try testing.expect(!viewer.panes.get(1).?.stale);
        try testing.expect(!viewer.panes.get(3).?.stale);

        // The hidden zoomed left/right pane is recaptured when it's shown.
        const hidden = viewer.panes.get(0).?;
        try testing.expect(hidden.stale);
        try testing.expectEqual(25, hidden.terminal_owner.terminal.rows);
        try testing.expect(testCommandWith(testSelectWindow(&viewer, 0), "refresh-client -A '%0:pause'") != null);
    }
}

/// Writes each group a resize submits, as it goes to tmux.
const TestResizeWire = struct {
    wire: *std.Io.Writer.Allocating,

    pub fn submitClientResize(self: @This(), members: []const []const u8) !void {
        try (Viewer.CommandGroup{ .members = members }).write(&self.wire.writer);
    }
};

const TestNoSubmit = struct {
    pub fn submitClientResize(_: @This(), _: []const []const u8) !void {
        return error.TestUnexpectedSubmit;
    }
};

/// A resize group around `middle`, as it goes to tmux.
inline fn testResizeLine(comptime middle: []const u8) []const u8 {
    return comptime test_resize_sample ++ " ; refresh-client -C " ++ middle ++ " ; " ++ test_resize_sample ++ "\n";
}

/// Windows 1, the current one, and 2, each with one 20-column pane of the
/// same id whose cursor is at (1,0).
fn testTwoWindows(viewer: *Viewer) !void {
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));
    try viewer.windows.append(testing.allocator, try testResizeWindow(2, "9edf,20x10,0,0,2", false));
    _ = try testResizePane(viewer, 1, 10, "a");
    _ = try testResizePane(viewer, 2, 10, "b");
}

/// `testTwoWindows`' samples: pane 1 then pane 2, at these rows.
const test_one_6 = "%1;20;6;0;0;1;0;0;0;f15e,20x6,0,0,1;\n";
const test_one_8 = "%1;20;8;0;0;1;0;0;0;f95e,20x8,0,0,1;\n";
const test_one_10 = "%1;20;10;0;0;1;0;0;0;9ede,20x10,0,0,1;\n";
const test_two_6 = "%2;20;6;0;0;1;0;0;0;f15f,20x6,0,0,2;";
const test_two_8 = "%2;20;8;0;0;1;0;0;0;f95f,20x8,0,0,2;";
const test_two_10 = "%2;20;10;0;0;1;0;0;0;9edf,20x10,0,0,2;";

/// Panes 1 and 2 are live, in place and at these rows.
fn expectTwoWindowRows(viewer: *const Viewer, rows: [2]size.CellCountInt) !void {
    for (rows, 1..) |expected, id| {
        const pane = viewer.panes.get(id).?;
        try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
        try testing.expect(!pane.stale);
        try testing.expectEqual(expected, pane.terminal_owner.terminal.rows);
    }
}

test "a window size is set, resized, moved and cleared, each in a sampled group" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try testTwoWindows(&viewer);
    var wire: std.Io.Writer.Allocating = .init(testing.allocator);
    defer wire.deinit();
    const submit: TestResizeWire = .{ .wire = &wire };

    try viewer.setWindowSize(1, .{ .columns = 20, .rows = 6 }, submit);
    try testing.expectEqualStrings(testResizeLine("@1:20x6"), wire.written());
    try expectNoRecapture(testCompleteResize(&viewer, test_one_10 ++ test_two_10, test_one_6 ++ test_two_10, &.{}));
    try expectTwoWindowRows(&viewer, .{ 6, 10 });

    wire.clearRetainingCapacity();
    try viewer.setWindowSize(1, .{ .columns = 20, .rows = 8 }, submit);
    try testing.expectEqualStrings(testResizeLine("@1:20x8"), wire.written());
    try expectNoRecapture(testCompleteResize(&viewer, test_one_6 ++ test_two_10, test_one_8 ++ test_two_10, &.{}));
    try expectTwoWindowRows(&viewer, .{ 8, 10 });

    // Another window: the first is cleared in the same write, each in a
    // group of its own, and each reply is followed in turn.
    wire.clearRetainingCapacity();
    try viewer.setWindowSize(2, .{ .columns = 20, .rows = 6 }, submit);
    try testing.expectEqualStrings(testResizeLine("@1:") ++ testResizeLine("@2:20x6"), wire.written());
    try expectNoRecapture(testCompleteResize(&viewer, test_one_8 ++ test_two_10, test_one_10 ++ test_two_10, &.{}));
    try expectTwoWindowRows(&viewer, .{ 10, 10 });
    try testing.expect(viewer.resize_inflight != null);
    try expectNoRecapture(testCompleteResize(&viewer, test_one_10 ++ test_two_10, test_one_10 ++ test_two_6, &.{}));
    try expectTwoWindowRows(&viewer, .{ 10, 6 });
    try testing.expectEqual(
        Viewer.WindowSize{ .window_id = 2, .size = .{ .columns = 20, .rows = 6 } },
        viewer.window_size_applied.?,
    );

    // The size tmux already has isn't sent again.
    wire.clearRetainingCapacity();
    try viewer.setWindowSize(2, .{ .columns = 20, .rows = 6 }, submit);
    try testing.expectEqualStrings("", wire.written());

    try viewer.clearWindowSize(submit);
    try testing.expectEqualStrings(testResizeLine("@2:"), wire.written());
    try expectNoCommand(testCompleteResize(&viewer, test_one_10 ++ test_two_6, test_one_10 ++ test_two_10, &.{}));
    try expectTwoWindowRows(&viewer, .{ 10, 10 });
    try testing.expect(viewer.window_size_applied == null);

    wire.clearRetainingCapacity();
    try viewer.clearWindowSize(submit);
    try testing.expectEqualStrings("", wire.written());
    try testing.expect(viewer.resize_inflight == null);
    try testing.expect(viewer.command_queue.empty());
}

test "a window size tmux refuses isn't sent again, and one asked for since still is" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try testTwoWindows(&viewer);
    var wire: std.Io.Writer.Allocating = .init(testing.allocator);
    defer wire.deinit();
    const submit: TestResizeWire = .{ .wire = &wire };

    try viewer.setWindowSize(1, .{ .columns = 20, .rows = 6 }, submit);
    _ = testComplete(&viewer, test_one_10 ++ test_two_10);
    _ = viewer.next(.{ .command_complete = .failure });
    try expectNoCommand(viewer.next(.{ .command_complete = .skipped }));
    try testing.expect(viewer.window_size_wanted == null);
    try testing.expect(viewer.resize_inflight == null);
    try expectTwoWindowRows(&viewer, .{ 10, 10 });

    wire.clearRetainingCapacity();
    try viewer.setWindowSize(1, .{ .columns = 20, .rows = 6 }, submit);
    try viewer.setWindowSize(1, .{ .columns = 20, .rows = 8 }, submit);
    try testing.expectEqualStrings(testResizeLine("@1:20x6"), wire.written());
    _ = testComplete(&viewer, test_one_10 ++ test_two_10);
    _ = viewer.next(.{ .command_complete = .failure });
    const after_refusal = viewer.next(.{ .command_complete = .skipped });
    try testing.expect(testCommandWith(after_refusal, "refresh-client -C @1:20x8") != null);
    try expectNoRecapture(testCompleteResize(&viewer, test_one_10 ++ test_two_10, test_one_8 ++ test_two_10, &.{}));
    try expectTwoWindowRows(&viewer, .{ 8, 10 });

    // A move whose clear is refused: its set still counts, and nothing
    // moves the size back.
    wire.clearRetainingCapacity();
    try viewer.setWindowSize(2, .{ .columns = 20, .rows = 6 }, submit);
    try testing.expectEqualStrings(testResizeLine("@1:") ++ testResizeLine("@2:20x6"), wire.written());
    _ = testComplete(&viewer, test_one_8 ++ test_two_10);
    _ = viewer.next(.{ .command_complete = .failure });
    _ = viewer.next(.{ .command_complete = .skipped });
    try expectNoCommand(testCompleteResize(&viewer, test_one_8 ++ test_two_10, test_one_8 ++ test_two_6, &.{}));
    try expectTwoWindowRows(&viewer, .{ 8, 6 });
    const moved: Viewer.WindowSize = .{ .window_id = 2, .size = .{ .columns = 20, .rows = 6 } };
    try testing.expectEqual(moved, viewer.window_size_applied.?);
    try testing.expectEqual(moved, viewer.window_size_wanted.?);
}

test "a window size asked for during a resize goes out after it, behind a pending client size" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try testTwoWindows(&viewer);

    try viewer.setClientSize(.{ .columns = 20, .rows = 10 }, TestAcceptResize{});
    try viewer.setClientSize(.{ .columns = 20, .rows = 8 }, TestNoSubmit{});
    try viewer.setWindowSize(1, .{ .columns = 20, .rows = 6 }, TestNoSubmit{});
    const unchanged = test_one_10 ++ test_two_10;
    const client = testCompleteResize(&viewer, unchanged, unchanged, &.{});
    try testing.expect(testCommandWith(client, "refresh-client -C 20x8") != null);
    try testing.expect(testCommandWith(client, "refresh-client -C @1:20x6") == null);

    const window = testCompleteResize(&viewer, unchanged, test_one_8 ++ test_two_8, &.{});
    try testing.expect(testCommandWith(window, "refresh-client -C @1:20x6") != null);
    try expectNoRecapture(testCompleteResize(&viewer, test_one_8 ++ test_two_8, test_one_6 ++ test_two_8, &.{}));
    try expectTwoWindowRows(&viewer, .{ 6, 8 });
}

test "a window size moved during a resize goes out after it in one write, and both groups watch for reordered output" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try testTwoWindows(&viewer);
    try viewer.setWindowSize(1, .{ .columns = 20, .rows = 6 }, TestAcceptResize{});
    _ = testCompleteResize(&viewer, test_one_10 ++ test_two_10, test_one_6 ++ test_two_10, &.{});

    try viewer.setClientSize(.{ .columns = 20, .rows = 10 }, TestAcceptResize{});
    try viewer.setWindowSize(2, .{ .columns = 20, .rows = 6 }, TestNoSubmit{});
    const client = testCompleteResize(&viewer, test_one_6 ++ test_two_10, test_one_6 ++ test_two_10, &.{});
    var wire: std.Io.Writer.Allocating = .init(testing.allocator);
    defer wire.deinit();
    for (client) |action| switch (action) {
        .command => |group| try group.write(&wire.writer),
        else => {},
    };
    try testing.expectEqualStrings(testResizeLine("@1:") ++ testResizeLine("@2:20x6"), wire.written());

    // Two panes print before either reply, so the set's reply may also
    // have passed output.
    testOutput(&viewer, 1, "\x1b[0m");
    testOutput(&viewer, 2, "\x1b[0m");
    _ = testCompleteResize(&viewer, test_one_6 ++ test_two_10, test_one_10 ++ test_two_10, &.{});
    _ = testCompleteResize(&viewer, test_one_10 ++ test_two_10, test_one_10 ++ test_two_6, &.{});
    const hidden = viewer.panes.get(2).?;
    try testing.expect(hidden.stale);
    try testing.expectEqual(6, hidden.terminal_owner.terminal.rows);
}

test "a window size needs tmux 3.3, a known window and both dimensions" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const window_size: Viewer.ClientSize = .{ .columns = 20, .rows = 6 };
    try testing.expectError(error.NotReady, viewer.setWindowSize(1, window_size, TestNoSubmit{}));
    try testing.expectError(error.NotReady, viewer.clearWindowSize(TestNoSubmit{}));

    // tmux's version hasn't been answered.
    viewer.state = .command_queue;
    try testing.expectError(error.NotReady, viewer.setWindowSize(1, window_size, TestNoSubmit{}));
    try testing.expectError(error.NotReady, viewer.clearWindowSize(TestNoSubmit{}));

    viewer.tmux_version = try testing.allocator.dupe(u8, "3.2a");
    try testing.expectError(error.Unsupported, viewer.setWindowSize(1, window_size, TestNoSubmit{}));
    try testing.expectError(error.Unsupported, viewer.clearWindowSize(TestNoSubmit{}));

    testing.allocator.free(viewer.tmux_version);
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.3");
    try testing.expectError(error.WindowUnknown, viewer.setWindowSize(1, window_size, TestNoSubmit{}));
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));
    _ = try testResizePane(&viewer, 1, 10, "a");
    try testing.expectError(error.InvalidInput, viewer.setWindowSize(1, .{ .columns = 0, .rows = 6 }, TestNoSubmit{}));
    try testing.expectError(error.InvalidInput, viewer.setWindowSize(1, .{ .columns = 20, .rows = 0 }, TestNoSubmit{}));
    try viewer.clearWindowSize(TestNoSubmit{});
    try viewer.setWindowSize(1, window_size, TestAcceptResize{});
    try testing.expect(viewer.resize_inflight != null);
}

test "after a session change the old session's window size is cleared by id, then a new one is set" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    try testAttach(&viewer, "3.5a", "$1 @0 1 %0 50 41 a99d,50x41,0,0,0 a99d,50x41,0,0,0 zero", testStateLine(0, 50, 41));
    try viewer.setWindowSize(0, .{ .columns = 50, .rows = 25 }, TestAcceptResize{});
    _ = testCompleteResize(&viewer, "%0;50;41;0;0;0;0;0;0;a99d,50x41,0,0,0;", "%0;50;25;0;0;0;0;0;0;b59d,50x25,0,0,0;", &.{});

    // `tmux switch-client` run in a pane moves the client to another
    // session, and tmux keeps window 0's size.
    _ = viewer.next(.{ .tmux = .{ .session_changed = .{ .id = 2, .name = "other" } } });
    const listed = testComplete(&viewer, "$2 @1 1 %1 50 41 a99e,50x41,0,0,1 a99e,50x41,0,0,1 one");
    try testing.expect(testCommandWith(listed, "refresh-client -C @0:") != null);

    // A size for the new session's window waits for the clear.
    try viewer.setWindowSize(1, .{ .columns = 50, .rows = 25 }, TestNoSubmit{});
    _ = testComplete(&viewer, testStateLine(1, 50, 41));
    for (0..4) |_| _ = testComplete(&viewer, "");
    const sample = "%1;50;41;0;0;0;0;0;0;a99e,50x41,0,0,1;";
    const cleared = testCompleteResize(&viewer, sample, sample, &.{});
    try testing.expect(testCommandWith(cleared, "refresh-client -C @1:50x25") != null);
    try testing.expect(viewer.window_size_applied == null);
}

test "a one-pane window on the alternate screen follows a window size set and cleared without a recapture" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(0, test_zoomed_layouts[0], true));
    const pane = try testLivePane(&viewer, 0, 50, 41, testRows(0, 49, "\r\n") ++ "\x1b[?1049h\x1b[HALT");
    const tall = "%0;50;41;0;0;3;0;10;1;a99d,50x41,0,0,0;";
    const short = "%0;50;25;0;0;3;0;10;1;b59d,50x25,0,0,0;";

    try viewer.setWindowSize(0, .{ .columns = 50, .rows = 25 }, TestAcceptResize{});
    try expectNoRecapture(testCompleteResize(&viewer, tall, short, &.{}));
    try testing.expect(!pane.stale);
    try testing.expectEqual(25, pane.terminal_owner.terminal.rows);
    try expectScreen(pane, "", "ALT");

    try viewer.clearWindowSize(TestAcceptResize{});
    try expectNoRecapture(testCompleteResize(&viewer, short, tall, &.{}));
    try testing.expect(!pane.stale);
    try testing.expectEqual(41, pane.terminal_owner.terminal.rows);
    try expectScreen(pane, "", "ALT");
    try testing.expect(resize.cursorMatches(&pane.terminal_owner.terminal, 3, 0));
}

fn testCell(pane: *Viewer.Pane, x: size.CellCountInt, y: size.CellCountInt) @import("../../terminal/PageList.zig").Pin {
    return pane.terminal_owner.terminal.screens.active.pages.pin(.{ .active = .{ .x = x, .y = y } }).?;
}

fn expectCellChar(pane: *Viewer.Pane, x: size.CellCountInt, y: size.CellCountInt, expected: u21) !void {
    try testing.expectEqual(expected, testCell(pane, x, y).rowAndCell().cell.codepoint());
}

/// The cell's hyperlink URI and explicit id, or null if it has none.
fn expectCellLink(
    pane: *Viewer.Pane,
    x: size.CellCountInt,
    y: size.CellCountInt,
    expected: ?struct { uri: []const u8, id: []const u8 = "" },
) !void {
    const pin = testCell(pane, x, y);
    const cell = pin.rowAndCell().cell;
    const page = pin.node.page();
    const id = page.lookupHyperlink(cell) orelse {
        try testing.expect(expected == null);
        return;
    };
    const want = expected orelse return error.TestUnexpectedHyperlink;
    const link = page.hyperlink_set.get(page.memory, id);
    try testing.expectEqualStrings(want.uri, link.uri.slice(page.memory));
    switch (link.id) {
        .explicit => |explicit| try testing.expectEqualStrings(want.id, explicit.slice(page.memory)),
        .implicit => try testing.expectEqualStrings(want.id, ""),
    }
}

fn expectCellForeground(pane: *Viewer.Pane, x: size.CellCountInt, y: size.CellCountInt, palette: u8) !void {
    const pin = testCell(pane, x, y);
    try testing.expectEqual(
        @as(@import("../../terminal/style.zig").Style.Color, .{ .palette = palette }),
        pin.style(pin.rowAndCell().cell).fg_color,
    );
}

/// A detour of pane 0 with the program's state set by `bytes`, drawing
/// `screen` as tmux's screen; the cursor ends at (1,24).
fn testDetourWith(viewer: *Viewer, bytes: []const u8, screen: []const u8) !*Viewer.Pane {
    const pane = try testZoomedSplit(viewer, "3.5a", 41);
    pane.stream.nextSlice(bytes);
    try viewer.setClientSize(.{ .columns = 50, .rows = 25 }, TestAcceptCaptures{ .panes = &.{0} });
    _ = testCompleteResize(viewer, test_show_before, test_show_after, &.{.{ .success = screen }});
    try testing.expect(!pane.stale);
    try testing.expect(resize.cursorMatches(&pane.terminal_owner.terminal, 1, 24));
    return pane;
}

/// Recapture pane 1 (20x3) with the program's state set by `bytes`, drawing
/// `screen` as tmux's screen; the cursor ends at (3,0).
fn testRecaptureWith(viewer: *Viewer, bytes: []const u8, screen: []const u8) !*Viewer.Pane {
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));
    const pane = try testResizePane(viewer, 1, 3, bytes);
    try viewer.refreshPane(1, TestAcceptPause{});
    _ = testComplete(viewer, "");
    _ = testComplete(viewer, "%1;20;3;0;0;off;3;0;1;block;;0;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;2;;VT10x;zsh;/tmp");
    for ([_][]const u8{ "", "", screen, "", "" }) |reply| _ = testComplete(viewer, reply);
    try testing.expectEqual(Viewer.Pane.Phase.live, pane.phase);
    return pane;
}

/// G1 is DEC line drawing and shifted in, as ncurses programs leave it.
const test_dec_graphics = "\x1b)0\x0e";
const test_open_link = "\x1b]8;id=prog;https://prog.example\x1b\\";
const test_linked_screen = "A\x1b]8;;https://cap.example\x1b\\B\x1b]8;;\x1b\\C";

test "a detour draws tmux's screen in its own character set and keeps the program's" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testDetourWith(&viewer, test_dec_graphics, "qqq");
    for (0..3) |x| try expectCellChar(pane, @intCast(x), 0, 'q');
    testOutput(&viewer, 0, "q");
    try expectCellChar(pane, 1, 24, 0x2500);
}

test "a recapture draws tmux's screen in its own character set and keeps the program's" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testRecaptureWith(&viewer, test_dec_graphics, "qqq");
    for (0..3) |x| try expectCellChar(pane, @intCast(x), 0, 'q');
    testOutput(&viewer, 1, "q");
    try expectCellChar(pane, 3, 0, 0x2500);
}

test "a detour draws tmux's screen with its own links and keeps the program's open link" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testDetourWith(&viewer, test_open_link, test_linked_screen);
    try expectCellLink(pane, 0, 0, null);
    try expectCellLink(pane, 1, 0, .{ .uri = "https://cap.example" });
    try expectCellLink(pane, 2, 0, null);
    testOutput(&viewer, 0, "D");
    try expectCellLink(pane, 1, 24, .{ .uri = "https://prog.example", .id = "prog" });
}

test "a recapture draws tmux's screen with its own links and keeps the program's open link" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    const pane = try testRecaptureWith(&viewer, test_open_link, test_linked_screen);
    try expectCellLink(pane, 0, 0, null);
    try expectCellLink(pane, 1, 0, .{ .uri = "https://cap.example" });
    try expectCellLink(pane, 2, 0, null);
    testOutput(&viewer, 1, "D");
    try expectCellLink(pane, 3, 0, .{ .uri = "https://prog.example", .id = "prog" });
}

test "a recapture on the alternate screen draws the normal screen without the program's state and keeps it" {
    var viewer = try Viewer.init(testing.io, testing.allocator, .{});
    defer viewer.deinit();
    viewer.state = .command_queue;
    viewer.tmux_version = try testing.allocator.dupe(u8, "3.5a");
    try viewer.windows.append(testing.allocator, try testResizeWindow(1, "9ede,20x10,0,0,1", true));
    const pane = try testResizePane(&viewer, 1, 3, "\x1b[?1049h" ++ test_dec_graphics ++ test_open_link ++ "\x1b[31m");
    try viewer.refreshPane(1, TestAcceptPause{});
    _ = testComplete(&viewer, "");

    // The normal screen tmux kept is replayed on the other screen, then the
    // alternate screen.
    for ([_][]const u8{ test_alternate_state, "", "qqq" ++ test_linked_screen, "ALT", "", "" }) |reply| {
        _ = testComplete(&viewer, reply);
    }
    const t = &pane.terminal_owner.terminal;
    try testing.expectEqual(ScreenSet.Key.alternate, t.screens.active_key);
    const primary = t.screens.get(.primary).?;
    for ("qqqA", 0..) |c, x| {
        const pin = primary.pages.pin(.{ .active = .{ .x = @intCast(x), .y = 0 } }).?;
        try testing.expectEqual(@as(u21, c), pin.rowAndCell().cell.codepoint());
        try testing.expect(!pin.rowAndCell().cell.hyperlink);
    }

    testOutput(&viewer, 1, "q");
    try expectCellChar(pane, 0, 0, 0x2500);
    try expectCellLink(pane, 0, 0, .{ .uri = "https://prog.example", .id = "prog" });
    try expectCellForeground(pane, 0, 0, 1);
}

test "a detour and a recapture keep the program's pen" {
    {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        const pane = try testDetourWith(&viewer, "\x1b[31m", "\x1b[32mX");
        try expectCellForeground(pane, 0, 0, 2);
        testOutput(&viewer, 0, "Y");
        try expectCellForeground(pane, 1, 24, 1);
    }
    {
        var viewer = try Viewer.init(testing.io, testing.allocator, .{});
        defer viewer.deinit();
        const pane = try testRecaptureWith(&viewer, "\x1b[31m", "\x1b[32mX");
        try expectCellForeground(pane, 0, 0, 2);
        testOutput(&viewer, 1, "Y");
        try expectCellForeground(pane, 3, 0, 1);
    }
}
