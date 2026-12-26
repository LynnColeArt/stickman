//! One bone tree per connected object. An animated object position adds a
//! translation joint above its branches, including objects with only one point.
const std = @import("std");
const s = @import("surface.zig");
const d = @import("document.zig");
const geometry = @import("geometry");
const m = geometry.math;

pub const Vec3 = [3]f32;

const Bits = std.DynamicBitSetUnmanaged;
pub const Bone = struct {
    group: ?u32 = null,
    edge: ?usize,
    layer: u32,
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
    motion_joints: []?u32,
    motion_anchors: Bits,

    pub fn deinit(self: *Rig) void {
        self.a.free(self.motion_joints);
        self.motion_anchors.deinit(self.a);
        self.a.free(self.bones);
        self.a.free(self.parents);
        self.a.free(self.rest_local);
        self.a.free(self.rest_world);
    }

    pub fn matches(self: *const Rig, doc: *const d.Document) bool {
        const scene = &doc.anim.data.scene;
        var count: usize = 0;
        for (self.bones, self.parents) |bone, parent| {
            if (bone.edge != null) continue;
            const link = if (bone.group) |id| blk: {
                const g = scene.get(id) orelse return false;
                if (!std.meta.eql(g.pivot, bone.from_pos)) return false;
                count += 1;
                break :blk g.link;
            } else scene.links[doc.index(bone.from).?];
            const existing = if (parent) |at| self.bones[at].group else null;
            if (existing != link.parent) return false;
        }
        return count == scene.count;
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

pub fn motionAnchors(a: std.mem.Allocator, doc: *const d.Document, roots: []const u32) !Bits {
    var result = try Bits.initEmpty(a, doc.point_count);
    const scene = &doc.anim.data.scene;
    for (doc.pointSlice(), 0..) |p, i| {
        if (roots[i] == p.id and scene.links[i].active()) result.set(i);
    }
    for (doc.anim.data.tracks[0..doc.anim.data.track_count]) |*track| {
        if (track.kind != .position) continue;
        const index = doc.index(track.point) orelse continue;
        result.unset(doc.index(roots[index]).?);
        result.set(index);
    }
    return result;
}

/// The group joint is at its pivot. Conjugate any attachment by the joint's
/// rest origin before applying the independently keyed local motion.
pub fn delta(doc: *const d.Document, bone: Bone, time: f64) !m.Mat4 {
    return sampledDelta(doc, bone, time, time);
}

pub fn sampledDelta(doc: *const d.Document, bone: Bone, time: f64, lattice_time: ?f64) !m.Mat4 {
    const scene = &doc.anim.data.scene;
    const link = if (bone.group) |id| scene.get(id).?.link else scene.links[doc.index(bone.from).?];
    const p = bone.from_pos;
    const bind = if (link.bind != null) try m.around(try link.matrix(), .{ -p[0], -p[1], -p[2] }) else m.identity;
    if (bone.group) |id| {
        const local = try scene.sample(id, time).matrix();
        const attachment = scene.get(id).?.attachment orelse return m.mul(bind, local);
        if (doc.anim.data.surface_end == 0 and !(attachment.align_normal orelse false)) return m.mul(bind, local);
        const target = try d.patches_api.sampleAt(doc, attachment, lattice_time);
        var follow = try m.translation(s.sub(target.position, p));
        if (attachment.align_normal orelse false) {
            const n = target.normal;
            const axis = s.V{ n[2], 0, -n[0] };
            const len = @sqrt(s.dot(axis, axis));
            const tilt = if (len > 0) try m.rotation(axis, std.math.atan2(@as(f64, len), @as(f64, n[1]))) else if (n[1] < 0) try m.rotation(.{ 1, 0, 0 }, std.math.pi) else m.identity;
            follow = m.mul(follow, tilt);
        }
        return m.mul(bind, m.mul(follow, local));
    }
    if (doc.anim.data.positionTrackIndex(bone.from)) |index| {
        const track = &doc.anim.data.tracks[index];
        if (track.key_count > 0) return m.mul(bind, try m.translation(try track.samplePosition(&doc.anim.data, time)));
    }
    return bind;
}

pub fn derive(a: std.mem.Allocator, doc: *const d.Document) !Rig {
    if (doc.point_count == 0) return error.EmptySkeleton;
    const points = doc.pointSlice();
    const roots = try doc.objectRoots(a);
    defer a.free(roots);
    const override = if (doc.anim.data.root) |id| doc.index(id) orelse return error.InvalidRoot else null;
    var motion = try motionAnchors(a, doc, roots);
    errdefer motion.deinit(a);
    const motion_joints = try a.alloc(?u32, points.len);
    errdefer a.free(motion_joints);
    @memset(motion_joints, null);
    const sizes = try a.alloc(usize, points.len);
    defer a.free(sizes);
    @memset(sizes, 0);
    for (roots[0..points.len]) |root| sizes[doc.index(root).?] += 1;
    var primary: usize = 0;
    for (sizes[0..points.len], 0..) |size, i| if (size > sizes[primary]) {
        primary = i;
    };

    var bones: std.ArrayList(Bone) = .empty;
    defer bones.deinit(a);
    var parents: std.ArrayList(?u32) = .empty;
    defer parents.deinit(a);
    const scene = &doc.anim.data.scene;
    const joints = try a.alloc(u32, scene.count);
    defer a.free(joints);
    // Parent joints must precede their children even after reparenting.
    const Order = struct {
        depth: usize,
        index: usize,
        fn earlier(_: void, lhs: @This(), rhs: @This()) bool {
            return if (lhs.depth == rhs.depth) lhs.index < rhs.index else lhs.depth < rhs.depth;
        }
    };
    const order = try a.alloc(Order, scene.count);
    defer a.free(order);
    for (scene.items[0..scene.count], order, 0..) |g, *entry, i| {
        entry.* = .{ .depth = try scene.depth(g.link.parent), .index = i };
    }
    std.mem.sort(Order, order, {}, Order.earlier);
    for (order) |entry| {
        const g = scene.items[entry.index];
        joints[entry.index] = @intCast(bones.items.len);
        try bones.append(a, .{ .group = g.id, .edge = null, .layer = 0, .from = 0, .to = 0, .from_pos = g.pivot, .to_pos = g.pivot });
        try parents.append(a, if (g.link.parent) |id| joints[scene.index(id).?] else null);
    }
    const ending = try a.alloc(?u32, points.len);
    defer a.free(ending);
    @memset(ending, null);
    var visited = try Bits.initEmpty(a, points.len);
    defer visited.deinit(a);
    const queue = try a.alloc(usize, points.len);
    defer a.free(queue);
    for (points, 0..) |root, i| {
        if (root.id != roots[i]) continue;
        const seed = if (override != null and roots[override.?] == root.id) override.? else i;
        var anchors = motion.iterator(.{});
        while (anchors.next()) |index| {
            if (roots[index] != root.id) continue;
            if (motion_joints[i] != null) return error.ConflictingObjectAnimation;
            motion_joints[i] = @intCast(bones.items.len);
            const anchor = points[index];
            try bones.append(a, .{ .edge = null, .layer = root.id, .from = anchor.id, .to = anchor.id, .from_pos = anchor.position, .to_pos = anchor.position });
            try parents.append(a, if (scene.links[i].parent) |id| joints[scene.index(id).?] else null);
        }
        ending[seed] = motion_joints[i];
        queue[0] = seed;
        visited.set(seed);
        var head: usize = 0;
        var tail: usize = 1;
        while (head < tail) : (head += 1) {
            const at = queue[head];
            for (doc.edgeSlice(), 0..) |edge, index| {
                const neighbor = if (edge.a == points[at].id) edge.b else if (edge.b == points[at].id) edge.a else continue;
                const to = doc.index(neighbor) orelse return error.InvalidEdge;
                if (visited.isSet(to)) continue;
                visited.set(to);
                queue[tail] = to;
                tail += 1;
                ending[to] = @intCast(bones.items.len);
                try bones.append(a, .{ .edge = index, .layer = root.id, .from = points[at].id, .to = neighbor, .from_pos = points[at].position, .to_pos = points[to].position });
                try parents.append(a, ending[at]);
            }
        }
    }

    const world = try a.alloc(m.Mat4, bones.items.len);
    errdefer a.free(world);
    const local = try a.alloc(m.Mat4, bones.items.len);
    errdefer a.free(local);
    for (bones.items, parents.items, 0..) |bone, parent, i| {
        world[i] = if (bone.edge == null) try m.translation(bone.from_pos) else try branchFrame(bone.from_pos, bone.to_pos);
        local[i] = if (parent) |at| m.mul(try m.inverse(world[at]), world[i]) else world[i];
    }
    const owned_bones = try bones.toOwnedSlice(a);
    errdefer a.free(owned_bones);
    const owned_parents = try parents.toOwnedSlice(a);
    return .{
        .a = a,
        .root_point = points[override orelse primary].id,
        .bones = owned_bones,
        .parents = owned_parents,
        .rest_local = local,
        .rest_world = world,
        .motion_joints = motion_joints,
        .motion_anchors = motion,
    };
}

test "derivation is deterministic and parents chains along the figure spine" {
    const a = std.testing.allocator;
    var doc = d.Document.figure();
    defer doc.deinit();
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
    defer doc.deinit();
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

test "two components keep both bone trees and the override chooses the primary root" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false };
    defer doc.deinit();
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
    try std.testing.expectEqual(@as(usize, 3), r.boneCount());
    try std.testing.expectEqual(l1, r.root_point);
    doc.anim.data.root = s1;
    var r2 = try derive(a, &doc);
    defer r2.deinit();
    try std.testing.expectEqual(@as(usize, 3), r2.boneCount());
    try std.testing.expectEqual(s1, r2.root_point);
    doc.anim.data.root = 999;
    try std.testing.expectError(error.InvalidRoot, derive(a, &doc));
}

test "branch frames put X along the branch and survive vertical branches" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false };
    defer doc.deinit();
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
