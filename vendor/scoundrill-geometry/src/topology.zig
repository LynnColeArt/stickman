//! Optional connectivity index and explicit topology-edit provenance.
const std = @import("std");
const g = @import("root.zig");
const io = @import("mesh_io.zig");
const Allocator = std.mem.Allocator;
pub const Edge = struct { vertices: [2]u32, face_count: u32 };
pub const Adjacency = struct {
    arena: std.heap.ArenaAllocator,
    edges: []const Edge,
    corner_edges: []const u32,
    edge_face_offsets: []const u32,
    edge_faces: []const u32,
    vertex_offsets: []const u32,
    vertex_neighbors: []const u32,
    vertex_face_offsets: []const u32,
    vertex_faces: []const u32,
    pub fn deinit(self: *Adjacency) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn prefix(a: Allocator, counts: []const u32) ![]u32 {
    const result = try a.alloc(u32, counts.len + 1);
    result[0] = 0;
    for (counts, 0..) |count, i| result[i + 1] = std.math.add(u32, result[i], count) catch return error.MeshTooLarge;
    return result;
}

pub fn adjacency(backing: Allocator, mesh: g.Mesh) !Adjacency {
    try mesh.validate();
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    var lookup = std.AutoHashMap(u64, u32).init(a);
    var edges: std.ArrayList(Edge) = .empty;
    const corner_edges = try a.alloc(u32, mesh.corner_vertices.len);
    const neighbor_counts = try a.alloc(u32, mesh.positions.len);
    const face_counts = try a.alloc(u32, mesh.positions.len);
    @memset(neighbor_counts, 0);
    @memset(face_counts, 0);
    for (0..mesh.faceCount()) |fi| {
        const start = mesh.face_offsets[fi];
        const end = mesh.face_offsets[fi + 1];
        for (start..end) |ci| {
            const va = mesh.corner_vertices[ci];
            const vb = mesh.corner_vertices[if (ci + 1 == end) start else ci + 1];
            const lo = @min(va, vb);
            const hi = @max(va, vb);
            const entry = try lookup.getOrPut((@as(u64, lo) << 32) | hi);
            if (!entry.found_existing) {
                entry.value_ptr.* = std.math.cast(u32, edges.items.len) orelse return error.MeshTooLarge;
                try edges.append(a, .{ .vertices = .{ lo, hi }, .face_count = 0 });
                neighbor_counts[lo] += 1;
                neighbor_counts[hi] += 1;
            }
            const edge = entry.value_ptr.*;
            corner_edges[ci] = edge;
            edges.items[edge].face_count += 1;
            face_counts[va] += 1;
        }
    }
    const edge_counts = try a.alloc(u32, edges.items.len);
    for (edges.items, edge_counts) |edge, *count| count.* = edge.face_count;
    const edge_offsets = try prefix(a, edge_counts);
    const edge_faces = try a.alloc(u32, mesh.corner_vertices.len);
    const edge_cursor = try a.dupe(u32, edge_offsets[0..edges.items.len]);
    const vertex_offsets = try prefix(a, neighbor_counts);
    const neighbors = try a.alloc(u32, vertex_offsets[mesh.positions.len]);
    const vertex_cursor = try a.dupe(u32, vertex_offsets[0..mesh.positions.len]);
    for (edges.items) |edge| {
        const va = edge.vertices[0];
        const vb = edge.vertices[1];
        neighbors[vertex_cursor[va]] = vb;
        vertex_cursor[va] += 1;
        neighbors[vertex_cursor[vb]] = va;
        vertex_cursor[vb] += 1;
    }
    const vertex_face_offsets = try prefix(a, face_counts);
    const vertex_faces = try a.alloc(u32, mesh.corner_vertices.len);
    const face_cursor = try a.dupe(u32, vertex_face_offsets[0..mesh.positions.len]);
    for (0..mesh.faceCount()) |fi| for (mesh.face_offsets[fi]..mesh.face_offsets[fi + 1]) |ci| {
        const edge = corner_edges[ci];
        edge_faces[edge_cursor[edge]] = @intCast(fi);
        edge_cursor[edge] += 1;
        const vertex = mesh.corner_vertices[ci];
        vertex_faces[face_cursor[vertex]] = @intCast(fi);
        face_cursor[vertex] += 1;
    };
    for (0..mesh.positions.len) |v| std.mem.sort(u32, neighbors[vertex_offsets[v]..vertex_offsets[v + 1]], {}, std.sort.asc(u32));
    return .{ .arena = arena, .edges = edges.items, .corner_edges = corner_edges, .edge_face_offsets = edge_offsets, .edge_faces = edge_faces, .vertex_offsets = vertex_offsets, .vertex_neighbors = neighbors, .vertex_face_offsets = vertex_face_offsets, .vertex_faces = vertex_faces };
}

pub const Edit = struct {
    owned: io.OwnedMesh,
    /// Output -> input IDs. Vertex IDs remain stable in these two operations.
    vertex_sources: []const u32,
    corner_sources: []const u32,
    face_sources: []const u32,
    pub fn deinit(self: *Edit) void {
        self.owned.deinit();
        self.* = undefined;
    }
};

fn gather(comptime T: type, a: Allocator, data: []const T, sources: []const u32) ![]const T {
    if (data.len == 0) return &.{};
    const result = try a.alloc(T, sources.len);
    for (sources, result) |id, *out| out.* = data[id];
    return result;
}

fn finish(owned: *io.OwnedMesh, source: g.Mesh, offsets: []const u32, faces: []const u32, corners: []const u32) !Edit {
    const a = owned.arena.allocator();
    var mesh = owned.mesh;
    mesh.face_offsets = offsets;
    mesh.corner_vertices = try gather(u32, a, source.corner_vertices, corners);
    mesh.corner_uvs = try gather(?u32, a, source.corner_uvs, corners);
    mesh.corner_normals = try gather(?u32, a, source.corner_normals, corners);
    mesh.face_materials = try gather(?u32, a, source.face_materials, faces);
    mesh.face_sets = try gather(?u32, a, source.face_sets, faces);
    mesh.face_objects = try gather(?u32, a, source.face_objects, faces);
    mesh.face_smooth = try gather(bool, a, source.face_smooth, faces);
    const point_ids = try a.alloc(u32, source.positions.len);
    for (point_ids, 0..) |*id, i| id.* = @intCast(i);
    mesh.attributes = try g.attributes.gather(a, source.attributes, point_ids, corners, faces);
    try mesh.validate();
    const vertices = point_ids;
    owned.mesh = mesh;
    return .{ .owned = owned.*, .vertex_sources = vertices, .corner_sources = corners, .face_sources = faces };
}

pub fn deleteFaces(backing: Allocator, source: g.Mesh, selected: []const u32) !Edit {
    var owned = try io.clone(backing, source);
    errdefer owned.deinit();
    const a = owned.arena.allocator();
    const deleted = try a.alloc(bool, source.faceCount());
    @memset(deleted, false);
    for (selected) |id| {
        if (id >= deleted.len) return error.InvalidSelection;
        deleted[id] = true;
    }
    var offsets: std.ArrayList(u32) = .empty;
    var faces: std.ArrayList(u32) = .empty;
    var corners: std.ArrayList(u32) = .empty;
    try offsets.append(a, 0);
    for (deleted, 0..) |remove, fi| {
        if (remove) continue;
        try faces.append(a, @intCast(fi));
        for (source.face_offsets[fi]..source.face_offsets[fi + 1]) |ci| try corners.append(a, @intCast(ci));
        try offsets.append(a, @intCast(corners.items.len));
    }
    return finish(&owned, source, offsets.items, faces.items, corners.items);
}

/// Selected planar convex polygons only. A documented fan triangulation.
/// Nonplanar/concave polygons fail before returning any changed mesh.
pub fn triangulateConvex(backing: Allocator, source: g.Mesh, selected: []const u32) !Edit {
    var owned = try io.clone(backing, source);
    errdefer owned.deinit();
    const a = owned.arena.allocator();
    const marked = try a.alloc(bool, source.faceCount());
    @memset(marked, false);
    for (selected) |id| {
        if (id >= marked.len) return error.InvalidSelection;
        marked[id] = true;
    }
    var offsets: std.ArrayList(u32) = .empty;
    var faces: std.ArrayList(u32) = .empty;
    var corners: std.ArrayList(u32) = .empty;
    try offsets.append(a, 0);
    for (marked, 0..) |split, fi| {
        const start = source.face_offsets[fi];
        const end = source.face_offsets[fi + 1];
        if (!split) {
            for (start..end) |ci| try corners.append(a, @intCast(ci));
            try faces.append(a, @intCast(fi));
            try offsets.append(a, @intCast(corners.items.len));
            continue;
        }
        _ = try @import("polygon.zig").validate(source.positions, source.corner_vertices[start..end]);
        for (start + 1..end - 1) |ci| {
            try corners.appendSlice(a, &.{ start, @intCast(ci), @intCast(ci + 1) });
            try faces.append(a, @intCast(fi));
            try offsets.append(a, @intCast(corners.items.len));
        }
    }
    return finish(&owned, source, offsets.items, faces.items, corners.items);
}

const quad = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 4 }, .corner_vertices = &.{ 0, 1, 2, 3 }, .uv_coordinates = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }, .corner_uvs = &.{ 0, 1, 2, 3 }, .face_set_names = &.{"body"}, .face_sets = &.{0}, .group_names = &.{"root"}, .weights = &.{.{ .vertex = 0, .group = 0, .weight = 1 }} };
test "adjacency boundary, symmetry, face traversal and stable topology mappings" {
    const a = std.testing.allocator;
    var graph = try adjacency(a, quad);
    defer graph.deinit();
    try std.testing.expectEqual(@as(usize, 4), graph.edges.len);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, graph.vertex_neighbors[graph.vertex_offsets[0]..graph.vertex_offsets[1]]);
    for (graph.edges) |e| try std.testing.expectEqual(@as(u32, 1), e.face_count);
    var split = try triangulateConvex(a, quad, &.{0});
    defer split.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 0, 2, 3 }, split.owned.mesh.corner_vertices);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0 }, split.face_sources);
    try std.testing.expectEqualSlices(?u32, &.{ 0, 1, 2, 0, 2, 3 }, split.owned.mesh.corner_uvs);
    var deletion = try deleteFaces(a, split.owned.mesh, &.{0});
    defer deletion.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 3 }, deletion.owned.mesh.corner_vertices);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, deletion.vertex_sources);
    try std.testing.expectEqual(@as(usize, 1), deletion.owned.mesh.weights.len);
    var empty = try deleteFaces(a, quad, &.{0});
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.owned.mesh.faceCount());
    try std.testing.expectEqual(@as(usize, 4), empty.owned.mesh.positions.len);
}
fn allocationExercise(a: Allocator) !void {
    var graph = try adjacency(a, quad);
    defer graph.deinit();
    var split = try triangulateConvex(a, quad, &.{0});
    defer split.deinit();
    var deletion = try deleteFaces(a, split.owned.mesh, &.{0});
    defer deletion.deinit();
}
test "topology allocation failures are atomic and leak-free" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

test "triangulation rejects concavity, self intersection and nonplanarity" {
    const a = std.testing.allocator;
    var shape = quad;
    shape.positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0.2, 0.2, 0 }, .{ 0, 1, 0 } };
    try std.testing.expectError(error.NonConvexPolygon, triangulateConvex(a, shape, &.{0}));
    shape.positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0.2 }, .{ 0, 1, 0 } };
    try std.testing.expectError(error.NonPlanarPolygon, triangulateConvex(a, shape, &.{0}));
    const star = g.Mesh{ .positions = &.{ .{ 0, 1, 0 }, .{ -0.95, 0.31, 0 }, .{ -0.59, -0.81, 0 }, .{ 0.59, -0.81, 0 }, .{ 0.95, 0.31, 0 } }, .face_offsets = &.{ 0, 5 }, .corner_vertices = &.{ 0, 2, 4, 1, 3 } };
    try std.testing.expectError(error.NonConvexPolygon, triangulateConvex(a, star, &.{0}));
}

/// Reverse each face and gather every corner channel consistently.
pub fn reverseWinding(backing: Allocator, source: g.Mesh) !Edit {
    var owned = try io.clone(backing, source);
    errdefer owned.deinit();
    const a = owned.arena.allocator();
    const corners = try a.alloc(u32, source.corner_vertices.len);
    const faces = try a.alloc(u32, source.faceCount());
    for (faces, 0..) |*face, fi| {
        face.* = @intCast(fi);
        const start = source.face_offsets[fi];
        const end = source.face_offsets[fi + 1];
        for (start..end) |ci| corners[ci] = @intCast(end - 1 - (ci - start));
    }
    return finish(&owned, source, try a.dupe(u32, source.face_offsets), faces, corners);
}
