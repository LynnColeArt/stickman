//! Modal editors use the same transaction as a live MCP edit.
const std = @import("std");
const c = @import("c.zig").api;
const ui = @import("ui.zig");
const edits = @import("edits.zig");
const Widget = ?*c.GtkWidget;
const V = [3]f32;

pub fn build(box: Widget) void {
    _ = ui.button(box, "Add spline plane", &add);
    _ = ui.button(box, "Sculpt spline…", &sculpt);
    _ = ui.button(box, "Attach or detach group…", &attach);
}
fn submit(edit: edits.Edit) void {
    const app = ui.app;
    const failure = ui.applyLiveEdits(app.a, "", &.{edit}, null) catch |err| return ui.report(err);
    if (failure) |message| {
        defer app.a.free(message);
        const text = app.a.dupeZ(u8, message) catch return;
        defer app.a.free(text);
        ui.status(text);
    }
}
fn add(_: Widget, _: ?*anyopaque) callconv(.c) void {
    ui.finishDrag();
    var plane: [81]V = undefined;
    for (&plane, 0..) |*p, i| p.* = .{ @as(f32, @floatFromInt(i % 9)) - 4, 0, @as(f32, @floatFromInt(i / 9)) - 4 };
    submit(.{ .surface_create = .{ .columns = 9, .rows = 9, .controls = &plane, .rgb = .{ 0.34, 0.48, 0.24 } } });
}
fn field(box: Widget, name: [*:0]const u8, min: f64, max: f64, value: f64) Widget {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    ui.pack(box, row, false);
    ui.pack(row, ui.label(name), true);
    const spin = c.gtk_spin_button_new_with_range(min, max, 0.01);
    c.gtk_spin_button_set_value(spin, value);
    ui.pack(row, spin, false);
    return spin;
}
fn read(widget: Widget) f32 {
    return @floatCast(c.gtk_spin_button_get_value(widget));
}
fn attach(_: Widget, _: ?*anyopaque) callconv(.c) void {
    dialog(true);
}
fn sculpt(_: Widget, _: ?*anyopaque) callconv(.c) void {
    dialog(false);
}
fn dialog(binding: bool) void {
    ui.finishDrag();
    const app = ui.app;
    if (app.doc.patches.len == 0) return ui.status("Add a spline plane first");
    const scene = &app.doc.anim.data.scene;
    if (binding and scene.count == 0) return ui.status("Create a group first");
    app.file_dialog = true;
    defer app.file_dialog = false;
    const title: [*:0]const u8 = if (binding) "Attach a group pivot" else "Raise or lower the surface";
    const win = c.gtk_message_dialog_new(@ptrCast(app.window), c.GTK_DIALOG_MODAL, c.GTK_MESSAGE_INFO, c.GTK_BUTTONS_NONE, "%s", title);
    defer c.gtk_widget_destroy(win);
    const box = c.gtk_dialog_get_content_area(@ptrCast(win));
    const patches = c.gtk_combo_box_text_new();
    var buf: [160]u8 = undefined;
    for (app.doc.patches) |p| {
        const text = std.fmt.bufPrintZ(&buf, "Surface #{d}   ·   {d} × {d}", .{ p.point, p.columns, p.rows }) catch unreachable;
        c.gtk_combo_box_text_append_text(patches, text);
    }
    c.gtk_combo_box_set_active(patches, 0);
    ui.pack(box, patches, false);
    var groups: Widget = null;
    if (binding) {
        groups = c.gtk_combo_box_text_new();
        for (scene.items[0..scene.count]) |*g| {
            const text = std.fmt.bufPrintZ(&buf, "#{d}   {s}{s}", .{ g.id, g.name.text(), if (g.attachment != null) " (attached)" else "" }) catch unreachable;
            c.gtk_combo_box_text_append_text(groups, text);
        }
        c.gtk_combo_box_set_active(groups, 0);
        ui.pack(box, groups, false);
        _ = c.gtk_dialog_add_button(@ptrCast(win), "Detach", 1);
    }
    const tilt = if (binding) c.gtk_check_button_new_with_label("Align group +Y to surface normal") else null;
    const frame = if (app.panel) |panel| panel.playhead else 1;
    if (binding) {
        ui.pack(box, tilt, false);
    } else {
        const text = std.fmt.bufPrintZ(&buf, "Key frame {d}", .{frame}) catch unreachable;
        _ = c.gtk_dialog_add_button(@ptrCast(win), text, 2);
        _ = c.gtk_dialog_add_button(@ptrCast(win), "Remove key", 3);
    }
    const u = field(box, "U", 0, 1, 0.5);
    const v = field(box, "V", 0, 1, 0.5);
    const strength = field(box, if (binding) "Normal offset (m)" else "Y displacement (m)", -20, 20, if (binding) 0 else 0.5);
    const radius = if (binding) null else field(box, "Radius in UV", 0.05, 2, 0.45);
    _ = c.gtk_dialog_add_button(@ptrCast(win), "Cancel", c.GTK_RESPONSE_CANCEL);
    _ = c.gtk_dialog_add_button(@ptrCast(win), "Apply", c.GTK_RESPONSE_ACCEPT);
    c.gtk_widget_show_all(win);
    const result = c.gtk_dialog_run(@ptrCast(win));
    if (result != c.GTK_RESPONSE_ACCEPT and result != 1 and result != 2 and result != 3) return;
    const patch = app.doc.patches[@intCast(c.gtk_combo_box_get_active(patches))];
    if (binding) {
        const id = scene.items[@intCast(c.gtk_combo_box_get_active(groups))].id;
        if (result == 1) return submit(.{ .surface_detach = .{ .group = id } });
        return submit(.{ .surface_attach = .{ .point = patch.point, .group = id, .uv = .{ read(u), read(v) }, .offset = read(strength), .align_normal = c.gtk_toggle_button_get_active(@ptrCast(tilt)) != 0 } });
    }
    if (result == 3) return submit(.{ .surface_unkey = .{ .point = patch.point, .frame = frame } });
    var buf_net: [4096]V = undefined;
    const base = if (result == 2) patch.at(@floatFromInt(frame), &buf_net) else patch.controls;
    const net = app.a.dupe(V, base) catch |err| return ui.report(err);
    defer app.a.free(net);
    const r = read(radius);
    const center = [2]f32{ read(u), read(v) };
    const delta = read(strength);
    for (net, 0..) |*p, i| {
        const x = (@as(f32, @floatFromInt(i % patch.columns)) - 1) / @as(f32, @floatFromInt(patch.columns - 3)) - center[0];
        const z = (@as(f32, @floatFromInt(i / patch.columns)) - 1) / @as(f32, @floatFromInt(patch.rows - 3)) - center[1];
        const w = @max(0, 1 - (x * x + z * z) / (r * r));
        p[1] += delta * w * w;
    }
    if (result == 2) return submit(.{ .surface_key = .{ .point = patch.point, .frame = frame, .controls = net } });
    submit(.{ .surface_update = .{ .point = patch.point, .controls = net } });
}
