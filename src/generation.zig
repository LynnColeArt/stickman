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
        .ordinary => try @import("regular.zig").generate(a, request),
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
