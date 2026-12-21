//! One matrix/coordinate authority: row-major matrices, column vectors,
//! right-handed axis-angle rotations in radians; no implicit axis/unit conversion.
const std = @import("std");
pub const Vec2 = [2]f32;
pub const Vec3 = [3]f32;
pub const Mat4 = [4][4]f64;
pub const identity: Mat4 = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } };

pub fn validateAffine(m: Mat4) !void {
    for (m) |row| for (row) |x| if (!std.math.isFinite(x)) return error.NonFiniteMatrix;
    if (m[3][0] != 0 or m[3][1] != 0 or m[3][2] != 0 or m[3][3] != 1) return error.NonAffineMatrix;
}
pub fn mul(a: Mat4, b: Mat4) Mat4 {
    var out: Mat4 = @splat(@splat(0));
    for (0..4) |i| for (0..4) |j| for (0..4) |k| {
        out[i][j] += a[i][k] * b[k][j];
    };
    return out;
}
pub fn point(m: Mat4, p: Vec3) !Vec3 {
    var out: Vec3 = undefined;
    for (0..3) |i| {
        var x = m[i][3];
        for (0..3) |j| x += m[i][j] * p[j];
        out[i] = try checkedFloat(x);
    }
    return out;
}
pub fn checkedFloat(x: f64) !f32 {
    if (!std.math.isFinite(x) or @abs(x) > std.math.floatMax(f32)) return error.NumericalOverflow;
    return @floatCast(x);
}
pub fn translation(delta: Vec3) !Mat4 {
    var out = identity;
    for (delta, 0..) |x, i| {
        if (!std.math.isFinite(x)) return error.NonFiniteTranslation;
        out[i][3] = x;
    }
    return out;
}
pub fn scaling(scale: Vec3) !Mat4 {
    var out = identity;
    for (scale, 0..) |x, i| {
        if (!std.math.isFinite(x)) return error.NonFiniteScale;
        out[i][i] = x;
    }
    return out;
}
pub fn rotation(axis: Vec3, radians: f64) !Mat4 {
    if (!std.math.isFinite(radians)) return error.InvalidRotation;
    var length: f64 = 0;
    for (axis) |x| {
        if (!std.math.isFinite(x)) return error.InvalidRotation;
        length += @as(f64, x) * x;
    }
    if (length == 0) return error.InvalidRotation;
    length = @sqrt(length);
    const x = axis[0] / length;
    const y = axis[1] / length;
    const z = axis[2] / length;
    const c = @cos(radians);
    const s = @sin(radians);
    const t = 1 - c;
    return .{ .{ t * x * x + c, t * x * y - s * z, t * x * z + s * y, 0 }, .{ t * x * y + s * z, t * y * y + c, t * y * z - s * x, 0 }, .{ t * x * z - s * y, t * y * z + s * x, t * z * z + c, 0 }, .{ 0, 0, 0, 1 } };
}
/// Unit quaternion from a pure rotation matrix (Shepperd's method).
pub fn rotationQuaternion(matrix: Mat4) [4]f64 {
    const trace = matrix[0][0] + matrix[1][1] + matrix[2][2];
    if (trace > 0) {
        const root = @sqrt(trace + 1);
        return .{
            (matrix[2][1] - matrix[1][2]) / (2 * root),
            (matrix[0][2] - matrix[2][0]) / (2 * root),
            (matrix[1][0] - matrix[0][1]) / (2 * root),
            root / 2,
        };
    }
    var best: usize = 0;
    if (matrix[1][1] > matrix[0][0]) best = 1;
    if (matrix[2][2] > matrix[best][best]) best = 2;
    const root = @sqrt(1 + matrix[best][best] - matrix[(best + 1) % 3][(best + 1) % 3] - matrix[(best + 2) % 3][(best + 2) % 3]);
    return switch (best) {
        0 => .{ root / 2, (matrix[0][1] + matrix[1][0]) / (2 * root), (matrix[0][2] + matrix[2][0]) / (2 * root), (matrix[2][1] - matrix[1][2]) / (2 * root) },
        1 => .{ (matrix[0][1] + matrix[1][0]) / (2 * root), root / 2, (matrix[1][2] + matrix[2][1]) / (2 * root), (matrix[0][2] - matrix[2][0]) / (2 * root) },
        else => .{ (matrix[0][2] + matrix[2][0]) / (2 * root), (matrix[1][2] + matrix[2][1]) / (2 * root), root / 2, (matrix[1][0] - matrix[0][1]) / (2 * root) },
    };
}

pub fn around(matrix: Mat4, pivot: Vec3) !Mat4 {
    try validateAffine(matrix);
    return mul(try translation(pivot), mul(matrix, try translation(.{ -pivot[0], -pivot[1], -pivot[2] })));
}
pub fn inverse(matrix: Mat4) !Mat4 {
    try validateAffine(matrix);
    var rows: [4][8]f64 = undefined;
    for (0..4) |i| for (0..8) |j| {
        rows[i][j] = if (j < 4) matrix[i][j] else identity[i][j - 4];
    };
    for (0..4) |column| {
        var pivot = column;
        for (column + 1..4) |row| if (@abs(rows[row][column]) > @abs(rows[pivot][column])) {
            pivot = row;
        };
        if (rows[pivot][column] == 0) return error.SingularMatrix;
        std.mem.swap([8]f64, &rows[column], &rows[pivot]);
        const divisor = rows[column][column];
        for (&rows[column]) |*x| x.* /= divisor;
        for (0..4) |row| {
            if (row == column) continue;
            const factor = rows[row][column];
            for (0..8) |j| rows[row][j] -= factor * rows[column][j];
        }
    }
    var out: Mat4 = undefined;
    for (0..4) |i| for (0..4) |j| {
        out[i][j] = rows[i][j + 4];
    };
    for (out) |row| for (row) |x| if (!std.math.isFinite(x)) return error.NumericalOverflow;
    // The inverse of a validated affine matrix has this exact row. Elimination
    // can introduce roundoff there when pivoting a translated transform.
    out[3] = identity[3];
    try validateAffine(out);
    return out;
}

test "seeded affine inverse round trips include translated rotated scale" {
    var prng = std.Random.DefaultPrng.init(0x62696e64706f7365);
    const rng = prng.random();
    for (0..100) |_| {
        const transform = mul(try translation(.{ rng.float(f32) * 20, rng.float(f32) * 20, rng.float(f32) * 20 }), mul(try rotation(.{ 1, 2, 3 }, rng.float(f64) * 6), try scaling(.{ 0.1 + rng.float(f32), 0.1 + rng.float(f32), 0.1 + rng.float(f32) })));
        const inverse_transform = try inverse(transform);
        const p: Vec3 = .{ rng.float(f32), rng.float(f32), rng.float(f32) };
        const out = try point(inverse_transform, try point(transform, p));
        for (p, out) |x, y| try std.testing.expectApproxEqAbs(x, y, 2e-5);
    }
}

test "matrix convention, pivot rotation, inverse and singular error" {
    const matrix = mul(try translation(.{ 1, 2, 3 }), try scaling(.{ 2, 3, 4 }));
    const result = try point(matrix, .{ 1, 1, 1 });
    try std.testing.expectEqual(Vec3{ 3, 5, 7 }, result);
    try std.testing.expectEqual(Vec3{ 1, 1, 1 }, try point(try inverse(matrix), result));
    const rotate = try around(try rotation(.{ 0, 0, 1 }, std.math.pi / 2.0), .{ 1, 0, 0 });
    const rotated = try point(rotate, .{ 2, 0, 0 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), rotated[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), rotated[1], 1e-6);
    try std.testing.expectError(error.SingularMatrix, inverse(try scaling(.{ 1, 0, 1 })));
}
