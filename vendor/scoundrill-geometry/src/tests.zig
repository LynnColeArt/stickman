const std = @import("std");
const g = @import("root.zig");
const a = std.testing.allocator;
const quad = g.Mesh{
    .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } },
    .face_offsets = &.{ 0, 4 },
    .corner_vertices = &.{ 0, 1, 2, 3 },
    .uv_coordinates = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } },
    .corner_uvs = &.{ 0, 1, 2, 3 },
    .group_names = &.{"root"},
    .weights = &.{.{ .vertex = 0, .group = 0, .weight = 1 }},
};
const op = g.Operation{ .selected = &.{0}, .translation = .{ 0, 0, 1 }, .radius = 2 };

test "falloff, nearest selection, radius boundary and immutable input" {
    const p = [_]g.Vec3{ .{ 0, 0, 0 }, .{ 0.25, 0, 0 }, .{ 0.5, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 } };
    var operation = op;
    operation.radius = 1;
    const result = try g.proportionalTranslate(a, &p, operation);
    defer a.free(result);
    try std.testing.expectEqual(@as(f32, 1), result[0][2]);
    try std.testing.expectEqual(@as(f32, 0.84375), result[1][2]);
    try std.testing.expectEqual(@as(f32, 0.5), result[2][2]);
    try std.testing.expectEqual(@as(f32, 0), result[3][2]);
    try std.testing.expectEqual(@as(f32, 0), result[4][2]);
    operation.falloff = .linear;
    operation.selected = &.{ 0, 4, 4 };
    const multi = try g.proportionalTranslate(a, &p, operation);
    defer a.free(multi);
    try std.testing.expectEqual(@as(f32, 0.75), multi[1][2]);
    try std.testing.expectEqual(@as(f32, 1), multi[4][2]);
    try std.testing.expectEqual(@as(f32, 0), p[0][2]);
}

test "bounds, polygon normals, degenerate detection and OBJ seams" {
    try quad.validate();
    const n = try g.recalculateNormals(a, quad);
    defer n.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), n.degenerate_faces);
    try std.testing.expectEqual(g.Vec3{ 0, 0, 1 }, n.faces[0]);
    for (n.vertices) |v| try std.testing.expectEqual(g.Vec3{ 0, 0, 1 }, v);
    const b = (try g.bounds(quad.positions)).?;
    try std.testing.expectEqual(g.Vec3{ 0, 0, 0 }, b.min);
    try std.testing.expectEqual(g.Vec3{ 1, 1, 0 }, b.max);
    try std.testing.expectEqual(@as(?g.Bounds, null), try g.bounds(&.{}));
    const obj = try g.exportObj(a, quad, n);
    defer a.free(obj);
    try std.testing.expect(std.mem.indexOf(u8, obj, "f 1/1/1 2/2/2 3/3/3 4/4/4\n") != null);
    var degenerate = quad;
    degenerate.positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 }, .{ 3, 0, 0 } };
    const zero = try g.recalculateNormals(a, degenerate);
    defer zero.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), zero.degenerate_faces);
    try std.testing.expectEqual(g.Vec3{ 0, 0, 0 }, zero.faces[0]);
}

test "malformed topology, attributes, numeric and selection inputs" {
    var m = quad;
    m.face_offsets = &.{};
    try std.testing.expectError(error.InvalidOffsets, m.validate());
    m.face_offsets = &.{ 0, 5 };
    try std.testing.expectError(error.InvalidOffsets, m.validate());
    m.face_offsets = &.{ 0, 3, 2, 4 };
    try std.testing.expectError(error.InvalidOffsets, m.validate());
    m = quad;
    m.corner_vertices = &.{ 0, 1, 2, 4 };
    try std.testing.expectError(error.InvalidVertexIndex, m.validate());
    m.corner_vertices = &.{ 0, 1, 2, 0 };
    try std.testing.expectError(error.RepeatedFaceVertex, m.validate());
    m = quad;
    m.corner_uvs = &.{ 0, 1, 2, 9 };
    try std.testing.expectError(error.InvalidUvIndex, m.validate());
    m.corner_uvs = &.{0};
    try std.testing.expectError(error.InvalidUvCount, m.validate());
    m = quad;
    m.face_materials = &.{0};
    try std.testing.expectError(error.InvalidFaceAttributeIndex, m.validate());
    m = quad;
    m.weights = &.{.{ .vertex = 99, .group = 0, .weight = 1 }};
    try std.testing.expectError(error.InvalidWeightIndex, m.validate());
    m.weights = &.{.{ .vertex = 0, .group = 0, .weight = std.math.nan(f32) }};
    try std.testing.expectError(error.InvalidWeight, m.validate());
    var bad = op;
    bad.radius = 0;
    try std.testing.expectError(error.InvalidRadius, g.proportionalTranslate(a, quad.positions, bad));
    bad.radius = std.math.inf(f32);
    try std.testing.expectError(error.InvalidRadius, g.proportionalTranslate(a, quad.positions, bad));
    bad.radius = 0.00001;
    try std.testing.expectError(error.InvalidRadius, g.proportionalTranslate(a, quad.positions, bad));
    bad = op;
    bad.selected = &.{};
    try std.testing.expectError(error.EmptySelection, g.proportionalTranslate(a, quad.positions, bad));
    bad.selected = &.{99};
    try std.testing.expectError(error.InvalidSelection, g.proportionalTranslate(a, quad.positions, bad));
    bad = op;
    bad.translation[0] = std.math.nan(f32);
    try std.testing.expectError(error.NonFiniteTranslation, g.proportionalTranslate(a, quad.positions, bad));
    try std.testing.expectError(error.NonFinitePosition, g.proportionalTranslate(a, &.{.{ std.math.inf(f32), 0, 0 }}, op));
}

test "batch failures never partially write, aliasing rejected" {
    var output = [_]g.Vec3{.{ 123, 456, 789 }} ** 4;
    const before = output;
    var bad = op;
    bad.selected = &.{ 0, 99 };
    try std.testing.expectError(error.InvalidSelection, g.proportionalTranslateInto(quad.positions, bad, &output));
    try std.testing.expectEqualSlices(g.Vec3, &before, &output);
    try std.testing.expectError(error.AliasedBuffers, g.proportionalTranslateInto(&output, op, &output));
    const huge = [_]g.Vec3{ .{ 0, 0, 0 }, .{ std.math.floatMax(f32), 0, 0 } };
    const overflow_op = g.Operation{ .selected = &.{ 0, 1 }, .translation = .{ std.math.floatMax(f32), 0, 0 }, .radius = 1 };
    try std.testing.expectError(error.NumericalOverflow, g.proportionalTranslateInto(&huge, overflow_op, output[0..2]));
    try std.testing.expectEqualSlices(g.Vec3, &before, &output);
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    const positions = try g.proportionalTranslate(allocator, quad.positions, op);
    defer allocator.free(positions);
    var mesh = quad;
    mesh.positions = positions;
    const normals = try g.recalculateNormals(allocator, mesh);
    defer normals.deinit(allocator);
    const obj = try g.exportObj(allocator, mesh, normals);
    defer allocator.free(obj);
}
test "every allocation failure releases buffers" {
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{});
}

test "deterministic randomized deformation invariants" {
    var random = std.Random.DefaultPrng.init(0x53434f554e445249);
    const rng = random.random();
    var positions: [64]g.Vec3 = undefined;
    for (0..100) |_| {
        for (&positions) |*p| for (p) |*x| {
            x.* = rng.float(f32) * 20 - 10;
        };
        const operation = g.Operation{ .selected = &.{ 0, 7, 22 }, .translation = .{ 1, -2, 0.5 }, .radius = 4 };
        const out = try g.proportionalTranslate(a, &positions, operation);
        defer a.free(out);
        const again = try g.proportionalTranslate(a, &positions, operation);
        defer a.free(again);
        try std.testing.expectEqualSlices(g.Vec3, out, again);
        for (out, positions) |p, src| {
            for (p) |x| try std.testing.expect(std.math.isFinite(x));
            try std.testing.expect(p[0] >= src[0] and p[0] <= src[0] + 1);
            try std.testing.expect(p[1] <= src[1] and p[1] >= src[1] - 2);
            try std.testing.expect(p[2] >= src[2] and p[2] <= src[2] + 0.5);
        }
    }
}
