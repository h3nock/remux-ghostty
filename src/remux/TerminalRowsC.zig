//! Rows of a terminal's primary screen, read as text and added above its
//! oldest row.
//!
//! A host showing part of a terminal's history fills a second terminal, one
//! without a renderer, with more of that history. It reads both as text, finds
//! where the first one's oldest row falls in the second, and has the rows above
//! that place copied into the first. When the place falls inside a row, the
//! row's part before it is copied as a row of its own, so the text above the
//! place is the second terminal's, neither repeated nor cut. The rows go into
//! new pages joined above the existing ones, so existing pages and every pin
//! into them keep their identity: the rows a renderer shows and the selection
//! stay on their rows, now further from the top.

const std = @import("std");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");
const String = @import("../main_c.zig").String;
const SharedTerminal = @import("Shared.zig");
const PageFormatter = @import("../terminal/formatter.zig").PageFormatter;
const pagepkg = @import("../terminal/page.zig");
const CellCountInt = @import("../terminal/size.zig").CellCountInt;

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

/// The cell at which `offset` bytes of row `y`'s line in `readRows`'s text
/// end. The plain formatter writes a row's cells from the left: a character
/// as its codepoints in UTF-8 (U+FFFD for one that has none), an empty cell
/// as a space when text follows it, and a wide character's spacer as nothing.
/// Null unless the bytes end where a cell starts and text is left after it.
fn joinCell(page: *const pagepkg.Page, y: usize, offset: usize) ?CellCountInt {
    const cells = page.getCells(page.getRow(y));
    var bytes: usize = 0;
    for (cells, 0..) |*cell, x| {
        switch (cell.wide) {
            .spacer_tail, .spacer_head => continue,
            .narrow, .wide => {},
        }
        if (bytes >= offset) {
            if (bytes != offset or !pagepkg.Cell.hasTextAny(cells[x..])) return null;
            return @intCast(x);
        }
        if (!cell.hasText()) {
            bytes += 1;
            continue;
        }
        bytes += std.unicode.utf8CodepointSequenceLength(cell.codepoint()) catch 3;
        if (cell.hasGrapheme()) for (page.lookupGrapheme(cell).?) |cp| {
            bytes += std.unicode.utf8CodepointSequenceLength(cp) catch 3;
        };
    }
    return null;
}

fn prepend(
    destination: *SharedTerminal,
    source: *SharedTerminal,
    rows: usize,
    offset: usize,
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
    // The whole rows, and with an offset the start of the row after them.
    if (rows > src.total_rows or (offset > 0 and rows == src.total_rows))
        return .invalid_input;
    const added = rows + @intFromBool(offset > 0);

    // The host placed these rows from both primary screens' text. The place
    // holds only while both show that screen at one width and the
    // destination's oldest row is still the one it read.
    if (source.terminal.screens.active_key != .primary or
        destination.terminal.screens.active_key != .primary or
        src.cols != dst.cols or
        dst.pages.first.?.serial != expected_top) return .refused;
    if (added == 0) return .ok;

    const newest = src.pin(.{ .screen = .{ .y = @intCast(added - 1) } }).?;
    const join: CellCountInt = if (offset == 0) 0 else join: {
        var page = newest.node.pagePreservingState(src_screen.alloc) catch
            return .out_of_memory;
        defer page.deinit();
        break :join joinCell(page.page(), newest.y, offset) orelse
            return .invalid_input;
    };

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
    var chunks = newest.pageIterator(.left_up, null);
    var partial = offset > 0;
    while (chunks.next()) |chunk| : (partial = false) {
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
            const src_page = preserved.page();
            const whole = if (partial) chunk.end - 1 else chunk.end;
            page.cloneFrom(src_page, chunk.start, whole) catch
                return .out_of_memory;
            // The row the join falls in, up to the join, ending in a hard
            // break: the rest of it begins the destination's first row.
            if (partial) {
                const src_row = src_page.getRow(whole);
                const dst_row = page.getRow(whole - chunk.start);
                page.clonePartialRowFrom(src_page, dst_row, src_row, 0, join) catch
                    return .out_of_memory;
                dst_row.wrap_continuation = src_row.wrap_continuation;
            }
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
    offset: usize,
    expected_top: u64,
    out_ptr: ?*Prepended,
) PrependResult {
    const out = out_ptr orelse return .invalid_input;
    out.* = .{};
    const dst = destination orelse return .invalid_input;
    const src = source orelse return .invalid_input;
    if (dst == src) return .invalid_input;
    return prepend(dst, src, rows, offset, expected_top, out);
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
        ghostty_terminal_prepend_rows(destination, source, added, 0, info.top, &out),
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
            ghostty_terminal_prepend_rows(destination, source, added, 0, info.top, &out),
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
        ghostty_terminal_prepend_rows(destination, source, added, 0, info.top, &out),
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
            ghostty_terminal_prepend_rows(destination, source, 600, 0, unchanged.info.top, &out),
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
            ghostty_terminal_prepend_rows(destination, narrower, 600, 0, unchanged.info.top, &out),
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
            ghostty_terminal_prepend_rows(destination, source, 600, 0, info.top, &out),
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

    // The source's rows are "row0" to "row19".
    for ([_]struct { ?*SharedTerminal, ?*SharedTerminal, usize, usize }{
        .{ null, source, 1, 0 },
        .{ destination, null, 1, 0 },
        .{ destination, destination, 1, 0 },
        .{ destination, source, 21, 0 },
        .{ destination, source, 20, 1 },
        .{ destination, source, 0, 4 },
        .{ destination, source, 0, 40 },
    }) |c| {
        out = .{ .rows = 7, .limited = true };
        try testing.expectEqual(
            PrependResult.invalid_input,
            ghostty_terminal_prepend_rows(c[0], c[1], c[2], c[3], info.top, &out),
        );
        try testing.expectEqual(Prepended{}, out);
    }
    try testing.expectEqual(
        PrependResult.invalid_input,
        ghostty_terminal_prepend_rows(destination, source, 1, 0, info.top, null),
    );
    try testing.expectEqual(
        PrependResult.ok,
        ghostty_terminal_prepend_rows(destination, source, 0, 0, info.top, &out),
    );
    try testing.expectEqual(Prepended{}, out);
    try unchanged.expect(destination);
}

test "a join offset counts the bytes of the row's line" {
    const shared = try testTerminal(20);
    defer shared.release();
    // Grapheme clustering on, as core runs: an empty cell skipped over, a
    // wide character, a combining mark, a written space and a flag.
    feed(shared, "\x1b[?2027ha\x1b[2C漢e\u{301} 🇺🇸x");
    var info: RowsInfo = undefined;
    const text = try readText(shared, &info);
    defer testing.allocator.free(text);
    const line = "a  漢e\u{301} 🇺🇸x";
    try testing.expectEqualStrings(line, text[0..line.len]);

    const pin = primaryPages(shared).pin(.{ .screen = .{} }).?;
    const page = pin.node.page();
    // Each character's first byte, and the cell it starts.
    for ([_]struct { usize, CellCountInt }{
        .{ 1, 1 }, .{ 2, 2 }, .{ 3, 3 }, .{ 6, 5 }, .{ 9, 6 }, .{ 10, 7 }, .{ 18, 9 },
    }) |c| try testing.expectEqual(@as(?CellCountInt, c[1]), joinCell(page, pin.y, c[0]));
    // Inside the wide character, between a letter and its mark, inside the
    // flag, at the end of the line and past it.
    for ([_]usize{ 4, 5, 7, 8, 11, 14, 17, 19, 30 }) |offset| {
        try testing.expectEqual(null, joinCell(page, pin.y, offset));
    }
}

/// Where `marker` starts in a terminal's text, as the host's join places it:
/// the rows before its row, the bytes of its row's line before it, and the
/// bytes of the whole text before it.
const Join = struct { rows: usize, offset: usize, at: usize };

fn joinAt(text: []const u8, marker: []const u8) Join {
    const at = std.mem.indexOf(u8, text, marker).?;
    const line = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |i| i + 1 else 0;
    return .{ .rows = std.mem.count(u8, text[0..at], "\n"), .offset = at - line, .at = at };
}

/// The text without the bytes in `drop`.
fn without(text: []const u8, comptime drop: []const u8) ![]u8 {
    var kept: std.ArrayList(u8) = .empty;
    errdefer kept.deinit(testing.allocator);
    for (text) |c| {
        if (std.mem.indexOfScalar(u8, drop, c) == null) try kept.append(testing.allocator, c);
    }
    return kept.toOwnedSlice(testing.allocator);
}

fn expectSameWithout(want: []const u8, have: []const u8, comptime drop: []const u8) !void {
    const want_kept = try without(want, drop);
    defer testing.allocator.free(want_kept);
    const have_kept = try without(have, drop);
    defer testing.allocator.free(have_kept);
    try testing.expectEqualStrings(want_kept, have_kept);
}

/// Joins `source` above `destination` where `marker`, the destination's first
/// characters, falls in the source's text. Without spaces and line breaks, as
/// the host compares them, the destination's text is then the source's. With
/// `exact`, it is the source's up to the join, a line break, and its own text
/// before, and the same as the source's without line breaks: there is no empty
/// cell at the end of the cut row, which a line leaves out.
fn expectJoin(
    destination: *SharedTerminal,
    source: *SharedTerminal,
    marker: []const u8,
    exact: bool,
) !Join {
    var info: RowsInfo = undefined;
    const before = try readText(destination, &info);
    defer testing.allocator.free(before);
    var source_info: RowsInfo = undefined;
    const want = try readText(source, &source_info);
    defer testing.allocator.free(want);
    try testing.expect(std.mem.startsWith(u8, before, marker));
    const join = joinAt(want, marker);

    var out: Prepended = undefined;
    try testing.expectEqual(
        PrependResult.ok,
        ghostty_terminal_prepend_rows(destination, source, join.rows, join.offset, info.top, &out),
    );
    try testing.expectEqual(Prepended{ .rows = join.rows + @intFromBool(join.offset > 0) }, out);
    primaryPages(destination).assertIntegrity();

    const have = try readText(destination, &info);
    defer testing.allocator.free(have);
    try expectSameWithout(want, have, " \n");
    if (exact) {
        const sep: []const u8 = if (join.offset > 0) "\n" else "";
        const expected = try std.mem.concat(testing.allocator, u8, &.{ want[0..join.at], sep, before });
        defer testing.allocator.free(expected);
        try testing.expectEqualStrings(expected, have);
        try expectSameWithout(want, have, "\n");
    }
    return join;
}

/// Row `y`'s cells up to `end` as VT, styles included.
fn vtRow(pages: *PageList, y: u32, end: CellCountInt) ![]u8 {
    var builder: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer builder.deinit();
    var formatter: @import("../terminal/formatter.zig").PageListFormatter = .init(pages, .vt);
    formatter.top_left = pages.pin(.{ .screen = .{ .y = y } }).?;
    formatter.bottom_right = pages.pin(.{ .screen = .{ .x = end - 1, .y = y } }).?;
    try formatter.format(&builder.writer);
    return builder.toOwnedSlice();
}

test "prepend cuts the row the join falls in" {
    const destination = try testTerminal(test_cols);
    defer destination.release();
    const source = try testTerminal(test_cols);
    defer source.release();
    // A line wrapped over three rows of the source, with a styled run and a
    // wide character just before the join, which falls inside its last row.
    // The destination's output starts at the join.
    const tail = "JOIN" ++ "y" ** 300;
    try feedRows(source, 0, 700);
    feed(source, "\r\n" ++ "x" ** 450 ++ "\x1b[1;31mred漢\x1b[0m" ++ tail ++ "\r\n");
    try feedRows(source, 700, 40);
    feed(destination, tail ++ "\r\n");
    try feedRows(destination, 700, 40);
    try testing.expect(pagesFor(primaryPages(source), 700) >= 3);

    const join = try expectJoin(destination, source, "JOIN", true);
    try testing.expectEqual(50 + "red漢".len, join.offset);

    // The cut row holds the source row's cells before the join, styles and
    // wide character included, and breaks there; it continues the row above.
    const y: u32 = @intCast(join.rows);
    const pages = primaryPages(destination);
    const have = try vtRow(pages, y, test_cols);
    defer testing.allocator.free(have);
    const want = try vtRow(primaryPages(source), y, 55);
    defer testing.allocator.free(want);
    try testing.expect(std.mem.indexOf(u8, want, "\x1b[") != null);
    try testing.expectEqualStrings(want, have);
    const cut = pages.pin(.{ .screen = .{ .y = y } }).?.rowAndCell().row;
    try testing.expect(!cut.wrap and cut.wrap_continuation);
    try testing.expect(pages.pin(.{ .screen = .{ .y = y - 1 } }).?.rowAndCell().row.wrap);
}

test "prepends in sequence each land where the text puts them" {
    // The full output, a later part of it, and the destination's, each
    // starting inside a line, so both joins fall inside a row.
    const later = "FIRST" ++ "b" ** 500 ++ "\r\n" ++ "c" ** 300 ++ "\x1b[32m漢\x1b[0m" ++ "JOIN" ++ "d" ** 100 ++ "\r\n";
    const full = try testTerminal(test_cols);
    defer full.release();
    try feedRows(full, 0, 700);
    feed(full, "\r\n" ++ "a" ** 250 ++ later);
    try feedRows(full, 700, 40);
    const part = try testTerminal(test_cols);
    defer part.release();
    feed(part, later);
    try feedRows(part, 700, 40);
    const destination = try testTerminal(test_cols);
    defer destination.release();
    feed(destination, "JOIN" ++ "d" ** 100 ++ "\r\n");
    try feedRows(destination, 700, 40);

    const first = try expectJoin(destination, part, "JOIN", true);
    try testing.expectEqual(100 + "漢".len, first.offset);
    const second = try expectJoin(destination, full, "FIRST", true);
    try testing.expectEqual(50, second.offset);
}

test "prepend cuts a row after cells never written, and a row alone" {
    // A prompt's shape: a gap of empty cells just before the join. The cut row
    // keeps them, but its line leaves them out, since no text follows.
    {
        const destination = try testTerminal(test_cols);
        defer destination.release();
        const source = try testTerminal(test_cols);
        defer source.release();
        const tail = "JOIN" ++ "y" ** 300 ++ "\r\n";
        feed(source, "x" ** 250 ++ "\x1b[1;31m漢\x1b[0m\x1b[3C" ++ tail);
        try feedRows(source, 700, 40);
        feed(destination, tail);
        try feedRows(destination, 700, 40);

        const join = try expectJoin(destination, source, "JOIN", false);
        try testing.expectEqual(Join{ .rows = 1, .offset = 50 + "漢".len + 3, .at = join.at }, join);
        const have = try vtRow(primaryPages(destination), 1, test_cols);
        defer testing.allocator.free(have);
        const want = try vtRow(primaryPages(source), 1, 55);
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, have);
        const pin = primaryPages(destination).pin(.{ .screen = .{ .y = 1 } }).?;
        const cut = pin.rowAndCell().row;
        try testing.expect(!cut.wrap and cut.wrap_continuation);
        const cells = pin.node.page().getCells(cut);
        for (cells[52..55]) |cell| try testing.expect(cell.isEmpty());
        try testing.expect(cells[50].wide == .wide and cells[55].isEmpty());
    }

    // The join inside the source's first row: the cut row is all that is
    // added, alone on its page.
    {
        const destination = try testTerminal(test_cols);
        defer destination.release();
        const source = try testTerminal(test_cols);
        defer source.release();
        feed(source, "abc" ++ "JOIN" ++ "z" ** 50 ++ "\r\n");
        try feedRows(source, 700, 40);
        feed(destination, "JOIN" ++ "z" ** 50 ++ "\r\n");
        try feedRows(destination, 700, 40);
        const join = try expectJoin(destination, source, "JOIN", true);
        try testing.expectEqual(Join{ .rows = 0, .offset = 3, .at = 3 }, join);
    }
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
