//! Reusable transform hierarchy and position-only linear blend skinning.
//! External applications own rig fitting, bone names and coordinate conversion.
const std = @import("std");
const g = @import("root.zig");
const m = @import("math.zig");
const Allocator = std.mem.Allocator;

pub fn worldTransforms(a: Allocator, parents: []const ?u32, local: []const m.Mat4) ![]m.Mat4 {
    if (parents.len != local.len or local.len > 4096) return error.InvalidSkeletonSize;
    for (parents) |parent| if (parent) |id| {
        if (id >= parents.len) return error.InvalidParent;
    };
    for (local) |matrix| try m.validateAffine(matrix);
    const world = try a.alloc(m.Mat4, local.len);
    errdefer a.free(world);
    const state = try a.alloc(u8, local.len);
    defer a.free(state);
    @memset(state, 0);
    var path: std.ArrayList(u32) = .empty;
    defer path.deinit(a);
    for (0..local.len) |i| {
        path.clearRetainingCapacity();
        var cursor: ?u32 = @intCast(i);
        while (cursor) |id| {
            if (state[id] == 2) break;
            if (state[id] == 1) return error.CyclicSkeleton;
            state[id] = 1;
            try path.append(a, id);
            cursor = parents[id];
        }
        while (path.pop()) |id| {
            world[id] = if (parents[id]) |p| m.mul(world[p], local[id]) else local[id];
            try m.validateAffine(world[id]);
            state[id] = 2;
        }
    }
    return world;
}

pub const Palette = struct {
    rest_world: []m.Mat4,
    posed_world: []m.Mat4,
    inverse_bind: []m.Mat4,
    skin: []m.Mat4,
    pub fn deinit(self: Palette, a: Allocator) void {
        a.free(self.rest_world);
        a.free(self.posed_world);
        a.free(self.inverse_bind);
        a.free(self.skin);
    }
};

/// Delta convention: local posed = rest_local * pose_delta. Skin matrices are
/// posed_world * inverse(rest_world). No previous pose/playback state is used.
pub fn evaluatePalette(a: Allocator, parents: []const ?u32, rest_local: []const m.Mat4, pose_delta: []const m.Mat4) !Palette {
    return evaluatePaletteWithBind(a, parents, rest_local, pose_delta, null);
}

pub fn evaluatePaletteWithBind(a: Allocator, parents: []const ?u32, rest_local: []const m.Mat4, pose_delta: []const m.Mat4, binds: ?[]const m.Mat4) !Palette {
    if (binds) |input| if (input.len != rest_local.len) return error.InvalidSkeletonSize;
    if (rest_local.len != pose_delta.len) return error.InvalidSkeletonSize;
    const rest = try worldTransforms(a, parents, rest_local);
    errdefer a.free(rest);
    const posed_local = try a.alloc(m.Mat4, rest_local.len);
    defer a.free(posed_local);
    for (posed_local, rest_local, pose_delta) |*out, base, delta| {
        try m.validateAffine(delta);
        out.* = m.mul(base, delta);
    }
    const posed = try worldTransforms(a, parents, posed_local);
    errdefer a.free(posed);
    const inverse_bind = try a.alloc(m.Mat4, rest_local.len);
    errdefer a.free(inverse_bind);
    const skin = try a.alloc(m.Mat4, rest_local.len);
    errdefer a.free(skin);
    for (rest, posed, inverse_bind, skin, 0..) |base, pose, *inv, *out, i| {
        inv.* = if (binds) |input| input[i] else try m.inverse(base);
        try m.validateAffine(inv.*);
        if (binds != null) _ = try m.inverse(inv.*);
        out.* = m.mul(pose, inv.*);
        try m.validateAffine(out.*);
    }
    return .{ .rest_world = rest, .posed_world = posed, .inverse_bind = inverse_bind, .skin = skin };
}

fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const aa = @intFromPtr(a.ptr);
    const bb = @intFromPtr(b.ptr);
    return if (aa <= bb) bb - aa < a.len else aa - bb < b.len;
}

/// Caller-owned output and scratch (four f64 values per vertex). No allocation.
/// Output is unchanged on every error; scratch may be overwritten. Mutable
/// buffers must not overlap one another or any input. Weights are accumulated
/// and normalized per vertex; unweighted vertices retain their original values.
pub fn skinInto(positions: []const g.Vec3, weights: []const g.Influence, matrices: []const m.Mat4, output: []g.Vec3, scratch: [][4]f64) !void {
    if (output.len != positions.len or scratch.len != positions.len) return error.InvalidOutputCount;
    const out_bytes = std.mem.sliceAsBytes(output);
    const scratch_bytes = std.mem.sliceAsBytes(scratch);
    if (overlap(out_bytes, scratch_bytes)) return error.AliasedBuffers;
    inline for (.{ std.mem.sliceAsBytes(positions), std.mem.sliceAsBytes(weights), std.mem.sliceAsBytes(matrices) }) |bytes| {
        if (overlap(bytes, out_bytes) or overlap(bytes, scratch_bytes)) return error.AliasedBuffers;
    }
    for (positions) |p| for (p) |x| if (!std.math.isFinite(x)) return error.NonFinitePosition;
    for (matrices) |matrix| try m.validateAffine(matrix);
    for (weights) |w| {
        if (w.vertex >= positions.len or w.group >= matrices.len) return error.InvalidWeightIndex;
        // This palette seam consumes nonnegative unnormalized contributions.
        // Authored Mesh/painting tables separately enforce [0,1]. In particular
        // an external evaluator may emit 1+one-f32-ulp after normalization.
        if (!std.math.isFinite(w.weight) or w.weight < 0) return error.InvalidWeight;
    }
    @memset(scratch, .{ 0, 0, 0, 0 });
    for (weights) |w| {
        if (w.weight == 0) continue;
        const matrix = matrices[w.group];
        const p = positions[w.vertex];
        for (0..3) |axis| {
            var x = matrix[axis][3];
            for (0..3) |j| x += matrix[axis][j] * p[j];
            scratch[w.vertex][axis] += x * w.weight;
        }
        scratch[w.vertex][3] += w.weight;
    }
    // Validate all final values before exposing any output writes.
    for (scratch) |value| if (value[3] > 0) {
        for (0..3) |j| _ = try m.checkedFloat(value[j] / value[3]);
    };
    for (positions, output, scratch) |p, *out, value| {
        out.* = p;
        if (value[3] > 0) for (0..3) |j| {
            out[j] = try m.checkedFloat(value[j] / value[3]);
        };
    }
}

pub fn linearBlendSkinning(a: Allocator, positions: []const g.Vec3, weights: []const g.Influence, matrices: []const m.Mat4) ![]g.Vec3 {
    const result = try a.alloc(g.Vec3, positions.len);
    errdefer a.free(result);
    const scratch = try a.alloc([4]f64, positions.len);
    defer a.free(scratch);
    try skinInto(positions, weights, matrices, result, scratch);
    return result;
}

test "hierarchy order, bind pose, nonuniform skinning and unweighted vertices" {
    const a = std.testing.allocator;
    const rest = [_]m.Mat4{ try m.translation(.{ 0, 1, 0 }), m.identity };
    const delta = [_]m.Mat4{ try m.scaling(.{ 2, 3, 4 }), try m.translation(.{ 1, 0, 0 }) };
    const palette = try evaluatePalette(a, &.{ 1, null }, &rest, &delta);
    defer palette.deinit(a);
    const positions = [_]g.Vec3{ .{ 1, 1, 1 }, .{ 0, 0, 0 }, .{ 4, 5, 6 } };
    const weights = [_]g.Influence{ .{ .vertex = 0, .group = 0, .weight = 0.2 }, .{ .vertex = 0, .group = 1, .weight = 0.2 }, .{ .vertex = 1, .group = 1, .weight = 1 } };
    const out = try linearBlendSkinning(a, &positions, &weights, palette.skin);
    defer a.free(out);
    try std.testing.expectEqual(g.Vec3{ 2.5, 1, 2.5 }, out[0]);
    try std.testing.expectEqual(g.Vec3{ 1, 0, 0 }, out[1]);
    try std.testing.expectEqual(positions[2], out[2]);
    const bind = try evaluatePalette(a, &.{ 1, null }, &rest, &.{ m.identity, m.identity });
    defer bind.deinit(a);
    const unchanged = try linearBlendSkinning(a, &positions, &weights, bind.skin);
    defer a.free(unchanged);
    try std.testing.expectEqualSlices(g.Vec3, &positions, unchanged);
    try std.testing.expectError(error.CyclicSkeleton, worldTransforms(a, &.{ 1, 0 }, &rest));
    try std.testing.expectError(error.InvalidParent, worldTransforms(a, &.{ 99, null }, &rest));
}
test "skinning errors leave caller output unchanged" {
    var output = [_]g.Vec3{.{ 9, 8, 7 }};
    var scratch: [1][4]f64 = undefined;
    const bad = [_]g.Influence{.{ .vertex = 1, .group = 0, .weight = 1 }};
    try std.testing.expectError(error.InvalidWeightIndex, skinInto(&.{.{ 0, 0, 0 }}, &bad, &.{m.identity}, &output, &scratch));
    try std.testing.expectEqual(g.Vec3{ 9, 8, 7 }, output[0]);
    try std.testing.expectError(error.AliasedBuffers, skinInto(&output, &.{}, &.{m.identity}, &output, &scratch));
}
fn allocationExercise(a: Allocator) !void {
    const palette = try evaluatePalette(a, &.{ null, 0 }, &.{ m.identity, try m.translation(.{ 0, 1, 0 }) }, &.{ m.identity, try m.scaling(.{ 1, 2, 1 }) });
    defer palette.deinit(a);
    const out = try linearBlendSkinning(a, &.{.{ 1, 2, 3 }}, &.{.{ .vertex = 0, .group = 1, .weight = 1 }}, palette.skin);
    defer a.free(out);
}
test "hierarchy and skinning allocation failures release buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

/// Invert each vertex's normalized blended affine palette, not each bone
/// separately. Singular/ill-conditioned blends fail; this is fixed-weight LBS
/// inversion only, with no rig fitting or inverse deformation optimization.
pub fn unskinPositions(a: Allocator, positions: []const g.Vec3, weights: []const g.Influence, matrices: []const m.Mat4, max_condition: f64) ![]g.Vec3 {
    if (!std.math.isFinite(max_condition) or max_condition < 1) return error.InvalidConditionLimit;
    for (positions) |p| for (p) |x| if (!std.math.isFinite(x)) return error.NonFinitePosition;
    for (matrices) |matrix| try m.validateAffine(matrix);
    const blends = try a.alloc(m.Mat4, positions.len);
    defer a.free(blends);
    @memset(blends, @splat(@splat(0)));
    const totals = try a.alloc(f64, positions.len);
    defer a.free(totals);
    @memset(totals, 0);
    for (weights) |w| {
        if (w.vertex >= positions.len or w.group >= matrices.len) return error.InvalidWeightIndex;
        if (!std.math.isFinite(w.weight) or w.weight < 0) return error.InvalidWeight;
        totals[w.vertex] += w.weight;
        for (0..3) |row| for (0..4) |column| {
            blends[w.vertex][row][column] += matrices[w.group][row][column] * w.weight;
        };
    }
    const result = try a.alloc(g.Vec3, positions.len);
    errdefer a.free(result);
    for (blends, totals, positions, result) |*blend, total, p, *out| {
        if (total == 0) {
            out.* = p;
            continue;
        }
        for (0..3) |row| for (0..4) |column| {
            blend[row][column] /= total;
        };
        blend[3] = m.identity[3];
        const inverse = try m.inverse(blend.*);
        var norm: f64 = 0;
        var inverse_norm: f64 = 0;
        for (0..3) |row| {
            var sum: f64 = 0;
            var inverse_sum: f64 = 0;
            for (0..3) |column| {
                sum += @abs(blend[row][column]);
                inverse_sum += @abs(inverse[row][column]);
            }
            norm = @max(norm, sum);
            inverse_norm = @max(inverse_norm, inverse_sum);
        }
        if (!std.math.isFinite(norm * inverse_norm) or norm * inverse_norm > max_condition) return error.IllConditionedSkin;
        out.* = try m.point(inverse, p);
    }
    return result;
}

/// Recover local rest-relative deltas from explicit exported world matrices.
/// Parents may appear in any order. Singular posed parents cannot be inverted.
pub fn localDeltas(a: Allocator, parents: []const ?u32, rest_world: []const m.Mat4, posed_world: []const m.Mat4) ![]m.Mat4 {
    if (parents.len != rest_world.len or parents.len != posed_world.len or parents.len > 4096) return error.InvalidSkeletonSize;
    const identities = try a.alloc(m.Mat4, parents.len);
    defer a.free(identities);
    @memset(identities, m.identity);
    const validated = try worldTransforms(a, parents, identities);
    defer a.free(validated);
    for (rest_world) |matrix| try m.validateAffine(matrix);
    for (posed_world) |matrix| try m.validateAffine(matrix);
    const out = try a.alloc(m.Mat4, parents.len);
    errdefer a.free(out);
    for (parents, rest_world, posed_world, out) |parent, rest, posed, *delta| {
        const rest_local = if (parent) |id| m.mul(try m.inverse(rest_world[id]), rest) else rest;
        const posed_local = if (parent) |id| m.mul(try m.inverse(posed_world[id]), posed) else posed;
        delta.* = m.mul(try m.inverse(rest_local), posed_local);
        try m.validateAffine(delta.*);
    }
    return out;
}

fn bindExercise(a: Allocator) !void {
    const palette = try evaluatePaletteWithBind(a, &.{null}, &.{try m.translation(.{ 1, 0, 0 })}, &.{m.identity}, &.{m.identity});
    defer palette.deinit(a);
    try std.testing.expectEqual(@as(f64, 1), palette.skin[0][0][3]);
}
test "explicit inverse binds differ from derived binds and release on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, bindExercise, .{});
}
