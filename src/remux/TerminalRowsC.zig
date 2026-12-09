//! Rows of a terminal's primary screen, read as text and added above its
//! oldest row.
//!
//! A host showing part of a terminal's history fills a second terminal, one
//! without a renderer, with more of that history. It reads both as text, finds
//! where the first one's oldest row falls in the second, and has the rows above
//! that place copied into the first. They go into new pages joined above the
//! existing ones, so existing pages and every pin into them keep their
//! identity: the rows a renderer shows and the selection stay on their rows,
//! now further from the top.

const std = @import("std");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");
const String = @import("../main_c.zig").String;
const SharedTerminal = @import("Shared.zig");
const PageFormatter = @import("../terminal/formatter.zig").PageFormatter;

/// ghostty_terminal_rows_info_s
pub const RowsInfo = extern struct {
    total_rows: usize = 0,
    screen_rows: u16 = 0,
    columns: u16 = 0,
    /// The serial of the first page. It changes whenever the first page goes
    /// or its rows move in place (`PageList.invalidateNodeLayout`).
    top: u64 = 0,
};

/// ghostty_terminal_prepend_result_e
pub const PrependResult = enum(c_int) {
    ok,
    refused,
    invalid_input,
    out_of_memory,
};

/// ghostty_terminal_prepend_s
pub const Prepended = extern struct {
    rows: usize = 0,
    limited: bool = false,
};

fn readRows(
    alloc: Allocator,
    shared: *SharedTerminal,
    info: *RowsInfo,
) Allocator.Error![:0]u8 {
    const io = shared.terminal.io();
    shared.mutex.lockUncancelable(io);
    defer shared.mutex.unlock(io);

    const screen = shared.terminal.screens.get(.primary).?;
    const pages = &screen.pages;
    var builder: std.Io.Writer.Allocating = .init(alloc);
    defer builder.deinit();
    var state: PageFormatter.TrailingState = .empty;
    var node = pages.pages.first;
    while (node) |current| : (node = current.next) {
        // A compressed page is read from a copy and stays compressed.
        var page = try current.pagePreservingState(screen.alloc);
        defer page.deinit();
        var formatter: PageFormatter = .init(page.page(), .{
            .emit = .plain,
            .unwrap = false,
            .trim = false,
        });
        formatter.trailing_state = state;
        state = formatter.formatWithState(&builder.writer) catch
            return error.OutOfMemory;
    }
    // Plain text leaves out the line breaks after the last row with text.
    builder.writer.splatByteAll('\n', state.rows -| 1) catch
        return error.OutOfMemory;

    const text = try builder.toOwnedSliceSentinel(0);
    info.* = .{
        .total_rows = pages.total_rows,
        .screen_rows = pages.rows,
        .columns = pages.cols,
        .top = pages.pages.first.?.serial,
    };
    return text;
}

fn prepend(
    destination: *SharedTerminal,
    source: *SharedTerminal,
    rows: usize,
    expected_top: u64,
    out: *Prepended,
) PrependResult {
    std.debug.assert(destination != source);
    const io = destination.terminal.io();
    source.mutex.lockUncancelable(io);
    defer source.mutex.unlock(io);
    destination.mutex.lockUncancelable(io);
    defer destination.mutex.unlock(io);

    const src_screen = source.terminal.screens.get(.primary).?;
    const dst_screen = destination.terminal.screens.get(.primary).?;
    const src = &src_screen.pages;
    const dst = &dst_screen.pages;
    if (rows > src.total_rows) return .invalid_input;

    // The host placed these rows from both primary screens' text. The place
    // holds only while both show that screen at one width and the
    // destination's oldest row is still the one it read.
    if (source.terminal.screens.active_key != .primary or
        destination.terminal.screens.active_key != .primary or
        src.cols != dst.cols or
        dst.pages.first.?.serial != expected_top) return .refused;
    if (rows == 0) return .ok;

    // A viewport at the top follows the top, which moves above it, so once
    // rows are added it is pinned to the row it showed.
    const old_top = dst.pages.first.?;
    const follows_top = dst.viewport == .top;
    defer if (out.rows > 0) {
        if (follows_top) {
            dst.viewport_pin.* = .{ .node = old_top };
            dst.viewport = .pin;
            dst.viewport_pin_row_offset = out.rows;
        }
        if (src_screen.semantic_prompt.seen) dst_screen.semantic_prompt.seen = true;
    };

    // Newest first, so a copy that stops leaves the rows next to the old top.
    const newest = src.pin(.{ .screen = .{ .y = @intCast(rows - 1) } }).?;
    var chunks = newest.pageIterator(.left_up, null);
    while (chunks.next()) |chunk| {
        const count = chunk.end - chunk.start;
        var allocation = dst.allocatePage(chunk.node.capacity()) catch
            return .out_of_memory;
        defer allocation.deinit();
        const page = allocation.page();
        page.size.rows = count;
        page.size.cols = chunk.node.cols();
        {
            var preserved = chunk.node.pagePreservingState(src_screen.alloc) catch
                return .out_of_memory;
            defer preserved.deinit();
            page.cloneFrom(preserved.page(), chunk.start, chunk.end) catch
                return .out_of_memory;
        }
        allocation.finalize(.prepend, .{}) catch |err| switch (err) {
            error.MaxSizeExceeded, error.MaxLinesExceeded => {
                out.limited = true;
                return .ok;
            },
            // The page has rows and columns, and no count is near overflow.
            error.InvalidPageDimensions,
            error.RowCountOverflow,
            error.PageSizeOverflow,
            => unreachable,
        };
        out.rows += count;
    }
    return .ok;
}

pub export fn ghostty_terminal_read_rows(
    terminal: ?*SharedTerminal,
    info_ptr: ?*RowsInfo,
) String {
    const info = info_ptr orelse return .empty;
    info.* = .{};
    const shared = terminal orelse return .empty;
    const text = readRows(global.alloc(), shared, info) catch return .empty;
    return .fromSlice(text);
}

pub export fn ghostty_terminal_prepend_rows(
    destination: ?*SharedTerminal,
    source: ?*SharedTerminal,
    rows: usize,
    expected_top: u64,
    out_ptr: ?*Prepended,
) PrependResult {
    const out = out_ptr orelse return .invalid_input;
    out.* = .{};
    const dst = destination orelse return .invalid_input;
    const src = source orelse return .invalid_input;
    if (dst == src) return .invalid_input;
    return prepend(dst, src, rows, expected_top, out);
}

const testing = std.testing;
const PageList = @import("../terminal/PageList.zig");
const Selection = @import("../terminal/Selection.zig");

/// Wide enough that a page holds a few hundred rows, so a few hundred rows
/// span several pages.
const test_cols = 200;

fn testTerminal(cols: u16) !*SharedTerminal {
    return SharedTerminal.init(testing.io, testing.allocator, .{
        .cols = cols,
        .rows = 10,
        .max_scrollback_bytes = null,
    });
}

fn feed(shared: *SharedTerminal, bytes: []const u8) void {
    var stream = shared.terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(bytes);
}

/// Prints "row{first}" to "row{first + count - 1}" on lines of their own.
fn feedRows(shared: *SharedTerminal, first: usize, count: usize) !void {
    var buf: [32]u8 = undefined;
    for (first..first + count) |n| {
        if (n != first) try shared.terminal.printString("\n");
        try shared.terminal.printString(try std.fmt.bufPrint(&buf, "row{d}", .{n}));
    }
}

fn primaryPages(shared: *SharedTerminal) *PageList {
    return &shared.terminal.screens.get(.primary).?.pages;
}

/// Pages holding the screen's first `rows` rows.
fn pagesFor(pages: *PageList, rows: usize) usize {
    const last = pages.pin(.{ .screen = .{ .y = @intCast(rows - 1) } }).?;
    var count: usize = 1;
    var node = last.node;
    while (node.prev) |prev| : (node = prev) count += 1;
    return count;
}

fn readText(shared: *SharedTerminal, info: *RowsInfo) ![:0]const u8 {
    const text = ghostty_terminal_read_rows(shared, info);
    const ptr = text.ptr orelse return error.ReadFailed;
    return ptr[0..text.len :0];
}

/// What a refused or empty prepend must leave as it was.
const Unchanged = struct {
    text: [:0]const u8,
    info: RowsInfo,
    page_size: usize,
    viewport: PageList.Viewport,

    fn init(shared: *SharedTerminal) !Unchanged {
        var info: RowsInfo = undefined;
        const pages = primaryPages(shared);
        return .{
            .text = try readText(shared, &info),
            .info = info,
            .page_size = pages.page_size,
            .viewport = pages.viewport,
        };
    }

    fn deinit(self: Unchanged) void {
        testing.allocator.free(self.text);
    }

    fn expect(self: Unchanged, shared: *SharedTerminal) !void {
        const now: Unchanged = try .init(shared);
        defer now.deinit();
        try testing.expectEqualStrings(self.text, now.text);
        try testing.expectEqual(self.info, now.info);
        try testing.expectEqual(self.page_size, now.page_size);
        try testing.expectEqual(self.viewport, now.viewport);
    }
};

test "read rows gives one line per row of the primary screen" {
    const shared = try testTerminal(test_cols);
    defer shared.release();
    // A blank first row, rows over several pages, a row wrapped onto the
    // next, a wide character, and blank rows at the end.
    try shared.terminal.printString("\n");
    try feedRows(shared, 0, 700);
    try shared.terminal.printString("\n" ++ "x" ** (test_cols + 50));
    try shared.terminal.printString("\n漢字\n\n\n");
    const pages = primaryPages(shared);
    try testing.expect(pagesFor(pages, pages.total_rows) >= 3);

    var info: RowsInfo = undefined;
    const text = try readText(shared, &info);
    defer testing.allocator.free(text);
    try testing.expectEqual(RowsInfo{
        .total_rows = pages.total_rows,
        .screen_rows = 10,
        .columns = test_cols,
        .top = pages.pages.first.?.serial,
    }, info);
    try testing.expectEqual(info.total_rows, std.mem.count(u8, text, "\n") + 1);
    var lines = std.mem.splitScalar(u8, text, '\n');
    try testing.expectEqualStrings("", lines.next().?);
    for (0..700) |n| {
        var buf: [32]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "row{d}", .{n}), lines.next().?);
    }
    try testing.expectEqualStrings("x" ** test_cols, lines.next().?);
    try testing.expectEqualStrings("x" ** 50, lines.next().?);
    try testing.expectEqualStrings("漢字", lines.next().?);
    for (0..3) |_| try testing.expectEqualStrings("", lines.next().?);
    try testing.expect(lines.next() == null);

    // The primary screen while the alternate one shows.
    feed(shared, "\x1b[?1049halternate");
    var alternate_info: RowsInfo = undefined;
    const alternate = try readText(shared, &alternate_info);
    defer testing.allocator.free(alternate);
    try testing.expectEqualStrings(text, alternate);
    try testing.expectEqual(info, alternate_info);
    feed(shared, "\x1b[?1049l");

    // Compressed history is read without being restored.
    if (pages.compress(.full) != .unsupported) {
        var compressed: usize = 0;
        var node = pages.pages.first;
        while (node) |n| : (node = n.next) {
            if (n.storage() == .compressed) compressed += 1;
        }
        try testing.expect(compressed > 0);
        const again = try readText(shared, &info);
        defer testing.allocator.free(again);
        try testing.expectEqualStrings(text, again);
        node = pages.pages.first;
        while (node) |n| : (node = n.next) {
            if (n.storage() == .compressed) compressed -= 1;
        }
        try testing.expectEqual(0, compressed);
    }
}

test "read rows of a blank terminal and without arguments" {
    const shared = try testTerminal(test_cols);
    defer shared.release();
    var info: RowsInfo = undefined;
    const text = ghostty_terminal_read_rows(shared, &info);
    defer @import("../main_c.zig").ghostty_string_free(text);
    try testing.expectEqualStrings("\n" ** 9, text.ptr.?[0..text.len]);
    try testing.expect(text.sentinel);
    try testing.expectEqual(10, info.total_rows);

    try testing.expect(ghostty_terminal_read_rows(null, &info).ptr == null);
    try testing.expectEqual(RowsInfo{}, info);
    try testing.expect(ghostty_terminal_read_rows(shared, null).ptr == null);
}

const Viewport = enum { top, pinned, pinned_uncached, active };

/// The destination holds the source's rows from `added` on; the source's
/// first `added` rows are prepended to it. With `compressed`, its history is
/// compressed after it was read, as a renderer's idle pass does.
fn expectPrependKeeps(viewport: Viewport, compressed: bool) !void {
    const added = 600;
    const kept = 300;
    const destination = try testTerminal(test_cols);
    defer destination.release();
    const source = try testTerminal(test_cols);
    defer source.release();
    try feedRows(destination, added, kept);
    try feedRows(source, 0, added + kept);
    try testing.expect(pagesFor(primaryPages(source), added) >= 3);

    const screen = destination.terminal.screens.active;
    const pages = &screen.pages;
    switch (viewport) {
        .top => destination.terminal.scrollViewport(.top),
        .pinned => destination.terminal.scrollViewport(.{ .row = 200 }),
        .pinned_uncached => {
            destination.terminal.scrollViewport(.{ .row = 200 });
            pages.viewport_pin_row_offset = null;
        },
        .active => {},
    }
    const offset = pages.scrollbar().offset;
    const pin = try pages.trackPin(pages.pin(.{ .screen = .{ .y = 5 } }).?);
    defer pages.untrackPin(pin);
    try screen.select(Selection.init(
        pages.pin(.{ .screen = .{ .x = 2, .y = 3 } }).?,
        pages.pin(.{ .screen = .{ .x = 4, .y = 7 } }).?,
        false,
    ));
    const selected = try screen.selectionString(testing.allocator, .{
        .sel = screen.selection.?,
        .trim = false,
    });
    defer testing.allocator.free(selected);

    var info: RowsInfo = undefined;
    testing.allocator.free(try readText(destination, &info));
    if (compressed) {
        if (pages.compress(.full) == .unsupported) return error.SkipZigTest;
        try testing.expectEqual(.compressed, pages.pages.first.?.storage());
    }
    var out: Prepended = undefined;
    try testing.expectEqual(
        PrependResult.ok,
        ghostty_terminal_prepend_rows(destination, source, added, info.top, &out),
    );
    try testing.expectEqual(Prepended{ .rows = added, .limited = false }, out);
    pages.assertIntegrity();

    // Every row is the source's, and everything that was on a row still is.
    const want = try readText(source, &info);
    defer testing.allocator.free(want);
    const have = try readText(destination, &info);
    defer testing.allocator.free(have);
    try testing.expectEqualStrings(want, have);
    try testing.expectEqual(offset + added, pages.scrollbar().offset);
    try testing.expectEqual(
        @as(PageList.Viewport, if (viewport == .active) .active else .pin),
        pages.viewport,
    );
    try testing.expectEqual(5 + added, pages.pointFromPin(.screen, pin.*).?.screen.y);
    const reselected = try screen.selectionString(testing.allocator, .{
        .sel = screen.selection.?,
        .trim = false,
    });
    defer testing.allocator.free(reselected);
    try testing.expectEqualStrings(selected, reselected);
}

test "prepend keeps a viewport at the top on its row" {
    try expectPrependKeeps(.top, false);
}

test "prepend keeps a pinned viewport on its row" {
    try expectPrependKeeps(.pinned, false);
    try expectPrependKeeps(.pinned_uncached, false);
}

test "prepend keeps a viewport at the live rows there" {
    try expectPrependKeeps(.active, false);
}

test "prepend joins above compressed history" {
    try expectPrependKeeps(.active, true);
}

test "prepend stops at the destination's history limit and reports what it added" {
    const added = 600;
    const kept = 300;
    const destination = try testTerminal(test_cols);
    defer destination.release();
    const source = try testTerminal(test_cols);
    defer source.release();
    try feedRows(destination, added, kept);
    try feedRows(source, 0, added + kept);
    destination.terminal.scrollViewport(.top);
    const pages = primaryPages(destination);
    var info: RowsInfo = undefined;
    testing.allocator.free(try readText(destination, &info));
    var out: Prepended = undefined;

    // At the limit, nothing fits and nothing changes.
    {
        pages.limits.set(.bytes, pages.page_size);
        try testing.expectEqual(pages.page_size, pages.limits.max(.bytes));
        const unchanged: Unchanged = try .init(destination);
        defer unchanged.deinit();
        try testing.expectEqual(
            PrependResult.ok,
            ghostty_terminal_prepend_rows(destination, source, added, info.top, &out),
        );
        try testing.expectEqual(Prepended{ .rows = 0, .limited = true }, out);
        try unchanged.expect(destination);
    }

    // Room for two pages of the destination's pool. They take the rows above
    // the join on its page, then the page before.
    const item = pages.page_size / pagesFor(pages, pages.total_rows);
    const join = primaryPages(source).pin(.{ .screen = .{ .y = added - 1 } }).?;
    const fits = join.y + 1 + join.node.prev.?.rows();
    try testing.expect(fits < added);
    pages.limits.set(.bytes, pages.page_size + 2 * item);
    try testing.expectEqual(pages.page_size + 2 * item, pages.limits.max(.bytes));
    try testing.expectEqual(
        PrependResult.ok,
        ghostty_terminal_prepend_rows(destination, source, added, info.top, &out),
    );
    try testing.expectEqual(Prepended{ .rows = fits, .limited = true }, out);
    pages.assertIntegrity();
    try testing.expectEqual(fits, pages.scrollbar().offset);

    // The destination's rows are the source's from the first one added.
    var source_info: RowsInfo = undefined;
    const want = try readText(source, &source_info);
    defer testing.allocator.free(want);
    const have = try readText(destination, &info);
    defer testing.allocator.free(have);
    var start: usize = 0;
    for (0..added - fits) |_| start = std.mem.indexOfScalarPos(u8, want, start, '\n').? + 1;
    try testing.expectEqualStrings(want[start..], have);
}

test "prepend refuses rows that no longer fit the destination" {
    const destination = try testTerminal(test_cols);
    defer destination.release();
    const source = try testTerminal(test_cols);
    defer source.release();
    try feedRows(destination, 600, 600);
    try feedRows(source, 0, 1200);
    destination.terminal.scrollViewport(.top);
    const pages = primaryPages(destination);
    var out: Prepended = undefined;

    // The alternate screen shows in either terminal.
    for ([_]*SharedTerminal{ destination, source }) |alternate| {
        feed(alternate, "\x1b[?1049h");
        defer feed(alternate, "\x1b[?1049l");
        const unchanged: Unchanged = try .init(destination);
        defer unchanged.deinit();
        try testing.expectEqual(
            PrependResult.refused,
            ghostty_terminal_prepend_rows(destination, source, 600, unchanged.info.top, &out),
        );
        try testing.expectEqual(Prepended{}, out);
        try unchanged.expect(destination);
    }

    // The source has another width.
    {
        const narrower = try testTerminal(test_cols - 1);
        defer narrower.release();
        try feedRows(narrower, 0, 1200);
        const unchanged: Unchanged = try .init(destination);
        defer unchanged.deinit();
        try testing.expectEqual(
            PrependResult.refused,
            ghostty_terminal_prepend_rows(destination, narrower, 600, unchanged.info.top, &out),
        );
        try testing.expectEqual(Prepended{}, out);
        try unchanged.expect(destination);
    }

    // The destination's history was cleared, or pruned at its limit, since
    // it was read.
    for ([_]enum { cleared, pruned }{ .cleared, .pruned }) |change| {
        var info: RowsInfo = undefined;
        testing.allocator.free(try readText(destination, &info));
        switch (change) {
            .cleared => feed(destination, "\x1b[3J"),
            .pruned => {
                pages.limits.set(.bytes, pages.page_size);
                var n: usize = 0;
                while (pages.pages.first.?.serial == info.top) : (n += 1) {
                    try testing.expect(n < 2000);
                    try destination.terminal.printString("\nrow");
                }
            },
        }
        try testing.expect(pages.pages.first.?.serial != info.top);
        const unchanged: Unchanged = try .init(destination);
        defer unchanged.deinit();
        try testing.expectEqual(
            PrependResult.refused,
            ghostty_terminal_prepend_rows(destination, source, 600, info.top, &out),
        );
        try testing.expectEqual(Prepended{}, out);
        try unchanged.expect(destination);
    }
}

test "prepend rejects invalid input" {
    const destination = try testTerminal(test_cols);
    defer destination.release();
    const source = try testTerminal(test_cols);
    defer source.release();
    try feedRows(source, 0, 20);
    var info: RowsInfo = undefined;
    testing.allocator.free(try readText(destination, &info));
    const unchanged: Unchanged = try .init(destination);
    defer unchanged.deinit();
    var out: Prepended = undefined;

    for ([_]struct { ?*SharedTerminal, ?*SharedTerminal, usize }{
        .{ null, source, 1 },
        .{ destination, null, 1 },
        .{ destination, destination, 1 },
        .{ destination, source, 21 },
    }) |c| {
        out = .{ .rows = 7, .limited = true };
        try testing.expectEqual(
            PrependResult.invalid_input,
            ghostty_terminal_prepend_rows(c[0], c[1], c[2], info.top, &out),
        );
        try testing.expectEqual(Prepended{}, out);
    }
    try testing.expectEqual(
        PrependResult.invalid_input,
        ghostty_terminal_prepend_rows(destination, source, 1, info.top, null),
    );
    try testing.expectEqual(
        PrependResult.ok,
        ghostty_terminal_prepend_rows(destination, source, 0, info.top, &out),
    );
    try testing.expectEqual(Prepended{}, out);
    try unchanged.expect(destination);
}

fn expectStructLayout(comptime Zig: type, comptime C: type) !void {
    try testing.expectEqual(@sizeOf(Zig), @sizeOf(C));
    try testing.expectEqual(@alignOf(Zig), @alignOf(C));
    inline for (std.meta.fields(Zig)) |field| {
        try testing.expectEqual(@offsetOf(Zig, field.name), @offsetOf(C, field.name));
    }
}

test "terminal rows C ABI matches ghostty header" {
    const c = @import("ghostty.h");
    try testing.expect(@hasDecl(c, "ghostty_terminal_read_rows"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_prepend_rows"));
    try expectStructLayout(RowsInfo, c.ghostty_terminal_rows_info_s);
    try expectStructLayout(Prepended, c.ghostty_terminal_prepend_s);
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(c.ghostty_terminal_prepend_result_e));
    inline for (.{
        .{ PrependResult.ok, c.GHOSTTY_TERMINAL_PREPEND_RESULT_OK },
        .{ PrependResult.refused, c.GHOSTTY_TERMINAL_PREPEND_RESULT_REFUSED },
        .{ PrependResult.invalid_input, c.GHOSTTY_TERMINAL_PREPEND_RESULT_INVALID_INPUT },
        .{ PrependResult.out_of_memory, c.GHOSTTY_TERMINAL_PREPEND_RESULT_OUT_OF_MEMORY },
    }) |pair| {
        try testing.expectEqual(@as(c_int, @intFromEnum(pair[0])), @as(c_int, pair[1]));
    }
}
