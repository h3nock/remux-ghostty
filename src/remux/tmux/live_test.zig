//! The tmux client against a real tmux. Each test is skipped unless the
//! environment names what it needs, starts its own tmux server on a private
//! socket, and kills it afterwards, also on failure.
//!
//! Each needs:
//!
//! - REMUX_TMUX_LIVE_BIN: the tmux binary, or a program that takes tmux's
//!   arguments and runs one, in a container say.
//!
//! Resizes and pastes also need:
//!
//! - REMUX_TMUX_LIVE_DIR: a directory for the files the panes' programs
//!   write, at the same path for those programs as for the test.
//!
//! Resizes: after every client resize, each zoomed pane's mirror must equal
//! tmux's pane, fetched through the same control connection. A pane that
//! falls back to a recapture isn't a failure; a mirror that differs from
//! tmux is, and is reported. It also needs:
//!
//! - REMUX_TMUX_LIVE_GEN: the content generator, run in each pane as
//!   `python3 -I <gen> <mode> <seed> <donefile>`; it writes its content,
//!   creates the done file and idles.
//! - REMUX_TMUX_LIVE_REPORT: the path of the report it writes.
//!
//! Pastes: a paste and the Enter after it, written together, must reach the
//! pane and the panes tmux copies its input to as the paste and then the
//! Enter, every command after them must get its own reply, and the server
//! must still be there. Each scenario has a server of its own. It also
//! needs:
//!
//! - REMUX_TMUX_LIVE_PASTE_REPORT: the path of the report it writes, with
//!   the commands the client wrote and the bytes each pane's program read.
//!
//! Window sizes: the client sizes one window, moves the size to other
//! windows and clears it. After each step tmux must show only the sized
//! window at its own size, every pane's mirror must equal tmux's pane, and
//! a one-pane window on the alternate screen must follow without a
//! recapture. From tmux 3.3. It also needs:
//!
//! - REMUX_TMUX_LIVE_WINDOW_SIZE_REPORT: the path of the report it writes.
//!
//! Pane sizes: tmux gives a pane fewer rows or columns than its layout cell
//! for a pane status line or a scrollbar. Another client splits, zooms and
//! rearranges the window and a pane's program switches screens. After each
//! step every shown pane's mirror must have tmux's size once tmux is quiet.
//! The report also says whether it had that size when the client first
//! published the change, and what the client wrote. The last steps are ones
//! tmux notifies no layout change for (an option set while attached, a pane
//! in copy mode); from tmux 3.2 the client hears of those through a pane
//! size subscription. It also needs:
//!
//! - REMUX_TMUX_LIVE_PANE_SIZE_REPORT: the path of the report it writes.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const ControlClient = @import("client.zig").ControlClient;
const Viewer = @import("viewer.zig").Viewer;
const CommandToken = @import("channel.zig").CommandToken;
const resize = @import("resize.zig");
const Screen = @import("../../terminal/Screen.zig");
const formatter = @import("../../terminal/formatter.zig");

const modes = [_][]const u8{
    "plain", "styled", "bars", "midcursor", "cleared", "cleared3", "region", "alt", "tui", "limit",
};

/// Client heights after attaching at 50x41: the keyboard shows and hides,
/// and a few other sizes.
const heights = [_]u16{ 25, 41, 25, 41, 33, 41, 60, 41, 12, 25, 41 };

const Kind = enum { left_right, top_bottom, single };

const Live = struct {
    bin: []const u8,
    gen: []const u8,
    dir: []const u8,
    socket: []const u8,
    env: std.process.Environ.Map,
    report: std.Io.File,
    runs: usize = 0,
    mismatches: usize = 0,
    errors: usize = 0,

    /// REMUX_TMUX_LIVE_MODES, if set, picks the modes run, comma-separated,
    /// and REMUX_TMUX_LIVE_WINDOWS the window count.
    modes: ?[]const u8 = null,
    windows: ?usize = null,

    fn wants(self: *const Live, mode: []const u8) bool {
        const names = self.modes orelse return true;
        var it = std.mem.splitScalar(u8, names, ',');
        while (it.next()) |name| if (std.mem.eql(u8, name, mode)) return true;
        return false;
    }

    /// Run one session, reporting a run that couldn't finish.
    fn run(self: *Live, version: []const u8, kind: Kind, windows: usize, mode: []const u8, seed: u64) !Counts {
        if (self.windows) |only| if (only != windows) return .{};
        return liveRun(self, version, kind, windows, mode, seed) catch |err| {
            self.errors += 1;
            try self.print("ERROR {s} {s} windows={d} {s} seed={d}: {s}", .{
                version, @tagName(kind), windows, mode, seed, @errorName(err),
            });
            return .{};
        };
    }

    fn tmux(self: *Live, args: []const []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.appendSlice(testing.allocator, &.{ self.bin, "-L", self.socket, "-f", "/dev/null" });
        try argv.appendSlice(testing.allocator, args);
        const result = try std.process.run(testing.allocator, testing.io, .{
            .argv = argv.items,
            .environ_map = &self.env,
        });
        testing.allocator.free(result.stdout);
        testing.allocator.free(result.stderr);
    }

    /// What a tmux command prints, trimmed. The caller frees it.
    fn output(self: *Live, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.appendSlice(testing.allocator, &.{ self.bin, "-L", self.socket, "-f", "/dev/null" });
        try argv.appendSlice(testing.allocator, args);
        const result = try std.process.run(testing.allocator, testing.io, .{
            .argv = argv.items,
            .environ_map = &self.env,
        });
        defer testing.allocator.free(result.stdout);
        testing.allocator.free(result.stderr);
        return testing.allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
    }

    fn print(self: *Live, comptime fmt: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(testing.allocator, fmt ++ "\n", args);
        defer testing.allocator.free(text);
        try self.report.writeStreamingAll(testing.io, text);
    }
};

const Counts = struct {
    resizes: usize = 0,
    pane_steps: usize = 0,
    fast: usize = 0,
    fallback: usize = 0,
    captured: usize = 0,
    bytes: usize = 0,

    /// Panes that differ from tmux right after attaching, and pane-steps
    /// that differ after a resize, on a pane that already differed at
    /// attach or on one that didn't.
    attach_mismatches: usize = 0,
    inherited_mismatches: usize = 0,
    new_mismatches: usize = 0,
};

/// One attached control client and the panes it compares.
const Run = struct {
    live: *Live,
    child: std.process.Child,
    client: ControlClient,
    buffer: []u8,

    /// Zoomed in the first windows callback, as the app does at attach.
    zoom: []const usize,
    zoomed: bool = false,

    /// Host commands not yet answered.
    pending: usize = 0,
    failure: ?anyerror = null,
    exited: bool = false,
    received: usize = 0,

    /// Panes the client started recapturing, and panes whose screen a
    /// resize group captured, since the last reset.
    recaptured: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,
    captured: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,

    /// The comparison of one pane in flight, and the history rows asked for.
    pane: usize = 0,
    requested: usize = 0,
    state_token: ?CommandToken = null,
    capture_token: ?CommandToken = null,
    state: std.ArrayList(u8) = .empty,
    label: []const u8 = "",
    mismatched: bool = false,

    fn deinit(self: *Run) void {
        self.state.deinit(testing.allocator);
        self.recaptured.deinit(testing.allocator);
        self.captured.deinit(testing.allocator);
        self.client.deinit();
        testing.allocator.free(self.buffer);
    }

    pub fn controlClientAction(self: *Run, action: ControlClient.Action) void {
        self.handle(action) catch |err| {
            if (self.failure == null) self.failure = err;
        };
    }

    fn handle(self: *Run, action: ControlClient.Action) !void {
        switch (action) {
            .exit => self.exited = true,
            .windows => if (!self.zoomed) {
                self.zoomed = true;
                for (self.zoom) |id| try self.command("resize-pane -Z -t %{d}", .{id});
            },
            .command_complete => |completion| {
                self.pending -= 1;
                const body = switch (completion.result) {
                    .success => |body| body,
                    else => return error.TmuxCommandFailed,
                };
                if (completion.token == self.state_token) {
                    self.state.clearRetainingCapacity();
                    try self.state.appendSlice(testing.allocator, body);
                } else if (completion.token == self.capture_token) {
                    try self.compare(body);
                }
            },
            .pane_changed, .input_failed => {},
        }
    }

    fn command(self: *Run, comptime fmt: []const u8, args: anytype) !void {
        var buffer: [256]u8 = undefined;
        _ = try self.client.enqueueCommand(try std.fmt.bufPrint(&buffer, fmt, args));
        self.pending += 1;
    }

    /// Send what the client queued, noting the recaptures and the screens
    /// its resize groups capture.
    fn flush(self: *Run) !void {
        const out = self.client.outboundBytes();
        if (out.len == 0) return;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            const resize_group = std.mem.indexOf(u8, line, "refresh-client -C ") != null;
            var members = std.mem.splitSequence(u8, line, " ; ");
            while (members.next()) |member| {
                // A recapture: paused first from tmux 3.2, its state taken at
                // once on tmux 3.1.
                if (std.mem.startsWith(u8, member, "refresh-client -A '%") and
                    std.mem.endsWith(u8, member, ":pause'"))
                {
                    try self.recaptured.put(testing.allocator, paneId(member), {});
                } else if (std.mem.startsWith(u8, member, "display-message -p -t %") and
                    std.mem.indexOf(u8, member, " -F '") != null)
                {
                    try self.recaptured.put(testing.allocator, paneId(member), {});
                } else if (resize_group and std.mem.startsWith(u8, member, "capture-pane -p -e -N -q -t %") or
                    resize_group and std.mem.startsWith(u8, member, "capture-pane -p -N -q -t %"))
                {
                    try self.captured.put(testing.allocator, paneId(member), {});
                }
            }
        }
        try self.child.stdin.?.writeStreamingAll(testing.io, out);
        try self.client.consumeOutbound(out.len);
    }

    fn paneId(member: []const u8) usize {
        const start = std.mem.indexOfScalar(u8, member, '%').? + 1;
        var end = start;
        while (end < member.len and std.ascii.isDigit(member[end])) end += 1;
        return std.fmt.parseInt(usize, member[start..end], 10) catch unreachable;
    }

    /// Feed what tmux sends within `timeout_ms`. False if it sent nothing.
    fn pump(self: *Run, timeout_ms: i32) !bool {
        try self.flush();
        var fds = [_]std.posix.pollfd{.{
            .fd = self.child.stdout.?.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try std.posix.poll(&fds, timeout_ms) == 0) return false;
        const len = try std.posix.read(fds[0].fd, self.buffer);
        if (len == 0) return error.TmuxClosed;
        self.received += len;
        try self.client.feed(self.buffer[0..len], self);
        if (self.failure) |err| return err;
        if (self.exited) return error.TmuxExited;
        try self.flush();
        return true;
    }

    /// Nothing in flight: every command answered and every pane live.
    fn idle(self: *Run) bool {
        const viewer = &self.client.viewer;
        if (self.pending != 0) return false;
        if (viewer.sent_command_count != 0 or !viewer.command_queue.empty()) return false;
        if (viewer.resize_inflight != null or viewer.resize_pending != null) return false;
        for (viewer.panes.values()) |pane| if (pane.phase != .live) return false;
        return self.client.outboundBytes().len == 0;
    }

    /// Wait until nothing is in flight and tmux has been quiet for a while,
    /// so its layout notifications and a program's repaint have arrived.
    fn settle(self: *Run) !void {
        for (0..2000) |_| {
            if (try self.pump(50)) continue;
            if (!self.idle()) continue;
            if (!try self.pump(250)) return;
        }
        return error.TmuxDidNotSettle;
    }

    /// Compare one pane's mirror with tmux's pane, fetched in one command
    /// line: its state, then every history row the mirror holds and the
    /// screen.
    fn check(self: *Run, pane_id: usize, label: []const u8) !void {
        const pane = self.client.viewer.panes.get(pane_id).?;
        const owner = pane.terminal_owner;
        const history = history: {
            owner.mutex.lockUncancelable(owner.terminal.io());
            defer owner.mutex.unlock(owner.terminal.io());
            break :history resize.localHistory(&owner.terminal);
        };

        var state_buffer: [160]u8 = undefined;
        var capture_buffer: [96]u8 = undefined;
        const members = [_][]const u8{
            try std.fmt.bufPrint(&state_buffer, "display-message -p -t %{d} " ++
                "'#{{pane_width}};#{{pane_height}};#{{cursor_x}};#{{cursor_y}};#{{history_size}};#{{alternate_on}}'", .{pane_id}),
            if (history == 0)
                try std.fmt.bufPrint(&capture_buffer, "capture-pane -p -N -q -S 0 -E - -t %{d}", .{pane_id})
            else
                try std.fmt.bufPrint(&capture_buffer, "capture-pane -p -N -q -S -{d} -E - -t %{d}", .{ history, pane_id }),
        };
        var tokens: [2]CommandToken = undefined;
        try self.client.enqueueCommandGroup(&members, &tokens);
        self.pending += 2;
        self.pane = pane_id;
        self.requested = history;
        self.state_token = tokens[0];
        self.capture_token = tokens[1];
        self.label = label;
        self.mismatched = false;
        for (0..2000) |_| {
            if (self.pending == 0) break;
            _ = try self.pump(50);
        } else return error.TmuxDidNotAnswer;
        self.state_token = null;
        self.capture_token = null;
    }

    /// Runs as tmux's capture arrives, before any later output reaches the
    /// mirror.
    fn compare(self: *Run, capture: []const u8) !void {
        var fields = std.mem.splitScalar(u8, std.mem.trim(u8, self.state.items, " \r\n"), ';');
        var values: [6]usize = undefined;
        for (&values) |*value| value.* = try std.fmt.parseInt(usize, fields.next() orelse return error.BadState, 10);
        const width, const height, const cursor_x, const cursor_y, const tmux_history, const alternate = values;

        // The control parser drops a reply's trailing newlines, so trailing
        // blank rows are missing from it.
        const captured_history = @min(self.requested, tmux_history);
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(testing.allocator);
        var it = std.mem.splitScalar(u8, capture, '\n');
        while (it.next()) |line| try lines.append(testing.allocator, std.mem.trimEnd(u8, line, " "));
        if (lines.items.len > captured_history + height) {
            return self.mismatch("capture has {d} rows for {d} history rows and a {d}-row screen", .{
                lines.items.len, captured_history, height,
            });
        }
        while (lines.items.len < captured_history + height) try lines.append(testing.allocator, "");

        const owner = self.client.viewer.panes.get(self.pane).?.terminal_owner;
        owner.mutex.lockUncancelable(owner.terminal.io());
        defer owner.mutex.unlock(owner.terminal.io());
        const t = &owner.terminal;
        const screen = t.screens.active;
        if (t.cols != width or t.rows != height) {
            return self.mismatch("mirror {d}x{d}, tmux {d}x{d}", .{ t.cols, t.rows, width, height });
        }
        if ((t.screens.active_key == .alternate) != (alternate == 1)) {
            return self.mismatch("alternate screen: tmux {d}", .{alternate});
        }

        var differing: usize = 0;
        for (0..height) |y| {
            const row = try rowText(screen, .{ .active = .{ .y = @intCast(y) } });
            defer testing.allocator.free(row);
            const expected = lines.items[captured_history + y];
            if (std.mem.eql(u8, row, expected)) continue;
            differing += 1;
            if (differing <= 3) try self.mismatch("screen row {d}: mirror '{s}' tmux '{s}'", .{ y, row, expected });
        }
        if (!resize.cursorMatches(t, cursor_x, cursor_y)) {
            try self.mismatch("cursor: mirror ({d},{d}) tmux ({d},{d})", .{
                screen.cursor.x, screen.cursor.y, cursor_x, cursor_y,
            });
        }
        if (alternate == 1) return;

        const mirror_history = resize.localHistory(t);
        if (mirror_history > tmux_history) {
            try self.mismatch("mirror holds {d} history rows, tmux {d}", .{ mirror_history, tmux_history });
        }
        const compared = @min(mirror_history, captured_history);
        differing = 0;
        for (0..compared) |j| {
            const y = mirror_history - compared + j;
            const row = try rowText(screen, .{ .history = .{ .y = @intCast(y) } });
            defer testing.allocator.free(row);
            const expected = lines.items[captured_history - compared + j];
            if (std.mem.eql(u8, row, expected)) continue;
            differing += 1;
            if (differing <= 3) try self.mismatch("history row {d} of {d} (tmux {d}, {d} captured, " ++
                "tmux's newest '{s}'): mirror '{s}' tmux '{s}'", .{
                y,                                 mirror_history, tmux_history, captured_history,
                lines.items[captured_history - 1], row,            expected,
            });
        }
    }

    fn mismatch(self: *Run, comptime fmt: []const u8, args: anytype) !void {
        if (!self.mismatched) self.live.mismatches += 1;
        self.mismatched = true;
        try self.live.print("MISMATCH {s} pane %{d}: " ++ fmt, .{ self.label, self.pane } ++ args);
    }
};

/// One row's text, without trailing blanks.
fn rowText(screen: *const Screen, pt: @import("../../terminal/point.zig").Point) ![]u8 {
    const start = screen.pages.pin(pt).?;
    var end = start;
    end.x = screen.pages.cols - 1;
    var f: formatter.PageListFormatter = .init(&screen.pages, .plain);
    f.top_left = start;
    f.bottom_right = end;
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer builder.deinit();
    try f.format(&builder.writer);
    const text = try builder.toOwnedSlice();
    const trimmed = std.mem.trimEnd(u8, text, " ");
    if (trimmed.len == text.len) return text;
    defer testing.allocator.free(text);
    return testing.allocator.dupe(u8, trimmed);
}

/// Start `windows` windows of `kind`, the generator in each one's first
/// pane, attach the client, then resize it through `heights`, comparing
/// every generator pane after each resize.
fn liveRun(live: *Live, version: []const u8, kind: Kind, windows: usize, mode: []const u8, seed: u64) !Counts {
    live.runs += 1;
    try live.tmux(&.{"kill-server"});
    defer live.tmux(&.{"kill-server"}) catch {};

    var done_paths: std.ArrayList([]u8) = .empty;
    defer {
        for (done_paths.items) |path| testing.allocator.free(path);
        done_paths.deinit(testing.allocator);
    }
    for (0..windows) |i| {
        const done = try std.fmt.allocPrint(testing.allocator, "{s}/live-{d}-{d}-{d}.done", .{
            live.dir, std.c.getpid(), live.runs, i,
        });
        try done_paths.append(testing.allocator, done);
        const gen = try std.fmt.allocPrint(testing.allocator, "python3 -I {s} {s} {d} {s}", .{ live.gen, mode, seed + i, done });
        defer testing.allocator.free(gen);
        var target_buffer: [16]u8 = undefined;
        const target = try std.fmt.bufPrint(&target_buffer, "s:{d}", .{i});
        if (i == 0) {
            try live.tmux(&.{ "new-session", "-d", "-s", "s", "-x", "50", "-y", "41", gen });
        } else {
            try live.tmux(&.{ "new-window", "-d", "-t", target, gen });
        }
        switch (kind) {
            .left_right => try live.tmux(&.{ "split-window", "-d", "-h", "-t", target, "sleep 100000" }),
            .top_bottom => try live.tmux(&.{ "split-window", "-d", "-v", "-t", target, "sleep 100000" }),
            .single => {},
        }
    }
    for (done_paths.items) |done| {
        for (0..400) |_| {
            if (std.Io.Dir.accessAbsolute(testing.io, done, .{})) |_| break else |_| {}
            var none: [0]std.posix.pollfd = .{};
            _ = try std.posix.poll(&none, 25);
        } else return error.GeneratorDidNotFinish;
    }

    // The generator panes, which the app zooms at attach.
    var panes: [8]usize = undefined;
    for (0..windows) |i| panes[i] = if (kind == .single) i else 2 * i;
    const generators = panes[0..windows];

    var run: Run = .{
        .live = live,
        .child = try std.process.spawn(testing.io, .{
            .argv = &.{ live.bin, "-L", live.socket, "-f", "/dev/null", "-C", "attach", "-t", "s" },
            .environ_map = &live.env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }),
        .client = undefined,
        .buffer = undefined,
        .zoom = if (kind == .single) &.{} else generators,
    };
    defer run.child.kill(testing.io);
    run.buffer = try testing.allocator.alloc(u8, 1 << 16);
    run.client = ControlClient.init(testing.io, testing.allocator, .{
        .max_scrollback = 10_000,
        .history_line_limit = 2_000,
        .initial_client_size = .{ .columns = 50, .rows = 41 },
    }) catch |err| {
        testing.allocator.free(run.buffer);
        return err;
    };
    defer run.deinit();

    var label_buffer: [128]u8 = undefined;
    const name = try std.fmt.bufPrint(&label_buffer, "{s} {s} windows={d} {s} seed={d}", .{
        version, @tagName(kind), windows, mode, seed,
    });

    // Attach, every split window zoomed in one batch with the hydration.
    try run.settle();
    var stale_at_attach: usize = 0;
    for (run.client.viewer.panes.values()) |pane| stale_at_attach += @intFromBool(pane.stale);
    const recaptured_at_attach = run.recaptured.count();
    run.recaptured.clearRetainingCapacity();
    for (0..windows) |i| {
        try run.command("select-window -t s:{d}", .{i});
        try run.settle();
    }
    if (windows > 1) {
        try run.command("select-window -t s:0", .{});
        try run.settle();
    }
    const recaptured_on_select = run.recaptured.count();
    var counts: Counts = .{};
    var differed_at_attach: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
    defer differed_at_attach.deinit(testing.allocator);
    for (generators) |id| {
        try run.check(id, name);
        if (!run.mismatched) continue;
        counts.attach_mismatches += 1;
        try differed_at_attach.put(testing.allocator, id, {});
    }

    for (heights, 0..) |rows, step| {
        run.recaptured.clearRetainingCapacity();
        run.captured.clearRetainingCapacity();
        run.received = 0;
        try run.client.setClientSize(.{ .columns = 50, .rows = rows });
        try run.settle();
        counts.resizes += 1;
        counts.bytes += run.received;

        for (generators) |id| {
            counts.pane_steps += 1;
            counts.captured += @intFromBool(run.captured.contains(id));
            const pane = run.client.viewer.panes.get(id).?;
            if (run.recaptured.contains(id) or pane.stale) {
                counts.fallback += 1;
                // A hidden window's stale pane is recaptured when it's
                // shown; recapture it now to keep comparing it.
                if (pane.stale) {
                    try run.client.refreshPane(id);
                    try run.settle();
                }
            } else counts.fast += 1;
        }

        var step_label_buffer: [160]u8 = undefined;
        const step_label = try std.fmt.bufPrint(&step_label_buffer, "{s} step={d} rows={d}", .{ name, step, rows });
        for (generators) |id| {
            try run.check(id, step_label);
            if (!run.mismatched) continue;
            if (differed_at_attach.contains(id)) {
                counts.inherited_mismatches += 1;
            } else counts.new_mismatches += 1;
        }
    }

    try live.print("{s}: attach stale={d} recaptured={d} select recaptured={d} differing={d}; resizes={d} " ++
        "pane-steps={d} fast={d} fallback={d} captured={d} differing inherited={d} new={d} bytes/resize={d}", .{
        name,                          stale_at_attach, recaptured_at_attach,        recaptured_on_select,
        counts.attach_mismatches,      counts.resizes,  counts.pane_steps,           counts.fast,
        counts.fallback,               counts.captured, counts.inherited_mismatches, counts.new_mismatches,
        counts.bytes / counts.resizes,
    });
    return counts;
}

fn env(name: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

test "tmux client mirrors equal a real tmux across client resizes" {
    const bin = env("REMUX_TMUX_LIVE_BIN") orelse return error.SkipZigTest;
    const gen = env("REMUX_TMUX_LIVE_GEN") orelse return error.SkipZigTest;
    const dir = env("REMUX_TMUX_LIVE_DIR") orelse return error.SkipZigTest;
    const report_path = env("REMUX_TMUX_LIVE_REPORT") orelse return error.SkipZigTest;

    var socket_buffer: [64]u8 = undefined;
    var live: Live = .{
        .bin = bin,
        .gen = gen,
        .dir = dir,
        .socket = try std.fmt.bufPrint(&socket_buffer, "remux-forkfix-live-{d}", .{std.c.getpid()}),
        .env = .init(testing.allocator),
        .report = try std.Io.Dir.createFileAbsolute(testing.io, report_path, .{}),
        .modes = env("REMUX_TMUX_LIVE_MODES"),
        .windows = if (env("REMUX_TMUX_LIVE_WINDOWS")) |text| try std.fmt.parseInt(usize, text, 10) else null,
    };
    defer live.env.deinit();
    defer live.report.close(testing.io);
    try live.env.put("PATH", "/usr/bin:/bin");
    try live.env.put("HOME", env("HOME") orelse "/");
    try live.env.put("TERM", "xterm-256color");
    try live.env.put("LANG", "en_US.UTF-8");
    try live.env.put("SHELL", "/bin/sh");

    const version_result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ bin, "-V" } });
    defer testing.allocator.free(version_result.stdout);
    defer testing.allocator.free(version_result.stderr);
    const version = std.mem.trim(u8, version_result.stdout, " \r\n");
    try live.print("== {s}", .{version});

    const seeds = [_]u64{ 11, 2024, 90001 };
    var totals = [_]Counts{.{}} ** 3;
    for (modes) |mode| {
        if (!live.wants(mode)) continue;
        for (seeds) |seed| add(&totals[0], try live.run(version, .left_right, 1, mode, seed));
        add(&totals[1], try live.run(version, .top_bottom, 1, mode, seeds[0]));
        add(&totals[2], try live.run(version, .single, 1, mode, seeds[0]));
        add(&totals[0], try live.run(version, .left_right, 3, mode, seeds[1]));
    }

    // Bytes per resize for 1, 3 and 6 zoomed left/right windows, the same
    // content in each.
    if (live.wants("plain")) for ([_]usize{ 1, 3, 6 }) |windows| {
        _ = try live.run(version, .left_right, windows, "plain", seeds[2]);
    };

    for (totals, [_][]const u8{ "left/right", "top/bottom", "single" }) |counts, name| {
        try live.print("TOTAL {s} {s}: resizes={d} pane-steps={d} fast={d} fallback={d} captured={d} " ++
            "differing at attach={d} after a resize inherited={d} new={d}", .{
            version,                     name,                  counts.resizes,  counts.pane_steps,
            counts.fast,                 counts.fallback,       counts.captured, counts.attach_mismatches,
            counts.inherited_mismatches, counts.new_mismatches,
        });
    }
    try live.print("mismatches={d} errors={d}", .{ live.mismatches, live.errors });
    try testing.expectEqual(0, live.mismatches);
    try testing.expectEqual(0, live.errors);
}

fn add(total: *Counts, counts: Counts) void {
    inline for (@typeInfo(Counts).@"struct".fields) |field| {
        @field(total, field.name) += @field(counts, field.name);
    }
}

/// One attached control client, for the paste and pane size tests.
const PasteRun = struct {
    live: *Live,
    child: std.process.Child,
    client: ControlClient,
    buffer: []u8,
    completions: std.ArrayList(Completion) = .empty,
    failure: ?anyerror = null,
    exited: bool = false,

    /// Topologies the client published, bytes it wrote, and recaptures it
    /// began.
    topologies: usize = 0,
    written: usize = 0,
    recaptures: usize = 0,

    const Completion = struct {
        token: CommandToken,
        ok: bool,
        body: []u8,
    };

    fn deinit(self: *PasteRun) void {
        for (self.completions.items) |item| testing.allocator.free(item.body);
        self.completions.deinit(testing.allocator);
        self.client.deinit();
        testing.allocator.free(self.buffer);
    }

    pub fn controlClientAction(self: *PasteRun, action: ControlClient.Action) void {
        self.handle(action) catch |err| {
            if (self.failure == null) self.failure = err;
        };
    }

    fn handle(self: *PasteRun, action: ControlClient.Action) !void {
        switch (action) {
            .exit => self.exited = true,
            .command_complete => |complete| {
                const body = switch (complete.result) {
                    .success, .error_block => |body| body,
                    .skipped_after_error => "",
                };
                const copy = try testing.allocator.dupe(u8, body);
                errdefer testing.allocator.free(copy);
                try self.completions.append(testing.allocator, .{
                    .token = complete.token,
                    .ok = complete.result == .success,
                    .body = copy,
                });
            },
            .windows => self.topologies += 1,
            .pane_changed, .input_failed => {},
        }
    }

    /// Write everything the client queued in one write.
    fn flush(self: *PasteRun) !void {
        const out = self.client.outboundBytes();
        if (out.len == 0) return;
        self.written += out.len;
        self.recaptures += std.mem.count(u8, out, ":pause'");
        try self.child.stdin.?.writeStreamingAll(testing.io, out);
        try self.client.consumeOutbound(out.len);
    }

    /// Feed what tmux sends within `timeout_ms`. False if it sent nothing.
    fn pump(self: *PasteRun, timeout_ms: i32) !bool {
        try self.flush();
        var fds = [_]std.posix.pollfd{.{
            .fd = self.child.stdout.?.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try std.posix.poll(&fds, timeout_ms) == 0) return false;
        const len = try std.posix.read(fds[0].fd, self.buffer);
        if (len == 0) return error.TmuxClosed;
        try self.client.feed(self.buffer[0..len], self);
        if (self.failure) |err| return err;
        if (self.exited) return error.TmuxExited;
        try self.flush();
        return true;
    }

    /// Wait until every pane is live, nothing is unanswered and tmux has
    /// been quiet for a while.
    fn settle(self: *PasteRun) !void {
        for (0..2000) |_| {
            if (try self.pump(50)) continue;
            if (self.client.channel.pending.len() != 0) continue;
            for (self.client.viewer.panes.values()) |pane| {
                if (pane.phase != .live) break;
            } else if (!try self.pump(250)) return;
        }
        return error.TmuxDidNotSettle;
    }

    /// Wait for the reply to `token`.
    fn completion(self: *PasteRun, token: CommandToken) !Completion {
        for (0..400) |_| {
            for (self.completions.items) |item| {
                if (item.token == token) return item;
            }
            _ = try self.pump(50);
        }
        return error.TmuxDidNotAnswer;
    }
};

/// What a paste scenario sets up in the session, whose first window has
/// panes 0, 1 and 2 and whose second has pane 3, and what it expects of a
/// paste of each text into pane 0 with Enter after each.
const PasteCase = struct {
    name: []const u8,
    texts: []const []const u8 = &.{"one\ntwo"},

    /// synchronize-panes on in the first window.
    synchronized: bool = true,

    /// A pane in copy mode, a pane whose program doesn't ask for bracketed
    /// pastes, and whether pane 0 is zoomed.
    copy_mode: ?usize = null,
    plain: ?usize = null,
    zoomed: bool = false,

    /// Close pane 0 just before the paste, so that the client still has it.
    target_gone: bool = false,

    /// Pane 0's program has exited and tmux keeps the pane (remain-on-exit).
    /// tmux 3.1 to 3.3a end the server when told to paste into such a pane.
    target_exited: bool = false,

    /// Pane 0's input is turned off (`select-pane -d`).
    target_input_off: bool = false,

    /// What each pane's program reads.
    expected: [4][]const u8,
};

const pasted_one_two = "\x1b[200~one\rtwo\x1b[201~";

const paste_cases = [_]PasteCase{
    .{
        .name = "synchronized, one pane in copy mode",
        .copy_mode = 2,
        .expected = .{ pasted_one_two ++ "\r", pasted_one_two ++ "\r", "", "" },
    },
    .{
        .name = "not synchronized",
        .synchronized = false,
        .expected = .{ pasted_one_two ++ "\r", "", "", "" },
    },
    .{
        .name = "the pasted pane in copy mode",
        .synchronized = false,
        .copy_mode = 0,
        .expected = .{ pasted_one_two ++ "\r", "", "", "" },
    },
    .{
        .name = "synchronized, two pastes queued together",
        .texts = &.{ "one\ntwo", "three" },
        .expected = .{
            pasted_one_two ++ "\r\x1b[200~three\x1b[201~\r",
            pasted_one_two ++ "\r\x1b[200~three\x1b[201~\r",
            pasted_one_two ++ "\r\x1b[200~three\x1b[201~\r",
            "",
        },
    },
    .{
        .name = "synchronized, one pane without bracketed paste",
        .plain = 1,
        .expected = .{ pasted_one_two ++ "\r", "one\rtwo\r", pasted_one_two ++ "\r", "" },
    },
    .{
        .name = "synchronized, the pasted pane zoomed",
        .zoomed = true,
        .expected = .{ pasted_one_two ++ "\r", "", "", "" },
    },
    .{
        .name = "synchronized, the pasted pane gone",
        .target_gone = true,
        .expected = .{ "", "", "", "" },
    },
    .{
        // The byte that had its program exit is all it ever read.
        .name = "synchronized, the pasted pane's program exited",
        .target_exited = true,
        .expected = .{ "x", "", "", "" },
    },
    .{
        .name = "synchronized, the pasted pane's input off",
        .target_input_off = true,
        .expected = .{ "", "", "", "" },
    },
};

/// Bytes with the controls among them spelled out.
fn escaped(bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    for (bytes) |byte| switch (byte) {
        '\r' => try out.writer.writeAll("\\r"),
        '\n' => try out.writer.writeAll("\\n"),
        0x1b => try out.writer.writeAll("\\e"),
        0x20...0x7e => try out.writer.writeByte(byte),
        else => try out.writer.print("\\x{x:0>2}", .{byte}),
    };
    return out.toOwnedSlice();
}

fn sleepMs(ms: i32) !void {
    var none: [0]std.posix.pollfd = .{};
    _ = try std.posix.poll(&none, ms);
}

/// Run one paste scenario. Returns whether everything was as expected.
fn pasteRun(live: *Live, version: []const u8, case: PasteCase) !bool {
    live.runs += 1;

    // A server of its own: one started on a socket whose last server is
    // still exiting can be lost with it.
    var socket_buffer: [64]u8 = undefined;
    live.socket = try std.fmt.bufPrint(&socket_buffer, "remux-paste-live-{d}-{d}", .{
        std.c.getpid(), live.runs,
    });
    defer live.tmux(&.{"kill-server"}) catch {};

    // Each pane's program asks for bracketed pastes, unless it is the
    // plain one, and writes every byte it reads to its log.
    var logs: [4][]u8 = undefined;
    var started: usize = 0;
    defer for (logs[0..started]) |log| {
        std.Io.Dir.deleteFileAbsolute(testing.io, log) catch {};
        testing.allocator.free(log);
    };
    for (0..4) |i| {
        logs[i] = try std.fmt.allocPrint(testing.allocator, "{s}/paste-{d}-{d}-{d}.log", .{
            live.dir, std.c.getpid(), live.runs, i,
        });
        started += 1;
        // The program that is to exit does so on its first byte.
        const program = try std.fmt.allocPrint(testing.allocator, "{s}stty raw -echo; exec {s} > {s}", .{
            if (case.plain == i) "" else "printf '\\033[?2004h'; ",
            if (case.target_exited and i == 0) "head -c 1" else "cat",
            logs[i],
        });
        defer testing.allocator.free(program);
        switch (i) {
            0 => try live.tmux(&.{ "new-session", "-d", "-s", "s", "-x", "120", "-y", "40", program }),
            1, 2 => try live.tmux(&.{ "split-window", "-d", "-t", "s:0", program }),
            else => try live.tmux(&.{ "new-window", "-d", "-t", "s:1", program }),
        }
    }
    for (logs) |log| {
        for (0..400) |_| {
            if (std.Io.Dir.accessAbsolute(testing.io, log, .{})) |_| break else |_| {}
            try sleepMs(25);
        } else return error.PaneProgramDidNotStart;
    }
    try sleepMs(300);

    // Before the panes are synchronized, or tmux copies the byte to them.
    if (case.target_exited) {
        try live.tmux(&.{ "set-option", "-g", "remain-on-exit", "on" });
        try live.tmux(&.{ "send-keys", "-t", "%0", "x" });
        for (0..200) |_| {
            const dead = try live.output(&.{ "display-message", "-p", "-t", "%0", "#{pane_dead}" });
            defer testing.allocator.free(dead);
            if (std.mem.eql(u8, dead, "1")) break;
            try sleepMs(25);
        } else return error.PaneProgramDidNotExit;
    }
    if (case.synchronized) try live.tmux(&.{ "set-option", "-w", "-t", "s:0", "synchronize-panes", "on" });
    if (case.zoomed) try live.tmux(&.{ "resize-pane", "-Z", "-t", "%0" });
    if (case.target_input_off) try live.tmux(&.{ "select-pane", "-d", "-t", "%0" });
    if (case.copy_mode) |pane| {
        var target_buffer: [16]u8 = undefined;
        try live.tmux(&.{ "copy-mode", "-t", try std.fmt.bufPrint(&target_buffer, "%{d}", .{pane}) });
    }

    var run: PasteRun = .{
        .live = live,
        .child = try std.process.spawn(testing.io, .{
            .argv = &.{ live.bin, "-L", live.socket, "-f", "/dev/null", "-C", "attach", "-t", "s" },
            .environ_map = &live.env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }),
        .client = undefined,
        .buffer = undefined,
    };
    defer run.child.kill(testing.io);
    run.buffer = try testing.allocator.alloc(u8, 1 << 16);
    run.client = ControlClient.init(testing.io, testing.allocator, .{}) catch |err| {
        testing.allocator.free(run.buffer);
        return err;
    };
    defer run.deinit();
    try run.settle();

    // The client doesn't hear that the pane closed before it pastes.
    if (case.target_gone) try live.tmux(&.{ "kill-pane", "-t", "%0" });

    // Every paste, the Enter after each, and three commands whose replies
    // show that each command still gets its own, all in one write.
    var pastes: [2]CommandToken = undefined;
    var enters: [2]CommandToken = undefined;
    for (case.texts, 0..) |text, i| {
        pastes[i] = try run.client.pastePane(0, text);
        enters[i] = try run.client.sendPaneInputTracked(0, "\r");
    }
    const buffers_token = try run.client.enqueueCommand("list-buffers -F '#{buffer_name}'");
    const mode_token = try run.client.enqueueCommand("display-message -p -t %0 'in a mode: #{pane_in_mode}'");
    const last_token = try run.client.enqueueCommand("display-message -p 'the last reply'");
    const written = try testing.allocator.dupe(u8, run.client.outboundBytes());
    defer testing.allocator.free(written);
    try run.flush();

    var ok = true;
    try live.print("== {s}: {s}", .{ version, case.name });
    try live.print("wrote in one write:\n{s}", .{std.mem.trimEnd(u8, written, "\n")});
    for (case.texts, 0..) |_, i| {
        const pasted = try run.completion(pastes[i]);
        const entered = try run.completion(enters[i]);
        try live.print("paste {d}: {s} {s}; Enter: {s} {s}", .{
            i,                                   if (pasted.ok) "ok" else "refused", pasted.body,
            if (entered.ok) "ok" else "refused", entered.body,
        });

        // A paste tmux didn't make fails, where tmux says so to the
        // client: from 3.2. tmux refuses keys for a pane it doesn't have,
        // and takes them for one whose program has exited or whose input
        // is off.
        const undelivered = (case.target_gone or case.target_exited or case.target_input_off) and
            run.client.viewer.answersCommandsIfShellRuns();
        if (pasted.ok == undelivered or entered.ok == case.target_gone) ok = false;
    }

    // tmux has deleted the buffer and the pane is in no mode, and each of
    // these replies is its command's own: none was counted as another's.
    const buffers = try run.completion(buffers_token);
    const mode = try run.completion(mode_token);
    const last = try run.completion(last_token);
    try live.print("buffers left: '{s}'; pane %0 {s}; last reply: {s}", .{ buffers.body, mode.body, last.body });
    if (!buffers.ok or buffers.body.len != 0) ok = false;
    if (!case.target_gone and !(mode.ok and std.mem.eql(u8, mode.body, "in a mode: 0"))) ok = false;
    if (!last.ok or !std.mem.eql(u8, last.body, "the last reply")) ok = false;

    // Nor is any reply still awaited once tmux has gone quiet.
    try run.settle();

    // And the server is still there for a new client.
    const still_there = try live.output(&.{ "display-message", "-p", "-t", "s:1", "still there" });
    defer testing.allocator.free(still_there);
    try live.print("server: {s}", .{if (still_there.len == 0) "GONE" else still_there});
    if (!std.mem.eql(u8, still_there, "still there")) ok = false;

    // What each program read: give the bytes time to arrive, then a little
    // more for any that shouldn't.
    for (0..80) |_| {
        var complete = true;
        for (logs, case.expected) |log, expected| {
            const got = try std.Io.Dir.cwd().readFileAlloc(testing.io, log, testing.allocator, .limited(1 << 20));
            defer testing.allocator.free(got);
            if (got.len < expected.len) complete = false;
        }
        if (complete) break;
        try sleepMs(25);
    }
    try sleepMs(300);
    for (logs, case.expected, 0..) |log, expected, i| {
        const got = try std.Io.Dir.cwd().readFileAlloc(testing.io, log, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(got);
        const got_text = try escaped(got);
        defer testing.allocator.free(got_text);
        if (std.mem.eql(u8, got, expected)) {
            try live.print("pane %{d} read: {s}", .{ i, got_text });
            continue;
        }
        ok = false;
        const expected_text = try escaped(expected);
        defer testing.allocator.free(expected_text);
        try live.print("pane %{d} read: {s}   <-- expected {s}", .{ i, got_text, expected_text });
    }
    try live.print("{s}", .{if (ok) "PASS" else "FAIL"});
    if (!ok) live.mismatches += 1;
    return ok;
}

test "tmux client pastes reach a real tmux's panes ahead of the input after them" {
    const bin = env("REMUX_TMUX_LIVE_BIN") orelse return error.SkipZigTest;
    const dir = env("REMUX_TMUX_LIVE_DIR") orelse return error.SkipZigTest;
    const report_path = env("REMUX_TMUX_LIVE_PASTE_REPORT") orelse return error.SkipZigTest;

    var live: Live = .{
        .bin = bin,
        .gen = "",
        .dir = dir,
        .socket = "",
        .env = .init(testing.allocator),
        .report = try std.Io.Dir.createFileAbsolute(testing.io, report_path, .{}),
    };
    defer live.env.deinit();
    defer live.report.close(testing.io);
    try live.env.put("PATH", "/usr/bin:/bin");
    try live.env.put("HOME", env("HOME") orelse "/");
    try live.env.put("TERM", "xterm-256color");
    try live.env.put("LANG", "en_US.UTF-8");
    try live.env.put("SHELL", "/bin/sh");

    const version_result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ bin, "-V" } });
    defer testing.allocator.free(version_result.stdout);
    defer testing.allocator.free(version_result.stderr);
    const version = std.mem.trim(u8, version_result.stdout, " \r\n");

    for (paste_cases) |case| {
        _ = pasteRun(&live, version, case) catch |err| {
            live.errors += 1;
            try live.print("ERROR {s} {s}: {s}", .{ version, case.name, @errorName(err) });
        };
    }
    try live.print("mismatches={d} errors={d}", .{ live.mismatches, live.errors });
    try testing.expectEqual(0, live.mismatches);
    try testing.expectEqual(0, live.errors);
}

/// One step of the window size run: a window sized to 50 columns and
/// `rows`, or the size cleared, and every window's size in tmux after it.
const WindowSizeStep = struct {
    name: []const u8,
    window: ?usize,
    rows: u16 = 0,
    expected: []const u8,
};

const window_size_steps = [_]WindowSizeStep{
    .{ .name = "set on the current window", .window = 0, .rows = 25, .expected = "@0 50x25\n@1 50x41\n@2 50x41" },
    .{ .name = "cleared", .window = null, .expected = "@0 50x41\n@1 50x41\n@2 50x41" },
    .{ .name = "set again", .window = 0, .rows = 25, .expected = "@0 50x25\n@1 50x41\n@2 50x41" },
    .{ .name = "moved to a hidden window", .window = 1, .rows = 30, .expected = "@0 50x41\n@1 50x30\n@2 50x41" },
    .{ .name = "moved to a split window", .window = 2, .rows = 25, .expected = "@0 50x41\n@1 50x41\n@2 50x25" },
    .{ .name = "cleared at the end", .window = null, .expected = "@0 50x41\n@1 50x41\n@2 50x41" },
};

/// Window 0 holds a program on the alternate screen, window 1 a program
/// with history, and window 2 a top/bottom split of two such programs.
/// Returns whether every step was as expected.
fn windowSizeRun(live: *Live, version: []const u8) !bool {
    live.runs += 1;
    var socket_buffer: [64]u8 = undefined;
    live.socket = try std.fmt.bufPrint(&socket_buffer, "remux-window-size-live-{d}", .{std.c.getpid()});
    defer live.tmux(&.{"kill-server"}) catch {};

    try live.tmux(&.{ "new-session", "-d", "-s", "s", "-x", "50", "-y", "41", "printf '\\033[?1049h\\033[HALT'; exec sleep 100000" });
    try live.tmux(&.{ "new-window", "-d", "-t", "s:1", "seq 1 60; exec sleep 100000" });
    try live.tmux(&.{ "new-window", "-d", "-t", "s:2", "seq 101 130; exec sleep 100000" });
    try live.tmux(&.{ "split-window", "-d", "-v", "-t", "s:2", "seq 201 230; exec sleep 100000" });
    const pane_count = 4;
    for (0..pane_count) |id| {
        var target_buffer: [8]u8 = undefined;
        const target = try std.fmt.bufPrint(&target_buffer, "%{d}", .{id});
        for (0..200) |_| {
            const ready = try live.output(&.{ "display-message", "-p", "-t", target, "#{?#{||:#{alternate_on},#{history_size}},1,0}" });
            defer testing.allocator.free(ready);
            if (std.mem.eql(u8, ready, "1")) break;
            try sleepMs(25);
        } else return error.PaneProgramDidNotStart;
    }

    var run: Run = .{
        .live = live,
        .child = try std.process.spawn(testing.io, .{
            .argv = &.{ live.bin, "-L", live.socket, "-f", "/dev/null", "-C", "attach", "-t", "s" },
            .environ_map = &live.env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }),
        .client = undefined,
        .buffer = undefined,
        .zoom = &.{},
    };
    defer run.child.kill(testing.io);
    run.buffer = try testing.allocator.alloc(u8, 1 << 16);
    run.client = ControlClient.init(testing.io, testing.allocator, .{
        .max_scrollback = 10_000,
        .history_line_limit = 2_000,
        .initial_client_size = .{ .columns = 50, .rows = 41 },
    }) catch |err| {
        testing.allocator.free(run.buffer);
        return err;
    };
    defer run.deinit();
    try run.settle();
    try live.print("== {s}: window sizes", .{version});

    var ok = true;
    for (window_size_steps) |step| {
        run.recaptured.clearRetainingCapacity();
        const asked = if (step.window) |id|
            run.client.setWindowSize(id, .{ .columns = 50, .rows = step.rows })
        else
            run.client.clearWindowSize();
        asked catch |err| switch (err) {
            error.Unsupported => {
                // Only a tmux older than 3.3 may refuse it.
                if (atLeastTmux33(version)) return err;
                try live.print("tmux has no window size before 3.3", .{});
                return true;
            },
            else => return err,
        };
        try run.settle();

        const sizes = try live.output(&.{ "list-windows", "-t", "s", "-F", "#{window_id} #{window_width}x#{window_height}" });
        defer testing.allocator.free(sizes);
        const sizes_ok = std.mem.eql(u8, sizes, step.expected);

        // The pane on the alternate screen follows every step in place.
        const followed = !run.recaptured.contains(0) and !run.client.viewer.panes.get(0).?.stale;
        if (!sizes_ok or !followed) ok = false;

        // A hidden window's stale pane is recaptured when it's shown;
        // recapture it now to keep comparing it.
        var fallbacks: usize = 0;
        for (0..pane_count) |id| {
            const pane = run.client.viewer.panes.get(id).?;
            if (!run.recaptured.contains(id) and !pane.stale) continue;
            fallbacks += 1;
            if (pane.stale) {
                try run.client.refreshPane(id);
                try run.settle();
            }
        }
        std.mem.replaceScalar(u8, sizes, '\n', ',');
        try live.print("{s}: tmux {s}{s}; pane %0 {s}; panes recaptured {d}", .{
            step.name,
            sizes,
            if (sizes_ok) "" else "   <-- expected another size",
            if (followed) "followed in place" else "RECAPTURED",
            fallbacks,
        });
        for (0..pane_count) |id| try run.check(id, step.name);
    }
    try live.print("{s}", .{if (ok) "PASS" else "FAIL"});
    if (!ok) live.mismatches += 1;
    return ok;
}

/// Whether `tmux -V` output such as "tmux 3.5a" names 3.3 or later.
fn atLeastTmux33(version: []const u8) bool {
    var numbers = std.mem.tokenizeAny(u8, version, " -.abcdefghijklmnopqrstuvwxyz");
    const major = std.fmt.parseInt(usize, numbers.next() orelse return false, 10) catch return false;
    const minor = std.fmt.parseInt(usize, numbers.next() orelse return false, 10) catch return false;
    return major > 3 or (major == 3 and minor >= 3);
}

test "tmux client window sizes change only their window and keep a real tmux's panes" {
    const bin = env("REMUX_TMUX_LIVE_BIN") orelse return error.SkipZigTest;
    const report_path = env("REMUX_TMUX_LIVE_WINDOW_SIZE_REPORT") orelse return error.SkipZigTest;

    var live: Live = .{
        .bin = bin,
        .gen = "",
        .dir = "",
        .socket = "",
        .env = .init(testing.allocator),
        .report = try std.Io.Dir.createFileAbsolute(testing.io, report_path, .{}),
    };
    defer live.env.deinit();
    defer live.report.close(testing.io);
    try live.env.put("PATH", "/usr/bin:/bin");
    try live.env.put("HOME", env("HOME") orelse "/");
    try live.env.put("TERM", "xterm-256color");
    try live.env.put("LANG", "en_US.UTF-8");
    try live.env.put("SHELL", "/bin/sh");

    const version_result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ bin, "-V" } });
    defer testing.allocator.free(version_result.stdout);
    defer testing.allocator.free(version_result.stderr);
    const version = std.mem.trim(u8, version_result.stdout, " \r\n");

    _ = windowSizeRun(&live, version) catch |err| {
        live.errors += 1;
        try live.print("ERROR {s}: {s}", .{ version, @errorName(err) });
    };
    try live.print("mismatches={d} errors={d}", .{ live.mismatches, live.errors });
    try testing.expectEqual(0, live.mismatches);
    try testing.expectEqual(0, live.errors);
}

/// tmux options that make a pane smaller than its layout cell.
const PaneSizeCase = struct {
    name: []const u8,
    options: []const [2][]const u8 = &.{},
};

const pane_size_cases = [_]PaneSizeCase{
    .{ .name = "no decoration" },
    .{ .name = "pane-border-status top", .options = &.{.{ "pane-border-status", "top" }} },
    .{ .name = "pane-border-status bottom", .options = &.{.{ "pane-border-status", "bottom" }} },
    .{ .name = "pane-scrollbars on", .options = &.{.{ "pane-scrollbars", "on" }} },
    .{
        .name = "pane-border-status bottom, pane-scrollbars on",
        .options = &.{ .{ "pane-border-status", "bottom" }, .{ "pane-scrollbars", "on" } },
    },
    .{
        .name = "pane-border-status top, pane-scrollbars on at the left",
        .options = &.{
            .{ "pane-border-status", "top" },
            .{ "pane-scrollbars", "on" },
            .{ "pane-scrollbars-position", "left" },
        },
    },
    .{
        .name = "pane-scrollbars on, ten columns wide",
        .options = &.{ .{ "pane-scrollbars", "on" }, .{ "pane-scrollbars-style", "width=5,pad=5" } },
    },
    .{
        .name = "pane-scrollbars on, alternate-screen off",
        .options = &.{ .{ "pane-scrollbars", "on" }, .{ "alternate-screen", "off" } },
    },
};

/// What another client, or a pane's program, does to the window.
const PaneSizeStep = struct {
    name: []const u8,

    /// What another client runs, or
    args: []const []const u8 = &.{},

    /// the command line this client sends, as Remux sends its own zoom
    /// and pane switch.
    own: []const []const u8 = &.{},

    /// tmux notifies a layout change for it.
    layout: bool = true,
};

const pane_size_steps = [_]PaneSizeStep{
    .{ .name = "split %0 top/bottom", .args = &.{ "split-window", "-d", "-v", "-t", "%0" } },
    .{ .name = "zoom %0", .args = &.{ "resize-pane", "-Z", "-t", "%0" } },
    .{ .name = "unzoom %0", .args = &.{ "resize-pane", "-Z", "-t", "%0" } },
    .{ .name = "zoom %1", .args = &.{ "resize-pane", "-Z", "-t", "%1" } },
    .{ .name = "unzoom %1", .args = &.{ "resize-pane", "-Z", "-t", "%1" } },
    .{ .name = "even-horizontal", .args = &.{ "select-layout", "-t", "s:0", "even-horizontal" } },
    .{ .name = "split %1 left/right", .args = &.{ "split-window", "-d", "-h", "-t", "%1" } },
    .{ .name = "zoom %2", .args = &.{ "resize-pane", "-Z", "-t", "%2" } },
    .{ .name = "unzoom %2", .args = &.{ "resize-pane", "-Z", "-t", "%2" } },
    .{ .name = "tiled", .args = &.{ "select-layout", "-t", "s:0", "tiled" } },
    .{
        .name = "this client zooms %1 (the shape of Remux's zoom line)",
        .own = &.{
            "set-option -w -t %1 @remux-zoom-owner live-test",
            "resize-pane -t %1",
            "resize-pane -Z -t %1",
            "display-message -p -t %1 '#{window_zoomed_flag}'",
        },
    },
    .{ .name = "this client switches to %2, zoomed (Remux's picker line)", .own = &.{"select-pane -Z -t %2"} },
    .{ .name = "this client unzooms %2", .own = &.{"resize-pane -Z -t %2"} },
    .{
        .name = "%0 enters the alternate screen",
        .args = &.{ "send-keys", "-t", "%0", "printf '\\033[?1049h'", "Enter" },
        .layout = false,
    },
    .{ .name = "zoom %0 on the alternate screen", .args = &.{ "resize-pane", "-Z", "-t", "%0" } },
    .{ .name = "unzoom %0", .args = &.{ "resize-pane", "-Z", "-t", "%0" } },
    .{
        .name = "%0 leaves the alternate screen",
        .args = &.{ "send-keys", "-t", "%0", "printf '\\033[?1049l'", "Enter" },
        .layout = false,
    },
    .{ .name = "main-vertical", .args = &.{ "select-layout", "-t", "s:0", "main-vertical" } },
    .{ .name = "kill %1", .args = &.{ "kill-pane", "-t", "%1" } },
};

const PaneSizeCounts = struct {
    layout_steps: usize = 0,
    first_right: usize = 0,
    first_ms: i64 = 0,
    right_ms: i64 = 0,
    recaptures: usize = 0,
    written: usize = 0,
};

fn nowMs() i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(testing.io, .awake).nanoseconds, std.time.ns_per_ms));
}

/// Whether each pane tmux shows, of those the client had `known` of, has
/// tmux's place and size in the client. Differences go to the report.
fn paneSizesEqual(run: *PasteRun, known: ?[]const usize, when: ?[]const u8) !bool {
    const live = run.live;
    const truth = try live.output(&.{
        "list-panes",                                                                                               "-t", "s:0", "-F",
        "#{pane_id} #{pane_left} #{pane_top} #{pane_width} #{pane_height} #{?window_zoomed_flag,#{pane_active},1}",
    });
    defer testing.allocator.free(truth);
    var equal = true;
    var lines = std.mem.splitScalar(u8, truth, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        const id = try std.fmt.parseInt(usize, fields.next().?[1..], 10);
        const tmux: Viewer.Pane.Rect = .{
            .x = try std.fmt.parseInt(usize, fields.next().?, 10),
            .y = try std.fmt.parseInt(usize, fields.next().?, 10),
            .columns = try std.fmt.parseInt(u16, fields.next().?, 10),
            // Before 3.8 tmux leaves a pane no row where a status line takes
            // its cell's only one. Its screen still has a row, as the mirror
            // does.
            .rows = @max(1, try std.fmt.parseInt(u16, fields.next().?, 10)),
        };
        if (!std.mem.eql(u8, fields.next().?, "1")) continue;
        if (known) |ids| {
            if (std.mem.indexOfScalar(usize, ids, id) == null) continue;
        }
        const pane = run.client.viewer.panes.get(id) orelse {
            equal = false;
            if (when) |text| try live.print("    {s}: pane %{d} is not in the client", .{ text, id });
            continue;
        };
        const t = &pane.terminal_owner.terminal;
        const published = pane.rect();
        if (t.cols == tmux.columns and t.rows == tmux.rows and std.meta.eql(published, tmux)) continue;
        equal = false;
        if (when) |text| try live.print(
            "    {s}: pane %{d} is {d}x{d} in the client (published {d}x{d} at {d},{d}), {d}x{d} at {d},{d} in tmux",
            .{
                text,           id,          t.cols,      t.rows,       published.columns,
                published.rows, published.x, published.y, tmux.columns, tmux.rows,
                tmux.x,         tmux.y,
            },
        );
    }
    return equal;
}

fn paneSizeRun(live: *Live, version: []const u8, case: PaneSizeCase) !PaneSizeCounts {
    var socket_buffer: [64]u8 = undefined;
    live.socket = try std.fmt.bufPrint(&socket_buffer, "remux-pane-size-live-{d}", .{std.c.getpid()});
    try live.tmux(&.{"kill-server"});
    defer live.tmux(&.{"kill-server"}) catch {};

    // The options are set before the window exists, as a tmux.conf does.
    var start: std.ArrayList([]const u8) = .empty;
    defer start.deinit(testing.allocator);
    for (case.options) |option| {
        try start.appendSlice(testing.allocator, &.{ "set-option", "-g", option[0], option[1], ";" });
    }
    try start.appendSlice(testing.allocator, &.{ "new-session", "-d", "-s", "s", "-x", "50", "-y", "41" });
    try live.tmux(start.items);
    for (case.options) |option| {
        const value = try live.output(&.{ "show-options", "-gv", option[0] });
        defer testing.allocator.free(value);
        if (std.mem.eql(u8, value, option[1])) continue;
        try live.print("== {s}: {s}: SKIPPED, this tmux doesn't take these options", .{ version, case.name });
        return .{};
    }
    live.runs += 1;
    try live.print("== {s}: {s}", .{ version, case.name });

    var run: PasteRun = .{
        .live = live,
        .child = try std.process.spawn(testing.io, .{
            .argv = &.{ live.bin, "-L", live.socket, "-f", "/dev/null", "-C", "attach", "-t", "s" },
            .environ_map = &live.env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }),
        .client = undefined,
        .buffer = undefined,
    };
    defer run.child.kill(testing.io);
    run.buffer = try testing.allocator.alloc(u8, 1 << 16);
    run.client = ControlClient.init(testing.io, testing.allocator, .{
        .initial_client_size = .{ .columns = 50, .rows = 41 },
    }) catch |err| {
        testing.allocator.free(run.buffer);
        return err;
    };
    defer run.deinit();

    // REMUX_TMUX_LIVE_LINK_MS, if set, is the one-way delay of the link
    // REMUX_TMUX_LIVE_BIN puts the control client behind. tmux's lines for
    // a step then arrive that much later, and a quiet link isn't an idle
    // one before a round trip has passed.
    const link_ms: usize = if (env("REMUX_TMUX_LIVE_LINK_MS")) |text| try std.fmt.parseInt(usize, text, 10) else 0;
    const round_trip_pumps = (2 * link_ms + 100) / 50;

    for (0..600) |_| {
        if (run.client.viewer.panes.count() != 0) break;
        _ = try run.pump(50);
    } else return error.TmuxDidNotAttach;
    try run.settle();
    if (!try paneSizesEqual(&run, null, "attached")) live.mismatches += 1;

    var counts: PaneSizeCounts = .{};
    for (pane_size_steps) |step| {
        const known = try testing.allocator.dupe(usize, run.client.viewer.panes.keys());
        defer testing.allocator.free(known);
        const topologies = run.topologies;
        const recaptures = run.recaptures;
        const written = run.written;
        if (step.own.len != 0) {
            var tokens: [8]CommandToken = undefined;
            try run.client.enqueueCommandGroup(step.own, tokens[0..step.own.len]);
            try run.flush();
        } else try live.tmux(step.args);
        const stepped = nowMs();

        // The client's first topology after the step is what the host
        // draws first.
        var first: ?bool = null;
        var first_ms: i64 = 0;
        var right_ms: i64 = 0;
        if (step.layout) {
            for (0..2000) |_| {
                if (run.topologies != topologies) break;
                _ = try run.pump(5);
            } else return error.NoTopology;
            first_ms = nowMs() - stepped;
            first = try paneSizesEqual(&run, known, "at the first topology");
            counts.layout_steps += 1;
            counts.first_ms += first_ms;
            if (first.?) counts.first_right += 1;

            // And when the client's panes first have tmux's sizes.
            right_ms = first_ms;
            if (!first.?) for (0..4000) |_| {
                _ = try run.pump(5);
                if (!try paneSizesEqual(&run, known, null)) continue;
                right_ms = nowMs() - stepped;
                break;
            };
            counts.right_ms += right_ms;
        }
        for (0..round_trip_pumps) |_| {
            _ = try run.pump(50);
        }
        try run.settle();
        const settled = try paneSizesEqual(&run, null, "settled");
        if (!settled) live.mismatches += 1;
        counts.recaptures += run.recaptures - recaptures;
        counts.written += run.written - written;
        try live.print("  {s}: first topology after {d} ms, with {s}, tmux's sizes after {d} ms, " ++
            "settled {s}, recaptures {d}, wrote {d} bytes", .{
            step.name,
            first_ms,
            if (first) |right| (if (right) "tmux's sizes" else "OTHER SIZES") else "-",
            right_ms,
            if (settled) "tmux's sizes" else "OTHER SIZES",
            run.recaptures - recaptures,
            run.written - written,
        });
    }
    try live.print("  total: {d} of {d} layout changes first published at tmux's sizes, " ++
        "first topology {d} ms and tmux's sizes {d} ms after the change on average, " ++
        "{d} recaptures, {d} bytes written", .{
        counts.first_right,
        counts.layout_steps,
        @divTrunc(counts.first_ms, @as(i64, @intCast(@max(counts.layout_steps, 1)))),
        @divTrunc(counts.right_ms, @as(i64, @intCast(@max(counts.layout_steps, 1)))),
        counts.recaptures,
        counts.written,
    });
    return counts;
}

/// Whether the pane's mirror has what tmux has on the pane's normal screen:
/// the history, the rows and the cursor. Differences go to the report.
fn mirrorEqualsTmux(run: *PasteRun, pane_id: usize, when: []const u8) !bool {
    const live = run.live;
    var target_buffer: [16]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buffer, "%{d}", .{pane_id});
    const state = try live.output(&.{
        "display-message", "-p", "-t", target, "#{cursor_x};#{cursor_y};#{history_size};#{pane_height};#{pane_width}",
    });
    defer testing.allocator.free(state);
    var fields = std.mem.splitScalar(u8, state, ';');
    var values: [5]usize = undefined;
    for (&values) |*value| value.* = try std.fmt.parseInt(usize, fields.next() orelse return error.BadState, 10);
    const cursor_x, const cursor_y, const tmux_history, const height, const width = values;

    const capture = try live.output(&.{ "capture-pane", "-p", "-N", "-S", "-", "-E", "-", "-t", target });
    defer testing.allocator.free(capture);
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(testing.allocator);
    var it = std.mem.splitScalar(u8, capture, '\n');
    while (it.next()) |line| try lines.append(testing.allocator, std.mem.trimEnd(u8, line, " "));
    while (lines.items.len < tmux_history + height) try lines.append(testing.allocator, "");

    const t = &run.client.viewer.panes.get(pane_id).?.terminal_owner.terminal;
    const screen = t.screens.active;
    var equal = true;
    if (t.cols != width or t.rows != height) {
        equal = false;
        try live.print("    {s}: mirror {d}x{d}, tmux {d}x{d}", .{ when, t.cols, t.rows, width, height });
    }
    const mirror_history = resize.localHistory(t);
    if (mirror_history != tmux_history) {
        equal = false;
        try live.print("    {s}: mirror holds {d} history rows, tmux {d}", .{ when, mirror_history, tmux_history });
    }
    var differing: usize = 0;
    const compared = @min(mirror_history, tmux_history);
    for (0..compared + @min(height, t.rows)) |j| {
        const row = if (j < compared)
            try rowText(screen, .{ .history = .{ .y = @intCast(mirror_history - compared + j) } })
        else
            try rowText(screen, .{ .active = .{ .y = @intCast(j - compared) } });
        defer testing.allocator.free(row);
        const expected = lines.items[tmux_history - compared + j];
        if (std.mem.eql(u8, row, expected)) continue;
        equal = false;
        differing += 1;
        if (differing <= 3) try live.print("    {s}: row {d}: mirror '{s}' tmux '{s}'", .{ when, j, row, expected });
    }
    if (!resize.cursorMatches(t, cursor_x, cursor_y)) {
        equal = false;
        try live.print("    {s}: cursor: mirror ({d},{d}) tmux ({d},{d})", .{
            when, screen.cursor.x, screen.cursor.y, cursor_x, cursor_y,
        });
    }
    return equal;
}

/// A pane with a scrollbar whose program goes to the alternate screen and
/// comes back, with nothing else changing. tmux gives the alternate screen
/// the scrollbar's column and leaves the normal screen as it was.
fn alternateScreenRun(live: *Live, version: []const u8) !void {
    var socket_buffer: [64]u8 = undefined;
    live.socket = try std.fmt.bufPrint(&socket_buffer, "remux-pane-size-live-{d}", .{std.c.getpid()});
    try live.tmux(&.{"kill-server"});
    defer live.tmux(&.{"kill-server"}) catch {};

    try live.tmux(&.{
        "set-option", "-g", "pane-scrollbars", "on", ";", "new-session", "-d", "-s", "s", "-x", "50", "-y", "12",
    });
    const option = try live.output(&.{ "show-options", "-gv", "pane-scrollbars" });
    defer testing.allocator.free(option);
    if (!std.mem.eql(u8, option, "on")) {
        try live.print("== {s}: alternate screen with a scrollbar: SKIPPED, this tmux has no pane-scrollbars", .{version});
        return;
    }
    live.runs += 1;
    try live.print("== {s}: alternate screen with a scrollbar", .{version});

    // Wrapped lines, a line of exactly the normal screen's width and one of
    // the alternate screen's, and history.
    try live.tmux(&.{
        "send-keys",                                                                                                   "-t",    "%0",
        "seq 1 30 | sed 's/$/ the quick brown fox jumps over the lazy dog and wraps/'; printf '%049d\\n%050d\\n' 1 2", "Enter",
    });
    for (0..200) |_| {
        const history = try live.output(&.{ "display-message", "-p", "-t", "%0", "#{history_size}" });
        defer testing.allocator.free(history);
        if (!std.mem.eql(u8, history, "0")) break;
        try sleepMs(25);
    } else return error.PaneProgramDidNotStart;
    try sleepMs(300);

    var run: PasteRun = undefined;
    try attachClient(live, &run, 12);
    defer run.child.kill(testing.io);
    defer run.deinit();
    const link_ms: usize = if (env("REMUX_TMUX_LIVE_LINK_MS")) |text| try std.fmt.parseInt(usize, text, 10) else 0;
    const round_trip_pumps = (2 * link_ms + 300) / 50;
    const attached = try mirrorEqualsTmux(&run, 0, "attached");

    var recaptures = run.recaptures;
    var written = run.written;
    try live.tmux(&.{ "send-keys", "-t", "%0", "printf '\\033[?1049h\\033[H%050d' 7", "Enter" });
    for (0..round_trip_pumps) |_| {
        _ = try run.pump(50);
    }
    try run.settle();
    const entered = try paneSizesEqual(&run, null, "on the alternate screen");
    try live.print("  enters: {s}, recaptures {d}, wrote {d} bytes", .{
        if (entered) "tmux's size" else "ANOTHER SIZE", run.recaptures - recaptures, run.written - written,
    });

    recaptures = run.recaptures;
    written = run.written;
    try live.tmux(&.{ "send-keys", "-t", "%0", "printf '\\033[?1049l'", "Enter" });
    for (0..round_trip_pumps) |_| {
        _ = try run.pump(50);
    }
    try run.settle();
    const left = try mirrorEqualsTmux(&run, 0, "back on the normal screen");
    try live.print("  leaves: normal screen, history and cursor {s}, recaptures {d}, wrote {d} bytes", .{
        if (left) "as tmux's" else "DIFFER", run.recaptures - recaptures, run.written - written,
    });
    if (!attached or !entered or !left) live.mismatches += 1;
}

/// A change of a pane's screen that its window's layout doesn't show.
const ScreenCase = struct {
    name: []const u8,
    options: []const [2][]const u8 = &.{},
    /// Typed in the pane's shell before the client attaches. A normal screen
    /// left with text on its last row is one the client loads whole; one
    /// with empty rows at the bottom it reloads when the program returns to
    /// it, as it did before panes had scrollbars.
    before: []const u8 = "",
    /// The client's rows, changed once it has the pane and before `keys`.
    resize_rows: ?u16 = null,
    /// Typed once the client has the pane.
    keys: []const u8,
    /// How long `keys` takes to run.
    run_ms: usize = 0,
    /// The client needs nothing from tmux to follow it.
    quiet: bool = false,
    /// The mirror's screen and history are tmux's afterwards.
    mirror: bool = true,
};

const left_scrollbar = [_][2][]const u8{ .{ "pane-scrollbars", "on" }, .{ "pane-scrollbars-position", "left" } };

const screen_cases = [_]ScreenCase{
    .{
        .name = "attached to a program on its alternate screen, which it leaves",
        .before = "printf 'last row'; printf '\\033[?1049h\\033[HALT'",
        .keys = "printf '\\033[?1049l'",
        .quiet = true,
    },
    // tmux fits the normal screen it kept to the pane's new size only when
    // the program returns to it, so the client reloads the pane then, as it
    // did before panes had scrollbars.
    .{
        .name = "the same after the client was resized on the alternate screen",
        .before = "printf 'last row'; printf '\\033[?1049h\\033[HALT'",
        .resize_rows = 9,
        .keys = "printf '\\033[?1049l'",
    },
    .{
        .name = "attached on the alternate screen above a normal screen whose last row is empty, which the program leaves",
        .before = "printf '\\033[?1049h\\033[HALT'",
        .keys = "printf '\\033[?1049l'",
    },
    .{
        .name = "the same with pane-scrollbars on",
        .options = &.{.{ "pane-scrollbars", "on" }},
        .before = "printf 'last row'; printf '\\033[?1049h\\033[HALT'",
        .keys = "printf '\\033[?1049l'",
    },
    // tmux's reset keeps the pane's history and the mirror's drops it, as
    // it did before panes had scrollbars.
    .{
        .name = "a terminal reset on the normal screen",
        .keys = "printf '\\033c'",
        .quiet = true,
        .mirror = false,
    },
    .{
        .name = "a terminal reset on the alternate screen, then leaving it",
        .keys = "printf '\\033[?1049h'; sleep 1; printf '\\033c\\033[?1049l'",
        .run_ms = 1000,
    },
    .{
        .name = "the same beside a left scrollbar",
        .options = &left_scrollbar,
        .keys = "printf '\\033[?1049h'; sleep 1; printf '\\033c\\033[?1049l'",
        .run_ms = 1000,
    },
    .{
        .name = "the same, leaving two seconds after the reset",
        .options = &left_scrollbar,
        .keys = "printf '\\033[?1049h'; sleep 1; printf '\\033c'; sleep 2; printf '\\033[?1049l'",
        .run_ms = 3000,
    },
};

/// Attach a client to session "s" and wait until it has the session's
/// panes. The caller kills `run.child` and deinits `run`.
fn attachClient(live: *Live, run: *PasteRun, rows: u16) !void {
    run.* = .{
        .live = live,
        .child = try std.process.spawn(testing.io, .{
            .argv = &.{ live.bin, "-L", live.socket, "-f", "/dev/null", "-C", "attach", "-t", "s" },
            .environ_map = &live.env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }),
        .client = undefined,
        .buffer = undefined,
    };
    errdefer run.child.kill(testing.io);
    run.buffer = try testing.allocator.alloc(u8, 1 << 16);
    run.client = ControlClient.init(testing.io, testing.allocator, .{
        .max_scrollback = 10_000,
        .history_line_limit = 2_000,
        .initial_client_size = .{ .columns = 50, .rows = rows },
    }) catch |err| {
        testing.allocator.free(run.buffer);
        return err;
    };
    errdefer run.deinit();
    for (0..600) |_| {
        if (run.client.viewer.panes.count() != 0) break;
        _ = try run.pump(50);
    } else return error.TmuxDidNotAttach;
    try run.settle();
}

fn screenCaseRun(live: *Live, version: []const u8, case: ScreenCase) !void {
    var socket_buffer: [64]u8 = undefined;
    live.socket = try std.fmt.bufPrint(&socket_buffer, "remux-pane-size-live-{d}", .{std.c.getpid()});
    try live.tmux(&.{"kill-server"});
    defer live.tmux(&.{"kill-server"}) catch {};

    try live.tmux(&.{ "new-session", "-d", "-s", "s", "-x", "50", "-y", "12" });
    for (case.options) |option| {
        try live.tmux(&.{ "set-option", "-g", option[0], option[1] });
        const value = try live.output(&.{ "show-options", "-gv", option[0] });
        defer testing.allocator.free(value);
        if (std.mem.eql(u8, value, option[1])) continue;
        try live.print("== {s}: {s}: SKIPPED, this tmux doesn't take these options", .{ version, case.name });
        return;
    }
    live.runs += 1;
    try live.print("== {s}: {s}", .{ version, case.name });

    var keys_buffer: [256]u8 = undefined;
    const before = try std.fmt.bufPrint(&keys_buffer, "seq 1 30; {s}", .{case.before});
    try live.tmux(&.{ "send-keys", "-t", "%0", before, "Enter" });
    for (0..200) |_| {
        const ready = try live.output(&.{
            "display-message", "-p", "-t", "%0", "#{?#{||:#{alternate_on},#{history_size}},1,0}",
        });
        defer testing.allocator.free(ready);
        if (std.mem.eql(u8, ready, "1")) break;
        try sleepMs(25);
    } else return error.PaneProgramDidNotStart;
    try sleepMs(300);

    var run: PasteRun = undefined;
    try attachClient(live, &run, 12);
    defer run.child.kill(testing.io);
    defer run.deinit();
    const attached = try paneSizesEqual(&run, null, "attached");
    {
        const pane = run.client.viewer.panes.get(0).?;
        if (pane.active_screen == .alternate) try live.print(
            "  attached on the alternate screen: normal screen loaded as {d} of {d} rows, scrollbar {s}",
            .{ pane.saved_primary_rows, pane.terminal_owner.terminal.rows, if (pane.bar == null) "not known" else "known" },
        );
    }

    if (case.resize_rows) |rows| {
        try run.client.setClientSize(.{ .columns = 50, .rows = rows });
        try run.settle();
    }

    const link_ms: usize = if (env("REMUX_TMUX_LIVE_LINK_MS")) |text| try std.fmt.parseInt(usize, text, 10) else 0;
    const recaptures = run.recaptures;
    const written = run.written;
    try live.tmux(&.{ "send-keys", "-t", "%0", case.keys, "Enter" });
    for (0..(case.run_ms + 6 * link_ms + 600) / 50) |_| {
        _ = try run.pump(50);
    }
    try run.settle();
    const sizes = try paneSizesEqual(&run, null, "afterwards");
    const mirror = !case.mirror or try mirrorEqualsTmux(&run, 0, "afterwards");
    const wrote = run.written - written;
    const quiet = !case.quiet or wrote == 0;
    try live.print("  {s}, mirror {s}, recaptures {d}, wrote {d} bytes{s}", .{
        if (sizes) "tmux's size and place" else "ANOTHER SIZE OR PLACE",
        if (!case.mirror) "not compared" else if (mirror) "as tmux's" else "DIFFERS",
        run.recaptures - recaptures,
        wrote,
        if (quiet) "" else "   <-- expected none",
    });
    if (!attached or !sizes or !mirror or !quiet) live.mismatches += 1;
}

/// A pane whose layout cell has one row, at the edge where tmux draws pane
/// status lines. Before 3.8 tmux leaves such a pane no row at all.
fn oneRowPaneRun(live: *Live, version: []const u8, status: []const u8, layout: []const u8) !void {
    var socket_buffer: [64]u8 = undefined;
    live.socket = try std.fmt.bufPrint(&socket_buffer, "remux-pane-size-live-{d}", .{std.c.getpid()});
    try live.tmux(&.{"kill-server"});
    defer live.tmux(&.{"kill-server"}) catch {};

    try live.tmux(&.{ "new-session", "-d", "-s", "s", "-x", "50", "-y", "12" });
    try live.tmux(&.{ "set-option", "-g", "pane-border-status", status });
    try live.tmux(&.{ "split-window", "-d", "-v", "-t", "s:" });
    try live.tmux(&.{ "select-layout", "-t", "s:", layout });
    live.runs += 1;
    const sizes = try live.output(&.{ "list-panes", "-t", "s:", "-F", "#{pane_id} #{pane_width}x#{pane_height}" });
    defer testing.allocator.free(sizes);
    std.mem.replaceScalar(u8, sizes, '\n', ',');
    try live.print("== {s}: a one-row cell under pane-border-status {s} (tmux: {s})", .{ version, status, sizes });

    var run: PasteRun = undefined;
    try attachClient(live, &run, 12);
    defer run.child.kill(testing.io);
    defer run.deinit();
    const equal = run.client.viewer.panes.count() == 2 and try paneSizesEqual(&run, null, "attached");
    try live.print("  attached, {s}", .{if (equal) "tmux's sizes and places" else "OTHER SIZES OR PLACES"});

    // A client resize samples every pane, the one tmux counts no rows for
    // among them. A narrower client leaves that pane's rows as they were.
    var resized = true;
    for ([_][2]u16{ .{ 48, 12 }, .{ 50, 14 }, .{ 50, 9 }, .{ 50, 12 } }) |size| {
        const columns, const rows = size;
        try run.client.setClientSize(.{ .columns = columns, .rows = rows });
        try run.settle();
        const after = try live.output(&.{ "list-panes", "-t", "s:", "-F", "#{pane_id} #{pane_width}x#{pane_height}" });
        defer testing.allocator.free(after);
        std.mem.replaceScalar(u8, after, '\n', ',');
        var when_buffer: [64]u8 = undefined;
        const when = try std.fmt.bufPrint(&when_buffer, "resized to {d}x{d}", .{ columns, rows });
        const step = try paneSizesEqual(&run, null, when);
        try live.print("  {s} (tmux: {s}), {s}", .{
            when, after, if (step) "tmux's sizes and places" else "OTHER SIZES OR PLACES",
        });
        resized = resized and step;
    }
    if (!equal or !resized) live.mismatches += 1;
}

test "tmux client panes have a real tmux's sizes under pane status lines and scrollbars" {
    const bin = env("REMUX_TMUX_LIVE_BIN") orelse return error.SkipZigTest;
    const report_path = env("REMUX_TMUX_LIVE_PANE_SIZE_REPORT") orelse return error.SkipZigTest;

    var live: Live = .{
        .bin = bin,
        .gen = "",
        .dir = "",
        .socket = "",
        .env = .init(testing.allocator),
        .report = try std.Io.Dir.createFileAbsolute(testing.io, report_path, .{}),
    };
    defer live.env.deinit();
    defer live.report.close(testing.io);
    try live.env.put("PATH", "/usr/bin:/bin");
    try live.env.put("HOME", env("HOME") orelse "/");
    try live.env.put("TERM", "xterm-256color");
    try live.env.put("LANG", "en_US.UTF-8");
    try live.env.put("SHELL", "/bin/sh");

    const version_result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ bin, "-V" } });
    defer testing.allocator.free(version_result.stdout);
    defer testing.allocator.free(version_result.stderr);
    const version = std.mem.trim(u8, version_result.stdout, " \r\n");

    for (pane_size_cases) |case| {
        _ = paneSizeRun(&live, version, case) catch |err| {
            live.errors += 1;
            try live.print("ERROR {s} {s}: {s}", .{ version, case.name, @errorName(err) });
        };
    }
    alternateScreenRun(&live, version) catch |err| {
        live.errors += 1;
        try live.print("ERROR {s} alternate screen: {s}", .{ version, @errorName(err) });
    };
    try live.print("runs={d} mismatches={d} errors={d}", .{ live.runs, live.mismatches, live.errors });
    try testing.expectEqual(0, live.mismatches);
    try testing.expectEqual(0, live.errors);
}

test "tmux client follows a real tmux's panes through what their layout doesn't show" {
    const bin = env("REMUX_TMUX_LIVE_BIN") orelse return error.SkipZigTest;
    const report_path = env("REMUX_TMUX_LIVE_PANE_SIZE_REPORT") orelse return error.SkipZigTest;

    var live: Live = .{
        .bin = bin,
        .gen = "",
        .dir = "",
        .socket = "",
        .env = .init(testing.allocator),
        .report = try std.Io.Dir.createFileAbsolute(testing.io, report_path, .{}),
    };
    defer live.env.deinit();
    defer live.report.close(testing.io);
    try live.env.put("PATH", "/usr/bin:/bin");
    try live.env.put("HOME", env("HOME") orelse "/");
    try live.env.put("TERM", "xterm-256color");
    try live.env.put("LANG", "en_US.UTF-8");
    try live.env.put("SHELL", "/bin/sh");

    const version_result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ bin, "-V" } });
    defer testing.allocator.free(version_result.stdout);
    defer testing.allocator.free(version_result.stderr);
    const version = std.mem.trim(u8, version_result.stdout, " \r\n");

    for (screen_cases) |case| {
        screenCaseRun(&live, version, case) catch |err| {
            live.errors += 1;
            try live.print("ERROR {s} {s}: {s}", .{ version, case.name, @errorName(err) });
        };
    }
    const one_row_layouts = [_][2][]const u8{
        .{ "top", "9e79,50x12,0,0[50x1,0,0,0,50x10,0,2,1]" },
        .{ "bottom", "b228,50x12,0,0[50x10,0,0,0,50x1,0,11,1]" },
    };
    for (one_row_layouts) |layout| {
        oneRowPaneRun(&live, version, layout[0], layout[1]) catch |err| {
            live.errors += 1;
            try live.print("ERROR {s} one-row cell, status {s}: {s}", .{ version, layout[0], @errorName(err) });
        };
    }
    try live.print("runs={d} mismatches={d} errors={d}", .{ live.runs, live.mismatches, live.errors });
    try testing.expectEqual(0, live.mismatches);
    try testing.expectEqual(0, live.errors);
}
