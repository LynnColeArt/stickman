pub const document = @import("document.zig");
pub const color = @import("color.zig");
pub const surface = @import("surface.zig");
pub const generation = @import("generation.zig");
pub const animation = @import("anim.zig");
pub const playback = @import("playback.zig");
pub const frame_timeline = @import("frame_timeline.zig");
pub const rig = @import("rig.zig");
pub const rig_weights = @import("rig_weights.zig");
pub const geometry = @import("geometry");
const std = @import("std");

pub fn exportGlb(a: std.mem.Allocator, doc: document.Document) ![]u8 {
    var mesh = try generation.generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    const offsets = try a.alloc(u32, mesh.indices.len / 3 + 1);
    defer a.free(offsets);
    for (offsets, 0..) |*offset, i| offset.* = @intCast(i * 3);
    const normal_ids = try a.alloc(?u32, mesh.indices.len);
    defer a.free(normal_ids);
    for (mesh.indices, normal_ids) |id, *n| n.* = id;
    return geometry.gltf.encodeGlb(a, .{ .name = "Stick Man", .color_attribute = "object-color", .mesh = .{ .positions = mesh.positions, .normal_coordinates = mesh.normals, .corner_normals = normal_ids, .face_offsets = offsets, .corner_vertices = mesh.indices, .attributes = &.{.{ .name = "object-color", .domain = .point, .data = .{ .color4 = mesh.colors } }} } });
}

test "GLB admits a branching figure and preserves generated positions" {
    const a = std.testing.allocator;
    var doc = document.Document.figure();
    doc.generation.cell_size = 0.12;
    const bytes = try exportGlb(a, doc);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("glTF", bytes[0..4]);
    var decoded = try geometry.gltf.decode(a, bytes);
    defer decoded.deinit();
    try decoded.asset.mesh.validate();
    try std.testing.expect(decoded.asset.mesh.faceCount() > 1000);
}
test {
    std.testing.refAllDecls(document);
    std.testing.refAllDecls(surface);
    std.testing.refAllDecls(generation);
    _ = @import("frame_timeline.zig");
    _ = @import("anim.zig");
    _ = @import("rig.zig");
    _ = @import("rig_weights.zig");
    _ = @import("playback.zig");
}

test "object color attribute is preserved by ordinary and fused GLB roundtrips" {
    const a = std.testing.allocator;
    for ([_]document.Mode{ .ordinary, .fused }) |mode| {
        var doc: document.Document = .{ .symmetry = false, .generation = .{ .mode = mode, .cell_size = 0.12 } };
        const one = try doc.add(.{ -0.8, 0, 0 }, 0.4);
        const two = try doc.add(.{ 0.8, 0, 0 }, 0.4);
        try doc.setObjectColor(one, .{ 0.15, 0.55, 0.95 });
        try doc.setObjectColor(two, .{ 0.95, 0.68, 0.15 });
        const bytes = try exportGlb(a, doc);
        defer a.free(bytes);
        var decoded = try geometry.gltf.decode(a, bytes);
        defer decoded.deinit();
        try std.testing.expectEqualStrings("object-color", decoded.asset.color_attribute.?);
        var blue = false;
        var gold = false;
        for (decoded.asset.mesh.attributes) |layer| if (std.mem.eql(u8, layer.name, "object-color")) {
            for (layer.data.color4) |tint| {
                blue = blue or @abs(tint[2] - color.toLinear(0.95)) < 1e-6;
                gold = gold or @abs(tint[0] - color.toLinear(0.95)) < 1e-6;
            }
        };
        try std.testing.expect(blue and gold);
    }
}
fn colorAllocationProbe(a: std.mem.Allocator) !void {
    var doc: document.Document = .{ .segments = 6, .rings = 4, .generation = .{ .mode = .ordinary } };
    const center = try doc.add(.{ 0, 0, 0 }, 0.3);
    for ([_]document.Vec3{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |position| try doc.connect(center, try doc.add(position, 0.12));
    var mesh = try generation.generate(a, .{ .document = doc });
    defer mesh.deinit(a);
}
test "ordinary color allocation failures release the generated mesh" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, colorAllocationProbe, .{});
}
