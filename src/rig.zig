//! Rig derivation. The document's edge graph is already a skeleton: BFS from
//! a deterministic root turns the largest connected component (or the
//! component holding an explicit root override) into a bone tree, one bone per
//! tree edge, with full rigid rest frames — X along the branch, a
//! right-handed Z against world +Y with a fallback for near-vertical branches.
//! Cycle edges (rings) and every other component contribute no bones; their
//! surface stays rigid under skinning.
const std = @import("std");
const d = @import("document.zig");
const geometry = @import("geometry");
const m = geometry.math;

pub const Vec3 = [3]f32;

pub const Bone = struct {
    edge: usize,
    from: u32,
    to: u32,
    from_pos: Vec3,
    to_pos: Vec3,
};

pub const Rig = struct {
    a: std.mem.Allocator,
    root_point: u32,
    bones: []Bone,
    parents: []?u32,
    rest_local: []m.Mat4,
    rest_world: []m.Mat4,

    pub fn deinit(self: *Rig) void {
        self.a.free(self.bones);
        self.a.free(self.parents);
        self.a.free(self.rest_local);
        self.a.free(self.rest_world);
    }

    pub fn boneCount(self: *const Rig) usize {
        return self.bones.len;
    }
};

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn crossF(a: [3]f64, b: [3]f64) [3]f64 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// The rest frame of a branch: origin at the branch's parent-side joint (the
/// pivot a bend swings), X from parent to child, Z a right-handed completion
/// against world +Y, falling back to the cross with world Z for near-vertical
/// branches (X within 1e-6 of ±Y).
fn branchFrame(from_pos: Vec3, to_pos: Vec3) !m.Mat4 {
    var axis: [3]f64 = .{
        @as(f64, to_pos[0]) - @as(f64, from_pos[0]),
        @as(f64, to_pos[1]) - @as(f64, from_pos[1]),
        @as(f64, to_pos[2]) - @as(f64, from_pos[2]),
    };
    const length = @sqrt(axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2]);
    if (length == 0) return error.CollapsedEdge;
    for (&axis) |*x| x.* /= length;
    var z = crossF(axis, .{ 0, 1, 0 });
    if (z[0] * z[0] + z[1] * z[1] + z[2] * z[2] < 1e-6) z = crossF(axis, .{ 0, 0, 1 });
    const zlen = @sqrt(z[0] * z[0] + z[1] * z[1] + z[2] * z[2]);
    if (zlen == 0) return error.CollapsedEdge;
    for (&z) |*c| c.* /= zlen;
    const y = crossF(z, axis);
    return .{
        .{ axis[0], y[0], z[0], @as(f64, from_pos[0]) },
        .{ axis[1], y[1], z[1], @as(f64, from_pos[1]) },
        .{ axis[2], y[2], z[2], @as(f64, from_pos[2]) },
        .{ 0, 0, 0, 1 },
    };
}


pub fn derive(a: std.mem.Allocator, doc: *const d.Document) !Rig {
    if (doc.anim.data.root) |override| {
        if (doc.index(override) == null) return error.InvalidRoot;
    }
    const point_count = doc.point_count;
    const points = doc.pointSlice();
    const edges = doc.edgeSlice();
    if (point_count == 0) return error.EmptySkeleton;

    // Point id → point index map; edge endpoints are arbitrary identifiers.
    const id_index = try a.alloc(u32, point_count);
    defer a.free(id_index);
    for (points, 0..) |point, i| id_index[i] = point.id;
    const indexOf = struct {
        fn at(map: []const u32, id: u32) ?usize {
            for (map, 0..) |candidate, i| if (candidate == id) return i;
            return null;
        }
    }.at;

    // Component labeling by BFS over points (lowest-index point first).
    const component = try a.alloc(usize, point_count);
    defer a.free(component);
    const queue = try a.alloc(usize, point_count);
    defer a.free(queue);
    @memset(component, std.math.maxInt(usize));
    var sizes: std.ArrayList(usize) = .empty;
    defer sizes.deinit(a);
    var tails: std.ArrayList(usize) = .empty;
    defer tails.deinit(a);
    var queue_tail: usize = 0;
    for (0..point_count) |seed| {
        if (component[seed] != std.math.maxInt(usize)) continue;
        const id = sizes.items.len;
        try sizes.append(a, 0);
        var head = queue_tail;
        var tail = queue_tail;
        queue[tail] = seed;
        tail += 1;
        component[seed] = id;
        while (head < tail) {
            const at = queue[head];
            head += 1;
            sizes.items[id] += 1;
            for (edges) |edge| {
                const neighbor: ?usize = if (edge.a == points[at].id)
                    indexOf(id_index, edge.b)
                else if (edge.b == points[at].id)
                    indexOf(id_index, edge.a)
                else
                    null;
                if (neighbor) |o| {
                    if (component[o] == std.math.maxInt(usize)) {
                        component[o] = id;
                        queue[tail] = o;
                        tail += 1;
                    }
                }
            }
        }
        try tails.append(a, tail);
        queue_tail = tail;
    }
    // The skeleton component: the override's if present, else the largest
    // (earliest discovery breaks ties).
    var chosen: usize = 0;
    if (doc.anim.data.root) |override| {
        chosen = component[indexOf(id_index, override).?];
    } else {
        for (sizes.items, 0..) |size, i| {
            if (size > sizes.items[chosen]) chosen = i;
        }
    }

    // Root: the override or the lowest-index point of the component.
    var root_index: usize = std.math.maxInt(usize);
    if (doc.anim.data.root) |override| {
        root_index = indexOf(id_index, override).?;
    } else {
        for (0..point_count) |pi| {
            if (component[pi] == chosen and (root_index == std.math.maxInt(usize) or pi < root_index)) root_index = pi;
        }
    }
    if (root_index == std.math.maxInt(usize)) return error.EmptySkeleton;

    // Seed the tree BFS with the root's position inside its own component run.
    const bone_from = try a.alloc(?u32, point_count); // point index → bone ending there
    defer a.free(bone_from);
    @memset(bone_from, null);
    const pending = try a.alloc(usize, point_count);
    defer a.free(pending);
    var queue_pos: usize = 0;
    for (queue[0..tails.items[chosen]], 0..) |point_index, i| {
        if (point_index == root_index) {
            queue_pos = i;
            break;
        }
    }
    pending[0] = queue[queue_pos];
    var head: usize = 0;
    var tail: usize = 1;
    component[root_index] = std.math.maxInt(usize); // visited-for-tree marker

    var bones: std.ArrayList(Bone) = .empty;
    defer bones.deinit(a);
    var parents: std.ArrayList(?u32) = .empty;
    defer parents.deinit(a);
    while (head < tail) {
        const at = pending[head];
        head += 1;
        for (edges, 0..) |edge, ei| {
            const neighbor: ?usize = if (edge.a == points[at].id)
                indexOf(id_index, edge.b)
            else if (edge.b == points[at].id)
                indexOf(id_index, edge.a)
            else
                null;
            const o = neighbor orelse continue;
            if (component[o] != chosen) continue; // other component or already tree-visited
            component[o] = std.math.maxInt(usize);
            pending[tail] = o;
            tail += 1;
            try bones.append(a, .{
                .edge = ei,
                .from = points[at].id,
                .to = points[o].id,
                .from_pos = points[at].position,
                .to_pos = points[o].position,
            });
            try parents.append(a, bone_from[at]);
            bone_from[o] = @intCast(bones.items.len - 1);
        }
    }

    // Rest frames: every bone carries its branch frame; children compose
    // into their parent's frame, the root bone's world frame is its local.
    const count = bones.items.len;
    var out: Rig = .{
        .a = a,
        .root_point = points[root_index].id,
        .bones = try a.dupe(Bone, bones.items),
        .parents = try a.dupe(?u32, parents.items),
        .rest_local = try a.alloc(m.Mat4, count),
        .rest_world = try a.alloc(m.Mat4, count),
    };
    errdefer out.deinit();
    for (out.bones, 0..) |bone, i| {
        const world = try branchFrame(bone.from_pos, bone.to_pos);
        out.rest_world[i] = world;
        out.rest_local[i] = if (out.parents[i]) |p|
            m.mul(try m.inverse(out.rest_world[p]), world)
        else
            world;
    }
    return out;
}

test "derivation is deterministic and parents chains along the figure spine" {
    const a = std.testing.allocator;
    var doc = d.Document.figure();
    var one = try derive(a, &doc);
    defer one.deinit();
    var two = try derive(a, &doc);
    defer two.deinit();
    try std.testing.expect(one.boneCount() > 0);
    try std.testing.expectEqual(one.boneCount(), two.boneCount());
    for (one.parents, two.parents) |x, y| try std.testing.expectEqual(x, y);
    for (one.rest_local, two.rest_local) |x, y| {
        for (x, y) |xr, yr| for (xr, yr) |xc, yc| try std.testing.expectEqual(xc, yc);
    }
    // The root bone hangs from the spine root point.
    try std.testing.expect(one.parents[0] == null);
}

test "a cycle contributes its spanning tree only" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false };
    const center = try doc.add(.{ 0, 0, 0 }, 0.3);
    const ring_a = try doc.add(.{ 1, 0, 0 }, 0.1);
    const ring_b = try doc.add(.{ 0, 1, 0 }, 0.1);
    try doc.connect(center, ring_a);
    try doc.connect(center, ring_b);
    try doc.connect(ring_a, ring_b); // back-edge closing the ring
    var rig = try derive(a, &doc);
    defer rig.deinit();
    try std.testing.expectEqual(@as(usize, 2), rig.boneCount());
    for (rig.bones) |bone| try std.testing.expect(bone.edge != 2);
}

test "two components pick the largest, and an override selects its own" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false };
    // Small component (2 points).
    const s1 = try doc.add(.{ -3, 0, 0 }, 0.2);
    const s2 = try doc.add(.{ -2, 0, 0 }, 0.2);
    try doc.connect(s1, s2);
    // Large component (3 points).
    const l1 = try doc.add(.{ 0, 0, 0 }, 0.2);
    const l2 = try doc.add(.{ 1, 0, 0 }, 0.2);
    const l3 = try doc.add(.{ 2, 0, 0 }, 0.2);
    try doc.connect(l1, l2);
    try doc.connect(l2, l3);
    var r = try derive(a, &doc);
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 2), r.boneCount());
    try std.testing.expectEqual(l1, r.root_point);
    doc.anim.data.root = s1;
    var r2 = try derive(a, &doc);
    defer r2.deinit();
    try std.testing.expectEqual(@as(usize, 1), r2.boneCount());
    try std.testing.expectEqual(s1, r2.root_point);
    doc.anim.data.root = 999;
    try std.testing.expectError(error.InvalidRoot, derive(a, &doc));
}

test "branch frames put X along the branch and survive vertical branches" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false };
    const base = try doc.add(.{ 0, 0, 0 }, 0.2);
    const up = try doc.add(.{ 0, 1, 0 }, 0.2); // vertical: Z needs the fallback
    try doc.connect(base, up);
    var rig = try derive(a, &doc);
    defer rig.deinit();
    const x_axis = [3]f64{ rig.rest_world[0][0][0], rig.rest_world[0][1][0], rig.rest_world[0][2][0] };
    try std.testing.expectApproxEqAbs(@as(f64, 0), x_axis[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1), x_axis[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0), x_axis[2], 1e-6);
    const world = try geometry.deform.worldTransforms(a, rig.parents, rig.rest_local);
    defer a.free(world);
    for (world, rig.rest_world) |w, rest| {
        for (w, rest) |wr, rr| for (wr, rr) |wc, rc| try std.testing.expectEqual(rc, wc);
    }
}
