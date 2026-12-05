//! Explicit signed-axis/unit conversion; no implicit rig fitting or scene basis.
const std = @import("std");
const g = @import("root.zig");
pub const Basis = struct { axes: [3]i8 = .{ 1, 2, 3 }, units: f64 = 1 };
pub fn matrix(basis: Basis) !g.math.Mat4 {
    if (!std.math.isFinite(basis.units) or basis.units <= 0) return error.InvalidCoordinateBasis;
    var seen = [_]bool{false} ** 3;
    var out = g.math.identity;
    for (basis.axes, 0..) |axis, row| {
        if (axis == 0 or axis < -3 or axis > 3) return error.InvalidCoordinateBasis;
        const index: usize = @intCast(@abs(axis) - 1);
        if (seen[index]) return error.InvalidCoordinateBasis;
        seen[index] = true;
        for (0..3) |column| out[row][column] = 0;
        out[row][index] = if (axis < 0) -basis.units else basis.units;
    }
    return out;
}
pub fn vectors(a: std.mem.Allocator, source: []const g.Vec3, basis: Basis) ![]g.Vec3 {
    const mapping = try matrix(basis);
    const out = try a.alloc(g.Vec3, source.len);
    errdefer a.free(out);
    for (source, out) |point, *dest| dest.* = try g.math.point(mapping, point);
    return out;
}
pub fn transform(source: g.math.Mat4, basis: Basis) !g.math.Mat4 {
    try g.math.validateAffine(source);
    const c = try matrix(basis);
    const out = g.math.mul(c, g.math.mul(source, try g.math.inverse(c)));
    try g.math.validateAffine(out);
    return out;
}
pub fn mesh(a: std.mem.Allocator, source: g.Mesh, basis: Basis) !g.mesh_io.OwnedMesh {
    _ = try matrix(basis);
    var owned = try g.mesh_io.clone(a, source);
    errdefer owned.deinit();
    owned.mesh.positions = try vectors(owned.arena.allocator(), source.positions, basis);
    const normals = try owned.arena.allocator().alloc(g.Vec3, source.normal_coordinates.len);
    var normal_basis = basis;
    normal_basis.units = 1;
    const nmat = try matrix(normal_basis);
    for (source.normal_coordinates, normals) |n, *out| out.* = try g.math.point(nmat, n);
    owned.mesh.normal_coordinates = normals;
    const determinant = nmat[0][0] * (nmat[1][1] * nmat[2][2] - nmat[1][2] * nmat[2][1]) - nmat[0][1] * (nmat[1][0] * nmat[2][2] - nmat[1][2] * nmat[2][0]) + nmat[0][2] * (nmat[1][0] * nmat[2][1] - nmat[1][1] * nmat[2][0]);
    if (determinant < 0) {
        const reversed = try g.topology.reverseWinding(a, owned.mesh);
        owned.deinit();
        return reversed.owned;
    }
    return owned;
}

pub fn tangents(a: std.mem.Allocator, source: []const [4]f32, basis: Basis) ![][4]f32 {
    _ = try matrix(basis);
    var unit_basis = basis;
    unit_basis.units = 1;
    const c = try matrix(unit_basis);
    const det = c[0][0] * (c[1][1] * c[2][2] - c[1][2] * c[2][1]) - c[0][1] * (c[1][0] * c[2][2] - c[1][2] * c[2][0]) + c[0][2] * (c[1][0] * c[2][1] - c[1][1] * c[2][0]);
    const out = try a.alloc([4]f32, source.len);
    errdefer a.free(out);
    for (source, out) |t, *dest| {
        if (t[3] != 1 and t[3] != -1) return error.InvalidCoordinateTangent;
        const xyz = try g.math.point(c, .{ t[0], t[1], t[2] });
        dest.* = .{ xyz[0], xyz[1], xyz[2], if (det < 0) -t[3] else t[3] };
    }
    return out;
}
