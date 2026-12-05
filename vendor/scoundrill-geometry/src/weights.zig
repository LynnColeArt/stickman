//! Sparse weight cleanup and undoable GUI-independent numerical strokes.
const std = @import("std");
const g = @import("root.zig");
const Allocator = std.mem.Allocator;
pub const Cleanup = struct { normalize: bool = true, locked: []const bool = &.{}, max_influences: ?u32 = null };
pub const PaintMode = enum { mix, add, subtract, replace, erase };
pub const Hit = struct { vertex: u32, opacity: f32 };
pub const Paint = struct { group: u32, mode: PaintMode, value: f32 = 1, strength: f32 = 1, cleanup: Cleanup = .{} };
pub const SampleMode = enum { mix, add, subtract, blur };
pub const SampleFalloff = enum { constant, linear, smooth };
pub const Sample = struct { center: g.Vec3, radius: f32, pressure: f32 = 1 };
pub const SampleBrush = struct {
    group: u32,
    mode: SampleMode,
    value: f32 = 1,
    strength: f32 = 1,
    falloff: SampleFalloff = .smooth,
    mask: []const bool = &.{},
    cleanup: Cleanup = .{ .normalize = false },
};
pub const Smoothing = struct {
    selected: []const u32,
    groups: []const u32,
    factor: f32 = 0.5,
    iterations: u32 = 1,
    cleanup: Cleanup = .{ .normalize = false },
};
pub const Transaction = struct {
    before: []g.Influence,
    after: []g.Influence,
    pub fn deinit(self: Transaction, a: Allocator) void {
        a.free(self.before);
        a.free(self.after);
    }
    /// Undo/redo buffers are immutable snapshots. Applying either returns a
    /// new caller-owned copy and does not retain or mutate a document pointer.
    pub fn undo(self: Transaction, a: Allocator) ![]g.Influence {
        return a.dupe(g.Influence, self.before);
    }
    pub fn redo(self: Transaction, a: Allocator) ![]g.Influence {
        return a.dupe(g.Influence, self.after);
    }
};

/// GUI-independent spherical hit evaluation. The optional mask is one bool per
/// vertex; false excludes it. Radius/falloff use the same numerical authority
/// as proportional mesh edits. Actual screen/surface hit testing stays external.
pub fn spatialHits(a: Allocator, positions: []const g.Vec3, center: g.Vec3, radius: f32, falloff: g.Falloff, mask: []const bool) ![]Hit {
    if (positions.len > std.math.maxInt(u32) or (mask.len != 0 and mask.len != positions.len)) return error.InvalidBrushMask;
    for (center) |x| if (!std.math.isFinite(x)) return error.InvalidBrush;
    _ = try g.falloffWeight(0, radius, falloff);
    var result: std.ArrayList(Hit) = .empty;
    errdefer result.deinit(a);
    for (positions, 0..) |p, i| {
        var distance: f64 = 0;
        for (p, center) |x, y| {
            if (!std.math.isFinite(x)) return error.NonFinitePosition;
            const d = @as(f64, x) - y;
            distance += d * d;
        }
        if (mask.len != 0 and !mask[i]) continue;
        const opacity: f32 = @floatCast(try g.falloffWeight(@sqrt(distance), radius, falloff));
        if (opacity > 0) try result.append(a, .{ .vertex = @intCast(i), .opacity = opacity });
    }
    return result.toOwnedSlice(a);
}

fn validatePartners(count: usize, partners: []const ?u32) !void {
    if (partners.len != count) return error.InvalidSymmetry;
    for (partners, 0..) |maybe, i| if (maybe) |id| {
        if (id >= count or partners[id] == null or partners[id].? != i) return error.InvalidSymmetry;
    };
}

/// Mirror through explicit, involutive vertex and bone correspondence, with no
/// name guessing or coordinate-space assumptions. Null vertices stay unchanged;
/// null bone partners mean that bone maps to itself.
pub fn mirror(a: Allocator, vertices: usize, groups: usize, source: []const g.Influence, vertex_partners: []const ?u32, group_partners: []const ?u32) ![]g.Influence {
    try validatePartners(vertices, vertex_partners);
    try validatePartners(groups, group_partners);
    const input = try dense(a, vertices, groups, source);
    defer a.free(input);
    const output = try a.dupe(f64, input);
    defer a.free(output);
    for (vertex_partners, 0..) |maybe, v| if (maybe) |partner| {
        for (0..groups) |group| output[v * groups + group] = input[@as(usize, partner) * groups + (group_partners[group] orelse @as(u32, @intCast(group)))];
    };
    return sparse(a, output, vertices, groups);
}

fn dense(a: Allocator, vertices: usize, groups: usize, source: []const g.Influence) ![]f64 {
    const count = std.math.mul(usize, vertices, groups) catch return error.WeightTableTooLarge;
    if (count > 64 * 1024 * 1024) return error.WeightTableTooLarge;
    const result = try a.alloc(f64, count);
    errdefer a.free(result);
    @memset(result, -1);
    for (source) |w| {
        if (w.vertex >= vertices or w.group >= groups) return error.InvalidWeightIndex;
        if (!std.math.isFinite(w.weight) or w.weight < 0 or w.weight > 1) return error.InvalidWeight;
        const index = @as(usize, w.vertex) * groups + w.group;
        if (result[index] >= 0) return error.DuplicateInfluence;
        result[index] = w.weight;
    }
    for (result) |*x| if (x.* < 0) {
        x.* = 0;
    };
    return result;
}
fn isLocked(settings: Cleanup, id: usize) bool {
    return settings.locked.len != 0 and settings.locked[id];
}
fn validateSettings(groups: usize, settings: Cleanup) !void {
    if (settings.locked.len != 0 and settings.locked.len != groups) return error.InvalidLockCount;
    if (settings.max_influences) |maximum| if (maximum == 0) return error.InvalidInfluenceLimit;
}

fn normalize(row: []f64, settings: Cleanup) !void {
    var fixed: f64 = 0;
    var mutable: f64 = 0;
    for (row, 0..) |x, i| {
        if (isLocked(settings, i)) fixed += x else mutable += x;
    }
    if (fixed > 1 + 1e-7) return error.LockedWeightOverflow;
    if (mutable > 0) {
        const scale = @max(0, 1 - fixed) / mutable;
        for (row, 0..) |*x, i| if (!isLocked(settings, i)) {
            x.* *= scale;
        };
    }
}
fn limit(row: []f64, settings: Cleanup) !void {
    const maximum = settings.max_influences orelse return;
    var active: usize = 0;
    var locked: usize = 0;
    for (row, 0..) |x, i| if (x > 0) {
        active += 1;
        if (isLocked(settings, i)) locked += 1;
    };
    if (locked > maximum) return error.TooManyLockedInfluences;
    while (active > maximum) {
        var victim: ?usize = null;
        for (row, 0..) |x, i| if (x > 0 and !isLocked(settings, i)) {
            if (victim == null or x <= row[victim.?]) victim = i;
        };
        row[victim.?] = 0;
        active -= 1;
    }
}
fn sparse(a: Allocator, data: []const f64, vertices: usize, groups: usize) ![]g.Influence {
    var out: std.ArrayList(g.Influence) = .empty;
    errdefer out.deinit(a);
    for (0..vertices) |v| for (0..groups) |group| {
        const weight: f32 = @floatCast(data[v * groups + group]);
        if (weight > 0) try out.append(a, .{ .vertex = @intCast(v), .group = @intCast(group), .weight = weight });
    };
    return out.toOwnedSlice(a);
}

pub fn cleanup(a: Allocator, vertices: usize, groups: usize, source: []const g.Influence, settings: Cleanup) ![]g.Influence {
    if (vertices > std.math.maxInt(u32) or groups > std.math.maxInt(u32)) return error.WeightTableTooLarge;
    try validateSettings(groups, settings);
    const data = try dense(a, vertices, groups, source);
    defer a.free(data);
    for (0..vertices) |v| {
        const row = data[v * groups .. (v + 1) * groups];
        try limit(row, settings);
        if (settings.normalize) try normalize(row, settings);
    }
    return sparse(a, data, vertices, groups);
}

/// Uniform neighbor-weight diffusion. Every iteration reads a complete prior
/// snapshot; unselected vertices and locked/unselected groups remain fixed
/// during filtering. Optional final cleanup may redistribute unlocked groups.
/// Missing sparse memberships act as zero and may gain positive weights.
/// Cleanup runs once after filtering, only on vertices actually smoothed.
pub fn smooth(a: Allocator, mesh: g.Mesh, settings: Smoothing) !Transaction {
    try mesh.validate();
    if (!std.math.isFinite(settings.factor) or settings.factor < 0 or settings.factor > 1) return error.InvalidSmoothFactor;
    if (settings.iterations > 10000) return error.TooManyIterations;
    try validateSettings(mesh.group_names.len, settings.cleanup);
    const selected = try g.mesh_ops.selectVertices(a, mesh, .vertex, settings.selected);
    defer a.free(selected);
    const groups = try a.alloc(bool, mesh.group_names.len);
    defer a.free(groups);
    @memset(groups, false);
    var mutable_groups: usize = 0;
    for (settings.groups) |id| {
        if (id >= groups.len) return error.InvalidWeightIndex;
        if (!groups[id] and !isLocked(settings.cleanup, id)) mutable_groups += 1;
        groups[id] = true;
    }
    var graph = try g.topology.adjacency(a, mesh);
    defer graph.deinit();
    const count = mesh.group_names.len;
    const data = try dense(a, mesh.positions.len, count, mesh.weights);
    defer a.free(data);
    const snapshot = try a.alloc(f64, data.len);
    defer a.free(snapshot);
    if (mutable_groups > 0 and settings.factor > 0) for (0..settings.iterations) |_| {
        @memcpy(snapshot, data);
        for (selected) |vertex| {
            const neighbors = graph.vertex_neighbors[graph.vertex_offsets[vertex]..graph.vertex_offsets[vertex + 1]];
            if (neighbors.len == 0) continue;
            for (groups, 0..) |chosen, group| if (chosen and !isLocked(settings.cleanup, group)) {
                var sum: f64 = 0;
                for (neighbors) |other| sum += snapshot[@as(usize, other) * count + group];
                const index = @as(usize, vertex) * count + group;
                data[index] = snapshot[index] * (1 - @as(f64, settings.factor)) + sum / @as(f64, @floatFromInt(neighbors.len)) * settings.factor;
            };
        }
    };
    if (mutable_groups > 0 and settings.factor > 0 and settings.iterations > 0) for (selected) |vertex| {
        if (graph.vertex_offsets[vertex] == graph.vertex_offsets[vertex + 1]) continue;
        const row = data[@as(usize, vertex) * count .. (@as(usize, vertex) + 1) * count];
        try limit(row, settings.cleanup);
        if (settings.cleanup.normalize) try normalize(row, settings.cleanup);
    };
    const before = try a.dupe(g.Influence, mesh.weights);
    errdefer a.free(before);
    return .{ .before = before, .after = try sparse(a, data, mesh.positions.len, count) };
}

/// GUI supplies hit vertices and opacity after hit testing/falloff/masking.
/// Hits replay sequentially; the library owns all weight arithmetic. Locked
/// target groups skip hits. Cleanup touches only vertices actually painted.
pub fn stroke(a: Allocator, vertices: usize, groups: usize, source: []const g.Influence, hits: []const Hit, paint: Paint) !Transaction {
    if (paint.group >= groups) return error.InvalidWeightIndex;
    if (!std.math.isFinite(paint.value) or paint.value < 0 or paint.value > 1 or !std.math.isFinite(paint.strength) or paint.strength < 0 or paint.strength > 1) return error.InvalidBrush;
    try validateSettings(groups, paint.cleanup);
    for (hits) |hit| if (hit.vertex >= vertices or !std.math.isFinite(hit.opacity) or hit.opacity < 0 or hit.opacity > 1) return error.InvalidBrushHit;
    const data = try dense(a, vertices, groups, source);
    defer a.free(data);
    for (hits) |hit| {
        const alpha = @as(f64, hit.opacity) * paint.strength;
        if (alpha == 0 or isLocked(paint.cleanup, paint.group)) continue;
        const row = data[@as(usize, hit.vertex) * groups .. (@as(usize, hit.vertex) + 1) * groups];
        const old = row[paint.group];
        row[paint.group] = std.math.clamp(switch (paint.mode) {
            .mix, .replace => old * (1 - alpha) + paint.value * alpha,
            .add => old + paint.value * alpha,
            .subtract => old - paint.value * alpha,
            .erase => old * (1 - alpha),
        }, 0, 1);
        if (paint.cleanup.normalize) {
            var fixed: f64 = 0;
            var other: f64 = 0;
            for (row, 0..) |x, i| if (isLocked(paint.cleanup, i)) {
                fixed += x;
            } else if (i != paint.group) {
                other += x;
            };
            if (fixed > 1 + 1e-7) return error.LockedWeightOverflow;
            row[paint.group] = @min(row[paint.group], @max(0, 1 - fixed));
            if (other > 0) {
                const scale = @max(0, 1 - fixed - row[paint.group]) / other;
                for (row, 0..) |*x, i| if (!isLocked(paint.cleanup, i) and i != paint.group) {
                    x.* *= scale;
                };
            } else row[paint.group] = @max(0, 1 - fixed);
        }
        try limit(row, paint.cleanup);
        if (paint.cleanup.normalize) try normalize(row, paint.cleanup);
    }
    const before = try a.dupe(g.Influence, source);
    errdefer a.free(before);
    return .{ .before = before, .after = try sparse(a, data, vertices, groups) };
}

/// Spherical, accumulating DOTS samples in object space. Pressure scales
/// strength, never radius. Each blur dab reads a complete preceding snapshot
/// and averages all incident face corners, including repeated/self contributors.
/// Viewport projection, occlusion, front-face culling and stroke spacing stay
/// outside this numerical contract. Isolated vertices have no paint surface.
pub fn sampledStroke(a: Allocator, mesh: g.Mesh, samples: []const Sample, brush: SampleBrush) !Transaction {
    try mesh.validate();
    const groups = mesh.group_names.len;
    if (brush.group >= groups) return error.InvalidWeightIndex;
    if (!std.math.isFinite(brush.value) or brush.value < 0 or brush.value > 1 or !std.math.isFinite(brush.strength) or brush.strength < 0 or brush.strength > 1) return error.InvalidBrush;
    if (brush.mask.len != 0 and brush.mask.len != mesh.positions.len) return error.InvalidBrushMask;
    try validateSettings(groups, brush.cleanup);
    if (brush.cleanup.max_influences != null) return error.UnsupportedBrushCleanup;
    for (samples) |sample| {
        for (sample.center) |x| if (!std.math.isFinite(x)) return error.InvalidBrushSample;
        if (!std.math.isFinite(sample.pressure) or sample.pressure < 0 or sample.pressure > 1) return error.InvalidBrushSample;
        _ = try g.falloffWeight(0, sample.radius, .linear);
    }
    const data = try dense(a, mesh.positions.len, groups, mesh.weights);
    defer a.free(data);
    var graph = try g.topology.adjacency(a, mesh);
    defer graph.deinit();
    const snapshot = try a.alloc(f64, mesh.positions.len);
    defer a.free(snapshot);
    for (samples) |sample| {
        for (snapshot, 0..) |*weight, i| weight.* = data[i * groups + brush.group];
        for (mesh.positions, 0..) |point, vertex| {
            if (isLocked(brush.cleanup, brush.group) or (brush.mask.len != 0 and !brush.mask[vertex])) continue;
            const faces = graph.vertex_faces[graph.vertex_face_offsets[vertex]..graph.vertex_face_offsets[vertex + 1]];
            if (faces.len == 0) continue;
            var squared: f64 = 0;
            for (point, sample.center) |x, y| {
                const d = @as(f64, x) - y;
                squared += d * d;
            }
            const distance = @sqrt(squared);
            const falloff = switch (brush.falloff) {
                .constant => if (distance < sample.radius) @as(f64, 1) else 0,
                .linear => try g.falloffWeight(distance, sample.radius, .linear),
                .smooth => try g.falloffWeight(distance, sample.radius, .smooth),
            };
            const alpha = falloff * brush.strength * sample.pressure;
            if (alpha == 0) continue;
            const row = data[vertex * groups .. (vertex + 1) * groups];
            const old = snapshot[vertex];
            var target: f64 = brush.value;
            if (brush.mode == .blur) {
                var total: f64 = 0;
                var count: usize = 0;
                for (faces) |face| {
                    const corners = mesh.corner_vertices[mesh.face_offsets[face]..mesh.face_offsets[face + 1]];
                    for (corners) |neighbor| total += snapshot[neighbor];
                    count += corners.len;
                }
                target = total / @as(f64, @floatFromInt(count));
            }
            row[brush.group] = std.math.clamp(switch (brush.mode) {
                .mix, .blur => old * (1 - alpha) + target * alpha,
                .add => old + target * alpha,
                .subtract => old - target * alpha,
            }, 0, 1);
            if (brush.cleanup.normalize) {
                var fixed: f64 = 0;
                var other: f64 = 0;
                for (row, 0..) |weight, group| {
                    if (isLocked(brush.cleanup, group)) fixed += weight else if (group != brush.group) other += weight;
                }
                if (fixed > 1 + 1e-7) return error.LockedWeightOverflow;
                row[brush.group] = @min(row[brush.group], @max(0, 1 - fixed));
                if (other > 0) {
                    const scale = @max(0, 1 - fixed - row[brush.group]) / other;
                    for (row, 0..) |*weight, group| if (group != brush.group and !isLocked(brush.cleanup, group)) {
                        weight.* *= scale;
                    };
                } else row[brush.group] = @max(0, 1 - fixed);
            }
            // A dab commits an authored f32 table before the next sample reads
            // it, rather than retaining invisible extra precision across dabs.
            for (row) |*weight| weight.* = @as(f32, @floatCast(weight.*));
        }
    }
    const before = try a.dupe(g.Influence, mesh.weights);
    errdefer a.free(before);
    return .{ .before = before, .after = try sparse(a, data, mesh.positions.len, groups) };
}

test "locks, normalization, influence limits and atomic stroke undo redo" {
    const a = std.testing.allocator;
    const source = [_]g.Influence{ .{ .vertex = 0, .group = 0, .weight = 0.2 }, .{ .vertex = 0, .group = 1, .weight = 0.3 }, .{ .vertex = 0, .group = 2, .weight = 0.1 } };
    const cleaned = try cleanup(a, 1, 3, &source, .{ .locked = &.{ true, false, false }, .max_influences = 2 });
    defer a.free(cleaned);
    try std.testing.expectEqual(@as(usize, 2), cleaned.len);
    try std.testing.expectEqual(@as(f32, 0.2), cleaned[0].weight);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), cleaned[1].weight, 1e-6);
    const transaction = try stroke(a, 1, 3, &source, &.{.{ .vertex = 0, .opacity = 1 }}, .{ .group = 1, .mode = .replace, .value = 0.5, .cleanup = .{ .locked = &.{ true, false, false } } });
    defer transaction.deinit(a);
    try std.testing.expectEqual(@as(f32, 0.2), transaction.after[0].weight);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), transaction.after[1].weight, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), transaction.after[2].weight, 1e-6);
    const undo = try transaction.undo(a);
    defer a.free(undo);
    try std.testing.expectEqualSlices(g.Influence, &source, undo);
    const redo = try transaction.redo(a);
    defer a.free(redo);
    try std.testing.expectEqualSlices(g.Influence, transaction.after, redo);
    try std.testing.expectError(error.TooManyLockedInfluences, cleanup(a, 1, 3, &source, .{ .locked = &.{ true, true, false }, .max_influences = 1 }));
    try std.testing.expectError(error.DuplicateInfluence, cleanup(a, 1, 1, &.{ source[0], source[0] }, .{}));
}
fn allocationExercise(a: Allocator) !void {
    const source = [_]g.Influence{.{ .vertex = 0, .group = 0, .weight = 1 }};
    const out = try cleanup(a, 1, 2, &source, .{});
    defer a.free(out);
    const tx = try stroke(a, 1, 2, &source, &.{.{ .vertex = 0, .opacity = 0.5 }}, .{ .group = 1, .mode = .add });
    defer tx.deinit(a);
    const undo = try tx.undo(a);
    defer a.free(undo);
    const redo = try tx.redo(a);
    defer a.free(redo);
    const hits = try spatialHits(a, &.{.{ 0, 0, 0 }}, .{ 0, 0, 0 }, 1, .linear, &.{});
    defer a.free(hits);
    const reflected = try mirror(a, 1, 2, &source, &.{0}, &.{ 1, 0 });
    defer a.free(reflected);
    const mesh = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 3 }, .corner_vertices = &.{ 0, 1, 2 }, .group_names = &.{"root"}, .weights = &source };
    const sampled = try sampledStroke(a, mesh, &.{ .{ .center = .{ 0, 0, 0 }, .radius = 2 }, .{ .center = .{ 1, 0, 0 }, .radius = 1 } }, .{ .group = 0, .mode = .blur });
    defer sampled.deinit(a);
    const filtered = try smooth(a, mesh, .{ .selected = &.{ 0, 1, 2 }, .groups = &.{0}, .factor = 0.5, .iterations = 2 });
    defer filtered.deinit(a);
}

test "weight smoothing diffuses missing memberships, respects locks and snapshots" {
    const a = std.testing.allocator;
    const mesh = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 4 }, .corner_vertices = &.{ 0, 1, 2, 3 }, .group_names = &.{ "root", "tip" }, .weights = &.{ .{ .vertex = 0, .group = 0, .weight = 1 }, .{ .vertex = 2, .group = 1, .weight = 1 } } };
    const tx = try smooth(a, mesh, .{ .selected = &.{ 0, 1, 2, 3 }, .groups = &.{0}, .factor = 0.5 });
    defer tx.deinit(a);
    try std.testing.expectEqual(@as(f32, 0.5), tx.after[0].weight);
    try std.testing.expectEqual(@as(f32, 0.25), tx.after[1].weight);
    try std.testing.expectEqual(@as(u32, 2), tx.after[2].vertex);
    try std.testing.expectEqual(@as(u32, 1), tx.after[2].group);
    const locked = try smooth(a, mesh, .{ .selected = &.{ 0, 1, 2, 3 }, .groups = &.{0}, .cleanup = .{ .locked = &.{ true, false } } });
    defer locked.deinit(a);
    try std.testing.expectEqualSlices(g.Influence, mesh.weights, locked.after);
    const undo = try tx.undo(a);
    defer a.free(undo);
    try std.testing.expectEqualSlices(g.Influence, mesh.weights, undo);
}

test "seeded weight normalization and locks survive limiting and painting" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7765696768747365);
    const rng = prng.random();
    for (0..100) |_| {
        var source: [8]g.Influence = undefined;
        for (&source, 0..) |*w, i| w.* = .{ .vertex = 0, .group = @intCast(i), .weight = if (i == 0) 0.1 else 0.01 + rng.float(f32) * 0.9 };
        const settings = Cleanup{ .locked = &.{ true, false, false, false, false, false, false, false }, .max_influences = 3 };
        const out = try cleanup(a, 1, 8, &source, settings);
        defer a.free(out);
        try std.testing.expect(out.len <= 3);
        try std.testing.expectEqual(@as(f32, 0.1), out[0].weight);
        var sum: f64 = 0;
        for (out) |w| sum += w.weight;
        try std.testing.expectApproxEqAbs(@as(f64, 1), sum, 2e-7);
        const tx = try stroke(a, 1, 8, out, &.{.{ .vertex = 0, .opacity = 0.7 }}, .{ .group = 1, .mode = .mix, .value = 0.3, .cleanup = settings });
        defer tx.deinit(a);
        try std.testing.expect(tx.after.len <= 3);
        try std.testing.expectEqual(@as(f32, 0.1), tx.after[0].weight);
        sum = 0;
        for (tx.after) |w| sum += w.weight;
        try std.testing.expectApproxEqAbs(@as(f64, 1), sum, 2e-7);
    }
}
test "weight cleanup and stroke allocation failures release memory" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

test "shared brush falloff, masks and explicit symmetric weight maps" {
    const a = std.testing.allocator;
    const hits = try spatialHits(a, &.{ .{ 0, 0, 0 }, .{ 0.5, 0, 0 }, .{ 1, 0, 0 } }, .{ 0, 0, 0 }, 1, .smooth, &.{ true, true, false });
    defer a.free(hits);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqual(@as(f32, 0.5), hits[1].opacity);
    const reflected = try mirror(a, 2, 2, &.{ .{ .vertex = 0, .group = 0, .weight = 1 }, .{ .vertex = 1, .group = 0, .weight = 0.25 }, .{ .vertex = 1, .group = 1, .weight = 0.75 } }, &.{ 1, 0 }, &.{ 1, 0 });
    defer a.free(reflected);
    try std.testing.expectEqual(@as(f32, 0.75), reflected[0].weight);
    try std.testing.expectEqual(@as(f32, 0.25), reflected[1].weight);
    try std.testing.expectEqual(@as(u32, 1), reflected[2].group);
}

test "sampled drawing accumulates dabs with pressure and exact transaction replay" {
    const a = std.testing.allocator;
    const mesh = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 4 }, .corner_vertices = &.{ 0, 1, 2, 3 }, .group_names = &.{"A"}, .weights = &.{ .{ .vertex = 0, .group = 0, .weight = 0.2 }, .{ .vertex = 1, .group = 0, .weight = 0.8 } } };
    const samples = [_]Sample{ .{ .center = .{ 0, 0, 0 }, .radius = 0.1 }, .{ .center = .{ 0, 0, 0 }, .radius = 0.1 }, .{ .center = .{ 0, 0, 0 }, .radius = 0.1, .pressure = 0 } };
    const tx = try sampledStroke(a, mesh, &samples, .{ .group = 0, .mode = .mix, .strength = 0.5, .falloff = .constant });
    defer tx.deinit(a);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), tx.after[0].weight, 1e-7);
    try std.testing.expectEqual(mesh.weights[1].weight, tx.after[1].weight);
    const undo = try tx.undo(a);
    defer a.free(undo);
    try std.testing.expectEqualSlices(g.Influence, mesh.weights, undo);
    const redo = try tx.redo(a);
    defer a.free(redo);
    try std.testing.expectEqualSlices(g.Influence, tx.after, redo);
    const half = try sampledStroke(a, mesh, &.{.{ .center = .{ 0, 0, 0 }, .radius = 0.1, .pressure = 0.5 }}, .{ .group = 0, .mode = .mix, .strength = 0.5 });
    defer half.deinit(a);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), half.after[0].weight, 1e-7);
}

test "sampled blur reads prior dabs and averages face corners instead of edge neighbors" {
    const a = std.testing.allocator;
    const mesh = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 0.1 } }, .face_offsets = &.{ 0, 4 }, .corner_vertices = &.{ 0, 1, 2, 3 }, .group_names = &.{"A"}, .weights = &.{ .{ .vertex = 0, .group = 0, .weight = 1 }, .{ .vertex = 4, .group = 0, .weight = 1 } } };
    const tx = try sampledStroke(a, mesh, &.{.{ .center = .{ 0, 0, 0 }, .radius = 3 }}, .{ .group = 0, .mode = .blur, .falloff = .constant });
    defer tx.deinit(a);
    try std.testing.expectEqual(@as(usize, 5), tx.after.len);
    for (tx.after[0..4]) |weight| try std.testing.expectEqual(@as(f32, 0.25), weight.weight);
    try std.testing.expectEqual(@as(f32, 1), tx.after[4].weight);
    const masked = try sampledStroke(a, mesh, &.{ .{ .center = .{ 0, 0, 0 }, .radius = 3 }, .{ .center = .{ 0, 0, 0 }, .radius = 3 } }, .{ .group = 0, .mode = .blur, .falloff = .constant, .mask = &.{ true, false, false, false, true } });
    defer masked.deinit(a);
    try std.testing.expectEqual(@as(f32, 0.0625), masked.after[0].weight);
    try std.testing.expectEqual(@as(f32, 1), masked.after[1].weight);
}

test "sampled stroke locks and malformed samples are atomic" {
    const a = std.testing.allocator;
    const mesh = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 3 }, .corner_vertices = &.{ 0, 1, 2 }, .group_names = &.{ "A", "fixed" }, .weights = &.{ .{ .vertex = 0, .group = 0, .weight = 0.8 }, .{ .vertex = 0, .group = 1, .weight = 0.2 } } };
    const tx = try sampledStroke(a, mesh, &.{.{ .center = .{ 0, 0, 0 }, .radius = 0.1 }}, .{ .group = 1, .mode = .add, .cleanup = .{ .locked = &.{ false, true } } });
    defer tx.deinit(a);
    try std.testing.expectEqualSlices(g.Influence, mesh.weights, tx.after);
    try std.testing.expectError(error.InvalidBrushSample, sampledStroke(a, mesh, &.{.{ .center = .{ 0, 0, 0 }, .radius = 1, .pressure = 2 }}, .{ .group = 0, .mode = .mix }));
    try std.testing.expectError(error.InvalidRadius, sampledStroke(a, mesh, &.{.{ .center = .{ 0, 0, 0 }, .radius = 0 }}, .{ .group = 0, .mode = .mix }));
    try std.testing.expectError(error.InvalidBrushMask, sampledStroke(a, mesh, &.{}, .{ .group = 0, .mode = .mix, .mask = &.{true} }));
    try std.testing.expectError(error.UnsupportedBrushCleanup, sampledStroke(a, mesh, &.{}, .{ .group = 0, .mode = .mix, .cleanup = .{ .max_influences = 4 } }));
}
