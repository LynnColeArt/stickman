//! Owned topology edits with common vertex/corner/face provenance and attributes.
const std = @import("std");
const g = @import("root.zig");
const io = @import("mesh_io.zig");
const remap = @import("remap.zig");
const polygon = @import("polygon.zig");
const Allocator = std.mem.Allocator;

pub const Result = struct {
    owned: io.OwnedMesh,
    vertex_map: remap.Map,
    corner_map: remap.Map,
    /// Positions use vertex_map plus these offsets. Relative shape deltas use
    /// vertex_map alone; absolute shape snapshots use the map plus offsets.
    position_offsets: []const g.Vec3,
    face_sources: []const u32,
    old_to_new: []const u32,
    source_normals_invalidated: bool,
    pub fn deinit(self: *Result) void {
        self.owned.deinit();
        self.* = undefined;
    }
};

const Rows = struct {
    allow_negative: bool = false,
    offsets: std.ArrayList(u32) = .empty,
    sources: std.ArrayList(u32) = .empty,
    coefficients: std.ArrayList(f32) = .empty,
    fn init(a: Allocator) !Rows {
        var rows = Rows{};
        try rows.offsets.append(a, 0);
        return rows;
    }
    fn append(self: *Rows, a: Allocator, ids: []const u32, weights: []const f32) !u32 {
        if (ids.len != weights.len or ids.len == 0) return error.InvalidRemap;
        const index = std.math.cast(u32, self.offsets.items.len - 1) orelse return error.MeshTooLarge;
        try self.sources.appendSlice(a, ids);
        try self.coefficients.appendSlice(a, weights);
        try self.offsets.append(a, std.math.cast(u32, self.sources.items.len) orelse return error.MeshTooLarge);
        return index;
    }
    fn view(self: Rows) remap.Map {
        return .{ .offsets = self.offsets.items, .sources = self.sources.items, .coefficients = self.coefficients.items, .allow_negative = self.allow_negative };
    }
};

const Builder = struct {
    owned: io.OwnedMesh,
    source: g.Mesh,
    vertices: Rows,
    corners: Rows,
    shifts: std.ArrayList(g.Vec3) = .empty,
    corner_vertices: std.ArrayList(u32) = .empty,
    face_offsets: std.ArrayList(u32) = .empty,
    face_sources: std.ArrayList(u32) = .empty,
    fn init(backing: Allocator, source: g.Mesh) !Builder {
        var result = Builder{ .owned = try io.clone(backing, source), .source = source, .vertices = .{}, .corners = .{} };
        errdefer result.owned.deinit();
        const a = result.allocator();
        result.vertices = try Rows.init(a);
        result.corners = try Rows.init(a);
        try result.face_offsets.append(a, 0);
        return result;
    }
    fn allocator(self: *Builder) Allocator {
        return self.owned.arena.allocator();
    }
    fn vertex(self: *Builder, ids: []const u32, weights: []const f32, shift: g.Vec3) !u32 {
        const a = self.allocator();
        const id = try self.vertices.append(a, ids, weights);
        try self.shifts.append(a, shift);
        return id;
    }
    fn originalVertices(self: *Builder) ![]u32 {
        const ids = try self.allocator().alloc(u32, self.source.positions.len);
        for (ids, 0..) |*id, i| id.* = try self.vertex(&.{@intCast(i)}, &.{1}, .{ 0, 0, 0 });
        return ids;
    }
    fn corner(self: *Builder, vertex_id: u32, source_corners: []const u32, coefficients: []const f32) !void {
        _ = try self.corners.append(self.allocator(), source_corners, coefficients);
        try self.corner_vertices.append(self.allocator(), vertex_id);
    }
    fn endFace(self: *Builder, source_face: u32) !void {
        try self.face_sources.append(self.allocator(), source_face);
        try self.face_offsets.append(self.allocator(), std.math.cast(u32, self.corner_vertices.items.len) orelse return error.MeshTooLarge);
    }
    fn copyFace(self: *Builder, fi: usize, vertices: []const u32, reverse: bool) !void {
        const start = self.source.face_offsets[fi];
        const end = self.source.face_offsets[fi + 1];
        for (0..end - start) |j| {
            const ci = if (reverse) end - 1 - j else start + j;
            try self.corner(vertices[self.source.corner_vertices[ci]], &.{@intCast(ci)}, &.{1});
        }
        try self.endFace(@intCast(fi));
    }
    fn gather(comptime T: type, a: Allocator, source: []const T, faces: []const u32) ![]const T {
        if (source.len == 0) return &.{};
        const output = try a.alloc(T, faces.len);
        for (output, faces) |*out, id| out.* = source[id];
        return output;
    }
    fn finish(self: *Builder, old_to_new: []const u32, changed: bool) !Result {
        const a = self.allocator();
        const vertex_map = self.vertices.view();
        const corner_map = self.corners.view();
        const positions = try vertex_map.vectors(a, self.source.positions);
        for (positions, self.shifts.items) |*p, shift| for (0..3) |axis| {
            p[axis] = try g.math.checkedFloat(@as(f64, p[axis]) + shift[axis]);
        };
        try corner_map.validate(self.source.corner_vertices.len);
        var mesh = self.owned.mesh;
        mesh.positions = positions;
        mesh.face_offsets = self.face_offsets.items;
        mesh.corner_vertices = self.corner_vertices.items;
        var uv_values: std.ArrayList(g.Vec2) = .empty;
        try uv_values.appendSlice(a, self.source.uv_coordinates);
        if (self.source.corner_uvs.len != 0) {
            const corner_uvs = try a.alloc(?u32, corner_map.count());
            for (corner_uvs, 0..) |*out, i| {
                const start = corner_map.offsets[i];
                const end = corner_map.offsets[i + 1];
                if (end - start == 1) {
                    out.* = self.source.corner_uvs[corner_map.sources[start]];
                    continue;
                }
                var total: f64 = 0;
                var uv: [2]f64 = .{ 0, 0 };
                var missing: usize = 0;
                for (corner_map.sources[start..end], corner_map.coefficients[start..end]) |source, w| {
                    total += w;
                    if (self.source.corner_uvs[source]) |id| {
                        for (0..2) |axis| uv[axis] += @as(f64, self.source.uv_coordinates[id][axis]) * w;
                    } else missing += 1;
                }
                if (missing != 0) {
                    if (missing != end - start) return error.PartialUvInterpolation;
                    out.* = null;
                    continue;
                }
                out.* = std.math.cast(u32, uv_values.items.len) orelse return error.MeshTooLarge;
                try uv_values.append(a, .{ try g.math.checkedFloat(uv[0] / total), try g.math.checkedFloat(uv[1] / total) });
            }
            mesh.corner_uvs = corner_uvs;
        }
        mesh.uv_coordinates = uv_values.items;
        mesh.face_materials = try gather(?u32, a, self.source.face_materials, self.face_sources.items);
        mesh.face_sets = try gather(?u32, a, self.source.face_sets, self.face_sources.items);
        mesh.face_objects = try gather(?u32, a, self.source.face_objects, self.face_sources.items);
        mesh.face_smooth = try gather(bool, a, self.source.face_smooth, self.face_sources.items);
        if (changed) {
            var lookup = std.AutoHashMap(u64, f32).init(a);
            for (self.source.weights) |w| {
                const entry = try lookup.getOrPut((@as(u64, w.vertex) << 32) | w.group);
                if (entry.found_existing) return error.DuplicateInfluence;
                entry.value_ptr.* = w.weight;
            }
            var weights: std.ArrayList(g.Influence) = .empty;
            for (0..vertex_map.count()) |v| {
                const start = vertex_map.offsets[v];
                const end = vertex_map.offsets[v + 1];
                var total: f64 = 0;
                for (vertex_map.coefficients[start..end]) |w| total += w;
                for (0..mesh.group_names.len) |group| {
                    var value: f64 = 0;
                    for (vertex_map.sources[start..end], vertex_map.coefficients[start..end]) |source, w| value += @as(f64, lookup.get((@as(u64, source) << 32) | group) orelse 0) * w;
                    const weight = try g.math.checkedFloat(value / total);
                    if (weight > 0) try weights.append(a, .{ .vertex = @intCast(v), .group = @intCast(group), .weight = weight });
                }
            }
            mesh.weights = weights.items;
            mesh.normal_coordinates = &.{};
            mesh.corner_normals = &.{};
        }
        mesh.attributes = try g.attributes.remap(a, self.source.attributes, vertex_map, corner_map, self.face_sources.items);
        try mesh.validate();
        self.owned.mesh = mesh;
        return .{ .owned = self.owned, .vertex_map = vertex_map, .corner_map = corner_map, .position_offsets = self.shifts.items, .face_sources = self.face_sources.items, .old_to_new = old_to_new, .source_normals_invalidated = changed and (self.source.normal_coordinates.len != 0 or self.source.corner_normals.len != 0) };
    }
};

fn mask(a: Allocator, count: usize, selected: []const u32) ![]bool {
    const result = try a.alloc(bool, count);
    @memset(result, false);
    for (selected) |id| {
        if (id >= count) return error.InvalidSelection;
        result[id] = true;
    }
    return result;
}

/// Individual even-distance inset, zero depth, with mean-value interpolation.
/// Each selected polygon must be strictly convex and planar. Reject thicknesses
/// that erase an edge, invert a ring or leave its inward offset half-planes.
pub fn insetFaces(backing: Allocator, source: g.Mesh, selected: []const u32, thickness: f32) !Result {
    if (!std.math.isFinite(thickness) or thickness <= 0) return error.InvalidInsetThickness;
    var b = try Builder.init(backing, source);
    errdefer b.owned.deinit();
    const a = b.allocator();
    const marked = try mask(a, source.faceCount(), selected);
    const original = try b.originalVertices();
    var changed = false;
    for (marked, 0..) |chosen, fi| {
        if (!chosen) {
            try b.copyFace(fi, original, false);
            continue;
        }
        changed = true;
        const start = source.face_offsets[fi];
        const end = source.face_offsets[fi + 1];
        const ids = source.corner_vertices[start..end];
        const frame = try polygon.validate(source.positions, ids);
        const inward = try a.alloc(polygon.Vec, ids.len);
        const points = try a.alloc(g.Vec3, ids.len);
        const inner = try a.alloc(u32, ids.len);
        const corners = try a.alloc(u32, ids.len);
        const rows = try a.alloc([]const f32, ids.len);
        const ring_ids = try a.alloc(u32, ids.len);
        for (ids, 0..) |id, i| {
            const next = ids[(i + 1) % ids.len];
            inward[i] = try polygon.unit(polygon.cross(frame.normal, polygon.vector(source.positions[next]) - polygon.vector(source.positions[id])));
            corners[i] = @intCast(start + i);
            ring_ids[i] = @intCast(i);
        }
        for (ids, 0..) |id, i| {
            const previous = inward[(i + ids.len - 1) % ids.len];
            const denominator = 1 + polygon.dot(previous, inward[i]);
            if (denominator <= 0) return error.InvalidInsetThickness;
            const point = polygon.vector(source.positions[id]) + (previous + inward[i]) * @as(polygon.Vec, @splat(@as(f64, thickness) / denominator));
            inline for (0..3) |axis| points[i][axis] = try g.math.checkedFloat(point[axis]);
            // Every new corner must remain in every offset half-plane. A narrow
            // feature may disappear before the source polygon's overall center.
            for (ids, inward) |edge_start, normal| {
                const distance = polygon.dot(point - polygon.vector(source.positions[edge_start]), normal);
                if (distance < @as(f64, thickness) * (1 - 1e-9)) return error.InvalidInsetThickness;
            }
            rows[i] = try polygon.meanValue(a, source.positions, ids, point);
            inner[i] = try b.vertex(ids, rows[i], .{ 0, 0, 0 });
        }
        const inner_frame = polygon.validate(points, ring_ids) catch return error.InvalidInsetThickness;
        if (polygon.dot(inner_frame.normal, frame.normal) <= 0) return error.InvalidInsetThickness;
        // A ring can reverse both axes and retain winding; each corresponding
        // edge must also keep its direction, excluding past-center insets.
        for (ids, 0..) |id, i| {
            const j = (i + 1) % ids.len;
            if (polygon.dot(polygon.vector(points[j]) - polygon.vector(points[i]), polygon.vector(source.positions[ids[j]]) - polygon.vector(source.positions[id])) <= 0) return error.InvalidInsetThickness;
            try b.corner(inner[i], corners, rows[i]);
        }
        try b.endFace(@intCast(fi));
        for (ids, 0..) |id, i| {
            const j = (i + 1) % ids.len;
            try b.corner(original[id], &.{corners[i]}, &.{1});
            try b.corner(original[ids[j]], &.{corners[j]}, &.{1});
            try b.corner(inner[j], corners, rows[j]);
            try b.corner(inner[i], corners, rows[i]);
            try b.endFace(@intCast(fi));
        }
    }
    return b.finish(original, changed);
}

/// Translate a duplicated face region. keep_base=true retains reversed base
/// faces; false removes them. New side walls inherit each boundary face's
/// attributes and collapse its edge UVs along the extrusion direction.
pub fn extrudeFaces(backing: Allocator, source: g.Mesh, selected: []const u32, delta: g.Vec3, keep_base: bool) !Result {
    for (delta) |x| if (!std.math.isFinite(x)) return error.NonFiniteTranslation;
    var b = try Builder.init(backing, source);
    errdefer b.owned.deinit();
    const a = b.allocator();
    const selected_faces = try mask(a, source.faceCount(), selected);
    var graph = try g.topology.adjacency(backing, source);
    defer graph.deinit();
    const original = try b.originalVertices();
    const duplicates = try a.alloc(?u32, source.positions.len);
    @memset(duplicates, null);
    const edge_uses = try a.alloc(u32, graph.edges.len);
    @memset(edge_uses, 0);
    const orientation_balance = try a.alloc(i32, graph.edges.len);
    @memset(orientation_balance, 0);
    var changed = false;
    for (selected_faces, 0..) |chosen, fi| if (chosen) {
        changed = true;
        for (source.face_offsets[fi]..source.face_offsets[fi + 1]) |ci| {
            const v = source.corner_vertices[ci];
            if (duplicates[v] == null) duplicates[v] = try b.vertex(&.{v}, &.{1}, delta);
            const edge = graph.corner_edges[ci];
            edge_uses[edge] += 1;
            orientation_balance[edge] += if (v == graph.edges[edge].vertices[0]) @as(i32, 1) else -1;
            if (graph.edges[edge].face_count > 2 or edge_uses[edge] > 2) return error.NonManifoldExtrusion;
        }
    };
    // Adjacent selected faces must traverse shared edges in opposite directions.
    for (edge_uses, orientation_balance) |uses, balance| if (uses == 2 and balance != 0) return error.InconsistentWinding;
    for (selected_faces, 0..) |chosen, fi| {
        if (!chosen or keep_base) try b.copyFace(fi, original, chosen);
    }
    for (selected_faces, 0..) |chosen, fi| if (chosen) {
        const start = source.face_offsets[fi];
        const end = source.face_offsets[fi + 1];
        for (start..end) |ci| try b.corner(duplicates[source.corner_vertices[ci]].?, &.{@intCast(ci)}, &.{1});
        try b.endFace(@intCast(fi));
        for (start..end) |ci| if (edge_uses[graph.corner_edges[ci]] == 1) {
            const next = if (ci + 1 == end) start else ci + 1;
            const va = source.corner_vertices[ci];
            const vb = source.corner_vertices[next];
            const ids = [_]u32{ va, vb, duplicates[vb].?, duplicates[va].? };
            const corners = [_]u32{ @intCast(ci), @intCast(next), @intCast(next), @intCast(ci) };
            for (ids, corners) |id, corner| try b.corner(id, &.{corner}, &.{1});
            try b.endFace(@intCast(fi));
        };
    };
    return b.finish(original, changed);
}

/// One level of linear quad subdivision. Original vertices stay fixed; edge
/// midpoints are shared and face centers average all four original corners.
/// Neighboring unselected polygons gain edge corners to avoid T junctions.
pub fn subdivideQuads(backing: Allocator, source: g.Mesh, selected: []const u32) !Result {
    var b = try Builder.init(backing, source);
    errdefer b.owned.deinit();
    const a = b.allocator();
    const selected_faces = try mask(a, source.faceCount(), selected);
    const original = try b.originalVertices();
    var graph = try g.topology.adjacency(backing, source);
    defer graph.deinit();
    const midpoints = try a.alloc(?u32, graph.edges.len);
    @memset(midpoints, null);
    const centers = try a.alloc(?u32, source.faceCount());
    @memset(centers, null);
    var changed = false;
    for (selected_faces, 0..) |chosen, fi| if (chosen) {
        changed = true;
        if (source.face_offsets[fi + 1] - source.face_offsets[fi] != 4) return error.QuadRequired;
        for (source.face_offsets[fi]..source.face_offsets[fi + 1]) |ci| {
            const edge = graph.corner_edges[ci];
            if (midpoints[edge] == null) midpoints[edge] = try b.vertex(&graph.edges[edge].vertices, &.{ 0.5, 0.5 }, .{ 0, 0, 0 });
        }
    };
    for (selected_faces, 0..) |chosen, fi| if (chosen) {
        centers[fi] = try b.vertex(source.corner_vertices[source.face_offsets[fi]..source.face_offsets[fi + 1]], &.{ 0.25, 0.25, 0.25, 0.25 }, .{ 0, 0, 0 });
    };
    for (selected_faces, 0..) |chosen, fi| {
        const start = source.face_offsets[fi];
        const end = source.face_offsets[fi + 1];
        if (chosen) {
            const corner_ids = [_]u32{ start, start + 1, start + 2, start + 3 };
            for (0..4) |j| {
                const ci = start + j;
                const next = start + (j + 1) % 4;
                const prev = start + (j + 3) % 4;
                try b.corner(source.corner_vertices[ci], &.{@intCast(ci)}, &.{1});
                try b.corner(midpoints[graph.corner_edges[ci]].?, &.{ @intCast(ci), @intCast(next) }, &.{ 0.5, 0.5 });
                try b.corner(centers[fi].?, &corner_ids, &.{ 0.25, 0.25, 0.25, 0.25 });
                try b.corner(midpoints[graph.corner_edges[prev]].?, &.{ @intCast(prev), @intCast(ci) }, &.{ 0.5, 0.5 });
                try b.endFace(@intCast(fi));
            }
        } else {
            for (start..end) |ci| {
                const next = if (ci + 1 == end) start else ci + 1;
                try b.corner(source.corner_vertices[ci], &.{@intCast(ci)}, &.{1});
                if (midpoints[graph.corner_edges[ci]]) |id| try b.corner(id, &.{ @intCast(ci), @intCast(next) }, &.{ 0.5, 0.5 });
            }
            try b.endFace(@intCast(fi));
        }
    }
    return b.finish(original, changed);
}

pub const Weld = struct { source: u32, target: u32 };
/// Explicit target-preserving weld. Chains resolve to a surviving target;
/// cycles/conflicting assignments fail. UV corners keep their face-local data.
/// Consecutive duplicate corners collapse; faces with <3 distinct vertices are
/// dropped. Nonconsecutive repeated vertices fail instead of splitting a face.
pub fn weldVertices(backing: Allocator, source: g.Mesh, pairs: []const Weld) !Result {
    var b = try Builder.init(backing, source);
    errdefer b.owned.deinit();
    const a = b.allocator();
    const target = try a.alloc(u32, source.positions.len);
    for (target, 0..) |*id, i| id.* = @intCast(i);
    const assigned = try a.alloc(bool, target.len);
    @memset(assigned, false);
    for (pairs) |pair| {
        if (pair.source >= target.len or pair.target >= target.len) return error.InvalidWeld;
        if (assigned[pair.source] and target[pair.source] != pair.target) return error.ConflictingWeld;
        assigned[pair.source] = true;
        target[pair.source] = pair.target;
    }
    const resolved = try a.alloc(u32, target.len);
    for (0..target.len) |i| {
        var cursor: u32 = @intCast(i);
        var steps: usize = 0;
        while (target[cursor] != cursor) {
            cursor = target[cursor];
            steps += 1;
            if (steps > target.len) return error.CyclicWeld;
        }
        resolved[i] = cursor;
    }
    const old_to_new = try a.alloc(u32, target.len);
    @memset(old_to_new, std.math.maxInt(u32));
    for (resolved, 0..) |id, i| if (id == i) {
        old_to_new[i] = try b.vertex(&.{@intCast(i)}, &.{1}, .{ 0, 0, 0 });
    };
    for (resolved, 0..) |id, i| old_to_new[i] = old_to_new[id];
    return weldFaces(&b, old_to_new);
}

// Shared conservative polygon admission for target welds and component collapse.
fn weldFaces(b: *Builder, old_to_new: []const u32) !Result {
    const a = b.allocator();
    const source = b.source;
    var face_sets = std.StringHashMap(void).init(a);
    for (0..source.faceCount()) |fi| {
        var corners: std.ArrayList(u32) = .empty;
        for (source.face_offsets[fi]..source.face_offsets[fi + 1]) |ci| {
            const id = old_to_new[source.corner_vertices[ci]];
            if (corners.items.len == 0 or old_to_new[source.corner_vertices[corners.items[corners.items.len - 1]]] != id) {
                try corners.append(a, @intCast(ci));
            } else {
                // A collapsed cyclic run retains its last original corner's
                // face-local UV data, independently of the surviving vertex.
                corners.items[corners.items.len - 1] = @intCast(ci);
            }
        }
        if (corners.items.len > 1 and old_to_new[source.corner_vertices[corners.items[0]]] == old_to_new[source.corner_vertices[corners.items[corners.items.len - 1]]]) _ = corners.pop();
        if (corners.items.len < 3) continue;
        for (corners.items, 0..) |ci, j| for (corners.items[0..j]) |other| if (old_to_new[source.corner_vertices[ci]] == old_to_new[source.corner_vertices[other]]) return error.NonSimpleWeldFace;
        if (b.vertices.view().count() != source.positions.len) {
            const ids = try a.alloc(u32, corners.items.len);
            for (ids, corners.items) |*id, ci| id.* = old_to_new[source.corner_vertices[ci]];
            std.mem.sort(u32, ids, {}, std.sort.asc(u32));
            const key = std.mem.sliceAsBytes(ids);
            const entry = try face_sets.getOrPut(key);
            if (entry.found_existing) return error.DuplicateWeldFace;
        }
        for (corners.items) |ci| try b.corner(old_to_new[source.corner_vertices[ci]], &.{ci}, &.{1});
        try b.endFace(@intCast(fi));
    }
    return b.finish(old_to_new, b.vertices.view().count() != source.positions.len);
}

/// Collapse disjoint original edges to their midpoints. The lower source vertex
/// retains its weights/vector attributes; the positional displacement is explicit
/// in position_offsets. Connected collapse chains require a separate contract.
pub fn collapseEdges(backing: Allocator, source: g.Mesh, selected: []const u32) !Result {
    var graph = try g.topology.adjacency(backing, source);
    defer graph.deinit();
    var temp = std.heap.ArenaAllocator.init(backing);
    defer temp.deinit();
    const a = temp.allocator();
    const marked = try mask(a, graph.edges.len, selected);
    const used = try a.alloc(bool, source.positions.len);
    @memset(used, false);
    var pairs: std.ArrayList(Weld) = .empty;
    for (marked, graph.edges) |chosen, edge| if (chosen) {
        const lo = edge.vertices[0];
        const hi = edge.vertices[1];
        if (used[lo] or used[hi]) return error.OverlappingCollapseEdges;
        used[lo] = true;
        used[hi] = true;
        try pairs.append(a, .{ .source = hi, .target = lo });
    };
    var result = try weldVertices(backing, source, pairs.items);
    errdefer result.deinit();
    const owned = result.owned.arena.allocator();
    const positions = try owned.dupe(g.Vec3, result.owned.mesh.positions);
    const shifts = try owned.dupe(g.Vec3, result.position_offsets);
    for (pairs.items) |pair| {
        const output = result.old_to_new[pair.target];
        for (0..3) |axis| {
            const midpoint = (@as(f64, source.positions[pair.source][axis]) + source.positions[pair.target][axis]) * 0.5;
            positions[output][axis] = try g.math.checkedFloat(midpoint);
            shifts[output][axis] = try g.math.checkedFloat(@as(f64, positions[output][axis]) - source.positions[pair.target][axis]);
        }
    }
    result.owned.mesh.positions = positions;
    result.position_offsets = shifts;
    try result.owned.mesh.validate();
    return result;
}

/// Distance-based target-preserving merge with explicitly protected keepers.
/// Each selected non-keeper must have at most one keeper strictly inside the
/// radius. Ambiguous candidate targets fail instead of choosing KD-tree order.
pub fn mergeByDistance(backing: Allocator, source: g.Mesh, selected: []const u32, keepers: []const u32, distance: f32) !Result {
    if (!std.math.isFinite(distance) or distance < 0) return error.InvalidMergeDistance;
    try source.validate();
    var temp = std.heap.ArenaAllocator.init(backing);
    defer temp.deinit();
    const a = temp.allocator();
    const vertices = try g.mesh_ops.selectVertices(a, source, .vertex, selected);
    const anchors = try g.mesh_ops.selectVertices(a, source, .vertex, keepers);
    if (vertices.len != 0 and anchors.len == 0) return error.EmptyMergeKeepers;
    const protected = try a.alloc(bool, source.positions.len);
    @memset(protected, false);
    for (anchors) |id| protected[id] = true;
    const radius2 = @as(f64, distance) * distance;
    var pairs: std.ArrayList(Weld) = .empty;
    for (vertices) |vertex| {
        if (protected[vertex]) continue;
        var target: ?u32 = null;
        for (anchors) |anchor| {
            var squared: f64 = 0;
            for (source.positions[vertex], source.positions[anchor]) |x, y| {
                const d = @as(f64, x) - y;
                squared += d * d;
            }
            if (squared < radius2) {
                if (target != null) return error.AmbiguousMergeTarget;
                target = anchor;
            }
        }
        if (target) |id| try pairs.append(a, .{ .source = vertex, .target = id });
    }
    return weldVertices(backing, source, pairs.items);
}

fn matchingBoundaryUv(source: g.Mesh, first: u32, second: u32) !void {
    if (source.corner_uvs.len == 0) return;
    const ua = source.corner_uvs[first];
    const ub = source.corner_uvs[second];
    if ((ua == null) != (ub == null)) return error.PartialUvInterpolation;
    if (ua) |id| for (source.uv_coordinates[id], source.uv_coordinates[ub.?]) |x, y| {
        if (@abs(@as(f64, x) - y) > 1e-6) return error.AmbiguousBoundaryUv;
    };
}

/// Fill one consistently wound convex planar boundary. UVs must be continuous
/// at its vertices; face attributes are copied from an explicit template face.
/// No vertices are created. Ambiguous seams, branches and multiple loops fail.
pub fn fillHole(backing: Allocator, source: g.Mesh, selected_edges: []const u32, attribute_face: u32) !Result {
    var b = try Builder.init(backing, source);
    errdefer b.owned.deinit();
    const a = b.allocator();
    var graph = try g.topology.adjacency(backing, source);
    defer graph.deinit();
    const marked = try mask(a, graph.edges.len, selected_edges);
    const original = try b.originalVertices();
    var count: usize = 0;
    for (marked) |flag| if (flag) {
        count += 1;
    };
    for (0..source.faceCount()) |fi| try b.copyFace(fi, original, false);
    if (count == 0) return b.finish(original, false);
    if (attribute_face >= source.faceCount()) return error.InvalidAttributeFace;
    const degree = try a.alloc(u8, source.positions.len);
    @memset(degree, 0);
    const next_vertex = try a.alloc(?u32, source.positions.len);
    @memset(next_vertex, null);
    const outgoing_corner = try a.alloc(?u32, source.positions.len);
    @memset(outgoing_corner, null);
    const incoming_corner = try a.alloc(?u32, source.positions.len);
    @memset(incoming_corner, null);
    for (marked, graph.edges, 0..) |chosen, edge, ei| if (chosen) {
        if (edge.face_count != 1) return error.NotBoundaryEdge;
        for (edge.vertices) |id| {
            if (degree[id] >= 2) return error.BranchedBoundary;
            degree[id] += 1;
        }
        const face = graph.edge_faces[graph.edge_face_offsets[ei]];
        for (source.face_offsets[face]..source.face_offsets[face + 1]) |ci| if (graph.corner_edges[ci] == ei) {
            const cj = if (ci + 1 == source.face_offsets[face + 1]) source.face_offsets[face] else ci + 1;
            const va = source.corner_vertices[ci];
            const vb = source.corner_vertices[cj];
            if (next_vertex[vb] != null or incoming_corner[va] != null) return error.InconsistentBoundaryWinding;
            next_vertex[vb] = va;
            outgoing_corner[vb] = @intCast(cj);
            incoming_corner[va] = @intCast(ci);
        };
    };
    var first: ?u32 = null;
    for (degree, 0..) |d, i| if (d != 0) {
        if (d != 2) return error.OpenBoundary;
        if (first == null) first = @intCast(i);
        try matchingBoundaryUv(source, outgoing_corner[i] orelse return error.InconsistentBoundaryWinding, incoming_corner[i] orelse return error.InconsistentBoundaryWinding);
    };
    const visited = try a.alloc(bool, source.positions.len);
    @memset(visited, false);
    var loop: std.ArrayList(u32) = .empty;
    var current = first orelse return error.OpenBoundary;
    while (!visited[current]) {
        visited[current] = true;
        try loop.append(a, current);
        current = next_vertex[current] orelse return error.OpenBoundary;
    }
    if (current != first.? or loop.items.len != count) return error.DisconnectedBoundary;
    if (count < 3) return error.DegenerateBoundary;
    for (0..source.faceCount()) |fi| {
        const start = source.face_offsets[fi];
        const end = source.face_offsets[fi + 1];
        if (end - start != count) continue;
        var same = true;
        for (source.corner_vertices[start..end]) |vertex| same = same and visited[vertex];
        if (same) return error.BoundaryAlreadyFaced;
    }
    const offsets = [_]u32{ 0, std.math.cast(u32, count) orelse return error.MeshTooLarge };
    const boundary = g.Mesh{ .positions = source.positions, .face_offsets = &offsets, .corner_vertices = loop.items };
    // Reuse the established convex/planar domain validator; discard its temporary
    // triangles because the public hole-fill result remains one polygon.
    var checked = try g.topology.triangulateConvex(backing, boundary, &.{0});
    defer checked.deinit();
    for (loop.items) |vertex| try b.corner(vertex, &.{outgoing_corner[vertex].?}, &.{1});
    try b.endFace(attribute_face);
    return b.finish(original, true);
}

const quad = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 4 }, .corner_vertices = &.{ 0, 1, 2, 3 }, .uv_coordinates = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }, .corner_uvs = &.{ 0, 1, 2, 3 }, .group_names = &.{ "root", "tip" }, .weights = &.{ .{ .vertex = 0, .group = 0, .weight = 1 }, .{ .vertex = 2, .group = 1, .weight = 1 } } };
test "extrusion and quad subdivision propagate shape, skin and corner data" {
    const a = std.testing.allocator;
    var extruded = try extrudeFaces(a, quad, &.{0}, .{ 0, 0, 1 }, true);
    defer extruded.deinit();
    try std.testing.expectEqual(@as(usize, 8), extruded.owned.mesh.positions.len);
    try std.testing.expectEqual(@as(usize, 6), extruded.owned.mesh.faceCount());
    try std.testing.expectEqual(g.Vec3{ 0, 0, 1 }, extruded.owned.mesh.positions[4]);
    var divided = try subdivideQuads(a, quad, &.{0});
    defer divided.deinit();
    try std.testing.expectEqual(@as(usize, 9), divided.owned.mesh.positions.len);
    try std.testing.expectEqual(@as(usize, 4), divided.owned.mesh.faceCount());
    try std.testing.expectEqual(g.Vec3{ 0.5, 0.5, 0 }, divided.owned.mesh.positions[8]);
    const shape = try divided.vertex_map.vectors(a, &.{ .{ 0, 0, 0 }, .{ 0, 0, 2 }, .{ 0, 0, 4 }, .{ 0, 0, 6 } });
    defer a.free(shape);
    try std.testing.expectEqual(g.Vec3{ 0, 0, 3 }, shape[8]);
    var welded = try weldVertices(a, quad, &.{.{ .source = 1, .target = 0 }});
    defer welded.deinit();
    try std.testing.expectEqual(@as(usize, 3), welded.owned.mesh.positions.len);
    try std.testing.expectEqual(@as(usize, 1), welded.owned.mesh.faceCount());
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 1, 2 }, welded.old_to_new);
    try std.testing.expectEqual(@as(u32, 1), welded.corner_map.sources[0]);
    var wrap = try weldVertices(a, quad, &.{.{ .source = 3, .target = 0 }});
    defer wrap.deinit();
    try std.testing.expectEqual(@as(u32, 0), wrap.corner_map.sources[0]);
    try std.testing.expectError(error.CyclicWeld, weldVertices(a, quad, &.{ .{ .source = 0, .target = 1 }, .{ .source = 1, .target = 0 } }));
}
fn allocationExercise(a: Allocator) !void {
    var inset = try insetFaces(a, quad, &.{0}, 0.2);
    defer inset.deinit();
    var extruded = try extrudeFaces(a, quad, &.{0}, .{ 0, 0, 1 }, false);
    defer extruded.deinit();
    var divided = try subdivideQuads(a, quad, &.{0});
    defer divided.deinit();
    var welded = try weldVertices(a, quad, &.{.{ .source = 1, .target = 0 }});
    defer welded.deinit();
    const shape = try divided.vertex_map.vectors(a, quad.positions);
    defer a.free(shape);
    const selection = try divided.vertex_map.selection(a, &.{ true, false, false, false });
    defer a.free(selection);
    var collapsed = try collapseEdges(a, quad, &.{0});
    defer collapsed.deinit();
    var merged = try mergeByDistance(a, quad, &.{1}, &.{0}, 1.01);
    defer merged.deinit();
    var filled = try fillHole(a, hole, &.{ 5, 8, 10, 11 }, 0);
    defer filled.deinit();
}

const hole = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 1 }, .{ 1, 1, 1 }, .{ 0, 1, 1 } }, .face_offsets = &.{ 0, 4, 8, 12, 16, 20 }, .corner_vertices = &.{ 0, 3, 2, 1, 0, 1, 5, 4, 1, 2, 6, 5, 2, 3, 7, 6, 3, 0, 4, 7 } };
test "midpoint collapse retains survivor data and records displacement" {
    const a = std.testing.allocator;
    var result = try collapseEdges(a, quad, &.{ 0, 0 });
    defer result.deinit();
    try std.testing.expectEqual(g.Vec3{ 0.5, 0, 0 }, result.owned.mesh.positions[0]);
    try std.testing.expectEqual(g.Vec3{ 0.5, 0, 0 }, result.position_offsets[0]);
    try std.testing.expectEqual(@as(u32, 0), result.vertex_map.sources[0]);
    try std.testing.expectEqual(@as(f32, 1), result.owned.mesh.weights[0].weight);
    try std.testing.expectError(error.OverlappingCollapseEdges, collapseEdges(a, quad, &.{ 0, 1 }));
}
test "protected distance merging is strict, nontransitive and unambiguous" {
    const a = std.testing.allocator;
    var result = try mergeByDistance(a, quad, &.{1}, &.{0}, 1.01);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 3), result.owned.mesh.positions.len);
    var boundary = try mergeByDistance(a, quad, &.{1}, &.{0}, 1);
    defer boundary.deinit();
    try std.testing.expectEqual(@as(usize, 4), boundary.owned.mesh.positions.len);
    var zero = try mergeByDistance(a, quad, &.{1}, &.{0}, 0);
    defer zero.deinit();
    try std.testing.expectEqual(@as(usize, 4), zero.owned.mesh.positions.len);
    try std.testing.expectError(error.AmbiguousMergeTarget, mergeByDistance(a, quad, &.{1}, &.{ 0, 2 }, 1.1));
    try std.testing.expectError(error.EmptyMergeKeepers, mergeByDistance(a, quad, &.{0}, &.{}, 1));
    try std.testing.expectError(error.InvalidMergeDistance, mergeByDistance(a, quad, &.{0}, &.{1}, -1));
    const chain = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 0.09, 0, 0 }, .{ 0.18, 0, 0 } }, .face_offsets = &.{0}, .corner_vertices = &.{} };
    var anchored = try mergeByDistance(a, chain, &.{ 1, 2 }, &.{0}, 0.1);
    defer anchored.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 1 }, anchored.old_to_new);
    const coincident = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 0, 0, 0 } }, .face_offsets = &.{0}, .corner_vertices = &.{} };
    var no_merge = try mergeByDistance(a, coincident, &.{1}, &.{0}, 0);
    defer no_merge.deinit();
    try std.testing.expectEqual(@as(usize, 2), no_merge.owned.mesh.positions.len);
}
test "one convex hole gains a correctly wound cap without new vertices" {
    const a = std.testing.allocator;
    var graph = try g.topology.adjacency(a, hole);
    defer graph.deinit();
    var selected: std.ArrayList(u32) = .empty;
    defer selected.deinit(a);
    for (graph.edges, 0..) |edge, i| if (edge.face_count == 1) try selected.append(a, @intCast(i));
    var filled = try fillHole(a, hole, selected.items, 0);
    defer filled.deinit();
    try std.testing.expectEqual(@as(usize, 6), filled.owned.mesh.faceCount());
    try std.testing.expectEqual(@as(usize, 8), filled.owned.mesh.positions.len);
    const normals = try g.recalculateNormals(a, filled.owned.mesh);
    defer normals.deinit(a);
    try std.testing.expectEqual(g.Vec3{ 0, 0, 1 }, normals.faces[5]);
    try std.testing.expectError(error.OpenBoundary, fillHole(a, hole, selected.items[0..3], 0));
    try std.testing.expectError(error.BoundaryAlreadyFaced, fillHole(a, quad, &.{ 0, 1, 2, 3 }, 0));
}

test "hole filling rejects discontinuous and partially absent boundary UVs" {
    const a = std.testing.allocator;
    var source = hole;
    var uvs: [9]g.Vec2 = undefined;
    for (hole.positions, 0..) |p, i| uvs[i] = .{ p[0], p[1] };
    uvs[8] = .{ 9, 9 };
    var corners: [20]?u32 = undefined;
    for (&corners, hole.corner_vertices) |*out, id| out.* = id;
    source.uv_coordinates = &uvs;
    source.corner_uvs = &corners;
    var filled = try fillHole(a, source, &.{ 5, 8, 10, 11 }, 0);
    defer filled.deinit();
    try std.testing.expectEqual(@as(usize, 24), filled.owned.mesh.corner_uvs.len);
    corners[7] = 8;
    try std.testing.expectError(error.AmbiguousBoundaryUv, fillHole(a, source, &.{ 5, 8, 10, 11 }, 0));
    corners[7] = null;
    try std.testing.expectError(error.PartialUvInterpolation, fillHole(a, source, &.{ 5, 8, 10, 11 }, 0));
}
test "topology builder allocation failures release all owned channels" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

test "individual inset transports skin UV shapes and selections through convex maps" {
    const a = std.testing.allocator;
    var source = quad;
    source.normal_coordinates = &.{.{ 0, 0, 1 }};
    source.corner_normals = &.{ 0, 0, 0, 0 };
    var result = try insetFaces(a, source, &.{ 0, 0 }, 0.2);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 8), result.owned.mesh.positions.len);
    try std.testing.expectEqual(@as(usize, 5), result.owned.mesh.faceCount());
    try std.testing.expect(result.source_normals_invalidated);
    try std.testing.expectEqual(@as(usize, 0), result.owned.mesh.corner_normals.len);
    for (result.owned.mesh.positions[0..4], source.positions) |actual, original| try std.testing.expectEqual(original, actual);
    for (result.owned.mesh.positions[4], g.Vec3{ 0.2, 0.2, 0 }) |actual, expected| try std.testing.expectApproxEqAbs(expected, actual, 1e-6);
    const mask_values = try result.vertex_map.selection(a, &.{ true, false, false, false });
    defer a.free(mask_values);
    for (mask_values[4..]) |chosen| try std.testing.expect(chosen);
    const vectors = try result.vertex_map.vectors(a, &.{ .{ 0, 0, 2 }, .{ 1, 0, 3 }, .{ 1, 1, 5 }, .{ 0, 1, 4 } });
    defer a.free(vectors);
    for (vectors, result.owned.mesh.positions) |v, point| try std.testing.expectApproxEqAbs(2 + point[0] + 2 * point[1], v[2], 1e-6);
    const uv_id = result.owned.mesh.corner_uvs[0].?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), result.owned.mesh.uv_coordinates[uv_id][0], 1e-6);
    var empty = try insetFaces(a, source, &.{}, 0.2);
    defer empty.deinit();
    try std.testing.expect(!empty.source_normals_invalidated);
    try std.testing.expectEqualSlices(?u32, source.corner_normals, empty.owned.mesh.corner_normals);
}

test "inset rejects inverted rings concavity missing UVs and degenerate triangles" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidInsetThickness, insetFaces(a, quad, &.{0}, 0));
    try std.testing.expectError(error.InvalidInsetThickness, insetFaces(a, quad, &.{0}, 0.5));
    try std.testing.expectError(error.InvalidInsetThickness, insetFaces(a, quad, &.{0}, 0.75));
    var bad = quad;
    bad.positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0.2, 0.2, 0 }, .{ 0, 1, 0 } };
    try std.testing.expectError(error.NonConvexPolygon, insetFaces(a, bad, &.{0}, 0.01));
    bad = quad;
    bad.corner_uvs = &.{ 0, 1, null, 3 };
    try std.testing.expectError(error.PartialUvInterpolation, insetFaces(a, bad, &.{0}, 0.1));
    const triangle = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 } }, .face_offsets = &.{ 0, 3 }, .corner_vertices = &.{ 0, 1, 2 } };
    try std.testing.expectError(error.DegeneratePolygon, insetFaces(a, triangle, &.{0}, 0.1));
    try std.testing.expectError(error.DegeneratePolygon, g.topology.triangulateConvex(a, triangle, &.{0}));
}

fn componentRoot(parents: []u32, vertex: u32) u32 {
    var root = vertex;
    while (parents[root] != root) root = parents[root];
    var cursor = vertex;
    while (parents[cursor] != cursor) {
        const next = parents[cursor];
        parents[cursor] = root;
        cursor = next;
    }
    return root;
}
/// Collapse each selected connected edge component to the average of its edge
/// midpoints. The same degree-weighted source map transports all point channels;
/// unlike legacy disjoint collapse, this explicitly averages skin/shape data.
pub fn collapseConnected(backing: Allocator, source: g.Mesh, selected: []const u32) !Result {
    var b = try Builder.init(backing, source);
    errdefer b.owned.deinit();
    const a = b.allocator();
    var graph = try g.topology.adjacency(backing, source);
    defer graph.deinit();
    const marked = try mask(a, graph.edges.len, selected);
    const parents = try a.alloc(u32, source.positions.len);
    const degree = try a.alloc(u32, parents.len);
    @memset(degree, 0);
    for (parents, 0..) |*id, i| id.* = @intCast(i);
    for (marked, graph.edges) |chosen, edge| if (chosen) {
        if (edge.face_count > 2) return error.NonManifoldCollapseEdge;
        const p = componentRoot(parents, edge.vertices[0]);
        const q = componentRoot(parents, edge.vertices[1]);
        parents[@max(p, q)] = @min(p, q);
        for (edge.vertices) |id| degree[id] += 1;
    };
    const counts = try a.alloc(usize, parents.len + 1);
    @memset(counts, 0);
    for (parents, 0..) |*root, i| {
        root.* = componentRoot(parents, @intCast(i));
        counts[root.* + 1] += 1;
    }
    for (1..counts.len) |i| counts[i] += counts[i - 1];
    const cursors = try a.dupe(usize, counts[0..parents.len]);
    const members = try a.alloc(u32, parents.len);
    for (parents, 0..) |root, i| {
        members[cursors[root]] = @intCast(i);
        cursors[root] += 1;
    }
    const old_to_new = try a.alloc(u32, parents.len);
    for (parents, 0..) |root, i| if (root == i) {
        const ids = members[counts[i]..counts[i + 1]];
        const coefficients = try a.alloc(f32, ids.len);
        var total: f64 = 0;
        for (ids) |id| total += @as(f64, @floatFromInt(degree[id]));
        for (ids, coefficients) |id, *coefficient| coefficient.* = if (total == 0) 1 else @floatCast(@as(f64, @floatFromInt(degree[id])) / total);
        old_to_new[i] = try b.vertex(ids, coefficients, .{ 0, 0, 0 });
    };
    for (parents, 0..) |root, i| old_to_new[i] = old_to_new[root];
    return weldFaces(&b, old_to_new);
}

test "connected collapse maps edge midpoint centroid and all authored point channels" {
    const a = std.testing.allocator;
    const source = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 5, 0, 0 }, .{ 5, 3, 0 }, .{ 0, 3, 0 } }, .face_offsets = &.{ 0, 5 }, .corner_vertices = &.{ 0, 1, 2, 3, 4 }, .attributes = &.{.{ .name = "value", .domain = .point, .data = .{ .scalar = &.{ 0, 2, 5, 8, 9 } } }} };
    var result = try collapseConnected(a, source, &.{ 0, 1, 0 });
    defer result.deinit();
    try std.testing.expectEqual(g.Vec3{ 2.25, 0, 0 }, result.owned.mesh.positions[0]);
    try std.testing.expectEqual(@as(f32, 2.25), result.owned.mesh.attributes[0].data.scalar[0]);
    try std.testing.expectEqual(@as(usize, 3), result.owned.mesh.corner_vertices.len);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 1, 2 }, result.old_to_new);
}
fn connectedAllocation(a: Allocator) !void {
    const source = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 5, 0, 0 }, .{ 5, 3, 0 }, .{ 0, 3, 0 } }, .face_offsets = &.{ 0, 5 }, .corner_vertices = &.{ 0, 1, 2, 3, 4 } };
    var result = try collapseConnected(a, source, &.{ 0, 1 });
    defer result.deinit();
}
test "connected collapse allocation failures release all maps" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, connectedAllocation, .{});
}

fn faceWeights(a: Allocator, source: g.Mesh, ids: []const u32, point: polygon.Vec, signed: bool) ![]const f32 {
    const weights = try a.alloc(f32, ids.len);
    @memset(weights, 0);
    for (ids, 0..) |id, i| {
        const p = polygon.vector(source.positions[id]);
        if (polygon.dot(point - p, point - p) < 1e-18) {
            weights[i] = 1;
            return weights;
        }
        const j = (i + 1) % ids.len;
        const edge = polygon.vector(source.positions[ids[j]]) - p;
        const t = polygon.dot(point - p, edge) / polygon.dot(edge, edge);
        const residual = point - p - edge * @as(polygon.Vec, @splat(t));
        if (t >= 0 and t <= 1 and polygon.dot(residual, residual) < 1e-16) {
            weights[i] = @floatCast(1 - t);
            weights[j] = @floatCast(t);
            return weights;
        }
    }
    const origin = polygon.vector(source.positions[ids[0]]);
    var area: polygon.Vec = @splat(0);
    for (ids, 0..) |id, i| area += polygon.cross(polygon.vector(source.positions[id]) - origin, polygon.vector(source.positions[ids[(i + 1) % ids.len]]) - origin);
    const normal = try polygon.unit(area);
    if (signed) return polygon.meanValueSigned(a, source.positions, ids, point, normal);
    for (ids, 0..) |id, i| {
        const p = polygon.vector(source.positions[id]);
        const edge = polygon.vector(source.positions[ids[(i + 1) % ids.len]]) - p;
        if (polygon.dot(polygon.cross(edge, point - p), normal) < -1e-8) return error.InvalidRegionInterpolation;
    }
    return polygon.meanValue(a, source.positions, ids, point);
}
/// One consistently wound coplanar connected patch, a convex outer boundary
/// (collinear subdivisions allowed), zero depth. Holes/disconnected/concave
/// regions fail; corner interpolation must stay inside each source face.
pub fn insetRegion(backing: Allocator, source: g.Mesh, selected: []const u32, thickness: f32) !Result {
    if (!std.math.isFinite(thickness) or thickness <= 0) return error.InvalidInsetThickness;
    var b = try Builder.init(backing, source);
    errdefer b.owned.deinit();
    b.corners.allow_negative = true;
    const a = b.allocator();
    const marked = try mask(a, source.faceCount(), selected);
    const original = try b.originalVertices();
    var first: ?usize = null;
    for (marked, 0..) |chosen, fi| if (chosen) {
        first = fi;
        break;
    };
    if (first == null) {
        for (0..source.faceCount()) |fi| try b.copyFace(fi, original, false);
        return b.finish(original, false);
    }
    var graph = try g.topology.adjacency(backing, source);
    defer graph.deinit();
    const uses = try a.alloc(u32, graph.edges.len);
    @memset(uses, 0);
    const frame = try polygon.validate(source.positions, source.corner_vertices[source.face_offsets[first.?]..source.face_offsets[first.? + 1]]);
    for (marked, 0..) |chosen, fi| if (chosen) {
        const ids = source.corner_vertices[source.face_offsets[fi]..source.face_offsets[fi + 1]];
        const other = try polygon.validate(source.positions, ids);
        if (polygon.dot(frame.normal, other.normal) < 1 - 1e-8) return error.InvalidRegionPlane;
        for (ids) |id| if (@abs(polygon.dot(polygon.vector(source.positions[id]) - frame.origin, frame.normal)) > 1e-5) return error.InvalidRegionPlane;
        for (source.face_offsets[fi]..source.face_offsets[fi + 1]) |ci| uses[graph.corner_edges[ci]] += 1;
    };
    const outgoing = try a.alloc(?u32, source.positions.len);
    const incoming = try a.alloc(?u32, source.positions.len);
    @memset(outgoing, null);
    @memset(incoming, null);
    var boundary_count: usize = 0;
    for (marked, 0..) |chosen, fi| if (chosen) {
        const start = source.face_offsets[fi];
        const end = source.face_offsets[fi + 1];
        for (start..end) |ci| {
            const edge = graph.corner_edges[ci];
            if (graph.edges[edge].face_count > 2 or uses[edge] > 2) return error.NonManifoldRegion;
            if (uses[edge] != 1) continue;
            const next = if (ci + 1 == end) start else ci + 1;
            const va = source.corner_vertices[ci];
            const vb = source.corner_vertices[next];
            if (outgoing[va] != null or incoming[vb] != null) return error.InvalidRegionBoundary;
            outgoing[va] = @intCast(ci);
            incoming[vb] = @intCast(ci);
            boundary_count += 1;
        }
    };
    if (boundary_count < 3) return error.InvalidRegionBoundary;
    var root: ?u32 = null;
    for (outgoing, 0..) |corner, id| if (corner != null) {
        root = @intCast(id);
        break;
    };
    const ring = try a.alloc(u32, boundary_count);
    var cursor = root.?;
    for (ring, 0..) |*id, i| {
        if (i != 0 and cursor == root.?) return error.InvalidRegionBoundary;
        id.* = cursor;
        const ci = outgoing[cursor] orelse return error.InvalidRegionBoundary;
        const edge = graph.edges[graph.corner_edges[ci]];
        cursor = if (edge.vertices[0] == cursor) edge.vertices[1] else edge.vertices[0];
    }
    if (cursor != root.?) return error.InvalidRegionBoundary;
    const inward = try a.alloc(polygon.Vec, ring.len);
    for (ring, 0..) |id, i| {
        inward[i] = try polygon.unit(polygon.cross(frame.normal, polygon.vector(source.positions[ring[(i + 1) % ring.len]]) - polygon.vector(source.positions[id])));
        for (ring) |other| if (polygon.dot(polygon.vector(source.positions[other]) - polygon.vector(source.positions[id]), inward[i]) < -1e-8) return error.NonConvexRegion;
    }
    const inner = try a.alloc(?u32, source.positions.len);
    @memset(inner, null);
    const points = try a.alloc(polygon.Vec, source.positions.len);
    for (ring, 0..) |id, i| {
        const prev = inward[(i + ring.len - 1) % ring.len];
        const denominator = 1 + polygon.dot(prev, inward[i]);
        if (denominator <= 0) return error.InvalidInsetThickness;
        points[id] = polygon.vector(source.positions[id]) + (prev + inward[i]) * @as(polygon.Vec, @splat(@as(f64, thickness) / denominator));
        for (ring, inward) |start, n| if (polygon.dot(points[id] - polygon.vector(source.positions[start]), n) < @as(f64, thickness) * (1 - 1e-8)) return error.InvalidInsetThickness;
        const weights = try faceWeights(a, source, ring, points[id], false);
        inner[id] = try b.vertex(ring, weights, .{ 0, 0, 0 });
    }
    for (ring, 0..) |id, i| if (polygon.dot(points[ring[(i + 1) % ring.len]] - points[id], polygon.vector(source.positions[ring[(i + 1) % ring.len]]) - polygon.vector(source.positions[id])) <= 0) return error.InvalidInsetThickness;
    for (marked, 0..) |chosen, fi| {
        if (!chosen) {
            try b.copyFace(fi, original, false);
            continue;
        }
        const start = source.face_offsets[fi];
        const end = source.face_offsets[fi + 1];
        const ids = source.corner_vertices[start..end];
        const corners = try a.alloc(u32, ids.len);
        for (corners, 0..) |*ci, i| ci.* = @intCast(start + i);
        const rows = try a.alloc([]const f32, ids.len);
        for (ids, 0..) |id, i| {
            if (inner[id]) |output| {
                rows[i] = try faceWeights(a, source, ids, points[id], true);
                try b.corner(output, corners, rows[i]);
            } else {
                rows[i] = try a.alloc(f32, ids.len);
                @memset(@constCast(rows[i]), 0);
                @constCast(rows[i])[i] = 1;
                try b.corner(original[id], &.{corners[i]}, &.{1});
            }
        }
        try b.endFace(@intCast(fi));
        for (ids, 0..) |id, i| {
            const j = (i + 1) % ids.len;
            if (uses[graph.corner_edges[start + i]] != 1) continue;
            try b.corner(original[id], &.{corners[i]}, &.{1});
            try b.corner(original[ids[j]], &.{corners[j]}, &.{1});
            try b.corner(inner[ids[j]].?, corners, rows[j]);
            try b.corner(inner[id].?, corners, rows[i]);
            try b.endFace(@intCast(fi));
        }
    }
    const result = try b.finish(original, true);
    for (result.face_sources, 0..) |source_face, face| if (marked[source_face]) {
        const ids = result.owned.mesh.corner_vertices[result.owned.mesh.face_offsets[face]..result.owned.mesh.face_offsets[face + 1]];
        const output_frame = polygon.validate(result.owned.mesh.positions, ids) catch return error.InvalidInsetThickness;
        if (polygon.dot(output_frame.normal, frame.normal) <= 0) return error.InvalidInsetThickness;
    };
    return result;
}

/// Unanchored nontransitive radius merge: ascending source IDs become keepers;
/// each later selected point joins its first eligible keeper (strict distance).
/// This deterministic spatial policy does not depend on hash/tree traversal.
pub fn mergeUnanchored(backing: Allocator, source: g.Mesh, selected: []const u32, distance: f32) !Result {
    if (!std.math.isFinite(distance) or distance < 0) return error.InvalidMergeDistance;
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    const a = arena.allocator();
    const ids = try g.mesh_ops.selectVertices(a, source, .vertex, selected);
    var keepers: std.ArrayList(u32) = .empty;
    var pairs: std.ArrayList(Weld) = .empty;
    for (ids) |id| {
        var found: ?u32 = null;
        for (keepers.items) |keeper| {
            var squared: f64 = 0;
            for (source.positions[id], source.positions[keeper]) |x, y| squared += (@as(f64, x) - y) * (@as(f64, x) - y);
            if (@sqrt(squared) < distance) {
                found = keeper;
                break;
            }
        }
        if (found) |keeper| try pairs.append(a, .{ .source = id, .target = keeper }) else try keepers.append(a, id);
    }
    return weldVertices(backing, source, pairs.items);
}

const region_patch = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 }, .{ 2, 1, 0 } }, .face_offsets = &.{ 0, 4, 8 }, .corner_vertices = &.{ 0, 1, 4, 3, 1, 2, 5, 4 }, .attributes = &.{.{ .name = "linear", .domain = .point, .data = .{ .scalar = &.{ 0, 1, 2, 0, 1, 2 } } }} };
fn regionExercise(a: Allocator) !void {
    var result = try insetRegion(a, region_patch, &.{ 0, 1 }, 0.1);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 8), result.owned.mesh.faceCount());
    try std.testing.expectEqual(@as(usize, 12), result.owned.mesh.positions.len);
    for (result.owned.mesh.positions, result.owned.mesh.attributes[0].data.scalar) |p, value| try std.testing.expectApproxEqAbs(p[0], value, 1e-6);
    var merge = try mergeUnanchored(a, region_patch, &.{ 0, 1, 2 }, 1.1);
    defer merge.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 1, 2, 3, 4 }, merge.old_to_new);
}
test "region inset and unanchored merge preserve explicit maps and channel ownership" {
    try regionExercise(std.testing.allocator);
}
test "region and merge allocation failure paths release all output" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, regionExercise, .{});
}
test "region inset rejects vanished rings" {
    try std.testing.expectError(error.InvalidInsetThickness, insetRegion(std.testing.allocator, region_patch, &.{ 0, 1 }, 0.6));
}
