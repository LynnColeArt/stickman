const std = @import("std");
const core = @import("core");
const c = @import("c.zig").api;
const viewport = @import("viewport.zig");
const live = @import("live.zig");
const edits = @import("edits.zig");
const anim_ui = @import("animation_ui.zig");
const recovery = @import("recovery.zig");
const D = core.document.Document;
const Slider = @import("slider.zig").Slider;
const Property = @import("slider.zig").Property;
const is_macos = @import("builtin").os.tag == .macos;
const Tab = enum(c_int) { point, branch, surface };
const inspector_min_width = 340;
pub var app: *App = undefined;
pub const App = struct {
    a: std.mem.Allocator,
    io: std.Io,
    point_color: core.color.RGB = core.color.default_srgb,
    recovery: ?recovery.Slot = null,
    doc: D = .{},
    history: core.document.History = undefined,
    history_initialized: bool = false,
    mesh: core.surface.Mesh = undefined,
    window: ?*c.GtkWidget = null,
    area: ?*c.GtkWidget = null,
    status: ?*c.GtkWidget = null,
    selected_label: ?*c.GtkWidget = null,
    sliders: [std.enums.values(Property).len]Slider = undefined,
    inspector: ?*c.GtkWidget = null,
    night_mode: ?*c.GtkWidget = null,
    night: bool = true,
    split_button: ?*c.GtkWidget = null,
    structure_actions: ?*c.GtkWidget = null,
    point_actions: ?*c.GtkWidget = null,
    undo_item: ?*c.GtkWidget = null,
    redo_item: ?*c.GtkWidget = null,
    application: ?*c.GtkApplication = null,
    undo_action: ?*c.GSimpleAction = null,
    redo_action: ?*c.GSimpleAction = null,
    next_branch: ?*c.GtkWidget = null,
    slider_cancelled: bool = false,
    branch_label: ?*c.GtkWidget = null,
    branch_blend_inherit: ?*c.GtkWidget = null,
    branch: ?usize = null,
    negative: ?*c.GtkWidget = null,
    point_blend_global: ?*c.GtkWidget = null,
    surface_mode: ?*c.GtkWidget = null,
    refine: ?*c.GtkWidget = null,
    branch_negative: ?*c.GtkWidget = null,
    symmetry: ?*c.GtkWidget = null,
    create_point: ?*c.GtkWidget = null,
    copy_x: ?*c.GtkWidget = null,
    copy_y: ?*c.GtkWidget = null,
    object_color: ?*c.GtkWidget = null,
    selected: ?u32 = null,
    camera: viewport.Camera = .{},
    guides: bool = true,
    zoom_source: c_uint = 0,
    draw_scratch: std.heap.ArenaAllocator = undefined,
    updating: bool = false,
    drag: enum { none, move, branch, object, resize, orbit, pan, slider, group_key, position_key, bend_key } = .none,
    motion_anchor: u32 = 0,
    bend_inverse: core.geometry.math.Mat4 = core.geometry.math.identity,
    bend_tip: core.surface.V = .{ 0, 0, 0 },
    bend_twist: f32 = 0,
    before: ?D = null,
    drag_branch: usize = 0,
    drag_moved: bool = false,
    start_x: f64 = 0,
    start_y: f64 = 0,
    start_position: [3]f32 = .{ 0, 0, 0 },
    start_camera: viewport.Camera = .{},
    start_dimensions: [3]f32 = .{ 0, 0, 0 },
    resize_axis: usize = 0,
    resize_sign: f32 = 1,
    path: ?[]u8 = null,
    saved: ?[]u8 = null,
    disk_digest: ?[32]u8 = null,
    live_server: ?live.Server = null,
    live_source: c_uint = 0,
    live_menu: ?*c.GtkWidget = null,
    live_action: ?*c.GSimpleAction = null,
    file_dialog: bool = false,
    smoke_dir: ?[]const u8 = null,
    smoke_failed: bool = false,
    revision: u64 = 0,
    animation_revision: u64 = 0,
    player: core.playback.Player = undefined,
    player_source: c_uint = 0,
    panel: ?anim_ui.Panel = null,
    player_last_us: i64 = 0,
    job: ?*Job = null,
    queued: ?core.generation.Request = null,
    displayed_points: std.ArrayList(core.document.Point) = .empty,
};
const Job = struct {
    request: core.generation.Request,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mesh: ?core.surface.Mesh = null,
    failure: ?anyerror = null,
    thread: ?std.Thread = null,
};
fn runJob(job: *Job) void {
    job.mesh = core.generation.generate(std.heap.page_allocator, job.request) catch |err| block: {
        job.failure = err;
        break :block null;
    };
    job.done.store(true, .release);
}
fn discardQueued() void {
    if (app.queued) |*queued| queued.document.deinit();
    app.queued = null;
}
fn launchQueued() !void {
    errdefer discardQueued();
    const request = app.queued orelse return;
    const job = try std.heap.page_allocator.create(Job);
    errdefer std.heap.page_allocator.destroy(job);
    job.* = .{ .request = request };
    job.request.cancel = &job.cancelled;
    job.thread = try std.Thread.spawn(.{}, runJob, .{job});
    app.job = job;
    app.queued = null;
    anim_ui.refreshPanel();
}
fn invalidateJobs() void {
    app.revision += 1;
    discardQueued();
    if (app.job) |job| job.cancelled.store(true, .release);
}
fn collectJob(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (app.job) |job| {
        if (!job.done.load(.acquire)) return 1;
        job.thread.?.join();
        if (job.mesh) |*mesh| {
            defer mesh.deinit(std.heap.page_allocator);
            if (job.request.revision == app.revision) {
                // Move the worker-owned buffers onto the UI allocator only after completion.
                if (copyPreview(mesh.*)) |_| {
                    var text_buffer: [96]u8 = undefined;
                    const text = std.fmt.bufPrintZ(&text_buffer, "{s} surface · {d} triangles", .{ if (app.mesh.mode == .ordinary) "Regular" else "Fused", app.mesh.indices.len / 3 }) catch "Surface ready";
                    status(text);
                    refreshPose();
                } else |err| report(err);
            }
        } else if (job.request.revision == app.revision) {
            if (job.failure) |failure| if (failure != error.Cancelled) report(failure);
        }
        // Release only after the optional mesh's deferred cleanup above has run.
        job.request.document.deinit();
        std.heap.page_allocator.destroy(job);
        app.job = null;
        anim_ui.refreshPanel();
    }
    launchQueued() catch |err| {
        app.queued = null;
        report(err);
    };
    return 1;
}
fn copyPreview(mesh: core.surface.Mesh) !void {
    const positions = try app.a.dupe(core.surface.V, mesh.positions);
    errdefer app.a.free(positions);
    const normals = try app.a.dupe(core.surface.V, mesh.normals);
    errdefer app.a.free(normals);
    const indices = try app.a.dupe(u32, mesh.indices);
    errdefer app.a.free(indices);
    const colors = try app.a.dupe(core.color.RGBA, mesh.colors);
    errdefer app.a.free(colors);
    const sources = try app.a.dupe(core.surface.Mesh.Source, mesh.sources);
    app.mesh.deinit(app.a);
    app.mesh = .{ .positions = positions, .normals = normals, .indices = indices, .revision = mesh.revision, .mode = mesh.mode, .colors = colors, .sources = sources };
}
fn waitSurface() !void {
    for (0..10000) |_| {
        _ = collectJob(null);
        if (app.job == null and app.queued == null) {
            if (app.mesh.revision != app.revision) return error.PreviewFailed;
            return;
        }
        c.g_usleep(1000);
    }
    return error.PreviewTimeout;
}
fn shutdownJobs() void {
    discardQueued();
    if (app.job) |job| {
        job.cancelled.store(true, .release);
        job.thread.?.join();
        if (job.mesh) |*mesh| mesh.deinit(std.heap.page_allocator);
        job.request.document.deinit();
        std.heap.page_allocator.destroy(job);
        app.job = null;
    }
}
// Native host only. Core document and meshing have no GTK dependency.
pub fn atomicWrite(a: std.mem.Allocator, io: std.Io, path: []const u8, bytes: []const u8) !void {
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const temporary = try std.fmt.allocPrint(a, "{s}.tmp-{x}", .{ path, nonce });
    defer a.free(temporary);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = temporary, .data = bytes });
    errdefer std.Io.Dir.cwd().deleteFile(io, temporary) catch {};
    try std.Io.Dir.cwd().rename(temporary, std.Io.Dir.cwd(), path, io);
}
fn signal(widget: anytype, name: [*:0]const u8, callback: anytype) void {
    _ = c.g_signal_connect_data(widget, name, @ptrCast(callback), null, null, 0);
}
pub fn label(text: [*:0]const u8) ?*c.GtkWidget {
    const w = c.gtk_label_new(text);
    c.gtk_label_set_xalign(@ptrCast(w), 0);
    return w;
}
pub fn status(text: [*:0]const u8) void {
    c.gtk_label_set_text(@ptrCast(app.status), text);
}
pub fn report(err: anyerror) void {
    const message: ?[*:0]const u8 = switch (err) {
        error.ProjectTooLarge => "Project exceeds 64 MiB of JSON or 32 MiB compressed. Reduce geometry or captured shapes.",
        error.InvalidStickFile => "The compressed project is incomplete or corrupt.",
        error.UnsupportedStickFormat => "This project uses an unsupported Stick Man format.",
        error.GroupLocked => "Unlock the group before editing its members",
        error.UseEditRest => "Turn on Edit rest to change this point's size",
        error.ConflictingObjectAnimation => "These objects already have separate position keys",
        error.AmbiguousMirrorPoint => "Several points match this X reflection. Turn off Mirror edits X to split only this branch.",
        error.GridBudgetExceeded, error.WorkBudgetExceeded => "Surface exceeds the generation limit. Increase cell size or simplify the form.",
        error.MeshBudgetExceeded => if (app.doc.generation.mode == .ordinary) "Regular surface has too many triangles. Use Smooth or simplify the structure." else "Surface has too many triangles. Increase cell size.",
        error.EmptyGltfMesh => "There is no positive surface to export.",
        error.SubtractionRequiresFused => "Carving needs Fused mode. Make the cutters positive to use Regular.",
        error.DegenerateJunction => "Branches at this joint need more space. Move a neighboring control point.",
        error.RefinementFailed => "Could not safely refine this shape. Disable Refine surface or use a smaller cell size.",
        error.NonManifoldExtraction => if (app.doc.generation.mode == .ordinary) "Could not join these branches. Adjust the controls around the joint." else "Could not form a closed surface. Try a smaller cell size or blend.",
        error.ClippedSurface => "Could not form a closed surface at this setting. Try a smaller cell size or blend.",
        error.DegenerateExtraction => "Could not mesh this shape at this cell size. Try a different cell size.",
        else => null,
    };
    if (message) |m| {
        status(m);
        return;
    }
    const text = std.fmt.allocPrintSentinel(app.a, "Could not complete action: {s}", .{@errorName(err)}, 0) catch return;
    defer app.a.free(text);
    status(text);
}
fn equalSaved() bool {
    const saved = app.saved orelse return false;
    const bytes = app.doc.encode(app.a) catch return false;
    defer app.a.free(bytes);
    return std.mem.eql(u8, saved, bytes);
}
fn slider(property: Property) *Slider {
    return &app.sliders[@intFromEnum(property)];
}
fn showTab(tab: Tab) void {
    c.gtk_notebook_set_current_page(app.inspector, @intFromEnum(tab));
}
fn updateHistoryMenu() void {
    const undo_enabled = @intFromBool(app.history.undo_count > 0);
    const redo_enabled = @intFromBool(app.history.redoCount() > 0);
    if (is_macos) {
        c.g_simple_action_set_enabled(app.undo_action, undo_enabled);
        c.g_simple_action_set_enabled(app.redo_action, redo_enabled);
    } else {
        c.gtk_widget_set_sensitive(app.undo_item, undo_enabled);
        c.gtk_widget_set_sensitive(app.redo_item, redo_enabled);
    }
}
pub fn refresh() void {
    app.updating = true;
    defer app.updating = false;
    if (app.selected) |id| if (app.doc.index(id) == null) {
        app.selected = null;
    };
    const selection = if (app.selected) |id| app.doc.index(id) else null;
    if (selection) |i| {
        const p = app.doc.points[i];
        const text = std.fmt.allocPrintSentinel(app.a, "Control point {d}", .{p.id}, 0) catch return;
        defer app.a.free(text);
        c.gtk_label_set_text(@ptrCast(app.selected_label), text);
    } else {
        c.gtk_label_set_text(@ptrCast(app.selected_label), "Select a control point");
    }
    c.gtk_widget_set_sensitive(app.structure_actions, @intFromBool(selection != null));
    c.gtk_widget_set_sensitive(app.point_actions, @intFromBool(selection != null));
    for ([_]Property{ .x, .y, .z, .width, .height, .depth }, 0..) |prop, k| {
        const value: ?f64 = if (selection) |i| blk: {
            if (k >= 3) break :blk app.doc.points[i].size()[k - 3];
            if (app.player.posed) |*pose| break :blk pose.controls[i][k];
            break :blk app.doc.points[i].position[k];
        } else null;
        slider(prop).display(value, selection != null and (k < 3 or !poseEditing()), app.drag == .slider);
    }
    const fused = app.doc.generation.mode == .fused;
    const can_blend = selection != null and fused;
    const local_blend = if (selection) |i| app.doc.points[i].blend else null;
    c.gtk_widget_set_sensitive(app.point_blend_global, @intFromBool(can_blend));
    c.gtk_toggle_button_set_active(@ptrCast(app.point_blend_global), @intFromBool(local_blend == null));
    slider(.point_blend).display(if (selection != null) local_blend orelse app.doc.generation.blend else null, can_blend and local_blend != null, false);
    c.gtk_widget_set_sensitive(app.negative, @intFromBool(selection != null));
    c.gtk_toggle_button_set_active(@ptrCast(app.negative), if (selection) |i| @intFromBool(app.doc.points[i].negative) else 0);
    c.gtk_widget_set_sensitive(app.object_color, @intFromBool(selection != null));
    if (selection) |i| {
        const rgb = app.doc.points[i].color;
        const rgba: c.GdkRGBA = .{ .red = rgb[0], .green = rgb[1], .blue = rgb[2], .alpha = 1 };
        c.gtk_color_chooser_set_rgba(@ptrCast(app.object_color), &rgba);
    }
    refreshBranch();
    c.gtk_combo_box_set_active(app.surface_mode, @intFromBool(fused));
    c.gtk_widget_set_sensitive(app.refine, @intFromBool(fused));
    c.gtk_toggle_button_set_active(@ptrCast(app.refine), @intFromBool(app.doc.generation.refine));
    slider(.cell_size).display(app.doc.generation.cell_size, fused, false);
    slider(.blend).display(app.doc.generation.blend, fused, false);
    updateHistoryMenu();
    c.gtk_widget_set_sensitive(app.copy_x, @intFromBool(app.doc.point_count != 0));
    c.gtk_widget_set_sensitive(app.copy_y, @intFromBool(app.doc.point_count != 0));
    c.gtk_toggle_button_set_active(@ptrCast(app.symmetry), @intFromBool(app.doc.symmetry));
    const title = std.fmt.allocPrintSentinel(app.a, "{s}Stick Man — {s}", .{ if (equalSaved()) "" else "• ", if (app.path) |p| std.fs.path.basename(p) else if (app.saved == null) "Recovered project" else "Untitled" }, 0) catch return;
    defer app.a.free(title);
    c.gtk_window_set_title(@ptrCast(app.window), title);
    anim_ui.refreshPanel();
    c.gtk_widget_queue_draw(app.area);
}
fn rebuild() !void {
    try app.doc.validate();
    stopPlayback();
    app.player.invalidateControl();
    invalidateJobs();
    if (app.doc.point_count > 0) {
        app.queued = .{ .document = try app.doc.clone(), .revision = app.revision };
        if (app.job == null) try launchQueued();
        refresh();
        status("Generating surface…");
        return;
    }
    var mesh = try core.generation.generate(app.a, .{ .document = app.doc, .revision = app.revision });
    mesh.revision = app.revision;
    app.mesh.deinit(app.a);
    app.mesh = mesh;
    refresh();
}
fn refreshAnimationEdit() void {
    app.animation_revision += 1;
    refreshPose();
}

fn refreshPose() void {
    // The first live key may arrive before the first seek, or while a new
    // surface is being built. Sample only against the matching mesh.
    const panel = &app.panel.?;
    if (!panel.rest_edit and app.mesh.revision == app.revision) {
        const updated = if (app.player.playing)
            app.player.poseAt(&app.doc, &app.mesh, app.revision, app.animation_revision, app.player.seconds)
        else
            app.player.poseFrame(&app.doc, &app.mesh, app.revision, app.animation_revision, @floatFromInt(panel.playhead));
        _ = updated catch |err| {
            app.player.clearPose();
            report(err);
        };
    }
    anim_ui.refreshSelectedSample();
    refresh();
}

pub fn commit(before: *D) void {
    _ = commitChecked(before);
}

/// On rejection swap the failed edit back to the caller for disposal.
fn commitChecked(before: *D) bool {
    if (app.doc.eql(before)) {
        refresh();
        return false;
    }
    edits.checkLocks(before, &app.doc) catch |err| {
        std.mem.swap(D, &app.doc, before);
        refreshPose();
        report(err);
        return false;
    };
    // Every committed edit must fit both the saved file and recovery copy.
    const encoded = app.doc.encode(app.a) catch |err| {
        std.mem.swap(D, &app.doc, before);
        refresh();
        report(err);
        return false;
    };
    defer app.a.free(encoded);
    core.document.format.checkFits(app.a, encoded) catch |err| {
        std.mem.swap(D, &app.doc, before);
        refresh();
        report(err);
        return false;
    };
    const control_changed = !app.doc.controlEql(before);
    if (control_changed) {
        rebuild() catch |err| {
            std.mem.swap(D, &app.doc, before);
            refresh();
            report(err);
            return false;
        };
    } else {
        refreshAnimationEdit();
    }
    defer if (app.drag != .slider) recovery.checkpoint();
    if (app.drag != .slider) {
        app.history.record(before);
        updateHistoryMenu();
    }
    const text = std.fmt.allocPrintSentinel(app.a, "{d} points  ·  {d} edges  ·  {d} triangles", .{ app.doc.point_count, app.doc.edge_count, app.mesh.indices.len / 3 }, 0) catch return true;
    defer app.a.free(text);
    if (app.job != null or app.queued != null) status("Generating surface…") else status(text);
    return true;
}
fn liveRequest(server: *live.Server, a: std.mem.Allocator, request: live.Request) !live.Response {
    if (server.project_path) |path| {
        if (live.relativePath(request.workspace, path) == null) return .{ .status = .unavailable };
    }
    const revision = server.revision();
    const matches = std.mem.eql(u8, request.revision orelse "", &revision);
    if (request.action == .inspect) {
        if (matches) return .{ .status = .unchanged };
    } else {
        if (!matches) return .{ .status = .conflict, .revision = try a.dupe(u8, &revision) };
        if (app.before != null or app.drag != .none or app.panel.?.drag != null or app.panel.?.renaming != null or app.file_dialog)
            return .{ .status = .busy, .message = "The editor is in a gesture or dialog. Try again when it finishes." };
        switch (request.action) {
            .inspect => unreachable,
            .set_viewport => {
                const update = request.view orelse return error.MissingView;
                const doc = displayedDocument();
                app.camera = try update.apply(app.camera, &doc, @floatFromInt(@max(1, c.gtk_widget_get_allocated_width(app.area))), @floatFromInt(@max(1, c.gtk_widget_get_allocated_height(app.area))));
                c.gtk_widget_queue_draw(app.area);
                return .{ .status = .ok, .revision = try a.dupe(u8, &revision), .camera = viewport.View.read(app.camera) };
            },
            .set_timeline => {
                switch (request.transport orelse return error.MissingTransport) {
                    .seek => |frame| {
                        if (frame == 0) return error.InvalidFrame;
                        if (app.job != null or app.queued != null) return error.SurfacePending;
                        anim_ui.exitRestEdit();
                        anim_ui.setPlayheadFrame(frame);
                        anim_ui.revealPlayhead();
                    },
                    .play => if (!app.player.playing) {
                        if (app.job != null or app.queued != null) return error.SurfacePending;
                        startPlayback();
                        if (!app.player.playing) return error.NoAnimation;
                    },
                    .pause => stopPlayback(),
                    .stop => {
                        if (app.job != null or app.queued != null) return error.SurfacePending;
                        anim_ui.exitRestEdit();
                        resetPlaybackClicked(null, null);
                    },
                    .rest => c.gtk_toggle_button_set_active(@ptrCast(app.panel.?.rest_toggle), 1),
                }
                return liveEditorState(try a.dupe(u8, &revision));
            },
            .select_object => {
                try anim_ui.selectObject(request.selection orelse return error.MissingSelection);
                return liveEditorState(try a.dupe(u8, &revision));
            },
            .edit => if (try applyLiveEdits(a, request.workspace, request.operations, request.named_operations)) |message| {
                return .{ .status = .invalid, .message = message };
            },
            .save_project => {
                const path = server.project_path orelse return error.UntitledProject;
                const canonical = try std.Io.Dir.cwd().realPathFileAlloc(app.io, path, a);
                if (!std.mem.eql(u8, path, canonical) or !core.document.format.isProject(path)) return error.InvalidProjectPath;
                if ((try std.Io.Dir.cwd().statFile(app.io, path, .{})).kind != .file) return error.InvalidProjectPath;
                try writeProject(path, .live_save);
            },
            .save_project_as => try writeProject(try live.projectPath(a, app.io, request), .live_create),
            .new_project, .open_project => {
                if (!equalSaved()) return error.UnsavedChanges;
                const path = if (request.action == .open_project) try live.projectPath(a, app.io, request) else null;
                try replaceProject(path, server);
            },
        }
        try server.observe(&app.doc);
    }
    const current = server.revision();
    const model = try server.snapshot.?.encode(a);
    var state = liveEditorState(try a.dupe(u8, &current));
    state.file_path = if (server.project_path) |path| live.relativePath(request.workspace, path) else null;
    state.model = model;
    state.camera = viewport.View.read(app.camera);
    state.dirty = app.saved == null or !std.mem.eql(u8, app.saved.?, model);
    return state;
}

fn liveEditorState(revision: []const u8) live.Response {
    return .{
        .status = .ok,
        .revision = revision,
        .pose_frame = if (app.player.posed != null) app.player.pose_time else null,
        .playhead = app.panel.?.playhead,
        .playing = app.player.playing,
        .selection = if (app.panel.?.selection.active) |id| .{ .group = id } else if (app.selected) |id| .{ .point = id } else .clear,
    };
}

pub fn applyLiveEdits(a: std.mem.Allocator, workspace: []const u8, operations: []const edits.Edit, named: ?[]const std.json.Value) !?[]const u8 {
    const candidate = try a.create(D);
    defer a.destroy(candidate);
    candidate.* = try app.doc.clone();
    defer candidate.deinit();
    if (named != null and operations.len > 0) return error.AmbiguousEditBatch;
    const result = if (named) |batch| edits.applyNamed(a, candidate, batch, .{ .io = app.io, .root = workspace }) else edits.apply(candidate, operations);
    if (result) |failure| {
        return try std.fmt.allocPrint(a, "Edit {d} ({s}): {s}", .{ failure.index, failure.name, @errorName(failure.cause) });
    }
    if (candidate.eql(&app.doc)) return null;
    const previous_branch = app.branch;
    const previous_selection = app.selected;
    std.mem.swap(D, &app.doc, candidate);
    app.branch = null;
    if (app.selected) |id| if (app.doc.index(id) == null) {
        app.selected = null;
    };
    if (!commitChecked(candidate)) {
        app.branch = previous_branch;
        app.selected = previous_selection;
        refresh();
        return error.LiveEditFailed;
    }
    return null;
}
fn pollLive(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (app.panel == null) return 1;
    const server = &app.live_server.?;
    // While a drag is in progress the editor can still cancel back to this document.
    server.observe(if (app.before) |*before| before else &app.doc) catch |err| {
        report(err);
        return 1;
    };
    server.poll(&liveRequest);
    return 1;
}
fn stopLive() void {
    if (app.live_server) |*server| {
        _ = c.g_source_remove(app.live_source);
        server.deinit();
        app.live_server = null;
        app.live_source = 0;
    }
}
fn syncLiveMenu() void {
    const active: c.gboolean = @intFromBool(app.live_server != null);
    if (app.live_action) |action| c.g_simple_action_set_state(action, c.g_variant_new_boolean(active));
    if (app.live_menu) |item| c.gtk_check_menu_item_set_active(item, active);
}
fn closeLive() void {
    stopLive();
    syncLiveMenu();
}
fn startLive() !void {
    var server = try live.Server.init(app.a, app.io);
    errdefer server.deinit();
    try server.setPath(app.path);
    app.live_server = server;
    app.live_source = c.g_timeout_add(25, &pollLive, null);
}
fn shareLive(active: bool) void {
    if (active == (app.live_server != null)) return;
    if (active) {
        startLive() catch |err| {
            syncLiveMenu();
            return report(err);
        };
        status("Live MCP sharing enabled for this document");
    } else {
        closeLive();
        status("Live MCP sharing stopped");
    }
}
fn shareLiveClicked(widget: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    shareLive(c.gtk_check_menu_item_get_active(widget) != 0);
}
fn displayedMesh() core.surface.Mesh {
    var mesh = app.mesh;
    if (app.player.posed) |*pose| {
        if (pose.positions.len == mesh.positions.len and pose.normals.len == mesh.normals.len) {
            mesh.positions = pose.positions;
            mesh.normals = pose.normals;
        }
    }
    return mesh;
}

fn displayedDocument() D {
    var doc = app.doc;
    if (app.player.posed) |*pose| {
        if (pose.controls.len != doc.point_count) return doc;
        app.displayed_points.resize(app.a, doc.point_count) catch return doc;
        @memcpy(app.displayed_points.items, doc.pointSlice());
        doc.points = app.displayed_points.items;
        for (doc.points, pose.controls) |*point, position| point.position = position;
    }
    return doc;
}

fn draw(_: ?*c.GtkWidget, cr: ?*c.cairo_t, _: ?*anyopaque) callconv(.c) c.gboolean {
    const moving = app.drag == .orbit or app.drag == .pan or app.player.playing or app.zoom_source != 0;
    // Reuse transient frame buffers only for the duration of navigation
    // or playback. The final antialiased redraw releases the arena.
    defer _ = app.draw_scratch.reset(if (moving) .{ .retain_with_limit = 64 * 1024 * 1024 } else .free_all);
    const doc = displayedDocument();
    const width = c.gtk_widget_get_allocated_width(app.area);
    const height = c.gtk_widget_get_allocated_height(app.area);
    viewport.drawWithSamples(app.draw_scratch.allocator(), cr, width, height, doc, displayedMesh(), app.camera, app.selected, app.branch, app.guides, if (moving) 1 else 2) catch |err| {
        report(err);
        return 1;
    };
    if (app.panel) |*panel| {
        const object = if (panel.selected_layer == app.selected and panel.selection.points.items.len == 1)
            panel.selected_layer
        else
            null;
        viewport.highlightSelection(app.draw_scratch.allocator(), cr, &doc, app.camera, panel.selection.active, object, @floatFromInt(width), @floatFromInt(height));
    }
    viewport.drawCompass(cr, app.camera, @floatFromInt(width), @floatFromInt(height));
    return 1;
}
pub fn togglePlayClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (app.player.playing) stopPlayback() else startPlayback();
}
fn startPlayback() void {
    if (app.doc.point_count == 0) {
        status("Add points first — animation deforms the generated surface");
        return;
    }
    if (app.doc.anim.data.track_count == 0 and app.doc.anim.data.scene.key_count == 0 and app.doc.anim.data.surface_end == 0) {
        status("Add a keyframe to play the timeline");
        return;
    }
    anim_ui.exitRestEdit();
    const clock = app.doc.anim.data.clock;
    if (clock.loop == null and app.panel.?.playhead >= clock.end) {
        anim_ui.setPlayheadFrame(1);
        anim_ui.revealPlayhead();
    }
    app.player.playing = true;
    app.player_last_us = c.g_get_monotonic_time();
    if (app.player_source == 0) {
        const interval: c_uint = @intCast(@max(1, 1000 / @as(u32, @max(1, app.doc.anim.data.clock.fps))));
        app.player_source = c.g_timeout_add(interval, &playbackTick, null);
    }
    anim_ui.updateTransport();
    status("Playing animation");
}
pub fn stopPlayback() void {
    app.player.playing = false;
    anim_ui.updateTransport();
    app.player_last_us = 0;
    if (app.player_source != 0) {
        _ = c.g_source_remove(app.player_source);
        app.player_source = 0;
    }
    c.gtk_widget_queue_draw(app.area);
}
pub fn resetPlaybackClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const clock = app.doc.anim.data.clock;
    anim_ui.setPlayheadFrame(if (clock.loop) |range| range.first else 1);
    anim_ui.revealPlayhead();
    status("Playback stopped");
}
fn playbackTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (!app.player.playing) {
        app.player_source = 0;
        return 0;
    }
    const now_us = c.g_get_monotonic_time();
    if (app.player_last_us != 0) {
        const dt = @as(f64, @floatFromInt(now_us - app.player_last_us)) / 1_000_000.0;
        app.player.seconds += @min(dt, 0.25);
    }
    app.player_last_us = now_us;
    const clock = app.doc.anim.data.clock;
    if (clock.loop == null) {
        const end_seconds = @as(f64, @floatFromInt(clock.end - 1)) / @as(f64, @floatFromInt(@max(1, clock.fps)));
        if (app.player.seconds >= end_seconds) {
            app.player.seconds = end_seconds;
            _ = app.player.poseAt(&app.doc, &app.mesh, app.revision, app.animation_revision, app.player.seconds) catch null;
            if (app.panel) |*panel| {
                panel.playhead = clock.end;
                anim_ui.updateFrameLabel();
                c.gtk_widget_queue_draw(panel.strip);
            }
            stopPlayback();
            return 0;
        }
    }
    _ = app.player.poseAt(&app.doc, &app.mesh, app.revision, app.animation_revision, app.player.seconds) catch |err| {
        report(err);
        stopPlayback();
        return 0;
    };
    if (app.panel) |*panel| {
        const frame = clock.displayFrame(app.player.seconds) catch 1;
        if (panel.playhead != frame) {
            panel.playhead = frame;
            anim_ui.updateFrameLabel();
            anim_ui.revealPlayhead();
        }
        if (panel.selection.active != null) anim_ui.refreshSelectedSample();
        if (panel.strip) |strip| c.gtk_widget_queue_draw(strip);
    }
    c.gtk_widget_queue_draw(app.area);
    return 1;
}
fn editProperty(property: Property, number: f64) void {
    if (app.updating) return;
    if (app.slider_cancelled) {
        refresh();
        return;
    }
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    applyProperty(property, @floatCast(number)) catch |err| {
        refresh();
        report(err);
        return;
    };
    commit(&before);
}
fn applyProperty(property: Property, value: f32) !void {
    switch (property) {
        .x, .y, .z, .width, .height, .depth, .point_blend => {
            const id = app.selected orelse return error.InvalidSelection;
            const p = app.doc.points[app.doc.index(id).?];
            if (property == .point_blend) return app.doc.setPointBlend(id, value);
            if (property.isPosition()) {
                if (poseEditing()) {
                    const frame = app.panel.?.playhead;
                    const anchor = app.doc.motionAnchor(id) orelse return error.InvalidSelection;
                    const data = &app.doc.anim.data;
                    var offset: core.surface.V = if (data.positionTrackIndex(anchor)) |i|
                        try data.tracks[i].samplePosition(&app.doc.anim.data, @floatFromInt(frame))
                    else
                        .{ 0, 0, 0 };
                    const index = app.doc.index(id).?;
                    const posed = if (app.player.posed) |*pose| pose.controls[index] else p.position;
                    const axis = @intFromEnum(property);
                    var delta: core.surface.V = @splat(0);
                    delta[axis] = value - posed[axis];
                    offset = core.surface.add(offset, try data.scene.localDelta(data.scene.links[index], frame, delta));
                    return data.setPositionKey(anchor, frame, offset);
                }
                var position = p.position;
                position[@intFromEnum(property)] = value;
                return app.doc.move(id, position);
            }
            if (poseEditing()) return error.UseEditRest;
            var dims = p.size();
            dims[@intFromEnum(property) - @intFromEnum(Property.width)] = value;
            return app.doc.dimensions(id, dims);
        },
        .branch_width, .branch_depth, .branch_blend => {
            const i = app.branch orelse return error.InvalidEdge;
            const e = app.doc.edges[i];
            switch (property) {
                .branch_width => try app.doc.branchScale(i, value / 100, e.depth_scale),
                .branch_depth => try app.doc.branchScale(i, e.width_scale, value / 100),
                else => try app.doc.branchBlend(i, value),
            }
        },
        .blend => app.doc.generation.blend = value,
        .cell_size => app.doc.generation.cell_size = value,
    }
}
fn refreshBranch() void {
    if (app.branch) |index| {
        if (index >= app.doc.edge_count or (app.doc.edges[index].a != app.selected and app.doc.edges[index].b != app.selected)) app.branch = null;
    }
    if (app.branch == null) if (app.selected) |id| {
        for (app.doc.edgeSlice(), 0..) |e, i| if (e.a == id or e.b == id) {
            app.branch = i;
            break;
        };
    };
    c.gtk_widget_set_sensitive(app.split_button, @intFromBool(app.branch != null));
    c.gtk_widget_set_sensitive(app.next_branch, @intFromBool(app.branch != null));
    for ([_]Property{ .branch_width, .branch_depth }) |prop| {
        const value: ?f64 = if (app.branch) |i| (if (prop == .branch_width) app.doc.edges[i].width_scale else app.doc.edges[i].depth_scale) * 100 else null;
        slider(prop).display(value, app.branch != null, false);
    }
    const can_blend = app.branch != null and app.doc.generation.mode == .fused;
    const branch_blend = if (app.branch) |i| app.doc.edges[i].blend else null;
    c.gtk_widget_set_sensitive(app.branch_blend_inherit, @intFromBool(can_blend));
    c.gtk_toggle_button_set_active(@ptrCast(app.branch_blend_inherit), @intFromBool(branch_blend == null));
    slider(.branch_blend).display(if (app.branch != null) branch_blend orelse app.doc.generation.blend else null, can_blend and branch_blend != null, false);
    c.gtk_widget_set_sensitive(app.branch_negative, @intFromBool(app.branch != null));
    if (app.branch) |index| {
        const e = app.doc.edges[index];
        const text = std.fmt.allocPrintSentinel(app.a, "Branch {d} → {d}", .{ e.a, e.b }, 0) catch return;
        defer app.a.free(text);
        c.gtk_label_set_text(@ptrCast(app.branch_label), text);
        c.gtk_toggle_button_set_active(@ptrCast(app.branch_negative), @intFromBool(e.negative));
    } else {
        c.gtk_label_set_text(@ptrCast(app.branch_label), "Select a connected branch");
        c.gtk_toggle_button_set_active(@ptrCast(app.branch_negative), 0);
    }
}
fn nextBranch(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const id = app.selected orelse return;
    const first_branch = if (app.branch) |i| i + 1 else 0;
    for (0..app.doc.edge_count) |offset| {
        const i = (first_branch + offset) % app.doc.edge_count;
        const e = app.doc.edges[i];
        if (e.a == id or e.b == id) {
            app.branch = i;
            refresh();
            return;
        }
    }
}
fn branchBlendChanged(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (app.updating) return;
    const edge = app.branch orelse return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    const value: ?f32 = if (c.gtk_toggle_button_get_active(@ptrCast(app.branch_blend_inherit)) != 0) null else app.doc.generation.blend;
    app.doc.branchBlend(edge, value) catch |err| {
        refresh();
        report(err);
        return;
    };
    commit(&before);
}
fn pointBlendChanged(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (app.updating) return;
    const id = app.selected orelse return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    const value: ?f32 = if (c.gtk_toggle_button_get_active(@ptrCast(app.point_blend_global)) != 0) null else app.doc.generation.blend;
    app.doc.setPointBlend(id, value) catch |err| {
        refresh();
        report(err);
        return;
    };
    commit(&before);
}
fn negativeChanged(_: ?*c.GtkToggleButton, _: ?*anyopaque) callconv(.c) void {
    if (app.updating) return;
    const id = app.selected orelse return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.doc.setNegative(id, c.gtk_toggle_button_get_active(@ptrCast(app.negative)) != 0, false) catch |err| {
        refresh();
        report(err);
        return;
    };
    commit(&before);
}
fn branchNegativeChanged(_: ?*c.GtkToggleButton, _: ?*anyopaque) callconv(.c) void {
    if (app.updating) return;
    const index = app.branch orelse return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.doc.branchNegative(index, c.gtk_toggle_button_get_active(@ptrCast(app.branch_negative)) != 0) catch |err| {
        refresh();
        report(err);
        return;
    };
    commit(&before);
}
fn structureNegative(negative: bool) void {
    const id = app.selected orelse return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.doc.setNegative(id, negative, true) catch |err| {
        report(err);
        return;
    };
    commit(&before);
}
fn cutStructure(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    structureNegative(true);
}
fn addStructure(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    structureNegative(false);
}
fn setQuality(fine: bool) void {
    finishDrag();
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.doc.setQuality(fine);
    commit(&before);
}
fn smoothQuality(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    setQuality(false);
}
fn fineQuality(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    setQuality(true);
}
fn modeChanged(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (app.updating) return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.doc.generation.mode = if (c.gtk_combo_box_get_active(app.surface_mode) == 1) .fused else .ordinary;
    commit(&before);
}
fn refinementChanged(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (app.updating) return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.doc.generation.refine = c.gtk_toggle_button_get_active(@ptrCast(app.refine)) != 0;
    commit(&before);
}
fn objectColorChanged(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (app.updating) return;
    const id = app.selected orelse return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    var rgba: c.GdkRGBA = undefined;
    c.gtk_color_chooser_get_rgba(@ptrCast(app.object_color), &rgba);
    app.doc.setObjectColor(id, .{ @floatCast(rgba.red), @floatCast(rgba.green), @floatCast(rgba.blue) }) catch |err| {
        refresh();
        report(err);
        return;
    };
    commit(&before);
}
fn symmetryChanged(_: ?*c.GtkToggleButton, _: ?*anyopaque) callconv(.c) void {
    if (app.updating) return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.doc.symmetry = c.gtk_toggle_button_get_active(@ptrCast(app.symmetry)) != 0;
    commit(&before);
}
fn mirrorCopyClicked(widget: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    const axis: core.document.MirrorAxis = if (widget == app.copy_x) .x else .y;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.doc.mirrorCopy(axis) catch |err| {
        switch (err) {
            error.PointLimit => status("No more point IDs are available."),
            else => report(err),
        }
        return;
    };
    if (app.doc.point_count == before.point_count) {
        status(if (axis == .x) "All control points lie on X = 0." else "All control points lie on Y = 0.");
        return;
    }
    commit(&before);
}
fn beginSnapshot() bool {
    app.before = app.doc.clone() catch |err| {
        app.drag = .none;
        report(err);
        return false;
    };
    return true;
}

fn sliderPress(_: ?*c.GtkWidget, event: *c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    if (event.button == 1 and app.drag == .none) {
        app.drag = .slider;
        if (!beginSnapshot()) return 0;
    }
    return 0;
}
fn sliderAfter(_: ?*c.GtkWidget, event: *c.GdkEvent, _: ?*anyopaque) callconv(.c) void {
    if (c.gdk_event_get_event_type(event) == c.GDK_BUTTON_RELEASE) {
        if (app.drag == .slider) finishDrag();
        app.slider_cancelled = false;
    }
}
fn sliderGrabBroken(_: ?*c.GtkWidget, _: ?*c.GdkEvent, _: ?*anyopaque) callconv(.c) c.gboolean {
    if (app.drag == .slider) cancelDrag();
    app.slider_cancelled = false;
    return 0;
}
pub fn finishDrag() void {
    // A menu accelerator may run before the readout loses focus.
    const focused = c.gtk_window_get_focus(app.window);
    for (&app.sliders) |*field| if (focused == field.entry) {
        field.applyEntry();
        break;
    };
    defer {
        if (app.before) |*before| before.deinit();
        app.before = null;
    }
    if (app.drag == .slider) {
        if (app.before) |before| if (!before.eql(&app.doc)) app.history.record(&before);
        recovery.checkpoint();
        app.drag = .none;
        refresh();
        return;
    }
    switch (app.drag) {
        .pan, .orbit => c.gtk_widget_queue_draw(app.area),
        .move, .branch, .object, .resize, .group_key, .position_key, .bend_key => if (app.before) |*before| commit(before),
        else => {},
    }
    app.drag = .none;
}
fn cancelDrag() void {
    if (app.drag == .orbit or app.drag == .pan) app.camera = app.start_camera;
    if (app.before) |before| {
        app.doc.replace(before);
        switch (app.drag) {
            .group_key, .position_key, .bend_key => refreshAnimationEdit(),
            else => rebuild() catch |err| report(err),
        }
    }
    app.drag = .none;
    app.before = null;
    c.gtk_widget_queue_draw(app.area);
    status("Edit cancelled");
}
fn poseEditing() bool {
    const panel = app.panel orelse return false;
    return !panel.rest_edit and (panel.playhead > 1 or app.doc.anim.data.surface_end > 0 or app.doc.anim.data.track_count != 0 or app.doc.anim.data.scene.active());
}

fn beginPositionKey(id: u32) void {
    const frame = app.panel.?.playhead;
    anim_ui.setPlayheadFrame(frame);
    const anchor = app.doc.motionAnchor(id) orelse return;
    const data = &app.doc.anim.data;
    const start_offset = if (data.positionTrackIndex(anchor)) |i|
        data.tracks[i].samplePosition(&app.doc.anim.data, @floatFromInt(frame)) catch return
    else
        .{ 0, 0, 0 };
    app.selected = id;
    app.motion_anchor = anchor;
    app.start_position = start_offset;
    app.drag = .position_key;
    if (!beginSnapshot()) return;
    app.drag_moved = false;
    refresh();
    status("Drag to key this object's position");
}

fn beginBendKey(id: u32, edge: ?usize) !bool {
    const frame = app.panel.?.playhead;
    anim_ui.setPlayheadFrame(frame);
    var derived = try core.rig.derive(app.a, &app.doc);
    defer derived.deinit();
    const index = for (derived.bones, 0..) |bone, i| {
        if (bone.edge == null) continue;
        if (if (edge) |branch| bone.edge == branch else bone.to == id) break i;
    } else return false;
    const bone = derived.bones[index];
    const geometry = core.geometry.math;
    const track = app.doc.anim.data.bendTrackConst(.{ bone.from, bone.to });
    const bend = if (track) |t| try t.sampleBend(&app.doc.anim.data, @floatFromInt(frame)) else .{ 0, 0, 0 };
    const world = if (app.player.posed) |*pose| pose.bone_world[index] else derived.rest_world[index];
    app.bend_inverse = try geometry.inverse(geometry.mul(world, try geometry.inverse(try core.playback.eulerDelta(.{ bend[0], bend[1], bend[2] }))));
    const offset = core.surface.sub(bone.to_pos, bone.from_pos);
    app.bend_tip = try geometry.point(world, .{ @sqrt(core.surface.dot(offset, offset)), 0, 0 });
    app.bend_twist = bend[0];
    app.selected = bone.to;
    app.branch = bone.edge;
    app.drag_branch = bone.edge.?;
    app.drag = .bend_key;
    if (!beginSnapshot()) return false;
    app.drag_moved = false;
    refresh();
    status("Drag to key this branch's pose");
    return true;
}

fn groupDrag(id: u32) bool {
    const panel = &app.panel.?;
    const scene = &app.doc.anim.data.scene;
    var at = scene.links[app.doc.index(id).?].parent;
    if (scene.flag(at, "locked")) {
        status("Group locked");
        return true;
    }
    if (scene.flag(at, "hidden")) return true;
    if (!panel.rest_edit) while (at) |parent| {
        const group = scene.get(parent).?;
        if (panel.selection.active == parent) {
            anim_ui.setPlayheadFrame(panel.playhead);
            app.drag = .group_key;
            if (!beginSnapshot()) return true;
            app.motion_anchor = parent;
            app.drag_moved = false;
            return true;
        }
        at = group.link.parent;
    };
    panel.selection.clear();
    return false;
}
fn beginObjectDrag(id: u32) void {
    if (poseEditing()) return beginPositionKey(id);
    app.selected = id;
    app.drag = .object;
    app.drag_moved = false;
    if (!beginSnapshot()) return;
    showTab(.point);
    refresh();
    status("Drag to move the whole object · Esc cancels");
}
fn press(_: ?*c.GtkWidget, event: ?*c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    const e = event.?;
    if (app.drag != .none) return 1;
    app.start_x = e.x;
    app.start_y = e.y;
    app.start_camera = app.camera;
    _ = c.gtk_widget_grab_focus(app.area);
    if (e.button == 3 or e.button == 2) {
        app.drag = .pan;
        return 1;
    }
    if (e.button != 1) return 0;
    const w: f32 = @floatFromInt(c.gtk_widget_get_allocated_width(app.area));
    const h: f32 = @floatFromInt(c.gtk_widget_get_allocated_height(app.area));
    if (viewport.snapCompass(app.camera, w, h, e.x, e.y)) |camera| {
        app.camera = camera;
        c.gtk_widget_queue_draw(app.area);
        return 1;
    }
    const whole_object = e.state & c.GDK_SHIFT_MASK != 0;
    if (app.guides and !whole_object and !poseEditing()) if (app.selected) |id| {
        const point = app.doc.points[app.doc.index(id).?];
        if (viewport.pickResizeHandle(point, app.camera, w, h, e.x, e.y)) |handle| {
            app.drag = .resize;
            if (!beginSnapshot()) return 1;
            app.start_dimensions = point.size();
            app.resize_axis = handle.axis;
            app.resize_sign = handle.sign;
            return 1;
        }
    };
    var nearest: f64 = 16 * 16;
    var front = -std.math.inf(f32);
    var hit: ?u32 = null;
    if (app.guides) for (app.doc.pointSlice(), 0..) |p, i| {
        if (app.doc.hidden(p.id)) continue;
        const position = if (app.player.posed) |*pose| pose.controls[i] else p.position;
        const q = app.camera.project(position, w, h);
        const distance = (q[0] - e.x) * (q[0] - e.x) + (q[1] - e.y) * (q[1] - e.y);
        if (distance < nearest or (hit != null and distance == nearest and (q[2] > front or (q[2] == front and app.selected == p.id)))) {
            nearest = distance;
            front = q[2];
            hit = p.id;
        }
    };
    if (hit) |id| {
        if (groupDrag(id)) return 1;
        if (poseEditing() and !whole_object) {
            if (!(beginBendKey(id, null) catch |err| {
                report(err);
                return 1;
            })) beginPositionKey(id);
            return 1;
        }
        if (whole_object) {
            beginObjectDrag(id);
            return 1;
        }
        app.selected = id;
        showTab(.point);
        refresh();
        app.drag = .move;
        if (!beginSnapshot()) return 1;
        app.start_position = app.doc.points[app.doc.index(id).?].position;
        status("Drag point to reshape · Shift-drag to move the whole object");
    } else if (if (app.guides) viewport.pickBranch(displayedDocument(), app.camera, @floatCast(e.x), @floatCast(e.y), w, h) else null) |branch_hit| {
        const branch = app.doc.edges[branch_hit.index];
        if (groupDrag(branch.a)) return 1;
        if (whole_object) {
            beginObjectDrag(if (branch_hit.along <= 0.5) branch.a else branch.b);
            return 1;
        }
        if (poseEditing()) {
            if (!(beginBendKey(branch.b, branch_hit.index) catch |err| {
                report(err);
                return 1;
            })) status("Drag a joint to pose a branch in the object rig");
            return 1;
        }
        // Keep a selected endpoint when possible; otherwise choose the nearer one.
        if (app.selected != branch.a and app.selected != branch.b) app.selected = if (branch_hit.along <= 0.5) branch.a else branch.b;
        app.branch = branch_hit.index;
        showTab(.branch);
        refresh();
        app.drag = .branch;
        if (!beginSnapshot()) return 1;
        app.drag_branch = branch_hit.index;
        app.drag_moved = false;
        status("Drag branch to move both endpoints · Esc cancels");
    } else if (viewport.pickSurface(&displayedDocument(), displayedMesh(), app.camera, @floatCast(e.x), @floatCast(e.y), w, h)) |surface| {
        if (app.mesh.revision == app.revision) {
            if (viewport.surfacePoint(displayedDocument(), app.mesh, surface)) |id| {
                if (!groupDrag(id)) beginObjectDrag(id);
            }
        } else status("Preview updating · Shift-drag a point to move its object");
    } else {
        app.drag = .orbit;
    }
    return 1;
}
fn motion(_: ?*c.GtkWidget, event: ?*c.GdkEventMotion, _: ?*anyopaque) callconv(.c) c.gboolean {
    const e = event.?;
    const dx: f32 = @floatCast(e.x - app.start_x);
    const dy: f32 = @floatCast(e.y - app.start_y);
    if (app.drag == .orbit) {
        app.camera.yaw = app.start_camera.yaw + dx * 0.008;
        app.camera.pitch = std.math.clamp(app.start_camera.pitch + dy * 0.008, -std.math.pi / 2.0, std.math.pi / 2.0);
        c.gtk_widget_queue_draw(app.area);
        return 1;
    }
    if (app.drag == .pan) {
        const camera = app.start_camera;
        const f = camera.factor(@floatFromInt(c.gtk_widget_get_allocated_width(app.area)), @floatFromInt(c.gtk_widget_get_allocated_height(app.area)));
        app.camera.target = core.surface.add(camera.target, core.surface.add(core.surface.scale(camera.right(), -dx / f), core.surface.scale(camera.up(), dy / f)));
        c.gtk_widget_queue_draw(app.area);
        return 1;
    }
    if (app.drag == .resize) {
        const id = app.selected orelse return 1;
        const camera = app.start_camera;
        const w: f32 = @floatFromInt(c.gtk_widget_get_allocated_width(app.area));
        const h: f32 = @floatFromInt(c.gtk_widget_get_allocated_height(app.area));
        var axis: [3]f32 = .{ 0, 0, 0 };
        axis[app.resize_axis] = 1;
        const factor = camera.factor(w, h);
        const sx = core.surface.dot(axis, camera.right()) * factor;
        const sy = -core.surface.dot(axis, camera.up()) * factor;
        const denominator = sx * sx + sy * sy;
        if (denominator <= std.math.floatEps(f32)) return 1;
        var size = app.start_dimensions;
        size[app.resize_axis] = std.math.clamp(size[app.resize_axis] + 2 * app.resize_sign * (dx * sx + dy * sy) / denominator, 0.04, 6);
        app.doc.dimensions(id, size) catch return 1;
        rebuild() catch |err| report(err);
        return 1;
    }
    if (app.drag == .group_key or app.drag == .position_key or app.drag == .bend_key) {
        if (!app.drag_moved and dx * dx + dy * dy <= 9) return 1;
        const camera = app.start_camera;
        const f = camera.factor(@floatFromInt(c.gtk_widget_get_allocated_width(app.area)), @floatFromInt(c.gtk_widget_get_allocated_height(app.area)));
        const delta = core.surface.add(core.surface.scale(camera.right(), dx / f), core.surface.scale(camera.up(), -dy / f));
        const base = if (app.before) |*b| b else return 1;
        var candidate = base.clone() catch return 1;
        defer candidate.deinit();
        const frame = app.panel.?.playhead;
        const data = &candidate.anim.data;
        if (app.drag == .group_key) {
            const g = data.scene.get(app.motion_anchor) orelse return 1;
            var value = data.scene.sample(g.id, @floatFromInt(frame));
            value.position = core.surface.add(value.position, data.scene.localDelta(g.link, frame, delta) catch return 1);
            data.scene.set(.{ .group = g.id, .frame = frame, .value = value }) catch |err| {
                report(err);
                return 1;
            };
            data.fixup();
        } else if (app.drag == .position_key) {
            const relative = data.scene.localDelta(data.scene.links[candidate.index(app.motion_anchor).?], frame, delta) catch return 1;
            data.setPositionKey(app.motion_anchor, frame, core.surface.add(app.start_position, relative)) catch |err| {
                report(err);
                return 1;
            };
        } else {
            const local = core.geometry.math.point(app.bend_inverse, core.surface.add(app.bend_tip, delta)) catch return 1;
            const length = @sqrt(core.surface.dot(local, local));
            if (length <= 1e-6) return 1;
            const edge = candidate.edges[app.drag_branch];
            const endpoints = [2]u32{ edge.a, edge.b };
            if (frame > 1 and data.bendTrackIndex(endpoints) == null) {
                _ = data.setBendKey(endpoints, 1, .{ 0, 0, 0 }) catch |err| {
                    report(err);
                    return 1;
                };
            }
            const bend = [3]f32{
                app.bend_twist,
                -std.math.asin(std.math.clamp(local[2] / length, -1, 1)),
                std.math.atan2(local[1], local[0]),
            };
            _ = data.setBendKey(endpoints, frame, bend) catch |err| {
                report(err);
                return 1;
            };
        }
        app.drag_moved = true;
        std.mem.swap(D, &app.doc, &candidate);
        refreshAnimationEdit();
        return 1;
    }
    if (app.drag == .branch or app.drag == .object) {
        if (!app.drag_moved and dx * dx + dy * dy <= 9) return 1;
        const before = app.before orelse return 1;
        const camera = app.start_camera;
        const f = camera.factor(@floatFromInt(c.gtk_widget_get_allocated_width(app.area)), @floatFromInt(c.gtk_widget_get_allocated_height(app.area)));
        const delta = core.surface.add(core.surface.scale(camera.right(), dx / f), core.surface.scale(camera.up(), -dy / f));
        var candidate = before.clone() catch return 1;
        defer candidate.deinit();
        if (app.drag == .object) {
            candidate.translateObject(app.selected.?, delta) catch |err| {
                report(err);
                return 1;
            };
        } else candidate.translateBranch(app.drag_branch, delta) catch return 1;
        app.drag_moved = true;
        if (!candidate.eql(&app.doc)) {
            if (app.drag == .object and app.mesh.mode == .ordinary and app.mesh.revision == app.revision) {
                moveRegularPreview(&candidate);
                return 1;
            }
            std.mem.swap(D, &app.doc, &candidate);
            rebuild() catch |err| report(err);
        }
        return 1;
    }
    if (app.drag != .move) return 0;
    const id = app.selected orelse return 0;
    const f = app.camera.factor(@floatFromInt(c.gtk_widget_get_allocated_width(app.area)), @floatFromInt(c.gtk_widget_get_allocated_height(app.area)));
    const p = core.surface.add(app.start_position, core.surface.add(core.surface.scale(app.camera.right(), dx / f), core.surface.scale(app.camera.up(), -dy / f)));
    app.doc.move(id, p) catch return 1;
    rebuild() catch |err| report(err);
    return 1;
}
// A rigid translation preserves Regular tessellation and normals. Move the
// affected vertex runs immediately so the surface follows every pointer event.
fn moveRegularPreview(candidate: *D) void {
    for (app.mesh.sources, 0..) |source, i| {
        const index = app.doc.index(source.point).?;
        const delta = core.surface.sub(candidate.points[index].position, app.doc.points[index].position);
        if (std.meta.eql(delta, [3]f32{ 0, 0, 0 })) continue;
        const end = if (i + 1 < app.mesh.sources.len) app.mesh.sources[i + 1].first_vertex else app.mesh.positions.len;
        for (app.mesh.positions[source.first_vertex..end]) |*p| p.* = core.surface.add(p.*, delta);
    }
    std.mem.swap(D, &app.doc, candidate);
    invalidateJobs();
    app.mesh.revision = app.revision;
    refresh();
}
fn release(_: ?*c.GtkWidget, _: ?*c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    finishDrag();
    return 1;
}
fn scroll(_: ?*c.GtkWidget, event: ?*c.GdkEventScroll, _: ?*anyopaque) callconv(.c) c.gboolean {
    const e = event.?;
    if (app.zoom_source != 0) _ = c.g_source_remove(app.zoom_source);
    app.zoom_source = c.g_timeout_add(120, &finishZoom, null);
    app.camera.zoom = std.math.clamp(app.camera.zoom * (if (e.direction == c.GDK_SCROLL_UP or e.delta_y < 0) @as(f32, 0.9) else @as(f32, 1.1)), 0.3, 100);
    c.gtk_widget_queue_draw(app.area);
    return 1;
}
fn finishZoom(_: ?*anyopaque) callconv(.c) c.gboolean {
    app.zoom_source = 0;
    c.gtk_widget_queue_draw(app.area);
    return 0;
}
fn extend(branch: bool) void {
    finishDrag();
    const id = app.selected orelse {
        status("Select a point first");
        return;
    };
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    const p = app.doc.points[app.doc.index(id).?];
    app.selected = app.doc.extend(id, if (branch) .{ if (p.position[0] < 0) -0.45 else 0.45, 0.18, 0 } else .{ 0, 0.45, 0 }) catch |err| {
        report(err);
        return;
    };
    showTab(.point);
    commit(&before);
}
fn addSessionPoint(position: core.surface.V) !u32 {
    return app.doc.addSized(position, @splat(0.4), app.point_color);
}

fn startupPointColor(io: std.Io) core.color.RGB {
    var sample: u16 = undefined;
    io.random(std.mem.asBytes(&sample));
    const hue = @as(f32, @floatFromInt(sample)) * (6.0 / 65536.0);
    const sector: u8 = @intFromFloat(@floor(hue));
    const blend = hue - @as(f32, @floatFromInt(sector));
    const low = 0.32;
    const high = 0.94;
    const rising = low + (high - low) * blend;
    const falling = high - (high - low) * blend;
    return switch (sector) {
        0 => .{ high, rising, low },
        1 => .{ falling, high, low },
        2 => .{ low, high, rising },
        3 => .{ low, falling, high },
        4 => .{ rising, low, high },
        else => .{ high, low, falling },
    };
}

// Search outward in square rings, within the document's coordinate range.
fn freePointPosition() ?core.surface.V {
    var radius: i32 = 0;
    while (@as(f32, @floatFromInt(radius)) * 0.6 <= 100) : (radius += 1) {
        var x = -radius;
        while (x <= radius) : (x += 1) {
            var z = -radius;
            while (z <= radius) : (z += if (@abs(x) == radius) @as(i32, 1) else 2 * radius) {
                const position: core.surface.V = .{ @as(f32, @floatFromInt(x)) * 0.6, 0, @as(f32, @floatFromInt(z)) * 0.6 };
                for (app.doc.pointSlice()) |point| {
                    const offset = core.surface.sub(point.position, position);
                    const separation = point.radius + 0.22;
                    if (core.surface.dot(offset, offset) < separation * separation) break;
                } else return position;
            }
        }
    }
    return null;
}

pub fn addClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    const position = freePointPosition() orelse return status("No free position on the ground plane");
    app.selected = addSessionPoint(position) catch |err| {
        report(err);
        return;
    };
    showTab(.point);
    commit(&before);
}
fn extendClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    extend(false);
}
fn splitClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    const i = app.branch orelse return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.selected = app.doc.splitBranch(i) catch |err| {
        report(err);
        return;
    };
    showTab(.point);
    commit(&before);
}
fn branchClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    extend(true);
}
fn deleteClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    const id = app.selected orelse return;
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    app.doc.delete(id) catch |err| {
        report(err);
        return;
    };
    app.selected = null;
    commit(&before);
}
fn undoClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    cancelActive();
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    if (app.history.undo(&app.doc)) refreshHistoryEdit(&before);
}
fn redoClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    cancelActive();
    var before = app.doc.clone() catch |err| return report(err);
    defer before.deinit();
    if (app.history.redo(&app.doc)) refreshHistoryEdit(&before);
}
fn refreshHistoryEdit(before: *const D) void {
    defer recovery.checkpoint();
    if (!app.doc.controlEql(before)) {
        rebuild() catch |err| report(err);
        return;
    }
    refreshAnimationEdit();
}
fn cancelActive() void {
    anim_ui.cancelRename();
    if (app.drag != .none) cancelDrag();
    anim_ui.cancelDrag();
}
fn resetCamera(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    app.camera = .{};
    app.camera.fit(&app.doc, @floatFromInt(@max(1, c.gtk_widget_get_allocated_width(app.area))), @floatFromInt(@max(1, c.gtk_widget_get_allocated_height(app.area))));
    refresh();
}
fn guidesChanged(widget: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    setGuides(c.gtk_check_menu_item_get_active(widget) != 0);
}
fn setGuides(active: bool) void {
    app.guides = active;
    refresh();
}
fn choose(save: bool, glb: bool) ?[]u8 {
    return chooseFile(save, glb, false);
}
fn chooseFile(save: bool, glb: bool, importing: bool) ?[]u8 {
    const dialog = c.gtk_file_chooser_native_new(if (glb) "Export GLB" else if (save) "Save Stick Man project" else if (importing) "Import Stick Man project" else "Open Stick Man project", @ptrCast(app.window), if (save) c.GTK_FILE_CHOOSER_ACTION_SAVE else c.GTK_FILE_CHOOSER_ACTION_OPEN, if (save) "Save" else if (importing) "Import" else "Open", "Cancel");
    defer c.g_object_unref(dialog);
    const chooser: ?*c.GtkFileChooser = @ptrCast(dialog);
    const filter = c.gtk_file_filter_new();
    c.gtk_file_filter_set_name(filter, if (glb) "GLB mesh (*.glb)" else "Stick Man project (*.stick, *.stick.json)");
    c.gtk_file_filter_add_pattern(filter, if (glb) "*.glb" else "*.stick.json");
    if (!glb) c.gtk_file_filter_add_pattern(filter, "*.stick");
    c.gtk_file_chooser_add_filter(chooser, filter);
    if (save) {
        c.gtk_file_chooser_set_do_overwrite_confirmation(chooser, 1);
        c.gtk_file_chooser_set_current_name(chooser, if (glb) "figure.glb" else "figure.stick");
    }
    app.file_dialog = true;
    defer app.file_dialog = false;
    if (c.gtk_native_dialog_run(@ptrCast(dialog)) != c.GTK_RESPONSE_ACCEPT) return null;
    const filename = c.gtk_file_chooser_get_filename(chooser) orelse return null;
    defer c.g_free(filename);
    const path = std.mem.span(filename);
    // Keep the chosen filename literal so overwrite confirmation covers it.
    return app.a.dupe(u8, path) catch null;
}
fn fileDigest(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn saveAt(path: []const u8) !void {
    try writeProject(path, .desktop);
}

fn writeProject(path: []const u8, mode: enum { desktop, live_save, live_create }) !void {
    const bytes = try app.doc.encode(app.a);
    errdefer app.a.free(bytes);
    // Keep the dirty-state baseline in canonical JSON, and detect external
    // writes against the actual bytes published to disk.
    const compressed = if (core.document.format.compressedPath(path)) try core.document.format.pack(app.a, bytes) else null;
    defer if (compressed) |buf| app.a.free(buf);
    const on_disk = compressed orelse bytes;
    const owned_path = try app.a.dupe(u8, path);
    errdefer app.a.free(owned_path);
    const dir = std.Io.Dir.cwd();
    if (mode == .live_create) {
        // Allocate the server path before publishing. The socket servicing
        // this request must survive even if the destination already exists.
        const canonical = try app.a.dupeZ(u8, path);
        errdefer app.a.free(canonical);
        var file = try dir.createFileAtomic(app.io, path, .{});
        defer file.deinit(app.io);
        try file.file.writeStreamingAll(app.io, on_disk);
        try file.link(app.io);
        app.live_server.?.takePath(canonical);
    } else {
        if (mode == .live_save) {
            const previous = try dir.readFileAlloc(app.io, path, app.a, .limited(core.document.file_limit));
            defer app.a.free(previous);
            if (app.disk_digest == null or !std.meta.eql(fileDigest(previous), app.disk_digest.?)) return error.ProjectChangedOnDisk;
        }
        try atomicWrite(app.a, app.io, path, on_disk);
        if (mode == .desktop) {
            if (app.live_server) |*server| server.setPath(owned_path) catch closeLive();
        }
    }
    if (app.live_server) |*server| server.generation += 1;
    if (app.path) |old| app.a.free(old);
    if (app.saved) |old| app.a.free(old);
    app.path = owned_path;
    app.saved = bytes;
    recovery.clear();
    app.disk_digest = fileDigest(on_disk);
    refresh();
    status("Project saved");
}
/// False means the user dismissed the filename dialog.
fn saveProject(save_as: bool) !bool {
    if (!save_as) {
        if (app.path) |path| {
            try saveAt(path);
            return true;
        }
    }
    const path = choose(true, false) orelse return false;
    defer app.a.free(path);
    try saveAt(path);
    return true;
}
fn saveClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    _ = saveProject(false) catch |err| report(err);
}
fn saveAsClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    _ = saveProject(true) catch |err| report(err);
}
fn confirmDiscard() bool {
    if (equalSaved()) return true;
    const dialog = c.gtk_message_dialog_new(@ptrCast(app.window), c.GTK_DIALOG_MODAL, c.GTK_MESSAGE_QUESTION, c.GTK_BUTTONS_NONE, "%s", @as([*:0]const u8, "Discard unsaved changes?"));
    _ = c.gtk_dialog_add_button(@ptrCast(dialog), "Keep editing", c.GTK_RESPONSE_CANCEL);
    _ = c.gtk_dialog_add_button(@ptrCast(dialog), "Discard", c.GTK_RESPONSE_ACCEPT);
    app.file_dialog = true;
    defer app.file_dialog = false;
    const response = c.gtk_dialog_run(@ptrCast(dialog));
    c.gtk_widget_destroy(dialog);
    return response == c.GTK_RESPONSE_ACCEPT;
}
fn loadAt(path: []const u8) !void {
    try replaceProject(path, null);
}

fn replaceProject(path: ?[]const u8, session: ?*live.Server) !void {
    const bytes = if (path) |p| try std.Io.Dir.cwd().readFileAlloc(app.io, p, app.a, .limited(core.document.file_limit)) else null;
    defer if (bytes) |data| app.a.free(data);
    const doc = if (bytes) |data| try D.decode(app.a, data) else D{};
    errdefer doc.deinit();
    const queued = if (doc.point_count > 0) try doc.clone() else D{};
    errdefer queued.deinit();
    const saved = try doc.encode(app.a);
    errdefer app.a.free(saved);
    const filename = if (path) |p| try app.a.dupe(u8, p) else null;
    errdefer if (filename) |p| app.a.free(p);
    var mesh = try core.generation.generate(app.a, .{ .document = .{} });
    errdefer mesh.deinit(app.a);
    if (session) |server| {
        try server.setPath(path);
        server.receipt_count = 0;
        server.next_receipt = 0;
        // Even identical documents start a new history and invalidate old edits.
        server.generation += 1;
    } else closeLive();
    stopPlayback();
    app.player.invalidateControl();
    app.player.seconds = 0;
    anim_ui.resetDocument();
    invalidateJobs();
    app.mesh.deinit(app.a);
    app.mesh = mesh;
    if (doc.point_count == 0) app.mesh.revision = app.revision;
    app.doc.replace(doc);
    app.history.deinit();
    app.history = core.document.History.init(app.a);
    if (app.saved) |old| app.a.free(old);
    if (app.path) |old| app.a.free(old);
    app.saved = saved;
    recovery.clear();
    app.path = filename;
    app.disk_digest = if (bytes) |data| fileDigest(data) else null;
    app.branch = null;
    showTab(.point);
    app.selected = if (doc.point_count > 0) doc.points[0].id else null;
    if (path == null) app.camera = .{};
    refresh();
    if (doc.point_count > 0) {
        app.queued = .{ .document = queued, .revision = app.revision };
        if (app.job == null) launchQueued() catch |err| {
            report(err);
            return;
        };
        status("Project opened — generating surface…");
    } else if (path == null) {
        status("Blank canvas — Create an isolated point to begin");
    } else status("Project opened");
}
fn openClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    if (!confirmDiscard()) return;
    const path = choose(false, false) orelse return;
    defer app.a.free(path);
    loadAt(path) catch |err| report(err);
}
fn importClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    stopPlayback();
    const path = chooseFile(false, false, true) orelse return;
    defer app.a.free(path);
    const source = edits.readSource(app.a, app.io, path) catch |err| return report(err);
    defer source.deinit();
    const mode = importMode(&source) orelse return;
    importDocument(&source, edits.projectName(path), mode) catch |err| report(err);
}

fn importMode(source: *const D) ?core.compose.Mode {
    const mesh: c_int = 1;
    const timeline: c_int = 2;
    const data = &source.anim.data;
    if (data.track_count == 0 and data.scene.key_count == 0 and source.anim.shape_count == 0 and data.surface_end == 0) return .mesh_only;
    const dialog = c.gtk_message_dialog_new(@ptrCast(app.window), c.GTK_DIALOG_MODAL, c.GTK_MESSAGE_QUESTION, c.GTK_BUTTONS_NONE, "%s", @as([*:0]const u8, "Import mesh only, or mesh and timeline?"));
    defer c.gtk_widget_destroy(dialog);
    c.gtk_message_dialog_format_secondary_text(@ptrCast(dialog), "%s", @as([*:0]const u8, "Both options add an editable group. Mesh only uses the rest pose. Mesh and timeline keeps the original keyframes at your project's frame rate."));
    _ = c.gtk_dialog_add_button(@ptrCast(dialog), "Cancel", c.GTK_RESPONSE_CANCEL);
    _ = c.gtk_dialog_add_button(@ptrCast(dialog), "Mesh only", mesh);
    _ = c.gtk_dialog_add_button(@ptrCast(dialog), "Mesh and timeline", timeline);
    app.file_dialog = true;
    defer app.file_dialog = false;
    return switch (c.gtk_dialog_run(@ptrCast(dialog))) {
        mesh => .mesh_only,
        timeline => .mesh_and_timeline,
        else => null,
    };
}

fn importDocument(source: *const D, name: []const u8, mode: core.compose.Mode) !void {
    const id = app.doc.anim.data.scene.next_id;
    var candidate = try app.doc.clone();
    defer candidate.deinit();
    try core.compose.importProject(&candidate, source, name, mode, @splat(0));
    anim_ui.exitRestEdit();
    std.mem.swap(D, &candidate, &app.doc);
    if (commitChecked(&candidate)) try anim_ui.selectObject(.{ .group = id });
}

fn newClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    if (!confirmDiscard()) return;
    replaceProject(null, null) catch |err| report(err);
}
fn exportClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    finishDrag();
    const path = choose(true, true) orelse return;
    defer app.a.free(path);
    const bytes = core.exportGlb(app.a, app.doc) catch |err| {
        report(err);
        return;
    };
    defer app.a.free(bytes);
    atomicWrite(app.a, app.io, path, bytes) catch |err| {
        report(err);
        return;
    };
    status("GLB exported");
}
fn confirmClose() bool {
    if (equalSaved()) return true;
    const close_without_saving = 1;
    const dialog = c.gtk_message_dialog_new(@ptrCast(app.window), c.GTK_DIALOG_MODAL, c.GTK_MESSAGE_QUESTION, c.GTK_BUTTONS_NONE, "%s", @as([*:0]const u8, "Save changes before closing?"));
    _ = c.gtk_dialog_add_button(@ptrCast(dialog), "Save project", c.GTK_RESPONSE_ACCEPT);
    const keep_editing = c.gtk_dialog_add_button(@ptrCast(dialog), "Keep editing", c.GTK_RESPONSE_CANCEL);
    const discard = c.gtk_dialog_add_button(@ptrCast(dialog), "Close App", close_without_saving);
    style(discard, "destructive-action");
    c.gtk_dialog_set_default_response(@ptrCast(dialog), c.GTK_RESPONSE_CANCEL);
    _ = c.gtk_widget_grab_focus(keep_editing);
    app.file_dialog = true;
    const response = c.gtk_dialog_run(@ptrCast(dialog));
    c.gtk_widget_destroy(dialog);
    app.file_dialog = false;
    return switch (response) {
        close_without_saving => true,
        c.GTK_RESPONSE_ACCEPT => saveProject(false) catch |err| {
            report(err);
            return false;
        },
        else => false,
    };
}
fn close(_: ?*c.GtkWidget, _: ?*c.GdkEvent, _: ?*anyopaque) callconv(.c) c.gboolean {
    if (app.file_dialog) return 1;
    finishDrag();
    return @intFromBool(!confirmClose());
}
fn destroy(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    c.gtk_main_quit();
}
fn key(_: ?*c.GtkWidget, event: ?*c.GdkEventKey, _: ?*anyopaque) callconv(.c) c.gboolean {
    const e = event.?;
    const menu_modifier = c.GDK_CONTROL_MASK | (if (is_macos) c.GDK_META_MASK else 0);
    if (e.keyval == c.GDK_KEY_Escape) {
        if (app.drag == .none) return 0;
        if (app.drag == .slider) app.slider_cancelled = true;
        cancelDrag();
        return 1;
    }
    if (e.state & menu_modifier != 0) return 0; // GTK dispatches the menu shortcuts.
    const focus = c.gtk_window_get_focus(@ptrCast(app.window));
    if (e.keyval == ' ' and (focus == app.area or focus == app.panel.?.strip)) {
        togglePlayClicked(null, null);
        return 1;
    }
    if (focus != app.area) return 0;
    switch (e.keyval) {
        c.GDK_KEY_e => extend(false),
        c.GDK_KEY_b => extend(true),
        c.GDK_KEY_Delete, c.GDK_KEY_BackSpace => deleteClicked(null, null),
        c.GDK_KEY_f => resetCamera(null, null),
        else => return 0,
    }
    return 1;
}
pub fn pack(box: ?*c.GtkWidget, widget: ?*c.GtkWidget, expand: bool) void {
    c.gtk_box_pack_start(@ptrCast(box), widget, @intFromBool(expand), @intFromBool(expand), 0);
}
pub fn button(box: ?*c.GtkWidget, text: [*:0]const u8, callback: anytype) ?*c.GtkWidget {
    const w = c.gtk_button_new_with_label(text);
    signal(w, "clicked", callback);
    pack(box, w, false);
    return w;
}
fn style(widget: ?*c.GtkWidget, class: [*:0]const u8) void {
    c.gtk_style_context_add_class(c.gtk_widget_get_style_context(widget), class);
}
fn submenu(shell: ?*c.GtkWidget, title: [*:0]const u8) ?*c.GtkWidget {
    const item = c.gtk_menu_item_new_with_mnemonic(title);
    const menu = c.gtk_menu_new();
    c.gtk_menu_item_set_submenu(item, menu);
    c.gtk_menu_shell_append(shell, item);
    return menu;
}
fn menuAction(menu: ?*c.GtkWidget, title: [*:0]const u8, callback: anytype) ?*c.GtkWidget {
    const item = c.gtk_menu_item_new_with_mnemonic(title);
    signal(item, "activate", callback);
    c.gtk_menu_shell_append(menu, item);
    return item;
}
fn shortcut(item: ?*c.GtkWidget, group: ?*anyopaque, char: u8, shift: bool) void {
    const mods: c_uint = c.GDK_CONTROL_MASK | @as(c_uint, if (shift) c.GDK_SHIFT_MASK else 0);
    c.gtk_widget_add_accelerator(item, "activate", group, char, mods, c.GTK_ACCEL_VISIBLE);
}
fn checkMenu(menu: ?*c.GtkWidget, title: [*:0]const u8, active: bool, callback: anytype) ?*c.GtkWidget {
    const item = c.gtk_check_menu_item_new_with_mnemonic(title);
    c.gtk_check_menu_item_set_active(item, @intFromBool(active));
    signal(item, "toggled", callback);
    c.gtk_menu_shell_append(menu, item);
    return item;
}
fn nightPreferencePath() ![]u8 {
    // Integration checks use an isolated preferences directory.
    const base = app.smoke_dir orelse std.mem.span(c.g_get_user_config_dir());
    return std.fs.path.join(app.a, &.{ base, "stick-man", "night-mode" });
}
fn nightPreference() bool {
    const path = nightPreferencePath() catch return true;
    defer app.a.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(app.io, path, app.a, .limited(16)) catch return true;
    defer app.a.free(bytes);
    return !std.mem.eql(u8, bytes, "off\n");
}
fn applyNightMode(active: bool) void {
    app.night = active;
    if (app.panel) |panel| c.gtk_widget_queue_draw(panel.strip);
    if (active) style(app.window, "night") else c.gtk_style_context_remove_class(c.gtk_widget_get_style_context(app.window), "night");
    // Some desktop themes silently ignore the variant preference. Adwaita ships both variants with GTK.
    c.g_object_set(c.gtk_settings_get_default(), "gtk-theme-name", @as([*:0]const u8, "Adwaita"), @as([*:0]const u8, "gtk-application-prefer-dark-theme"), @as(c_int, @intFromBool(active)), @as(?*anyopaque, null));
}
fn nightChanged(widget: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    setNightMode(c.gtk_check_menu_item_get_active(widget) != 0);
}
fn setNightMode(active: bool) void {
    applyNightMode(active);
    const path = nightPreferencePath() catch |err| return report(err);
    defer app.a.free(path);
    std.Io.Dir.cwd().createDirPath(app.io, std.fs.path.dirname(path).?) catch |err| return report(err);
    atomicWrite(app.a, app.io, path, if (active) "on\n" else "off\n") catch |err| report(err);
}
fn macAction(menu: ?*c.GMenu, title: [*:0]const u8, comptime name: [:0]const u8, comptime callback: anytype, accels: [*:null]const ?[*:0]const u8) ?*c.GSimpleAction {
    const action = c.g_simple_action_new(name, null);
    defer c.g_object_unref(action);
    const Handler = struct {
        fn activate(_: ?*c.GSimpleAction, _: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
            callback(null, null);
        }
    };
    signal(action, "activate", &Handler.activate);
    c.g_action_map_add_action(app.application, action);
    if (menu != null) c.g_menu_append(menu, title, "app." ++ name);
    c.gtk_application_set_accels_for_action(app.application, "app." ++ name, accels);
    return action;
}
fn macCheck(menu: ?*c.GMenu, title: [*:0]const u8, comptime name: [:0]const u8, active: bool, comptime callback: fn (bool) void) ?*c.GSimpleAction {
    const action = c.g_simple_action_new_stateful(name, null, c.g_variant_new_boolean(@intFromBool(active)));
    defer c.g_object_unref(action);
    const Handler = struct {
        fn changeState(item: ?*c.GSimpleAction, state: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
            c.g_simple_action_set_state(item, state);
            callback(c.g_variant_get_boolean(state) != 0);
        }
    };
    signal(action, "change-state", &Handler.changeState);
    c.g_action_map_add_action(app.application, action);
    c.g_menu_append(menu, title, "app." ++ name);
    return action;
}
fn macQuit(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    c.gtk_window_close(app.window);
}
const official_website = "https://stickman.kinetic.actor/";
const help_actions = .{
    .{ "About Stickman", "about-stickman", &aboutClicked },
    .{ "Open source disclosure", "open-source-disclosure", &sourceDisclosureClicked },
    .{ "Learn more about Stickman", "learn-stickman", &learnMoreClicked },
};

const source_disclosure =
    \\<b>Stick Man projects</b>
    \\<a href="https://github.com/LynnColeArt/stickman">Stick Man</a> and <a href="https://github.com/LynnColeArt/scoundrill-geometry">Scoundrill Geometry</a> (MIT)
    \\
    \\<b>Desktop editor</b>
    \\<a href="https://github.com/ziglang/zig">Zig standard library</a> (MIT)
    \\<a href="https://gitlab.gnome.org/GNOME/gtk">GTK 3</a>, <a href="https://gitlab.gnome.org/GNOME/glib">GLib</a>, <a href="https://gitlab.gnome.org/GNOME/pango">Pango</a>, <a href="https://gitlab.gnome.org/GNOME/gdk-pixbuf">GdkPixbuf</a>, and <a href="https://gitlab.gnome.org/GNOME/at-spi2-core">ATK</a>
    \\<a href="https://gitlab.freedesktop.org/cairo/cairo">Cairo</a> and <a href="https://github.com/facebook/zstd">Zstandard</a>
    \\
    \\<b>Additional desktop runtime components</b>
    \\<a href="https://gitlab.gnome.org/GNOME/librsvg">librsvg</a> and <a href="https://gitlab.freedesktop.org/xdg/shared-mime-info">Shared MIME-info</a>
    \\
    \\<b>Native MCP server</b>
    \\<a href="https://github.com/muhammad-fiaz/mcp.zig">mcp.zig JSON-RPC codec</a> (MIT)
    \\
    \\The source and distribution packages include license notices for bundled code.
;

fn runHelpDialog(dialog: ?*c.GtkWidget) void {
    const was_in_dialog = app.file_dialog;
    app.file_dialog = true;
    defer app.file_dialog = was_in_dialog;
    defer c.gtk_widget_destroy(dialog);
    _ = c.gtk_dialog_run(@ptrCast(dialog));
}

fn aboutClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const dialog = c.gtk_message_dialog_new(@ptrCast(app.window), c.GTK_DIALOG_MODAL, c.GTK_MESSAGE_INFO, c.GTK_BUTTONS_CLOSE, "%s", @as([*:0]const u8, "About Stickman"));
    c.gtk_window_set_title(@ptrCast(dialog), "About Stickman");
    c.gtk_message_dialog_format_secondary_text(@ptrCast(dialog), "%s", @as([*:0]const u8, "Stick Man is an open-source 3D modeler and animation editor written by Lynn Cole and distributed by Kinetic Actor. Build figures from points and branches, animate them on the timeline, and export animated GLB files for tools like Blender."));
    runHelpDialog(dialog);
}

fn sourceDisclosureClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const dialog = c.gtk_message_dialog_new(@ptrCast(app.window), c.GTK_DIALOG_MODAL, c.GTK_MESSAGE_INFO, c.GTK_BUTTONS_CLOSE, "%s", @as([*:0]const u8, "Open source disclosure"));
    c.gtk_window_set_title(@ptrCast(dialog), "Open source disclosure");
    const scroller = c.gtk_scrolled_window_new(null, null);
    c.gtk_scrolled_window_set_policy(scroller, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_widget_set_size_request(scroller, 435, 330);
    const links = label("");
    c.gtk_label_set_markup(@ptrCast(links), source_disclosure);
    c.gtk_label_set_line_wrap(@ptrCast(links), 1);
    c.gtk_container_add(scroller, links);
    pack(c.gtk_message_dialog_get_message_area(@ptrCast(dialog)), scroller, true);
    c.gtk_widget_show_all(scroller);
    runHelpDialog(dialog);
}

fn learnMoreClicked(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (c.gtk_show_uri_on_window(@ptrCast(app.window), official_website, 0, null) == 0)
        status("Could not open the Stick Man website.");
}

fn createMacMenus(night: bool) void {
    const menus = c.g_menu_new();
    defer c.g_object_unref(menus);
    const file = c.g_menu_new();
    defer c.g_object_unref(file);
    _ = macAction(file, "New", "new", &newClicked, &.{ "<Primary>n", null });
    _ = macAction(file, "Open…", "open", &openClicked, &.{ "<Primary>o", null });
    _ = macAction(file, "Import Stick Man Project…", "import-project", &importClicked, &.{null});
    _ = macAction(file, "Save", "save", &saveClicked, &.{ "<Primary>s", null });
    _ = macAction(file, "Save As…", "save-as", &saveAsClicked, &.{ "<Primary><Shift>s", null });
    const exports = c.g_menu_new();
    defer c.g_object_unref(exports);
    _ = macAction(exports, "Export GLB…", "export", &exportClicked, &.{null});
    app.live_action = macCheck(exports, "Share Live with MCP", "share-live", false, shareLive);
    c.g_menu_append_section(file, null, exports);
    c.g_menu_append_submenu(menus, "File", file);
    const edit = c.g_menu_new();
    defer c.g_object_unref(edit);
    app.undo_action = macAction(edit, "Undo", "undo", &undoClicked, &.{ "<Primary>z", null });
    app.redo_action = macAction(edit, "Redo", "redo", &redoClicked, &.{ "<Primary><Shift>z", "<Primary>y", null });
    _ = macAction(edit, "Duplicate", "duplicate", &anim_ui.duplicateClicked, &.{ "<Primary>d", null });
    _ = macAction(edit, "Group", "group", &anim_ui.groupClicked, &.{ "<Primary>g", null });
    _ = macAction(edit, "Ungroup", "ungroup", &anim_ui.ungroupClicked, &.{ "<Primary><Shift>g", null });
    _ = macAction(edit, "Move into Selected Group", "move-into", &anim_ui.moveInto, &.{null});
    _ = macAction(edit, "Move out of Group", "move-out", &anim_ui.moveOut, &.{null});
    c.g_menu_append_submenu(menus, "Edit", edit);
    const view = c.g_menu_new();
    defer c.g_object_unref(view);
    _ = macCheck(view, "Night mode", "night-mode", night, setNightMode);
    _ = macCheck(view, "Show control structure", "guides", app.guides, setGuides);
    _ = macAction(view, "Frame figure", "frame", &resetCamera, &.{null});
    c.g_menu_append_submenu(menus, "View", view);
    _ = macAction(null, "", "play-animation", &togglePlayClicked, &.{ "<Primary>p", null });
    const help = c.g_menu_new();
    defer c.g_object_unref(help);
    inline for (help_actions) |action| _ = macAction(help, action[0], action[1], action[2], &.{null});
    c.g_menu_append_submenu(menus, "Help", help);
    _ = macAction(null, "", "quit", &macQuit, &.{ "<Primary>q", null });
    c.gtk_application_set_menubar(app.application, menus);
}
fn createWindowMenus(bar: ?*c.GtkWidget, night: bool) void {
    const menus = c.gtk_menu_bar_new();
    pack(bar, menus, false);
    const group = c.gtk_accel_group_new();
    defer c.g_object_unref(group);
    c.gtk_window_add_accel_group(app.window, group);
    const file = submenu(menus, "_File");
    shortcut(menuAction(file, "_New", &newClicked), group, 'n', false);
    shortcut(menuAction(file, "_Open…", &openClicked), group, 'o', false);
    _ = menuAction(file, "_Import Stick Man Project…", &importClicked);
    shortcut(menuAction(file, "_Save", &saveClicked), group, 's', false);
    shortcut(menuAction(file, "Save _as…", &saveAsClicked), group, 's', true);
    c.gtk_menu_shell_append(file, c.gtk_separator_menu_item_new());
    _ = menuAction(file, "_Export GLB…", &exportClicked);
    app.live_menu = checkMenu(file, "Share _Live with MCP", false, &shareLiveClicked);
    const edit = submenu(menus, "_Edit");
    app.undo_item = menuAction(edit, "_Undo", &undoClicked);
    shortcut(app.undo_item, group, 'z', false);
    app.redo_item = menuAction(edit, "_Redo", &redoClicked);
    shortcut(app.redo_item, group, 'z', true);
    c.gtk_widget_add_accelerator(app.redo_item, "activate", group, 'y', c.GDK_CONTROL_MASK, 0);
    c.gtk_menu_shell_append(edit, c.gtk_separator_menu_item_new());
    shortcut(menuAction(edit, "_Duplicate", &anim_ui.duplicateClicked), group, 'd', false);
    shortcut(menuAction(edit, "_Group", &anim_ui.groupClicked), group, 'g', false);
    shortcut(menuAction(edit, "Ungroup", &anim_ui.ungroupClicked), group, 'g', true);
    _ = menuAction(edit, "Move into selected group", &anim_ui.moveInto);
    _ = menuAction(edit, "Move out of group", &anim_ui.moveOut);
    const view = submenu(menus, "_View");
    app.night_mode = checkMenu(view, "Night mode", night, &nightChanged);
    _ = checkMenu(view, "Show control structure", true, &guidesChanged);
    _ = menuAction(view, "_Frame figure", &resetCamera);
    const help = submenu(menus, "_Help");
    inline for (help_actions) |action| _ = menuAction(help, action[0], action[2]);
}
fn createCommands(root: ?*c.GtkWidget, night: bool) void {
    const bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    c.gtk_widget_set_name(bar, "command-bar");
    c.gtk_container_set_border_width(bar, 8);
    pack(root, bar, false);
    const brand = label("Stick Man");
    c.gtk_widget_set_name(brand, "brand");
    c.gtk_widget_set_margin_start(brand, 8);
    c.gtk_widget_set_margin_end(brand, 10);
    pack(bar, brand, false);
    if (is_macos) createMacMenus(night) else createWindowMenus(bar, night);
    pack(bar, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0), true);
    app.copy_x = button(bar, "Mirror Copy X", &mirrorCopyClicked);
    c.gtk_widget_set_tooltip_text(app.copy_x, "Add a reflected copy of the whole model across X = 0 (left/right)");
    app.copy_y = button(bar, "Mirror Copy Y", &mirrorCopyClicked);
    c.gtk_widget_set_tooltip_text(app.copy_y, "Add a reflected copy of the whole model across Y = 0 (up/down)");
    app.symmetry = c.gtk_check_button_new_with_label("Mirror edits X");
    c.gtk_widget_set_tooltip_text(app.symmetry, "Mirror edits across X");
    signal(app.symmetry, "toggled", &symmetryChanged);
    pack(bar, app.symmetry, false);
    app.create_point = button(bar, "Create isolated point", &addClicked);
    style(app.create_point, "suggested-action");
}
pub fn page(name: [*:0]const u8) ?*c.GtkWidget {
    const content = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 9);
    c.gtk_container_set_border_width(content, 18);
    const scroll_panel = c.gtk_scrolled_window_new(null, null);
    c.gtk_scrolled_window_set_policy(scroll_panel, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_container_add(scroll_panel, content);
    _ = c.gtk_notebook_append_page(app.inspector, scroll_panel, c.gtk_label_new(name));
    return content;
}
pub fn heading(box: ?*c.GtkWidget, title: [*:0]const u8) void {
    const w = label(title);
    style(w, "section-label");
    pack(box, w, false);
}
fn propertyGrid(box: ?*c.GtkWidget) ?*c.GtkWidget {
    const grid = c.gtk_grid_new();
    c.gtk_grid_set_row_spacing(grid, 4);
    c.gtk_grid_set_column_spacing(grid, 10);
    pack(box, grid, false);
    return grid;
}
fn propertyRow(grid: ?*c.GtkWidget, row: c_int, property: Property, caption: [*:0]const u8) void {
    const control = slider(property);
    control.init(property, caption, grid, row, &editProperty, &status);
    signal(control.scale, "button-press-event", &sliderPress);
    signal(control.scale, "key-press-event", &key);
    signal(control.scale, "event-after", &sliderAfter);
    signal(control.scale, "grab-broken-event", &sliderGrabBroken);
}
fn check(box: ?*c.GtkWidget, text: [*:0]const u8, callback: anytype) ?*c.GtkWidget {
    const w = c.gtk_check_button_new_with_label(text);
    signal(w, "toggled", callback);
    pack(box, w, false);
    return w;
}
fn pointInspector() void {
    const point = page("Point");
    app.selected_label = label("Select a control point");
    style(app.selected_label, "inspector-selection");
    pack(point, app.selected_label, false);
    heading(point, "Position (m)");
    const position = propertyGrid(point);
    propertyRow(position, 0, .x, "X");
    propertyRow(position, 1, .y, "Y");
    propertyRow(position, 2, .z, "Z");
    heading(point, "Dimensions (m)");
    const dimensions = propertyGrid(point);
    propertyRow(dimensions, 0, .width, "Width");
    propertyRow(dimensions, 1, .height, "Height");
    propertyRow(dimensions, 2, .depth, "Depth");
    heading(point, "Shape");
    const color_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    pack(point, color_row, false);
    pack(color_row, label("Object color"), true);
    const rgba: c.GdkRGBA = .{ .red = app.point_color[0], .green = app.point_color[1], .blue = app.point_color[2], .alpha = 1 };
    app.object_color = c.gtk_color_button_new_with_rgba(&rgba);
    c.gtk_color_chooser_set_use_alpha(app.object_color, 0);
    c.gtk_widget_set_tooltip_text(app.object_color, "Color of the connected structure");
    signal(app.object_color, "color-set", &objectColorChanged);
    pack(color_row, app.object_color, false);
    app.negative = check(point, "Negative point (carve)", &negativeChanged);
    app.point_blend_global = check(point, "Use global blend", &pointBlendChanged);
    propertyRow(propertyGrid(point), 0, .point_blend, "Blend (m)");
    heading(point, "Topology");
    app.point_actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    pack(point, app.point_actions, false);
    _ = button(app.point_actions, "Extend", &extendClicked);
    _ = button(app.point_actions, "Branch", &branchClicked);
    _ = button(app.point_actions, "Delete point", &deleteClicked);
}
fn branchInspector() void {
    const branch = page("Branch");
    app.branch_label = label("Select a connected branch");
    style(app.branch_label, "inspector-selection");
    pack(branch, app.branch_label, false);
    heading(branch, "Cross-section (%)");
    const profile = propertyGrid(branch);
    propertyRow(profile, 0, .branch_width, "Width");
    propertyRow(profile, 1, .branch_depth, "Depth");
    heading(branch, "Shape");
    app.branch_negative = check(branch, "Negative branch (carve)", &branchNegativeChanged);
    app.branch_blend_inherit = check(branch, "Use point/global blend", &branchBlendChanged);
    propertyRow(propertyGrid(branch), 0, .branch_blend, "Blend (m)");
    heading(branch, "Topology");
    app.split_button = button(branch, "Split branch", &splitClicked);
    c.gtk_widget_set_tooltip_text(app.split_button, "Insert a midpoint, including the opposite branch when Mirror edits X is on");
    app.next_branch = button(branch, "Next connected branch", &nextBranch);
}
fn surfaceInspector() void {
    const surface = page("Surface");
    heading(surface, "Surface mode");
    app.surface_mode = c.gtk_combo_box_text_new();
    c.gtk_combo_box_text_append_text(app.surface_mode, "Regular");
    c.gtk_combo_box_text_append_text(app.surface_mode, "Fused");
    pack(surface, app.surface_mode, false);
    signal(app.surface_mode, "changed", &modeChanged);
    app.refine = check(surface, "Refine surface", &refinementChanged);
    const settings = propertyGrid(surface);
    propertyRow(settings, 0, .cell_size, "Cell size (m)");
    propertyRow(settings, 1, .blend, "Blend (m)");
    heading(surface, "Quality preset");
    const presets = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    pack(surface, presets, false);
    _ = button(presets, "Smooth", &smoothQuality);
    _ = button(presets, "Fine", &fineQuality);
    heading(surface, "Spline patches");
    @import("patch_panel.zig").build(surface);
    heading(surface, "Selected structure");
    app.structure_actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    pack(surface, app.structure_actions, false);
    _ = button(app.structure_actions, "Make positive", &addStructure);
    _ = button(app.structure_actions, "Make negative", &cutStructure);
}
fn create(window: ?*c.GtkWidget) void {
    app.window = window;
    const night = nightPreference();
    applyNightMode(night);
    const css = c.gtk_css_provider_new();
    defer c.g_object_unref(css);
    _ = c.gtk_css_provider_load_from_data(css, @embedFile("inspector.css"), -1, null);
    c.gtk_style_context_add_provider_for_screen(c.gdk_screen_get_default(), css, c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    c.gtk_widget_set_name(app.window, "editor");
    c.gtk_window_set_default_size(app.window, 1180, 800);
    signal(app.window, "delete-event", &close);
    if (!is_macos) signal(app.window, "destroy", &destroy);
    signal(app.window, "key-press-event", &key);
    const root = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_container_add(app.window, root);
    createCommands(root, night);
    const body = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    pack(root, body, true);
    app.area = c.gtk_drawing_area_new();
    c.gtk_widget_set_size_request(app.area, 420, 340);
    c.gtk_widget_set_can_focus(app.area, 1);
    c.gtk_widget_add_events(app.area, c.GDK_BUTTON_PRESS_MASK | c.GDK_BUTTON_RELEASE_MASK | c.GDK_POINTER_MOTION_MASK | c.GDK_SCROLL_MASK | c.GDK_SMOOTH_SCROLL_MASK);
    signal(app.area, "draw", &draw);
    signal(app.area, "button-press-event", &press);
    signal(app.area, "button-release-event", &release);
    signal(app.area, "motion-notify-event", &motion);
    signal(app.area, "scroll-event", &scroll);
    pack(body, app.area, true);
    const panel = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_name(panel, "inspector");
    c.gtk_widget_set_hexpand(panel, 0);
    c.gtk_widget_set_size_request(panel, inspector_min_width, -1);
    pack(body, panel, false);
    const title = label("Inspector");
    c.gtk_widget_set_name(title, "inspector-title");
    c.gtk_widget_set_margin_start(title, 18);
    c.gtk_widget_set_margin_top(title, 16);
    c.gtk_widget_set_margin_bottom(title, 10);
    pack(panel, title, false);
    app.inspector = c.gtk_notebook_new();
    pack(panel, app.inspector, true);
    pointInspector();
    branchInspector();
    surfaceInspector();
    anim_ui.createPanel(root);
    if (!is_macos) {
        const transport_keys = c.gtk_accel_group_new();
        defer c.g_object_unref(transport_keys);
        c.gtk_window_add_accel_group(app.window, transport_keys);
        c.gtk_widget_add_accelerator(app.panel.?.play_button, "clicked", transport_keys, 'p', c.GDK_CONTROL_MASK, 0);
    }
    app.status = label("Extend the point to start a figure, or create an isolated point");
    c.gtk_widget_set_name(app.status, "status-bar");
    pack(root, app.status, false);
    refresh();
    anim_ui.refreshPanel();
    c.gtk_widget_show_all(app.window);
    if (app.live_server != null) {
        syncLiveMenu();
        status("Live MCP sharing enabled for this document");
    }
    c.gtk_widget_grab_focus(app.area);
    if (app.recovery) |slot| {
        if (slot.recovered) {
            refreshPose();
            status("Recovered unsaved work — use Save As to keep this copy");
        }
    } else if (app.smoke_dir == null) status("Crash recovery unavailable — save frequently");
    _ = c.g_timeout_add(25, &collectJob, null);
    if (app.smoke_dir != null) _ = c.g_timeout_add(400, &smokeTick, null);
}
fn macActivate(application: ?*c.GtkApplication, _: ?*anyopaque) callconv(.c) void {
    if (app.window == null) create(c.gtk_application_window_new(application));
    c.gtk_window_present(app.window);
}
pub fn run(a: std.mem.Allocator, io: std.Io, share_live: bool) !void {
    try start(a, io, null, share_live);
}
fn start(a: std.mem.Allocator, io: std.Io, smoke_dir: ?[]const u8, share_live: bool) !void {
    app = try a.create(App);
    defer a.destroy(app);
    app.* = .{ .a = a, .io = io, .smoke_dir = smoke_dir, .point_color = startupPointColor(io) };
    defer app.doc.deinit();
    defer if (app.zoom_source != 0) {
        _ = c.g_source_remove(app.zoom_source);
    };
    app.draw_scratch = std.heap.ArenaAllocator.init(a);
    defer app.draw_scratch.deinit();
    defer app.displayed_points.deinit(a);
    defer if (app.before) |*before| before.deinit();
    defer if (app.panel) |*panel| panel.deinit();
    app.selected = try addSessionPoint(.{ 0, 0, 0 });
    if (smoke_dir == null) app.recovery = recovery.Slot.init(std.mem.span(c.g_get_user_config_dir())) catch |err| blk: {
        std.log.warn("Recovery unavailable: {s}", .{@errorName(err)});
        break :blk null;
    };
    defer if (app.recovery) |slot| slot.close();
    app.history = core.document.History.init(a);
    app.player = core.playback.Player.init(a);
    defer app.player.deinit();
    defer app.history.deinit();
    app.mesh = try core.generation.generate(a, .{ .document = app.doc });
    defer app.mesh.deinit(a);
    defer {
        if (app.path) |p| a.free(p);
        if (app.saved) |p| a.free(p);
    }
    if (app.recovery == null or !app.recovery.?.recovered) app.saved = try app.doc.encode(a);
    defer shutdownJobs();
    defer stopLive();
    if (share_live) try startLive();
    if (is_macos) {
        app.application = c.gtk_application_new("com.lynncoleart.stickman", c.G_APPLICATION_NON_UNIQUE);
        defer c.g_object_unref(app.application);
        c.g_object_set(app.application, @as([*:0]const u8, "register-session"), @as(c_int, 1), @as(?*anyopaque, null));
        signal(app.application, "activate", &macActivate);
        if (c.g_application_run(app.application, 0, null) != 0) return error.GtkApplicationFailed;
    } else {
        c.gtk_init(null, null);
        create(c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL));
        c.gtk_main();
    }
    if (app.smoke_failed) return error.UiSmokeFailed;
    recovery.clear();
}
pub fn smoke(a: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try start(a, io, dir, false);
}
fn smokeTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    smokeSuite() catch |err| {
        app.smoke_failed = true;
        report(err);
        std.debug.print("UI smoke failed: {s}\n", .{@errorName(err)});
    };
    _ = c.g_timeout_add(400, &captureTick, null);
    return 0;
}
fn smokeSuite() !void {
    try smokeStartup();
    try smokeGrowingTimeline();
    try smokeActions();
    try profileSmoke();
    try playbackSmoke();
}

noinline fn smokeGrowingTimeline() !void {
    // Load a legacy-sized drawing, then grow it with the actual GTK button.
    var fixture: D = .{ .segments = 6, .rings = 4, .symmetry = false };
    defer fixture.deinit();
    for (0..128) |i| _ = try fixture.add(.{ @floatFromInt(i % 16), @floatFromInt(i / 16), 0 }, 0.1);
    const bytes = try fixture.encode(app.a);
    defer app.a.free(bytes);
    const path = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "growing.stick" });
    defer app.a.free(path);
    const legacy = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "growing.stick.json" });
    defer app.a.free(legacy);
    try atomicWrite(app.a, app.io, legacy, bytes);
    try loadAt(legacy);
    c.gtk_button_clicked(app.create_point);
    try waitSurface();
    if (app.doc.point_count != 129 or app.selected != 129 or app.mesh.sources.len != 129) return error.PointGrowthFailed;
    c.gtk_adjustment_set_value(app.panel.?.row_adjustment, 124);
    try anim_ui.smokeRename(4, "Last point");
    try std.testing.expectEqualStrings("Last point", app.doc.anim.object_names[128].text());
    undoClicked(null, null);
    undoClicked(null, null);
    if (!app.doc.eql(&fixture)) return error.PointGrowthUndoFailed;
    redoClicked(null, null);
    redoClicked(null, null);
    try waitSurface();
    try std.testing.expectEqualStrings("Last point", app.doc.anim.object_names[128].text());
    try saveAt(path);
    if (!equalSaved()) return error.CompressedSaveDirty;
    try loadAt(path);
    try waitSurface();
    try std.testing.expectEqualStrings("Last point", app.doc.anim.object_names[128].text());
    newClicked(null, null);
}

noinline fn smokeStartup() !void {
    if (app.doc.point_count != 1 or app.doc.edge_count != 0 or app.selected != 1 or app.mesh.positions.len == 0 or !equalSaved()) return error.SeedPointMissing;
    if (!std.meta.eql(app.doc.points[0].color, app.point_color)) return error.SeedPointWrongColor;
    const path = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "startup.stick.json" });
    defer app.a.free(path);
    try atomicWrite(app.a, app.io, path, app.saved.?);
    c.gtk_button_clicked(app.create_point);
    if (app.doc.point_count != 2 or app.doc.edge_count != 0 or !std.meta.eql(app.doc.points[1].color, app.doc.points[0].color)) return error.IsolatedPointDefaultMismatch;
    try waitSurface();
    try anim_ui.smokeGroups();
    try smokeComposition();
    while (app.history.undo_count > 1) undoClicked(null, null);
    anim_ui.resetDocument();
    undoClicked(null, null);
    if (!equalSaved()) return error.StartupUndoFailed;
    try smokeLiveProjects();
    newClicked(null, null);
}

fn smokeComposition() !void {
    const original = try app.doc.clone();
    defer original.deinit();
    try anim_ui.selectObject(.{ .point = 1 });
    anim_ui.duplicateClicked(null, null);
    try waitSurface();
    try std.testing.expect(app.doc.point_count == 3 and app.selected == original.next_id);
    const controls = app.player.posed.?.controls;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), controls[2][0] - controls[0][0], 0.0001);
    undoClicked(null, null);
    try std.testing.expect(app.doc.eql(&original));

    var source: D = .{ .symmetry = false };
    defer source.deinit();
    _ = try source.add(.{ 0, 0, 0 }, 0.1);
    try source.anim.data.setPositionKey(1, 8, .{ 0, 1, 0 });
    source.anim.data.fixup();
    try importDocument(&source, "Flower", .mesh_only);
    try waitSurface();
    try std.testing.expect(app.doc.point_count == 3 and app.doc.anim.data.track_count == original.anim.data.track_count);
    undoClicked(null, null);
    try std.testing.expect(app.doc.eql(&original));
    try importDocument(&source, "Flower", .mesh_and_timeline);
    try waitSurface();
    anim_ui.duplicateClicked(null, null);
    try waitSurface();
    try std.testing.expect(app.doc.point_count == 4 and app.doc.anim.data.scene.count == 2);
    anim_ui.setPlayheadFrame(8);
    const posed = app.player.posed.?.controls;
    try std.testing.expectApproxEqAbs(@as(f32, 1), posed[3][1], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), posed[3][0] - posed[2][0], 0.0001);
    undoClicked(null, null);
    undoClicked(null, null);
    try std.testing.expect(app.doc.eql(&original));
    try waitSurface();
}

pub noinline fn smokeGroupDrag() !void {
    const old = try app.doc.clone();
    defer old.deinit();
    const screen = app.camera.project(app.player.posed.?.controls[0], @floatFromInt(c.gtk_widget_get_allocated_width(app.area)), @floatFromInt(c.gtk_widget_get_allocated_height(app.area)));
    var event = std.mem.zeroes(c.GdkEventButton);
    event.button = 1;
    event.x = screen[0];
    event.y = screen[1];
    _ = press(app.area, &event, null);
    if (app.drag != .group_key) return error.SmokeGroupDragMissing;
    var move = std.mem.zeroes(c.GdkEventMotion);
    move.x = event.x + 35;
    move.y = event.y;
    _ = motion(app.area, &move, null);
    _ = release(app.area, &event, null);
    const scene = &app.doc.anim.data.scene;
    if (scene.find(1, 5) == null or app.doc.anim.data.track_count != 0) return error.SmokeGroupDragFailed;
    undoClicked(null, null);
    if (!old.anim.data.scene.eql(scene, app.doc.point_count)) return error.SmokeGroupDragUndoFailed;
}

noinline fn smokeLiveProjects() !void {
    try startLive();
    defer stopLive();
    var arena = std.heap.ArenaAllocator.init(app.a);
    defer arena.deinit();
    const a = arena.allocator();
    const workspace = try std.Io.Dir.cwd().realPathFileAlloc(app.io, app.smoke_dir.?, a);
    const server = &app.live_server.?;
    try server.observe(&app.doc);
    const initial = server.revision();
    var req = live.Request{ .workspace = workspace, .action = .save_project, .revision = &initial };
    try std.testing.expectError(error.UntitledProject, liveRequest(server, a, req));
    try anim_ui.smokeRename(0, "Bell");
    undoClicked(null, null);
    if (!equalSaved()) return error.RenameUndoFailed;
    redoClicked(null, null);
    try server.observe(&app.doc);
    req.action = .new_project;
    if ((try liveRequest(server, a, req)).status != .conflict) return error.StaleNewAccepted;
    const renamed = server.revision();
    req.revision = &renamed;
    try std.testing.expectError(error.UnsavedChanges, liveRequest(server, a, req));
    req.action = .save_project_as;
    req.file_path = "../escaped.stick.json";
    try std.testing.expectError(error.InvalidProjectPath, liveRequest(server, a, req));
    req.file_path = "startup.stick.json";
    try std.testing.expectError(error.PathAlreadyExists, liveRequest(server, a, req));
    req.file_path = try std.fmt.allocPrint(a, "layers-{s}.stick.json", .{initial[0..10]});
    const saved = try liveRequest(server, a, req);
    if (saved.dirty.? or !equalSaved()) return error.LiveSaveFailed;
    try std.testing.expectEqualStrings(req.file_path.?, saved.file_path.?);
    req.action = .edit;
    req.operations = &.{.{ .rename_layer = .{ .point = 1, .name = "Jellyfish" } }};
    req.revision = saved.revision;
    const edited = try liveRequest(server, a, req);
    if (!edited.dirty.?) return error.LiveRenameFailed;
    req.revision = edited.revision;
    req.action = .open_project;
    try std.testing.expectError(error.UnsavedChanges, liveRequest(server, a, req));
    req.action = .save_project;
    req.revision = (try liveRequest(server, a, req)).revision;
    req.action = .new_project;
    const blank = try liveRequest(server, a, req);
    if (blank.file_path != null or blank.dirty.? or app.doc.point_count != 0 or app.history.undo_count != 0) return error.LiveNewFailed;
    req.action = .open_project;
    req.revision = blank.revision;
    const opened = try liveRequest(server, a, req);
    if (opened.dirty.? or app.doc.point_count != 1 or app.history.undo_count != 0) return error.LiveOpenFailed;
    try std.testing.expectEqualStrings("Jellyfish", app.doc.anim.object_names[0].text());
    try waitSurface();
}
noinline fn smokeActions() !void {
    if (c.gtk_widget_get_sensitive(app.copy_x) != 0 or c.gtk_widget_get_sensitive(app.copy_y) != 0) return error.EmptyMirrorCopyEnabled;
    if (c.gtk_widget_get_sensitive(app.split_button) != 0 or c.gtk_widget_get_sensitive(slider(.width).scale) != 0) return error.EmptyInspectorEnabled;
    if (app.doc.generation.mode != .ordinary or c.gtk_combo_box_get_active(app.surface_mode) != 0) return error.BlankSurfaceMode;
    try smokeLiveEdits();
    try smokeControls();
}
noinline fn smokeControls() !void {
    const night = nightPreference();
    if (is_macos) {
        c.g_action_group_activate_action(app.application, "night-mode", null);
    } else {
        c.gtk_check_menu_item_set_active(app.night_mode, @intFromBool(!night));
    }
    if (nightPreference() == night or app.night == night) return error.NightPreferenceNotSaved;
    if (is_macos) {
        if (night) c.g_action_group_activate_action(app.application, "night-mode", null);
    } else {
        c.gtk_check_menu_item_set_active(app.night_mode, 1);
    }
    if (!nightPreference() or app.history.undo_count != 0 or !equalSaved()) return error.ThemeEditedDocument;
    if (is_macos) {
        c.g_action_group_activate_action(app.application, "guides", null);
        if (app.guides) return error.HideGuidesMenuFailed;
        c.g_action_group_activate_action(app.application, "guides", null);
        if (!app.guides) return error.ShowGuidesMenuFailed;
    }
    if (app.doc.point_count != 0 or app.doc.edge_count != 0 or app.mesh.positions.len != 0 or app.selected != null or !equalSaved()) return error.BlankProjectSmokeFailed;
    try objectDragSmoke();
    try mirroredSplitSmoke();
    // A pristine blank project can be reset without an unsaved-work prompt.
    newClicked(null, null);
    addClicked(null, null);
    if (app.doc.point_count != 1 or app.selected != 1) return error.FirstPointSmokeFailed;
    const initial_history = app.history.undo_count;
    c.gtk_button_clicked(app.copy_x);
    if (app.history.undo_count != initial_history or app.doc.point_count != 1) return error.PlaneMirrorCreatedHistory;
    extendClicked(null, null);
    if (app.doc.point_count != 2 or app.doc.edge_count != 1) return error.BlankExtendSmokeFailed;
    try waitSurface();
    if (app.mesh.mode != .ordinary or app.mesh.indices.len == 0 or !std.meta.eql(app.doc.points[0].size(), app.doc.points[1].size())) return error.BlankLimbProfile;
    undoClicked(null, null);
    if (app.doc.point_count != 1) return error.BlankUndoSmokeFailed;
    redoClicked(null, null);
    if (app.doc.point_count != 2) return error.BlankRedoSmokeFailed;
    const blank_project = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "from-blank.stick.json" });
    defer app.a.free(blank_project);
    try saveAt(blank_project);
    newClicked(null, null);
    if (app.doc.point_count != 0 or app.path != null or app.history.undo_count != 0 or app.selected != null or !equalSaved()) return error.NewBlankSmokeFailed;
    try saveAt(blank_project);
    try loadAt(blank_project);
    if (app.doc.point_count != 0 or app.mesh.positions.len != 0 or app.selected != null) return error.BlankRoundtripSmokeFailed;
    // Load an explicit fixture for the existing branching and navigation checks.
    var fixture = D.figure();
    defer fixture.deinit();
    fixture.generation.mode = .ordinary; // A project saved with the old surface checkbox off.
    fixture.generation.cell_size = 0.12;
    const fixture_bytes = try fixture.encode(app.a);
    defer app.a.free(fixture_bytes);
    const fixture_path = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "fixture.stick.json" });
    defer app.a.free(fixture_path);
    try atomicWrite(app.a, app.io, fixture_path, fixture_bytes);
    try loadAt(fixture_path);
    try waitSurface();
    if (!fixture.eql(&app.doc) or app.mesh.mode != .ordinary or app.mesh.indices.len == 0 or !equalSaved()) return error.RegularProjectChangedOnOpen;
    c.gtk_combo_box_set_active(app.surface_mode, 1);
    try waitSurface();
    if (app.mesh.mode != .fused) return error.SurfaceModeSwitchFailed;
    undoClicked(null, null);
    try waitSurface();
    if (app.mesh.mode != .ordinary or c.gtk_combo_box_get_active(app.surface_mode) != 0 or !equalSaved()) return error.SurfaceModeUndoFailed;
    try mirrorCopySmoke();
    try inspectorSmoke();
    try heightHandleSmoke();
    // Exercise the real signal handlers and pointer interaction path.
    app.selected = 7;
    refresh();
    c.gtk_range_set_value(slider(.width).scale, 0.22);
    if (@abs(app.doc.points[9].size()[0] - 0.22) > 0.0001) return error.SymmetrySmokeFailed;
    branchClicked(null, null);
    if (app.doc.point_count != 18) return error.BranchSmokeFailed;
    undoClicked(null, null);
    if (app.doc.point_count != 16) return error.UndoSmokeFailed;
    redoClicked(null, null);
    if (app.doc.point_count != 18) return error.RedoSmokeFailed;
    app.selected = 17;
    refresh();
    const p = app.doc.points[app.doc.index(app.selected.?).?].position;
    const q = app.camera.project(p, @floatFromInt(c.gtk_widget_get_allocated_width(app.area)), @floatFromInt(c.gtk_widget_get_allocated_height(app.area)));
    var event: c.GdkEventButton = std.mem.zeroes(c.GdkEventButton);
    event.button = 1;
    event.x = q[0];
    event.y = q[1];
    _ = press(app.area, &event, null);
    var move: c.GdkEventMotion = std.mem.zeroes(c.GdkEventMotion);
    move.x = q[0] + 25;
    move.y = q[1] - 10;
    _ = motion(app.area, &move, null);
    cancelDrag();
    const actual = app.doc.points[app.doc.index(app.selected.?).?].position;
    for (0..3) |i| if (@abs(actual[i] - p[i]) > 0.000001) return error.CancelSmokeFailed;
    _ = press(app.area, &event, null);
    _ = motion(app.area, &move, null);
    _ = release(app.area, &event, null);
    if (app.history.undo_count == 0) return error.DragCommitSmokeFailed;
    if (app.doc.eql(app.history.snapshots.at(app.history.undo_count - 1))) return error.DragCommitSmokeFailed;
    undoClicked(null, null);
    app.selected = 17;
    deleteClicked(null, null);
    if (app.doc.point_count != 16) return error.DeleteSmokeFailed;
    undoClicked(null, null);
    try waitSurface();
    // Navigation changes only the camera, preserving selection and undo history.
    const navigation_doc = try app.doc.clone();
    defer navigation_doc.deinit();
    const navigation_selection = app.selected;
    const navigation_undo_count = app.history.undo_count;
    try compassClickSmoke();
    const start_camera = app.camera;
    event.button = 1;
    event.x = 20;
    event.y = 20;
    move.x = 70;
    move.y = 45;
    if (viewport.pickSurface(&app.doc, app.mesh, app.camera, 20, 20, @floatFromInt(c.gtk_widget_get_allocated_width(app.area)), @floatFromInt(c.gtk_widget_get_allocated_height(app.area))) != null) return error.BackgroundPickSmokeFailed;
    _ = press(app.area, &event, null);
    if (app.drag != .orbit) return error.OrbitGestureSmokeFailed;
    _ = motion(app.area, &move, null);
    if (app.camera.yaw == start_camera.yaw or app.camera.pitch == start_camera.pitch) return error.OrbitSmokeFailed;
    cancelDrag();
    if (!std.meta.eql(app.camera, start_camera)) return error.CameraCancelSmokeFailed;
    _ = press(app.area, &event, null);
    _ = motion(app.area, &move, null);
    _ = release(app.area, &event, null);
    const pan_camera = app.camera;
    const width: f32 = @floatFromInt(c.gtk_widget_get_allocated_width(app.area));
    const height: f32 = @floatFromInt(c.gtk_widget_get_allocated_height(app.area));
    const before_pan = app.camera.project(.{ 0, 0, 0 }, width, height);
    event.button = 3;
    _ = press(app.area, &event, null);
    if (app.drag != .pan) return error.PanGestureSmokeFailed;
    _ = motion(app.area, &move, null);
    const after_pan = app.camera.project(.{ 0, 0, 0 }, width, height);
    if (@abs(after_pan[0] - before_pan[0] - 50) > 0.001 or @abs(after_pan[1] - before_pan[1] - 25) > 0.001) return error.PanDistanceSmokeFailed;
    if (app.camera.yaw != pan_camera.yaw or app.camera.pitch != pan_camera.pitch) return error.PanRotationSmokeFailed;
    _ = release(app.area, &event, null);
    if (!app.doc.eql(&navigation_doc) or app.history.undo_count != navigation_undo_count or app.selected != navigation_selection) return error.NavigationEditedDocument;
    // Clicking a surface away from its control point must not orbit.
    const head = app.doc.points[app.doc.index(4).?];
    const head_screen = app.camera.project(head.position, width, height);
    event.button = 1;
    event.x = head_screen[0] + 25;
    event.y = head_screen[1];
    _ = press(app.area, &event, null);
    if (app.drag != .object) return error.SurfaceObjectPickFailed;
    _ = release(app.area, &event, null);
    var zoom: c.GdkEventScroll = std.mem.zeroes(c.GdkEventScroll);
    zoom.direction = c.GDK_SCROLL_UP;
    _ = scroll(app.area, &zoom, null);
    resetCamera(null, null);
    const project = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "ui.stick.json" });
    defer app.a.free(project);
    try saveAt(project);
    try loadAt(project);
    const glb = try core.exportGlb(app.a, app.doc);
    defer app.a.free(glb);
    const target = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "ui.glb" });
    defer app.a.free(target);
    try atomicWrite(app.a, app.io, target, glb);
    newClicked(null, null);
    if (app.doc.point_count != 0 or !equalSaved()) return error.FinalBlankSmokeFailed;
}
noinline fn loadPlaybackFixture(project: []const u8) !void {
    var figure: D = .{ .symmetry = false, .segments = 12, .rings = 8 };
    defer figure.deinit();
    const base = try figure.add(.{ 0, 0, 0 }, 0.2);
    const tip = try figure.add(.{ 0, 0.75, 0 }, 0.16);
    try figure.connect(base, tip);
    const bytes = try figure.encode(app.a);
    defer app.a.free(bytes);
    try atomicWrite(app.a, app.io, project, bytes);
    try loadAt(project);
    try waitSurface();
}
fn compassClickSmoke() !void {
    const original = app.camera;
    defer app.camera = original;
    app.camera.yaw = 0;
    app.camera.pitch = std.math.pi / 4.0;
    const width = c.gtk_widget_get_allocated_width(app.area);
    const selected = app.selected;
    const history = app.history.undo_count;
    var click = std.mem.zeroes(c.GdkEventButton);
    click.button = 1;
    click.x = @as(f64, @floatFromInt(width)) - 55;
    click.y = 40;
    _ = press(app.area, &click, null);
    try std.testing.expectApproxEqAbs(@as(f32, 1), app.camera.toward()[1], 0.0001);
    if (app.drag != .none or app.selected != selected or app.history.undo_count != history) return error.CompassChangedEditorState;
}

/// Drive the transport synchronously because GTK timers cannot fire inside the smoke callback.
noinline fn playbackSmoke() !void {
    if (app.panel == null) return error.AnimPanelMissing;
    const project = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "animation-authoring.stick.json" });
    defer app.a.free(project);
    try loadPlaybackFixture(project);
    try anim_ui.smokeAuthoring();
    try anim_ui.smokeRename(1, "Elbow");
    try anim_ui.smokeRename(2, "Stretch");
    try anim_ui.smokeExportRange();
    undoClicked(null, null);
    if (app.doc.anim.data.export_range != null) return error.ExportRangeUndoFailed;
    try playbackHistorySmoke(project);
}
noinline fn playbackHistorySmoke(project: []const u8) !void {
    const authored = try app.doc.clone();
    defer authored.deinit();
    try saveAt(project);
    const animation_revision = app.animation_revision;
    const undo_count = app.history.undo_count;
    try anim_ui.smokeDragKey(0, 1, 12);
    try anim_ui.smokeDragKey(1, 1, 6);
    if (!app.doc.eql(&authored) or !equalSaved() or app.animation_revision != animation_revision or
        app.history.undo_count != undo_count) return error.AnimCollisionChangedProject;

    try anim_ui.smokeDragKey(0, 12, 13);
    const moved = app.doc.anim.data.track(0) orelse return error.SmokeTrackMissing;
    if (moved.findKey(&app.doc.anim.data, 12) != null or moved.findKey(&app.doc.anim.data, 13) == null or app.doc.anim.data.clock.end != 13) return error.AnimUnoccupiedDropFailed;
    undoClicked(null, null);
    if (!app.doc.eql(&authored) or !equalSaved()) return error.AnimMoveUndoFailed;

    const geometry_revision = app.revision;
    const sample_frame = 6;
    anim_ui.setPlayheadFrame(sample_frame);
    const original_pose = try app.a.dupe(core.surface.V, try animationSmokePositions());
    defer app.a.free(original_pose);

    try anim_ui.smokeEditKey(0, 12, "60");
    const bent = try app.doc.clone();
    defer bent.deinit();
    const bend = bent.anim.data.tracks[0].keys(&bent.anim.data)[1];
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi / 3.0), bend.value.bend[2], 1e-5);
    anim_ui.setPlayheadFrame(sample_frame);
    const bent_pose = try app.a.dupe(core.surface.V, try animationSmokePositions());
    defer app.a.free(bent_pose);
    if (std.mem.eql(u8, std.mem.sliceAsBytes(original_pose), std.mem.sliceAsBytes(bent_pose))) return error.AnimBendPoseUnchanged;

    try anim_ui.smokeEditKey(1, sample_frame, "0.25");
    const edited = try app.doc.clone();
    defer edited.deinit();
    const weight = edited.anim.data.tracks[1].keys(&edited.anim.data)[1];
    try std.testing.expectEqual(@as(f32, 0.25), weight.value.weight);
    const edited_pose = try app.a.dupe(core.surface.V, try animationSmokePositions());
    defer app.a.free(edited_pose);
    if (std.mem.eql(u8, std.mem.sliceAsBytes(bent_pose), std.mem.sliceAsBytes(edited_pose))) return error.AnimShapePoseUnchanged;

    undoClicked(null, null);
    try expectAnimationSmokeState(&bent, bent_pose);
    undoClicked(null, null);
    try expectAnimationSmokeState(&authored, original_pose);
    if (!equalSaved()) return error.AnimUndoDirtyProject;
    redoClicked(null, null);
    try expectAnimationSmokeState(&bent, bent_pose);
    redoClicked(null, null);
    try expectAnimationSmokeState(&edited, edited_pose);
    if (equalSaved() or app.revision != geometry_revision or app.job != null or app.queued != null) return error.AnimEditChangedSurface;

    resetPlaybackClicked(null, null);
    togglePlayClicked(null, null);
    if (app.player_source == 0) return error.AnimSmokeNoTick;
    var ticks: usize = 0;
    while (ticks < 6) : (ticks += 1) _ = playbackTick(null);
    if (app.player.posed == null) return error.AnimSmokeNoPose;
    if (!app.player.playing) return error.AnimSmokeStoppedEarly;
    resetPlaybackClicked(null, null);
    if (app.player.playing or app.player_source != 0) return error.AnimSmokeSourceLeak;
    try saveAt(project);
    try loadAt(project);
    try waitSurface();
    anim_ui.setPlayheadFrame(sample_frame);
    try expectAnimationSmokeState(&edited, edited_pose);
    if (!equalSaved()) return error.AnimReopenDirtyProject;
    status("Playback smoke passed");
}
fn animationSmokePositions() ![]const core.surface.V {
    return if (app.player.posed) |pose| pose.positions else error.AnimSmokeNoPose;
}
fn expectAnimationSmokeState(doc: *const D, positions: []const core.surface.V) !void {
    if (!app.doc.eql(doc)) return error.AnimSmokeWrongDocument;
    try std.testing.expectEqualSlices(core.surface.V, positions, try animationSmokePositions());
}
fn smokeLiveEdits() !void {
    try startLive();
    defer stopLive();
    const server = &app.live_server.?;
    try server.observe(&app.doc);
    var arena = std.heap.ArenaAllocator.init(app.a);
    defer arena.deinit();
    const a = arena.allocator();
    const initial = server.revision();
    const original_camera = app.camera;
    const history_count = app.history.undo_count;
    const camera_request = live.Request{
        .workspace = "/",
        .action = .set_viewport,
        .revision = &initial,
        .view = .{ .yaw = 90, .pitch = 30, .target = .{ 1, 0, 0 }, .zoom = 0.75 },
    };
    app.drag = .orbit;
    if ((try liveRequest(server, a, camera_request)).status != .busy) return error.LiveCameraInterruptedOrbit;
    app.drag = .none;
    const moved = try liveRequest(server, a, camera_request);
    if (moved.status != .ok or !std.mem.eql(u8, moved.revision.?, &initial) or moved.camera.?.zoom.? != 0.75) return error.LiveCameraFailed;
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi / 2.0), app.camera.yaw, 1e-5);
    if (app.history.undo_count != history_count or !equalSaved()) return error.CameraEditedProject;
    app.camera = original_camera;
    const operations = [_]edits.Edit{
        .{ .add_point = .{ .position = .{ -0.5, 0, 0 }, .size = .{ 0.3, 0.3, 0.3 } } },
        .{ .add_point = .{ .position = .{ 0.5, 0, 0 }, .size = .{ 0.4, 0.4, 0.4 } } },
        .{ .connect = .{ .endpoints = .{ 1, 2 } } },
        .{ .set_position_key = .{ .point = 1, .frame = 1, .position = .{ 0, 0.5, 0 } } },
    };
    var request: live.Request = .{ .workspace = "/", .action = .edit, .revision = &initial, .operations = &operations };
    const result = try liveRequest(server, a, request);
    if (result.status != .ok or app.doc.edge_count != 1 or app.history.undo_count != 1 or equalSaved()) return error.LiveBatchNotApplied;
    if ((try liveRequest(server, a, camera_request)).status != .conflict or !std.meta.eql(app.camera, original_camera)) return error.StaleCameraRequest;
    try waitSurface();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), displayedDocument().points[1].position[1], 1e-5);
    if ((try liveRequest(server, a, request)).status != .conflict) return error.LiveRevisionNotChecked;
    undoClicked(null, null);
    try server.observe(&app.doc);
    const undone = server.revision();
    if (!equalSaved() or std.mem.eql(u8, &undone, &initial)) return error.LiveUndoFailed;

    addClicked(null, null);
    try server.observe(&app.doc);
    request.revision = &undone;
    if ((try liveRequest(server, a, request)).status != .conflict or app.doc.point_count != 1) return error.LiveDesktopEditLost;
    const authored = server.revision();
    request.revision = &authored;
    app.before = try app.doc.clone();
    if ((try liveRequest(server, a, request)).status != .busy) return error.LiveEditInterruptedGesture;
    app.before.?.deinit();
    app.before = null;
    try waitSurface();
    anim_ui.setPlayheadFrame(5);
    request.operations = &.{.{ .set_position_key = .{ .point = 1, .frame = 9, .position = .{ 1, 0, 0 } } }};
    if ((try liveRequest(server, a, request)).status != .ok) return error.LiveKeyFailed;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), displayedDocument().points[0].position[0], 1e-5);
    try std.testing.expectApproxEqAbs(app.mesh.positions[0][0] + 0.5, displayedMesh().positions[0][0], 1e-5);
    undoClicked(null, null);
    if (app.player.posed != null or app.doc.anim.data.track_count != 0) return error.LiveKeyUndoFailed;
    redoClicked(null, null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), displayedDocument().points[0].position[0], 1e-5);
    undoClicked(null, null);
    undoClicked(null, null);
    if (!equalSaved()) return error.LiveDesktopUndoFailed;

    const path = try std.fs.path.join(a, &.{ app.smoke_dir.?, "live.stick.json" });
    try saveAt(path);
    const workspace = std.fs.path.dirname(server.project_path.?).?;
    const inspected = try liveRequest(server, a, .{ .workspace = workspace, .action = .inspect });
    if (!std.mem.eql(u8, inspected.file_path orelse "", "live.stick.json")) return error.LiveProjectPathMissing;
    const outside = try liveRequest(server, a, .{ .workspace = "/other-stick-man-workspace", .action = .inspect });
    if (outside.status != .unavailable) return error.LiveWorkspaceBoundaryFailed;
    try loadAt(path);
    if (app.live_server != null) return error.LiveSharingSurvivedOpen;
    newClicked(null, null);
    if (app.path != null or !equalSaved()) return error.LiveTestResetFailed;
}
fn objectDragSmoke() !void {
    const saved_camera = app.camera;
    defer app.camera = saved_camera;
    const camera: viewport.Camera = .{ .yaw = 0, .pitch = 0, .target = .{ 0, 0, 0 } };
    app.camera = camera;
    const w: f32 = @floatFromInt(c.gtk_widget_get_allocated_width(app.area));
    const h: f32 = @floatFromInt(c.gtk_widget_get_allocated_height(app.area));
    const factor = camera.factor(w, h);
    var scene: D = .{ .generation = .{ .cell_size = 0.1 } };
    defer scene.deinit();
    // Same colors and overlapping silhouettes. The foreground chain owns the hit.
    const sphere = try scene.add(.{ 0, 0, -1.2 }, 0.8);
    const left = try scene.add(.{ -0.65, 0, 0.4 }, 0.36);
    const mid = try scene.add(.{ 0, 0, 0.4 }, 0.36);
    const right = try scene.add(.{ 0.7, 0.3, 0.4 }, 0.36);
    try scene.connect(left, mid);
    try scene.connect(mid, right);
    var event = std.mem.zeroes(c.GdkEventButton);
    event.button = 1;
    var move = std.mem.zeroes(c.GdkEventMotion);
    for ([_]core.document.Mode{ .ordinary, .fused }) |mode| {
        scene.generation.mode = mode;
        app.doc.replace(try scene.clone());
        app.selected = sphere;
        try rebuild();
        try waitSurface();
        const history = app.history.undo_count;
        event.state = 0;
        event.x = w * 0.5 + factor * 0.11;
        event.y = h * 0.5 + factor * 0.21;
        _ = press(app.area, &event, null);
        if (app.drag != .object or app.selected == sphere) return error.FrontObjectPickFailed;
        move.x = event.x + 2;
        move.y = event.y;
        _ = motion(app.area, &move, null);
        if (!scene.eql(&app.doc)) return error.ObjectClickMovedGeometry;
        move.x = event.x + 18;
        move.y = event.y - 12;
        _ = motion(app.area, &move, null);
        move.x = event.x + 36;
        _ = motion(app.area, &move, null);
        var expected = try scene.clone();
        defer expected.deinit();
        try expected.translateObject(left, .{ 36 / factor, 12 / factor, 0 });
        if (!app.doc.eql(&expected) or !std.meta.eql(camera, app.camera)) return error.WholeObjectDragFailed;
        if (mode == .ordinary) {
            if (app.mesh.revision != app.revision) return error.RigidPreviewLag;
            var rebuilt = try core.generation.generate(app.a, .{ .document = expected });
            defer rebuilt.deinit(app.a);
            for (rebuilt.positions, app.mesh.positions) |want, actual| {
                for (0..3) |axis| if (@abs(want[axis] - actual[axis]) > 0.00002) return error.RigidPreviewMismatch;
            }
        }
        _ = release(app.area, &event, null);
        if (app.history.undo_count != history + 1) return error.ObjectDragHistoryFailed;
        undoClicked(null, null);
        if (!scene.eql(&app.doc)) return error.ObjectDragUndoFailed;
        redoClicked(null, null);
        if (!expected.eql(&app.doc)) return error.ObjectDragRedoFailed;
        undoClicked(null, null);
        try waitSurface();
        // With the guides hidden the exposed lower part of the sphere is still draggable.
        app.guides = false;
        event.y = h * 0.5 + factor * 0.6;
        _ = press(app.area, &event, null);
        if (app.drag != .object or app.selected != sphere) return error.IsolatedSurfacePickFailed;
        move.x = event.x - 25;
        move.y = event.y;
        _ = motion(app.area, &move, null);
        if (app.doc.points[0].position[0] >= 0 or !std.meta.eql(app.doc.points[1], scene.points[1])) return error.IsolatedDragFailed;
        var escape = std.mem.zeroes(c.GdkEventKey);
        escape.keyval = c.GDK_KEY_Escape;
        _ = key(app.area, &escape, null);
        if (!scene.eql(&app.doc) or app.history.undo_count != history) return error.ObjectDragCancelFailed;
        app.guides = true;
        // Shift on a control dot or the line between controls grabs the entire graph.
        event.state = c.GDK_SHIFT_MASK;
        for ([_]f32{ 0, -0.325 }) |x| {
            event.x = w * 0.5 + factor * x;
            event.y = h * 0.5;
            _ = press(app.area, &event, null);
            if (app.drag != .object or app.selected == sphere) return error.WholeObjectGuideDragFailed;
            _ = release(app.area, &event, null);
        }
    }
    const path = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "object-drag.stick.json" });
    defer app.a.free(path);
    try saveAt(path);
    newClicked(null, null);
}
fn mirroredSplitSmoke() !void {
    addClicked(null, null);
    c.gtk_toggle_button_set_active(@ptrCast(app.symmetry), 0);
    branchClicked(null, null);
    branchClicked(null, null);
    const branch = app.branch.?;
    c.gtk_button_clicked(app.copy_x);
    if (app.doc.point_count != 5 or app.doc.edge_count != 4) return error.OneSidedMirrorCopyFailed;
    c.gtk_toggle_button_set_active(@ptrCast(app.symmetry), 1);
    const before = try app.doc.clone();
    defer before.deinit();
    const history_count = app.history.undo_count;
    c.gtk_button_clicked(app.split_button);
    const split = try app.doc.clone();
    defer split.deinit();
    const joint = split.points[split.index(app.selected.?).?];
    if (split.point_count != 7 or split.edge_count != 6 or joint.mirror == null or app.history.undo_count != history_count + 1) return error.MirrorCopySplitFailed;
    const other = split.points[split.index(joint.mirror.?).?];
    if (other.position[0] != -joint.position[0] or split.edges[branch].b != joint.id) return error.MirroredJointPlacementFailed;
    undoClicked(null, null);
    if (!before.eql(&app.doc)) return error.MirroredSplitUndoFailed;
    redoClicked(null, null);
    if (!split.eql(&app.doc)) return error.MirroredSplitRedoFailed;
    const path = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "mirrored-split.stick.json" });
    defer app.a.free(path);
    try saveAt(path);
    try loadAt(path);
    if (!app.doc.eql(&split)) return error.MirroredSplitRoundtripFailed;
    newClicked(null, null);
}
fn mirrorCopySmoke() !void {
    const original = try app.doc.clone();
    defer original.deinit();
    const history_count = app.history.undo_count;
    app.selected = null;
    refresh();
    for ([_]?*c.GtkWidget{ app.copy_x, app.copy_y }, 0..) |command, axis| {
        if (c.gtk_widget_get_sensitive(command) == 0) return error.GlobalMirrorNeedsSelection;
        c.gtk_button_clicked(command);
        const copy = try app.doc.clone();
        defer copy.deinit();
        if (copy.point_count <= original.point_count or copy.edge_count <= original.edge_count or app.history.undo_count != history_count + 1) return error.MirrorCopyCommandFailed;
        var expected = try original.clone();
        defer expected.deinit();
        try expected.mirrorCopy(if (axis == 0) .x else .y);
        try waitSurface();
        if (!copy.eql(&expected) or app.selected != null or app.mesh.revision != app.revision) return error.WrongMirrorAxis;
        undoClicked(null, null);
        if (!app.doc.eql(&original) or app.history.undo_count != history_count) return error.MirrorCopyUndoFailed;
        redoClicked(null, null);
        if (!app.doc.eql(&copy)) return error.MirrorCopyRedoFailed;
        undoClicked(null, null);
    }
}
fn inspectorSmoke() !void {
    app.selected = 5;
    app.branch = 3;
    showTab(.branch);
    refresh();
    const before = try app.doc.clone();
    defer before.deinit();
    const count = app.history.undo_count;
    c.gtk_button_clicked(app.split_button);
    if (app.doc.point_count != before.point_count + 2 or app.selected != before.next_id or c.gtk_notebook_get_current_page(app.inspector) != @intFromEnum(Tab.point)) return error.SplitSelectionFailed;
    const split = try app.doc.clone();
    defer split.deinit();
    if (is_macos) c.g_action_group_activate_action(app.application, "undo", null) else _ = c.gtk_widget_activate(app.undo_item);
    if (!app.doc.eql(&before)) return error.SplitUndoFailed;
    if (is_macos) c.g_action_group_activate_action(app.application, "redo", null) else _ = c.gtk_widget_activate(app.redo_item);
    if (!app.doc.eql(&split)) return error.SplitRedoFailed;
    undoClicked(null, null);
    app.selected = 5;
    refresh();
    const x = slider(.x);
    c.gtk_entry_set_text(x.entry, "-18.375");
    _ = c.gtk_widget_activate(x.entry);
    if (app.doc.points[4].position[0] != -18.375 or c.gtk_range_get_value(x.scale) != -18.375 or app.doc.points[7].position[0] != 18.375) return error.ExactPositionFailed;
    c.gtk_entry_set_text(x.entry, "999");
    _ = c.gtk_widget_activate(x.entry);
    if (app.doc.points[4].position[0] != -18.375 or !std.mem.eql(u8, std.mem.span(c.gtk_entry_get_text(x.entry)), "-18.375")) return error.InvalidEntryFailed;
    undoClicked(null, null);
    if (!before.eql(&app.doc) or app.history.undo_count != count) return error.ExactValueUndoFailed;
    const w = slider(.width).scale;
    var event: c.GdkEventButton = std.mem.zeroes(c.GdkEventButton);
    event.button = 1;
    event.type = c.GDK_BUTTON_RELEASE;
    _ = sliderPress(w, &event, null);
    c.gtk_range_set_value(w, 0.3);
    c.gtk_range_set_value(w, 0.6);
    sliderAfter(w, @ptrCast(&event), null);
    if (app.doc.points[4].size()[0] != 0.6 or app.history.undo_count != count + 1) return error.SliderHistoryFailed;
    undoClicked(null, null);
    if (!app.doc.eql(&before)) return error.SliderUndoFailed;
    _ = sliderPress(w, &event, null);
    c.gtk_range_set_value(w, 0.9);
    var escape = std.mem.zeroes(c.GdkEventKey);
    escape.keyval = c.GDK_KEY_Escape;
    escape.type = c.GDK_KEY_PRESS;
    escape.window = c.gtk_widget_get_window(w);
    var handled: c.gboolean = 0;
    c.g_signal_emit_by_name(w, "key-press-event", &escape, &handled);
    if (handled == 0) return error.SliderEscapeNotHandled;
    c.gtk_range_set_value(w, 1.2);
    sliderAfter(w, @ptrCast(&event), null);
    if (!app.doc.eql(&before) or app.history.undo_count != count) return error.SliderCancelFailed;
}
fn heightHandleSmoke() !void {
    app.selected = 5; // A mirrored pair with width and depth inherited from the radius.
    const before = try app.doc.clone();
    defer before.deinit();
    const count = app.history.undo_count;
    const camera = app.camera;
    defer app.camera = camera;
    app.camera.pitch = 0.65;
    app.camera.zoom = 3;
    refresh();
    const w: f32 = @floatFromInt(c.gtk_widget_get_allocated_width(app.area));
    const h: f32 = @floatFromInt(c.gtk_widget_get_allocated_height(app.area));
    const point = before.points[before.index(5).?];
    const size = point.size();
    var tested: usize = 0;
    for (viewport.resizeHandles(point, app.camera, w, h)) |item| {
        const handle = item orelse continue;
        if (handle.axis != 1) continue;
        const center = app.camera.project(point.position, w, h);
        if ((center[1] - handle.screen[1]) * handle.sign <= 16) return error.HeightHandleTooCloseToCenter;
        var event = std.mem.zeroes(c.GdkEventButton);
        event.button = 1;
        event.x = handle.screen[0];
        event.y = handle.screen[1];
        _ = press(app.area, &event, null);
        if (app.drag != .resize or app.resize_axis != 1 or app.resize_sign != handle.sign) return error.HeightHandlePickFailed;
        var move = std.mem.zeroes(c.GdkEventMotion);
        move.x = event.x + 15;
        move.y = event.y - 8 * handle.sign;
        _ = motion(app.area, &move, null);
        const edited = try app.doc.clone();
        defer edited.deinit();
        const result = edited.points[edited.index(5).?].size();
        const expected = size[1] + 16 / (app.camera.factor(w, h) * @cos(app.camera.pitch));
        if (@abs(result[1] - expected) > 0.0001 or result[0] != size[0] or result[2] != size[2]) return error.HeightDragDimensionsFailed;
        if (!std.meta.eql(edited.points[edited.index(point.mirror.?).?].size(), result)) return error.HeightDragMirrorFailed;
        if (@abs(c.gtk_range_get_value(slider(.height).scale) - result[1]) > 0.001) return error.HeightInspectorOutOfSync;
        if (handle.sign < 0) {
            var escape = std.mem.zeroes(c.GdkEventKey);
            escape.keyval = c.GDK_KEY_Escape;
            _ = key(app.window, &escape, null);
        } else {
            _ = release(app.area, &event, null);
            if (app.history.undo_count != count + 1) return error.HeightDragHistoryFailed;
            undoClicked(null, null);
            if (!app.doc.eql(&before)) return error.HeightDragUndoFailed;
            redoClicked(null, null);
            if (!app.doc.eql(&edited)) return error.HeightDragRedoFailed;
            undoClicked(null, null);
        }
        if (!app.doc.eql(&before) or app.history.undo_count != count) return error.HeightDragRestoreFailed;
        tested += 1;
    }
    if (tested != 2) return error.MissingHeightHandles;
}
noinline fn profileSmoke() !void {
    const project = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "carved.stick.json" });
    defer app.a.free(project);
    // Release the edit and quality snapshots before the nested export calls.
    try profileEditSmoke(project);
    try qualitySmoke();
    try profileExportSmoke(project);
    try colorSmoke();
    try pointBlendSmoke();
    try branchBlendSmoke();
}
noinline fn profileEditSmoke(project: []const u8) !void {
    const demo = D.carvedDemo();
    defer demo.deinit();
    const bytes = try demo.encode(app.a);
    defer app.a.free(bytes);
    try atomicWrite(app.a, app.io, project, bytes);
    try loadAt(project);
    c.gtk_combo_box_set_active(app.surface_mode, 0);
    if (app.doc.generation.mode != .fused or c.gtk_combo_box_get_active(app.surface_mode) != 1 or !equalSaved()) return error.CutterLostSurfaceMode;
    app.selected = 1;
    refresh();
    c.gtk_range_set_value(slider(.width).scale, 2.0);
    c.gtk_range_set_value(slider(.depth).scale, 0.8);
    if (@abs(app.doc.points[0].size()[0] - 2) > 0.00001 or @abs(app.doc.points[0].size()[2] - 0.8) > 0.00001) return error.ProfileSmokeFailed;
    c.gtk_range_set_value(slider(.branch_width).scale, 120);
    c.gtk_range_set_value(slider(.branch_depth).scale, 80);
    if (@abs(app.doc.edges[app.branch.?].width_scale - 1.2) > 0.00001 or @abs(app.doc.edges[app.branch.?].depth_scale - 0.8) > 0.00001) return error.BranchProfileSmokeFailed;
    // Exercise a real projected width handle and its transaction cancellation.
    const before = try app.doc.clone();
    defer before.deinit();
    const width: f32 = @floatFromInt(c.gtk_widget_get_allocated_width(app.area));
    const height: f32 = @floatFromInt(c.gtk_widget_get_allocated_height(app.area));
    var width_tip = app.doc.points[0].position;
    width_tip[0] += app.doc.points[0].size()[0] / 2;
    const handle = app.camera.project(width_tip, width, height);
    var event: c.GdkEventButton = std.mem.zeroes(c.GdkEventButton);
    event.button = 1;
    event.x = handle[0];
    event.y = handle[1];
    var move: c.GdkEventMotion = std.mem.zeroes(c.GdkEventMotion);
    move.x = event.x + 25;
    move.y = event.y;
    _ = press(app.area, &event, null);
    if (app.drag != .resize) return error.WidthHandleSmokeFailed;
    _ = motion(app.area, &move, null);
    if (app.doc.points[0].size()[0] <= 2) return error.WidthDragSmokeFailed;
    cancelDrag();
    if (!app.doc.eql(&before)) return error.ProfileCancelSmokeFailed;
    _ = press(app.area, &event, null);
    _ = motion(app.area, &move, null);
    _ = release(app.area, &event, null);
    undoClicked(null, null);
    if (!app.doc.eql(&before)) return error.ProfileUndoSmokeFailed;
    c.gtk_toggle_button_set_active(@ptrCast(app.negative), 1);
    if (!app.doc.points[0].negative) return error.NegativePointSmokeFailed;
    undoClicked(null, null);
    c.gtk_toggle_button_set_active(@ptrCast(app.branch_negative), 1);
    if (!app.doc.edges[app.branch.?].negative) return error.NegativeBranchSmokeFailed;
    undoClicked(null, null);
    cutStructure(null, null);
    for (app.doc.points[0..3]) |p| if (!p.negative) return error.NegativeStructureSmokeFailed;
    try waitSurface();
    if (app.mesh.indices.len != 0) return error.AllNegativeSmokeFailed;
    undoClicked(null, null);
    // Camera remains usable while the latest surface job is pending.
    var zoom: c.GdkEventScroll = std.mem.zeroes(c.GdkEventScroll);
    zoom.direction = c.GDK_SCROLL_UP;
    const zoom_before = app.camera.zoom;
    _ = scroll(app.area, &zoom, null);
    if (app.camera.zoom == zoom_before) return error.BackgroundNavigationSmokeFailed;
    try waitSurface();
    if (app.mesh.revision != app.revision or app.mesh.mode != .fused or app.mesh.indices.len == 0) return error.LatestPreviewSmokeFailed;
}
noinline fn qualitySmoke() !void {
    const before_quality = try app.doc.clone();
    defer before_quality.deinit();
    smoothQuality(null, null);
    try waitSurface();
    if (app.doc.generation.cell_size != 0.05 or app.doc.segments != 32) return error.SmoothQualitySmokeFailed;
    fineQuality(null, null);
    try waitSurface();
    if (app.doc.generation.cell_size != 0.025 or app.doc.segments != 64) return error.FineQualitySmokeFailed;
    const refined_count = app.mesh.indices.len;
    c.gtk_toggle_button_set_active(@ptrCast(app.refine), 0);
    try waitSurface();
    if (app.mesh.indices.len * 4 != refined_count) return error.RefinementToggleSmokeFailed;
    undoClicked(null, null);
    try waitSurface();
    if (app.mesh.indices.len != refined_count) return error.RefinementUndoSmokeFailed;
    undoClicked(null, null);
    undoClicked(null, null);
    try waitSurface();
    if (!app.doc.eql(&before_quality)) return error.QualityUndoSmokeFailed;
    const good_mesh_revision = app.mesh.revision;
    var prior = try app.doc.clone();
    defer prior.deinit();
    app.doc.generation.cell_size = 0.005;
    commit(&prior);
    if (waitSurface()) |_| {
        return error.ExpectedBudgetFailure;
    } else |err| {
        if (err != error.PreviewFailed) return err;
    }
    if (app.mesh.revision != good_mesh_revision) return error.FailedBakeReplacedPreview;
    const failed_project = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "failed-quality.stick.json" });
    defer app.a.free(failed_project);
    try saveAt(failed_project);
    try loadAt(failed_project);
    if (app.doc.generation.cell_size != 0.005) return error.FailedQualityProjectNotEditable;
    if (waitSurface()) |_| {
        return error.ExpectedBudgetFailure;
    } else |err| {
        if (err != error.PreviewFailed) return err;
    }
    var repaired = try app.doc.clone();
    defer repaired.deinit();
    app.doc.generation.cell_size = 0.06;
    commit(&repaired);
    try waitSurface();
    undoClicked(null, null); // The invalid quality setting is itself undoable.
    redoClicked(null, null);
    try waitSurface();
}
noinline fn profileExportSmoke(project: []const u8) !void {
    const saved = try app.doc.clone();
    defer saved.deinit();
    try saveAt(project);
    try loadAt(project);
    if (!app.doc.eql(&saved)) return error.ProfileRoundtripSmokeFailed;
    app.selected = 1;
    refresh();
    resetCamera(null, null);
    const glb = try core.exportGlb(app.a, app.doc);
    defer app.a.free(glb);
    const target = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "carved.glb" });
    defer app.a.free(target);
    try atomicWrite(app.a, app.io, target, glb);
    try rebuild(); // A saved document may still have a pending preview when New is pressed.
    newClicked(null, null);
    try waitSurface();
    if (app.doc.point_count != 0 or app.mesh.positions.len != 0) return error.StalePreviewReplacedBlank;
    try loadAt(project);
    try waitSurface();
    app.selected = 1;
    refresh();
    resetCamera(null, null);
}
fn colorSmoke() !void {
    // The existing example is one object plus a separate negative structure.
    const before = try app.doc.clone();
    defer before.deinit();
    app.selected = 1;
    refresh();
    const blue: c.GdkRGBA = .{ .red = 0.15, .green = 0.55, .blue = 0.95, .alpha = 1 };
    c.gtk_color_chooser_set_rgba(@ptrCast(app.object_color), &blue);
    objectColorChanged(null, null);
    for (app.doc.points[0..3]) |p| if (@abs(p.color[2] - 0.95) > 1e-6) return error.ObjectColorSmokeFailed;
    if (!std.meta.eql(app.doc.points[3].color, before.points[3].color)) return error.ColorChangedDisconnectedObject;
    undoClicked(null, null);
    if (!app.doc.eql(&before)) return error.ColorUndoSmokeFailed;
    redoClicked(null, null);
    try waitSurface();
    if (app.mesh.colors.len != app.mesh.positions.len) return error.PreviewColorBufferMissing;
    const project = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "colored.stick.json" });
    defer app.a.free(project);
    try saveAt(project);
    const colored = try app.doc.clone();
    defer colored.deinit();
    try loadAt(project);
    try waitSurface();
    if (!app.doc.eql(&colored)) return error.ColorRoundtripSmokeFailed;
    var extra_before = try app.doc.clone();
    defer extra_before.deinit();
    const extra = try app.doc.add(.{ 1.9, -0.2, 0 }, 0.45);
    try app.doc.setObjectColor(extra, .{ 0.95, 0.25, 0.18 });
    commit(&extra_before);
    try waitSurface();
    app.selected = 1;
    refresh();
    resetCamera(null, null);
    try saveAt(project);
    const glb = try core.exportGlb(app.a, app.doc);
    defer app.a.free(glb);
    const path = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "colored.glb" });
    defer app.a.free(path);
    try atomicWrite(app.a, app.io, path, glb);
    status("Verified: independent object colors · undo/redo · save/reopen · colored GLB");
}
fn pointBlendSmoke() !void {
    app.selected = 4;
    refresh();
    const global = app.doc.generation.blend;
    c.gtk_toggle_button_set_active(@ptrCast(app.point_blend_global), 0);
    c.gtk_range_set_value(slider(.point_blend).scale, 0.22);
    if (app.doc.points[3].blend != 0.22 or app.doc.points[0].blend != null or app.doc.generation.blend != global) return error.LocalBlendSmokeFailed;
    try waitSurface();
    const project = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "local-blend.stick.json" });
    defer app.a.free(project);
    try saveAt(project);
    const local_doc = try app.doc.clone();
    defer local_doc.deinit();
    try loadAt(project);
    try waitSurface();
    if (!app.doc.eql(&local_doc)) return error.LocalBlendRoundtripSmokeFailed;
    app.selected = 4;
    refresh();
    c.gtk_toggle_button_set_active(@ptrCast(app.point_blend_global), 1);
    if (app.doc.points[3].blend != null) return error.ResetPointBlendSmokeFailed;
    undoClicked(null, null);
    if (app.doc.points[3].blend != 0.22) return error.PointBlendUndoSmokeFailed;
    redoClicked(null, null);
    if (app.doc.points[3].blend != null) return error.PointBlendRedoSmokeFailed;
    // Restore the explicit local setting for the exported review example.
    undoClicked(null, null);
    try waitSurface();
    try saveAt(project);
    const glb = try core.exportGlb(app.a, app.doc);
    defer app.a.free(glb);
    const target = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "local-blend.glb" });
    defer app.a.free(target);
    try atomicWrite(app.a, app.io, target, glb);
    status("Verified: local hole blend · global unchanged · reset · history · project · GLB");
}
fn branchPickSmoke() !void {
    const width: f32 = @floatFromInt(c.gtk_widget_get_allocated_width(app.area));
    const height: f32 = @floatFromInt(c.gtk_widget_get_allocated_height(app.area));
    const before = try app.doc.clone();
    defer before.deinit();
    const undo_count = app.history.undo_count;
    const camera = app.camera;
    // Select both positive and subtractive branches through the actual handlers.
    for ([_]usize{ 1, 2 }) |index| {
        app.selected = null;
        app.branch = null;
        refresh();
        const e = app.doc.edges[index];
        const a = app.doc.points[app.doc.index(e.a).?].position;
        const b = app.doc.points[app.doc.index(e.b).?].position;
        const midpoint = app.camera.project(core.surface.scale(core.surface.add(a, b), 0.5), width, height);
        var event: c.GdkEventButton = std.mem.zeroes(c.GdkEventButton);
        event.button = 1;
        event.x = midpoint[0];
        event.y = midpoint[1];
        _ = press(app.area, &event, null);
        if (c.gtk_notebook_get_current_page(app.inspector) != @intFromEnum(Tab.branch) or app.branch != index or app.drag != .branch or (app.selected != e.a and app.selected != e.b)) return error.DirectBranchPickSmokeFailed;
        var move: c.GdkEventMotion = std.mem.zeroes(c.GdkEventMotion);
        move.x = event.x + 1;
        move.y = event.y + 1;
        _ = motion(app.area, &move, null);
        _ = release(app.area, &event, null);
        if (!app.doc.eql(&before) or app.history.undo_count != undo_count or !std.meta.eql(camera, app.camera)) return error.BranchPickEditedDocument;
        if (c.gtk_range_get_value(slider(.branch_width).scale) != e.width_scale * 100) return error.BranchPickPanelSmokeFailed;
        if (index == 1) {
            // Hidden guides cannot capture a click on an invisible branch line.
            app.guides = false;
            app.selected = null;
            app.branch = null;
            _ = press(app.area, &event, null);
            if (app.drag == .branch or app.drag == .move) return error.HiddenGuidePicked;
            _ = release(app.area, &event, null);
            app.guides = true;
        }
        // Endpoint dots retain point-drag priority over their incident lines.
        app.selected = null;
        refresh();
        const endpoint = camera.project(a, width, height);
        event.x = endpoint[0];
        event.y = endpoint[1];
        _ = press(app.area, &event, null);
        if (c.gtk_notebook_get_current_page(app.inspector) != @intFromEnum(Tab.point) or app.selected != e.a or app.drag != .move) return error.BranchEndpointPickSmokeFailed;
        _ = release(app.area, &event, null);
    }
    // Crossing guides choose front depth, including after orbit, pan and zoom.
    var crossing: D = .{ .symmetry = false };
    defer crossing.deinit();
    for ([_][3]f32{ .{ -1, 0, -0.5 }, .{ 1, 0, -0.5 }, .{ 0, -1, 0.5 }, .{ 0, 1, 0.5 } }) |p| _ = try crossing.add(p, 0.1);
    try crossing.connect(1, 2);
    try crossing.connect(3, 4);
    const flat: viewport.Camera = .{ .yaw = 0, .pitch = 0, .target = .{ 0, 0, 0 } };
    if ((viewport.pickBranch(crossing, flat, width * 0.5, height * 0.5, width, height) orelse return error.CrossingBranchPickMissed).index != 1) return error.CrossingBranchDepthSmokeFailed;
    if ((viewport.pickBranch(crossing, flat, width * 0.5 + 50, height * 0.5 + 9, width, height) orelse return error.BranchToleranceMissed).index != 0) return error.BranchToleranceSmokeFailed;
    if (viewport.pickBranch(crossing, flat, width * 0.5 + 50, height * 0.5 + 11, width, height) != null) return error.BranchToleranceTooWide;
    const transformed: viewport.Camera = .{ .yaw = 0.8, .pitch = -0.3, .zoom = 1.7, .target = .{ 0.3, -0.2, 0.1 } };
    const on_line = transformed.project(.{ 0, 0, -0.5 }, width, height);
    if ((viewport.pickBranch(crossing, transformed, on_line[0], on_line[1], width, height) orelse return error.TransformedBranchPickMissed).index != 0) return error.TransformedBranchPickSmokeFailed;
    if (viewport.pickBranch(crossing, flat, 0, 0, width, height) != null) return error.BackgroundPickedBranch;
}
fn branchDragSmoke() !void {
    const w: f32 = @floatFromInt(c.gtk_widget_get_allocated_width(app.area));
    const h: f32 = @floatFromInt(c.gtk_widget_get_allocated_height(app.area));
    const camera = app.camera;
    for ([_]usize{ 1, 2 }) |index| {
        const before = try app.doc.clone();
        defer before.deinit();
        const undo_count = app.history.undo_count;
        app.selected = null;
        app.branch = null;
        refresh();
        const edge = before.edges[index];
        const a = before.points[before.index(edge.a).?].position;
        const b = before.points[before.index(edge.b).?].position;
        const midpoint = camera.project(core.surface.scale(core.surface.add(a, b), 0.5), w, h);
        var event: c.GdkEventButton = std.mem.zeroes(c.GdkEventButton);
        event.button = 1;
        event.x = midpoint[0];
        event.y = midpoint[1];
        _ = press(app.area, &event, null);
        if (app.drag != .branch or app.branch != index) return error.BranchDragStartSmokeFailed;
        var move: c.GdkEventMotion = std.mem.zeroes(c.GdkEventMotion);
        // More than one event must use the original positions, not accumulate deltas.
        move.x = event.x + 10;
        move.y = event.y - 6;
        _ = motion(app.area, &move, null);
        move.x = event.x + 20;
        move.y = event.y - 12;
        _ = motion(app.area, &move, null);
        const delta = core.surface.add(core.surface.scale(camera.right(), 20 / camera.factor(w, h)), core.surface.scale(camera.up(), 12 / camera.factor(w, h)));
        var expected = try before.clone();
        defer expected.deinit();
        try expected.translateBranch(index, delta);
        if (!app.doc.eql(&expected) or app.doc.eql(&before) or app.history.undo_count != undo_count or !std.meta.eql(camera, app.camera)) return error.BranchDragMovementSmokeFailed;
        _ = release(app.area, &event, null);
        if (app.drag != .none or app.history.undo_count != undo_count + 1) return error.BranchDragHistorySmokeFailed;
        undoClicked(null, null);
        if (!app.doc.eql(&before)) return error.BranchDragUndoSmokeFailed;
        redoClicked(null, null);
        if (!app.doc.eql(&expected)) return error.BranchDragRedoSmokeFailed;
        undoClicked(null, null);
        // Escape restores both endpoints and does not create an undo entry.
        app.selected = null;
        refresh();
        _ = press(app.area, &event, null);
        _ = motion(app.area, &move, null);
        var escape: c.GdkEventKey = std.mem.zeroes(c.GdkEventKey);
        escape.keyval = c.GDK_KEY_Escape;
        _ = key(app.area, &escape, null);
        if (!app.doc.eql(&before) or app.drag != .none or app.history.undo_count != undo_count) return error.BranchDragCancelSmokeFailed;
        try waitSurface();
    }
}
fn branchBlendSmoke() !void {
    try branchPickSmoke();
    try branchDragSmoke();
    app.selected = 4;
    app.branch = 2; // Authored negative branch, 4->5.
    refresh();
    const point_blend = app.doc.points[3].blend;
    const global = app.doc.generation.blend;
    c.gtk_toggle_button_set_active(@ptrCast(app.branch_blend_inherit), 0);
    c.gtk_range_set_value(slider(.branch_blend).scale, 0.18);
    if (app.doc.edges[2].blend != 0.18 or app.doc.edges[0].blend != null or app.doc.points[3].blend != point_blend or app.doc.generation.blend != global) return error.BranchBlendSmokeFailed;
    try waitSurface();
    const project = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "branch-blend.stick.json" });
    defer app.a.free(project);
    try saveAt(project);
    const local_doc = try app.doc.clone();
    defer local_doc.deinit();
    try loadAt(project);
    try waitSurface();
    if (!app.doc.eql(&local_doc)) return error.BranchBlendRoundtripSmokeFailed;
    app.selected = 4;
    app.branch = 2;
    refresh();
    c.gtk_toggle_button_set_active(@ptrCast(app.branch_blend_inherit), 1);
    if (app.doc.edges[2].blend != null) return error.BranchBlendResetSmokeFailed;
    undoClicked(null, null);
    if (app.doc.edges[2].blend != 0.18) return error.BranchBlendUndoSmokeFailed;
    redoClicked(null, null);
    if (app.doc.edges[2].blend != null) return error.BranchBlendRedoSmokeFailed;
    undoClicked(null, null);
    try waitSurface();
    try saveAt(project);
    const glb = try core.exportGlb(app.a, app.doc);
    defer app.a.free(glb);
    const target = try std.fs.path.join(app.a, &.{ app.smoke_dir.?, "branch-blend.glb" });
    defer app.a.free(target);
    try atomicWrite(app.a, app.io, target, glb);
    showTab(.branch);
    c.gtk_widget_grab_focus(app.area);
    // Finish the capture with the actual split command and its new point inspector.
    app.selected = app.doc.edges[0].a;
    app.branch = 0;
    refresh();
    c.gtk_button_clicked(app.split_button);
    try waitSurface();
}
fn captureTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    const win = c.gtk_widget_get_window(app.window);
    const pixbuf = c.gdk_pixbuf_get_from_window(win, 0, 0, c.gtk_widget_get_allocated_width(app.window), c.gtk_widget_get_allocated_height(app.window));
    if (pixbuf != null) {
        const path = std.fmt.allocPrintSentinel(app.a, "{s}/window.png", .{app.smoke_dir.?}, 0) catch {
            c.gtk_widget_destroy(app.window);
            return 0;
        };
        defer app.a.free(path);
        if (c.gdk_pixbuf_save(pixbuf, path, "png", null, @as(?*anyopaque, null)) == 0) app.smoke_failed = true;
        c.g_object_unref(pixbuf);
    } else app.smoke_failed = true;
    c.gtk_widget_destroy(app.window);
    return 0;
}
