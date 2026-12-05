//! Stateless finite animation math. No document clocks, scene or rig authority.
const std = @import("std");
pub const Mode = enum { step, linear, cubic };
pub const Key = struct { time: f64, value: f64, in_tangent: f64 = 0, out_tangent: f64 = 0 };
pub const BezierKey = struct { time: f64, value: f64, left: [2]f64, right: [2]f64 };
pub const Quat = [4]f64;
pub const Trs = struct { translation: [3]f64 = .{ 0, 0, 0 }, rotation: Quat = .{ 0, 0, 0, 1 }, scale: [3]f64 = .{ 1, 1, 1 } };
pub const TrsKey = struct { time: f64, value: Trs };
pub const Ease = enum(u32) { linear, ease_in, ease_out };
fn finite(x: f64) !void {
    if (!std.math.isFinite(x)) return error.NonFiniteAnimation;
}
fn checked(x: f64) !f64 {
    try finite(x);
    return x;
}
pub fn scalar(keys: []const Key, time: f64, mode: Mode) !f64 {
    try finite(time);
    if (keys.len == 0) return error.EmptyAnimation;
    for (keys, 0..) |key, i| {
        try finite(key.time);
        try finite(key.value);
        try finite(key.in_tangent);
        try finite(key.out_tangent);
        if (i != 0 and key.time <= keys[i - 1].time) return error.InvalidAnimationTimes;
    }
    if (time <= keys[0].time) return keys[0].value;
    for (keys[1..], 0..) |hi, i| if (time <= hi.time) {
        if (time == hi.time) return hi.value;
        const lo = keys[i];
        const dt = hi.time - lo.time;
        const t = (time - lo.time) / dt;
        return checked(switch (mode) {
            .step => lo.value,
            .linear => lo.value * (1 - t) + hi.value * t,
            .cubic => (2 * t * t * t - 3 * t * t + 1) * lo.value + (t * t * t - 2 * t * t + t) * dt * lo.out_tangent + (-2 * t * t * t + 3 * t * t) * hi.value + (t * t * t - t * t) * dt * hi.in_tangent,
        });
    };
    return keys[keys.len - 1].value;
}
fn cubic(a: f64, b: f64, c: f64, d: f64, t: f64) f64 {
    const u = 1 - t;
    return u * u * u * a + 3 * u * u * t * b + 3 * u * t * t * c + t * t * t * d;
}
pub fn bezier(keys: []const BezierKey, time: f64) !f64 {
    try finite(time);
    if (keys.len == 0) return error.EmptyAnimation;
    for (keys, 0..) |key, i| {
        try finite(key.time);
        try finite(key.value);
        for (key.left ++ key.right) |x| try finite(x);
        if (i != 0) {
            const lo = keys[i - 1];
            if (key.time <= lo.time or lo.right[0] < lo.time or lo.right[0] > key.left[0] or key.left[0] > key.time) return error.InvalidBezierHandles;
        }
    }
    if (time <= keys[0].time) return keys[0].value;
    for (keys[1..], 0..) |hi, i| if (time <= hi.time) {
        if (time == hi.time) return hi.value;
        const lo = keys[i];
        var low: f64 = 0;
        var high: f64 = 1;
        for (0..64) |_| {
            const middle = (low + high) * 0.5;
            if (cubic(lo.time, lo.right[0], hi.left[0], hi.time, middle) < time) low = middle else high = middle;
        }
        return checked(cubic(lo.value, lo.right[1], hi.left[1], hi.value, (low + high) * 0.5));
    };
    return keys[keys.len - 1].value;
}
pub fn quaternion(value: Quat) !Quat {
    var maximum: f64 = 0;
    for (value) |x| {
        try finite(x);
        maximum = @max(maximum, @abs(x));
    }
    if (maximum == 0) return error.InvalidQuaternion;
    var scaled: Quat = undefined;
    var length: f64 = 0;
    for (value, &scaled) |x, *out| {
        out.* = x / maximum;
        length += out.* * out.*;
    }
    for (&scaled) |*x| x.* /= @sqrt(length);
    return scaled;
}
pub fn slerp(from: Quat, to: Quat, factor: f64) !Quat {
    try finite(factor);
    if (factor < 0 or factor > 1) return error.InvalidAnimationFactor;
    const a = try quaternion(from);
    var b = try quaternion(to);
    var dot: f64 = 0;
    for (a, b) |x, y| dot += x * y;
    if (dot < 0) {
        for (&b) |*x| x.* = -x.*;
        dot = -dot;
    }
    dot = std.math.clamp(dot, 0, 1);
    var result: Quat = undefined;
    if (dot > 0.9995) {
        for (a, b, &result) |x, y, *out| out.* = x * (1 - factor) + y * factor;
    } else {
        const angle = std.math.acos(dot);
        const denominator = @sin(angle);
        for (a, b, &result) |x, y, *out| out.* = (x * @sin((1 - factor) * angle) + y * @sin(factor * angle)) / denominator;
    }
    return quaternion(result);
}
pub fn trs(keys: []const TrsKey, time: f64, mode: Mode) !Trs {
    try finite(time);
    if (keys.len == 0) return error.EmptyAnimation;
    if (mode == .cubic) return error.UnsupportedTrsInterpolation;
    for (keys, 0..) |key, i| {
        try finite(key.time);
        for (key.value.translation ++ key.value.scale) |x| try finite(x);
        _ = try quaternion(key.value.rotation);
        if (i != 0 and key.time <= keys[i - 1].time) return error.InvalidAnimationTimes;
    }
    var index: usize = 0;
    while (index + 1 < keys.len and time >= keys[index + 1].time) : (index += 1) {}
    var result = keys[index].value;
    result.rotation = try quaternion(result.rotation);
    if (time <= keys[0].time or index + 1 == keys.len or mode == .step) return result;
    const hi = keys[index + 1];
    const t = (time - keys[index].time) / (hi.time - keys[index].time);
    for (0..3) |axis| {
        result.translation[axis] = try checked(result.translation[axis] * (1 - t) + hi.value.translation[axis] * t);
        result.scale[axis] = try checked(result.scale[axis] * (1 - t) + hi.value.scale[axis] * t);
    }
    result.rotation = try slerp(result.rotation, hi.value.rotation, t);
    return result;
}
/// Firewalker's published bounded rational tween law. No GPL implementation
/// code is imported; this seam accepts one scalar after caller channel selection.
pub fn integerTween(start: i32, end: i32, frame: u32, duration: u32, ease: Ease) !i32 {
    if (duration == 0 or duration > 240 or frame > duration) return error.InvalidTweenFrame;
    const p: i64 = @intCast(frame);
    const d: i64 = @intCast(duration);
    const denominator = if (ease == .linear) d else d * d;
    const numerator = switch (ease) {
        .linear => p,
        .ease_in => p * p,
        .ease_out => d * d - (d - p) * (d - p),
    };
    const value = @as(i64, start) * denominator + (@as(i64, end) - start) * numerator;
    const magnitude: u64 = @intCast(if (value < 0) -value else value);
    const rounded: i64 = @intCast((2 * magnitude + @as(u64, @intCast(denominator))) / @as(u64, @intCast(2 * denominator)));
    return @intCast(if (value < 0) -rounded else rounded);
}
test "stateless tracks endpoints cubic derivatives and quaternion antipodes" {
    const keys = [_]Key{ .{ .time = 0, .value = 0, .out_tangent = 0 }, .{ .time = 2, .value = 2, .in_tangent = 0 } };
    try std.testing.expectEqual(@as(f64, 1), try scalar(&keys, 1, .cubic));
    try std.testing.expectEqual(@as(f64, 2), try scalar(&keys, 2, .step));
    const q = try slerp(.{ 0, 0, 0, 1 }, .{ 0, 0, 0, -1 }, 0.5);
    try std.testing.expectEqual(@as(f64, 1), q[3]);
    try std.testing.expectEqual(@as(i32, -1), try integerTween(0, -1, 1, 2, .linear));
    try std.testing.expectEqual(@as(i32, 75), try integerTween(0, 100, 1, 2, .ease_out));
}

pub fn matrix(value: Trs) !@import("math.zig").Mat4 {
    const q = try quaternion(value.rotation);
    for (value.translation ++ value.scale) |x| try finite(x);
    const x = q[0];
    const y = q[1];
    const z = q[2];
    const w = q[3];
    var result: @import("math.zig").Mat4 = .{ .{ 1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w), value.translation[0] }, .{ 2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w), value.translation[1] }, .{ 2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y), value.translation[2] }, .{ 0, 0, 0, 1 } };
    for (0..3) |row| for (0..3) |column| {
        result[row][column] = try checked(result[row][column] * value.scale[column]);
    };
    return result;
}

pub fn blend(from: Trs, to: Trs, factor: f64) !Trs {
    try finite(factor);
    if (factor < 0 or factor > 1) return error.InvalidAnimationFactor;
    return trs(&.{ .{ .time = 0, .value = from }, .{ .time = 1, .value = to } }, factor, .linear);
}

pub const RetargetBinding = struct { source: ?u32 = null, frame: Quat = .{ 0, 0, 0, 1 }, translation_scale: f64 = 1 };
/// One binding per target joint, in target-joint order. Motion is expressed in
/// local rest axes; an explicit quaternion aligns source/target rest axes.
/// Unmapped joints receive identity. No anatomical/name inference or IK.
pub fn retarget(a: std.mem.Allocator, source: []const @import("math.zig").Mat4, bindings: []const RetargetBinding) ![]@import("math.zig").Mat4 {
    const m = @import("math.zig");
    if (source.len > 4096 or bindings.len > 4096) return error.InvalidSkeletonSize;
    for (source) |delta| try m.validateAffine(delta);
    for (bindings) |binding| {
        if (binding.source) |id| if (id >= source.len) return error.InvalidRetargetMapping;
        try finite(binding.translation_scale);
        if (binding.translation_scale < 0) return error.InvalidRetargetScale;
        _ = try quaternion(binding.frame);
    }
    const out = try a.alloc(m.Mat4, bindings.len);
    errdefer a.free(out);
    for (bindings, out) |binding, *delta| {
        delta.* = m.identity;
        if (binding.source) |id| {
            const frame = try matrix(.{ .rotation = binding.frame });
            delta.* = m.mul(frame, m.mul(source[id], try m.inverse(frame)));
            for (0..3) |axis| delta[axis][3] *= binding.translation_scale;
            try m.validateAffine(delta.*);
        }
    }
    return out;
}
fn retargetExercise(a: std.mem.Allocator) !void {
    const m = @import("math.zig");
    const rest = [_]m.Mat4{ try m.translation(.{ 0, 2, 0 }), m.identity };
    const pose = [_]m.Mat4{ try m.translation(.{ 1, 2, 0 }), m.identity };
    const source = try @import("deform.zig").localDeltas(a, &.{ 1, null }, &rest, &pose);
    defer a.free(source);
    const out = try retarget(a, source, &.{ .{ .source = 0, .frame = .{ 0, 0, std.math.sqrt1_2, std.math.sqrt1_2 }, .translation_scale = 2 }, .{} });
    defer a.free(out);
    try std.testing.expectApproxEqAbs(@as(f64, 2), out[0][1][3], 1e-12);
    try std.testing.expectEqual(m.identity, out[1]);
}
test "explicit rest-relative retarget axes scale unmapped joints and allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, retargetExercise, .{});
}
