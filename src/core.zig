pub const document = @import("document.zig");
pub const compose = @import("compose.zig");
pub const color = @import("color.zig");
pub const surface = @import("surface.zig");
pub const generation = @import("generation.zig");
pub const animation = @import("anim.zig");
pub const playback = @import("playback.zig");
pub const frame_timeline = @import("frame_timeline.zig");
pub const rig = @import("rig.zig");
pub const rig_weights = @import("rig_weights.zig");
pub const demos = @import("demos.zig");
pub const geometry = @import("geometry");
const std = @import("std");

fn clipFrames(data: *const animation.Data, track: *const animation.Track, range: animation.Loop, frames: []u32) []const u32 {
    frames[0] = range.first;
    var count: usize = 1;
    for (track.keys(data)) |key| {
        if (key.frame > range.first and key.frame < range.last) {
            frames[count] = key.frame;
            count += 1;
        }
    }
    if (range.last > range.first) {
        frames[count] = range.last;
        count += 1;
    }
    return frames[0..count];
}

fn appendBendSample(data: *const animation.Data, a: std.mem.Allocator, keys: *std.ArrayList(geometry.gltf.ChannelKey), track: *const animation.Track, rest: geometry.math.Mat4, frame: f64, origin: f64, fps: f64) !void {
    const bend = try track.sampleBend(data, frame);
    const delta = try playback.eulerDelta(.{ bend[0], bend[1], bend[2] });
    const rotation = geometry.math.rotationQuaternion(geometry.math.mul(rest, delta));
    try keys.append(a, .{ .seconds = (frame - origin) / fps, .rotation = rotation });
}

/// Rebase to the export range start and preserve interpolated boundary poses.
fn bendChannelKeys(data: *const animation.Data, a: std.mem.Allocator, track: *const animation.Track, rest: geometry.math.Mat4, frames: []const u32, fps: f64) ![]geometry.gltf.ChannelKey {
    var keys: std.ArrayList(geometry.gltf.ChannelKey) = .empty;
    errdefer keys.deinit(a);
    const origin: f64 = @floatFromInt(frames[0]);
    try appendBendSample(data, a, &keys, track, rest, origin, origin, fps);
    for (frames[0 .. frames.len - 1], frames[1..]) |start, end| {
        const first: f64 = @floatFromInt(start);
        const last: f64 = @floatFromInt(end);
        const from = try track.sampleBend(data, first);
        const to = try track.sampleBend(data, last);
        var travel: f64 = 0;
        var moving_axes: usize = 0;
        for (from, to) |x, y| {
            if (x == y) continue;
            travel += @abs(@as(f64, y) - x);
            moving_axes += 1;
        }
        const step: f64 = if (moving_axes > 1) 0.125 else std.math.pi / 2.0;
        const segments: usize = @max(1, @as(usize, @intFromFloat(@ceil(travel / step))));
        for (1..segments) |i| {
            const fraction = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(segments));
            try appendBendSample(data, a, &keys, track, rest, first + (last - first) * fraction, origin, fps);
        }
        try appendBendSample(data, a, &keys, track, rest, last, origin, fps);
    }
    return keys.toOwnedSlice(a);
}

/// Export the figure as glTF 2.0 with a derived skin, morph targets and any
/// animation the document carries. Boneless, shapeless documents fall back
/// to the static mesh profile.
pub fn exportFigure(a: std.mem.Allocator, doc: document.Document) ![]u8 {
    return (try exportTo(a, doc, null)).?;
}

/// Large mesh buffers should return to the OS between export phases.
/// Keep the application allocator for debug diagnostics and single-thread builds.
pub fn fileExportAllocator(default: std.mem.Allocator) std.mem.Allocator {
    const builtin = @import("builtin");
    if (builtin.mode == .Debug or builtin.single_threaded) return default;
    return std.heap.smp_allocator;
}

/// Keep partial GLBs private until every chunk has reached the file.
pub fn exportGlbFile(a: std.mem.Allocator, io: std.Io, doc: document.Document, path: []const u8, overwrite: bool) !void {
    var staged = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = overwrite, .permissions = .default_file });
    defer staged.deinit(io);
    var buffer: [64 * 1024]u8 = undefined;
    var file = staged.file.writer(io, &buffer);
    _ = exportTo(a, doc, &file.interface) catch |err| return file.err orelse err;
    file.interface.flush() catch |err| return file.err orelse err;
    if (overwrite) try staged.replace(io) else try staged.link(io);
}

fn emitGlb(a: std.mem.Allocator, out: ?*std.Io.Writer, asset: geometry.gltf.Asset) !?[]u8 {
    if (out) |sink| {
        try geometry.gltf.writeIndexedGlb(a, asset, sink);
        return null;
    }
    return try geometry.gltf.encodeIndexedGlb(a, asset);
}

fn exportTo(a: std.mem.Allocator, doc: document.Document, destination: ?*std.Io.Writer) !?[]u8 {
    var mesh = try generation.generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    var derived = try rig.derive(a, &doc);
    defer derived.deinit();
    if (derived.boneCount() == 0 and doc.anim.shape_count == 0 and !document.patches_api.animated(&doc)) {
        return exportStatic(a, mesh, destination);
    }
    const range = doc.anim.data.exportRange();
    const root_position = doc.points[doc.index(derived.root_point).?].position;
    const offsets = try a.alloc(u32, mesh.indices.len / 3 + 1);
    defer a.free(offsets);
    for (offsets, 0..) |*offset, i| offset.* = @intCast(i * 3);
    const names = try a.alloc([]const u8, derived.boneCount());
    defer a.free(names);
    const name_buffers = try a.alloc([80]u8, derived.boneCount());
    defer a.free(name_buffers);
    for (derived.bones, 0..) |bone, i| {
        names[i] = if (bone.group) |id| doc.anim.data.scene.get(id).?.name.text() else if (bone.edge == null)
            std.fmt.bufPrintSentinel(&name_buffers[i], "object-{d}", .{bone.layer}, 0) catch unreachable
        else
            std.fmt.bufPrintSentinel(&name_buffers[i], "b{d}.{d}", .{ bone.from, bone.to }, 0) catch unreachable;
    }

    // The profile demands one root joint, but a branch tree has as many
    // roots as its root joint has outgoing branches. The export adds one
    // virtual root at that point; its rotations never animate, so rigid
    // leftovers attached to it stay exactly where the generator put them.
    var exported_group_names: []const []const u8 = &.{};
    const export_weights = if (derived.boneCount() != 0) try exportWeights(a, &mesh, &derived, &doc) else &.{};
    defer a.free(export_weights);

    var animation_memory = std.heap.ArenaAllocator.init(a);
    defer animation_memory.deinit();
    const animations_allocator = animation_memory.allocator();
    const surface_frames = try surfaceFrames(animations_allocator, &doc, range);
    // Regular meshes append patches in document order. Only retain the suffix
    // beginning with the first animated patch across the exported clip.
    const surface_start = for (doc.patches, 0..) |patch, i| {
        if (patch.keys != null) break mesh.sources[doc.point_count + doc.edge_count + i].first_vertex;
    } else mesh.positions.len;
    if (surface_frames.len > 4096 or surface_frames.len > (512 * 1024 * 1024) / (2 * @sizeOf(surface.V) * @max(1, mesh.positions.len - surface_start))) return error.SurfaceExportTooLarge;
    const shapes = try animations_allocator.alloc(geometry.gltf.Shape, doc.anim.shape_count + surface_frames.len);
    const shape_weights = try animations_allocator.alloc(f32, shapes.len);
    var baked: usize = 0;
    defer for (shapes[0..baked]) |shape| a.free(shape.deltas);
    for (shapes[0..doc.anim.shape_count], 0..) |*shape, i| {
        shape_weights[i] = defaultShapeWeight(&doc, i, range.first);
        shape.* = .{ .name = shapeName(&doc, i), .deltas = try playback.bakeShape(a, &doc, &mesh, i) };
        baked += 1;
    }
    const channels = try animations_allocator.alloc(geometry.gltf.Channel, doc.anim.data.track_count + derived.boneCount() * 3 + surface_frames.len);
    const fps: f64 = @floatFromInt(@max(1, doc.anim.data.clock.fps));
    for (surface_frames, 0..) |frame, i| {
        const slot = doc.anim.shape_count + i;
        shapes[slot] = try surfaceShape(animations_allocator, &doc, &mesh, surface_start, frame);
        shape_weights[slot] = if (i == 0) 1 else 0;
        // Piecewise linear hat functions need at most three samples per
        // slot. Scoundrill merges their times with existing shape tracks.
        const first = i -| 1;
        const knots = surface_frames[first..@min(i + 2, surface_frames.len)];
        const keys = try animations_allocator.alloc(geometry.gltf.ChannelKey, knots.len);
        for (knots, keys) |f, *key| key.* = .{ .seconds = @as(f64, @floatFromInt(f - range.first)) / fps, .weight = if (f == frame) 1 else 0 };
        channels[i] = .{ .target = 0, .kind = .weights, .slot = @intCast(slot), .keys = keys };
    }
    var channel_count: usize = surface_frames.len;
    var follow_budget: usize = 1_000_000;
    for (derived.bones, 0..) |bone, index| {
        if (bone.edge != null) continue;
        if (bone.group) |id| {
            const scene = &doc.anim.data.scene;
            const group = scene.get(id).?;
            const tilted = if (group.attachment) |link| link.align_normal orelse false else false;
            if (group.link.bind == null and !tilted and movingPatch(&doc, id) == null) {
                for (scene.keys[0..scene.key_count]) |key| {
                    if (key.group == id) break;
                } else continue;
            }
        }
        if (bone.group == null and doc.anim.data.scene.links[doc.index(bone.from).?].bind == null) continue;
        try transformChannels(animations_allocator, &follow_budget, &doc, &derived, index, root_position, range, fps, channels[channel_count..][0..3]);
        channel_count += 3;
    }
    for (doc.anim.data.tracks[0..doc.anim.data.track_count]) |*track| {
        if (track.key_count == 0) continue;
        if (track.kind == .position and doc.anim.data.scene.links[doc.index(track.point).?].bind != null) continue;
        if (track.interp != .linear) return error.UnsupportedGltfInterpolation;
        const frame_memory = try a.alloc(u32, track.key_count + 2);
        defer a.free(frame_memory);
        const frames = clipFrames(&doc.anim.data, track, range, frame_memory);
        channels[channel_count] = switch (track.kind) {
            .bend => blk: {
                const bone = boneForTrack(&derived, track.edge) orelse continue;
                break :blk .{
                    .target = @intCast(bone + 1),
                    .kind = .rotation,
                    .keys = try bendChannelKeys(&doc.anim.data, animations_allocator, track, derived.rest_local[bone], frames, fps),
                };
            },
            .position => blk: {
                const bone = for (derived.bones, 0..) |joint, index| {
                    if (joint.edge == null and joint.from == track.point) break index;
                } else return error.InvalidTrack;
                const rest_position = surface.sub(derived.bones[bone].from_pos, if (derived.parents[bone]) |at| derived.bones[at].from_pos else root_position);
                const keys = try animations_allocator.alloc(geometry.gltf.ChannelKey, frames.len);
                for (frames, keys) |frame, *out| {
                    const relative: f64 = @floatFromInt(frame - range.first);
                    const delta = try track.samplePosition(&doc.anim.data, @floatFromInt(frame));
                    out.* = .{ .seconds = relative / fps, .translation = surface.add(rest_position, delta) };
                }
                break :blk .{ .target = @intCast(bone + 1), .kind = .translation, .keys = keys };
            },
            .weight => blk: {
                if (track.shape >= doc.anim.shape_count) return error.InvalidShapeSize;
                const keys = try animations_allocator.alloc(geometry.gltf.ChannelKey, frames.len);
                for (frames, keys) |frame, *out| {
                    const relative: f64 = @floatFromInt(frame - range.first);
                    out.* = .{ .seconds = relative / fps, .weight = try track.sampleWeight(&doc.anim.data, @floatFromInt(frame)) };
                }
                break :blk .{ .target = 0, .kind = .weights, .slot = @intCast(track.shape), .keys = keys };
            },
        };
        channel_count += 1;
    }
    const clip: [1]geometry.gltf.Animation = .{.{ .name = "Stick Man", .channels = channels[0..channel_count] }};
    var skeleton: ?geometry.gltf.Skeleton = null;
    var skeleton_parents: []?u32 = &.{};
    defer if (skeleton_parents.len != 0) a.free(skeleton_parents);
    var skeleton_rest: []geometry.math.Mat4 = &.{};
    defer if (skeleton_rest.len != 0) a.free(skeleton_rest);
    var group_names: [][]const u8 = &.{};
    defer if (group_names.len != 0) a.free(group_names);
    if (derived.boneCount() != 0) {
        const bone_count = derived.boneCount();
        skeleton_parents = try a.alloc(?u32, bone_count + 1);
        skeleton_rest = try a.alloc(geometry.math.Mat4, bone_count + 1);
        skeleton_parents[0] = null;
        skeleton_rest[0] = try geometry.math.translation(.{ @floatCast(root_position[0]), @floatCast(root_position[1]), @floatCast(root_position[2]) });
        const inverse_root = try geometry.math.inverse(skeleton_rest[0]);
        for (derived.parents, 0..) |parent, i| {
            skeleton_parents[i + 1] = if (parent) |p| p + 1 else 0;
            // The native top-level branch frames are already in world space.
            // Express them relative to the synthetic glTF root.
            skeleton_rest[i + 1] = if (parent == null)
                geometry.math.mul(inverse_root, derived.rest_local[i])
            else
                derived.rest_local[i];
        }
        group_names = try a.alloc([]const u8, bone_count + 1);
        group_names[0] = "root";
        for (names, 0..) |name, i| group_names[i + 1] = name;
        skeleton = .{ .parents = skeleton_parents, .rest_local = skeleton_rest, .root = 0, .name = "figure", .inverse_bind = null };
        exported_group_names = group_names;
    }
    return emitGlb(a, destination, .{
        .name = "Stick Man",
        .color_attribute = "object-color",
        .mesh = .{
            .positions = mesh.positions,
            .normal_coordinates = mesh.normals,
            .face_offsets = offsets,
            .corner_vertices = mesh.indices,
            .attributes = &.{.{ .name = "object-color", .domain = .point, .data = .{ .color4 = mesh.colors } }},
            .group_names = exported_group_names,
            .weights = export_weights,
        },
        .shapes = shapes,
        .shape_weights = shape_weights,
        .skeleton = if (derived.boneCount() != 0) skeleton else null,
        .animations = if (channel_count != 0) &clip else &.{},
    });
}

fn exportWeights(a: std.mem.Allocator, mesh: *const surface.Mesh, derived: *const rig.Rig, doc: *const document.Document) ![]geometry.Influence {
    var weights = try rig_weights.auto(a, mesh, derived, doc);
    errdefer a.free(weights);
    const covered = try a.alloc(bool, mesh.positions.len);
    defer a.free(covered);
    @memset(covered, false);
    for (weights) |*influence| {
        covered[influence.vertex] = true;
        influence.group += 1;
    }
    const old = weights.len;
    const missing = std.mem.countScalar(bool, covered, false);
    if (missing != 0) {
        weights = try a.realloc(weights, old + missing);
        var cursor = old;
        for (covered, 0..) |yes, i| if (!yes) {
            weights[cursor] = .{ .vertex = @intCast(i), .group = 0, .weight = 1 };
            cursor += 1;
        };
    }
    return weights;
}

fn movingPatch(doc: *const document.Document, id: u32) ?document.patches_api.Patch {
    const link = doc.anim.data.scene.get(id).?.attachment orelse return null;
    const patch = document.patches_api.find(doc, link.point) orelse return null;
    return if (patch.keys != null) patch.* else null;
}

// B-spline evaluation is linear in the controls. The union of all lattice
// breakpoints therefore reproduces every surface position throughout the clip.
fn surfaceFrames(a: std.mem.Allocator, doc: *const document.Document, range: animation.Loop) ![]const u32 {
    if (!document.patches_api.animated(doc)) return &.{};
    var times: std.ArrayList(u32) = .empty;
    try times.append(a, range.first);
    for (doc.patches) |patch| {
        for (patch.keys orelse &.{}) |key| {
            if (key.frame > range.first and key.frame < range.last) try times.append(a, key.frame);
        }
    }
    if (range.last != range.first) try times.append(a, range.last);
    std.mem.sort(u32, times.items, {}, std.sort.asc(u32));
    var n: usize = 0;
    for (times.items) |t| {
        if (n != 0 and times.items[n - 1] == t) continue;
        times.items[n] = t;
        n += 1;
    }
    return times.items[0..n];
}
fn surfaceShape(a: std.mem.Allocator, doc: *const document.Document, mesh: *const surface.Mesh, first: usize, frame: u32) !geometry.gltf.Shape {
    const xyz = try a.dupe(surface.V, mesh.positions[first..]);
    const normals = try a.dupe(surface.V, mesh.normals[first..]);
    try playback.sampleSurfaces(doc, mesh, @floatFromInt(frame), xyz, normals);
    for (xyz, mesh.positions[first..]) |*v, base| v.* = surface.sub(v.*, base);
    for (normals, mesh.normals[first..]) |*v, base| v.* = surface.sub(v.*, base);
    return .{ .first_vertex = first, .name = try std.fmt.allocPrint(a, "Surface frame {d}", .{frame}), .deltas = xyz, .normal_deltas = normals };
}

fn shapeName(doc: *const document.Document, index: usize) []const u8 {
    const shape = &doc.anim.shapes[index];
    return shape.name[0..shape.name_len];
}

fn defaultShapeWeight(doc: *const document.Document, shape: usize, frame: u32) f32 {
    for (doc.anim.data.tracks[0..doc.anim.data.track_count]) |*track| {
        if (track.kind != .weight or track.shape != shape or track.key_count == 0) continue;
        return track.sampleWeight(&doc.anim.data, @floatFromInt(frame)) catch 0;
    }
    return 0;
}

fn boneForTrack(skeleton: *const rig.Rig, edge: [2]u32) ?usize {
    for (skeleton.bones, 0..) |bone, i| {
        if ((bone.from == edge[0] and bone.to == edge[1]) or (bone.from == edge[1] and bone.to == edge[0])) return i;
    }
    return null;
}

/// Static profile export with no skin information.
fn exportStatic(a: std.mem.Allocator, mesh: surface.Mesh, out: ?*std.Io.Writer) !?[]u8 {
    const offsets = try a.alloc(u32, mesh.indices.len / 3 + 1);
    defer a.free(offsets);
    for (offsets, 0..) |*offset, i| offset.* = @intCast(i * 3);
    return emitGlb(a, out, .{ .name = "Stick Man", .color_attribute = "object-color", .mesh = .{ .positions = mesh.positions, .normal_coordinates = mesh.normals, .face_offsets = offsets, .corner_vertices = mesh.indices, .attributes = &.{.{ .name = "object-color", .domain = .point, .data = .{ .color4 = mesh.colors } }} } });
}

pub fn exportGlb(a: std.mem.Allocator, doc: document.Document) ![]u8 {
    return exportFigure(a, doc);
}

test "GLB admits a branching figure and preserves generated positions" {
    const a = std.testing.allocator;
    var doc = document.Document.figure();
    defer doc.deinit();
    doc.generation.cell_size = 0.12;
    const bytes = try exportGlb(a, doc);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("glTF", bytes[0..4]);
    var decoded = try geometry.gltf.decode(a, bytes);
    defer decoded.deinit();
    try decoded.asset.mesh.validate();
    try std.testing.expect(decoded.asset.mesh.faceCount() > 1000);
}
test {
    std.testing.refAllDecls(document);
    std.testing.refAllDecls(surface);
    std.testing.refAllDecls(generation);
    _ = @import("frame_timeline.zig");
    _ = @import("anim.zig");
    _ = @import("rig.zig");
    _ = @import("rig_weights.zig");
    _ = @import("playback.zig");
}

test "object color attribute is preserved by ordinary and fused GLB roundtrips" {
    const a = std.testing.allocator;
    for ([_]document.Mode{ .ordinary, .fused }) |mode| {
        var doc: document.Document = .{ .symmetry = false, .generation = .{ .mode = mode, .cell_size = 0.12 } };
        defer doc.deinit();
        const one = try doc.add(.{ -0.8, 0, 0 }, 0.4);
        const two = try doc.add(.{ 0.8, 0, 0 }, 0.4);
        try doc.setObjectColor(one, .{ 0.15, 0.55, 0.95 });
        try doc.setObjectColor(two, .{ 0.95, 0.68, 0.15 });
        const bytes = try exportGlb(a, doc);
        defer a.free(bytes);
        var decoded = try geometry.gltf.decode(a, bytes);
        defer decoded.deinit();
        try std.testing.expectEqualStrings("object-color", decoded.asset.color_attribute.?);
        var blue = false;
        var gold = false;
        for (decoded.asset.mesh.attributes) |layer| if (std.mem.eql(u8, layer.name, "object-color")) {
            for (layer.data.color4) |tint| {
                blue = blue or @abs(tint[2] - color.toLinear(0.95)) < 1e-6;
                gold = gold or @abs(tint[0] - color.toLinear(0.95)) < 1e-6;
            }
        };
        try std.testing.expect(blue and gold);
    }
}
fn colorAllocationProbe(a: std.mem.Allocator) !void {
    var doc: document.Document = .{ .segments = 6, .rings = 4, .generation = .{ .mode = .ordinary } };
    defer doc.deinit();
    const center = try doc.add(.{ 0, 0, 0 }, 0.3);
    for ([_]document.Vec3{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |position| try doc.connect(center, try doc.add(position, 0.12));
    var mesh = try generation.generate(a, .{ .document = doc });
    defer mesh.deinit(a);
}
test "ordinary color allocation failures release the generated mesh" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, colorAllocationProbe, .{});
}

test "animated export round trips with skin and channels" {
    var doc = document.Document.figure();
    defer doc.deinit();
    var a = std.testing.allocator;
    const edge = doc.edges[0];
    _ = try doc.anim.data.setBendKey(.{ edge.a, edge.b }, 1, .{ 0, 0, 0 });
    _ = try doc.anim.data.setBendKey(.{ edge.a, edge.b }, 12, .{ 0, 0.4, 0 });
    _ = try doc.captureShape("nods");
    const bytes = try exportFigure(a, doc);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("glTF", bytes[0..4]);
    var decoded = try geometry.gltf.decode(a, bytes);
    defer decoded.deinit();
    try decoded.asset.mesh.validate();
    try std.testing.expectEqual(@as(usize, 1), decoded.asset.shapes.len);
}

test "boneless documents keep the static export profile" {
    var doc: document.Document = .{ .symmetry = false };
    defer doc.deinit();
    _ = try doc.add(.{ 0, 0, 0 }, 0.3);
    var a = std.testing.allocator;
    const bytes = try exportFigure(a, doc);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("glTF", bytes[0..4]);
    var decoded = try geometry.gltf.decode(a, bytes);
    defer decoded.deinit();
    try std.testing.expect(decoded.asset.skeleton == null);
}

test "animated GLB holds the final pose through the default forty-frame export" {
    var doc = document.Document.figure();
    defer doc.deinit();
    const edge = doc.edges[0];
    _ = try doc.anim.data.setBendKey(.{ edge.a, edge.b }, 1, .{ 0, 0, 0 });
    _ = try doc.anim.data.setBendKey(.{ edge.a, edge.b }, 13, .{ 0, 0.3, 0 });
    var a = std.testing.allocator;
    const bytes = try exportFigure(a, doc);
    defer a.free(bytes);
    var decoded = try geometry.gltf.decode(a, bytes);
    defer decoded.deinit();
    const channel = decoded.asset.animations[0].channels[0];
    try std.testing.expectEqual(geometry.gltf.ChannelKind.rotation, channel.kind);
    try std.testing.expectEqual(@as(f64, 0), channel.keys[0].seconds);
    try std.testing.expectApproxEqAbs(@as(f64, 39.0 / 30.0), channel.keys[channel.keys.len - 1].seconds, 1e-7);
    try decoded.asset.mesh.validate();

    doc.anim.data.export_full = true;
    const project = try doc.encode(a);
    defer a.free(project);
    const reopened = try document.Document.decode(a, project);
    defer reopened.deinit();
    try std.testing.expect(reopened.anim.data.export_full);
    const full_clip = try exportGlb(a, reopened);
    defer a.free(full_clip);
    var full = try geometry.gltf.decode(a, full_clip);
    defer full.deinit();
    const keys = full.asset.animations[0].channels[0].keys;
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), keys[keys.len - 1].seconds, 1e-7);
}

test "object layers beyond the old point and bone limits animate and export independently" {
    const a = std.testing.allocator;
    var doc: document.Document = .{ .symmetry = false, .segments = 8, .rings = 6 };
    defer doc.deinit();
    const layers = 192;
    for (0..layers) |i| {
        const x = @as(f32, @floatFromInt(i)) * 0.5;
        const point = try doc.add(.{ x, 0, 0 }, 0.15);
        try doc.anim.data.setPositionKey(point, 2_000_001, .{ 0, x, 0 });
    }
    doc.anim.data.export_range = .{ .first = 1_000_001, .last = 1_500_001 };
    const project = try doc.encode(a);
    defer a.free(project);
    const loaded = try document.Document.decode(a, project);
    defer loaded.deinit();
    try std.testing.expect(doc.eql(&loaded));
    const bytes = try exportGlb(a, loaded);
    defer a.free(bytes);
    var decoded = try geometry.gltf.decode(a, bytes);
    defer decoded.deinit();
    const channels = decoded.asset.animations[0].channels;
    try std.testing.expectEqual(layers, channels.len);
    for (channels, 0..) |channel, i| {
        const y = @as(f32, @floatFromInt(i)) * 0.5;
        try std.testing.expectEqual(.translation, channel.kind);
        try std.testing.expectEqual(@as(usize, 2), channel.keys.len);
        try std.testing.expectEqual(@as(f64, 0), channel.keys[0].seconds);
        try std.testing.expectApproxEqAbs(@as(f64, 500_000.0 / 30.0), channel.keys[1].seconds, 0.002);
        try std.testing.expectApproxEqAbs(y * 0.5, channel.keys[0].translation.?[1], 1e-5);
        try std.testing.expectApproxEqAbs(y * 0.75, channel.keys[1].translation.?[1], 1e-5);
    }

    var mesh = try generation.generate(a, .{ .document = loaded });
    defer mesh.deinit(a);
    var player = playback.Player.init(a);
    defer player.deinit();
    const posed = (try player.poseFrame(&loaded, &mesh, 1, 1, 1_000_001)).?;
    for (loaded.pointSlice(), 0..) |point, i| {
        try std.testing.expectApproxEqAbs(point.position[0], posed.controls[i][0], 1e-5);
        try std.testing.expectApproxEqAbs(point.position[0] * 0.5, posed.controls[i][1], 1e-5);
    }
}

/// Emit local TRS, including static attachment offsets, against the same
/// unposed inverse bind matrices as the viewport. Subdivide large rotations
/// so shortest-path quaternion interpolation preserves full spins.
fn transformChannels(a: std.mem.Allocator, follow_budget: *usize, doc: *const document.Document, skeleton: *const rig.Rig, index: usize, root: surface.V, range: animation.Loop, fps: f64, channels: *[3]geometry.gltf.Channel) !void {
    const scene = &doc.anim.data.scene;
    const bone = skeleton.bones[index];
    const count = if (bone.group) |id| blk: {
        var total: usize = 0;
        for (scene.keys[0..scene.key_count]) |key| {
            if (key.group == id) total += 1;
        }
        break :blk total;
    } else if (doc.anim.data.positionTrackIndex(bone.from)) |at| doc.anim.data.tracks[at].key_count else 0;
    const moving = if (bone.group) |id| movingPatch(doc, id) else null;
    const keys: []const document.patches_api.Key = if (moving) |patch| patch.keys.? else &.{};
    const frames = try a.alloc(u32, count + 2 + keys.len);
    frames[0] = range.first;
    var n: usize = 1;
    if (bone.group) |id| {
        for (scene.keys[0..scene.key_count]) |key| {
            if (key.group == id and key.frame > range.first and key.frame < range.last) {
                frames[n] = key.frame;
                n += 1;
            }
        }
        for (keys) |key| {
            if (key.frame > range.first and key.frame < range.last) {
                frames[n] = key.frame;
                n += 1;
            }
        }
        std.mem.sort(u32, frames[0..n], {}, std.sort.asc(u32));
        var unique: usize = 1;
        for (frames[1..n]) |f| {
            if (f == frames[unique - 1]) continue;
            frames[unique] = f;
            unique += 1;
        }
        n = unique;
    } else if (doc.anim.data.positionTrackIndex(bone.from)) |at| {
        const track = &doc.anim.data.tracks[at];
        if (track.interp != .linear) return error.UnsupportedGltfInterpolation;
        for (track.keys(&doc.anim.data)) |key| {
            if (key.frame > range.first and key.frame < range.last) {
                frames[n] = key.frame;
                n += 1;
            }
        }
    }
    if (range.last > range.first) {
        frames[n] = range.last;
        n += 1;
    }
    const origin: f64 = @floatFromInt(range.first);
    const parent = if (skeleton.parents[index]) |at| skeleton.bones[at].from_pos else root;
    const rest = try geometry.math.translation(surface.sub(bone.from_pos, parent));
    var samples: std.ArrayList(f64) = .empty;
    try samples.append(a, origin);
    for (frames[0 .. n - 1], frames[1..n]) |first, last| {
        const start: f64 = @floatFromInt(first);
        const end: f64 = @floatFromInt(last);
        var travel: f64 = 0;
        if (bone.group) |id| {
            for (scene.sample(id, start).radians, scene.sample(id, end).radians) |x, y| travel += @abs(x - y);
        }
        // Tilt and offset follow a normalized cross product. Preserve each
        // rendered frame while the lattice moves, including clipped spans.
        const changing = keys.len > 1 and first >= keys[0].frame and last <= keys[keys.len - 1].frame;
        const link = if (changing) scene.get(bone.group.?).?.attachment.? else null;
        const follow: usize = if (link) |l| if ((l.align_normal orelse false) or l.offset != 0) last - first else 1 else 1;
        if (follow > 1) {
            if (follow > follow_budget.*) return error.SurfaceExportTooLarge;
            follow_budget.* -= follow;
        }
        const segments: usize = @max(follow, @as(usize, @intFromFloat(@ceil(travel / 0.125))));
        for (1..segments) |i| try samples.append(a, start + (end - start) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(segments)));
        try samples.append(a, end);
    }
    const K = geometry.gltf.ChannelKey;
    const t = try a.alloc(K, samples.items.len);
    const r = try a.alloc(K, t.len);
    const s = try a.alloc(K, t.len);
    for (samples.items, 0..) |frame, i| {
        const trs = try animation.groups.split(geometry.math.mul(rest, try rig.delta(doc, bone, frame)));
        const time = (frame - origin) / fps;
        t[i] = .{ .seconds = time, .translation = .{ @floatCast(trs.translation[0]), @floatCast(trs.translation[1]), @floatCast(trs.translation[2]) } };
        r[i] = .{ .seconds = time, .rotation = trs.rotation };
        s[i] = .{ .seconds = time, .scale = @splat(@floatCast(trs.scale[0])) };
    }
    const target: u32 = @intCast(index + 1);
    channels.* = .{ .{ .target = target, .kind = .translation, .keys = t }, .{ .target = target, .kind = .rotation, .keys = r }, .{ .target = target, .kind = .scale, .keys = s } };
}

test "surface-only GLB clips interpolate both boundaries and preserve shading" {
    const a = std.testing.allocator;
    var doc: document.Document = .{ .symmetry = false };
    defer doc.deinit();
    const id = try doc.add(.{ 0, 0, 0 }, 0.1);
    var net: [16]surface.V = undefined;
    for (&net, 0..) |*p, i| p.* = .{ @as(f32, @floatFromInt(i % 4)) - 1, 0, @as(f32, @floatFromInt(i / 4)) - 1 };
    try document.patches_api.put(&doc, .{ .point = id, .steps = 8, .columns = 4, .rows = 4, .controls = &net });
    try document.patches_api.setKey(&doc, id, 1, &net);
    for (&net) |*p| p[1] = p[0];
    try document.patches_api.setKey(&doc, id, 49, &net);
    for (&net) |*p| p[1] = 0;
    try document.patches_api.setKey(&doc, id, 97, &net);
    try std.testing.expectEqual(97, doc.anim.data.exportRange().last);
    doc.anim.data.export_range = .{ .first = 25, .last = 73 };
    const bytes = try exportGlb(a, doc);
    defer a.free(bytes);
    var decoded = try geometry.gltf.decode(a, bytes);
    defer decoded.deinit();
    const asset = decoded.asset;
    try std.testing.expectEqual(3, asset.shapes.len);
    try std.testing.expectEqualSlices(f32, &.{ 1, 0, 0 }, asset.shape_weights);
    for (asset.shapes, 0..) |shape, i| {
        const slope: f32 = if (i == 1) 1 else 0.5;
        for (asset.mesh.positions, shape.deltas, shape.normal_deltas.?) |p, delta, dn| {
            try std.testing.expectApproxEqAbs(slope * p[0], delta[1], 0.00001);
            try std.testing.expectApproxEqAbs(-slope / @sqrt(1 + slope * slope), dn[0], 0.00001);
        }
    }
    for (asset.animations[0].channels) |channel| {
        try std.testing.expectEqual(geometry.gltf.ChannelKind.weights, channel.kind);
        try std.testing.expectEqual(3, channel.keys.len);
        for (channel.keys, 0..) |key, i| {
            try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(i)) * 24 / 30, key.seconds, 1e-6);
            try std.testing.expectEqual(@as(f32, if (i == channel.slot) 1 else 0), key.weight.?);
        }
    }
}

test "ordinary morph weights and independent surfaces share one clipped timeline" {
    const a = std.testing.allocator;
    var doc: document.Document = .{ .symmetry = false };
    defer doc.deinit();
    var net: [16]surface.V = undefined;
    for (&net, 0..) |*p, i| p.* = .{ @floatFromInt(i % 4), 0, @floatFromInt(i / 4) };
    for ([_]u32{ 10, 20 }) |last| {
        const id = try doc.add(.{ @floatFromInt(last), 0, 0 }, 0.1);
        try document.patches_api.put(&doc, .{ .point = id, .steps = 2, .columns = 4, .rows = 4, .controls = &net });
        try document.patches_api.setKey(&doc, id, 1, &net);
        var lifted = net;
        for (&lifted) |*p| p[1] = 1;
        try document.patches_api.setKey(&doc, id, last, &lifted);
    }
    _ = try doc.add(.{ 0, 0, 0 }, 0.3);
    _ = try doc.captureShape("bud");
    try doc.anim.data.setWeightKey(0, 1, 0);
    try doc.anim.data.setWeightKey(0, 5, 1);
    const bytes = try exportGlb(a, doc);
    defer a.free(bytes);
    var result = try geometry.gltf.decode(a, bytes);
    defer result.deinit();
    const asset = result.asset;
    try std.testing.expectEqual(4, asset.shapes.len);
    try std.testing.expectEqualStrings("bud", asset.shapes[0].name);
    const tracks = asset.animations[0].channels;
    try std.testing.expectEqual(4, tracks.len);
    try std.testing.expectEqual(@as(f32, 1), tracks[0].keys[1].weight.?);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0 / 9.0), tracks[2].keys[1].weight.?, 1e-6);
    for (asset.mesh.positions, asset.shapes[2].deltas) |p, delta| {
        const h: f32 = if (p[0] < 5) 0 else if (p[0] < 15) 1 else 9.0 / 19.0;
        try std.testing.expectApproxEqAbs(h, delta[1], 1e-6);
    }
}

test "failed GLB generation preserves the destination and removes staging files" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "figure.glb", .data = "original" });
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "figure.glb" });
    defer a.free(path);
    var doc = document.Document.figure();
    defer doc.deinit();
    try std.testing.expectError(error.OutOfMemory, exportGlbFile(std.testing.failing_allocator, io, doc, path, true));
    const bytes = try tmp.dir.readFileAlloc(io, "figure.glb", a, .limited(16));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("original", bytes);
    var entries = tmp.dir.iterate();
    try std.testing.expectEqualStrings("figure.glb", (try entries.next(io)).?.name);
    try std.testing.expect(try entries.next(io) == null);
}
