const std = @import("std");
const g = @import("root.zig");
const m = @import("math.zig");
const topology = @import("topology.zig");
const Allocator = std.mem.Allocator;

pub const SelectionDomain = enum { vertex, edge, face };
/// Return a unique, ascending vertex selection. Edge IDs belong to adjacency's
/// deterministic first-seen index, not to an external application's numbering.
pub fn selectVertices(a: Allocator, mesh: g.Mesh, domain: SelectionDomain, selected: []const u32) ![]u32 {
    try mesh.validate();
    const mask = try a.alloc(bool, mesh.positions.len);
    defer a.free(mask);
    @memset(mask, false);
    switch (domain) {
        .vertex => for (selected) |id| {
            if (id >= mask.len) return error.InvalidSelection;
            mask[id] = true;
        },
        .face => for (selected) |id| {
            if (id >= mesh.faceCount()) return error.InvalidSelection;
            for (mesh.corner_vertices[mesh.face_offsets[id]..mesh.face_offsets[id + 1]]) |v| mask[v] = true;
        },
        .edge => {
            var graph = try topology.adjacency(a, mesh);
            defer graph.deinit();
            for (selected) |id| {
                if (id >= graph.edges.len) return error.InvalidSelection;
                for (graph.edges[id].vertices) |v| mask[v] = true;
            }
        },
    }
    var count: usize = 0;
    for (mask) |flag| {
        if (flag) count += 1;
    }
    const result = try a.alloc(u32, count);
    var cursor: usize = 0;
    for (mask, 0..) |flag, i| if (flag) {
        result[cursor] = @intCast(i);
        cursor += 1;
    };
    return result;
}

/// Translation, rotation, scaling and reflection share this affine evaluator.
/// Selection may be empty; all operations preserve untouched vertex bits.
pub fn transform(a: Allocator, mesh: g.Mesh, selected: []const u32, matrix: m.Mat4) ![]g.Vec3 {
    try mesh.validate();
    try m.validateAffine(matrix);
    const ids = try selectVertices(a, mesh, .vertex, selected);
    defer a.free(ids);
    const out = try a.dupe(g.Vec3, mesh.positions);
    errdefer a.free(out);
    for (ids) |id| out[id] = try m.point(matrix, mesh.positions[id]);
    return out;
}

/// Project selected vertices toward an explicit plane. The normal is normalized
/// internally; factor 0 is an exact no-op and factor 1 is full projection.
pub fn flatten(a: Allocator, mesh: g.Mesh, selected: []const u32, origin: g.Vec3, normal: g.Vec3, factor: f32) ![]g.Vec3 {
    if (!std.math.isFinite(factor) or factor < 0 or factor > 1) return error.InvalidFlattenFactor;
    for (origin) |x| if (!std.math.isFinite(x)) return error.InvalidPlane;
    var squared: f64 = 0;
    for (normal) |x| {
        if (!std.math.isFinite(x)) return error.InvalidPlane;
        squared += @as(f64, x) * x;
    }
    if (squared == 0) return error.InvalidPlane;
    const ids = try selectVertices(a, mesh, .vertex, selected);
    defer a.free(ids);
    const output = try a.dupe(g.Vec3, mesh.positions);
    errdefer a.free(output);
    if (factor == 0) return output;
    const length = @sqrt(squared);
    const n = [3]f64{ normal[0] / length, normal[1] / length, normal[2] / length };
    for (ids) |id| {
        var distance: f64 = 0;
        for (0..3) |axis| distance += (@as(f64, mesh.positions[id][axis]) - origin[axis]) * n[axis];
        for (0..3) |axis| output[id][axis] = try m.checkedFloat(@as(f64, mesh.positions[id][axis]) - distance * n[axis] * factor);
    }
    return output;
}

/// Jacobi uniform Laplacian: each iteration reads a complete previous snapshot.
/// Boundary vertices are explicit pins when preserve_boundary=true.
pub fn smooth(a: Allocator, mesh: g.Mesh, selected: []const u32, factor: f32, iterations: u32, preserve_boundary: bool) ![]g.Vec3 {
    if (!std.math.isFinite(factor) or factor < 0 or factor > 1) return error.InvalidSmoothFactor;
    if (iterations > 10000) return error.TooManyIterations;
    const ids = try selectVertices(a, mesh, .vertex, selected);
    defer a.free(ids);
    var graph = try topology.adjacency(a, mesh);
    defer graph.deinit();
    const pinned = try a.alloc(bool, mesh.positions.len);
    defer a.free(pinned);
    @memset(pinned, false);
    if (preserve_boundary) for (graph.edges) |edge| if (edge.face_count != 2) {
        for (edge.vertices) |v| pinned[v] = true;
    };
    const result = try a.dupe(g.Vec3, mesh.positions);
    errdefer a.free(result);
    const snapshot = try a.alloc(g.Vec3, result.len);
    defer a.free(snapshot);
    for (0..iterations) |_| {
        @memcpy(snapshot, result);
        for (ids) |id| {
            const neighbors = graph.vertex_neighbors[graph.vertex_offsets[id]..graph.vertex_offsets[id + 1]];
            if (pinned[id] or neighbors.len == 0) continue;
            for (0..3) |axis| {
                var sum: f64 = 0;
                for (neighbors) |v| sum += snapshot[v][axis];
                result[id][axis] = try m.checkedFloat(@as(f64, snapshot[id][axis]) * (1 - @as(f64, factor)) + sum / @as(f64, @floatFromInt(neighbors.len)) * factor);
            }
        }
    }
    return result;
}

test "vertex edge face selection and immutable affine edits" {
    const a = std.testing.allocator;
    const mesh = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 3 }, .corner_vertices = &.{ 0, 1, 2 } };
    const selected = try selectVertices(a, mesh, .face, &.{ 0, 0 });
    defer a.free(selected);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, selected);
    const edge = try selectVertices(a, mesh, .edge, &.{0});
    defer a.free(edge);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, edge);
    const result = try transform(a, mesh, &.{ 1, 1 }, try m.scaling(.{ -1, 2, 1 }));
    defer a.free(result);
    try std.testing.expectEqual(g.Vec3{ -1, 0, 0 }, result[1]);
    try std.testing.expectEqual(g.Vec3{ 1, 0, 0 }, mesh.positions[1]);
    const smoothed = try smooth(a, mesh, &.{0}, 1, 1, false);
    defer a.free(smoothed);
    try std.testing.expectEqual(g.Vec3{ 0.5, 0.5, 0 }, smoothed[0]);
    const pinned = try smooth(a, mesh, &.{0}, 1, 1, true);
    defer a.free(pinned);
    try std.testing.expectEqual(g.Vec3{ 0, 0, 0 }, pinned[0]);
    try std.testing.expectError(error.InvalidSelection, transform(a, mesh, &.{99}, m.identity));
}
fn allocationExercise(a: Allocator) !void {
    const mesh = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 3 }, .corner_vertices = &.{ 0, 1, 2 } };
    const flattened = try flatten(a, mesh, &.{0}, .{ 0, 0, 1 }, .{ 0, 0, 2 }, 0.5);
    defer a.free(flattened);
    const result = try smooth(a, mesh, &.{0}, 0.5, 2, false);
    defer a.free(result);
    const moved = try transform(a, mesh, &.{1}, m.identity);
    defer a.free(moved);
    const selected = try selectVertices(a, mesh, .edge, &.{0});
    defer a.free(selected);
}
test "editing allocation failures release all memory" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

test "flatten projects onto an explicit plane and preserves untouched vertices" {
    const a = std.testing.allocator;
    const mesh = g.Mesh{ .positions = &.{ .{ 1, 2, 3 }, .{ -2, 0, 3 }, .{ 2, 2, 2 } }, .face_offsets = &.{0}, .corner_vertices = &.{} };
    const full = try flatten(a, mesh, &.{ 0, 0, 1 }, .{ 0, 0, 1 }, .{ 0, 0, 2 }, 1);
    defer a.free(full);
    try std.testing.expectEqual(g.Vec3{ 1, 2, 1 }, full[0]);
    try std.testing.expectEqual(g.Vec3{ -2, 0, 1 }, full[1]);
    try std.testing.expectEqual(mesh.positions[2], full[2]);
    const half = try flatten(a, mesh, &.{0}, .{ 0, 0, 1 }, .{ 0, 0, -2 }, 0.5);
    defer a.free(half);
    try std.testing.expectEqual(g.Vec3{ 1, 2, 2 }, half[0]);
    const oblique = try flatten(a, mesh, &.{0}, .{ 0, 0, 0 }, .{ 1, 1, 1 }, 1);
    defer a.free(oblique);
    try std.testing.expectApproxEqAbs(@as(f32, 0), oblique[0][0] + oblique[0][1] + oblique[0][2], 1e-6);
    try std.testing.expectEqual(g.Vec3{ 1, 2, 3 }, mesh.positions[0]);
    try std.testing.expectError(error.InvalidPlane, flatten(a, mesh, &.{0}, .{ 0, 0, 0 }, .{ 0, 0, 0 }, 1));
    try std.testing.expectError(error.InvalidFlattenFactor, flatten(a, mesh, &.{0}, .{ 0, 0, 0 }, .{ 0, 0, 1 }, 2));
}
