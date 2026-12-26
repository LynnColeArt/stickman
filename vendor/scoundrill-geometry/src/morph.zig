//! Unclamped shape composition, linear absolute keys and correspondence transfer.
const std = @import("std");
const g = @import("root.zig");
const m = @import("math.zig");
const Allocator = std.mem.Allocator;
/// Optional contiguous support in the point domain. Omitted deltas are zero.
/// Without a start index the caller must still supply a full dense layer.
pub const Layer = struct { deltas: []const g.Vec3, weight: f64, first_vertex: ?usize = null };
pub fn validateRange(n: usize, start: ?usize, len: usize) !void {
    if (start) |first| {
        if (first > n or len > n - first) return error.InvalidShapeSize;
    } else if (len != n) return error.InvalidShapeSize;
}
pub const AbsoluteKey = struct { time: f64, positions: []const g.Vec3 };
pub const Correspondence = struct { vertices: [3]u32, weights: [3]f32 };

/// Sparse MakeHuman target data, independently parsed as index/dx/dy/dz rows.
/// The caller owns the dense delta buffer. Duplicate/invalid indices fail.
pub fn parseTarget(a: Allocator, vertices: usize, bytes: []const u8) ![]g.Vec3 {
    if (vertices > std.math.maxInt(u32)) return error.MeshTooLarge;
    const result = try a.alloc(g.Vec3, vertices);
    errdefer a.free(result);
    @memset(result, .{ 0, 0, 0 });
    const seen = try a.alloc(bool, vertices);
    defer a.free(seen);
    @memset(seen, false);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
        const first = tokens.next() orelse continue;
        const vertex = std.fmt.parseInt(u32, first, 10) catch return error.InvalidTargetVertex;
        if (vertex >= vertices) return error.InvalidTargetVertex;
        if (seen[vertex]) return error.DuplicateTargetVertex;
        for (&result[vertex]) |*x| {
            x.* = std.fmt.parseFloat(f32, tokens.next() orelse return error.MalformedTarget) catch return error.MalformedTarget;
            if (!std.math.isFinite(x.*)) return error.NonFinitePosition;
        }
        if (tokens.next() != null) return error.MalformedTarget;
        seen[vertex] = true;
    }
    return result;
}

/// Bake an already evaluated/corrected shape as a relative delta from its base.
pub fn bakeDeltas(a: Allocator, base: []const g.Vec3, evaluated: []const g.Vec3) ![]g.Vec3 {
    if (base.len != evaluated.len) return error.InvalidShapeSize;
    try validatePositions(base);
    try validatePositions(evaluated);
    const result = try a.alloc(g.Vec3, base.len);
    errdefer a.free(result);
    for (result, base, evaluated) |*out, b, p| for (0..3) |axis| {
        out[axis] = try m.checkedFloat(@as(f64, p[axis]) - b[axis]);
    };
    return result;
}

fn validatePositions(positions: []const g.Vec3) !void {
    for (positions) |p| for (p) |x| if (!std.math.isFinite(x)) return error.NonFinitePosition;
}

/// Finite signed weights have no anatomical or artistic clamp. Later layers
/// can be externally computed identity/pose corrective deltas in this same sum.
pub fn compose(a: Allocator, base: []const g.Vec3, layers: []const Layer) ![]g.Vec3 {
    try validatePositions(base);
    for (layers) |layer| {
        try validateRange(base.len, layer.first_vertex, layer.deltas.len);
        if (!std.math.isFinite(layer.weight)) return error.InvalidShapeWeight;
        try validatePositions(layer.deltas);
    }
    const out = try a.alloc(g.Vec3, base.len);
    errdefer a.free(out);
    for (out, base, 0..) |*p, source, i| for (0..3) |axis| {
        var value: f64 = source[axis];
        for (layers) |layer| {
            const first = layer.first_vertex orelse 0;
            if (i >= first and i - first < layer.deltas.len) value += @as(f64, layer.deltas[i - first][axis]) * layer.weight;
        }
        p[axis] = try m.checkedFloat(value);
    };
    return out;
}

pub fn absolute(a: Allocator, keys: []const AbsoluteKey, time: f64) ![]g.Vec3 {
    if (keys.len == 0 or !std.math.isFinite(time)) return error.InvalidShapeTime;
    for (keys, 0..) |key, i| {
        if (!std.math.isFinite(key.time) or (i > 0 and key.time <= keys[i - 1].time)) return error.InvalidShapeTime;
        if (key.positions.len != keys[0].positions.len) return error.InvalidShapeSize;
        try validatePositions(key.positions);
    }
    var lower: usize = 0;
    while (lower + 1 < keys.len and time > keys[lower + 1].time) : (lower += 1) {}
    const upper = @min(lower + 1, keys.len - 1);
    const t: f64 = if (upper == lower) 0 else std.math.clamp((time - keys[lower].time) / (keys[upper].time - keys[lower].time), 0, 1);
    const out = try a.alloc(g.Vec3, keys[0].positions.len);
    errdefer a.free(out);
    for (out, keys[lower].positions, keys[upper].positions) |*p, lo, hi| for (0..3) |axis| {
        p[axis] = try m.checkedFloat(@as(f64, lo[axis]) * (1 - t) + @as(f64, hi[axis]) * t);
    };
    return out;
}

/// Explicit barycentric/affine correspondence. Negative coefficients support
/// extrapolation; coefficients must be finite and sum to one within 1e-6.
pub fn transfer(a: Allocator, source: []const g.Vec3, correspondence: []const Correspondence) ![]g.Vec3 {
    try validatePositions(source);
    const out = try a.alloc(g.Vec3, correspondence.len);
    errdefer a.free(out);
    for (out, correspondence) |*p, row| {
        var sum: f64 = 0;
        for (row.vertices, row.weights) |id, w| {
            if (id >= source.len) return error.InvalidCorrespondence;
            if (!std.math.isFinite(w)) return error.InvalidCorrespondence;
            sum += w;
        }
        if (@abs(sum - 1) > 1e-6) return error.InvalidCorrespondence;
        for (0..3) |axis| {
            var value: f64 = 0;
            for (row.vertices, row.weights) |id, w| value += @as(f64, source[id][axis]) * w;
            p[axis] = try m.checkedFloat(value);
        }
    }
    return out;
}

/// Explicit involutive symmetry map. Null entries remain unchanged. The mirrored
/// delta is read from the partner in the original buffer, never an edited result.
pub fn mirrorDeltas(a: Allocator, source: []const g.Vec3, partners: []const ?u32, axis: u32) ![]g.Vec3 {
    if (partners.len != source.len or axis >= 3) return error.InvalidSymmetry;
    try validatePositions(source);
    for (partners, 0..) |maybe, i| if (maybe) |id| {
        if (id >= source.len or partners[id] == null or partners[id].? != i) return error.InvalidSymmetry;
    };
    const out = try a.dupe(g.Vec3, source);
    for (partners, out) |maybe, *p| if (maybe) |id| {
        p.* = source[id];
        p[axis] = -p[axis];
    };
    return out;
}

test "extreme signed shapes, linear absolute sampling, transfer and mirrored edits" {
    const a = std.testing.allocator;
    const composed = try compose(a, &.{.{ 1, 2, 3 }}, &.{ .{ .deltas = &.{.{ 1, 0, 0 }}, .weight = 100 }, .{ .deltas = &.{.{ 0, 1, 0 }}, .weight = -2 } });
    defer a.free(composed);
    try std.testing.expectEqual(g.Vec3{ 101, 0, 3 }, composed[0]);
    const sampled = try absolute(a, &.{ .{ .time = 0, .positions = &.{.{ 0, 0, 0 }} }, .{ .time = 10, .positions = &.{.{ 2, 4, 6 }} } }, 2.5);
    defer a.free(sampled);
    try std.testing.expectEqual(g.Vec3{ 0.5, 1, 1.5 }, sampled[0]);
    const moved = try transfer(a, &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 0, 2, 0 } }, &.{.{ .vertices = .{ 0, 1, 2 }, .weights = .{ 0, 0.5, 0.5 } }});
    defer a.free(moved);
    try std.testing.expectEqual(g.Vec3{ 1, 1, 0 }, moved[0]);
    const mirrored = try mirrorDeltas(a, &.{ .{ 1, 2, 3 }, .{ 4, 5, 6 } }, &.{ 1, 0 }, 0);
    defer a.free(mirrored);
    try std.testing.expectEqual(g.Vec3{ -4, 5, 6 }, mirrored[0]);
    try std.testing.expectError(error.InvalidSymmetry, mirrorDeltas(a, &.{.{ 1, 2, 3 }}, &.{9}, 0));
    try std.testing.expectError(error.InvalidShapeSize, compose(a, &.{.{ 0, 0, 0 }}, &.{.{ .deltas = &.{}, .weight = 1 }}));
}
fn allocationExercise(a: Allocator) !void {
    const out = try compose(a, &.{.{ 0, 0, 0 }}, &.{.{ .deltas = &.{.{ 1, 0, 0 }}, .weight = 2 }});
    defer a.free(out);
    const sample = try absolute(a, &.{.{ .time = 0, .positions = out }}, 0);
    defer a.free(sample);
    const copy = try transfer(a, out, &.{.{ .vertices = .{ 0, 0, 0 }, .weights = .{ 1, 0, 0 } }});
    defer a.free(copy);
    const mirrored = try mirrorDeltas(a, out, &.{0}, 0);
    defer a.free(mirrored);
    const target = try parseTarget(a, 1, "0 0.2 0.3 0.4\n");
    defer a.free(target);
    const baked = try bakeDeltas(a, &.{.{ 0, 0, 0 }}, out);
    defer a.free(baked);
}

test "sparse target validation and corrected shape baking" {
    const a = std.testing.allocator;
    const target = try parseTarget(a, 2, "# asset metadata\n1 .1 -.2 .3\n");
    defer a.free(target);
    try std.testing.expectEqual(g.Vec3{ 0, 0, 0 }, target[0]);
    try std.testing.expectEqual(g.Vec3{ 0.1, -0.2, 0.3 }, target[1]);
    try std.testing.expectError(error.DuplicateTargetVertex, parseTarget(a, 1, "0 1 0 0\n0 0 0 0\n"));
    try std.testing.expectError(error.InvalidTargetVertex, parseTarget(a, 1, "9 1 0 0\n"));
    try std.testing.expectError(error.NonFinitePosition, parseTarget(a, 1, "0 nan 0 0\n"));
    const baked = try bakeDeltas(a, &.{.{ 1, 1, 1 }}, &.{.{ 2, 3, 4 }});
    defer a.free(baked);
    try std.testing.expectEqual(g.Vec3{ 1, 2, 3 }, baked[0]);
}
test "morph allocation failures release all buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

pub const AbsoluteMode = enum { linear, cardinal, catmull_rom, bspline };
/// Uniform four-point shape bases. Neighbor keys clamp at the ends; B-spline
/// approximates rather than interpolates key values. Cardinal coefficient .71
/// is independently recovered through public absolute-key observations.
pub fn absoluteMode(a: Allocator, keys: []const AbsoluteKey, time: f64, mode: AbsoluteMode) ![]g.Vec3 {
    if (mode == .linear) return absolute(a, keys, time);
    if (keys.len == 0 or !std.math.isFinite(time)) return error.InvalidShapeTime;
    for (keys, 0..) |key, i| {
        if (!std.math.isFinite(key.time) or (i > 0 and key.time <= keys[i - 1].time)) return error.InvalidShapeTime;
        if (key.positions.len != keys[0].positions.len) return error.InvalidShapeSize;
        try validatePositions(key.positions);
    }
    if (keys.len == 1) return a.dupe(g.Vec3, keys[0].positions);
    var lo: usize = 0;
    while (lo + 2 < keys.len and time > keys[lo + 1].time) : (lo += 1) {}
    const hi = lo + 1;
    const t = std.math.clamp((time - keys[lo].time) / (keys[hi].time - keys[lo].time), 0, 1);
    const t2 = t * t;
    const t3 = t2 * t;
    const weights: [4]f64 = if (mode == .bspline) .{ (1 - t) * (1 - t) * (1 - t) / 6, (3 * t3 - 6 * t2 + 4) / 6, (-3 * t3 + 3 * t2 + 3 * t + 1) / 6, t3 / 6 } else blk: {
        const s: f64 = if (mode == .cardinal) 0.71 else 0.5;
        break :blk .{ -s * t + 2 * s * t2 - s * t3, 1 + (s - 3) * t2 + (2 - s) * t3, s * t + (3 - 2 * s) * t2 + (s - 2) * t3, -s * t2 + s * t3 };
    };
    const indices = [4]usize{ lo -| 1, lo, hi, @min(hi + 1, keys.len - 1) };
    const out = try a.alloc(g.Vec3, keys[0].positions.len);
    errdefer a.free(out);
    for (out, 0..) |*point, i| for (0..3) |axis| {
        var value: f64 = 0;
        for (indices, weights) |key, w| value += keys[key].positions[i][axis] * w;
        point[axis] = try m.checkedFloat(value);
    };
    return out;
}
