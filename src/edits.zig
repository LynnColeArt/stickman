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
            const root = doc.objectRoots()[slot];
            doc.anim.object_names[doc.index(root).?] = name;
        } else if (op.edge) |edge| {
            const track = doc.anim.data.bendTrack(edge) orelse return error.InvalidTrack;
            track.label = name;
        } else {
            const track = doc.anim.data.weightTrack(op.shape.?) orelse return error.InvalidTrack;
            track.label = name;
        }
    }
};

pub const Edit = union(enum) {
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
        switch (edit) {
            .rename_layer => |op| try op.apply(doc),
            .add_point => |op| {
                const id = try doc.add(op.position, op.size[1] / 2);
                try doc.dimensions(id, op.size);
            },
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
                doc.edge_count -= 1;
                @memmove(doc.edges[edge..doc.edge_count], doc.edges[edge + 1 .. doc.edge_count + 1]);
                doc.pruneAnimation();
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
                const at = doc.anim.data.weightTrack(op.shape) orelse blk: {
                    if (doc.anim.data.track_count == anim.max_tracks) return error.TrackLimit;
                    doc.anim.data.tracks[doc.anim.data.track_count] = .{ .kind = .weight, .shape = op.shape };
                    doc.anim.data.track_count += 1;
                    break :blk &doc.anim.data.tracks[doc.anim.data.track_count - 1];
                };
                try at.setKey(.{ .frame = op.frame, .value = .{ .weight = op.weight } });
                doc.anim.data.fixup();
            },
            .remove_weight_key => |op| {
                if (op.shape >= doc.anim.shape_count) return error.InvalidShape;
                if (doc.anim.data.weightTrackIndex(op.shape)) |index| {
                    _ = doc.anim.data.removeTrackKey(index, op.frame);
                }
            },
        }
        try doc.validate();
    }
};

/// True when every operation touches animation state only (section 9 of the
/// design). The UI classifies commits by animation state equality, which
/// covers direct-mutation drag paths too; this answers the same question for
/// explicit operation batches.
pub fn animationOnly(operations: []const Edit) bool {
    for (operations) |op| switch (op) {
        .rename_layer => {},
        .set_frame_rate, .set_loop, .set_export_range, .set_position_key, .remove_position_key, .set_animation_root, .set_bend_key, .remove_bend_key, .capture_shape, .delete_shape, .set_weight_key, .remove_weight_key => {},
        else => return false,
    };
    return true;
}

test "layer names follow object IDs across deletion and never create position keys" {
    const a = std.testing.allocator;
    var doc: Document = .{};
    const first = try doc.add(.{ 0, 0, 0 }, 0.2);
    const second = try doc.add(.{ 1, 0, 0 }, 0.2);
    const name = "  Blue 🪼  ";
    try (Edit{ .rename_layer = .{ .point = second, .name = name } }).apply(&doc);
    try doc.delete(first);
    _ = try doc.add(.{ 2, 0, 0 }, 0.2);
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const reopened = try Document.decode(a, bytes);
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
    try std.testing.expectEqual(@as(u32, 6), doc.anim.data.tracks[0].keys[0].frame);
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
