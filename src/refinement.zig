//! Shared-edge subdivision with bounded projection onto the implicit surface.
const std = @import("std");
const s = @import("surface.zig");
const Request = @import("generation_types.zig").Request;
const V = s.V;
fn sample(field: anytype, p: V, request: *const Request, evaluations: *usize) !f32 {
    evaluations.* += field.count;
    if (evaluations.* > request.limits.max_field_evaluations) return error.WorkBudgetExceeded;
    return field.sample(p);
}
fn project(field: anytype, origin: V, request: *const Request, evaluations: *usize) !V {
    var p = origin;
    const cell = request.document.generation.cell_size;
    const epsilon = cell * 0.01;
    for (0..3) |_| {
        const value = try sample(field, p, request, evaluations);
        if (@abs(value) < cell * 0.0001) break;
        var gradient: V = undefined;
        for (0..3) |axis| {
            var before = p;
            var after = p;
            before[axis] -= epsilon;
            after[axis] += epsilon;
            gradient[axis] = ((try sample(field, after, request, evaluations)) - (try sample(field, before, request, evaluations))) / (2 * epsilon);
        }
        const length2 = s.dot(gradient, gradient);
        if (length2 < 1e-12) break;
        var step = s.scale(gradient, value / length2);
        const length = @sqrt(s.dot(step, step));
        if (length > cell * 0.2) step = s.scale(step, cell * 0.2 / length);
        const candidate = s.sub(p, step);
        const displacement = s.sub(candidate, origin);
        p = if (s.dot(displacement, displacement) > cell * cell * 0.25) s.add(origin, s.scale(s.unit(displacement), cell * 0.5)) else candidate;
    }
    return p;
}
fn midpoint(a: std.mem.Allocator, field: anytype, request: *const Request, evaluations: *usize, cache: *std.AutoHashMap(u64, u32), p: *std.ArrayList(V), base: *std.ArrayList(V), n: *std.ArrayList(V), one: u32, two: u32) !u32 {
    const key = (@as(u64, @min(one, two)) << 32) | @max(one, two);
    if (cache.get(key)) |id| return id;
    const original = s.add(p.items[one], s.scale(s.sub(p.items[two], p.items[one]), 0.5));
    const candidate = try project(field, original, request, evaluations);
    const id: u32 = @intCast(p.items.len);
    try p.append(a, candidate);
    try base.append(a, original);
    try n.append(a, s.add(n.items[one], n.items[two]));
    try cache.put(key, id);
    return id;
}
fn faceNormal(p: []const V, ids: []const u32) V {
    return s.cross(s.sub(p[ids[1]], p[ids[0]]), s.sub(p[ids[2]], p[ids[0]]));
}
pub fn apply(a: std.mem.Allocator, field: anytype, request: *const Request, p: *std.ArrayList(V), n: *std.ArrayList(V), ids: *std.ArrayList(u32), evaluations: *usize) !void {
    const faces = ids.items.len / 3;
    if (faces == 0) return;
    if (faces > request.limits.max_triangles / 4) return error.MeshBudgetExceeded;
    var next_p: std.ArrayList(V) = .empty;
    defer next_p.deinit(a);
    var next_n: std.ArrayList(V) = .empty;
    defer next_n.deinit(a);
    var next_ids: std.ArrayList(u32) = .empty;
    defer next_ids.deinit(a);
    var base: std.ArrayList(V) = .empty;
    defer base.deinit(a);
    var mids: std.ArrayList([3]u32) = .empty;
    defer mids.deinit(a);
    var cache = std.AutoHashMap(u64, u32).init(a);
    defer cache.deinit();
    try next_p.appendSlice(a, p.items);
    try next_n.appendSlice(a, n.items);
    try base.appendSlice(a, p.items);
    try next_ids.ensureTotalCapacity(a, ids.items.len * 4);
    for (0..faces) |i| {
        if (i % 128 == 0) try request.checkCancelled();
        const tri = ids.items[i * 3 ..][0..3];
        const ab = try midpoint(a, field, request, evaluations, &cache, &next_p, &base, &next_n, tri[0], tri[1]);
        const bc = try midpoint(a, field, request, evaluations, &cache, &next_p, &base, &next_n, tri[1], tri[2]);
        const ca = try midpoint(a, field, request, evaluations, &cache, &next_p, &base, &next_n, tri[2], tri[0]);
        try mids.append(a, .{ ab, bc, ca });
        next_ids.appendSliceAssumeCapacity(&.{ tri[0], ab, ca, ab, tri[1], bc, ca, bc, tri[2], ab, bc, ca });
    }
    // Projected movement must not invert the very thin triangles near grid corners.
    // Revert only affected shared midpoints, propagating consistently to neighbors.
    for (0..8) |_| {
        var changed = false;
        for (0..faces) |i| {
            if (i % 1024 == 0) try request.checkCancelled();
            const original = faceNormal(p.items, ids.items[i * 3 ..][0..3]);
            var bad = false;
            for (0..4) |child| if (s.dot(original, faceNormal(next_p.items, next_ids.items[(i * 4 + child) * 3 ..][0..3])) <= 0) {
                bad = true;
            };
            if (bad) for (mids.items[i]) |id| {
                if (!std.meta.eql(next_p.items[id], base.items[id])) {
                    next_p.items[id] = base.items[id];
                    changed = true;
                }
            };
        }
        if (!changed) break;
    }
    for (0..faces) |i| {
        const original = faceNormal(p.items, ids.items[i * 3 ..][0..3]);
        for (0..4) |child| if (s.dot(original, faceNormal(next_p.items, next_ids.items[(i * 4 + child) * 3 ..][0..3])) <= 0) return error.RefinementFailed;
    }
    p.deinit(a);
    n.deinit(a);
    ids.deinit(a);
    p.* = next_p;
    n.* = next_n;
    ids.* = next_ids;
    next_p = .empty;
    next_n = .empty;
    next_ids = .empty;
}
