//! Explicit identity/pose-context corrective capture in pre-skin coordinates.
//! Context keys are caller metadata, never inferred activation or rig fitting.
const std = @import("std");
const g = @import("root.zig");
const A = std.mem.Allocator;
pub const Context = struct { identity: []const u8, pose: []const u8 };
pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    context: Context,
    deltas: []const g.Vec3,
    rest_corrected: []const g.Vec3,
    reconstructed: []const g.Vec3,
    max_abs_error: f64,
    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
fn validateKey(key: []const u8) !void {
    if (key.len == 0 or key.len > 128 or !std.unicode.utf8ValidateSlice(key)) return error.InvalidCorrectiveContext;
    for (key) |byte| if (byte < 32 or byte == 127) return error.InvalidCorrectiveContext;
}
/// rest is the already composed identity/expression at capture time. Supply the
/// exact same weights/palette used for the edited posed mesh. Driver activation
/// and selecting the correct context/revision remain the consumer's authority.
pub fn capture(backing: A, context: Context, rest: []const g.Vec3, sculpted: []const g.Vec3, weights: []const g.Influence, matrices: []const g.math.Mat4, max_condition: f64, max_error: f64) !Result {
    try validateKey(context.identity);
    try validateKey(context.pose);
    if (rest.len != sculpted.len) return error.InvalidShapeSize;
    if (!std.math.isFinite(max_error) or max_error < 0) return error.InvalidCorrectiveTolerance;
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    const unposed = try g.deform.unskinPositions(a, sculpted, weights, matrices, max_condition);
    const baseline = try g.deform.linearBlendSkinning(a, rest, weights, matrices);
    for (baseline, sculpted, rest, unposed) |p, q, r, *out| {
        if (std.mem.eql(u8, std.mem.asBytes(&p), std.mem.asBytes(&q))) out.* = r;
    }
    const deltas = try g.morph.bakeDeltas(a, rest, unposed);
    // Recompose stored f32 deltas before validating. Returning inverse positions
    // alone would hide cancellation introduced by the actual stored corrective.
    const corrected = try g.morph.compose(a, rest, &.{.{ .deltas = deltas, .weight = 1 }});
    const reconstructed = try g.deform.linearBlendSkinning(a, corrected, weights, matrices);
    var error_max: f64 = 0;
    for (sculpted, reconstructed) |p, q| for (p, q) |x, y| {
        error_max = @max(error_max, @abs(@as(f64, x) - y));
    };
    if (error_max > max_error) return error.CorrectiveReconstructionError;
    return .{ .arena = arena, .context = .{ .identity = try a.dupe(u8, context.identity), .pose = try a.dupe(u8, context.pose) }, .deltas = deltas, .rest_corrected = corrected, .reconstructed = reconstructed, .max_abs_error = error_max };
}
fn exercise(a: A) !void {
    const palette = [_]g.math.Mat4{ try g.math.translation(.{ 1, 2, 3 }), try g.math.scaling(.{ 2, 3, 1 }) };
    const weights = [_]g.Influence{ .{ .vertex = 0, .group = 0, .weight = 0.25 }, .{ .vertex = 0, .group = 1, .weight = 0.75 } };
    var result = try capture(a, .{ .identity = "identity-A", .pose = "bend" }, &.{ .{ 1, 1, 1 }, .{ 4, 5, 6 } }, &.{ .{ 3, 4, 2 }, .{ 4, 5, 7 } }, &weights, &palette, 1e8, 1e-5);
    defer result.deinit();
    try std.testing.expect(result.max_abs_error < 1e-5);
    try std.testing.expectEqual(g.Vec3{ 0, 0, 1 }, result.deltas[1]);
}
test "context corrective reconstructs normalized blended skin and unweighted points" {
    try exercise(std.testing.allocator);
}
test "corrective capture allocation failures release context and arrays" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exercise, .{});
}
test "singular and ill-conditioned blended palettes are explicit failures" {
    const a = std.testing.allocator;
    const weights = [_]g.Influence{ .{ .vertex = 0, .group = 0, .weight = 0.5 }, .{ .vertex = 0, .group = 1, .weight = 0.5 } };
    try std.testing.expectError(error.SingularMatrix, g.deform.unskinPositions(a, &.{.{ 1, 2, 3 }}, &weights, &.{ g.math.identity, try g.math.scaling(.{ -1, -1, 1 }) }, 1e8));
    try std.testing.expectError(error.IllConditionedSkin, g.deform.unskinPositions(a, &.{.{ 1, 2, 3 }}, weights[0..1], &.{try g.math.scaling(.{ 1e-10, 1, 1 })}, 1e8));
}

pub fn validateContext(context: Context) !void {
    try validateKey(context.identity);
    try validateKey(context.pose);
}
pub fn validateRevision(revision: u64) !void {
    if (revision > 9007199254740991) return error.InvalidCorrectiveRevision;
}

pub const Layer = struct { context: Context, revision: u64, deltas: []const g.Vec3, weight: f64 };
/// Context selection is explicit. Matching contexts with another topology/rig
/// revision fail rather than silently applying stale authoring data.
pub fn composeContext(a: A, base: []const g.Vec3, context: Context, revision: u64, layers: []const Layer) ![]g.Vec3 {
    try validateContext(context);
    try validateRevision(revision);
    try validateKey(context.identity);
    try validateKey(context.pose);
    const selected = try a.alloc(g.morph.Layer, layers.len);
    defer a.free(selected);
    for (layers, selected) |layer, *out| {
        try validateKey(layer.context.identity);
        try validateKey(layer.context.pose);
        if (!std.math.isFinite(layer.weight)) return error.InvalidShapeWeight;
        const match = std.mem.eql(u8, context.identity, layer.context.identity) and std.mem.eql(u8, context.pose, layer.context.pose);
        try validateRevision(layer.revision);
        if (match and layer.revision != revision) return error.StaleCorrectiveContext;
        out.* = .{ .deltas = layer.deltas, .weight = if (match) layer.weight else 0 };
    }
    return g.morph.compose(a, base, selected);
}
test "context activation selects exact identity pose revision" {
    const a = std.testing.allocator;
    const context = Context{ .identity = "A", .pose = "bend" };
    const layers = [_]Layer{ .{ .context = context, .revision = 2, .deltas = &.{.{ 1, 0, 0 }}, .weight = 0.5 }, .{ .context = .{ .identity = "B", .pose = "bend" }, .revision = 1, .deltas = &.{.{ 9, 0, 0 }}, .weight = 1 } };
    const out = try composeContext(a, &.{.{ 0, 0, 0 }}, context, 2, &layers);
    defer a.free(out);
    try std.testing.expectEqual(g.Vec3{ 0.5, 0, 0 }, out[0]);
    try std.testing.expectError(error.StaleCorrectiveContext, composeContext(a, &.{.{ 0, 0, 0 }}, context, 3, &layers));
}
