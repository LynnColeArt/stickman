//! Edge insertion with explicit interpolation for every new vertex and corner.
const std = @import("std");
const g = @import("root.zig");
const io = @import("mesh_io.zig");
const topology = @import("topology.zig");
const Allocator = std.mem.Allocator;
pub const Interpolation = struct { a: u32, b: u32, factor: f32 };
pub const Split = struct {
    owned: io.OwnedMesh,
    vertex_interpolation: []const Interpolation,
    corner_interpolation: []const Interpolation,
    face_sources: []const u32,
    source_normals_invalidated: bool,
    pub fn deinit(self: *Split) void {
        self.owned.deinit();
        self.* = undefined;
    }
};

/// Reuse on external shape deltas, shape snapshots, positions or vector channels.
/// Interpolation is output = a + (b-a)*factor; output storage is caller-owned.
pub fn interpolateValues(a: Allocator, values: []const g.Vec3, map: []const Interpolation) ![]g.Vec3 {
    const output = try a.alloc(g.Vec3, map.len);
    errdefer a.free(output);
    for (output, map) |*out, row| {
        if (row.a >= values.len or row.b >= values.len or !std.math.isFinite(row.factor) or row.factor < 0 or row.factor > 1) return error.InvalidInterpolation;
        for (0..3) |axis| {
            const va = values[row.a][axis];
            const vb = values[row.b][axis];
            if (!std.math.isFinite(va) or !std.math.isFinite(vb)) return error.NonFinitePosition;
            out[axis] = try g.math.checkedFloat(@as(f64, va) + (@as(f64, vb) - va) * row.factor);
        }
    }
    return output;
}

/// Insert one vertex per selected ORIGINAL adjacency edge. Factor is measured
/// from the edge's lower vertex ID, with 0<factor<1. Every incident polygon gains
/// a corner; no polygon is otherwise subdivided. New IDs follow edge-index order.
/// UVs interpolate separately on each face side, preserving seams. Weights
/// interpolate by group, and external morphs use vertex_interpolation. Imported
/// normals are explicitly invalidated; callers recompute geometry normals.
pub fn splitEdges(backing: Allocator, source: g.Mesh, selected: []const u32, factor: f32) !Split {
    if (!std.math.isFinite(factor) or factor <= 0 or factor >= 1) return error.InvalidSplitFactor;
    var owned = try io.clone(backing, source);
    errdefer owned.deinit();
    const a = owned.arena.allocator();
    var graph = try topology.adjacency(backing, source);
    defer graph.deinit();
    const selected_edges = try a.alloc(bool, graph.edges.len);
    @memset(selected_edges, false);
    for (selected) |edge| {
        if (edge >= graph.edges.len) return error.InvalidSelection;
        selected_edges[edge] = true;
    }
    var count: usize = 0;
    for (selected_edges) |marked| if (marked) {
        count += 1;
    };
    const vertex_count = std.math.add(usize, source.positions.len, count) catch return error.MeshTooLarge;
    if (vertex_count > std.math.maxInt(u32)) return error.MeshTooLarge;
    const vertices = try a.alloc(Interpolation, vertex_count);
    for (0..source.positions.len) |i| vertices[i] = .{ .a = @intCast(i), .b = @intCast(i), .factor = 0 };
    const edge_vertices = try a.alloc(?u32, graph.edges.len);
    @memset(edge_vertices, null);
    var cursor = source.positions.len;
    for (selected_edges, graph.edges, 0..) |marked, edge, ei| if (marked) {
        edge_vertices[ei] = @intCast(cursor);
        vertices[cursor] = .{ .a = edge.vertices[0], .b = edge.vertices[1], .factor = factor };
        cursor += 1;
    };
    const positions = try interpolateValues(a, source.positions, vertices);
    var offsets: std.ArrayList(u32) = .empty;
    try offsets.append(a, 0);
    var corners: std.ArrayList(u32) = .empty;
    var corner_map: std.ArrayList(Interpolation) = .empty;
    var uv_values: std.ArrayList(g.Vec2) = .empty;
    try uv_values.appendSlice(a, source.uv_coordinates);
    var uv_corners: std.ArrayList(?u32) = .empty;
    for (0..source.faceCount()) |fi| {
        const start = source.face_offsets[fi];
        const end = source.face_offsets[fi + 1];
        for (start..end) |ci| {
            const next = if (ci + 1 == end) start else ci + 1;
            try corners.append(a, source.corner_vertices[ci]);
            try corner_map.append(a, .{ .a = @intCast(ci), .b = @intCast(ci), .factor = 0 });
            if (source.corner_uvs.len != 0) try uv_corners.append(a, source.corner_uvs[ci]);
            const ei = graph.corner_edges[ci];
            if (edge_vertices[ei]) |new_id| {
                const t = if (source.corner_vertices[ci] == graph.edges[ei].vertices[0]) factor else 1 - factor;
                try corners.append(a, new_id);
                try corner_map.append(a, .{ .a = @intCast(ci), .b = @intCast(next), .factor = t });
                if (source.corner_uvs.len != 0) {
                    const ua = source.corner_uvs[ci];
                    const ub = source.corner_uvs[next];
                    if ((ua == null) != (ub == null)) return error.PartialUvInterpolation;
                    if (ua) |first| {
                        const va = source.uv_coordinates[first];
                        const vb = source.uv_coordinates[ub.?];
                        var uv: g.Vec2 = undefined;
                        for (0..2) |axis| uv[axis] = try g.math.checkedFloat(@as(f64, va[axis]) + (@as(f64, vb[axis]) - va[axis]) * t);
                        const id = std.math.cast(u32, uv_values.items.len) orelse return error.MeshTooLarge;
                        try uv_values.append(a, uv);
                        try uv_corners.append(a, id);
                    } else try uv_corners.append(a, null);
                }
            }
        }
        try offsets.append(a, std.math.cast(u32, corners.items.len) orelse return error.MeshTooLarge);
    }
    var weights: std.ArrayList(g.Influence) = .empty;
    try weights.appendSlice(a, source.weights);
    if (count > 0) {
        var lookup = std.AutoHashMap(u64, f32).init(a);
        for (source.weights) |w| {
            const entry = try lookup.getOrPut((@as(u64, w.vertex) << 32) | w.group);
            if (entry.found_existing) return error.DuplicateInfluence;
            entry.value_ptr.* = w.weight;
        }
        for (vertices[source.positions.len..], source.positions.len..) |row, v| for (0..source.group_names.len) |group| {
            const wa = lookup.get((@as(u64, row.a) << 32) | group) orelse 0;
            const wb = lookup.get((@as(u64, row.b) << 32) | group) orelse 0;
            const w = try g.math.checkedFloat(@as(f64, wa) + (@as(f64, wb) - wa) * row.factor);
            if (w > 0) try weights.append(a, .{ .vertex = @intCast(v), .group = @intCast(group), .weight = w });
        };
    }
    const face_map = try a.alloc(u32, source.faceCount());
    for (face_map, 0..) |*id, i| id.* = @intCast(i);
    owned.mesh.positions = positions;
    owned.mesh.face_offsets = offsets.items;
    owned.mesh.corner_vertices = corners.items;
    owned.mesh.uv_coordinates = uv_values.items;
    owned.mesh.corner_uvs = uv_corners.items;
    owned.mesh.weights = weights.items;
    const invalidated = count > 0 and (source.normal_coordinates.len != 0 or source.corner_normals.len != 0);
    if (count > 0) {
        owned.mesh.normal_coordinates = &.{};
        owned.mesh.corner_normals = &.{};
    }
    if (source.attributes.len != 0) owned.mesh.attributes = try g.attributes.remap(a, source.attributes, try g.attributes.interpolationMap(a, vertices), try g.attributes.interpolationMap(a, corner_map.items), face_map);
    try owned.mesh.validate();
    return .{ .owned = owned, .vertex_interpolation = vertices, .corner_interpolation = corner_map.items, .face_sources = face_map, .source_normals_invalidated = invalidated };
}

const sample = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 3, 6 }, .corner_vertices = &.{ 0, 1, 2, 0, 2, 3 }, .uv_coordinates = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0.2, 0.2 }, .{ 0.8, 0.8 }, .{ 0, 1 } }, .corner_uvs = &.{ 0, 1, 2, 3, 4, 5 }, .group_names = &.{ "root", "tip" }, .weights = &.{ .{ .vertex = 0, .group = 0, .weight = 1 }, .{ .vertex = 2, .group = 1, .weight = 1 } }, .face_materials = &.{ 0, 1 }, .material_names = &.{ "skin", "test" } };
test "shared edge splits interpolate UV seams, skin weights and external shapes" {
    const a = std.testing.allocator;
    var result = try splitEdges(a, sample, &.{ 2, 2 }, 0.5);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 5), result.owned.mesh.positions.len);
    try std.testing.expectEqual(g.Vec3{ 0.5, 0.5, 0 }, result.owned.mesh.positions[4]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 4, 0, 4, 2, 3 }, result.owned.mesh.corner_vertices);
    try std.testing.expectEqual(@as(usize, 8), result.owned.mesh.corner_uvs.len);
    try std.testing.expectEqual(@as(usize, 4), result.owned.mesh.weights.len);
    try std.testing.expectEqual(@as(f32, 0.5), result.owned.mesh.weights[2].weight);
    try std.testing.expectEqual(@as(f32, 0.5), result.owned.mesh.weights[3].weight);
    const shape = try interpolateValues(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 2, 2 }, .{ 0, 1, 0 } }, result.vertex_interpolation);
    defer a.free(shape);
    try std.testing.expectEqual(g.Vec3{ 1, 1, 1 }, shape[4]);
    try std.testing.expectError(error.InvalidSplitFactor, splitEdges(a, sample, &.{0}, 0));
    try std.testing.expectError(error.InvalidSelection, splitEdges(a, sample, &.{99}, 0.5));
    var partial = sample;
    partial.corner_uvs = &.{ 0, 1, null, 3, 4, 5 };
    try std.testing.expectError(error.PartialUvInterpolation, splitEdges(a, partial, &.{2}, 0.5));
}
fn allocationExercise(a: Allocator) !void {
    var result = try splitEdges(a, sample, &.{ 0, 2 }, 0.25);
    defer result.deinit();
    const shape = try interpolateValues(a, sample.positions, result.vertex_interpolation);
    defer a.free(shape);
}
test "edge split allocation failures preserve inputs and release storage" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

test "split normals invalidate explicitly while no-op preserves them" {
    const a = std.testing.allocator;
    var source = sample;
    source.normal_coordinates = &.{.{ 0, 0, 1 }};
    source.corner_normals = &.{ 0, 0, 0, 0, 0, 0 };
    var edited = try splitEdges(a, source, &.{2}, 0.25);
    defer edited.deinit();
    try std.testing.expect(edited.source_normals_invalidated);
    try std.testing.expectEqual(@as(usize, 0), edited.owned.mesh.corner_normals.len);
    var unchanged = try splitEdges(a, source, &.{}, 0.25);
    defer unchanged.deinit();
    try std.testing.expect(!unchanged.source_normals_invalidated);
    try std.testing.expectEqualSlices(?u32, source.corner_normals, unchanged.owned.mesh.corner_normals);
    try std.testing.expectError(error.InvalidInterpolation, interpolateValues(a, source.positions, &.{.{ .a = 999, .b = 0, .factor = 0.5 }}));
}
