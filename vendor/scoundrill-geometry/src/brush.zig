//! Sampled position-only brushes. Explicit hits or spherical gather, Jacobi
//! snapshots, authored symmetry pairs and stale-safe reversible transactions.
const std = @import("std");
const g = @import("root.zig");
const A = std.mem.Allocator;
pub const Mode = enum(u32) { grab, smooth, inflate, pinch, flatten, crease, relax };
pub const Falloff = enum { constant, linear, smooth };
pub const NormalMode = enum { surface, sample };
pub const Hit = struct { vertex: u32, weight: f32 };
pub const Sample = struct {
    center: g.Vec3,
    radius: f32 = 1,
    pressure: f32 = 1,
    delta: g.Vec3 = .{ 0, 0, 0 },
    normal: g.Vec3 = .{ 0, 0, 1 },
    distance: f32 = 0.1,
    hits: ?[]const Hit = null,
};
pub const Symmetry = struct { axis: u32 = 0, origin: f32 = 0, pairs: []const u32 };
pub const Settings = struct {
    mode: Mode,
    strength: f32 = 0.5,
    falloff: Falloff = .smooth,
    normal_mode: NormalMode = .surface,
    mask: []const f32 = &.{},
    pinned: []const bool = &.{},
    preserve_boundary: bool = false,
    symmetry: ?Symmetry = null,
    capture_trace: bool = false,
};
pub const Change = struct { vertex: u32, before: g.Vec3, after: g.Vec3 };
pub const Result = struct {
    owned: g.mesh_io.OwnedMesh,
    before: []const g.Vec3,
    changes: []const Change,
    sample_changes: []const u32,
    trace: []const []const g.Vec3,
    pub fn deinit(self: *Result) void {
        self.owned.deinit();
        self.* = undefined;
    }
};
fn finite(v: g.Vec3) bool {
    for (v) |x| if (!std.math.isFinite(x)) return false;
    return true;
}
fn unit(v: g.Vec3) ![3]f64 {
    if (!finite(v)) return error.InvalidBrushNormal;
    var length: f64 = 0;
    for (v) |x| length += @as(f64, x) * x;
    if (length == 0) return error.InvalidBrushNormal;
    return .{ v[0] / @sqrt(length), v[1] / @sqrt(length), v[2] / @sqrt(length) };
}
fn fraction(value: f32) bool {
    return std.math.isFinite(value) and value >= 0 and value <= 1;
}
fn equal(a: g.Vec3, b: g.Vec3) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}
/// Analytic point kernels; smooth and relax require adjacency and are rejected.
/// Normal is explicit and normalized here; surface inflation supplies a fresh
/// geometric normal. Factor is already pressure/mask/falloff adjusted.
pub fn point(mode: Mode, p: g.Vec3, sample: Sample, factor: f32) !g.Vec3 {
    if (!finite(p) or !finite(sample.center) or !finite(sample.delta) or !std.math.isFinite(sample.distance)) return error.NonFiniteBrush;
    if (!fraction(factor)) return error.InvalidBrushStrength;
    if (mode == .smooth or mode == .relax) return error.BrushNeedsTopology;
    const n = if (mode == .grab) [3]f64{ 0, 0, 0 } else try unit(sample.normal);
    if (factor == 0) return p;
    var offset: [3]f64 = undefined;
    var height: f64 = 0;
    for (0..3) |axis| {
        offset[axis] = @as(f64, p[axis]) - sample.center[axis];
        height += offset[axis] * n[axis];
    }
    var out: g.Vec3 = undefined;
    for (0..3) |axis| {
        const displacement = switch (mode) {
            .grab => @as(f64, sample.delta[axis]),
            .inflate => n[axis] * sample.distance,
            .pinch => -(offset[axis] - height * n[axis]),
            .flatten => -height * n[axis],
            .crease => -(offset[axis] - height * n[axis]) - n[axis] * sample.distance,
            else => unreachable,
        };
        out[axis] = try g.math.checkedFloat(@as(f64, p[axis]) + displacement * factor);
    }
    return out;
}
fn validate(mesh: g.Mesh, samples: []const Sample, settings: Settings) !void {
    try mesh.validate();
    if (!fraction(settings.strength)) return error.InvalidBrushStrength;
    if (samples.len > 4096) return error.TooManyBrushSamples;
    if (settings.mask.len != 0 and settings.mask.len != mesh.positions.len) return error.InvalidBrushMask;
    for (settings.mask) |value| if (!fraction(value)) return error.InvalidBrushMask;
    if (settings.pinned.len != 0 and settings.pinned.len != mesh.positions.len) return error.InvalidBrushPins;
    if (settings.symmetry) |s| {
        if (s.axis > 2 or !std.math.isFinite(s.origin) or s.pairs.len != mesh.positions.len) return error.InvalidBrushSymmetry;
        for (s.pairs, 0..) |id, i| if (id >= s.pairs.len or s.pairs[id] != i) return error.InvalidBrushSymmetry;
    }
    for (samples) |sample| {
        if (!finite(sample.center) or !finite(sample.delta) or !std.math.isFinite(sample.distance)) return error.NonFiniteBrush;
        if (!std.math.isFinite(sample.radius) or sample.radius <= 0) return error.InvalidBrushRadius;
        if (!fraction(sample.pressure)) return error.InvalidBrushPressure;
        if (settings.mode == .pinch or settings.mode == .flatten or settings.mode == .crease or (settings.mode == .inflate and settings.normal_mode == .sample)) _ = try unit(sample.normal);
        if (sample.hits) |hits| for (hits) |hit| {
            if (hit.vertex >= mesh.positions.len) return error.InvalidBrushHit;
            if (!fraction(hit.weight)) return error.InvalidBrushHit;
        };
    }
}
fn reflect(sample: Sample, symmetry: Symmetry) !Sample {
    var out = sample;
    const axis = symmetry.axis;
    out.center[axis] = try g.math.checkedFloat(2 * @as(f64, symmetry.origin) - sample.center[axis]);
    out.delta[axis] = -out.delta[axis];
    out.normal[axis] = -out.normal[axis];
    return out;
}
/// Evaluates samples in order against the latest position snapshot. Every sample
/// reads a complete snapshot, not writes from another vertex in that sample.
/// The input, including every authored channel, remains borrowed and unchanged.
pub fn stroke(backing: A, mesh: g.Mesh, samples: []const Sample, settings: Settings) !Result {
    try validate(mesh, samples, settings);
    var owned = try g.mesh_io.clone(backing, mesh);
    errdefer owned.deinit();
    const a = owned.arena.allocator();
    const before = owned.mesh.positions;
    const after = try a.dupe(g.Vec3, before);
    owned.mesh.positions = after;
    const snapshot = try backing.alloc(g.Vec3, before.len);
    defer backing.free(snapshot);
    const direct = try backing.alloc(f32, before.len);
    defer backing.free(direct);
    var graph = try g.topology.adjacency(backing, mesh);
    defer graph.deinit();
    const boundary = try backing.alloc(bool, before.len);
    defer backing.free(boundary);
    @memset(boundary, false);
    if (settings.preserve_boundary) for (graph.edges) |edge| if (edge.face_count != 2) {
        for (edge.vertices) |id| boundary[id] = true;
    };
    const counts = try a.alloc(u32, samples.len);
    var traces: std.ArrayList([]const g.Vec3) = .empty;
    for (samples, counts) |sample, *count| {
        @memcpy(snapshot, after);
        @memset(direct, 0);
        if (sample.hits) |hits| {
            for (hits) |hit| {
                // A hit is a set membership, never a repeated stamp.
                // Duplicate entries coalesce by maximum, independent of order.
                direct[hit.vertex] = @max(direct[hit.vertex], hit.weight);
            }
        } else {
            for (snapshot, direct) |p, *weight| {
                var distance: f64 = 0;
                for (0..3) |axis| {
                    const d = @as(f64, p[axis]) - sample.center[axis];
                    distance += d * d;
                }
                distance = @sqrt(distance);
                if (distance >= sample.radius) continue;
                const t = 1 - distance / sample.radius;
                weight.* = @floatCast(switch (settings.falloff) {
                    .constant => 1,
                    .linear => t,
                    .smooth => t * t * (3 - 2 * t),
                });
            }
        }
        var current = mesh;
        current.positions = snapshot;
        const need_normals = settings.mode == .relax or (settings.mode == .inflate and settings.normal_mode == .surface);
        const normals: ?g.Normals = if (need_normals) try g.recalculateNormals(backing, current) else null;
        defer if (normals) |n| n.deinit(backing);
        const mirrored: ?Sample = if (settings.symmetry) |s| try reflect(sample, s) else null;
        count.* = 0;
        for (snapshot, after, 0..) |p, *out, id| {
            if (boundary[id] or (settings.pinned.len != 0 and settings.pinned[id])) continue;
            var hit = direct[id];
            var active = sample;
            if (settings.symmetry) |s| if (direct[s.pairs[id]] > hit or (direct[s.pairs[id]] == hit and s.pairs[id] < id)) {
                hit = direct[s.pairs[id]];
                active = mirrored.?;
            };
            const mask: f64 = if (settings.mask.len == 0) 1 else settings.mask[id];
            const factor: f32 = @floatCast(@as(f64, hit) * settings.strength * sample.pressure * mask);
            if (factor == 0) continue;
            if (settings.mode == .smooth or settings.mode == .relax) {
                const neighbors = graph.vertex_neighbors[graph.vertex_offsets[id]..graph.vertex_offsets[id + 1]];
                if (neighbors.len == 0) continue;
                var d = [3]f64{ 0, 0, 0 };
                for (neighbors) |v| for (0..3) |axis| {
                    d[axis] += snapshot[v][axis];
                };
                for (0..3) |axis| d[axis] = d[axis] / @as(f64, @floatFromInt(neighbors.len)) - p[axis];
                if (settings.mode == .relax) {
                    const normal = normals.?.vertices[id];
                    // Zero normals leave the point pinned: no tangent plane.
                    if (std.meta.eql(normal, g.Vec3{ 0, 0, 0 })) continue;
                    const n = try unit(normal);
                    var projection: f64 = 0;
                    for (0..3) |axis| projection += d[axis] * n[axis];
                    for (0..3) |axis| d[axis] -= projection * n[axis];
                }
                for (0..3) |axis| out[axis] = try g.math.checkedFloat(@as(f64, p[axis]) + d[axis] * factor);
            } else {
                if (settings.mode == .inflate and settings.normal_mode == .surface) {
                    active.normal = normals.?.vertices[id];
                    if (std.meta.eql(active.normal, g.Vec3{ 0, 0, 0 })) continue;
                }
                out.* = try point(settings.mode, p, active, factor);
            }
            // Self-paired points are symmetry seams. Keep their axis coordinate
            // unchanged, rather than applying two opposing displacements.
            if (settings.symmetry) |s| if (s.pairs[id] == id) {
                out[s.axis] = p[s.axis];
            };
            if (!equal(p, out.*)) count.* += 1;
        }
        if (settings.capture_trace) try traces.append(a, try a.dupe(g.Vec3, after));
    }
    var changes: std.ArrayList(Change) = .empty;
    for (before, after, 0..) |p, q, id| if (!equal(p, q)) {
        try changes.append(a, .{ .vertex = @intCast(id), .before = p, .after = q });
    };
    if (changes.items.len != 0) {
        owned.mesh.normal_coordinates = &.{};
        owned.mesh.corner_normals = &.{};
    }
    return .{ .owned = owned, .before = before, .changes = changes.items, .sample_changes = counts, .trace = traces.items };
}
/// Apply an ascending sparse transaction only when its source positions match
/// bit-for-bit. Caller supplies the matching document/topology revision; this
/// position check alone cannot identify a different mesh with identical points.
pub fn replay(a: A, mesh: g.Mesh, changes: []const Change, redo: bool) !g.mesh_io.OwnedMesh {
    try mesh.validate();
    for (changes, 0..) |change, i| {
        if (change.vertex >= mesh.positions.len or (i != 0 and change.vertex <= changes[i - 1].vertex) or !finite(change.before) or !finite(change.after)) return error.InvalidBrushTransaction;
        if (!equal(mesh.positions[change.vertex], if (redo) change.before else change.after)) return error.StaleBrushTransaction;
    }
    var owned = try g.mesh_io.clone(a, mesh);
    errdefer owned.deinit();
    const positions = try owned.arena.allocator().dupe(g.Vec3, mesh.positions);
    for (changes) |change| positions[change.vertex] = if (redo) change.after else change.before;
    owned.mesh.positions = positions;
    if (changes.len != 0) {
        owned.mesh.normal_coordinates = &.{};
        owned.mesh.corner_normals = &.{};
    }
    return owned;
}

const fixture = g.Mesh{ .positions = &.{ .{ -1, 0, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 3, 6 }, .corner_vertices = &.{ 0, 1, 3, 1, 2, 3 } };
test "brush analytic modes and zero strength preserve exact input" {
    const sample = Sample{ .center = .{ 0, 0, 0 }, .normal = .{ 0, 0, 2 }, .delta = .{ 1, 2, 3 }, .distance = 2 };
    try std.testing.expectEqual(g.Vec3{ 2, 3, 4 }, try point(.grab, .{ 1, 1, 1 }, sample, 1));
    try std.testing.expectEqual(g.Vec3{ 1, 1, 2 }, try point(.inflate, .{ 1, 1, 1 }, sample, 0.5));
    try std.testing.expectEqual(g.Vec3{ 0.5, 0.5, 1 }, try point(.pinch, .{ 1, 1, 1 }, sample, 0.5));
    try std.testing.expectEqual(g.Vec3{ 1, 1, 0.5 }, try point(.flatten, .{ 1, 1, 1 }, sample, 0.5));
    try std.testing.expectEqual(g.Vec3{ 0.5, 0.5, 0 }, try point(.crease, .{ 1, 1, 1 }, sample, 0.5));
    try std.testing.expectEqual(g.Vec3{ -0.0, 1, 1 }, try point(.grab, .{ -0.0, 1, 1 }, sample, 0));
}
test "sampled brushes symmetry masks transactions and stale replay" {
    const a = std.testing.allocator;
    var result = try stroke(a, fixture, &.{.{ .center = .{ -1, 0, 0 }, .delta = .{ 0.5, 0, 1 }, .hits = &.{.{ .vertex = 0, .weight = 1 }} }}, .{ .mode = .grab, .strength = 1, .symmetry = .{ .pairs = &.{ 2, 1, 0, 3 } }, .capture_trace = true });
    defer result.deinit();
    try std.testing.expectEqual(g.Vec3{ -0.5, 0, 1 }, result.owned.mesh.positions[0]);
    try std.testing.expectEqual(g.Vec3{ 0.5, 0, 1 }, result.owned.mesh.positions[2]);
    var undo = try replay(a, result.owned.mesh, result.changes, false);
    defer undo.deinit();
    try std.testing.expectEqualSlices(g.Vec3, fixture.positions, undo.mesh.positions);
    var redo = try replay(a, undo.mesh, result.changes, true);
    defer redo.deinit();
    try std.testing.expectEqualSlices(g.Vec3, result.owned.mesh.positions, redo.mesh.positions);
    try std.testing.expectError(error.StaleBrushTransaction, replay(a, fixture, result.changes, false));
    var masked = try stroke(a, fixture, &.{.{ .center = .{ 0, 0, 0 }, .radius = 4, .delta = .{ 0, 0, 1 } }}, .{ .mode = .grab, .mask = &.{ 0, 0.5, 1, 1 }, .pinned = &.{ false, false, true, false } });
    defer masked.deinit();
    try std.testing.expectEqual(fixture.positions[0], masked.owned.mesh.positions[0]);
    try std.testing.expectEqual(fixture.positions[2], masked.owned.mesh.positions[2]);
}
fn allocationExercise(a: A) !void {
    for (std.enums.values(Mode)) |mode| {
        var result = try stroke(a, fixture, &.{.{ .center = .{ 0, 0, 0 }, .radius = 4, .delta = .{ 1, 0, 0 } }}, .{ .mode = mode, .capture_trace = true });
        defer result.deinit();
        var undo = try replay(a, result.owned.mesh, result.changes, false);
        defer undo.deinit();
    }
}
test "all brush modes and transaction allocation failures release ownership" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}
test "symmetry overlap coalesces once and tie uses lower source index" {
    const a = std.testing.allocator;
    var result = try stroke(a, fixture, &.{.{ .center = .{ 0, 0, 0 }, .delta = .{ 0.5, 0, 0 }, .hits = &.{ .{ .vertex = 0, .weight = 1 }, .{ .vertex = 2, .weight = 1 }, .{ .vertex = 0, .weight = 0.5 }, .{ .vertex = 1, .weight = 1 } } }}, .{ .mode = .grab, .strength = 1, .symmetry = .{ .pairs = &.{ 2, 1, 0, 3 } } });
    defer result.deinit();
    try std.testing.expectEqual(@as(f32, -0.5), result.owned.mesh.positions[0][0]);
    try std.testing.expectEqual(@as(f32, 0.5), result.owned.mesh.positions[2][0]);
    try std.testing.expectEqual(@as(f32, 0), result.owned.mesh.positions[1][0]);
}
