//! Compact seam-aware render buffers. Fixed fan triangulation and independent
//! area-weighted derivative tangents, not a MikkTSpace implementation.
const std = @import("std");
const g = @import("root.zig");
const A = std.mem.Allocator;
pub const Vertex = extern struct { position: g.Vec3, normal: g.Vec3, uv: g.Vec2, tangent: [4]f32, color: [4]f32, flags: u32 };
pub const has_uv: u32 = 1;
pub const has_normal: u32 = 2;
pub const has_tangent: u32 = 4;
pub const has_color: u32 = 8;
pub const Draw = struct { material: ?u32, first_index: u32, index_count: u32 };
pub const Options = struct { color_attribute: ?[]const u8 = null };
pub const Buffers = struct {
    arena: std.heap.ArenaAllocator,
    vertices: []const Vertex,
    indices: []const u32,
    draws: []const Draw,
    vertex_sources: []const u32,
    index_corner_sources: []const u32,
    triangle_faces: []const u32,
    attributes: []const g.attributes.Layer,
    attribute_source_domains: []const g.attributes.Domain,
    weights: []const g.Influence,
    group_names: []const []const u8,
    material_names: []const []const u8,
    pub fn deinit(self: *Buffers) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
pub const Tangent = struct { valid: bool, tangent: [4]f32 };
pub fn normalized(value: [3]f64) [3]f64 {
    var length: f64 = 0;
    for (value) |x| length += x * x;
    if (length == 0) return .{ 0, 0, 0 };
    var out: [3]f64 = undefined;
    for (value, &out) |x, *dest| dest.* = x / @sqrt(length);
    return out;
}
fn orthogonalFrame(normal: g.Vec3, u: [3]f64, v: [3]f64) !Tangent {
    for (normal) |x| if (!std.math.isFinite(x)) return error.NonFiniteNormal;
    for (u ++ v) |x| if (!std.math.isFinite(x)) return error.NumericalOverflow;
    const n = normalized(.{ normal[0], normal[1], normal[2] });
    var dot: f64 = 0;
    for (n, u) |x, y| dot += x * y;
    var projected: [3]f64 = undefined;
    for (0..3) |axis| projected[axis] = u[axis] - n[axis] * dot;
    const t = normalized(projected);
    if (std.meta.eql(n, [3]f64{ 0, 0, 0 }) or std.meta.eql(t, [3]f64{ 0, 0, 0 })) return .{ .valid = false, .tangent = .{ 0, 0, 0, 0 } };
    const cross = [3]f64{ n[1] * t[2] - n[2] * t[1], n[2] * t[0] - n[0] * t[2], n[0] * t[1] - n[1] * t[0] };
    var sign: f64 = 0;
    for (cross, v) |x, y| sign += x * y;
    if (sign == 0) return .{ .valid = false, .tangent = .{ 0, 0, 0, 0 } };
    return .{ .valid = true, .tangent = .{ try g.math.checkedFloat(t[0]), try g.math.checkedFloat(t[1]), try g.math.checkedFloat(t[2]), if (sign < 0) -1 else 1 } };
}
/// Standalone/C binding seam for explicit surface derivatives and normal.
pub fn tangentFrame(normal: g.Vec3, dpdu: g.Vec3, dpdv: g.Vec3) !Tangent {
    return orthogonalFrame(normal, .{ dpdu[0], dpdu[1], dpdu[2] }, .{ dpdv[0], dpdv[1], dpdv[2] });
}
fn appendU32(a: A, key: *std.ArrayList(u8), value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try key.appendSlice(a, &bytes);
}
fn appendValue(a: A, key: *std.ArrayList(u8), value: anytype) !void {
    const T = @TypeOf(value);
    if (T == f32) try appendU32(a, key, @bitCast(value)) else if (T == i32) try appendU32(a, key, @bitCast(value)) else if (T == bool) try key.append(a, @intFromBool(value)) else {
        for (value) |component| {
            try appendValue(a, key, component);
        }
    }
}
fn strings(a: A, source: []const []const u8) ![]const []const u8 {
    const result = try a.alloc([]const u8, source.len);
    for (source, result) |name, *out| out.* = try a.dupe(u8, name);
    return result;
}
fn validateFace(mesh: g.Mesh, face: usize) !void {
    const corners = mesh.corner_vertices[mesh.face_offsets[face]..mesh.face_offsets[face + 1]];
    if (corners.len == 3) return;
    if (corners.len != 4) {
        _ = try @import("polygon.zig").validate(mesh.positions, corners);
        return;
    }
    // Nonplanar convex quads use a fixed 0-2 diagonal. Validate convexity on
    // the face's Newell plane before generating triangles.
    var local: [4]g.Vec3 = undefined;
    for (corners, &local) |id, *point| point.* = mesh.positions[id];
    var n = [3]f64{ 0, 0, 0 };
    for (0..4) |i| {
        const p = local[i];
        const q = local[(i + 1) % 4];
        n[0] += (@as(f64, p[1]) - q[1]) * (@as(f64, p[2]) + q[2]);
        n[1] += (@as(f64, p[2]) - q[2]) * (@as(f64, p[0]) + q[0]);
        n[2] += (@as(f64, p[0]) - q[0]) * (@as(f64, p[1]) + q[1]);
    }
    n = normalized(n);
    const origin = local[0];
    for (&local) |*point| {
        var d: f64 = 0;
        for (0..3) |axis| d += (@as(f64, point[axis]) - origin[axis]) * n[axis];
        for (0..3) |axis| point[axis] = try g.math.checkedFloat(@as(f64, point[axis]) - d * n[axis]);
    }
    _ = try @import("polygon.zig").validate(&local, &.{ 0, 1, 2, 3 });
}
pub fn build(backing: A, mesh: g.Mesh, options: Options) !Buffers {
    try mesh.validate();
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    var color: ?g.attributes.Layer = null;
    if (options.color_attribute) |name| {
        for (mesh.attributes) |layer| if (std.mem.eql(u8, layer.name, name)) {
            if (layer.data != .color4) return error.InvalidRenderColor;
            color = layer;
            break;
        };
        if (color == null) return error.UnknownRenderColor;
    }
    const normals = try g.recalculateNormals(a, mesh);
    defer normals.deinit(a);
    var corners: std.ArrayList(u32) = .empty;
    var faces: std.ArrayList(u32) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    try offsets.append(a, 0);
    for (0..mesh.faceCount()) |face| {
        try validateFace(mesh, face);
        const start = mesh.face_offsets[face];
        const end = mesh.face_offsets[face + 1];
        for (start + 1..end - 1) |corner| {
            try corners.appendSlice(a, &.{ start, @intCast(corner), @intCast(corner + 1) });
            try faces.append(a, @intCast(face));
            try offsets.append(a, std.math.cast(u32, corners.items.len) orelse return error.MeshTooLarge);
        }
    }
    const source_uvs = try a.alloc(g.Vec2, mesh.corner_vertices.len);
    const uv_valid = try a.alloc(bool, source_uvs.len);
    for (source_uvs, uv_valid, 0..) |*uv, *valid, i| {
        const id = if (mesh.corner_uvs.len == 0) null else mesh.corner_uvs[i];
        valid.* = id != null;
        uv.* = if (id) |index| mesh.uv_coordinates[index] else .{ 0, 0 };
    }
    const triangle_vertices = try a.alloc(u32, corners.items.len);
    const triangle_uvs = try a.alloc(?u32, corners.items.len);
    for (corners.items, triangle_vertices, triangle_uvs) |corner, *vertex, *uv| {
        vertex.* = mesh.corner_vertices[corner];
        uv.* = corner;
    }
    const derivatives = try g.uv_ops.frames(a, .{ .positions = mesh.positions, .face_offsets = offsets.items, .corner_vertices = triangle_vertices, .uv_coordinates = source_uvs, .corner_uvs = triangle_uvs });
    var vertices: std.ArrayList(Vertex) = .empty;
    var indices: std.ArrayList(u32) = .empty;
    var vertex_sources: std.ArrayList(u32) = .empty;
    var representative_corners: std.ArrayList(u32) = .empty;
    var representative_faces: std.ArrayList(u32) = .empty;
    var tangent_u: std.ArrayList([3]f64) = .empty;
    var tangent_v: std.ArrayList([3]f64) = .empty;
    var draws: std.ArrayList(Draw) = .empty;
    var key: std.ArrayList(u8) = .empty;
    var lookup = std.StringHashMap(u32).init(a);
    for (faces.items, derivatives, 0..) |face, frame, triangle| {
        const tri = corners.items[triangle * 3 ..][0..3];
        const has_all_uv = uv_valid[tri[0]] and uv_valid[tri[1]] and uv_valid[tri[2]];
        const orientation: f32 = if (has_all_uv and frame.valid) frame.uv_orientation else 0;
        const p = mesh.positions[mesh.corner_vertices[tri[0]]];
        const q = mesh.positions[mesh.corner_vertices[tri[1]]];
        const r = mesh.positions[mesh.corner_vertices[tri[2]]];
        var x: [3]f64 = undefined;
        var y: [3]f64 = undefined;
        for (0..3) |axis| {
            x[axis] = @as(f64, q[axis]) - p[axis];
            y[axis] = @as(f64, r[axis]) - p[axis];
        }
        const n = [3]f64{ x[1] * y[2] - x[2] * y[1], x[2] * y[0] - x[0] * y[2], x[0] * y[1] - x[1] * y[0] };
        var area: f64 = 0;
        for (n) |value| area += value * value;
        area = @sqrt(area);
        const material = if (mesh.face_materials.len != 0) mesh.face_materials[face] else null;
        if (draws.items.len == 0 or draws.items[draws.items.len - 1].material != material) try draws.append(a, .{ .material = material, .first_index = std.math.cast(u32, indices.items.len) orelse return error.MeshTooLarge, .index_count = 0 });
        for (tri) |corner| {
            const source = mesh.corner_vertices[corner];
            var normal = g.Vec3{ 0, 0, 0 };
            if (mesh.corner_normals.len != 0) normal = mesh.normal_coordinates[mesh.corner_normals[corner] orelse return error.MissingRenderNormal] else normal = if (mesh.face_smooth.len == 0 or mesh.face_smooth[face]) normals.vertices[source] else normals.faces[face];
            const unit = normalized(.{ normal[0], normal[1], normal[2] });
            for (0..3) |axis| normal[axis] = @floatCast(unit[axis]);
            const paint = if (color) |layer| layer.data.color4[g.attributes.sourceIndex(layer, source, corner, face)] else g.attributes.Color{ 1, 1, 1, 1 };
            key.clearRetainingCapacity();
            try appendU32(a, &key, source);
            try appendValue(a, &key, normal);
            try appendValue(a, &key, source_uvs[corner]);
            try appendValue(a, &key, uv_valid[corner]);
            try appendValue(a, &key, orientation);
            for (mesh.attributes) |layer| {
                const id = g.attributes.sourceIndex(layer, source, corner, face);
                switch (layer.data) {
                    inline else => |values| try appendValue(a, &key, values[id]),
                }
            }
            const entry = try lookup.getOrPut(key.items);
            if (!entry.found_existing) {
                entry.key_ptr.* = try a.dupe(u8, key.items);
                entry.value_ptr.* = std.math.cast(u32, vertices.items.len) orelse return error.MeshTooLarge;
                try vertices.append(a, .{ .position = mesh.positions[source], .normal = normal, .uv = source_uvs[corner], .tangent = .{ 0, 0, 0, 0 }, .color = paint, .flags = (if (uv_valid[corner]) has_uv else @as(u32, 0)) | (if (!std.meta.eql(normal, g.Vec3{ 0, 0, 0 })) has_normal else @as(u32, 0)) | (if (color != null) has_color else @as(u32, 0)) });
                try vertex_sources.append(a, source);
                try representative_corners.append(a, corner);
                try representative_faces.append(a, face);
                try tangent_u.append(a, .{ 0, 0, 0 });
                try tangent_v.append(a, .{ 0, 0, 0 });
            }
            const id = entry.value_ptr.*;
            try indices.append(a, id);
            draws.items[draws.items.len - 1].index_count += 1;
            if (orientation != 0) for (0..3) |axis| {
                tangent_u.items[id][axis] += @as(f64, frame.dpdu[axis]) * area;
                tangent_v.items[id][axis] += @as(f64, frame.dpdv[axis]) * area;
            };
        }
    }
    for (vertices.items, tangent_u.items, tangent_v.items) |*vertex, u, v| {
        const result = try orthogonalFrame(vertex.normal, u, v);
        vertex.tangent = result.tangent;
        if (result.valid) vertex.flags |= has_tangent;
    }
    const domains = try a.alloc(g.attributes.Domain, mesh.attributes.len);
    const layers = try a.alloc(g.attributes.Layer, mesh.attributes.len);
    for (mesh.attributes, layers, domains) |layer, *out, *domain| {
        domain.* = layer.domain;
        const ids = switch (layer.domain) {
            .point => vertex_sources.items,
            .corner => representative_corners.items,
            .face => representative_faces.items,
        };
        const map = try g.attributes.gatherMap(a, ids);
        const gathered = try g.attributes.remap(a, &.{layer}, map, map, ids);
        out.* = gathered[0];
        out.domain = .point;
    }
    const weight_counts = try a.alloc(usize, mesh.positions.len + 1);
    @memset(weight_counts, 0);
    for (mesh.weights) |weight| weight_counts[weight.vertex + 1] += 1;
    for (1..weight_counts.len) |i| weight_counts[i] += weight_counts[i - 1];
    const cursors = try a.dupe(usize, weight_counts[0..mesh.positions.len]);
    const weight_ids = try a.alloc(usize, mesh.weights.len);
    for (mesh.weights, 0..) |weight, i| {
        weight_ids[cursors[weight.vertex]] = i;
        cursors[weight.vertex] += 1;
    }
    var weights: std.ArrayList(g.Influence) = .empty;
    for (vertex_sources.items, 0..) |source, i| for (weight_counts[source]..weight_counts[source + 1]) |j| {
        var row = mesh.weights[weight_ids[j]];
        row.vertex = @intCast(i);
        try weights.append(a, row);
    };
    return .{ .arena = arena, .vertices = vertices.items, .indices = indices.items, .draws = draws.items, .vertex_sources = vertex_sources.items, .index_corner_sources = corners.items, .triangle_faces = faces.items, .attributes = layers, .attribute_source_domains = domains, .weights = weights.items, .group_names = try strings(a, mesh.group_names), .material_names = try strings(a, mesh.material_names) };
}

const fixture = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 3, 6 }, .corner_vertices = &.{ 0, 1, 2, 0, 2, 3 }, .uv_coordinates = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }, .corner_uvs = &.{ 0, 1, 2, 0, 2, 3 }, .group_names = &.{"root"}, .weights = &.{.{ .vertex = 0, .group = 0, .weight = 1 }} };
test "compact render buffers deduplicate continuous charts and preserve source and skin provenance" {
    const a = std.testing.allocator;
    var result = try build(a, fixture, .{});
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 4), result.vertices.len);
    try std.testing.expectEqual(@as(usize, 6), result.indices.len);
    for (result.vertices) |vertex| {
        try std.testing.expectEqual([4]f32{ 1, 0, 0, 1 }, vertex.tangent);
        try std.testing.expect(vertex.flags & has_tangent != 0);
    }
    for (result.indices, result.index_corner_sources) |index, corner| try std.testing.expectEqual(fixture.corner_vertices[corner], result.vertex_sources[index]);
    try std.testing.expectEqual(@as(usize, 1), result.weights.len);
    try std.testing.expectEqual(@as(usize, 68), @sizeOf(Vertex));
}
test "render color and arbitrary corner discontinuities split otherwise shared vertices" {
    const a = std.testing.allocator;
    var mesh = fixture;
    mesh.attributes = &.{ .{ .name = "paint", .domain = .corner, .data = .{ .color4 = &.{ .{ 1, 0, 0, 1 }, .{ 1, 0, 0, 1 }, .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 1, 0, 1 } } } }, .{ .name = "roughness", .domain = .corner, .data = .{ .scalar = &.{ 1, 1, 1, 0, 0, 0 } } } };
    var result = try build(a, mesh, .{ .color_attribute = "paint" });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 6), result.vertices.len);
    try std.testing.expectEqual([4]f32{ 0, 1, 0, 1 }, result.vertices[result.indices[3]].color);
    try std.testing.expectEqual(@as(usize, 2), result.weights.len);
    try std.testing.expectEqual(g.attributes.Domain.corner, result.attribute_source_domains[1]);
    try std.testing.expectEqual(@as(f32, 0), result.attributes[1].data.scalar[result.indices[3]]);
}
test "render mirrored UVs preserve tangent handedness and degenerates use explicit invalid flags" {
    const a = std.testing.allocator;
    var mesh = fixture;
    mesh.corner_uvs = &.{ 0, 1, 2, 0, 3, 2 };
    var result = try build(a, mesh, .{});
    defer result.deinit();
    try std.testing.expectEqual(@as(f32, 1), result.vertices[result.indices[0]].tangent[3]);
    try std.testing.expectEqual(@as(f32, -1), result.vertices[result.indices[3]].tangent[3]);
    mesh.corner_uvs = &.{ 0, 0, 0, 0, 0, 0 };
    var collapsed = try build(a, mesh, .{});
    defer collapsed.deinit();
    for (collapsed.vertices) |vertex| try std.testing.expect(vertex.flags & has_tangent == 0);
    mesh.corner_uvs = &.{};
    mesh.uv_coordinates = &.{};
    var absent = try build(a, mesh, .{});
    defer absent.deinit();
    for (absent.vertices) |vertex| try std.testing.expect(vertex.flags & has_uv == 0);
}
fn allocationExercise(a: A) !void {
    var mesh = fixture;
    mesh.attributes = &.{.{ .name = "paint", .domain = .point, .data = .{ .color4 = &.{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 }, .{ 1, 1, 1, 1 } } } }};
    var result = try build(a, mesh, .{ .color_attribute = "paint" });
    defer result.deinit();
}
test "render allocation failures release interleaved buffers remapped layers and source maps" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

test "indexed point triangles preserve general seam order and source maps" {
    const a = std.testing.allocator;
    var mesh = fixture;
    mesh.corner_uvs = &.{};
    mesh.uv_coordinates = &.{};
    mesh.corner_vertices = &.{ 2, 0, 1, 2, 3, 0 };
    mesh.normal_coordinates = &.{ .{ 0, 0, 2 }, .{ 0, 0, 2 }, .{ 0, 0, 2 }, .{ 0, 0, 2 } };
    mesh.corner_normals = &.{ 2, 0, 1, 2, 3, 0 };
    mesh.attributes = &.{.{ .name = "paint", .domain = .point, .data = .{ .color4 = &.{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 }, .{ 1, 1, 1, 1 } } } }};
    mesh.weights = &.{ .{ .vertex = 0, .group = 0, .weight = 1 }, .{ .vertex = 1, .group = 0, .weight = 1 }, .{ .vertex = 2, .group = 0, .weight = 1 }, .{ .vertex = 3, .group = 0, .weight = 1 } };
    const asset = g.gltf.Asset{ .mesh = mesh, .color_attribute = "paint", .skeleton = .{ .parents = &.{null}, .rest_local = &.{g.math.identity} } };
    const indexed = try g.gltf.encodeGlb(a, asset);
    defer a.free(indexed);
    var expanded = asset;
    expanded.mesh.corner_normals = &.{ 0, 0, 0, 0, 0, 0 };
    const general = try g.gltf.encodeGlb(a, expanded);
    defer a.free(general);
    try std.testing.expectEqualSlices(u8, general, indexed);
}
