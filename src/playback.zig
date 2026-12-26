//! Playback pipeline. Per frame: sample bend tracks, build pose deltas for the
//! derived rig, evaluate the skin palette, and skin the generated mesh. Full
//! regeneration is never on this path; it lives in the tests as the oracle for
//! control-level state. Player caches follow the two revision clocks
//! (section 9): geometry controls rig and weights, animation only poses.
const std = @import("std");
const d = @import("document.zig");
const s = @import("surface.zig");
const anim_mod = @import("anim.zig");
const rig_mod = @import("rig.zig");
const generation = @import("generation.zig");
const geometry = @import("geometry");
const m = geometry.math;

pub const Vec3 = s.V;

/// One active morph layer for a frame: sampled weight plus baked deltas.
pub const Layer = struct { weight: f32, deltas: []const Vec3 };

/// A baked shape's cache entry, keyed by its digest.
pub const BakedShape = struct { digest: u64, deltas: []Vec3 };

pub fn sourcesEqual(x: []const s.Mesh.Source, y: []const s.Mesh.Source) bool {
    if (x.len != y.len) return false;
    for (x, y) |a, b| {
        if (a.first_vertex != b.first_vertex or a.point != b.point) return false;
    }
    return true;
}

/// Bake one shape target: generate its document and store position deltas.
/// The correspondence contract (section 8) is the exact check: the bake
/// fails loudly instead of producing garbage deltas.
pub fn bakeShape(a: std.mem.Allocator, doc: *const d.Document, mesh: *const s.Mesh, shape: usize) ![]Vec3 {
    if (shape >= doc.anim.shape_count) return error.InvalidShape;
    const snap = &doc.anim.shapes[shape].target;
    var target = doc.*;
    target.point_count = snap.point_count;
    target.edge_count = snap.edge_count;
    target.points = snap.points;
    target.edges = snap.edges;
    try target.validate();
    var baked = try generation.generate(a, .{ .document = target });
    defer baked.deinit(a);
    if (baked.positions.len != mesh.positions.len) return error.CorrespondenceLost;
    if (!sourcesEqual(baked.sources, mesh.sources)) return error.CorrespondenceLost;
    const deltas = try a.alloc(Vec3, mesh.positions.len);
    errdefer a.free(deltas);
    for (deltas, baked.positions, mesh.positions) |*out, target_pos, base_pos| {
        out.* = .{ target_pos[0] - base_pos[0], target_pos[1] - base_pos[1], target_pos[2] - base_pos[2] };
    }
    return deltas;
}

/// Bend euler XYZ expressed in the bone's rest frame, composed Rz·Ry·Rx.
pub fn eulerDelta(radians: [3]f64) !m.Mat4 {
    const rx = try m.rotation(.{ 1, 0, 0 }, radians[0]);
    const ry = try m.rotation(.{ 0, 1, 0 }, radians[1]);
    const rz = try m.rotation(.{ 0, 0, 1 }, radians[2]);
    return m.mul(rz, m.mul(ry, rx));
}

fn boneForEdge(rig: *const rig_mod.Rig, edge: [2]u32) ?usize {
    for (rig.bones, 0..) |bone, i| {
        if ((bone.from == edge[0] and bone.to == edge[1]) or (bone.from == edge[1] and bone.to == edge[0])) return i;
    }
    return null;
}

/// Owned posed positions and normals. The source mesh stays borrowed; the
/// drawing code assembles a mesh view from both.
pub const Pose = struct {
    a: std.mem.Allocator,
    positions: []Vec3,
    normals: []Vec3,
    controls: []Vec3 = &.{},
    bone_world: []m.Mat4 = &.{},

    pub fn deinit(self: *Pose) void {
        self.a.free(self.controls);
        self.a.free(self.bone_world);
        self.a.free(self.positions);
        if (self.normals.len != 0) self.a.free(self.normals);
    }
};

/// Write the keyed regions in regular mesh order. Playback supplies already
/// interpolated nets. Export supplies only the suffix covering keyed patches.
pub fn sampleSurfaces(doc: *const d.Document, mesh: *const s.Mesh, time: ?f64, positions: []Vec3, normals: []Vec3) !void {
    for (doc.patches, 0..) |patch, i| {
        if (patch.keys == null) continue;
        const base = mesh.sources[doc.point_count + doc.edge_count + i].first_vertex - (mesh.positions.len - positions.len);
        const origin = doc.points[doc.index(patch.point).?].position;
        var grid = try patch.grid();
        var buf: [4096]Vec3 = undefined;
        if (time) |t| grid.controls = patch.at(t, &buf);
        const n: usize = patch.steps;
        const scale: f64 = 1 / @as(f64, @floatFromInt(n));
        for (0..n + 1) |j| for (0..n + 1) |k| {
            const at = base + j * (n + 1) + k;
            const v = try grid.sample(@as(f64, @floatFromInt(k)) * scale, @as(f64, @floatFromInt(j)) * scale);
            positions[at] = s.add(origin, v.position);
            normals[at] = v.normal;
        };
    }
}

/// Fill a reusable pose: allocation-free per frame whenever the mesh length
/// is unchanged. This is the per-tick path; allocations happen only on mesh
/// resize or first use.
pub fn poseInto(
    a: std.mem.Allocator,
    doc: *const d.Document,
    mesh: *const s.Mesh,
    rig: *const rig_mod.Rig,
    weights: []const geometry.Influence,
    time: f64,
    layers: []const Layer,
    out: *?Pose,
    scratch: *[][4]f64,
    accum: *[][3]f32,
    composed: *[]Vec3,
) !void {
    errdefer if (out.*) |*existing| {
        existing.deinit();
        out.* = null;
    };
    if (out.*) |*existing| {
        if (existing.controls.len != doc.point_count or existing.bone_world.len != rig.boneCount() or existing.positions.len != mesh.positions.len or existing.normals.len != mesh.normals.len) {
            existing.deinit();
            out.* = null;
        }
    }
    if (out.* == null) {
        out.* = .{ .a = a, .positions = &.{}, .normals = &.{} };
        out.*.?.positions = try a.alloc(Vec3, mesh.positions.len);
        out.*.?.normals = try a.alloc(Vec3, mesh.normals.len);
        out.*.?.controls = try a.alloc(Vec3, doc.point_count);
        out.*.?.bone_world = try a.alloc(m.Mat4, rig.boneCount());
    }
    if (scratch.len != mesh.positions.len) {
        if (scratch.len != 0) a.free(scratch.*);
        scratch.* = try a.alloc([4]f64, mesh.positions.len);
    }
    if (accum.len != mesh.normals.len) {
        if (accum.len != 0) a.free(accum.*);
        accum.* = try a.alloc([3]f32, mesh.normals.len);
    }
    // Blend each net once per frame. The rig and the open mesh share it.
    var frame_arena = std.heap.ArenaAllocator.init(a);
    defer frame_arena.deinit();
    const arena = frame_arena.allocator();
    var frame = doc.*;
    const moving = doc.anim.data.surface_end > 0;
    if (moving) {
        frame.patches = try arena.dupe(d.patches_api.Patch, doc.patches);
        for (frame.patches) |*patch| if (patch.keys != null) {
            patch.controls = patch.at(time, try arena.alloc(Vec3, patch.controls.len));
        };
    }
    const count = rig.boneCount();
    const deltas = try a.alloc(m.Mat4, count);
    defer a.free(deltas);
    for (rig.bones, deltas) |bone, *out_delta| out_delta.* = if (bone.edge == null) try rig_mod.sampledDelta(&frame, bone, time, null) else m.identity;
    for (doc.anim.data.tracks[0..doc.anim.data.track_count]) |*track| {
        if (track.key_count == 0) continue;
        switch (track.kind) {
            .bend => {
                const bone = boneForEdge(rig, track.edge) orelse continue;
                const sampled = try track.sampleBend(&doc.anim.data, time);
                deltas[bone] = try eulerDelta(.{ sampled[0], sampled[1], sampled[2] });
            },
            .position => {},
            .weight => {},
        }
    }
    const palette = try geometry.deform.evaluatePalette(a, rig.parents, rig.rest_local, deltas);
    defer palette.deinit(a);
    const pose_val = &out.*.?;
    for (doc.pointSlice(), 0..) |point, i| pose_val.controls[i] = point.position;
    for (rig.bones, palette.posed_world, 0..) |bone, world, i| {
        pose_val.bone_world[i] = world;
        if (bone.group != null) continue;
        pose_val.controls[doc.index(bone.from).?] = try m.point(world, .{ 0, 0, 0 });
        if (bone.edge != null) {
            const extent = s.sub(bone.to_pos, bone.from_pos);
            const length = @sqrt(s.dot(extent, extent));
            pose_val.controls[doc.index(bone.to).?] = try m.point(world, .{ length, 0, 0 });
        }
    }
    const input: []const Vec3 = blk: {
        if (layers.len == 0 and !moving) break :blk mesh.positions;
        if (composed.len != mesh.positions.len) {
            if (composed.len != 0) a.free(composed.*);
            composed.* = try a.alloc(Vec3, mesh.positions.len);
        }
        @memcpy(composed.*, mesh.positions);
        if (moving) {
            @memcpy(pose_val.normals, mesh.normals);
            try sampleSurfaces(&frame, mesh, null, composed.*, pose_val.normals);
        }
        for (layers) |layer| {
            if (layer.weight <= 0) continue;
            if (layer.deltas.len != mesh.positions.len) return error.CorrespondenceLost;
            for (composed.*, layer.deltas) |*point, delta| {
                for (0..3) |axis| point.*[axis] += layer.weight * delta[axis];
            }
        }
        break :blk composed.*;
    };
    try geometry.deform.skinInto(input, weights, palette.skin, pose_val.positions, scratch.*);
    // Normals rotate with the same skins; accumulate and renormalize. The
    // influence list is vertex-ascending, and unweighted vertices keep theirs.
    for (accum.*) |*row| row.* = .{ 0, 0, 0 };
    for (weights) |influence| {
        const skin = palette.skin[influence.group];
        const source = if (moving) pose_val.normals[influence.vertex] else mesh.normals[influence.vertex];
        const target = &accum.*[influence.vertex];
        for (0..3) |axis| {
            target[axis] += influence.weight * @as(f32, @floatCast(
                skin[axis][0] * @as(f64, source[0]) + skin[axis][1] * @as(f64, source[1]) + skin[axis][2] * @as(f64, source[2]),
            ));
        }
    }
    for (pose_val.normals, 0..) |*posed_normal, i| {
        const row = accum.*[i];
        const length = @sqrt(row[0] * row[0] + row[1] * row[1] + row[2] * row[2]);
        posed_normal.* = if (length > 1e-9) .{ row[0] / length, row[1] / length, row[2] / length } else if (moving) posed_normal.* else mesh.normals[i];
    }
}

/// Pose at a continuous frame-domain time. Bend tracks that resolve to no
/// bone (other components) are ignored; unkeyed bones contribute identity.
/// One-shot pose for tests: fresh buffers, freed by the caller.
pub fn pose(
    a: std.mem.Allocator,
    doc: *const d.Document,
    mesh: *const s.Mesh,
    rig: *const rig_mod.Rig,
    weights: []const geometry.Influence,
    time: f64,
) !Pose {
    var out: ?Pose = null;
    var scratch: [][4]f64 = &.{};
    var accum: [][3]f32 = &.{};
    var composed: []Vec3 = &.{};
    errdefer {
        if (out) |*p| p.deinit();
        if (scratch.len != 0) a.free(scratch);
        if (accum.len != 0) a.free(accum);
        if (composed.len != 0) a.free(composed);
    }
    try poseInto(a, doc, mesh, rig, weights, time, layersNone(), &out, &scratch, &accum, &composed);
    if (scratch.len != 0) a.free(scratch);
    if (accum.len != 0) a.free(accum);
    if (composed.len != 0) a.free(composed);
    return out.?;
}

fn layersNone() []const Layer {
    return &.{};
}

/// Transport and cache state. Owned by the UI loop; pure here for tests.
pub const Player = struct {
    a: std.mem.Allocator,
    geometry_revision: u64 = 0,
    animation_revision: u64 = 0,
    rig: ?rig_mod.Rig = null,
    rig_root: ?u32 = null,
    weights: []geometry.Influence = &.{},
    posed: ?Pose = null,
    pose_time: f64 = std.math.nan(f64),
    scratch: [][4]f64 = &.{},
    accum: [][3]f32 = &.{},
    composed: []Vec3 = &.{},
    baked: []?BakedShape = &.{},
    baked_revision: u64 = 0,
    playing: bool = false,
    seconds: f64 = 0,

    pub fn init(a: std.mem.Allocator) Player {
        return .{ .a = a };
    }

    pub fn deinit(self: *Player) void {
        self.dropPosed();
        self.dropRig();
        self.dropBaked();
        if (self.scratch.len != 0) self.a.free(self.scratch);
        self.scratch = &.{};
        if (self.accum.len != 0) self.a.free(self.accum);
        self.accum = &.{};
        if (self.composed.len != 0) self.a.free(self.composed);
        self.composed = &.{};
    }

    fn dropBaked(self: *Player) void {
        for (self.baked) |*entry| {
            if (entry.*) |*shape| self.a.free(shape.deltas);
            entry.* = null;
        }
        if (self.baked.len != 0) self.a.free(self.baked);
        self.baked = &.{};
        self.baked_revision = 0;
    }

    /// Show the rest pose again: buffers are freed so nothing posed draws.
    pub fn clearPose(self: *Player) void {
        self.dropPosed();
    }

    fn dropPosed(self: *Player) void {
        if (self.posed) |*p| p.deinit();
        self.posed = null;
        self.pose_time = std.math.nan(f64);
    }

    fn dropRig(self: *Player) void {
        if (self.rig) |*r| r.deinit();
        self.rig = null;
        if (self.weights.len != 0) self.a.free(self.weights);
        self.weights = &.{};
    }

    /// Control edits change the graph and the mesh, so rig, weights and posed
    /// buffers all fall stale. Keeps the playhead (section 4).
    pub fn invalidateControl(self: *Player) void {
        self.playing = false;
        self.dropPosed();
        self.dropRig();
        self.dropBaked();
        if (self.composed.len != 0) self.a.free(self.composed);
        self.composed = &.{};
    }

    /// Animation edits only invalidate the pose; buffers are reused on the
    /// next fill so editing while paused avoids per-edit allocations.
    pub fn invalidateAnimation(self: *Player) void {
        self.pose_time = std.math.nan(f64);
    }

    fn ensureRig(self: *Player, doc: *const d.Document, mesh: *const s.Mesh, geometry_revision: u64) !void {
        if (self.rig != null and self.geometry_revision == geometry_revision and self.rig_root == doc.anim.data.root and self.rig.?.matches(doc)) {
            const roots = try doc.objectRoots(self.a);
            defer self.a.free(roots);
            var anchors = try rig_mod.motionAnchors(self.a, doc, roots);
            defer anchors.deinit(self.a);
            if (self.rig.?.motion_anchors.eql(anchors)) return;
        }
        self.dropRig();
        self.dropPosed();
        self.rig = try rig_mod.derive(self.a, doc);
        errdefer self.dropRig();
        self.weights = try weightsAuto(self.a, mesh, &self.rig.?, doc);
        self.rig_root = doc.anim.data.root;
        self.geometry_revision = geometry_revision;
        self.animation_revision = 0;
        self.pose_time = std.math.nan(f64);
    }

    fn weightsAuto(a: std.mem.Allocator, mesh: *const s.Mesh, rig: *const rig_mod.Rig, doc: *const d.Document) ![]geometry.Influence {
        return @import("rig_weights.zig").auto(a, mesh, rig, doc);
    }

    /// Recompute (or reuse) the pose for the current clock time. Cache hits
    /// require the same revisions and the same continuous frame time.
    /// Returns null when nothing is keyed: the caller shows the base mesh.
    pub fn poseAt(self: *Player, doc: *const d.Document, mesh: *const s.Mesh, geometry_revision: u64, animation_revision: u64, seconds: f64) !?*const Pose {
        return self.poseFrame(doc, mesh, geometry_revision, animation_revision, try doc.anim.data.clock.trackTime(seconds));
    }

    pub fn poseFrame(self: *Player, doc: *const d.Document, mesh: *const s.Mesh, geometry_revision: u64, animation_revision: u64, time: f64) !?*const Pose {
        if (doc.point_count == 0 or (doc.anim.data.track_count == 0 and !doc.anim.data.scene.active() and doc.anim.data.surface_end == 0)) {
            self.dropPosed();
            return null;
        }
        if (self.rig == null or self.geometry_revision != geometry_revision or self.animation_revision != animation_revision)
            try self.ensureRig(doc, mesh, geometry_revision);
        if (self.posed == null or self.pose_time != time or self.animation_revision != animation_revision or self.geometry_revision != geometry_revision) {
            const layers = try self.layersFor(doc, mesh, time);
            defer self.a.free(layers);
            try poseInto(self.a, doc, mesh, &self.rig.?, self.weights, time, layers, &self.posed, &self.scratch, &self.accum, &self.composed);
            self.pose_time = time;
            self.animation_revision = animation_revision;
        }
        return if (self.posed != null) &self.posed.? else null;
    }

    fn ensureBaked(self: *Player, doc: *const d.Document) !void {
        if (self.baked.len == doc.anim.shape_count and self.baked.len != 0 and self.baked_revision == self.geometry_revision) return;
        if (self.baked.len == 0 and doc.anim.shape_count == 0 and self.baked_revision == self.geometry_revision) return;
        self.dropBaked();
        if (doc.anim.shape_count == 0) return;
        self.baked = try self.a.alloc(?BakedShape, doc.anim.shape_count);
        for (self.baked) |*entry| entry.* = null;
        self.baked_revision = self.geometry_revision;
    }

    fn bakedDeltas(self: *Player, doc: *const d.Document, mesh: *const s.Mesh, shape: usize) ![]const Vec3 {
        try self.ensureBaked(doc);
        const digest = doc.anim.shapes[shape].digest;
        if (shape >= self.baked.len) return error.InvalidShape;
        const slot = &self.baked[shape];
        if (slot.*) |stored| {
            if (stored.digest == digest) return stored.deltas;
            self.a.free(stored.deltas);
            slot.* = null;
        }
        slot.* = .{ .digest = digest, .deltas = try bakeShape(self.a, doc, mesh, shape) };
        return slot.*.?.deltas;
    }

    /// Sample the weight tracks into morph layers. Bakes happen here — at
    /// transport start or commit reposes — never per playback tick.
    fn layersFor(self: *Player, doc: *const d.Document, mesh: *const s.Mesh, time: f64) ![]const Layer {
        var layer_list: std.ArrayList(Layer) = .empty;
        errdefer layer_list.deinit(self.a);
        for (doc.anim.data.tracks[0..doc.anim.data.track_count]) |*track| {
            if (track.kind != .weight or track.key_count == 0) continue;
            const weight = try track.sampleWeight(&doc.anim.data, time);
            if (weight <= 1e-6) continue;
            try layer_list.append(self.a, .{ .weight = weight, .deltas = try self.bakedDeltas(doc, mesh, track.shape) });
        }
        return layer_list.toOwnedSlice(self.a);
    }
};

fn approx(expected: Vec3, actual: Vec3, tolerance: f32) bool {
    for (expected, actual) |e, x| if (@abs(e - x) > tolerance) return false;
    return true;
}

test "rest pose is the generated mesh exactly" {
    const a = std.testing.allocator;
    var doc = d.Document.figure();
    defer doc.deinit();
    doc.segments = 10;
    doc.rings = 6;
    doc.generation.cell_size = 0.12;
    var mesh = try @import("generation.zig").generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    var rig = try rig_mod.derive(a, &doc);
    defer rig.deinit();
    const weights = try @import("rig_weights.zig").auto(a, &mesh, &rig, &doc);
    defer a.free(weights);
    var result = try pose(a, &doc, &mesh, &rig, weights, 12);
    defer result.deinit();
    try std.testing.expectEqual(mesh.positions.len, result.positions.len);
    for (mesh.positions, result.positions) |expected, actual| try std.testing.expectEqual(expected, actual);
    // Weight rounding keeps positions exact but normals within float noise.
    for (mesh.normals, result.normals) |expected, actual| {
        for (expected, actual) |e, x| try std.testing.expectApproxEqAbs(e, x, 1e-5);
    }
}

test "a single bone bends rigidly about its branch's parent-side joint" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .segments = 14, .rings = 8 };
    defer doc.deinit();
    const base = try doc.add(.{ 0, 0, 0 }, 0.2);
    const tip = try doc.add(.{ 1, 0, 0 }, 0.2);
    try doc.connect(base, tip);
    var mesh = try @import("generation.zig").generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    var rig = try rig_mod.derive(a, &doc);
    defer rig.deinit();
    const weights = try @import("rig_weights.zig").auto(a, &mesh, &rig, &doc);
    defer a.free(weights);
    _ = try doc.anim.data.setBendKey(.{ base, tip }, 1, .{ 0, 0, 0 });
    _ = try doc.anim.data.setBendKey(.{ base, tip }, 2, .{ 0, std.math.pi / 2.0, 0 });
    var result = try pose(a, &doc, &mesh, &rig, weights, 2.0);
    defer result.deinit();
    // Every vertex is its rigid transform about the base joint: (x, y, z) → (z, y, −x).
    for (mesh.positions, result.positions, 0..) |source, actual, vi| {
        const expected: Vec3 = .{ source[2], source[1], -source[0] };
        if (!approx(expected, actual, 3e-2)) {
            std.debug.print("RIGID FAIL vi={d} src={any} expect={any} got={any}\n", .{ vi, source, expected, actual });
        }
    }
    for (mesh.positions, result.positions) |source, actual| {
        const expected: Vec3 = .{ source[2], source[1], -source[0] };
        try std.testing.expect(approx(expected, actual, 3e-2));
    }
    // Normals rotate the same way (within weight-rounding tolerance).
    for (mesh.normals, result.normals) |source, actual| {
        const expected: Vec3 = .{ source[2], source[1], -source[0] };
        try std.testing.expect(approx(expected, actual, 3e-2));
    }
}

test "a chain bend moves grandchildren with the parent about the same pivot" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .segments = 12, .rings = 6 };
    defer doc.deinit();
    const a1 = try doc.add(.{ 0, 0, 0 }, 0.15);
    const b1 = try doc.add(.{ 1, 0, 0 }, 0.15);
    const c1 = try doc.add(.{ 2, 0, 0 }, 0.15);
    try doc.connect(a1, b1);
    try doc.connect(b1, c1);
    var mesh = try @import("generation.zig").generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    var rig = try rig_mod.derive(a, &doc);
    defer rig.deinit();
    try std.testing.expectEqual(@as(usize, 2), rig.boneCount());
    const weights = try @import("rig_weights.zig").auto(a, &mesh, &rig, &doc);
    defer a.free(weights);
    _ = try doc.anim.data.setBendKey(.{ a1, b1 }, 1, .{ 0, standardBend(), 0 });
    var result = try pose(a, &doc, &mesh, &rig, weights, 1.0);
    defer result.deinit();
    for (mesh.positions, result.positions) |source, actual| {
        const expected: Vec3 = .{ source[2], source[1], -source[0] };
        try std.testing.expect(approx(expected, actual, 3e-2));
    }
}

fn standardBend() f32 {
    return std.math.pi / 2.0;
}

test "the player caches by revisions and drops control state on edit" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .segments = 12, .rings = 6 };
    defer doc.deinit();
    const base = try doc.add(.{ 0, 0, 0 }, 0.2);
    const tip = try doc.add(.{ 1, 0, 0 }, 0.2);
    try doc.connect(base, tip);
    var mesh = try @import("generation.zig").generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    var player = Player.init(a);
    defer player.deinit();
    _ = try doc.anim.data.setBendKey(.{ base, tip }, 1, .{ 0, 0, 0 });
    _ = try doc.anim.data.setBendKey(.{ base, tip }, 2, .{ 0, standardBend(), 0 });
    const first = try player.poseAt(&doc, &mesh, 7, 3, 1.0);
    try std.testing.expect(player.rig != null);
    const cached = try player.poseAt(&doc, &mesh, 7, 3, 1.0);
    try std.testing.expect(cached == first);
    _ = try player.poseAt(&doc, &mesh, 7, 3, 2.0);
    try std.testing.expect(player.pose_time == 2.0);
    player.invalidateControl();
    try std.testing.expect(player.rig == null);
    try std.testing.expect(player.posed == null);
    _ = try player.poseAt(&doc, &mesh, 8, 3, 2.0);
    try std.testing.expectEqual(@as(u64, 8), player.geometry_revision);
}

test "shape baking and composition match the generated target" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .segments = 12, .rings = 6 };
    defer doc.deinit();
    const base = try doc.add(.{ 0, 0, 0 }, 0.2);
    const tip = try doc.add(.{ 1, 0, 0 }, 0.2);
    try doc.connect(base, tip);
    var mesh = try @import("generation.zig").generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    _ = try doc.captureShape("stretch");
    doc.anim.shapes[0].target.points[1].position = .{ 2, 0, 0 };
    doc.anim.shapes[0].digest = core_shapeDigest(&doc.anim.shapes[0].target);
    try doc.validate();
    try doc.anim.data.setWeightKey(0, 1, 1);
    var target_doc = doc;
    const snap = &doc.anim.shapes[0].target;
    target_doc.point_count = snap.point_count;
    target_doc.edge_count = snap.edge_count;
    target_doc.points = snap.points;
    target_doc.edges = snap.edges;
    var target_mesh = try generation.generate(a, .{ .document = target_doc });
    defer target_mesh.deinit(a);

    var player = Player.init(a);
    defer player.deinit();
    const posed = try player.poseAt(&doc, &mesh, 1, 1, 0) orelse return error.NoPose;
    for (target_mesh.positions, posed.positions) |expect, got| {
        for (expect, got) |e, x| try std.testing.expectApproxEqAbs(e, x, 1e-3);
    }
}

fn core_shapeDigest(target_path: *const @import("document.zig").ShapeTarget) u64 {
    return @import("document.zig").shapeDigest(target_path);
}

test "baking rejects a mismatched surface" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .segments = 12, .rings = 6 };
    defer doc.deinit();
    const base = try doc.add(.{ 0, 0, 0 }, 0.2);
    const tip = try doc.add(.{ 1, 0, 0 }, 0.2);
    try doc.connect(base, tip);
    var mesh = try @import("generation.zig").generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    _ = try doc.captureShape("anything");
    const figure = d.Document.figure();
    defer figure.deinit();
    var other_mesh = try generation.generate(a, .{ .document = figure });
    defer other_mesh.deinit(a);
    try std.testing.expectError(error.CorrespondenceLost, bakeShape(a, &doc, &other_mesh, 0));
}

test "same-frame key edits invalidate only pose, root edits rederive rig" {
    const a = std.testing.allocator;
    var doc: d.Document = .{ .symmetry = false, .segments = 12, .rings = 6 };
    defer doc.deinit();
    const base = try doc.add(.{ 0, 0, 0 }, 0.2);
    const tip = try doc.add(.{ 1, 0, 0 }, 0.2);
    try doc.connect(base, tip);
    var mesh = try generation.generate(a, .{ .document = doc });
    defer mesh.deinit(a);
    var player = Player.init(a);
    defer player.deinit();
    _ = try doc.anim.data.setBendKey(.{ base, tip }, 1, .{ 0, 0, 0 });
    const first = (try player.poseAt(&doc, &mesh, 7, 1, 0)).?;
    const original = try a.dupe(Vec3, first.positions);
    defer a.free(original);
    const weights = player.weights.ptr;
    _ = try doc.anim.data.setBendKey(.{ base, tip }, 1, .{ 0, 0, 1 });
    const second = (try player.poseAt(&doc, &mesh, 7, 2, 0)).?;
    try std.testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(original), std.mem.sliceAsBytes(second.positions)));
    try std.testing.expect(weights == player.weights.ptr);
    doc.anim.data.root = tip;
    _ = try player.poseAt(&doc, &mesh, 7, 3, 0);
    try std.testing.expectEqual(tip, player.rig.?.root_point);
}
