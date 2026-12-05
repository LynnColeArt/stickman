//! Typed authored surface channels; domains, ownership and interpolation are
//! explicit. No application/editor state or source-engine implementation.
const std = @import("std");
const g = @import("root.zig");
const A = std.mem.Allocator;
pub const Domain = enum { point, corner, face };
pub const Interpolation = enum { linear, nearest };
pub const Color = [4]f32;
pub const Data = union(enum) { scalar: []const f32, vector2: []const g.Vec2, vector3: []const g.Vec3, color4: []const Color, integer: []const i32, boolean: []const bool };
pub const Layer = struct { name: []const u8, domain: Domain, interpolation: Interpolation = .linear, data: Data };
pub const Counts = struct { point: usize, corner: usize, face: usize };
pub fn count(data: Data) usize {
    return switch (data) {
        inline else => |values| values.len,
    };
}
pub fn validate(layers: []const Layer, counts: Counts) !void {
    if (layers.len > 64) return error.TooManyAttributes;
    for (layers, 0..) |layer, i| {
        if (layer.name.len == 0 or layer.name.len > 128 or !std.unicode.utf8ValidateSlice(layer.name)) return error.InvalidAttributeName;
        for (layer.name) |c| if (c < 32 or c == 127) return error.InvalidAttributeName;
        for (layers[0..i]) |previous| if (std.mem.eql(u8, previous.name, layer.name)) return error.DuplicateAttributeName;
        const expected = switch (layer.domain) {
            .point => counts.point,
            .corner => counts.corner,
            .face => counts.face,
        };
        if (count(layer.data) != expected) return error.InvalidAttributeCount;
        switch (layer.data) {
            .integer, .boolean => if (layer.interpolation != .nearest) return error.InvalidAttributeInterpolation,
            inline else => |values| for (values) |value| {
                if (comptime @TypeOf(value) == f32) {
                    if (!std.math.isFinite(value)) return error.NonFiniteAttribute;
                } else {
                    for (value) |v| {
                        if (!std.math.isFinite(v)) return error.NonFiniteAttribute;
                    }
                }
            },
        }
    }
}
/// Arena helper: the caller owns/reclaims all allocations, including partial
/// allocations on error. Public mesh/edit APIs wrap this in an owning arena.
pub fn clone(a: A, layers: []const Layer) ![]const Layer {
    const out = try a.alloc(Layer, layers.len);
    for (layers, out) |layer, *dest| {
        dest.* = layer;
        dest.name = try a.dupe(u8, layer.name);
        dest.data = switch (layer.data) {
            inline else => |values, tag| @unionInit(Data, @tagName(tag), try a.dupe(std.meta.Child(@TypeOf(values)), values)),
        };
    }
    return out;
}
pub fn gatherMap(a: A, ids: []const u32) !g.remap.Map {
    const offsets = try a.alloc(u32, ids.len + 1);
    for (offsets, 0..) |*value, i| value.* = std.math.cast(u32, i) orelse return error.MeshTooLarge;
    const weights = try a.alloc(f32, ids.len);
    @memset(weights, 1);
    return .{ .offsets = offsets, .sources = ids, .coefficients = weights };
}
pub fn interpolationMap(a: A, rows: anytype) !g.remap.Map {
    if (rows.len > std.math.maxInt(u32) / 2) return error.MeshTooLarge;
    const offsets = try a.alloc(u32, rows.len + 1);
    const ids = try a.alloc(u32, rows.len * 2);
    const weights = try a.alloc(f32, rows.len * 2);
    for (rows, 0..) |row, i| {
        offsets[i] = @intCast(i * 2);
        ids[i * 2] = row.a;
        ids[i * 2 + 1] = row.b;
        weights[i * 2] = 1 - row.factor;
        weights[i * 2 + 1] = row.factor;
    }
    offsets[rows.len] = @intCast(ids.len);
    return .{ .offsets = offsets, .sources = ids, .coefficients = weights };
}
fn mapValues(comptime T: type, a: A, values: []const T, map: g.remap.Map, policy: Interpolation) ![]const T {
    try map.validate(values.len);
    const out = try a.alloc(T, map.count());
    for (out, 0..) |*value, i| {
        const start = map.offsets[i];
        const end = map.offsets[i + 1];
        var chosen: usize = start;
        var total: f64 = 0;
        for (start..end) |j| {
            total += map.coefficients[j];
            if (map.coefficients[j] > map.coefficients[chosen] or (map.coefficients[j] == map.coefficients[chosen] and map.sources[j] < map.sources[chosen])) chosen = j;
        }
        if (policy == .nearest or end - start == 1) {
            value.* = values[map.sources[chosen]];
            continue;
        }
        if (comptime T == bool or T == i32) return error.InvalidAttributeInterpolation else {
            if (comptime T == f32) {
                var sum: f64 = 0;
                for (start..end) |j| sum += @as(f64, values[map.sources[j]]) * map.coefficients[j];
                value.* = try g.math.checkedFloat(sum / total);
            } else for (0..@typeInfo(T).array.len) |axis| {
                var sum: f64 = 0;
                for (start..end) |j| sum += @as(f64, values[map.sources[j]][axis]) * map.coefficients[j];
                value[axis] = try g.math.checkedFloat(sum / total);
            }
        }
    }
    return out;
}
pub fn remap(a: A, layers: []const Layer, point: g.remap.Map, corner: g.remap.Map, faces: []const u32) ![]const Layer {
    if (layers.len == 0) return &.{};
    const face = try gatherMap(a, faces);
    const result = try a.alloc(Layer, layers.len);
    for (layers, result) |layer, *out| {
        const map = switch (layer.domain) {
            .point => point,
            .corner => corner,
            .face => face,
        };
        out.* = layer;
        out.name = try a.dupe(u8, layer.name);
        out.data = switch (layer.data) {
            inline else => |values, tag| @unionInit(Data, @tagName(tag), try mapValues(std.meta.Child(@TypeOf(values)), a, values, map, layer.interpolation)),
        };
    }
    return result;
}
pub fn gather(a: A, layers: []const Layer, points: []const u32, corners: []const u32, faces: []const u32) ![]const Layer {
    if (layers.len == 0) return &.{};
    return remap(a, layers, try gatherMap(a, points), try gatherMap(a, corners), faces);
}
pub fn sourceIndex(layer: Layer, point: u32, corner: u32, face: u32) u32 {
    return switch (layer.domain) {
        .point => point,
        .corner => corner,
        .face => face,
    };
}

const fixture = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 4 }, .corner_vertices = &.{ 0, 1, 2, 3 }, .attributes = &.{
    .{ .name = "heat", .domain = .point, .data = .{ .scalar = &.{ 0, 1, 2, 3 } } },
    .{ .name = "paint", .domain = .corner, .data = .{ .color4 = &.{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 }, .{ 1, 1, 1, 1 } } } },
    .{ .name = "label", .domain = .face, .interpolation = .nearest, .data = .{ .integer = &.{17} } },
    .{ .name = "pinned", .domain = .point, .interpolation = .nearest, .data = .{ .boolean = &.{ true, false, true, false } } },
} };
test "typed layers deep clone and interpolate point/corner data with stable discrete ties" {
    const a = std.testing.allocator;
    try fixture.validate();
    var split = try g.mesh_split.splitEdges(a, fixture, &.{0}, 0.5);
    defer split.deinit();
    try std.testing.expectEqual(@as(f32, 0.5), split.owned.mesh.attributes[0].data.scalar[4]);
    try std.testing.expectEqual(Color{ 0.5, 0.5, 0, 1 }, split.owned.mesh.attributes[1].data.color4[1]);
    try std.testing.expectEqual(@as(i32, 17), split.owned.mesh.attributes[2].data.integer[0]);
    try std.testing.expect(split.owned.mesh.attributes[3].data.boolean[4]);
    var subdivided = try g.mesh_edit.subdivideQuads(a, fixture, &.{0});
    defer subdivided.deinit();
    try std.testing.expectEqual(@as(usize, 4), subdivided.owned.mesh.attributes[2].data.integer.len);
    try std.testing.expectEqualSlices(f32, &.{ 0, 1, 2, 3 }, fixture.attributes[0].data.scalar);
    try std.testing.expect(split.owned.mesh.attributes[0].name.ptr != fixture.attributes[0].name.ptr);
}
test "typed layer gathers survive deletion and triangulation; OBJ refuses silent loss" {
    const a = std.testing.allocator;
    var triangulated = try g.topology.triangulateConvex(a, fixture, &.{0});
    defer triangulated.deinit();
    try std.testing.expectEqual(@as(usize, 6), triangulated.owned.mesh.attributes[1].data.color4.len);
    try std.testing.expectEqual(@as(i32, 17), triangulated.owned.mesh.attributes[2].data.integer[1]);
    var removed = try g.topology.deleteFaces(a, triangulated.owned.mesh, &.{0});
    defer removed.deinit();
    try std.testing.expectEqual(@as(usize, 3), removed.owned.mesh.attributes[1].data.color4.len);
    const normals = try g.recalculateNormals(a, fixture);
    defer normals.deinit(a);
    try std.testing.expectError(error.UnsupportedObjAttributes, g.exportObj(a, fixture, normals));
    var uv = try g.uv_ops.project(a, fixture, &.{0}, .{});
    defer uv.deinit();
    try std.testing.expectEqualSlices(Color, fixture.attributes[1].data.color4, uv.mesh.attributes[1].data.color4);
}
test "typed attributes reject duplicate names wrong domains policy and nonfinite values" {
    var invalid = fixture;
    invalid.attributes = &.{ fixture.attributes[0], fixture.attributes[0] };
    try std.testing.expectError(error.DuplicateAttributeName, invalid.validate());
    invalid.attributes = &.{.{ .name = "bad", .domain = .corner, .data = .{ .scalar = &.{1} } }};
    try std.testing.expectError(error.InvalidAttributeCount, invalid.validate());
    invalid.attributes = &.{.{ .name = "tag", .domain = .face, .data = .{ .integer = &.{1} } }};
    try std.testing.expectError(error.InvalidAttributeInterpolation, invalid.validate());
    invalid.attributes = &.{.{ .name = "bad", .domain = .face, .data = .{ .scalar = &.{std.math.inf(f32)} } }};
    try std.testing.expectError(error.NonFiniteAttribute, invalid.validate());
}
fn allocationExercise(a: A) !void {
    var cloned = try g.mesh_io.clone(a, fixture);
    defer cloned.deinit();
    var inserted = try g.mesh_split.splitEdges(a, cloned.mesh, &.{0}, 0.25);
    defer inserted.deinit();
    var inset = try g.mesh_edit.insetFaces(a, fixture, &.{0}, 0.1);
    defer inset.deinit();
    var tri = try g.topology.triangulateConvex(a, fixture, &.{0});
    defer tri.deinit();
}
test "typed attribute allocation failures release nested layer names and buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}
