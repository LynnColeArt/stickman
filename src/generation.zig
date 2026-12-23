//! Single document-to-mesh boundary used by editor, CLI and export.
const std = @import("std");
const surface = @import("surface.zig");
pub const Request = @import("generation_types.zig").Request;
pub const Limits = @import("generation_types.zig").Limits;
pub const fusedSourcePoint = @import("fused.zig").sourcePoint;
pub fn generate(a: std.mem.Allocator, request: Request) !surface.Mesh {
    try request.document.validate();
    try request.checkCancelled();
    var mesh = switch (request.document.generation.mode) {
        .ordinary => try regularWithinBudget(a, request),
        .fused => try @import("fused.zig").generate(a, request),
    };
    errdefer mesh.deinit(a);
    try request.checkCancelled();
    if (mesh.indices.len / 3 > request.limits.max_triangles) return error.MeshBudgetExceeded;
    mesh.revision = request.revision;
    mesh.mode = request.document.generation.mode;
    return mesh;
}
/// Generate the legacy shell mesh for comparison with older project output.
pub fn referenceMesh(a: std.mem.Allocator, doc: @import("document.zig").Document) !surface.Mesh {
    var mesh = try surface.generate(a, doc);
    errdefer mesh.deinit(a);
    const color = @import("color.zig");
    const colors = try a.alloc(color.RGBA, mesh.positions.len);
    mesh.colors = colors;
    var offset: usize = 0;
    for (doc.pointSlice()) |p| {
        const count = doc.segments * (doc.rings - 1) + 2;
        @memset(colors[offset..][0..count], color.linear(p.color));
        offset += count;
    }
    for (doc.edgeSlice()) |e| for ([_]u32{ e.a, e.b }) |id| {
        @memset(colors[offset..][0..doc.segments], color.linear(doc.points[doc.index(id).?].color));
        offset += doc.segments;
    };
    return mesh;
}
test {
    std.testing.refAllDecls(@import("fused.zig"));
}

// Keep the requested quality in the project. Large compositions that exceed
// the triangle budget can still be posed, rendered and exported at lower detail.
fn regularWithinBudget(a: std.mem.Allocator, request: Request) !surface.Mesh {
    var attempt = request;
    const doc = &attempt.document;
    while (true) {
        return @import("regular.zig").generate(a, attempt) catch |err| {
            if (err != error.MeshBudgetExceeded or (doc.segments == 6 and doc.rings == 4)) return err;
            try attempt.checkCancelled();
            doc.segments = @max(6, doc.segments / 2);
            doc.rings = @max(4, doc.rings / 2);
            continue;
        };
    }
}

test "regular scenes adapt tessellation within budget without changing saved quality" {
    const a = std.testing.allocator;
    var doc: @import("document.zig").Document = .{};
    defer doc.deinit();
    _ = try doc.add(@splat(0), 0.2);
    var mesh = try generate(a, .{ .document = doc, .limits = .{ .max_triangles = 400 } });
    defer mesh.deinit(a);
    try std.testing.expect(mesh.indices.len > 0 and mesh.indices.len / 3 <= 400);
    try std.testing.expect(doc.segments == 32 and doc.rings == 24);
    try std.testing.expectError(error.MeshBudgetExceeded, generate(a, .{ .document = doc, .limits = .{ .max_triangles = 12 } }));
}
