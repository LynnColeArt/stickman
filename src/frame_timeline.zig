//! One-based frame cells. Owners translate their own time base to and from frames.
//! The timeline does not own a clip, an edit history, or a playback clock.
//! Borrowed from the Actamorph studio; see licenses/PROVENANCE.md.
const std = @import("std");
const c = @import("gtk");

pub const cell = 12;
pub const gutter = 156;
pub const ruler_height = 26;
pub const row_height = 26;
pub const range_height = 17;
pub const Range = struct { first: u32, last: u32 };
pub const Handle = enum { start, end };

pub fn trackHeight(rows: usize) c_int {
    return ruler_height + row_height * @as(c_int, @intCast(rows)) + 1;
}

pub const Grid = struct {
    width: c_int,
    first: u32,
    last: u32,

    pub fn init(width: c_int, scroll: f64, last: u32) Grid {
        const end = @max(1, last);
        return .{ .width = @max(width, 0), .first = @intFromFloat(std.math.clamp(@round(scroll), 1, asFloat(end))), .last = end };
    }

    pub fn page(grid: Grid) u32 {
        return @intCast(@max(1, @divTrunc(grid.width - gutter, cell)));
    }

    pub fn visibleEnd(grid: Grid) u32 {
        return @min(grid.last, grid.first +| @as(u32, @intCast(@divTrunc(@max(grid.width - gutter - 1, 0), cell))));
    }

    pub fn left(grid: Grid, frame: u32) f64 {
        return gutter + (asFloat(frame) - asFloat(grid.first)) * cell;
    }

    pub fn frameAt(grid: Grid, x: f64) ?u32 {
        if (x < gutter or x >= asFloat(grid.width)) return null;
        const frame = asFloat(grid.first) + @floor((x - gutter) / cell);
        return if (frame > asFloat(grid.last)) null else @intFromFloat(frame);
    }

    pub fn dragFrame(grid: Grid, x: f64) u32 {
        const frame = asFloat(grid.first) + @floor((x - gutter) / cell);
        return @intFromFloat(std.math.clamp(frame, 1, asFloat(grid.last)));
    }

    fn edges(grid: Grid, range: Range) [2]f64 {
        const limit = asFloat(@max(grid.width, gutter + cell));
        return .{
            std.math.clamp(grid.left(range.first) + 1, gutter + 1, limit - 11),
            std.math.clamp(grid.left(range.last) + cell - 1, gutter + 11, limit - 1),
        };
    }

    pub fn handleAt(grid: Grid, range: Range, x: f64) ?Handle {
        if (x < gutter or x >= asFloat(grid.width)) return null;
        const ends = grid.edges(range);
        const a = @abs(x - ends[0]);
        const b = @abs(x - ends[1]);
        if (@min(a, b) > 10) return null;
        return if (a <= b) .start else .end;
    }

    fn scrollStep(grid: Grid, x: f64) i8 {
        if (x >= asFloat(grid.width) - cell) return 1;
        if (x < gutter + cell) return -1;
        return 0;
    }
};

/// A drag previews its result against the current visible page. The owner
/// decides which frames have keys, and commits only on release. The pointer
/// can hold a handle, a key or the playhead against either edge to scroll.
pub const Drag = struct {
    pub const Target = union(enum) {
        scrub,
        key: u32,
        handle: Handle,
        strip,
    };

    target: Target,
    origin: f64,
    pointer: f64,
    initial_first: u32,
    next_scroll: i64 = 0,

    pub fn begin(grid: Grid, x: f64, target: Target) Drag {
        return .{ .target = target, .origin = x, .pointer = x, .initial_first = grid.first };
    }

    pub fn move(self: *Drag, dx: f64) void {
        self.pointer = self.origin + dx;
    }

    pub fn moved(self: Drag, grid: Grid) bool {
        return self.initial_first != grid.first or @abs(self.pointer - self.origin) >= 3;
    }

    pub fn frame(self: Drag, grid: Grid) u32 {
        const x = if (self.moved(grid)) self.pointer else self.origin;
        return std.math.clamp(grid.dragFrame(x), grid.first, grid.visibleEnd());
    }

    pub fn range(self: Drag, grid: Grid, original: Range) Range {
        if (self.target != .handle or !self.moved(grid)) return original;
        const dest = self.frame(grid);
        return switch (self.target.handle) {
            .start => .{ .first = @min(dest, original.last), .last = original.last },
            .end => .{ .first = original.first, .last = @max(dest, original.first) },
        };
    }

    // Time, not motion event frequency, controls the repeat rate.
    pub fn scroll(self: *Drag, grid: Grid, now: i64) ?u32 {
        if (self.target == .strip or @abs(self.pointer - self.origin) < 3 or now < self.next_scroll) return null;
        const direction = grid.scrollStep(self.pointer);
        if (direction == 0) return null;
        const last_page = (grid.last -| grid.page()) + 1;
        const next = if (direction < 0) @max(1, grid.first -| 1) else @min(last_page, grid.first +| 1);
        if (next == grid.first) return null;
        self.next_scroll = now + 65_000;
        return next;
    }
};

pub fn rowAt(y: f64, rows: usize) ?usize {
    if (y < ruler_height + 1 or y >= asFloat(trackHeight(rows) - 1)) return null;
    const local = y - ruler_height;
    const within = @mod(local, row_height);
    if (within < 1 or within > 24) return null;
    return @intFromFloat(@floor(local / row_height));
}

fn asFloat(value: anytype) f64 {
    return @floatFromInt(value);
}

fn rect(cr: ?*c.cairo_t, x: f64, y: f64, w: f64, height: f64, color: [3]f64) void {
    c.cairo_set_source_rgb(cr, color[0], color[1], color[2]);
    c.cairo_rectangle(cr, x, y, w, height);
    c.cairo_fill(cr);
}

pub const Track = struct {
    label: [:0]const u8,
    span: ?Range = null,
    selected: bool = true,
};

const RGB = [3]f64;

fn ink(cr: ?*c.cairo_t, color: RGB) void {
    c.cairo_set_source_rgb(cr, color[0], color[1], color[2]);
}

pub const Palette = struct {
    background: RGB,
    selected_track: RGB,
    text: RGB,
    track_cell: RGB,
    major_cell: RGB,
    active_cell: RGB,
    tick: RGB,
    range_label: RGB,
    range_line: RGB,
    range_handle: RGB,
    key: RGB,
    selected_key: RGB,
    amplitude: RGB,
    playhead: RGB,

    pub const night: Palette = .{
        .background = .{ 0.13, 0.14, 0.16 },
        .selected_track = .{ 0.20, 0.24, 0.29 },
        .text = .{ 0.87, 0.89, 0.92 },
        .track_cell = .{ 0.29, 0.32, 0.36 },
        .major_cell = .{ 0.33, 0.36, 0.41 },
        .active_cell = .{ 0.46, 0.66, 0.80 },
        .tick = .{ 0.58, 0.61, 0.66 },
        .range_label = .{ 0.94, 0.68, 0.42 },
        .range_line = .{ 0.96, 0.48, 0.15 },
        .range_handle = .{ 1, 0.64, 0.27 },
        .key = .{ 1, 0.72, 0.24 },
        .selected_key = .{ 1, 0.94, 0.68 },
        .amplitude = .{ 0.33, 0.91, 0.77 },
        .playhead = .{ 0.99, 0.31, 0.32 },
    };

    pub const day: Palette = .{
        .background = .{ 0.95, 0.96, 0.97 },
        .selected_track = .{ 0.78, 0.88, 0.87 },
        .text = .{ 0.16, 0.21, 0.26 },
        .track_cell = .{ 0.85, 0.88, 0.91 },
        .major_cell = .{ 0.79, 0.84, 0.88 },
        .active_cell = .{ 0.53, 0.72, 0.84 },
        .tick = .{ 0.40, 0.46, 0.52 },
        .range_label = .{ 0.51, 0.25, 0.08 },
        .range_line = .{ 0.76, 0.32, 0.07 },
        .range_handle = .{ 0.66, 0.27, 0.04 },
        .key = .{ 0.60, 0.36, 0.03 },
        .selected_key = .{ 0.40, 0.23, 0.02 },
        .amplitude = .{ 0.13, 0.43, 0.37 },
        .playhead = .{ 0.79, 0.18, 0.22 },
    };
};

pub const Painter = struct {
    cr: ?*c.cairo_t,
    grid: Grid,
    height: f64,
    palette: Palette,

    pub fn begin(cr: ?*c.cairo_t, grid: Grid, tracks: []const Track, range: Range, palette: Palette) Painter {
        c.cairo_save(cr);
        const painter = Painter{ .cr = cr, .grid = grid, .height = asFloat(trackHeight(tracks.len)), .palette = palette };
        rect(cr, 0, 0, asFloat(grid.width), painter.height + range_height, palette.background);
        const layout = c.pango_cairo_create_layout(cr);
        defer c.g_object_unref(layout);
        const font = c.pango_font_description_from_string("Sans 12px");
        defer c.pango_font_description_free(font);
        c.pango_layout_set_font_description(layout, font);
        c.pango_layout_set_width(layout, (gutter - 16) * c.PANGO_SCALE);
        c.pango_layout_set_ellipsize(layout, c.PANGO_ELLIPSIZE_END);
        for (tracks, 0..) |track, i| {
            const y = ruler_height + row_height * asFloat(i);
            if (track.selected) rect(cr, 0, y, gutter, row_height, palette.selected_track);
            ink(cr, palette.text);
            c.cairo_move_to(cr, 8, y + 5);
            c.pango_layout_set_text(layout, track.label.ptr, -1);
            c.pango_cairo_show_layout(cr, layout);
        }
        painter.drawRange(range);
        c.cairo_rectangle(cr, gutter, 0, asFloat(@max(0, grid.width - gutter)), painter.height);
        c.cairo_clip(cr);
        for (grid.first..@as(usize, grid.visibleEnd()) + 1) |number| {
            const frame: u32 = @intCast(number);
            const x = grid.left(frame);
            for (tracks, 0..) |track, i| {
                const active = if (track.span) |span| frame >= span.first and frame <= span.last else false;
                rect(cr, x, ruler_height + 1 + row_height * asFloat(i), cell - 1, 23, if (active) palette.active_cell else if (frame % 5 == 0) palette.major_cell else palette.track_cell);
            }
            const major = frame == 1 or frame % 5 == 0;
            rect(cr, x + 5, if (major) 18 else 22, 1, if (major) 7 else 3, palette.tick);
            if (major) {
                var buf: [16]u8 = undefined;
                ink(cr, palette.text);
                c.cairo_set_font_size(cr, 11);
                c.cairo_move_to(cr, x + 2, 14);
                c.cairo_show_text(cr, std.fmt.bufPrintZ(&buf, "{d}", .{frame}) catch unreachable);
            }
        }
        return painter;
    }

    fn drawRange(painter: Painter, range: Range) void {
        const cr = painter.cr;
        const y = painter.height;
        const edges = painter.grid.edges(range);
        var buf: [32]u8 = undefined;
        ink(cr, painter.palette.range_label);
        c.cairo_set_font_size(cr, 10);
        c.cairo_move_to(cr, 9, y + 12);
        c.cairo_show_text(cr, std.fmt.bufPrintZ(&buf, "{d} – {d}", .{ range.first, range.last }) catch unreachable);
        rect(cr, edges[0], y + 10, edges[1] - edges[0], 3, painter.palette.range_line);
        for (edges, [_]f64{ 1, -1 }) |x, dir| {
            ink(cr, painter.palette.range_handle);
            c.cairo_move_to(cr, x, y + 1);
            c.cairo_line_to(cr, x + dir * 7, y + 5);
            c.cairo_line_to(cr, x + dir * 2, y + 9);
            c.cairo_line_to(cr, x + dir * 2, y + 14);
            c.cairo_line_to(cr, x, y + 14);
            c.cairo_close_path(cr);
            c.cairo_fill(cr);
        }
    }

    pub fn key(painter: Painter, row: usize, frame: u32, selected: bool) void {
        const cr = painter.cr;
        if (frame < painter.grid.first or frame > painter.grid.visibleEnd()) return;
        const x = painter.grid.left(frame) + cell / 2;
        const y = ruler_height + 14 + asFloat(row) * row_height;
        ink(cr, if (selected) painter.palette.selected_key else painter.palette.key);
        const size: f64 = if (selected) 5.5 else 4.5;
        c.cairo_move_to(cr, x, y - size);
        c.cairo_line_to(cr, x + size, y);
        c.cairo_line_to(cr, x, y + size);
        c.cairo_line_to(cr, x - size, y);
        c.cairo_close_path(cr);
        c.cairo_fill(cr);
    }

    pub fn amplitude(painter: Painter, row: usize, frame: u32, part: usize, peak: f64) void {
        const top = ruler_height + 13 + asFloat(row) * row_height;
        const x = painter.grid.left(frame) + 1 + asFloat(part) * 2;
        const height = @max(0.5, 10 * std.math.clamp(peak, 0, 1));
        rect(painter.cr, x, top - height, 1.5, 2 * height, painter.palette.amplitude);
    }

    pub fn finish(painter: Painter, selected: u32) void {
        const cr = painter.cr;
        defer c.cairo_restore(cr);
        if (selected < painter.grid.first or selected > painter.grid.visibleEnd()) return;
        const x = painter.grid.left(selected);
        rect(cr, x + 5, 17, 2, painter.height - 17, painter.palette.playhead);
        c.cairo_move_to(cr, x, 0);
        c.cairo_line_to(cr, x + cell, 0);
        c.cairo_line_to(cr, x + cell, 14);
        c.cairo_line_to(cr, x + cell / 2, 21);
        c.cairo_line_to(cr, x, 14);
        c.cairo_close_path(cr);
        c.cairo_fill(cr);
    }
};

test "scroll and hit testing agree on a partial last cell and long takes" {
    const g = Grid.init(gutter + 3 * cell + 1, 90_000.7, 150_000);
    try std.testing.expectEqual(3, g.page());
    try std.testing.expectEqual(90_004, g.visibleEnd());
    for (g.first..g.visibleEnd() + 1) |n| {
        const frame: u32 = @intCast(n);
        try std.testing.expectEqual(frame, g.frameAt(g.left(frame)).?);
    }
    try std.testing.expect(g.frameAt(gutter - 1) == null);
    try std.testing.expect(g.frameAt(asFloat(g.width)) == null);
    try std.testing.expectEqual(1, g.dragFrame(-2_000_000));
    try std.testing.expectEqual(g.last, g.dragFrame(2_000_000));
}

test "one-frame handles, clipped ranges and empty space after a take" {
    const g = Grid.init(gutter + 5 * cell, 2, 4);
    const single = Range{ .first = 3, .last = 3 };
    try std.testing.expectEqual(Handle.start, g.handleAt(single, g.left(3) + 2).?);
    try std.testing.expectEqual(Handle.end, g.handleAt(single, g.left(3) + 10).?);
    try std.testing.expect(g.frameAt(g.left(5)) == null);
    try std.testing.expectEqual(Handle.start, g.handleAt(.{ .first = 1, .last = 4 }, gutter + 1).?);
    try std.testing.expect(Grid.init(0, 0, 0).frameAt(0) == null);
}

test "ruler and range strip do not steal key drags from any track" {
    try std.testing.expectEqual(53, trackHeight(1));
    try std.testing.expect(rowAt(14, 1) == null);
    try std.testing.expect(rowAt(53, 1) == null);
    for (0..4) |i| try std.testing.expectEqual(i, rowAt(40 + asFloat(i) * row_height, 4).?);
    try std.testing.expect(rowAt(asFloat(trackHeight(4)), 4) == null);
}

test "range changes are previews until release and returning to the handle is a no-op" {
    const g = Grid.init(gutter + 20 * cell, 10, 90);
    const original = Range{ .first = 8, .last = 19 };
    var pointer = Drag.begin(g, gutter + 2, .{ .handle = .start });
    try std.testing.expectEqual(original, pointer.range(g, original));
    pointer.move(12 * 4);
    try std.testing.expectEqual(Range{ .first = 14, .last = 19 }, pointer.range(g, original));
    pointer.move(12 * 14);
    try std.testing.expectEqual(Range{ .first = 19, .last = 19 }, pointer.range(g, original));
    pointer.move(1);
    try std.testing.expectEqual(original, pointer.range(g, original));
    pointer.target = .{ .handle = .end };
    pointer.move(-400);
    try std.testing.expectEqual(Range{ .first = 8, .last = 10 }, pointer.range(g, original));
}

test "a held drag tracks the visible edge without scrolling beyond either end" {
    const g = Grid.init(gutter + 10 * cell, 1, 151);
    var pointer = Drag.begin(g, gutter + 2, .scrub);
    try std.testing.expect(pointer.scroll(g, 0) == null);
    pointer.move(1000);
    try std.testing.expectEqual(10, pointer.frame(g));
    try std.testing.expectEqual(2, pointer.scroll(g, 100).?);
    const moved = Grid.init(g.width, 2, g.last);
    try std.testing.expect(pointer.scroll(moved, 65_099) == null);
    try std.testing.expectEqual(3, pointer.scroll(moved, 65_100).?);
    try std.testing.expectEqual(11, pointer.frame(moved));
    try std.testing.expect(pointer.scroll(Grid.init(g.width, 142, 151), 200_000) == null);
    pointer.move(-100);
    try std.testing.expectEqual(1, pointer.scroll(moved, 200_000).?);
    try std.testing.expect(pointer.scroll(g, 300_000) == null);
}
test "a small hand movement on a key boundary cannot commit a different frame" {
    const grid = Grid.init(gutter + 6 * cell, 1, 20);
    var pointer = Drag.begin(grid, gutter + cell, .{ .key = 2 });
    pointer.move(-1);
    try std.testing.expectEqual(2, pointer.frame(grid));
    pointer.move(-4);
    try std.testing.expectEqual(1, pointer.frame(grid));
    pointer.target = .strip;
    try std.testing.expect(pointer.scroll(grid, 500_000) == null);
}
