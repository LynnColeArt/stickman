const std = @import("std");
const document = @import("core").document;
const Document = document.Document;
const Vec3 = document.Vec3;
const anim = document.anim;

pub const RenameLayer = struct {
    point: ?u32 = null,
    edge: ?[2]u32 = null,
    shape: ?usize = null,
    name: []const u8,

    fn apply(op: RenameLayer, doc: *Document) !void {
        const count = @as(u8, @intFromBool(op.point != null)) + @as(u8, @intFromBool(op.edge != null)) + @as(u8, @intFromBool(op.shape != null));
        if (count != 1) return error.InvalidSelection;
        const name = try anim.LayerName.init(op.name);
        if (op.point) |id| {
            const slot = doc.index(id) orelse return error.InvalidSelection;
            const roots = try doc.objectRoots(std.heap.page_allocator);
            defer std.heap.page_allocator.free(roots);
            const root = roots[slot];
            doc.anim.object_names[doc.index(root).?] = name;
        } else if (op.edge) |edge| {
            const track = doc.anim.data.bendTrack(edge) orelse return error.InvalidTrack;
            track.label = name;
        } else {
            if (op.shape.? >= doc.anim.shape_count) return error.InvalidShape;
            const data = &doc.anim.data;
            const track = data.weightTrack(op.shape.?) orelse blk: {
                if (name.text().len == 0) return;
                try data.reserveTracks(data.track_count + 1);
                data.tracks[data.track_count] = anim.Track.weightTrack(op.shape.?);
                data.track_count += 1;
                break :blk &data.tracks[data.track_count - 1];
            };
            track.label = name;
        }
    }
};

pub const Edit = union(enum) {
    surface_create: struct { columns: u16, rows: u16, controls: []const Vec3, steps: u16 = 32, position: Vec3 = @splat(0), rgb: Vec3 = @splat(0.5) },
    surface_update: struct { point: u32, controls: ?[]const Vec3 = null, steps: ?u16 = null },
    surface_key: struct { point: u32, frame: u32, controls: []const Vec3 },
    surface_unkey: struct { point: u32, frame: u32 },
    surface_attach: struct { point: u32, group: u32, child: ?[]const u8 = null, uv: [2]f32, offset: f32 = 0, align_normal: bool = false },
    surface_detach: struct { group: u32 },
    duplicate: @import("core").compose.Duplicate,
    create_group: struct { name: []const u8, points: []const u32 = &.{}, groups: []const u32 = &.{}, parent: ?u32 = null, pivot: ?Vec3 = null, frame: u32 = 1 },
    update_group: struct { group: u32, name: ?[]const u8 = null, pivot: ?Vec3 = null, hidden: ?bool = null, locked: ?bool = null },
    reparent: struct { points: []const u32 = &.{}, groups: []const u32 = &.{}, parent: ?u32 = null, frame: u32 = 1 },
    ungroup: struct { group: u32, frame: u32 = 1 },
    set_group_key: struct { group: u32, frame: u32, position: ?Vec3 = null, radians: ?Vec3 = null, scale: ?f32 = null },
    remove_group_key: struct { group: u32, frame: u32 },
    rename_layer: RenameLayer,
    add_point: struct { position: Vec3, size: Vec3 },
    update_point: struct { id: u32, position: ?Vec3 = null, size: ?Vec3 = null, negative: ?bool = null },
    delete_point: struct { id: u32 },
    connect: struct { endpoints: [2]u32 },
    split_branch: struct { endpoints: [2]u32 },
    update_branch: struct {
        endpoints: [2]u32,
        scale: ?[2]f32 = null,
        negative: ?bool = null,
    },
    disconnect: struct { endpoints: [2]u32 },
    set_object_color: struct { id: u32, rgb: Vec3 },
    set_surface: struct {
        mode: ?document.Mode = null,
        symmetry: ?bool = null,
        blend: ?f32 = null,
        cell_size: ?f32 = null,
        refine: ?bool = null,
    },
    set_frame_rate: struct { fps: u32 },
    set_loop: struct { loop: ?anim.Loop },
    set_export_range: struct { range: ?anim.Loop },
    set_position_key: struct { point: u32, frame: u32, position: Vec3 },
    remove_position_key: struct { point: u32, frame: u32 },
    set_animation_root: struct { root: ?u32 },
    set_bend_key: struct { edge: [2]u32, frame: u32, radians: [3]f32 },
    remove_bend_key: struct { edge: [2]u32, frame: u32 },
    capture_shape: struct { name: []const u8 },
    delete_shape: struct { index: usize },
    set_weight_key: struct { shape: usize, frame: u32, weight: f32 },
    remove_weight_key: struct { shape: usize, frame: u32 },

    fn apply(edit: Edit, doc: *Document) !void {
        const scene = &doc.anim.data.scene;
        for (scene.items[0..scene.count]) |g| if (g.locked) {
            const before = try std.heap.page_allocator.create(Document);
            defer std.heap.page_allocator.destroy(before);
            before.* = try doc.clone();
            defer before.deinit();
            try edit.perform(doc);
            try checkLocks(before, doc);
            return;
        };
        try edit.perform(doc);
    }

    fn perform(edit: Edit, doc: *Document) !void {
        const scene = &doc.anim.data.scene;
        switch (edit) {
            .surface_create => |op| {
                const id = try doc.addSized(op.position, @splat(0.08), op.rgb);
                try document.patches_api.put(doc, .{ .point = id, .columns = op.columns, .rows = op.rows, .steps = op.steps, .controls = op.controls });
            },
            .surface_update => |op| {
                var p = (document.patches_api.find(doc, op.point) orelse return error.UnknownSurface).*;
                try scene.editable(scene.links[doc.index(p.point).?].parent);
                if (op.controls) |v| p.controls = v;
                if (op.steps) |v| p.steps = v;
                try document.patches_api.put(doc, p);
                try document.patches_api.refresh(doc, op.point);
            },
            .surface_key => |op| try document.patches_api.setKey(doc, op.point, op.frame, op.controls),
            .surface_unkey => |op| try document.patches_api.setKey(doc, op.point, op.frame, null),
            .surface_attach => |op| {
                var group = op.group;
                if (op.child) |name| {
                    var found: ?u32 = null;
                    for (scene.items[0..scene.count]) |*g| if (g.link.parent == op.group and std.mem.eql(u8, g.name.text(), name)) {
                        if (found != null) return error.AmbiguousGroup;
                        found = g.id;
                    };
                    group = found orelse return error.InvalidGroup;
                }
                try document.patches_api.attach(doc, group, .{ .point = op.point, .uv = op.uv, .offset = op.offset, .align_normal = if (op.align_normal) true else null });
            },
            .surface_detach => |op| try document.patches_api.attach(doc, op.group, null),
            .duplicate => |op| try @import("core").compose.duplicate(doc, op),
            .create_group => |op| {
                _ = try scene.create(doc, op);
            },
            .update_group => |op| {
                const g = &scene.items[scene.index(op.group) orelse return error.InvalidGroup];
                try scene.editable(g.link.parent);
                if (g.locked and (op.locked orelse true) and (op.name != null or op.pivot != null)) return error.GroupLocked;
                if (op.name) |name| g.name = try anim.LayerName.init(name);
                if (op.pivot) |pivot| g.pivot = pivot;
                if (op.hidden) |v| g.hidden = v;
                if (op.locked) |v| g.locked = v;
            },
            .reparent => |op| try scene.reparent(doc, op.points, op.groups, op.parent, op.frame),
            .ungroup => |op| try scene.dissolve(op.group, op.frame),
            .set_group_key => |op| {
                var value = scene.sample(op.group, @floatFromInt(op.frame));
                if (op.position) |v| value.position = v;
                if (op.radians) |v| value.radians = v;
                if (op.scale) |v| value.scale = v;
                try scene.set(.{ .group = op.group, .frame = op.frame, .value = value });
            },
            .remove_group_key => |op| try scene.remove(op.group, op.frame),
            .rename_layer => |op| try op.apply(doc),
            .add_point => |op| _ = try doc.addSized(op.position, op.size, @import("core").color.default_srgb),
            .update_point => |op| {
                if (doc.index(op.id) == null) return error.InvalidSelection;
                if (op.position) |value| try doc.move(op.id, value);
                if (op.size) |value| try doc.dimensions(op.id, value);
                if (op.negative) |value| try doc.setNegative(op.id, value, false);
            },
            .delete_point => |op| try doc.delete(op.id),
            .connect => |op| try doc.connect(op.endpoints[0], op.endpoints[1]),
            .split_branch => |op| _ = try doc.splitBranch(try branchIndex(doc, op.endpoints)),
            .update_branch => |op| {
                const edge = try branchIndex(doc, op.endpoints);
                if (op.scale) |scale| try doc.branchScale(edge, scale[0], scale[1]);
                if (op.negative) |value| try doc.branchNegative(edge, value);
            },
            .disconnect => |op| {
                const edge = try branchIndex(doc, op.endpoints);
                doc.disconnect(edge);
            },
            .set_object_color => |op| try doc.setObjectColor(op.id, op.rgb),
            .set_surface => |op| {
                if (op.mode) |value| doc.generation.mode = value;
                if (op.symmetry) |value| doc.symmetry = value;
                if (op.blend) |value| doc.generation.blend = value;
                if (op.cell_size) |value| doc.generation.cell_size = value;
                if (op.refine) |value| doc.generation.refine = value;
            },
            .set_frame_rate => |op| {
                if (op.fps == 0 or op.fps > anim.max_fps) return error.InvalidClock;
                doc.anim.data.clock.fps = op.fps;
            },
            .set_loop => |op| {
                doc.anim.data.clock.loop = op.loop;
                doc.anim.data.fixup();
            },
            .set_export_range => |op| {
                doc.anim.data.export_range = op.range;
                doc.anim.data.export_full = op.range == null;
            },
            .set_position_key => |op| {
                const anchor = doc.motionAnchor(op.point) orelse return error.InvalidSelection;
                try doc.anim.data.setPositionKey(anchor, op.frame, op.position);
            },
            .remove_position_key => |op| {
                const anchor = doc.motionAnchor(op.point) orelse return error.InvalidSelection;
                if (doc.anim.data.positionTrackIndex(anchor)) |index| {
                    _ = doc.anim.data.removeTrackKey(index, op.frame);
                }
            },
            .set_animation_root => |op| {
                if (op.root) |root| if (doc.index(root) == null) return error.InvalidSelection;
                doc.anim.data.root = op.root;
            },
            .set_bend_key => |op| {
                if (doc.edgeBetween(op.edge[0], op.edge[1]) == null) return error.InvalidEdge;
                _ = try doc.anim.data.setBendKey(op.edge, op.frame, op.radians);
            },
            .remove_bend_key => |op| {
                _ = doc.anim.data.removeBendKey(op.edge, op.frame);
            },
            .capture_shape => |op| {
                _ = try doc.captureShape(op.name);
            },
            .delete_shape => |op| {
                try doc.deleteShape(op.index);
            },
            .set_weight_key => |op| {
                if (op.shape >= doc.anim.shape_count) return error.InvalidShape;
                try doc.anim.data.setWeightKey(op.shape, op.frame, op.weight);
            },
            .remove_weight_key => |op| {
                if (op.shape >= doc.anim.shape_count) return error.InvalidShape;
                if (doc.anim.data.weightTrackIndex(op.shape)) |index| {
                    _ = doc.anim.data.removeTrackKey(index, op.frame);
                }
            },
        }
        doc.anim.data.fixup();
        try doc.validate();
    }
};

/// True when every operation touches animation state only (section 9 of the
/// design). The UI classifies commits by animation state equality, which
/// covers direct-mutation drag paths too; this answers the same question for
/// explicit operation batches.
pub fn animationOnly(operations: []const Edit) bool {
    for (operations) |op| switch (op) {
        .create_group, .update_group, .reparent, .ungroup, .set_group_key, .remove_group_key, .rename_layer => {},
        .set_frame_rate, .set_loop, .set_export_range, .set_position_key, .remove_position_key, .set_animation_root, .set_bend_key, .remove_bend_key, .capture_shape, .delete_shape, .set_weight_key, .remove_weight_key => {},
        else => return false,
    };
    return true;
}

test "layer names follow object IDs across deletion and never create position keys" {
    const a = std.testing.allocator;
    var doc: Document = .{};
    defer doc.deinit();
    const first = try doc.add(.{ 0, 0, 0 }, 0.2);
    const second = try doc.add(.{ 1, 0, 0 }, 0.2);
    const name = "  Blue 🪼  ";
    try (Edit{ .rename_layer = .{ .point = second, .name = name } }).apply(&doc);
    try doc.delete(first);
    _ = try doc.add(.{ 2, 0, 0 }, 0.2);
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expectEqualStrings("Blue 🪼", reopened.anim.object_names[0].text());
    try std.testing.expectEqualStrings("", reopened.anim.object_names[1].text());
    try std.testing.expectEqual(0, reopened.anim.data.track_count);
    try std.testing.expectError(error.InvalidLayerName, (Edit{ .rename_layer = .{ .point = second, .name = "a" ** 65 } }).apply(&doc));
    try std.testing.expectError(error.InvalidSelection, (Edit{ .rename_layer = .{ .point = second, .shape = 0, .name = name } }).apply(&doc));
    try (Edit{ .rename_layer = .{ .point = second, .name = "" } }).apply(&doc);
    const cleared = try doc.encode(a);
    defer a.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\"animation\"") == null);
}

test "animation edits vivify tracks and classify as animation-only" {
    var doc = Document.figure();
    defer doc.deinit();
    const edge = doc.edges[1];
    const ops = [_]Edit{
        .{ .set_frame_rate = .{ .fps = 60 } },
        .{ .set_loop = .{ .loop = .{ .first = 1, .last = 24 } } },
        .{ .set_animation_root = .{ .root = doc.points[0].id } },
        .{ .set_bend_key = .{ .edge = .{ edge.a, edge.b }, .frame = 6, .radians = .{ 0, 0.2, 0 } } },
    };
    try std.testing.expect(animationOnly(&ops));
    try std.testing.expect(apply(&doc, &ops) == null);
    try std.testing.expectEqual(@as(usize, 1), doc.anim.data.track_count);
    try std.testing.expectEqual(@as(u32, 6), doc.anim.data.tracks[0].keys(&doc.anim.data)[0].frame);
    try std.testing.expectEqual(@as(u32, 24), doc.anim.data.clock.loop.?.last);
    try std.testing.expect(!animationOnly(&.{.{ .add_point = .{ .position = .{ 0, 0, 0 }, .size = .{ 0.3, 0.3, 0.3 } } }}));
    const gone = [_]Edit{.{ .remove_bend_key = .{ .edge = .{ edge.a, edge.b }, .frame = 6 } }};
    try std.testing.expect(apply(&doc, &gone) == null);
    try std.testing.expectEqual(@as(usize, 0), doc.anim.data.track_count);
    try std.testing.expect(!animationOnly(&.{ .{ .set_loop = .{ .loop = null } }, .{ .add_point = .{ .position = .{ 0, 0, 0 }, .size = .{ 0.3, 0.3, 0.3 } } } }));
}

fn branchIndex(doc: *const Document, endpoints: [2]u32) !usize {
    const a, const b = endpoints;
    for (doc.edgeSlice(), 0..) |edge, i| {
        if ((edge.a == a and edge.b == b) or (edge.a == b and edge.b == a)) return i;
    }
    return error.InvalidEdge;
}

pub const Failure = struct {
    index: usize,
    name: []const u8,
    cause: anyerror,
};

pub fn apply(doc: *Document, operations: []const Edit) ?Failure {
    for (operations, 1..) |edit, i| edit.apply(doc) catch |err| return .{
        .index = i,
        .name = @tagName(edit),
        .cause = err,
    };
    return null;
}

const ReferenceKind = enum { point, group };
const Reference = struct { kind: ReferenceKind, id: u32 };

pub const Workspace = struct { io: std.Io, root: []const u8 };
const Import = struct {
    source: []const u8,
    mode: @import("core").compose.Mode,
    name: ?[]const u8 = null,
    offset: Vec3 = @splat(0),
};

pub fn projectName(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    const name = if (std.mem.endsWith(u8, base, ".stick.json")) base[0 .. base.len - ".stick.json".len] else std.fs.path.stem(base);
    return if (std.mem.trim(u8, name, " ").len == 0) "Imported project" else name;
}

pub fn readSource(a: std.mem.Allocator, io: std.Io, path: []const u8) !Document {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(document.file_limit));
    defer a.free(bytes);
    return Document.decode(a, bytes);
}

/// Resolve names against IDs allocated by the native editor as the batch runs.
pub fn applyNamed(a: std.mem.Allocator, doc: *Document, operations: []const std.json.Value, workspace: Workspace) ?Failure {
    var references: std.StringHashMapUnmanaged(Reference) = .empty;
    defer references.deinit(a);
    for (operations, 1..) |operation, i| {
        const name = if (operation == .object and operation.object.count() == 1)
            operation.object.keys()[0]
        else
            return .{ .index = i, .name = "operation", .cause = error.InvalidEdit };
        applyNamedEdit(a, doc, operation, name, &references, workspace) catch |err| return .{
            .index = i,
            .name = name,
            .cause = err,
        };
    }
    return null;
}

fn applyNamedEdit(a: std.mem.Allocator, doc: *Document, operation: std.json.Value, name: []const u8, references: *std.StringHashMapUnmanaged(Reference), workspace: Workspace) !void {
    var payload = operation.object.values()[0];
    if (payload != .object) return error.InvalidEdit;
    var binding: ?*Reference = null;
    if (payload.object.fetchOrderedRemove("as")) |alias| {
        if (alias.value != .string or alias.value.string.len == 0) return error.InvalidReferenceName;
        const kind: ReferenceKind = if (oneOf(name, &.{ "create_group", "import_project" }) or (std.mem.eql(u8, name, "duplicate") and payload.object.contains("group")))
            .group
        else if (oneOf(name, &.{ "add_point", "split_branch", "duplicate", "surface_create" }))
            .point
        else
            return error.InvalidReferenceBinding;
        const entry = try references.getOrPut(a, alias.value.string);
        if (entry.found_existing) return error.DuplicateReference;
        entry.value_ptr.* = .{ .kind = kind, .id = 0 };
        binding = entry.value_ptr;
    }
    var fields = payload.object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        const kind: ReferenceKind = if (oneOf(key, &.{ "group", "parent", "groups" }))
            .group
        else if (oneOf(key, &.{ "id", "point", "root", "points", "endpoints", "edge" }))
            .point
        else
            continue;
        const value = field.value_ptr;
        if (value.* == .array) {
            for (value.array.items) |*element| try resolveReference(element, kind, references);
        } else try resolveReference(value, kind, references);
    }

    if (std.mem.eql(u8, name, "import_project")) {
        const op = try std.json.parseFromValueLeaky(Import, a, payload, .{});
        const path = try @import("live.zig").projectPath(a, workspace.io, .{
            .workspace = workspace.root,
            .file_path = op.source,
            .action = .open_project,
        });
        const source = try readSource(a, workspace.io, path);
        defer source.deinit();
        const id = doc.anim.data.scene.next_id;
        try @import("core").compose.importProject(doc, &source, op.name orelse projectName(op.source), op.mode, op.offset);
        if (binding) |entry| entry.id = id;
        return;
    }

    var resolved: std.json.ObjectMap = .{};
    defer resolved.deinit(a);
    try resolved.put(a, name, payload);
    const edit = try std.json.parseFromValueLeaky(Edit, a, .{ .object = resolved }, .{});
    const next_point = doc.next_id;
    const next_group = doc.anim.data.scene.next_id;
    try edit.apply(doc);
    if (edit == .ungroup) {
        var bindings = references.valueIterator();
        while (bindings.next()) |entry| {
            if (entry.kind == .group and entry.id == edit.ungroup.group) entry.id = std.math.maxInt(u32);
        }
    }
    if (binding) |entry| entry.id = if (entry.kind == .group) next_group else next_point;
}

fn oneOf(key: []const u8, names: []const []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, key, name)) return true;
    return false;
}

fn resolveReference(value: *std.json.Value, kind: ReferenceKind, references: *const std.StringHashMapUnmanaged(Reference)) !void {
    if (value.* != .string) return;
    const symbol = value.string;
    if (symbol.len < 2 or symbol[0] != '@') return error.InvalidReferenceName;
    const reference = references.get(symbol[1..]) orelse return error.UnknownReference;
    if (reference.kind != kind) return error.WrongReferenceKind;
    if (reference.id == 0 or reference.id == std.math.maxInt(u32)) return error.UnknownReference;
    value.* = .{ .integer = reference.id };
}

/// Check the result of the edit, including mirrored points and topology
/// changes that did not explicitly name a locked member.
pub fn checkLocks(before: *const Document, after: *const Document) !void {
    const scene = &before.anim.data.scene;
    for (scene.items[0..scene.count]) |g| {
        if (!g.locked or !after.anim.data.scene.flag(g.id, "locked")) continue;
        try compareLocked(before, after);
        try compareLocked(after, before);
        break;
    }
}
fn locked(doc: *const Document, id: u32) bool {
    const scene = &doc.anim.data.scene;
    return scene.flag(scene.links[doc.index(id) orelse return false].parent, "locked");
}
fn compareLocked(a: *const Document, b: *const Document) !void {
    for (a.pointSlice(), 0..) |p, i| {
        if (!locked(a, p.id)) continue;
        const j = b.index(p.id) orelse return error.GroupLocked;
        if (!std.meta.eql(p, b.points[j]) or !std.meta.eql(a.anim.object_names[i], b.anim.object_names[j])) return error.GroupLocked;
    }
    for (a.edgeSlice()) |edge| {
        if (!locked(a, edge.a)) continue;
        const j = b.edgeBetween(edge.a, edge.b) orelse return error.GroupLocked;
        if (!std.meta.eql(edge, b.edges[j])) return error.GroupLocked;
    }
    const data = &b.anim.data;
    for (a.anim.data.tracks[0..a.anim.data.track_count]) |*track| {
        if (track.kind == .weight or !locked(a, if (track.kind == .bend) track.edge[0] else track.point)) continue;
        const same = switch (track.kind) {
            .weight => unreachable,
            .bend => data.bendTrackConst(track.edge) orelse return error.GroupLocked,
            .position => &data.tracks[data.positionTrackIndex(track.point) orelse return error.GroupLocked],
        };
        if (track.interp != same.interp or !std.meta.eql(track.label, same.label) or track.key_count != same.key_count) return error.GroupLocked;
        for (track.keys(&a.anim.data), same.keys(data)) |key, other| if (!std.meta.eql(key, other)) return error.GroupLocked;
    }
}

test "nested groups preserve posed controls, mesh, local keys and the current pose when detached" {
    const core = @import("core");
    const a = std.testing.allocator;
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    const ops = [_]Edit{
        .{ .add_point = .{ .position = .{ 1, 0, 0 }, .size = @splat(0.4) } },
        .{ .add_point = .{ .position = .{ -1, 0, 0 }, .size = @splat(0.4) } },
        .{ .create_group = .{ .name = "Hat", .points = &.{1} } },
        .{ .create_group = .{ .name = "Kat", .groups = &.{1}, .points = &.{2}, .pivot = @splat(0) } },
        .{ .set_group_key = .{ .group = 2, .frame = 31, .position = .{ 0, 2, 0 }, .radians = .{ 0, 0, std.math.pi / 2.0 }, .scale = 2 } },
        .{ .set_group_key = .{ .group = 1, .frame = 31, .position = .{ 0, 0.5, 0 } } },
        .{ .set_position_key = .{ .point = 1, .frame = 31, .position = .{ 0, 0, 1 } } },
    };
    try std.testing.expect(apply(&doc, &ops) == null);
    try std.testing.expectEqual(31, doc.anim.data.clock.end);
    var player = core.playback.Player.init(a);
    defer player.deinit();
    var mesh = try core.generation.generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    const pose = (try player.poseFrame(&doc, &mesh, 1, 1, 31)).?;
    for (pose.controls[0], [_]f32{ -1, 4, 2 }) |x, y| try std.testing.expectApproxEqAbs(y, x, 1e-5);
    for (pose.controls[1]) |x| try std.testing.expectApproxEqAbs(@as(f32, 0), x, 1e-5);
    const positions = try a.dupe(core.surface.V, pose.positions);
    defer a.free(positions);
    var history = document.History.init(a);
    defer history.deinit();
    history.record(&doc);
    try (Edit{ .reparent = .{ .points = &.{1}, .parent = null, .frame = 31 } }).apply(&doc);
    try (Edit{ .ungroup = .{ .group = 2, .frame = 31 } }).apply(&doc);
    const moved = (try player.poseFrame(&doc, &mesh, 1, 2, 31)).?;
    for (positions, moved.positions) |p, q| for (p, q) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-5);
    try std.testing.expectEqual(2, doc.anim.data.used);
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expect(reopened.eql(&doc));
    try std.testing.expect(history.undo(&doc));
    try std.testing.expectEqual(2, doc.anim.data.scene.count);
    try std.testing.expect(history.redo(&doc));
    try std.testing.expect(reopened.eql(&doc));
    const glb = try core.exportFigure(a, doc);
    defer a.free(glb);
    var decoded = try core.geometry.gltf.decode(a, glb);
    defer decoded.deinit();
    try std.testing.expect(decoded.asset.animations.len == 1);
}

test "group membership follows splits, extensions and deletion and rejects cycles and locked descendants" {
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    const one = try doc.add(.{ 0, 0, 0 }, 0.2);
    const two = try doc.extend(one, .{ 1, 0, 0 });
    try (Edit{ .create_group = .{ .name = "Cane", .points = &.{two} } }).apply(&doc);
    const mid = try doc.splitBranch(0);
    const tip = try doc.extend(two, .{ 1, 0, 0 });
    try doc.delete(one);
    for ([_]u32{ mid, two, tip }) |id| try std.testing.expectEqual(1, doc.anim.data.scene.links[doc.index(id).?].parent.?);
    try (Edit{ .create_group = .{ .name = "Hand", .groups = &.{1} } }).apply(&doc);
    try (Edit{ .update_group = .{ .group = 2, .locked = true } }).apply(&doc);
    try std.testing.expectError(error.GroupLocked, (Edit{ .set_group_key = .{ .group = 1, .frame = 5 } }).apply(&doc));
    var candidate = try doc.clone();
    defer candidate.deinit();
    try std.testing.expectError(error.GroupLocked, (Edit{ .set_position_key = .{ .point = two, .frame = 5, .position = @splat(1) } }).apply(&candidate));
    try (Edit{ .update_group = .{ .group = 2, .locked = false } }).apply(&doc);
    try std.testing.expectError(error.GroupCycle, (Edit{ .reparent = .{ .groups = &.{2}, .parent = 1 } }).apply(&doc));
}

test "duplicate connected object and nested group with independent keys, shapes and history" {
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    _ = try doc.add(.{ 0, 0, 0 }, 0.2);
    _ = try doc.add(.{ 0, 1, 0 }, 0.2);
    _ = try doc.add(.{ 2, 1, 0 }, 0.2);
    try doc.connect(1, 2);
    _ = try doc.captureShape("Smile");
    try doc.move(2, .{ 0, 1.3, 0 });
    const ops = [_]Edit{
        .{ .rename_layer = .{ .point = 1, .name = "Sunny" } },
        .{ .create_group = .{ .name = "Flower", .points = &.{1} } },
        .{ .create_group = .{ .name = "Garden", .groups = &.{1} } },
        .{ .set_group_key = .{ .group = 1, .frame = 15, .scale = 1.5 } },
        .{ .set_position_key = .{ .point = 2, .frame = 8, .position = .{ 0, 1, 0 } } },
        .{ .set_bend_key = .{ .edge = .{ 1, 2 }, .frame = 7, .radians = .{ 0, 0, 1 } } },
        .{ .set_weight_key = .{ .shape = 0, .frame = 9, .weight = 0.7 } },
    };
    try std.testing.expect(apply(&doc, &ops) == null);
    var history = document.History.init(std.testing.allocator);
    defer history.deinit();
    history.record(&doc);
    try (Edit{ .duplicate = .{ .group = 2 } }).apply(&doc);
    const scene = &doc.anim.data.scene;
    try std.testing.expect(scene.count == 4 and scene.get(4).?.link.parent == 3 and scene.links[3].parent == 4);
    try std.testing.expect(scene.find(4, 15) != null and doc.point_count == 5 and doc.edge_count == 2);
    try std.testing.expect(doc.anim.data.track_count == 6 and doc.anim.shape_count == 2);
    try std.testing.expect(doc.anim.shapes[1].target.points[4].position[1] == 1 and doc.anim.shapes[1].target.points[1].position[1] == 1.3);
    try std.testing.expect(doc.anim.shapes[0].target.points[4].position[1] == 1.3);
    try std.testing.expect(history.undo(&doc) and doc.point_count == 3);
    try std.testing.expect(history.redo(&doc) and doc.point_count == 5);
    try (Edit{ .duplicate = .{ .point = 2 } }).apply(&doc);
    try std.testing.expect(doc.point_count == 7 and scene.links[5].parent == 1);
    try std.testing.expectEqualStrings("Sunny 2", doc.anim.object_names[5].text());
    try (Edit{ .remove_bend_key = .{ .edge = .{ 6, 7 }, .frame = 7 } }).apply(&doc);
    try std.testing.expect(doc.anim.data.bendTrack(.{ 1, 2 }) != null);
    const bytes = try doc.encode(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    const loaded = try Document.decode(std.testing.allocator, bytes);
    defer loaded.deinit();
    try std.testing.expect(loaded.eql(&doc));
}

test "import modes preserve destination clock, nested locks, root and isolated shape deltas" {
    const compose = @import("core").compose;
    var src: Document = .{ .symmetry = false };
    defer src.deinit();
    _ = try src.add(.{ 0, 0, 0 }, 0.2);
    _ = try src.add(.{ 0, 1, 0 }, 0.2);
    try src.connect(1, 2);
    _ = try src.captureShape("Smile");
    try src.move(2, .{ 0, 1.5, 0 });
    try std.testing.expect(apply(&src, &.{
        .{ .rename_layer = .{ .point = 1, .name = "Stem" } },
        .{ .set_animation_root = .{ .root = 2 } },
        .{ .create_group = .{ .name = "Flower", .points = &.{1} } },
        .{ .set_group_key = .{ .group = 1, .frame = 12, .scale = 1.2 } },
        .{ .set_weight_key = .{ .shape = 0, .frame = 12, .weight = 1 } },
        .{ .update_group = .{ .group = 1, .locked = true } },
    }) == null);
    var dst: Document = .{};
    defer dst.deinit();
    _ = try dst.add(.{ 1, 1, 1 }, 0.25);
    _ = try dst.captureShape("Smile");
    dst.anim.data.clock.fps = 60;
    dst.anim.data.root = 1;
    try compose.importProject(&dst, &src, "Sunny", .mesh_only, @splat(0));
    const data = &dst.anim.data;
    try std.testing.expect(data.track_count == 0 and data.scene.key_count == 0 and dst.anim.shape_count == 1);
    try std.testing.expect(data.scene.get(2).?.locked and data.scene.get(2).?.link.parent == 1);
    try compose.importProject(&dst, &src, "Sunny", .mesh_and_timeline, .{ 3, 0, 0 });
    try std.testing.expectEqualStrings("Sunny 2", data.scene.get(3).?.name.text());
    try std.testing.expect(data.clock.fps == 60 and data.root == 1 and data.clock.end == 12);
    try std.testing.expect(data.scene.find(4, 12) != null and data.weightTrack(1) != null);
    try std.testing.expect(dst.points[dst.index(4).?].position[1] == 1.5);
    try std.testing.expectEqualStrings("Stem", dst.anim.object_names[dst.index(4).?].text());
    try std.testing.expectEqual(@as(Vec3, .{ 3, 1, 0 }), dst.anim.shapes[1].target.points[dst.index(4).?].position);
    try std.testing.expectEqual(@as(Vec3, .{ 3, 1.5, 0 }), dst.anim.shapes[0].target.points[dst.index(4).?].position);
    try std.testing.expectError(error.GroupLocked, compose.duplicate(&dst, .{ .group = 4 }));
    try std.testing.expectError(error.InvalidSelection, compose.duplicate(&dst, .{ .point = 1, .group = 1 }));
    try std.testing.expectError(error.InvalidSelection, compose.duplicate(&dst, .{}));
}

test "patch edits move rest pivots without extra joints and survive history" {
    const a = std.testing.allocator;
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    var controls: [16]Vec3 = undefined;
    for (&controls, 0..) |*p, i| p.* = .{ @floatFromInt(i % 4), 0, @floatFromInt(i / 4) };
    try (Edit{ .surface_create = .{ .columns = 4, .rows = 4, .controls = &controls, .steps = 8 } }).apply(&doc);
    _ = try doc.add(.{ 0, 0, 0 }, 0.1);
    try (Edit{ .create_group = .{ .points = &.{2}, .name = "Fern" } }).apply(&doc);
    try (Edit{ .surface_attach = .{ .group = 1, .point = 1, .uv = .{ 0.5, 0.5 }, .offset = 0.25 } }).apply(&doc);
    var history = document.History.init(a);
    defer history.deinit();
    history.record(&doc);
    for (&controls) |*p| p[1] = 2;
    try (Edit{ .surface_update = .{ .point = 1, .controls = &controls, .steps = 16 } }).apply(&doc);
    try std.testing.expectEqual(Vec3{ 1.5, 2.25, 1.5 }, doc.points[1].position);
    try std.testing.expectEqual(@as(usize, 2), doc.point_count);
    try std.testing.expect(history.undo(&doc));
    try std.testing.expectEqual(@as(f32, 0.25), doc.points[1].position[1]);
    try std.testing.expect(history.redo(&doc));
    const encoded = try doc.encode(a);
    defer a.free(encoded);
    var reopened = try Document.decode(a, encoded);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
    try (Edit{ .surface_detach = .{ .group = 1 } }).apply(&reopened);
    try reopened.move(1, .{ 0, 1, 0 });
    try std.testing.expectEqual(@as(f32, 2.25), reopened.points[1].position[1]);
    try reopened.delete(1);
    try std.testing.expectEqual(@as(usize, 0), reopened.patches.len);
}

test "animated lattice and tilted attachment agree at a subframe after reopening" {
    const core = @import("core");
    const a = std.testing.allocator;
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    var net: [16]Vec3 = undefined;
    for (&net, 0..) |*v, i| v.* = .{ @as(f32, @floatFromInt(i % 4)) - 1, 0, @as(f32, @floatFromInt(i / 4)) - 1 };
    try (Edit{ .surface_create = .{ .columns = 4, .rows = 4, .steps = 2, .controls = &net } }).apply(&doc);
    try (Edit{ .surface_key = .{ .point = 1, .frame = 1, .controls = &net } }).apply(&doc);
    for (&net) |*v| v[1] = 2 * v[0] + 2;
    try (Edit{ .surface_key = .{ .point = 1, .frame = 10, .controls = &net } }).apply(&doc);
    _ = try doc.add(.{ 0, 1, 0 }, 0.1);
    try (Edit{ .create_group = .{ .points = &.{2}, .name = "Grass", .pivot = .{ 0, 0, 0 } } }).apply(&doc);
    try (Edit{ .surface_attach = .{ .point = 1, .group = 1, .uv = .{ 0.5, 0.5 }, .align_normal = true } }).apply(&doc);
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    var loaded = try Document.decode(a, bytes);
    defer loaded.deinit();
    try std.testing.expect(doc.eql(&loaded));
    try std.testing.expectEqual(10, loaded.anim.data.clock.end);
    var mesh = try core.generation.generate(a, .{ .document = loaded });
    defer mesh.deinit(a);
    var player = core.playback.Player.init(a);
    defer player.deinit();
    const pose = (try player.poseFrame(&loaded, &mesh, 1, 1, 5.5)).?;
    const mid = mesh.positions.len - 5;
    const center = Vec3{ 0.5, 1.5, 0.5 };
    const normal = Vec3{ -0.70710678, 0.70710678, 0 };
    for (0..3) |i| {
        try std.testing.expectApproxEqAbs(center[i], pose.positions[mid][i], 0.00001);
        try std.testing.expectApproxEqAbs(normal[i], pose.normals[mid][i], 0.00001);
        try std.testing.expectApproxEqAbs(center[i] + normal[i], pose.controls[1][i], 0.00001);
    }
    const glb = try core.exportGlb(a, loaded);
    defer a.free(glb);
    var exported = try core.geometry.gltf.decode(a, glb);
    defer exported.deinit();
    var checked = false;
    for (exported.asset.animations[0].channels) |channel| {
        if (channel.target != 1 or channel.kind != .rotation) continue;
        try std.testing.expectEqual(10, channel.keys.len);
        for (channel.keys, 1..) |key, f| {
            const sample = try document.patches_api.sampleAt(&loaded, .{ .point = 1, .uv = .{ 0.5, 0.5 } }, @floatFromInt(f));
            const rot = try core.geometry.animation.matrix(.{ .rotation = key.rotation.? });
            const up = try core.geometry.math.point(rot, .{ 0, 1, 0 });
            for (up, sample.normal) |x, y| try std.testing.expectApproxEqAbs(x, y, 0.00001);
        }
        checked = true;
    }
    try std.testing.expect(checked);
    try (Edit{ .surface_unkey = .{ .point = 1, .frame = 10 } }).apply(&loaded);
    try std.testing.expectEqual(1, loaded.anim.data.clock.end);
}
