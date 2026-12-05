//! Independent convex polygon geometry and mean-value interpolation.
const std = @import("std");
const m = @import("math.zig");
pub const Vec = @Vector(3, f64);
pub fn vector(p: m.Vec3) Vec {
    return .{ p[0], p[1], p[2] };
}
pub fn dot(a: Vec, b: Vec) f64 {
    return @reduce(.Add, a * b);
}
pub fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
pub fn unit(v: Vec) !Vec {
    const length = @sqrt(dot(v, v));
    if (!std.math.isFinite(length) or length == 0) return error.DegeneratePolygon;
    return v / @as(Vec, @splat(length));
}
pub const Frame = struct { origin: Vec, normal: Vec };

/// Strict convexity excludes collinear edges and self intersections. The
/// absolute planarity bound is shared with the original triangulation contract.
pub fn validate(positions: []const m.Vec3, ids: []const u32) !Frame {
    if (ids.len < 3) return error.FaceTooSmall;
    for (ids) |id| {
        if (id >= positions.len) return error.InvalidVertexIndex;
        for (positions[id]) |x| if (!std.math.isFinite(x)) return error.NonFinitePosition;
    }
    const origin = vector(positions[ids[0]]);
    var area: Vec = @splat(0);
    for (ids, 0..) |id, i| area += cross(vector(positions[id]) - origin, vector(positions[ids[(i + 1) % ids.len]]) - origin);
    const normal = try unit(area);
    for (ids) |id| if (@abs(dot(vector(positions[id]) - origin, normal)) > 1e-5) return error.NonPlanarPolygon;
    for (ids, 0..) |id, i| {
        const p = vector(positions[id]);
        const j = (i + 1) % ids.len;
        const edge = vector(positions[ids[j]]) - p;
        for (ids, 0..) |other, k| {
            if (k == i or k == j) continue;
            if (dot(cross(edge, vector(positions[other]) - p), normal) <= 0) return error.NonConvexPolygon;
        }
    }
    return .{ .origin = origin, .normal = normal };
}

/// Floater mean-value coordinates at a strictly interior point. Positive rows
/// transport vertex and corner channels with the same affine precision.
pub fn meanValue(a: std.mem.Allocator, positions: []const m.Vec3, ids: []const u32, point: Vec) ![]f32 {
    const radii = try a.alloc(f64, ids.len);
    defer a.free(radii);
    const halves = try a.alloc(f64, ids.len);
    defer a.free(halves);
    const weights = try a.alloc(f32, ids.len);
    errdefer a.free(weights);
    for (ids, radii) |id, *radius| {
        const v = vector(positions[id]) - point;
        radius.* = @sqrt(dot(v, v));
        if (radius.* == 0) return error.InvalidInterpolationPoint;
    }
    for (ids, 0..) |id, i| {
        const j = (i + 1) % ids.len;
        const u = vector(positions[id]) - point;
        const v = vector(positions[ids[j]]) - point;
        const denominator = radii[i] * radii[j] + dot(u, v);
        if (denominator <= 0) return error.InvalidInterpolationPoint;
        const c = cross(u, v);
        halves[i] = @sqrt(dot(c, c)) / denominator;
    }
    var total: f64 = 0;
    for (0..ids.len) |i| total += (halves[(i + ids.len - 1) % ids.len] + halves[i]) / radii[i];
    if (!std.math.isFinite(total) or total <= 0) return error.InvalidInterpolationPoint;
    for (weights, 0..) |*weight, i| weight.* = try m.checkedFloat(((halves[(i + ids.len - 1) % ids.len] + halves[i]) / radii[i]) / total);
    return weights;
}

test "mean-value rows reproduce interior points and affine fields" {
    const a = std.testing.allocator;
    const positions = [_]m.Vec3{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 1, 0 }, .{ 0, 1, 0 } };
    const ids = [_]u32{ 0, 1, 2, 3 };
    _ = try validate(&positions, &ids);
    const weights = try meanValue(a, &positions, &ids, .{ 0.3, 0.4, 0 });
    defer a.free(weights);
    var sum: f64 = 0;
    var point: Vec = @splat(0);
    for (weights, positions) |weight, p| {
        try std.testing.expect(weight > 0);
        sum += weight;
        point += vector(p) * @as(Vec, @splat(weight));
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1), sum, 1e-7);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), point[0], 1e-7);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), point[1], 1e-7);
    try std.testing.expectError(error.DegeneratePolygon, validate(&.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 } }, &.{ 0, 1, 2 }));
}

/// Oriented mean-value coordinates for explicit face-local extrapolation.
/// Vertex and on-edge cases are handled by the caller before this helper.
pub fn meanValueSigned(a: std.mem.Allocator, positions: []const m.Vec3, ids: []const u32, point: Vec, normal: Vec) ![]f32 {
    const radii = try a.alloc(f64, ids.len);
    defer a.free(radii);
    const halves = try a.alloc(f64, ids.len);
    defer a.free(halves);
    for (ids, radii) |id, *radius| {
        const v = vector(positions[id]) - point;
        radius.* = @sqrt(dot(v, v));
        if (radius.* == 0) return error.InvalidInterpolationPoint;
    }
    for (ids, 0..) |id, i| {
        const j = (i + 1) % ids.len;
        const u = vector(positions[id]) - point;
        const v = vector(positions[ids[j]]) - point;
        const denominator = radii[i] * radii[j] + dot(u, v);
        if (denominator <= 0) return error.InvalidInterpolationPoint;
        halves[i] = dot(cross(u, v), normal) / denominator;
    }
    var total: f64 = 0;
    for (0..ids.len) |i| total += (halves[(i + ids.len - 1) % ids.len] + halves[i]) / radii[i];
    if (!std.math.isFinite(total) or total == 0) return error.InvalidInterpolationPoint;
    const weights = try a.alloc(f32, ids.len);
    errdefer a.free(weights);
    for (weights, 0..) |*weight, i| weight.* = try m.checkedFloat(((halves[(i + ids.len - 1) % ids.len] + halves[i]) / radii[i]) / total);
    return weights;
}
test "signed mean value reproduces an exterior face point" {
    const a = std.testing.allocator;
    const source = [_]m.Vec3{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } };
    const weights = try meanValueSigned(a, &source, &.{ 0, 1, 2, 3 }, .{ 1.1, 0.3, 0 }, .{ 0, 0, 1 });
    defer a.free(weights);
    var point: Vec = @splat(0);
    for (source, weights) |p, w| point += vector(p) * @as(Vec, @splat(w));
    try std.testing.expectApproxEqAbs(@as(f64, 1.1), point[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), point[1], 1e-6);
}
