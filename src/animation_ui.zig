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
    scroll_frame: u32 = 1,
    selected_row: ?usize = null,
    playhead: u32 = 1,
    drag: ?timeline.Drag = null,
    drag_key: ?DragKey = null,
};

const DragKey = struct { row: usize, from: u32, value: anim_mod.Value };

/// Seconds mapping to a one-based display frame under the current fps.
pub fn secondsForFrame(frame: u32, fps: u32) f64 {
    return @as(f64, @floatFromInt(frame - 1)) / @as(f64, @floatFromInt(@max(1, fps)));
}

/// The key edit that re-keys the track's current sampled value at a frame —
/// the "Add key" semantics.
pub fn addKeyOp(track: *const anim_mod.Track, frame: u32) edits.Edit {
    const radians = track.sampleBend(@floatFromInt(frame)) catch .{ 0, 0, 0 };
    return .{ .set_bend_key = .{ .edge = track.edge, .frame = frame, .radians = radians } };
}

pub fn createPanel() void {
    const content = ui.page("Animation");
    const transport = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    ui.pack(content, transport, false);
    _ = ui.button(transport, "Play / Pause", &playToggled);
    _ = ui.button(transport, "Stop", &stopClicked);
    _ = ui.button(transport, "Add key", &addKeyClicked);
    _ = ui.button(transport, "Delete key", &deleteKeyClicked);
    const options = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    ui.pack(content, options, false);
    const fps_label = ui.label("Frames per second");
    ui.pack(options, fps_label, false);
    const entry = c.gtk_entry_new();
    c.gtk_entry_set_max_width_chars(entry, 5);
    c.gtk_entry_set_width_chars(entry, 5);
    c.gtk_entry_set_text(entry, "30");
    c.gtk_widget_set_tooltip_text(entry, "Frames per second — Enter applies");
    signal(entry, "activate", &fpsChanged);
    ui.pack(options, entry, false);
    const shapes_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    ui.pack(content, shapes_row, false);
    const name_entry = c.gtk_entry_new();
    c.gtk_entry_set_max_width_chars(name_entry, 20);
    c.gtk_entry_set_width_chars(name_entry, 20);
    c.gtk_widget_set_tooltip_text(name_entry, "Shape name for Capture");
    ui.pack(shapes_row, name_entry, false);
    _ = ui.button(shapes_row, "Capture shape", &captureClicked);
    _ = ui.button(shapes_row, "Delete shape", &deleteShapeClicked);
    ui.heading(content, "Timeline — drag the ruler or a key; orange handles set the loop");

    const scroll = c.gtk_scrolled_window_new(null, null);
    c.gtk_scrolled_window_set_policy(scroll, c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_NEVER);
    const strip = c.gtk_drawing_area_new();
    c.gtk_widget_set_size_request(strip, 300, @intCast(timeline.trackHeight(1) + timeline.range_height + 2));
    c.gtk_widget_add_events(strip, c.GDK_BUTTON_PRESS_MASK | c.GDK_BUTTON_RELEASE_MASK | c.GDK_POINTER_MOTION_MASK);
    signal(strip, "draw", &drawStrip);
    signal(strip, "button-press-event", &stripPress);
    signal(strip, "button-release-event", &stripRelease);
    signal(strip, "motion-notify-event", &stripMotion);
    c.gtk_container_add(scroll, strip);
    ui.pack(content, scroll, true);

    ui.app.panel = .{ .strip = strip, .box = content, .fps_entry = entry, .name_entry = name_entry };
}

fn signal(widget: ?*c.GtkWidget, name: [*:0]const u8, callback: anytype) void {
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
    const panel_opt = ui.app.panel orelse return;
    const panel = &panel_opt;
    const busy = ui.app.job != null or ui.app.queued != null;
    c.gtk_widget_set_sensitive(panel.box, @intFromBool(!busy));
    if (panel.strip) |strip| c.gtk_widget_queue_draw(strip);
}

fn lastFrame() u32 {
    const data = &ui.app.doc.anim.data;
    var last: u32 = @max(data.clock.end, 1);
    if (data.clock.loop) |l| last = @max(last, l.last);
    if (ui.app.panel) |p| last = @max(last, p.playhead);
    return last;
}

fn gridFor(width: c_int) timeline.Grid {
    const panel = thePanel();
    return timeline.Grid.init(width, @floatFromInt(panel.scroll_frame), lastFrame());
}

fn currentRange() timeline.Range {
    const data = &ui.app.doc.anim.data;
    if (data.clock.loop) |l| return .{ .first = l.first, .last = l.last };
    return .{ .first = 1, .last = lastFrame() };
}

fn drawStrip(_: ?*c.GtkWidget, cr: ?*c.cairo_t, _: ?*anyopaque) callconv(.c) c.gboolean {
    const panel_opt = ui.app.panel orelse return 1;
    const panel = &panel_opt;
    const data = &ui.app.doc.anim.data;
    const width = c.gtk_widget_get_allocated_width(panel.strip);
    const grid = gridFor(width);
    const count = data.track_count;

    // Build row descriptors on the stack; labels must live through painting.
    var rows_memory: [anim_mod.max_tracks]timeline.Track = undefined;
    var labels: [anim_mod.max_tracks][40]u8 = undefined;
    for (data.tracks[0..count], 0..) |*track, i| {
        const text: [:0]const u8 = switch (track.kind) {
            .bend => std.fmt.bufPrintSentinel(&labels[i], "bend {d}.{d}", .{ track.edge[0], track.edge[1] }, 0) catch "bend",
            .weight => blk: {
                if (track.shape >= ui.app.doc.anim.shape_count) {
                    break :blk std.fmt.bufPrintSentinel(&labels[i], "shape?", .{}, 0) catch "shape?";
                }
                const shape = &ui.app.doc.anim.shapes[track.shape];
                break :blk std.fmt.bufPrintSentinel(&labels[i], "shape {s}", .{shape.name[0..shape.name_len]}, 0) catch "shape";
            },
        };
        var row: timeline.Track = .{ .label = text, .span = null };
        row.selected = panel.selected_row == null or panel.selected_row.? == i;
        rows_memory[i] = row;
    }
    var preview = currentRange();
    var skip: ?u32 = null;
    if (panel.drag) |drag| {
        if (drag.target == .handle) preview = drag.range(grid, currentRange());
    }
    if (panel.drag_key) |dkey| {
        if (panel.drag) |drag| if (drag.target == .key) {
            skip = dkey.from;
        };
    }
    const painter = timeline.Painter.begin(cr, grid, rows_memory[0..count], preview);
    for (data.tracks[0..count], 0..) |*track, i| {
        for (track.keys[0..track.key_count]) |key| {
            if (skip != null and skip.? == key.frame) continue;
            const selected = panel.drag_key != null and panel.drag_key.?.row == i;
            painter.key(i, key.frame, selected);
        }
        if (panel.drag_key) |dkey| {
            if (dkey.row == i) {
                if (panel.drag) |drag| painter.key(i, drag.frame(grid), true);
            }
        }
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

fn setPlayheadFrame(frame: u32) void {
    const clamped = @max(1, @min(frame, lastFrame()));
    const panel = thePanel();
    panel.playhead = clamped;
    player().seconds = secondsForFrame(clamped, frameRate());
    _ = player().poseAt(&ui.app.doc, &ui.app.mesh, ui.app.revision, ui.app.animation_revision, player().seconds) catch null;
    c.gtk_widget_queue_draw(ui.app.area);
    c.gtk_widget_queue_draw(panel.strip);
}

fn stripPress(area: ?*c.GtkWidget, event: ?*c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    _ = area;
    const e = event.?;
    const panel = thePanel();
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    // Loop handles win when a loop is set; otherwise everything scrubs.
    if (clock().loop) |l| {
        if (grid.handleAt(.{ .first = l.first, .last = l.last }, e.x)) |handle| {
            panel.drag = timeline.Drag.begin(grid, e.x, .{ .handle = handle });
            return 1;
        }
    }
    if (timeline.rowAt(e.y, rowRowCount())) |row| {
        panel.selected_row = row;
        const data = &ui.app.doc.anim.data;
        if (row < data.track_count) {
            const track = &data.tracks[row];
            var nearest: ?u32 = null;
            var captured: anim_mod.Value = undefined;
            for (track.keys[0..track.key_count]) |key| {
                const center = grid.left(key.frame) + timeline.cell / 2;
                if (@abs(e.x - center) <= timeline.cell / 2) {
                    // Overlapping keys collapse to the last match at the same
                    // frame — validation forbids duplicates anyway.
                    nearest = key.frame;
                    captured = key.value;
                }
            }
            if (nearest != null) {
                panel.drag_key = .{ .row = row, .from = nearest.?, .value = captured };
                panel.drag = timeline.Drag.begin(grid, e.x, .{ .key = nearest.? });
                c.gtk_widget_queue_draw(panel.strip);
                return 1;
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

fn rowRowCount() usize {
    return ui.app.doc.anim.data.track_count;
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

fn stripRelease(_: ?*c.GtkWidget, _: ?*c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    const panel = thePanel();
    const drag = panel.drag orelse return 1;
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    switch (drag.target) {
        .key => {
            if (panel.drag_key) |dkey| {
                const to = drag.frame(grid);
                const track = &ui.app.doc.anim.data.tracks[dkey.row];
                if (to != dkey.from) {
                    const ops = [_]edits.Edit{
                        switch (track.kind) {
                            .bend => .{ .remove_bend_key = .{ .edge = track.edge, .frame = dkey.from } },
                            .weight => .{ .remove_weight_key = .{ .shape = track.shape, .frame = dkey.from } },
                        },
                        switch (track.kind) {
                            .bend => .{ .set_bend_key = .{ .edge = track.edge, .frame = to, .radians = dkey.value.bend } },
                            .weight => .{ .set_weight_key = .{ .shape = track.shape, .frame = to, .weight = dkey.value.weight } },
                        },
                    };
                    commitOps(&ops);
                }
            }
        },
        .handle => {
            const committed = editLoopRange(drag.range(grid, currentRange()));
            commitOps(&committed);
        },
        else => {},
    }
    panel.drag = null;
    panel.drag_key = null;
    c.gtk_widget_queue_draw(panel.strip);
    return 1;
}

fn editLoopRange(range: timeline.Range) [1]edits.Edit {
    return .{.{ .set_loop = .{ .loop = .{ .first = @max(1, range.first), .last = @max(1, range.last) } } }};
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

fn addKeyClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const panel = thePanel();
    const data = &ui.app.doc.anim.data;
    if (data.track_count == 0) {
        ui.status("No tracks yet — a track appears when you key a branch");
        return;
    }
    const row = panel.selected_row orelse defaultBendRow();
    if (row == null) {
        ui.status("Select a timeline row to key");
        return;
    }
    const track = &data.tracks[row.?];
    if (track.kind != .bend) {
        ui.status("Only bend rows accept keys");
        return;
    }
    const op: edits.Edit = switch (track.kind) {
        .bend => addKeyOp(track, panel.playhead),
        .weight => .{ .set_weight_key = .{ .shape = track.shape, .frame = panel.playhead, .weight = track.sampleWeight(@floatFromInt(panel.playhead)) catch 0 } },
    };
    const ops = [_]edits.Edit{op};
    commitOps(&ops);
}

fn defaultBendRow() ?usize {
    const data = &ui.app.doc.anim.data;
    var found: ?usize = null;
    for (data.tracks[0..data.track_count], 0..) |*track, i| {
        if (track.kind == .bend) {
            if (found != null) return null; // ambiguous
            found = i;
        }
    }
    return found;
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
    const op: edits.Edit = switch (track.kind) {
        .bend => .{ .remove_bend_key = .{ .edge = track.edge, .frame = panel.playhead } },
        .weight => .{ .remove_weight_key = .{ .shape = track.shape, .frame = panel.playhead } },
    };
    const ops = [_]edits.Edit{op};
    commitOps(&ops);
}
