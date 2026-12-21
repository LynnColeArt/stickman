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
    frame_entry: ?*c.GtkWidget = null,
    bend_entries: [3]?*c.GtkWidget = @splat(null),
    weight_entry: ?*c.GtkWidget = null,
    loop_toggle: ?*c.GtkWidget = null,
    scroll_frame: u32 = 1,
    selected_row: ?usize = null,
    playhead: u32 = 1,
    drag: ?timeline.Drag = null,
    drag_key: ?DragKey = null,
};

const DragKey = struct { row: usize, from: u32 };

/// Seconds mapping to a one-based display frame under the current fps.
pub fn secondsForFrame(frame: u32, fps: u32) f64 {
    return @as(f64, @floatFromInt(frame - 1)) / @as(f64, @floatFromInt(@max(1, fps)));
}

pub fn createPanel() void {
    const content = ui.page("Animation");
    const transport = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    ui.pack(content, transport, false);
    _ = ui.button(transport, "Play / Pause", &playToggled);
    _ = ui.button(transport, "Stop", &stopClicked);
    _ = ui.button(transport, "Key row", &addKeyClicked);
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
    const loop_toggle = c.gtk_check_button_new_with_label("Loop");
    ui.pack(options, loop_toggle, false);
    signal(loop_toggle, "toggled", &loopToggled);

    const frame_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    ui.pack(content, frame_row, false);
    ui.pack(frame_row, ui.label("Frame"), false);
    const frame_entry = numberEntry(frame_row, "1", "Frame number — Enter to seek");
    signal(frame_entry, "activate", &frameChanged);
    _ = ui.button(frame_row, "Go", &goClicked);

    ui.heading(content, "Bend — local XYZ degrees");
    const bend_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
    ui.pack(content, bend_row, false);
    var bend_entries: [3]?*c.GtkWidget = undefined;
    for ([_][*:0]const u8{ "X", "Y", "Z" }, 0..) |axis, i| {
        ui.pack(bend_row, ui.label(axis), false);
        bend_entries[i] = numberEntry(bend_row, "0", "Bend angle in degrees");
    }
    _ = ui.button(content, "Key selected branch", &keyBranchClicked);

    const weight_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    ui.pack(content, weight_row, false);
    ui.pack(weight_row, ui.label("Shape weight (0–1)"), false);
    const weight_entry = numberEntry(weight_row, "0", "Weight for selected shape row");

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
    c.gtk_scrolled_window_set_policy(scroll, c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
    const strip = c.gtk_drawing_area_new();
    c.gtk_widget_set_size_request(strip, 300, @intCast(timeline.trackHeight(1) + timeline.range_height + 2));
    c.gtk_widget_add_events(strip, c.GDK_BUTTON_PRESS_MASK | c.GDK_BUTTON_RELEASE_MASK | c.GDK_POINTER_MOTION_MASK);
    signal(strip, "draw", &drawStrip);
    signal(strip, "button-press-event", &stripPress);
    signal(strip, "button-release-event", &stripRelease);
    signal(strip, "motion-notify-event", &stripMotion);
    c.gtk_container_add(scroll, strip);
    ui.pack(content, scroll, true);

    ui.app.panel = .{ .strip = strip, .box = content, .fps_entry = entry, .name_entry = name_entry, .frame_entry = frame_entry, .bend_entries = bend_entries, .weight_entry = weight_entry, .loop_toggle = loop_toggle };
}

fn numberEntry(row: ?*c.GtkWidget, initial: [*:0]const u8, tooltip: [*:0]const u8) ?*c.GtkWidget {
    const entry = c.gtk_entry_new();
    c.gtk_entry_set_width_chars(entry, 5);
    c.gtk_entry_set_max_width_chars(entry, 7);
    c.gtk_entry_set_text(entry, initial);
    c.gtk_widget_set_tooltip_text(entry, tooltip);
    ui.pack(row, entry, false);
    return entry;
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
    const panel = if (ui.app.panel) |*panel| panel else return;
    const was_updating = ui.app.updating;
    ui.app.updating = true;
    defer ui.app.updating = was_updating;
    const busy = ui.app.job != null or ui.app.queued != null;
    c.gtk_widget_set_sensitive(panel.box, @intFromBool(!busy));
    if (panel.selected_row) |row| {
        if (row >= ui.app.doc.anim.data.track_count) panel.selected_row = null;
    }
    c.gtk_toggle_button_set_active(@ptrCast(panel.loop_toggle), @intFromBool(clock().loop != null));
    var fps_buffer: [16]u8 = undefined;
    const fps_text = std.fmt.bufPrintSentinel(&fps_buffer, "{d}", .{frameRate()}, 0) catch unreachable;
    c.gtk_entry_set_text(panel.fps_entry, fps_text);
    if (panel.strip) |strip| {
        c.gtk_widget_set_size_request(strip, 300, timeline.trackHeight(ui.app.doc.anim.data.track_count) + timeline.range_height + 2);
        c.gtk_widget_queue_draw(strip);
    }
}

fn lastFrame() u32 {
    const data = &ui.app.doc.anim.data;
    var last: u32 = @max(data.clock.end, 120);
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
    if (panel.drag) |drag| {
        if (drag.target == .handle) preview = drag.range(grid, currentRange());
    }
    const painter = timeline.Painter.begin(cr, grid, rows_memory[0..count], preview);
    for (data.tracks[0..count], 0..) |*track, i| {
        const source = if (panel.drag_key) |key| if (key.row == i) key.from else null else null;
        var pending: ?u32 = null;
        if (source) |from| {
            if (panel.drag) |drag| {
                const to = drag.frame(grid);
                if (from == to or track.findKey(to) == null) pending = to;
            }
        }
        for (track.keys[0..track.key_count]) |key| {
            if (pending != null and source == key.frame) continue;
            painter.key(i, key.frame, source == key.frame);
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
    const clamped = if (clock().loop) |l| std.math.clamp(frame, l.first, l.last) else std.math.clamp(frame, 1, anim_mod.max_clip);
    const panel = thePanel();
    panel.playhead = clamped;
    player().seconds = if (clock().loop) |l| secondsForFrame(clamped - l.first + 1, frameRate()) else secondsForFrame(clamped, frameRate());
    updateFrameLabel();
    _ = player().poseAt(&ui.app.doc, &ui.app.mesh, ui.app.revision, ui.app.animation_revision, player().seconds) catch |err| {
        ui.report(err);
        player().clearPose();
    };
    c.gtk_widget_queue_draw(ui.app.area);
    c.gtk_widget_queue_draw(panel.strip);
}

pub fn updateFrameLabel() void {
    const panel = thePanel();
    var buffer: [16]u8 = undefined;
    c.gtk_entry_set_text(panel.frame_entry, std.fmt.bufPrintSentinel(&buffer, "{d}", .{panel.playhead}, 0) catch unreachable);
}

pub fn resetDocument() void {
    if (ui.app.panel) |*panel| {
        panel.playhead = 1;
        panel.scroll_frame = 1;
        panel.selected_row = null;
        panel.drag = null;
        panel.drag_key = null;
        updateFrameLabel();
    }
}

fn stripPress(area: ?*c.GtkWidget, event: ?*c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    _ = area;
    const e = event.?;
    const panel = thePanel();
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    // Loop handles win when a loop is set; otherwise everything scrubs.
    if (clock().loop) |l| {
        if (e.y >= @as(f64, @floatFromInt(timeline.trackHeight(rowRowCount())))) if (grid.handleAt(.{ .first = l.first, .last = l.last }, e.x)) |handle| {
            panel.drag = timeline.Drag.begin(grid, e.x, .{ .handle = handle });
            return 1;
        };
    }
    if (timeline.rowAt(e.y, rowRowCount())) |row| {
        panel.selected_row = row;
        const data = &ui.app.doc.anim.data;
        if (row < data.track_count) {
            const track = &data.tracks[row];
            showSample(track, panel.playhead);
            var nearest: ?u32 = null;
            for (track.keys[0..track.key_count]) |key| {
                const center = grid.left(key.frame) + timeline.cell / 2;
                if (@abs(e.x - center) <= timeline.cell / 2) {
                    // Overlapping keys collapse to the last match at the same
                    // frame — validation forbids duplicates anyway.
                    nearest = key.frame;
                }
            }
            if (nearest != null) {
                setPlayheadFrame(nearest.?);
                showSample(track, nearest.?);
                panel.drag_key = .{ .row = row, .from = nearest.? };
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
            const committed = editLoopRange(drag.range(grid, currentRange()));
            commitOps(&committed);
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
    if (frame == 0 or frame > anim_mod.max_clip) {
        ui.status("Frame out of range");
        return;
    }
    setPlayheadFrame(frame);
    thePanel().scroll_frame = thePanel().playhead;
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
    commitOps(&.{.{ .set_bend_key = .{ .edge = .{ edge.a, edge.b }, .frame = thePanel().playhead, .radians = radians } }});
    thePanel().selected_row = ui.app.doc.anim.data.bendTrackIndex(.{ edge.a, edge.b });
    setPlayheadFrame(thePanel().playhead);
}

fn addKeyClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const panel = thePanel();
    const data = &ui.app.doc.anim.data;
    const row = panel.selected_row orelse {
        ui.status("Select a timeline row, or key a selected branch");
        return;
    };
    if (row >= data.track_count) return;
    const track = &data.tracks[row];
    const op: edits.Edit = switch (track.kind) {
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
    const op: edits.Edit = switch (track.kind) {
        .bend => .{ .remove_bend_key = .{ .edge = track.edge, .frame = panel.playhead } },
        .weight => .{ .remove_weight_key = .{ .shape = track.shape, .frame = panel.playhead } },
    };
    const ops = [_]edits.Edit{op};
    commitOps(&ops);
    panel.selected_row = null;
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
    // Translate the target as a whole so its surface keeps vertex correspondence.
    const rest = ui.app.doc;
    var target = rest;
    try target.translateObject(edge.a, .{ 0, 0, 0.125 });
    _ = try target.captureShape("smoke-shape");
    ui.app.doc.anim = target.anim;
    ui.commit(rest);
    if (ui.app.doc.anim.shape_count != 1 or ui.app.doc.anim.data.track_count != 2) return error.SmokeShapeMissing;
    panel.selected_row = 1;
    setPlayheadFrame(6);
    c.gtk_entry_set_text(panel.weight_entry, "0.75");
    addKeyClicked(null, null);
    const weight_track = ui.app.doc.anim.data.track(1) orelse return error.SmokeWeightTrackMissing;
    const key = weight_track.findKey(6) orelse return error.SmokeWeightKeyMissing;
    if (weight_track.keys[key].value.weight != 0.75) return error.SmokeWeightIncorrect;
}

/// Drive the same press, motion and release handlers as a pointer gesture.
pub fn smokeDragKey(row: usize, from: u32, to: u32) !void {
    const panel = thePanel();
    panel.scroll_frame = 1;
    const grid = gridFor(c.gtk_widget_get_allocated_width(panel.strip));
    const y: f64 = @floatFromInt(timeline.ruler_height + row * timeline.row_height + timeline.row_height / 2);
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
    };
    c.gtk_entry_set_text(entry, value);
    addKeyClicked(null, null);
}
