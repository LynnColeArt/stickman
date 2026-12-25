//! Uniform bicubic B-spline patches. Borrowed row-major XYZ controls, U fastest.
//! The outer rows/columns are support controls. The parameter domain covers
//! the inner (columns-3) x (rows-3) spans. Winding follows dv cross du.
const std = @import("std");
const Vec3 = @import("math.zig").Vec3;
const D = @Vector(3, f64);
pub const Sample = struct { position: Vec3, du: Vec3, dv: Vec3, normal: Vec3 };

fn narrow(x: D) !Vec3 {
    const result: Vec3 = @as(@Vector(3, f32), @floatCast(x));
    for (result) |v| if (!std.math.isFinite(v)) return error.NonFiniteSurface;
    return result;
}

const Basis = struct {
    first: usize,
    w: [4]f64,
    d: [4]f64,
    fn at(t: f64, n: usize) !Basis {
        if (!(t >= 0 and t <= 1)) return error.InvalidParameter;
        const spans: f64 = @floatFromInt(n - 3);
        const s = t * spans;
        const i = @min(n - 4, @as(usize, @intFromFloat(s)));
        const x = s - @as(f64, @floatFromInt(i));
        const y = 1 - x;
        const h = spans / 2;
        return .{ .first = i, .w = .{ y * y * y / 6, (4 - 6 * x * x + 3 * x * x * x) / 6, (4 - 6 * y * y + 3 * y * y * y) / 6, x * x * x / 6 }, .d = .{ -h * y * y, h * x * (3 * x - 4), h * y * (4 - 3 * y), h * x * x } };
    }
};

pub const Grid = struct {
    columns: usize,
    rows: usize,
    controls: []const Vec3,

    pub fn init(columns: usize, rows: usize, controls: []const Vec3) !Grid {
        const g = Grid{ .columns = columns, .rows = rows, .controls = controls };
        try g.checkShape();
        for (controls) |p| for (p) |x| if (!std.math.isFinite(x)) return error.NonFiniteSurface;
        return g;
    }
    fn checkShape(g: Grid) !void {
        if (g.columns < 4 or g.rows < 4 or g.controls.len / g.columns != g.rows or g.controls.len % g.columns != 0) return error.InvalidLattice;
    }
    pub fn sample(g: Grid, u: f64, v: f64) !Sample {
        try g.checkShape();
        const a = try Basis.at(u, g.columns);
        const b = try Basis.at(v, g.rows);
        var p: D = @splat(0);
        var du: D = @splat(0);
        var dv: D = @splat(0);
        for (0..4) |j| for (0..4) |i| {
            const q: D = @floatCast(@as(@Vector(3, f32), g.controls[(b.first + j) * g.columns + a.first + i]));
            p += q * @as(D, @splat(a.w[i] * b.w[j]));
            du += q * @as(D, @splat(a.d[i] * b.w[j]));
            dv += q * @as(D, @splat(a.w[i] * b.d[j]));
        };
        const n: D = .{ dv[1] * du[2] - dv[2] * du[1], dv[2] * du[0] - dv[0] * du[2], dv[0] * du[1] - dv[1] * du[0] };
        const len = @sqrt(@reduce(.Add, n * n));
        if (!(len > 0)) return error.DegenerateSurface;
        return .{ .position = try narrow(p), .du = try narrow(du), .dv = try narrow(dv), .normal = try narrow(n / @as(D, @splat(len))) };
    }

    /// Caller supplies exact-sized buffers. Discard their contents on error.
    pub fn tessellate(g: Grid, steps: u16, positions: []Vec3, normals: []Vec3, indices: []u32) !void {
        const n: usize = steps;
        if (n == 0 or n > 16384 or positions.len != (n + 1) * (n + 1) or normals.len != positions.len or indices.len != 6 * n * n) return error.InvalidBufferSize;
        const scale: f64 = @floatFromInt(n);
        for (0..n + 1) |y| for (0..n + 1) |x| {
            const s = try g.sample(@as(f64, @floatFromInt(x)) / scale, @as(f64, @floatFromInt(y)) / scale);
            const k = y * (n + 1) + x;
            positions[k] = s.position;
            normals[k] = s.normal;
            if (x < n and y < n) {
                const i: u32 = @intCast(k);
                const j: u32 = @intCast(k + n + 1);
                @memcpy(indices[6 * (y * n + x) ..][0..6], &[6]u32{ i, j, i + 1, i + 1, j, j + 1 });
            }
        };
    }
};

test "affine reproduction, winding, boundaries and malformed patches" {
    var controls: [20]Vec3 = undefined;
    for (&controls, 0..) |*p, i| p.* = .{ @floatFromInt(i % 5), 0, @floatFromInt(i / 5) };
    const g = try Grid.init(5, 4, &controls);
    var p: [9]Vec3 = undefined;
    var n: [9]Vec3 = undefined;
    var t: [24]u32 = undefined;
    try g.tessellate(2, &p, &n, &t);
    try std.testing.expectEqual(Vec3{ 1, 0, 1 }, p[0]);
    try std.testing.expectEqual(Vec3{ 3, 0, 2 }, p[8]);
    try std.testing.expectEqual(Vec3{ 0, 1, 0 }, n[4]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 3, 1, 1, 3, 4 }, t[0..6]);
    try std.testing.expectError(error.InvalidParameter, g.sample(-1, 0));
    try std.testing.expectError(error.InvalidLattice, Grid.init(5, 5, &controls));
    try std.testing.expectError(error.InvalidBufferSize, g.tessellate(1, &p, &n, &t));
    controls[7][1] = 2;
    const left = try g.sample(0.499999, 0.5);
    const right = try g.sample(0.500001, 0.5);
    try std.testing.expectApproxEqAbs(left.du[1], right.du[1], 0.0001);
    @memset(&controls, @splat(0));
    try std.testing.expectError(error.DegenerateSurface, g.sample(0, 0));
    controls[0][0] = std.math.nan(f32);
    try std.testing.expectError(error.NonFiniteSurface, Grid.init(5, 4, &controls));
}
