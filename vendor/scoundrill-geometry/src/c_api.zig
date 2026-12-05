const geo = @import("scoundrill_geometry");
const std = @import("std");

/// Invalid pointers/capacities cannot be proven in C: callers guarantee valid
/// aligned storage for each count. Null, overlap and domain errors are checked.
export fn scg_proportional_translate(
    input: ?[*]const geo.Vec3,
    vertex_count: usize,
    selected: ?[*]const u32,
    selected_count: usize,
    dx: f32,
    dy: f32,
    dz: f32,
    radius: f32,
    falloff: u32,
    output: ?[*]geo.Vec3,
) callconv(.c) u32 {
    if (input == null or selected == null or output == null) return 1;
    if (vertex_count > std.math.maxInt(u32) or selected_count > std.math.maxInt(u32)) return 7;
    const mode: geo.Falloff = switch (falloff) {
        0 => .smooth,
        1 => .linear,
        else => return 2,
    };
    geo.proportionalTranslateInto(input.?[0..vertex_count], .{
        .selected = selected.?[0..selected_count],
        .translation = .{ dx, dy, dz },
        .radius = radius,
        .falloff = mode,
    }, output.?[0..vertex_count]) catch |err| return switch (err) {
        error.InvalidRadius => 3,
        error.EmptySelection, error.InvalidSelection => 4,
        error.NonFinitePosition, error.NonFiniteTranslation, error.NumericalOverflow => 5,
        error.AliasedBuffers => 6,
        else => 7,
    };
    return 0;
}

/// Matrix palette is supplied by the consumer's authoritative rig evaluator.
/// Scratch contains vertex_count rows of four doubles; it may be overwritten
/// on failure. Output remains unchanged. No allocator or hidden retained state.
export fn scg_skin_positions(
    input: ?[*]const geo.Vec3,
    vertex_count: usize,
    weights: ?[*]const geo.Influence,
    weight_count: usize,
    matrices: ?[*]const geo.math.Mat4,
    matrix_count: usize,
    output: ?[*]geo.Vec3,
    scratch: ?[*][4]f64,
) callconv(.c) u32 {
    if (input == null or weights == null or matrices == null or output == null or scratch == null) return 1;
    if (vertex_count > std.math.maxInt(u32) or matrix_count > std.math.maxInt(u32) or weight_count > std.math.maxInt(u32)) return 7;
    geo.deform.skinInto(input.?[0..vertex_count], weights.?[0..weight_count], matrices.?[0..matrix_count], output.?[0..vertex_count], scratch.?[0..vertex_count]) catch |err| return switch (err) {
        error.AliasedBuffers => 6,
        error.InvalidWeightIndex, error.InvalidWeight => 4,
        error.NonFinitePosition, error.NonFiniteMatrix, error.NumericalOverflow => 5,
        else => 7,
    };
    return 0;
}

/// Caller-owned UV arrays. The same affine evaluator backs mesh UV editing.
export fn scg_uv_transform(input: ?[*]const geo.Vec2, count: usize, tx: f32, ty: f32, sx: f32, sy: f32, rotation: f64, px: f32, py: f32, output: ?[*]geo.Vec2) callconv(.c) u32 {
    if (input == null or output == null) return 1;
    if (count > std.math.maxInt(u32)) return 7;
    geo.uv_ops.transformCoordinatesInto(input.?[0..count], .{ .translation = .{ tx, ty }, .scale = .{ sx, sy }, .rotation = rotation, .pivot = .{ px, py } }, output.?[0..count]) catch |err| return switch (err) {
        error.AliasedBuffers => 6,
        error.NonFiniteUv, error.InvalidUvTransform, error.NumericalOverflow => 5,
        else => 7,
    };
    return 0;
}

/// Explicit normal/derivative tangent frame, with atomic caller-owned output.
export fn scg_tangent_frame(normal: ?*const geo.Vec3, dpdu: ?*const geo.Vec3, dpdv: ?*const geo.Vec3, output: ?*[4]f32) callconv(.c) u32 {
    if (normal == null or dpdu == null or dpdv == null or output == null) return 1;
    const dest = @intFromPtr(output.?);
    for ([_]usize{ @intFromPtr(normal.?), @intFromPtr(dpdu.?), @intFromPtr(dpdv.?) }) |source| {
        if (if (dest <= source) source - dest < 16 else dest - source < 12) return 6;
    }
    const result = geo.render.tangentFrame(normal.?.*, dpdu.?.*, dpdv.?.*) catch return 5;
    if (!result.valid) return 7;
    output.?.* = result.tangent;
    return 0;
}

/// Analytic brush point seam; adjacency modes remain in the Zig/JSON stroke API.
export fn scg_brush_point(mode: u32, position: ?*const geo.Vec3, center: ?*const geo.Vec3, normal: ?*const geo.Vec3, delta: ?*const geo.Vec3, distance: f32, factor: f32, output: ?*geo.Vec3) callconv(.c) u32 {
    if (position == null or center == null or normal == null or delta == null or output == null) return 1;
    const kind = std.enums.fromInt(geo.brush.Mode, mode) orelse return 7;
    const dest = @intFromPtr(output.?);
    for ([_]usize{ @intFromPtr(position.?), @intFromPtr(center.?), @intFromPtr(normal.?), @intFromPtr(delta.?) }) |source| {
        if (if (dest <= source) source - dest < 12 else dest - source < 12) return 6;
    }
    const result = geo.brush.point(kind, position.?.*, .{ .center = center.?.*, .normal = normal.?.*, .delta = delta.?.*, .distance = distance }, factor) catch |err| return switch (err) {
        error.BrushNeedsTopology => 7,
        else => 5,
    };
    output.?.* = result;
    return 0;
}

export fn scg_integer_tween(start: i32, end: i32, frame: u32, duration: u32, ease: u32, output: ?*i32) callconv(.c) u32 {
    if (output == null) return 1;
    const mode = std.enums.fromInt(geo.animation.Ease, ease) orelse return 7;
    const result = geo.animation.integerTween(start, end, frame, duration, mode) catch return 7;
    output.?.* = result;
    return 0;
}
export fn scg_quaternion_slerp(from: ?*const geo.animation.Quat, to: ?*const geo.animation.Quat, factor: f64, output: ?*geo.animation.Quat) callconv(.c) u32 {
    if (from == null or to == null or output == null) return 1;
    const dest = @intFromPtr(output.?);
    for ([_]usize{ @intFromPtr(from.?), @intFromPtr(to.?) }) |source| if (if (dest <= source) source - dest < 32 else dest - source < 32) return 6;
    const result = geo.animation.slerp(from.?.*, to.?.*, factor) catch return 5;
    output.?.* = result;
    return 0;
}
