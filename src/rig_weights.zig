//! Automatic skin weights. Every generated vertex keeps up to four best
//! branch-segment influences, falloff weight `(1 - (distance/reach)²)²` with
//! reach from the branch's point radii, normalized to sum one. Unweighted
//! vertices keep their generated positions exactly under linear-blend
//! skinning, so rigid leftovers and cycle rings stay put (section 6).
const std = @import("std");
const d = @import("document.zig");
const g = @import("geometry");
const rigmod = @import("rig.zig");
const surface = @import("surface.zig");

pub const max_influences: usize = 4;

/// Falloff reach per bone: twice the branch radius so the generated surface
/// itself (distance == radius from the spine) still carries a strong grip
/// instead of the kernel's zero point.
const reach_factor: f32 = 2;

const Slot = struct { weight: f32 = 0, group: u32 = 0 };

fn keepSlot(best: *[max_influences]Slot, weight: f32, group: u32) void {
    // Descending by weight; ties keep the earlier bone (lower index).
    if (weight <= best[max_influences - 1].weight) return;
    var at: usize = max_influences - 1;
    best[at] = .{ .weight = weight, .group = group };
    while (at > 0 and best[at].weight > best[at - 1].weight) : (at -= 1) {
        const swap = best[at - 1];
        best[at - 1] = best[at];
        best[at] = swap;
    }
}

/// Caller-owned influences, sorted by (vertex, group). Deterministic for a
/// given mesh and rig.
pub fn auto(a: std.mem.Allocator, mesh: *const surface.Mesh, rig: *const rigmod.Rig, doc: *const d.Document) ![]g.Influence {
    const positions = mesh.positions;
    const roots = try doc.objectRoots(a);
    defer a.free(roots);
    const vertex_roots = try a.alloc(u32, positions.len);
    defer a.free(vertex_roots);
    if (mesh.sources.len != 0) {
        for (mesh.sources, 0..) |source, i| {
            const end = if (i + 1 < mesh.sources.len) mesh.sources[i + 1].first_vertex else positions.len;
            @memset(vertex_roots[source.first_vertex..end], roots[doc.index(source.point).?]);
        }
    } else {
        // Fused surfaces have no per-vertex control point provenance.
        for (positions, vertex_roots) |position, *layer| {
            var best_distance = std.math.inf(f32);
            for (doc.pointSlice(), 0..) |point, i| {
                const offset = surface.sub(position, point.position);
                const distance = @sqrt(surface.dot(offset, offset)) - point.radius;
                if (distance < best_distance) {
                    best_distance = distance;
                    layer.* = roots[i];
                }
            }
        }
    }
    // Index segments by object instead of linking every mesh vertex. Build
    // chains backwards so equal weights still favor the earlier bone.
    const Segment = struct {
        next: usize,
        start: surface.V,
        extent: surface.V,
        length_sq: f32,
        reach_sq: f32,
    };
    const heads = try a.alloc(usize, doc.point_count);
    defer a.free(heads);
    const segments = try a.alloc(Segment, rig.bones.len);
    defer a.free(segments);
    @memset(heads, segments.len);
    var index = rig.bones.len;
    while (index != 0) {
        index -= 1;
        const bone = rig.bones[index];
        if (bone.edge == null) continue;
        const from = doc.index(bone.from).?;
        const to = doc.index(bone.to).?;
        const reach = reach_factor * @max(doc.points[from].radius, doc.points[to].radius);
        if (reach <= 0) continue;
        const extent = surface.sub(bone.to_pos, bone.from_pos);
        const root = doc.index(bone.layer).?;
        segments[index] = .{
            .next = heads[root],
            .start = bone.from_pos,
            .extent = extent,
            .length_sq = surface.dot(extent, extent),
            .reach_sq = reach * reach,
        };
        heads[root] = index;
    }
    var out: std.ArrayList(g.Influence) = .empty;
    errdefer out.deinit(a);
    for (positions, vertex_roots, 0..) |point, layer, vi| {
        const root = doc.index(layer).?;
        var row: [max_influences]Slot = @splat(.{});
        var k = heads[root];
        while (k < segments.len) : (k = segments[k].next) {
            const segment = segments[k];
            const start = segment.start;
            const extent = segment.extent;
            const length_sq = segment.length_sq;
            const reach_sq = segment.reach_sq;
            const offset = [3]f32{ point[0] - start[0], point[1] - start[1], point[2] - start[2] };
            var t: f32 = if (length_sq > 0)
                (offset[0] * extent[0] + offset[1] * extent[1] + offset[2] * extent[2]) / length_sq
            else
                0;
            t = std.math.clamp(t, 0, 1);
            const closest = [3]f32{
                start[0] + extent[0] * t,
                start[1] + extent[1] * t,
                start[2] + extent[2] * t,
            };
            const dx = point[0] - closest[0];
            const dy = point[1] - closest[1];
            const dz = point[2] - closest[2];
            const distance_sq = dx * dx + dy * dy + dz * dz;
            const x = 1 - distance_sq / reach_sq;
            if (x <= 0) continue;
            const weight = x * x;
            if (weight <= 1e-6) continue;
            keepSlot(&row, weight, @intCast(k));
        }
        var sum: f32 = 0;
        for (row) |slot| sum += slot.weight;
        if (sum <= 1e-6) {
            if (rig.motion_joints[root]) |group| {
                try out.append(a, .{ .vertex = @intCast(vi), .group = group, .weight = 1 });
            }
            continue;
        }
        for (row) |slot| {
            if (slot.weight <= 0) continue;
            try out.append(a, .{ .vertex = @intCast(vi), .group = slot.group, .weight = slot.weight / sum });
        }
    }
    return out.toOwnedSlice(a);
}

test "weights are deterministic, capped at four and normalized" {
    const a = std.testing.allocator;
    var doc = d.Document.figure();
    defer doc.deinit();
    doc.segments = 10;
    doc.rings = 6;
    doc.generation.cell_size = 0.12;
    var mesh = try @import("generation.zig").generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    var rig = try rigmod.derive(a, &doc);
    defer rig.deinit();
    const one = try auto(a, &mesh, &rig, &doc);
    defer a.free(one);
    const two = try auto(a, &mesh, &rig, &doc);
    defer a.free(two);
    try std.testing.expectEqual(one.len, two.len);
    for (one, two) |x, y| try std.testing.expectEqual(x, y);
    var last_vertex: u32 = 0;
    var row: [max_influences]g.Influence = undefined;
    var count: usize = 0;
    var checked_rows: usize = 0;
    for (one) |influence| {
        if (influence.vertex != last_vertex and count != 0) {
            try finishRow(&row, count);
            checked_rows += 1;
            count = 0;
        }
        last_vertex = influence.vertex;
        row[count] = influence;
        count += 1;
        try std.testing.expect(count <= max_influences);
    }
    if (count != 0) {
        try finishRow(&row, count);
        checked_rows += 1;
    }
    try std.testing.expect(checked_rows > 10);
}

fn finishRow(row: *[max_influences]g.Influence, count: usize) !void {
    var sum: f32 = 0;
    for (row[0..count]) |influence| {
        sum += influence.weight;
        try std.testing.expect(influence.weight > 0);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1), sum, 1e-4);
}
