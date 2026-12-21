//! The Animation panel: the borrowed frame timeline plus transport and key
//! editing. One row per bend track, drawn and hit-tested by frame_timeline;
//! edits go through the shared commit path so history and the two revision
//! clocks stay honest. Pure helpers are unit-tested headlessly.
const std = @import("std");
const core = @import("core");
const c = @import("c.zig").api;
const edits = @import("edits.zig");
const ui = @import("ui.zig");
const timeline = core.frame_timeline;
const anim_mod = core.animation;

pub const Panel = struct {
    strip: ?*c.GtkWidget = null,
    box: ?*c.GtkWidget = null,
    fps_entry: ?*c.GtkWidget = null,
    name_entry: ?*c.GtkWidget = null,
    rename_entry: ?*c.GtkWidget = null,
    renaming: ?DisplayRow = null,
    frame_entry: ?*c.GtkWidget = null,
    bend_entries: [3]?*c.GtkWidget = @splat(null),
    weight_entry: ?*c.GtkWidget = null,
    loop_toggle: ?*c.GtkWidget = null,
    play_button: ?*c.GtkWidget = null,
    play_icon: ?*c.GtkWidget = null,
    start_entry: ?*c.GtkWidget = null,
    end_entry: ?*c.GtkWidget = null,
    row_adjustment: ?*anyopaque = null,
    time_adjustment: ?*anyopaque = null,
    rest_toggle: ?*c.GtkWidget = null,
    first_row: usize = 0,
    selected_layer: ?u32 = null,
    rest_edit: bool = false,
    scroll_frame: u32 = 1,
    selected_row: ?usize = null,
    playhead: u32 = 1,
    drag: ?timeline.Drag = null,
    drag_key: ?DragKey = null,
};

const DragKey = struct { row: usize, from: u32 };
const visible_rows = 5;
const DisplayRow = struct { layer: ?u32 = null, track: ?usize = null, object: bool = false };

/// Seconds mapping to a one-based display frame under the current fps.
pub fn secondsForFrame(frame: u32, fps: u32) f64 {
    return @as(f64, @floatFromInt(frame - 1)) / @as(f64, @floatFromInt(@max(1, fps)));
}

pub fn createPanel(root: ?*c.GtkWidget) void {
    const content = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
    c.gtk_container_set_border_width(content, 6);
    ui.pack(root, content, false);
    const transport = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    ui.pack(content, transport, false);
    const play = c.gtk_button_new();
    const play_icon = c.gtk_image_new_from_icon_name("media-playback-start-symbolic", c.GTK_ICON_SIZE_BUTTON);
    c.gtk_container_add(play, play_icon);
    c.gtk_widget_set_size_request(play, 44, -1);
    signal(play, "clicked", &playToggled);
    ui.pack(transport, play, false);
    _ = ui.button(transport, "Stop", &stopClicked);
    ui.pack(transport, ui.label("Frame"), false);
    const frame_entry = numberEntry(transport, "1", "Frame number · Enter to seek");
    signal(frame_entry, "activate", &frameChanged);
    _ = ui.button(transport, "Go", &goClicked);
    ui.pack(transport, ui.label("FPS"), false);
    const fps = numberEntry(transport, "30", "Frames per second · Enter to apply");
    signal(fps, "activate", &fpsChanged);
    const loop_toggle = c.gtk_check_button_new_with_label("Loop playback");
    ui.pack(transport, loop_toggle, false);
    signal(loop_toggle, "toggled", &loopToggled);
    _ = ui.button(transport, "Add object layer", &ui.addClicked);
    const rest = c.gtk_check_button_new_with_label("Edit rest");
    c.gtk_widget_set_tooltip_text(rest, "Edit the base figure instead of recording pose keys");
    ui.pack(transport, rest, false);
    signal(rest, "toggled", &restToggled);
    ui.pack(transport, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0), true);
    ui.pack(transport, ui.label("Export frames"), false);
    const start_entry = numberEntry(transport, "1", "First exported frame");
    const end_entry = numberEntry(transport, "1", "Last exported frame");
    signal(start_entry, "activate", &rangeEntered);
    signal(end_entry, "activate", &rangeEntered);
    _ = ui.button(transport, "All", &clearExportRange);

    const keys = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 5);
    ui.pack(content, keys, false);
    _ = ui.button(keys, "Set key", &addKeyClicked);
    _ = ui.button(keys, "Delete key", &deleteKeyClicked);
    ui.pack(keys, ui.label("Bend °"), false);
    var bend_entries: [3]?*c.GtkWidget = undefined;
    for ([_][*:0]const u8{ "X", "Y", "Z" }, 0..) |axis, i| {
        ui.pack(keys, ui.label(axis), false);
        bend_entries[i] = numberEntry(keys, "0", "Local branch bend in degrees");
    }
    _ = ui.button(keys, "Key branch", &keyBranchClicked);
    ui.pack(keys, ui.label("Weight"), false);
    const weight_entry = numberEntry(keys, "0", "Weight for selected shape row");
    const name_entry = c.gtk_entry_new();
    c.gtk_entry_set_width_chars(name_entry, 10);
    c.gtk_widget_set_tooltip_text(name_entry, "Name for the captured shape");
    ui.pack(keys, name_entry, false);
    _ = ui.button(keys, "Capture shape", &captureClicked);
    _ = ui.button(keys, "Delete shape", &deleteShapeClicked);
    ui.pack(keys, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0), true);
    _ = ui.button(keys, "‹", &pageLeft);
    _ = ui.button(keys, "›", &pageRight);

    const grid_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    ui.pack(content, grid_row, false);
    const strip = c.gtk_drawing_area_new();
    c.gtk_widget_set_can_focus(strip, 1);
    c.gtk_widget_set_size_request(strip, 300, timeline.trackHeight(visible_rows) + timeline.range_height + 2);
    c.gtk_widget_add_events(strip, c.GDK_BUTTON_PRESS_MASK | c.GDK_BUTTON_RELEASE_MASK | c.GDK_POINTER_MOTION_MASK | c.GDK_SCROLL_MASK | c.GDK_SMOOTH_SCROLL_MASK);
    signal(strip, "draw", &drawStrip);
    signal(strip, "button-press-event", &stripPress);
    signal(strip, "button-release-event", &stripRelease);
    signal(strip, "motion-notify-event", &stripMotion);
    signal(strip, "scroll-event", &stripScroll);
    const overlay = c.gtk_overlay_new();
    c.gtk_container_add(overlay, strip);
    const rename = c.gtk_entry_new();
    c.gtk_widget_set_name(rename, "layer-name");
    c.gtk_entry_set_width_chars(rename, 1);
    c.gtk_widget_set_halign(rename, c.GTK_ALIGN_START);
    c.gtk_widget_set_valign(rename, c.GTK_ALIGN_START);
    c.gtk_widget_set_size_request(rename, timeline.gutter - 2, timeline.row_height - 2);
    c.gtk_widget_set_no_show_all(rename, 1);
    c.gtk_overlay_add_overlay(overlay, rename);
    signal(rename, "activate", &renameEntered);
    signal(rename, "key-press-event", &renameKey);
    signal(rename, "focus-out-event", &renameBlur);
    ui.pack(grid_row, overlay, true);
    const row_adjustment = c.gtk_adjustment_new(0, 0, visible_rows, 1, visible_rows, visible_rows);
    const scrollbar = c.gtk_scrollbar_new(c.GTK_ORIENTATION_VERTICAL, row_adjustment);
    signal(row_adjustment, "value-changed", &scrollRows);
    ui.pack(grid_row, scrollbar, false);
    const time_adjustment = c.gtk_adjustment_new(1, 1, 121, 1, 30, 30);
    const time_scrollbar = c.gtk_scrollbar_new(c.GTK_ORIENTATION_HORIZONTAL, time_adjustment);
    signal(time_adjustment, "value-changed", &scrollTime);
    ui.pack(content, time_scrollbar, false);

    ui.app.panel = .{
        .strip = strip,
        .box = content,
        .fps_entry = fps,
        .name_entry = name_entry,
        .rename_entry = rename,
        .frame_entry = frame_entry,
        .bend_entries = bend_entries,
        .weight_entry = weight_entry,
        .loop_toggle = loop_toggle,
        .play_button = play,
        .play_icon = play_icon,
        .start_entry = start_entry,
        .end_entry = end_entry,
        .row_adjustment = row_adjustment,
        .time_adjustment = time_adjustment,
        .rest_toggle = rest,
    };
}

const Rows = struct {
    items: [core.document.max_points + anim_mod.max_tracks]DisplayRow = undefined,
    count: usize = 0,

    fn push(self: *Rows, row: DisplayRow) void {
        self.items[self.count] = row;
        self.count += 1;
    }
};

fn displayRows() Rows {
    const doc = &ui.app.doc;
    const roots = doc.objectRoots();
    const data = &doc.anim.data;
    var motion: [core.document.max_points]?usize = @splat(null);
    for (data.tracks[0..data.track_count], 0..) |*track, index| {
        if (track.kind != .position) continue;
        if (doc.index(track.point)) |point| motion[doc.index(roots[point]).?] = index;
    }
    var rows: Rows = .{};
    for (doc.pointSlice(), 0..) |point, i| {
        if (point.id != roots[i]) continue;
        rows.push(.{ .layer = point.id, .track = motion[i], .object = true });
        for (data.tracks[0..data.track_count], 0..) |*track, row| {
            if (track.kind == .bend and roots[doc.index(track.edge[0]).?] == point.id) {
                rows.push(.{ .layer = point.id, .track = row });
            }
        }
    }
    for (data.tracks[0..data.track_count], 0..) |*track, row| {
        if (track.kind == .weight) rows.push(.{ .track = row });
    }
    return rows;
}

fn scrollRows(adjustment: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (ui.app.panel) |*panel| {
        const first: usize = @intFromFloat(c.gtk_adjustment_get_value(adjustment));
        if (first != panel.first_row) cancelRename();
        panel.first_row = first;
        c.gtk_widget_queue_draw(panel.strip);
    }
}

fn scrollTime(adjustment: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (ui.app.panel) |*panel| {
        panel.scroll_frame = @intFromFloat(c.gtk_adjustment_get_value(adjustment));
        c.gtk_widget_queue_draw(panel.strip);
    }
}

fn syncTimeScroll() void {
    const panel = thePanel();
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    const page = grid.page();
    const last = @max(currentRange().last, clock().end, panel.playhead);
    const upper = @max(@as(u64, last) + page, @as(u64, panel.scroll_frame) + 2 * page);
    c.gtk_adjustment_configure(panel.time_adjustment, @floatFromInt(panel.scroll_frame), 1, @floatFromInt(@min(upper, @as(u64, anim_mod.max_clip) + page)), 1, @floatFromInt(page), @floatFromInt(page));
}

pub fn revealPlayhead() void {
    const panel = thePanel();
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    if (panel.playhead < grid.first or panel.playhead > grid.visibleEnd()) {
        panel.scroll_frame = panel.playhead;
        syncTimeScroll();
    }
}

fn scrollFrames(delta: i64) void {
    const panel = thePanel();
    panel.scroll_frame = @intCast(std.math.clamp(@as(i64, panel.scroll_frame) + delta, 1, anim_mod.max_clip));
    syncTimeScroll();
    c.gtk_widget_queue_draw(panel.strip);
}

fn pageLeft(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    scrollFrames(-@as(i64, gridFor(c.gtk_widget_get_allocated_width(thePanel().strip)).page()));
}

fn pageRight(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    scrollFrames(gridFor(c.gtk_widget_get_allocated_width(thePanel().strip)).page());
}

fn stripScroll(_: ?*c.GtkWidget, event: ?*c.GdkEventScroll, _: ?*anyopaque) callconv(.c) c.gboolean {
    const e = event.?;
    const x = switch (e.direction) {
        2 => @as(f64, -1),
        3 => 1,
        else => e.delta_x,
    };
    const y = switch (e.direction) {
        0 => @as(f64, -1),
        1 => 1,
        else => e.delta_y,
    };
    if (@abs(x) > @abs(y) or e.state & c.GDK_SHIFT_MASK != 0) {
        const step = if (@abs(x) > @abs(y)) x else y;
        if (step != 0) scrollFrames(if (step < 0) -3 else 3);
    } else {
        const adjustment = thePanel().row_adjustment;
        c.gtk_adjustment_set_value(adjustment, c.gtk_adjustment_get_value(adjustment) + (if (y < 0) @as(f64, -1) else 1));
    }
    return 1;
}

pub fn updateTransport() void {
    const panel = if (ui.app.panel) |*p| p else return;
    const playing = player().playing;
    c.gtk_image_set_from_icon_name(panel.play_icon, if (playing) "media-playback-pause-symbolic" else "media-playback-start-symbolic", c.GTK_ICON_SIZE_BUTTON);
    c.gtk_widget_set_tooltip_text(panel.play_button, if (playing) "Pause (Space)" else "Play (Space)");
    c.atk_object_set_name(c.gtk_widget_get_accessible(panel.play_button), if (playing) "Pause" else "Play");
}

pub fn exitRestEdit() void {
    if (ui.app.panel) |*panel| {
        if (panel.rest_edit) c.gtk_toggle_button_set_active(@ptrCast(panel.rest_toggle), 0);
    }
}

fn restToggled(widget: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const active = c.gtk_toggle_button_get_active(@ptrCast(widget)) != 0;
    if (thePanel().rest_edit == active) return;
    thePanel().rest_edit = active;
    if (thePanel().rest_edit) {
        ui.stopPlayback();
        player().clearPose();
        c.gtk_widget_queue_draw(ui.app.area);
    } else setPlayheadFrame(thePanel().playhead);
}

fn numberEntry(row: ?*c.GtkWidget, initial: [*:0]const u8, tooltip: [*:0]const u8) ?*c.GtkWidget {
    const entry = c.gtk_entry_new();
    c.gtk_entry_set_width_chars(entry, 5);
    c.gtk_entry_set_max_width_chars(entry, 11);
    c.gtk_entry_set_text(entry, initial);
    c.gtk_widget_set_tooltip_text(entry, tooltip);
    ui.pack(row, entry, false);
    return entry;
}

fn signal(widget: anytype, name: [*:0]const u8, callback: anytype) void {
    _ = c.g_signal_connect_data(widget, name, @ptrCast(callback), null, null, 0);
}

fn player() *core.playback.Player {
    return &ui.app.player;
}

fn thePanel() *Panel {
    return &ui.app.panel.?;
}

fn clock() anim_mod.Clock {
    return ui.app.doc.anim.data.clock;
}

fn frameRate() u32 {
    return @max(1, ui.app.doc.anim.data.clock.fps);
}

pub fn refreshPanel() void {
    const panel = if (ui.app.panel) |*panel| panel else return;
    const was_updating = ui.app.updating;
    ui.app.updating = true;
    defer ui.app.updating = was_updating;
    const busy = ui.app.job != null or ui.app.queued != null;
    c.gtk_widget_set_sensitive(panel.box, @intFromBool(!busy));
    if (panel.selected_row) |row| {
        if (row >= ui.app.doc.anim.data.track_count) panel.selected_row = null;
    }
    if (panel.selected_layer) |layer| {
        if (ui.app.doc.index(layer) == null) panel.selected_layer = null;
    }
    c.gtk_toggle_button_set_active(@ptrCast(panel.loop_toggle), @intFromBool(clock().loop != null));
    var fps_buffer: [16]u8 = undefined;
    const fps_text = std.fmt.bufPrintSentinel(&fps_buffer, "{d}", .{frameRate()}, 0) catch unreachable;
    c.gtk_entry_set_text(panel.fps_entry, fps_text);
    const rows = displayRows();
    const upper = @max(visible_rows, rows.count);
    panel.first_row = @min(panel.first_row, upper - visible_rows);
    c.gtk_adjustment_configure(panel.row_adjustment, @floatFromInt(panel.first_row), 0, @floatFromInt(upper), 1, visible_rows, visible_rows);
    const range = currentRange();
    var buffer: [16]u8 = undefined;
    c.gtk_entry_set_text(panel.start_entry, std.fmt.bufPrintSentinel(&buffer, "{d}", .{range.first}, 0) catch unreachable);
    c.gtk_entry_set_text(panel.end_entry, std.fmt.bufPrintSentinel(&buffer, "{d}", .{range.last}, 0) catch unreachable);
    updateTransport();
    syncTimeScroll();
    c.gtk_widget_queue_draw(panel.strip);
}

fn gridFor(width: c_int) timeline.Grid {
    return timeline.Grid.init(width, @floatFromInt(thePanel().scroll_frame), anim_mod.max_clip);
}

fn currentRange() timeline.Range {
    const range = ui.app.doc.anim.data.exportRange();
    return .{ .first = range.first, .last = range.last };
}

fn rowLabel(row: DisplayRow, buffer: []u8) [:0]const u8 {
    const doc = &ui.app.doc;
    if (row.object) {
        const id = row.layer.?;
        const label = doc.anim.object_names[doc.index(id).?].text();
        if (label.len != 0) return label;
        return std.fmt.bufPrintSentinel(buffer, "Object {d}", .{id}, 0) catch unreachable;
    }
    const track = &doc.anim.data.tracks[row.track.?];
    if (track.label.text().len != 0) return track.label.text();
    return switch (track.kind) {
        .bend => std.fmt.bufPrintSentinel(buffer, "  Bend {d}–{d}", .{ track.edge[0], track.edge[1] }, 0) catch "Bend",
        .weight => std.fmt.bufPrintSentinel(buffer, "Shape {s}", .{doc.anim.shapes[track.shape].name[0..doc.anim.shapes[track.shape].name_len]}, 0) catch "Shape",
        .position => unreachable,
    };
}

fn beginRename(row: DisplayRow, visible: usize) void {
    const panel = thePanel();
    panel.renaming = row;
    const entry = panel.rename_entry;
    var buffer: [64]u8 = undefined;
    c.gtk_entry_set_text(entry, rowLabel(row, &buffer));
    c.gtk_widget_set_margin_top(entry, timeline.ruler_height + timeline.row_height * @as(c_int, @intCast(visible)) + 1);
    c.gtk_widget_set_visible(entry, 1);
    c.gtk_widget_grab_focus(entry);
    c.gtk_editable_select_region(entry, 0, -1);
}

pub fn cancelRename() void {
    const panel = thePanel();
    if (panel.renaming == null) return;
    panel.renaming = null;
    c.gtk_widget_set_visible(panel.rename_entry, 0);
}

fn renameBlur(_: ?*c.GtkWidget, _: ?*c.GdkEvent, _: ?*anyopaque) callconv(.c) c.gboolean {
    cancelRename();
    return 0;
}

fn renameKey(_: ?*c.GtkWidget, event: ?*c.GdkEventKey, _: ?*anyopaque) callconv(.c) c.gboolean {
    if (event.?.keyval != c.GDK_KEY_Escape) return 0;
    cancelRename();
    c.gtk_widget_grab_focus(thePanel().strip);
    return 1;
}

fn renameEntered(entry: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const panel = thePanel();
    const row = panel.renaming orelse return;
    const name = std.mem.span(c.gtk_entry_get_text(entry));
    var buffer: [64]u8 = undefined;
    if (!std.mem.eql(u8, name, rowLabel(row, &buffer))) {
        _ = anim_mod.LayerName.init(name) catch {
            ui.status("Use a single line of up to 64 UTF-8 bytes");
            return;
        };
        var op = edits.RenameLayer{ .name = name };
        if (row.object) {
            op.point = row.layer;
        } else {
            const track = &ui.app.doc.anim.data.tracks[row.track.?];
            switch (track.kind) {
                .bend => op.edge = track.edge,
                .weight => op.shape = track.shape,
                .position => unreachable,
            }
        }
        commitOps(&.{.{ .rename_layer = op }});
    }
    cancelRename();
    c.gtk_widget_grab_focus(panel.strip);
}

fn drawStrip(_: ?*c.GtkWidget, cr: ?*c.cairo_t, _: ?*anyopaque) callconv(.c) c.gboolean {
    const panel = thePanel();
    const doc = &ui.app.doc;
    const data = &doc.anim.data;
    const roots = doc.objectRoots();
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    const rows = displayRows();
    const first = @min(panel.first_row, rows.count);
    const visible = rows.items[first..@min(first + visible_rows, rows.count)];
    var labels: [visible_rows][64]u8 = undefined;
    var lines: [visible_rows]timeline.Track = @splat(.{ .label = "", .selected = false });
    for (visible, 0..) |row, i| {
        lines[i] = .{
            .label = rowLabel(row, &labels[i]),
            .selected = panel.selected_row == row.track and (!row.object or panel.selected_layer == row.layer),
        };
    }
    const range = currentRange();
    const preview = if (panel.drag) |drag| drag.range(grid, range) else range;
    const painter = timeline.Painter.begin(cr, grid, &lines, preview);
    for (visible, 0..) |row, i| {
        if (row.object) for (data.tracks[0..data.track_count]) |*track| {
            if (track.kind != .bend or roots[doc.index(track.edge[0]).?] != row.layer.?) continue;
            for (track.keys[0..track.key_count]) |key| painter.key(i, key.frame, false);
        };
        const index = row.track orelse continue;
        const track = &data.tracks[index];
        const source = if (panel.drag_key) |key| if (key.row == index) key.from else null else null;
        var pending: ?u32 = null;
        if (source) |from| if (panel.drag) |drag| {
            const to = drag.frame(grid);
            if (from == to or track.findKey(to) == null) pending = to;
        };
        for (track.keys[0..track.key_count]) |key| {
            if (pending != null and source == key.frame) continue;
            painter.key(i, key.frame, source == key.frame or (panel.selected_row == index and panel.playhead == key.frame));
        }
        if (pending) |to| painter.key(i, to, true);
    }
    painter.finish(panel.playhead);
    return 1;
}

/// Commit a batch of animation-relevant operations through the shared path.
fn commitOps(ops: []const edits.Edit) void {
    const before = ui.app.doc;
    if (edits.apply(&ui.app.doc, ops)) |failure| {
        ui.app.doc = before;
        ui.refresh();
        ui.report(failure.cause);
        return;
    }
    ui.commit(before);
}

pub fn setPlayheadFrame(frame: u32) void {
    ui.stopPlayback();
    const clamped = @max(1, frame);
    const panel = thePanel();
    panel.playhead = clamped;
    player().seconds = if (clock().loop) |l| secondsForFrame(@max(clamped, l.first) - l.first + 1, frameRate()) else secondsForFrame(clamped, frameRate());
    updateFrameLabel();
    refreshSelectedSample();
    if (!panel.rest_edit) _ = player().poseFrame(&ui.app.doc, &ui.app.mesh, ui.app.revision, ui.app.animation_revision, @floatFromInt(clamped)) catch |err| {
        ui.report(err);
        player().clearPose();
    };
    ui.refresh();
    c.gtk_widget_queue_draw(panel.strip);
}

pub fn updateFrameLabel() void {
    const panel = thePanel();
    var buffer: [16]u8 = undefined;
    c.gtk_entry_set_text(panel.frame_entry, std.fmt.bufPrintSentinel(&buffer, "{d}", .{panel.playhead}, 0) catch unreachable);
}

pub fn resetDocument() void {
    if (ui.app.panel) |*panel| {
        cancelRename();
        panel.rest_edit = false;
        c.gtk_toggle_button_set_active(@ptrCast(panel.rest_toggle), 0);
        panel.playhead = 1;
        panel.scroll_frame = 1;
        panel.first_row = 0;
        panel.selected_layer = null;
        panel.selected_row = null;
        panel.drag = null;
        panel.drag_key = null;
        updateFrameLabel();
    }
}

fn stripPress(area: ?*c.GtkWidget, event: ?*c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    _ = area;
    const e = event.?;
    if (e.button != 1) return 0;
    const panel = thePanel();
    _ = c.gtk_widget_grab_focus(panel.strip);
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    if (e.y >= @as(f64, @floatFromInt(timeline.trackHeight(visible_rows)))) {
        const range = currentRange();
        if (grid.handleAt(range, e.x)) |handle| {
            panel.drag = timeline.Drag.begin(grid, e.x, .{ .handle = handle });
        } else if (grid.frameAt(e.x)) |frame| {
            setExportRange(.{ .first = range.first, .last = @max(range.first, frame) });
        }
        return 1;
    }
    if (timeline.rowAt(e.y, visible_rows)) |visible| {
        const rows = displayRows();
        const index = panel.first_row + visible;
        if (index >= rows.count) return 1;
        const row = rows.items[index];
        panel.selected_row = row.track;
        panel.selected_layer = row.layer;
        if (e.type == c.GDK_DOUBLE_BUTTON_PRESS and e.x < timeline.gutter) {
            beginRename(row, visible);
            return 1;
        }
        if (row.layer) |layer| {
            ui.app.selected = layer;
            if (!row.object) if (row.track) |track_index| {
                const edge = ui.app.doc.anim.data.tracks[track_index].edge;
                ui.app.branch = ui.app.doc.edgeBetween(edge[0], edge[1]);
                ui.app.selected = edge[1];
            };
            ui.refresh();
        }
        if (grid.frameAt(e.x)) |frame| {
            setPlayheadFrame(frame);
            if (row.track) |track_index| {
                const track = &ui.app.doc.anim.data.tracks[track_index];
                showSample(track, frame);
                if (track.findKey(frame) != null) {
                    panel.drag_key = .{ .row = track_index, .from = frame };
                    panel.drag = timeline.Drag.begin(grid, e.x, .{ .key = frame });
                }
            }
        }
        c.gtk_widget_queue_draw(panel.strip);
        return 1;
    }
    panel.drag = timeline.Drag.begin(grid, e.x, .scrub);
    setPlayheadFrame(dragFrame(grid, thePanel()));
    if (panel.drag) |*drag| {
        if (drag.scroll(grid, nowMs())) |next| {
            panel.scroll_frame = next;
        }
    }
    c.gtk_widget_queue_draw(panel.strip);
    return 1;
}

fn nowMs() i64 {
    return @divTrunc(c.g_get_monotonic_time(), 1000);
}

fn dragFrame(grid: timeline.Grid, panel: *Panel) u32 {
    if (panel.drag) |drag| return drag.frame(grid);
    return panel.playhead;
}

fn stripMotion(_: ?*c.GtkWidget, event: ?*c.GdkEventMotion, _: ?*anyopaque) callconv(.c) c.gboolean {
    const panel = thePanel();
    if (panel.drag == null) return 1;
    panel.drag.?.move(event.?.x - panel.drag.?.origin);
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    switch (panel.drag.?.target) {
        .scrub => setPlayheadFrame(panel.drag.?.frame(grid)),
        else => {},
    }
    if (panel.drag.?.scroll(grid, nowMs())) |next| {
        panel.scroll_frame = next;
    }
    c.gtk_widget_queue_draw(panel.strip);
    return 1;
}

fn stripRelease(_: ?*c.GtkWidget, event: ?*c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    const panel = thePanel();
    var drag = panel.drag orelse return 1;
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    switch (drag.target) {
        .key => if (panel.drag_key) |key| {
            if (event) |release| drag.move(release.x - drag.origin);
            moveDraggedKey(key, drag.frame(grid));
        },
        .handle => {
            if (drag.moved(grid)) {
                const range = drag.range(grid, currentRange());
                setExportRange(range);
            }
        },
        else => {},
    }
    cancelDrag();
    return 1;
}

pub fn cancelDrag() void {
    const panel = if (ui.app.panel) |*p| p else return;
    if (panel.drag == null) return;
    panel.drag = null;
    panel.drag_key = null;
    c.gtk_widget_queue_draw(panel.strip);
}

fn moveDraggedKey(key: DragKey, to: u32) void {
    const data = &ui.app.doc.anim.data;
    if (to == key.from or key.row >= data.track_count) return;
    const before = ui.app.doc;
    data.tracks[key.row].moveKey(key.from, to) catch |err| {
        if (err == error.KeyFrameOccupied) {
            ui.status("That frame already has a key on this track");
        } else ui.report(err);
        return;
    };
    data.fixup();
    ui.commit(before);
}

fn setExportRange(range: timeline.Range) void {
    commitOps(&.{.{ .set_export_range = .{ .range = .{ .first = range.first, .last = range.last } } }});
}

fn rangeEntered(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const panel = thePanel();
    const start = std.fmt.parseInt(u32, std.mem.span(c.gtk_entry_get_text(panel.start_entry)), 10) catch 0;
    const end = std.fmt.parseInt(u32, std.mem.span(c.gtk_entry_get_text(panel.end_entry)), 10) catch 0;
    if (start == 0 or end < start) {
        ui.status("Enter a valid first and last export frame");
        return;
    }
    setExportRange(.{ .first = start, .last = end });
}

fn clearExportRange(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    commitOps(&.{.{ .set_export_range = .{ .range = null } }});
}

fn playToggled(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    ui.togglePlayClicked(null, null);
}

fn stopClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    ui.resetPlaybackClicked(null, null);
}

fn fpsChanged(entry: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const text = c.gtk_entry_get_text(@ptrCast(entry));
    const value = std.fmt.parseInt(u32, std.mem.span(text), 10) catch {
        ui.status("Frames per second must be a whole number");
        return;
    };
    const ops = [_]edits.Edit{.{ .set_frame_rate = .{ .fps = value } }};
    commitOps(&ops);
    if (player().playing) {
        ui.stopPlayback();
        startPanelPlayback();
    }
}

fn startPanelPlayback() void {
    ui.togglePlayClicked(null, null);
}

fn parseNumber(entry: ?*c.GtkWidget) !f32 {
    const raw = std.mem.span(c.gtk_entry_get_text(entry));
    const value = try std.fmt.parseFloat(f32, raw);
    if (!std.math.isFinite(value)) return error.InvalidKey;
    return value;
}

fn bendValues() ![3]f32 {
    var radians: [3]f32 = undefined;
    for (thePanel().bend_entries, 0..) |entry, i| {
        radians[i] = try parseNumber(entry) * (std.math.pi / 180.0);
    }
    return radians;
}

fn showSample(track: *const anim_mod.Track, frame: u32) void {
    const time: f64 = @floatFromInt(frame);
    var buffer: [32]u8 = undefined;
    switch (track.kind) {
        .position => {},
        .bend => {
            const values = track.sampleBend(time) catch return;
            for (values, thePanel().bend_entries) |radians, entry| {
                const degrees = radians * (180.0 / std.math.pi);
                c.gtk_entry_set_text(entry, std.fmt.bufPrintSentinel(&buffer, "{d:.3}", .{degrees}, 0) catch return);
            }
        },
        .weight => {
            const weight = track.sampleWeight(time) catch return;
            c.gtk_entry_set_text(thePanel().weight_entry, std.fmt.bufPrintSentinel(&buffer, "{d:.3}", .{weight}, 0) catch return);
        },
    }
}

pub fn refreshSelectedSample() void {
    const panel = if (ui.app.panel) |*p| p else return;
    const row = panel.selected_row orelse return;
    const track = ui.app.doc.anim.data.track(row) orelse return;
    showSample(track, panel.playhead);
}

fn frameChanged(entry: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const frame = std.fmt.parseInt(u32, std.mem.span(c.gtk_entry_get_text(entry)), 10) catch {
        ui.status("Enter a positive whole frame number");
        return;
    };
    if (frame == 0) {
        ui.status("Frame out of range");
        return;
    }
    setPlayheadFrame(frame);
    revealPlayhead();
    c.gtk_widget_queue_draw(thePanel().strip);
}

fn goClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    frameChanged(thePanel().frame_entry, null);
}

fn loopToggled(widget: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (ui.app.updating) return;
    const enabled = c.gtk_toggle_button_get_active(@ptrCast(widget)) != 0;
    const loop: ?anim_mod.Loop = if (enabled) .{ .first = 1, .last = @max(clock().end, thePanel().playhead) } else null;
    ui.stopPlayback();
    commitOps(&.{.{ .set_loop = .{ .loop = loop } }});
    setPlayheadFrame(thePanel().playhead);
}

fn keyBranchClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const index = ui.app.branch orelse {
        ui.status("Select a branch in the viewport first");
        return;
    };
    if (index >= ui.app.doc.edge_count) return;
    const edge = ui.app.doc.edges[index];
    var rig = core.rig.derive(ui.app.a, &ui.app.doc) catch |err| {
        ui.report(err);
        return;
    };
    defer rig.deinit();
    for (rig.bones) |bone| {
        if (anim_mod.Track.sameEdge(.{ bone.from, bone.to }, .{ edge.a, edge.b })) break;
    } else {
        ui.status("This branch is outside the derived armature");
        return;
    }
    const radians = bendValues() catch {
        ui.status("Enter finite bend angles in degrees");
        return;
    };
    ui.stopPlayback();
    const endpoints = [2]u32{ edge.a, edge.b };
    const frame = thePanel().playhead;
    const key: edits.Edit = .{ .set_bend_key = .{ .edge = endpoints, .frame = frame, .radians = radians } };
    if (frame > 1 and ui.app.doc.anim.data.bendTrackIndex(endpoints) == null) {
        commitOps(&.{
            .{ .set_bend_key = .{ .edge = endpoints, .frame = 1, .radians = .{ 0, 0, 0 } } },
            key,
        });
    } else {
        commitOps(&.{key});
    }
    thePanel().selected_row = ui.app.doc.anim.data.bendTrackIndex(.{ edge.a, edge.b });
    setPlayheadFrame(thePanel().playhead);
}

fn addKeyClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const panel = thePanel();
    const data = &ui.app.doc.anim.data;
    const row = panel.selected_row orelse {
        const layer = panel.selected_layer orelse {
            ui.status("Select an object layer or an animation row");
            return;
        };
        const before = ui.app.doc;
        ui.app.doc.anim.data.setPositionKey(layer, panel.playhead, .{ 0, 0, 0 }) catch |err| {
            ui.report(err);
            return;
        };
        ui.commit(before);
        panel.selected_row = ui.app.doc.anim.data.positionTrackIndex(layer);
        setPlayheadFrame(panel.playhead);
        return;
    };
    if (row >= data.track_count) return;
    const track = &data.tracks[row];
    if (track.kind == .position) {
        const before = ui.app.doc;
        const position = track.samplePosition(@floatFromInt(panel.playhead)) catch return;
        ui.app.doc.anim.data.setPositionKey(track.point, panel.playhead, position) catch |err| {
            ui.report(err);
            return;
        };
        ui.commit(before);
        setPlayheadFrame(panel.playhead);
        return;
    }
    const op: edits.Edit = switch (track.kind) {
        .position => unreachable,
        .bend => .{ .set_bend_key = .{ .edge = track.edge, .frame = panel.playhead, .radians = bendValues() catch {
            ui.status("Enter finite bend angles in degrees");
            return;
        } } },
        .weight => .{ .set_weight_key = .{ .shape = track.shape, .frame = panel.playhead, .weight = parseNumber(panel.weight_entry) catch {
            ui.status("Enter a weight between zero and one");
            return;
        } } },
    };
    ui.stopPlayback();
    commitOps(&.{op});
    setPlayheadFrame(panel.playhead);
}

fn captureClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const panel = thePanel();
    const name_ptr = c.gtk_entry_get_text(@ptrCast(panel.name_entry));
    const name = std.mem.span(name_ptr);
    if (name.len == 0) {
        ui.status("Type a name before capturing a shape");
        return;
    }
    const ops = [_]edits.Edit{.{ .capture_shape = .{ .name = name } }};
    commitOps(&ops);
}

fn deleteShapeClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const panel = thePanel();
    const data = &ui.app.doc.anim.data;
    const row = panel.selected_row orelse {
        ui.status("Select a shape row to delete");
        return;
    };
    if (row >= data.track_count) {
        ui.status("Select a shape row to delete");
        return;
    }
    const track = &data.tracks[row];
    if (track.kind != .weight) {
        ui.status("Select a shape row to delete");
        return;
    }
    const ops = [_]edits.Edit{.{ .delete_shape = .{ .index = track.shape } }};
    commitOps(&ops);
}

fn deleteKeyClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const panel = thePanel();
    const data = &ui.app.doc.anim.data;
    if (panel.selected_row == null or panel.selected_row.? >= data.track_count) {
        ui.status("Select a timeline row first");
        return;
    }
    const track = &data.tracks[panel.selected_row.?];
    if (track.findKey(panel.playhead) == null) {
        ui.status("No key at the playhead on the selected row");
        return;
    }
    const keep_selection = track.kind == .position and track.key_count > 1;
    const op: edits.Edit = switch (track.kind) {
        .position => .{ .remove_position_key = .{ .point = track.point, .frame = panel.playhead } },
        .bend => .{ .remove_bend_key = .{ .edge = track.edge, .frame = panel.playhead } },
        .weight => .{ .remove_weight_key = .{ .shape = track.shape, .frame = panel.playhead } },
    };
    const ops = [_]edits.Edit{op};
    commitOps(&ops);
    if (!keep_selection) panel.selected_row = null;
}

/// Exercise the real authoring callbacks on a fresh ordinary figure.
pub fn smokeAuthoring() !void {
    const panel = thePanel();
    if (ui.app.doc.anim.data.track_count != 0) return error.SmokeNotBlankAnimation;
    const edge = ui.app.doc.edges[0];
    ui.app.selected = edge.a;
    ui.app.branch = 0;
    ui.refresh();
    c.gtk_entry_set_text(panel.bend_entries[0], "0");
    c.gtk_entry_set_text(panel.bend_entries[1], "0");
    c.gtk_entry_set_text(panel.bend_entries[2], "0");
    keyBranchClicked(null, null);
    if (ui.app.doc.anim.data.track_count != 1) return error.SmokeFirstKeyMissing;
    c.gtk_entry_set_text(panel.frame_entry, "12");
    goClicked(null, null);
    if (panel.playhead != 12) return error.SmokeSeekFailed;
    c.gtk_entry_set_text(panel.bend_entries[2], "30");
    addKeyClicked(null, null);
    const track = ui.app.doc.anim.data.bendTrackConst(.{ edge.a, edge.b }) orelse return error.SmokeTrackMissing;
    if (track.key_count != 2 or track.findKey(12) == null) return error.SmokeSecondKeyMissing;
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi / 6.0), track.keys[1].value.bend[2], 1e-5);
    c.gtk_toggle_button_set_active(@ptrCast(panel.loop_toggle), 1);
    if (clock().loop == null) return error.SmokeLoopMissing;
    c.gtk_toggle_button_set_active(@ptrCast(panel.loop_toggle), 0);
    if (clock().loop != null) return error.SmokeLoopNotRemoved;
    try smokeCaptureShape(edge.a);
    if (ui.app.doc.anim.shape_count != 1 or ui.app.doc.anim.data.track_count != 2) return error.SmokeShapeMissing;
    panel.selected_row = 1;
    setPlayheadFrame(6);
    c.gtk_entry_set_text(panel.weight_entry, "0.75");
    addKeyClicked(null, null);
    const weight_track = ui.app.doc.anim.data.track(1) orelse return error.SmokeWeightTrackMissing;
    const key = weight_track.findKey(6) orelse return error.SmokeWeightKeyMissing;
    if (weight_track.keys[key].value.weight != 0.75) return error.SmokeWeightIncorrect;
}

noinline fn smokeCaptureShape(point: u32) !void {
    // Translate the target as a whole so its surface keeps vertex correspondence.
    const rest = ui.app.doc;
    var target = rest;
    try target.translateObject(point, .{ 0, 0, 0.125 });
    _ = try target.captureShape("smoke-shape");
    ui.app.doc.anim = target.anim;
    ui.commit(rest);
}

pub fn smokeRename(visible: usize, name: [:0]const u8) !void {
    const panel = thePanel();
    var press = std.mem.zeroes(c.GdkEventButton);
    press.type = c.GDK_DOUBLE_BUTTON_PRESS;
    press.button = 1;
    press.x = 30;
    press.y = @floatFromInt(timeline.ruler_height + visible * timeline.row_height + 10);
    var handled: c.gboolean = 0;
    c.g_signal_emit_by_name(panel.strip, "button-press-event", &press, &handled);
    const row = panel.renaming orelse return error.RenameEntryMissing;
    if (c.gtk_widget_get_visible(panel.rename_entry) == 0) return error.RenameEntryHidden;
    c.gtk_entry_set_text(panel.rename_entry, name);
    _ = c.gtk_widget_activate(panel.rename_entry);
    if (panel.renaming != null or c.gtk_widget_get_visible(panel.rename_entry) != 0) return error.RenameEntryStillVisible;
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(name, rowLabel(row, &buffer));
    _ = stripPress(panel.strip, &press, null);
    c.gtk_entry_set_text(panel.rename_entry, "cancelled");
    var escape = std.mem.zeroes(c.GdkEventKey);
    escape.keyval = c.GDK_KEY_Escape;
    c.g_signal_emit_by_name(panel.rename_entry, "key-press-event", &escape, &handled);
    try std.testing.expectEqualStrings(name, rowLabel(row, &buffer));
}

pub fn smokeExportRange() !void {
    const panel = thePanel();
    const default = currentRange();
    try std.testing.expectEqual(timeline.Range{ .first = 1, .last = 40 }, default);
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    var button = std.mem.zeroes(c.GdkEventButton);
    button.button = 1;
    button.x = grid.left(20) + timeline.cell / 2;
    button.y = @floatFromInt(timeline.trackHeight(visible_rows) + 8);
    if (grid.frameAt(button.x) != 20) return error.ExportRangeTestFrameHidden;
    _ = stripPress(panel.strip, &button, null);
    _ = stripRelease(panel.strip, &button, null);
    try std.testing.expectEqual(timeline.Range{ .first = 1, .last = 20 }, currentRange());
}

/// Drive the same press, motion and release handlers as a pointer gesture.
pub fn smokeDragKey(row: usize, from: u32, to: u32) !void {
    const panel = thePanel();
    panel.scroll_frame = 1;
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    const rows = displayRows();
    const visible = for (rows.items[0..rows.count], 0..) |item, i| {
        if (item.track == row) break i;
    } else return error.SmokeTrackMissing;
    const y: f64 = @floatFromInt(timeline.ruler_height + visible * timeline.row_height + timeline.row_height / 2);
    var button = std.mem.zeroes(c.GdkEventButton);
    button.button = 1;
    button.x = grid.left(from) + timeline.cell / 2;
    button.y = y;
    _ = stripPress(panel.strip, &button, null);
    if (panel.drag_key == null or panel.drag_key.?.from != from) return error.SmokeDragKeyMissing;

    button.x = grid.left(to) + timeline.cell / 2;
    if (grid.frameAt(button.x) != to) return error.SmokeDragFrameMismatch;
    var motion = std.mem.zeroes(c.GdkEventMotion);
    motion.x = (panel.drag.?.origin + button.x) / 2;
    motion.y = y;
    _ = stripMotion(panel.strip, &motion, null);
    _ = stripRelease(panel.strip, &button, null);
    if (panel.drag != null or panel.drag_key != null) return error.SmokeDragNotCleared;
}

pub fn smokeEditKey(row: usize, frame: u32, value: [:0]const u8) !void {
    const panel = thePanel();
    const track = ui.app.doc.anim.data.track(row) orelse return error.SmokeTrackMissing;
    panel.selected_row = row;
    setPlayheadFrame(frame);
    showSample(track, frame);
    const entry = switch (track.kind) {
        .bend => panel.bend_entries[2],
        .weight => panel.weight_entry,
        .position => return error.SmokeTrackMissing,
    };
    c.gtk_entry_set_text(entry, value);
    addKeyClicked(null, null);
}
