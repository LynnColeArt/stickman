const std = @import("std");
pub const RGB = [3]f32;
pub const RGBA = [4]f32;
pub const default_srgb: RGB = .{ 0.91, 0.58, 0.35 };
pub fn toLinear(x: f32) f32 {
    return if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
}
pub fn toSrgb(x: f32) f32 {
    return if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, @max(0, x), 1.0 / 2.4) - 0.055;
}
pub fn linear(rgb: RGB) RGBA {
    return .{ toLinear(rgb[0]), toLinear(rgb[1]), toLinear(rgb[2]), 1 };
}
pub fn mix(a: RGBA, b: RGBA, t: f32) RGBA {
    var out: RGBA = undefined;
    for (0..4) |i| out[i] = a[i] * (1 - t) + b[i] * t;
    return out;
}
