//! Seam-aware UV authoring with graph, affine and rectangle operations.
const std = @import("std");
const g = @import("root.zig");
const A = std.mem.Allocator;
pub const Edge = [2]u32;
pub const Options = struct { seams: []const Edge = &.{} };
pub const Analysis = struct {
    arena: std.heap.ArenaAllocator,
    face_islands: []const u32,
    island_count: u32,
    edges: []const Edge,
    edge_seams: []const bool,
    pub fn deinit(self: *Analysis) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
fn root(parents: []u32, index: u32) u32 {
    var i = index;
    while (parents[i] != i) : (i = parents[i]) {}
    return i;
}
fn cornerUv(mesh: g.Mesh, corner: usize) !g.Vec2 {
    if (mesh.corner_uvs.len == 0) return error.MissingUv;
    return mesh.uv_coordinates[mesh.corner_uvs[corner] orelse return error.MissingUv];
}
fn connected(mesh: g.Mesh, a: usize, b: usize, next: []const u32) !bool {
    const first = try cornerUv(mesh, a);
    const second = try cornerUv(mesh, next[a]);
    const reverse = mesh.corner_vertices[a] != mesh.corner_vertices[b];
    const other_first = try cornerUv(mesh, if (reverse) next[b] else b);
    const other_second = try cornerUv(mesh, if (reverse) b else next[b]);
    return std.meta.eql(first, other_first) and std.meta.eql(second, other_second);
}
fn analyzeInternal(backing: A, mesh: g.Mesh, options: Options, use_uv: bool) !Analysis {
    try mesh.validate();
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    var graph = try g.topology.adjacency(a, mesh);
    defer graph.deinit();
    const edges = try a.alloc(Edge, graph.edges.len);
    const cuts = try a.alloc(bool, edges.len);
    @memset(cuts, false);
    var edge_lookup = std.AutoHashMap(Edge, usize).init(a);
    for (graph.edges, edges, 0..) |edge, *dest, i| {
        dest.* = edge.vertices;
        try edge_lookup.put(edge.vertices, i);
    }
    for (options.seams) |edge| {
        if (edge[0] == edge[1]) return error.InvalidUvSeam;
        const key = Edge{ @min(edge[0], edge[1]), @max(edge[0], edge[1]) };
        cuts[edge_lookup.get(key) orelse return error.InvalidUvSeam] = true;
    }
    const next = try a.alloc(u32, mesh.corner_vertices.len);
    const face_at = try a.alloc(u32, next.len);
    const first = try a.alloc(?u32, edges.len);
    const second = try a.alloc(?u32, edges.len);
    @memset(first, null);
    @memset(second, null);
    const parents = try a.alloc(u32, mesh.faceCount());
    for (parents, 0..) |*p, i| p.* = @intCast(i);
    for (0..mesh.faceCount()) |face| for (mesh.face_offsets[face]..mesh.face_offsets[face + 1]) |corner| {
        if (use_uv) _ = try cornerUv(mesh, corner);
        next[corner] = @intCast(if (corner + 1 == mesh.face_offsets[face + 1]) mesh.face_offsets[face] else corner + 1);
        face_at[corner] = @intCast(face);
        const edge = graph.corner_edges[corner];
        if (first[edge] == null) first[edge] = @intCast(corner) else second[edge] = @intCast(corner);
    };
    for (graph.edges, 0..) |edge, i| {
        cuts[i] = cuts[i] or edge.face_count != 2;
        if (!cuts[i] and use_uv) cuts[i] = !try connected(mesh, first[i].?, second[i].?, next);
        if (!cuts[i]) {
            const x = root(parents, face_at[first[i].?]);
            const y = root(parents, face_at[second[i].?]);
            parents[@max(x, y)] = @min(x, y);
        }
    }
    const islands = try a.alloc(u32, mesh.faceCount());
    const ids = try a.alloc(?u32, islands.len);
    @memset(ids, null);
    var count: u32 = 0;
    for (islands, 0..) |*island, i| {
        const parent = root(parents, @intCast(i));
        if (ids[parent] == null) {
            ids[parent] = count;
            count += 1;
        }
        island.* = ids[parent].?;
    }
    return .{ .arena = arena, .face_islands = islands, .island_count = count, .edges = edges, .edge_seams = cuts };
}
/// Islands join only across manifold edges with equal endpoint UV values and
/// no explicit cut. Equal values join even when UV table indices differ.
pub fn analyze(a: A, mesh: g.Mesh, options: Options) !Analysis {
    return analyzeInternal(a, mesh, options, true);
}
fn selection(a: A, mesh: g.Mesh, faces: []const u32) ![]bool {
    const mask = try a.alloc(bool, mesh.faceCount());
    @memset(mask, false);
    for (faces) |face| {
        if (face >= mask.len) return error.InvalidSelection;
        mask[face] = true;
    }
    return mask;
}
pub const Transform = struct { translation: g.Vec2 = .{ 0, 0 }, scale: g.Vec2 = .{ 1, 1 }, rotation: f64 = 0, pivot: g.Vec2 = .{ 0, 0 } };
fn validTransform(op: Transform) !void {
    if (!std.math.isFinite(op.rotation)) return error.InvalidUvTransform;
    for (op.translation ++ op.scale ++ op.pivot) |v| if (!std.math.isFinite(v)) return error.InvalidUvTransform;
}
fn transformed(uv: g.Vec2, op: Transform) !g.Vec2 {
    for (uv) |v| if (!std.math.isFinite(v)) return error.NonFiniteUv;
    const angle: f32 = @floatCast(op.rotation);
    const c = @cos(angle);
    const s = @sin(angle);
    // UV editor operations store f32 after each affine stage.
    const scaled_x = try checked(@as(f64, uv[0] - op.pivot[0]) * op.scale[0] + op.pivot[0]);
    const scaled_y = try checked(@as(f64, uv[1] - op.pivot[1]) * op.scale[1] + op.pivot[1]);
    const x = scaled_x - op.pivot[0];
    const y = scaled_y - op.pivot[1];
    const rotated_x = try checked(@as(f64, c * x + s * y) + op.pivot[0]);
    const rotated_y = try checked(@as(f64, -s * x + c * y) + op.pivot[1]);
    return .{ try checked(@as(f64, rotated_x) + op.translation[0]), try checked(@as(f64, rotated_y) + op.translation[1]) };
}
/// Allocation-free numeric binding seam. Full preflight precedes any output;
/// caller owns equally sized non-overlapping input/output arrays.
pub fn transformCoordinatesInto(input: []const g.Vec2, op: Transform, output: []g.Vec2) !void {
    try validTransform(op);
    if (input.len != output.len) return error.InvalidOutputCount;
    const source = std.mem.sliceAsBytes(input);
    const dest = std.mem.sliceAsBytes(output);
    if (source.len != 0 and dest.len != 0) {
        const x = @intFromPtr(source.ptr);
        const y = @intFromPtr(dest.ptr);
        if (if (x <= y) y - x < source.len else x - y < dest.len) return error.AliasedBuffers;
    }
    for (input) |uv| _ = try transformed(uv, op);
    for (input, output) |uv, *out| out.* = try transformed(uv, op);
}
fn checked(v: f64) !f32 {
    return g.math.checkedFloat(v);
}
fn edit(a: A, mesh: g.Mesh, mask: []const bool, values: []const g.Vec2) !g.mesh_io.OwnedMesh {
    var owned = try g.mesh_io.clone(a, mesh);
    errdefer owned.deinit();
    const allocator = owned.arena.allocator();
    var count: usize = 0;
    for (mask, 0..) |chosen, i| {
        if (chosen) count += mesh.face_offsets[i + 1] - mesh.face_offsets[i];
    }
    if (count == 0) return owned;
    if (mesh.uv_coordinates.len + count > std.math.maxInt(u32)) return error.MeshTooLarge;
    const coordinates = try allocator.alloc(g.Vec2, mesh.uv_coordinates.len + count);
    @memcpy(coordinates[0..mesh.uv_coordinates.len], mesh.uv_coordinates);
    const corners = try allocator.alloc(?u32, mesh.corner_vertices.len);
    if (mesh.corner_uvs.len != 0) @memcpy(corners, mesh.corner_uvs) else @memset(corners, null);
    var cursor = mesh.uv_coordinates.len;
    for (mask, 0..) |chosen, face| if (chosen) {
        for (mesh.face_offsets[face]..mesh.face_offsets[face + 1]) |corner| {
            coordinates[cursor] = values[corner];
            corners[corner] = @intCast(cursor);
            cursor += 1;
        }
    };
    owned.mesh.uv_coordinates = coordinates;
    owned.mesh.corner_uvs = corners;
    try owned.mesh.validate();
    return owned;
}
/// Selected faces acquire private UV slots. Shared source UV indices therefore
/// cannot move an unselected face. Other channels and source buffers stay exact.
pub fn transform(a: A, mesh: g.Mesh, faces: []const u32, op: Transform) !g.mesh_io.OwnedMesh {
    try mesh.validate();
    try validTransform(op);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const work = scratch.allocator();
    const mask = try selection(work, mesh, faces);
    const values = try work.alloc(g.Vec2, mesh.corner_vertices.len);
    for (mask, 0..) |chosen, face| if (chosen) {
        for (mesh.face_offsets[face]..mesh.face_offsets[face + 1]) |corner| {
            values[corner] = try transformed(try cornerUv(mesh, corner), op);
        }
    };
    return edit(a, mesh, mask, values);
}
pub const Projection = struct { origin: g.Vec3 = .{ 0, 0, 0 }, u: g.Vec3 = .{ 1, 0, 0 }, v: g.Vec3 = .{ 0, 1, 0 } };
/// Explicit orthographic dot-product projection. U/V include caller-supplied
/// scale; they must be finite, nonzero and perpendicular (no implicit units).
pub fn project(a: A, mesh: g.Mesh, faces: []const u32, frame: Projection) !g.mesh_io.OwnedMesh {
    try mesh.validate();
    var lu: f64 = 0;
    var lv: f64 = 0;
    var dot: f64 = 0;
    for (frame.origin ++ frame.u ++ frame.v) |value| if (!std.math.isFinite(value)) return error.InvalidUvProjection;
    for (frame.u, frame.v) |u, v| {
        lu += @as(f64, u) * u;
        lv += @as(f64, v) * v;
        dot += @as(f64, u) * v;
    }
    if (lu == 0 or lv == 0 or @abs(dot) > 1e-6 * @sqrt(lu * lv)) return error.InvalidUvProjection;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const work = scratch.allocator();
    const mask = try selection(work, mesh, faces);
    const values = try work.alloc(g.Vec2, mesh.corner_vertices.len);
    for (mask, 0..) |chosen, face| if (chosen) {
        for (mesh.face_offsets[face]..mesh.face_offsets[face + 1]) |corner| {
            const point = mesh.positions[mesh.corner_vertices[corner]];
            var u: f64 = 0;
            var v: f64 = 0;
            for (0..3) |axis| {
                const d = @as(f64, point[axis]) - frame.origin[axis];
                u += d * frame.u[axis];
                v += d * frame.v[axis];
            }
            values[corner] = .{ try checked(u), try checked(v) };
        }
    };
    return edit(a, mesh, mask, values);
}
const Box = struct { id: u32, min: [2]f64, max: [2]f64, origin: [2]f64 = .{ 0, 0 } };
fn place(boxes: []Box, scale: f64, padding: f64) bool {
    var x = padding;
    var y = padding;
    var row: f64 = 0;
    for (boxes) |*box| {
        const w = (box.max[0] - box.min[0]) * scale;
        const h = (box.max[1] - box.min[1]) * scale;
        if (x + w > 1 - padding) {
            x = padding;
            y += row + 2 * padding;
            row = 0;
        }
        if (x + w > 1 - padding or y + h > 1 - padding) return false;
        box.origin = .{ x, y };
        x += w + 2 * padding;
        row = @max(row, h);
    }
    return true;
}
/// Deterministic next-fit shelf packing of island AABBs into [0,1]^2.
/// A uniform scale preserves texel ratios and island orientations.
pub fn pack(a: A, mesh: g.Mesh, options: Options, padding: f32) !g.mesh_io.OwnedMesh {
    if (!std.math.isFinite(padding) or padding < 0 or padding >= 0.5) return error.InvalidUvPadding;
    var islands = try analyze(a, mesh, options);
    defer islands.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const work = scratch.allocator();
    if (islands.island_count == 0) return g.mesh_io.clone(a, mesh);
    const boxes = try work.alloc(Box, islands.island_count);
    for (boxes, 0..) |*box, i| box.* = .{ .id = @intCast(i), .min = .{ std.math.inf(f64), std.math.inf(f64) }, .max = .{ -std.math.inf(f64), -std.math.inf(f64) } };
    for (islands.face_islands, 0..) |id, face| for (mesh.face_offsets[face]..mesh.face_offsets[face + 1]) |corner| {
        const uv = try cornerUv(mesh, corner);
        for (0..2) |axis| {
            boxes[id].min[axis] = @min(boxes[id].min[axis], uv[axis]);
            boxes[id].max[axis] = @max(boxes[id].max[axis], uv[axis]);
        }
    };
    var upper = std.math.inf(f64);
    for (boxes) |box| {
        const w = box.max[0] - box.min[0];
        const h = box.max[1] - box.min[1];
        if (w <= 0 or h <= 0) return error.DegenerateUvIsland;
        upper = @min(upper, (1 - 2 * @as(f64, padding)) / @max(w, h));
    }
    std.mem.sort(Box, boxes, {}, struct {
        fn less(_: void, x: Box, y: Box) bool {
            const hx = x.max[1] - x.min[1];
            const hy = y.max[1] - y.min[1];
            return if (hx != hy) hx > hy else x.id < y.id;
        }
    }.less);
    if (!place(boxes, 0, padding)) return error.UvPackingFailed;
    var lower: f64 = 0;
    for (0..60) |_| {
        const mid = (lower + upper) * 0.5;
        if (place(boxes, mid, padding)) lower = mid else upper = mid;
    }
    if (boxes.len != 0 and lower == 0) return error.UvPackingFailed;
    _ = place(boxes, lower, padding);
    const by_id = try work.alloc(Box, boxes.len);
    for (boxes) |box| by_id[box.id] = box;
    const values = try work.alloc(g.Vec2, mesh.corner_vertices.len);
    const mask = try work.alloc(bool, mesh.faceCount());
    @memset(mask, true);
    for (islands.face_islands, 0..) |id, face| for (mesh.face_offsets[face]..mesh.face_offsets[face + 1]) |corner| {
        const uv = try cornerUv(mesh, corner);
        const box = by_id[id];
        values[corner] = .{ try checked(box.origin[0] + (uv[0] - box.min[0]) * lower), try checked(box.origin[1] + (uv[1] - box.min[1]) * lower) };
    };
    return edit(a, mesh, mask, values);
}
pub const Sample = struct { face: ?u32 = null, barycentric: [3]f32 = .{ 0, 0, 0 }, position: g.Vec3 = .{ 0, 0, 0 }, hits: u32 = 0 };
/// CPU bake lookup for triangle meshes. Lowest face ID wins overlapping hits;
/// `hits` reports ambiguity (including shared-edge samples). No raster allocation.
pub fn sample(a: A, mesh: g.Mesh, points: []const g.Vec2) ![]Sample {
    try mesh.validate();
    for (0..mesh.faceCount()) |face| if (mesh.face_offsets[face + 1] - mesh.face_offsets[face] != 3) return error.UvBakeRequiresTriangles;
    for (0..mesh.corner_vertices.len) |corner| _ = try cornerUv(mesh, corner);
    for (points) |point| for (point) |v| if (!std.math.isFinite(v)) return error.NonFiniteUv;
    const result = try a.alloc(Sample, points.len);
    errdefer a.free(result);
    @memset(result, .{});
    for (points, result) |point, *hit| for (0..mesh.faceCount()) |face| {
        const start = mesh.face_offsets[face];
        const x = try cornerUv(mesh, start);
        const y = try cornerUv(mesh, start + 1);
        const z = try cornerUv(mesh, start + 2);
        const det = (@as(f64, y[1]) - z[1]) * (x[0] - z[0]) + (@as(f64, z[0]) - y[0]) * (x[1] - z[1]);
        if (det == 0) continue;
        const u = ((@as(f64, y[1]) - z[1]) * (point[0] - z[0]) + (@as(f64, z[0]) - y[0]) * (point[1] - z[1])) / det;
        const v = ((@as(f64, z[1]) - x[1]) * (point[0] - z[0]) + (@as(f64, x[0]) - z[0]) * (point[1] - z[1])) / det;
        const w = 1 - u - v;
        if (u < 0 or v < 0 or w < 0) continue;
        hit.hits += 1;
        if (hit.face != null) continue;
        hit.face = @intCast(face);
        hit.barycentric = .{ try checked(u), try checked(v), try checked(w) };
        for (0..3) |axis| hit.position[axis] = try checked(u * mesh.positions[mesh.corner_vertices[start]][axis] + v * mesh.positions[mesh.corner_vertices[start + 1]][axis] + w * mesh.positions[mesh.corner_vertices[start + 2]][axis]);
    };
    return result;
}

/// Six-plane orthographic projection using each face's dominant normal axis.
/// Size is an explicit world-space cube width; no aspect/image state is read.
pub fn cubeProject(a: A, mesh: g.Mesh, faces: []const u32, size: f32) !g.mesh_io.OwnedMesh {
    try mesh.validate();
    if (!std.math.isFinite(size) or size <= 0) return error.InvalidUvProjection;
    const normals = try g.recalculateNormals(a, mesh);
    defer normals.deinit(a);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const work = scratch.allocator();
    const mask = try selection(work, mesh, faces);
    const values = try work.alloc(g.Vec2, mesh.corner_vertices.len);
    var low = [3]f64{ std.math.inf(f64), std.math.inf(f64), std.math.inf(f64) };
    var high = [3]f64{ -std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64) };
    for (mask, 0..) |chosen, face| if (chosen) {
        for (mesh.face_offsets[face]..mesh.face_offsets[face + 1]) |corner| {
            const point = mesh.positions[mesh.corner_vertices[corner]];
            for (0..3) |axis| {
                low[axis] = @min(low[axis], point[axis]);
                high[axis] = @max(high[axis], point[axis]);
            }
        }
    };
    var center: [3]f64 = undefined;
    for (0..3) |axis| center[axis] = (low[axis] + high[axis]) * 0.5;
    for (mask, normals.faces, 0..) |chosen, n, face| if (chosen) {
        const x = @abs(n[0]);
        const y = @abs(n[1]);
        const z = @abs(n[2]);
        const axes: [2]usize = if (z >= x and z >= y) .{ 0, 1 } else if (y >= x) .{ 0, 2 } else .{ 1, 2 };
        for (mesh.face_offsets[face]..mesh.face_offsets[face + 1]) |corner| {
            const p = mesh.positions[mesh.corner_vertices[corner]];
            values[corner] = .{ try checked((@as(f64, p[axes[0]]) - center[axes[0]]) / size + 0.5), try checked((@as(f64, p[axes[1]]) - center[axes[1]]) / size + 0.5) };
        }
    };
    return edit(a, mesh, mask, values);
}
/// Basic faceted unwrap: split charts at normal discontinuities or explicit
/// cuts, cube-project them and pack their rectangles. Not conformal/LSCM.
pub fn unwrapPlanar(a: A, mesh: g.Mesh, options: Options, padding: f32) !g.mesh_io.OwnedMesh {
    try mesh.validate();
    var graph = try g.topology.adjacency(a, mesh);
    defer graph.deinit();
    const normals = try g.recalculateNormals(a, mesh);
    defer normals.deinit(a);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const work = scratch.allocator();
    var seams: std.ArrayList(Edge) = .empty;
    try seams.appendSlice(work, options.seams);
    for (graph.edges, 0..) |edge, i| if (edge.face_count == 2) {
        const offset = graph.edge_face_offsets[i];
        const x = normals.faces[graph.edge_faces[offset]];
        const y = normals.faces[graph.edge_faces[offset + 1]];
        var dot: f64 = 0;
        for (x, y) |u, v| dot += @as(f64, u) * v;
        if (dot < 1 - 1e-6) try seams.append(work, edge.vertices);
    };
    for (normals.faces) |normal| if (std.meta.eql(normal, g.Vec3{ 0, 0, 0 })) return error.DegenerateUvProjection;
    const faces = try work.alloc(u32, mesh.faceCount());
    for (faces, 0..) |*face, i| face.* = @intCast(i);
    var projected = try cubeProject(a, mesh, faces, 1);
    defer projected.deinit();
    return pack(a, projected.mesh, .{ .seams = seams.items }, padding);
}
pub const Frame = struct { valid: bool, dpdu: g.Vec3, dpdv: g.Vec3, normal: g.Vec3, uv_orientation: f32 };
/// Per-triangle surface derivatives for bake callers. Degenerate UV/geometry
/// triangles have valid=false and zero vectors; no MikkTSpace averaging claim.
pub fn frames(a: A, mesh: g.Mesh) ![]Frame {
    try mesh.validate();
    for (0..mesh.faceCount()) |face| if (mesh.face_offsets[face + 1] - mesh.face_offsets[face] != 3) return error.UvBakeRequiresTriangles;
    for (0..mesh.corner_vertices.len) |corner| _ = try cornerUv(mesh, corner);
    const result = try a.alloc(Frame, mesh.faceCount());
    errdefer a.free(result);
    for (result, 0..) |*out, face| {
        out.* = .{ .valid = false, .dpdu = .{ 0, 0, 0 }, .dpdv = .{ 0, 0, 0 }, .normal = .{ 0, 0, 0 }, .uv_orientation = 0 };
        const start = mesh.face_offsets[face];
        const p = mesh.positions[mesh.corner_vertices[start]];
        const q = mesh.positions[mesh.corner_vertices[start + 1]];
        const r = mesh.positions[mesh.corner_vertices[start + 2]];
        const u = try cornerUv(mesh, start);
        const v = try cornerUv(mesh, start + 1);
        const w = try cornerUv(mesh, start + 2);
        const du1 = @as(f64, v[0]) - u[0];
        const dv1 = @as(f64, v[1]) - u[1];
        const du2 = @as(f64, w[0]) - u[0];
        const dv2 = @as(f64, w[1]) - u[1];
        const determinant = du1 * dv2 - du2 * dv1;
        var e1: [3]f64 = undefined;
        var e2: [3]f64 = undefined;
        for (0..3) |axis| {
            e1[axis] = @as(f64, q[axis]) - p[axis];
            e2[axis] = @as(f64, r[axis]) - p[axis];
        }
        const n = [3]f64{ e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0] };
        var length: f64 = 0;
        for (n) |value| length += value * value;
        if (determinant == 0 or length == 0) continue;
        for (0..3) |axis| {
            out.dpdu[axis] = try checked((e1[axis] * dv2 - e2[axis] * dv1) / determinant);
            out.dpdv[axis] = try checked((e2[axis] * du1 - e1[axis] * du2) / determinant);
            out.normal[axis] = try checked(n[axis] / @sqrt(length));
        }
        out.valid = true;
        out.uv_orientation = if (determinant > 0) 1 else -1;
    }
    return result;
}

const patch = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 }, .{ 2, 1, 0 } }, .face_offsets = &.{ 0, 4, 8 }, .corner_vertices = &.{ 0, 1, 4, 3, 1, 2, 5, 4 }, .uv_coordinates = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 } }, .corner_uvs = &.{ 0, 1, 4, 3, 1, 2, 5, 4 }, .group_names = &.{"bone"}, .weights = &.{.{ .vertex = 0, .group = 0, .weight = 0.5 }}, .material_names = &.{"surface"}, .face_materials = &.{ 0, 0 } };
fn uvAt(mesh: g.Mesh, corner: usize) g.Vec2 {
    return mesh.uv_coordinates[mesh.corner_uvs[corner].?];
}
test "UV face transforms isolate shared slots and preserve every non-UV channel" {
    const a = std.testing.allocator;
    var moved = try transform(a, patch, &.{ 0, 0 }, .{ .translation = .{ 0.25, 0.5 } });
    defer moved.deinit();
    try std.testing.expectEqual(g.Vec2{ 0.25, 0.5 }, uvAt(moved.mesh, 0));
    try std.testing.expectEqual(uvAt(patch, 4), uvAt(moved.mesh, 4));
    try std.testing.expectEqual(patch.corner_uvs[4], moved.mesh.corner_uvs[4]);
    try std.testing.expectEqualSlices(g.Vec3, patch.positions, moved.mesh.positions);
    try std.testing.expectEqualSlices(g.Influence, patch.weights, moved.mesh.weights);
    try std.testing.expectEqualSlices(?u32, patch.face_materials, moved.mesh.face_materials);
    var original = try analyze(a, patch, .{});
    defer original.deinit();
    try std.testing.expectEqual(@as(u32, 1), original.island_count);
    var split = try analyze(a, moved.mesh, .{});
    defer split.deinit();
    try std.testing.expectEqual(@as(u32, 2), split.island_count);
}
test "UV topology joins equal coordinates across independent indices and explicit seams cut components" {
    const a = std.testing.allocator;
    var duplicated = try transform(a, patch, &.{0}, .{});
    defer duplicated.deinit();
    var joined = try analyze(a, duplicated.mesh, .{});
    defer joined.deinit();
    try std.testing.expectEqual(@as(u32, 1), joined.island_count);
    var cut = try analyze(a, patch, .{ .seams = &.{ .{ 4, 1 }, .{ 1, 4 } } });
    defer cut.deinit();
    try std.testing.expectEqual(@as(u32, 2), cut.island_count);
    try std.testing.expectError(error.InvalidUvSeam, analyze(a, patch, .{ .seams = &.{.{ 0, 5 }} }));
}
fn packExercise(a: A) !void {
    var atlas = try pack(a, patch, .{ .seams = &.{.{ 1, 4 }} }, 0.02);
    defer atlas.deinit();
    var analysis = try analyze(a, atlas.mesh, .{});
    defer analysis.deinit();
    var changed = try transform(a, atlas.mesh, &.{1}, .{ .rotation = 0.25, .scale = .{ 0.5, 2 } });
    defer changed.deinit();
    var projected = try project(a, patch, &.{0}, .{});
    defer projected.deinit();
    var cubed = try cubeProject(a, patch, &.{ 0, 1 }, 1);
    defer cubed.deinit();
    var unwrapped = try unwrapPlanar(a, patch, .{}, 0.01);
    defer unwrapped.deinit();
    const samples = try sample(a, triangle, &.{.{ 0.2, 0.3 }});
    defer a.free(samples);
    const frame_data = try frames(a, triangle);
    defer a.free(frame_data);
}
test "UV packing is deterministic, padded, non-overlapping and preserves chart scale" {
    const a = std.testing.allocator;
    var atlas = try pack(a, patch, .{ .seams = &.{.{ 1, 4 }} }, 0.02);
    defer atlas.deinit();
    var again = try pack(a, patch, .{ .seams = &.{.{ 1, 4 }} }, 0.02);
    defer again.deinit();
    try std.testing.expectEqualSlices(g.Vec2, atlas.mesh.uv_coordinates, again.mesh.uv_coordinates);
    var bounds = [2][2]g.Vec2{ .{ .{ 1, 1 }, .{ 0, 0 } }, .{ .{ 1, 1 }, .{ 0, 0 } } };
    for (0..2) |face| for (atlas.mesh.face_offsets[face]..atlas.mesh.face_offsets[face + 1]) |corner| {
        const uv = uvAt(atlas.mesh, corner);
        for (0..2) |axis| {
            try std.testing.expect(uv[axis] >= 0.02 - 1e-7 and uv[axis] <= 0.98 + 1e-7);
            bounds[face][0][axis] = @min(bounds[face][0][axis], uv[axis]);
            bounds[face][1][axis] = @max(bounds[face][1][axis], uv[axis]);
        }
    };
    try std.testing.expect(bounds[1][0][0] - bounds[0][1][0] >= 0.04 - 1e-7 or bounds[1][0][1] - bounds[0][1][1] >= 0.04 - 1e-7);
    try std.testing.expectApproxEqAbs(bounds[0][1][0] - bounds[0][0][0], bounds[1][1][0] - bounds[1][0][0], 1e-7);
    try std.testing.expectEqualSlices(g.Vec3, patch.positions, atlas.mesh.positions);
}
test "UV allocation failures release graphs, edits and packing scratch" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, packExercise, .{});
}
const triangle = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 0, 3, 0 } }, .face_offsets = &.{ 0, 3 }, .corner_vertices = &.{ 0, 1, 2 }, .uv_coordinates = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } }, .corner_uvs = &.{ 0, 1, 2 } };
test "UV bake sampling and derivatives recover surface position and mirrored orientation" {
    const a = std.testing.allocator;
    const hits = try sample(a, triangle, &.{ .{ 0.25, 0.25 }, .{ 2, 2 } });
    defer a.free(hits);
    try std.testing.expectEqual(@as(?u32, 0), hits[0].face);
    try std.testing.expectEqual(g.Vec3{ 0.5, 0.75, 0 }, hits[0].position);
    try std.testing.expectEqual(@as(?u32, null), hits[1].face);
    const derivatives = try frames(a, triangle);
    defer a.free(derivatives);
    try std.testing.expect(derivatives[0].valid);
    try std.testing.expectEqual(g.Vec3{ 2, 0, 0 }, derivatives[0].dpdu);
    try std.testing.expectEqual(g.Vec3{ 0, 3, 0 }, derivatives[0].dpdv);
    var mirrored = triangle;
    mirrored.corner_uvs = &.{ 0, 2, 1 };
    const flipped = try frames(a, mirrored);
    defer a.free(flipped);
    try std.testing.expectEqual(@as(f32, -1), flipped[0].uv_orientation);
    var degenerate = triangle;
    degenerate.uv_coordinates = &.{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
    const invalid = try frames(a, degenerate);
    defer a.free(invalid);
    try std.testing.expect(!invalid[0].valid);
}
test "UV affine binding preflights output and rejects alias, overflow and partial UVs" {
    var out = [_]g.Vec2{ .{ 99, 99 }, .{ 99, 99 } };
    try std.testing.expectError(error.AliasedBuffers, transformCoordinatesInto(&out, .{}, &out));
    try std.testing.expectError(error.NumericalOverflow, transformCoordinatesInto(&.{ .{ 1, 1 }, .{ std.math.floatMax(f32), 1 } }, .{ .scale = .{ 2, 1 } }, &out));
    try std.testing.expectEqual(g.Vec2{ 99, 99 }, out[0]);
    var absent = patch;
    absent.corner_uvs = &.{};
    absent.uv_coordinates = &.{};
    var no_op = try transform(std.testing.allocator, absent, &.{}, .{});
    defer no_op.deinit();
    try std.testing.expectEqual(@as(usize, 0), no_op.mesh.corner_uvs.len);
    try std.testing.expectError(error.MissingUv, analyze(std.testing.allocator, absent, .{}));
    try std.testing.expectError(error.MissingUv, transform(std.testing.allocator, absent, &.{0}, .{}));
    var projected = try project(std.testing.allocator, absent, &.{0}, .{});
    defer projected.deinit();
    try std.testing.expectEqual(@as(?u32, null), projected.mesh.corner_uvs[4]);
    try std.testing.expectError(error.InvalidUvProjection, project(std.testing.allocator, absent, &.{0}, .{ .u = .{ 0, 0, 0 } }));
    try std.testing.expectError(error.InvalidUvPadding, pack(std.testing.allocator, patch, .{}, 0.5));
    try std.testing.expectError(error.UvBakeRequiresTriangles, sample(std.testing.allocator, patch, &.{}));
}
