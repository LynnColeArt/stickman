//! Explicit variable-arity source maps. Convex by default; signed corner
//! extrapolation requires the allow_negative capability flag.
const std = @import("std");
const g = @import("root.zig");
pub const Map = struct {
    /// Explicit extrapolation admission; native point/skin maps remain convex.
    allow_negative: bool = false,
    offsets: []const u32,
    sources: []const u32,
    coefficients: []const f32,

    pub fn count(self: Map) usize {
        return self.offsets.len -| 1;
    }
    pub fn validate(self: Map, source_count: usize) !void {
        if (self.offsets.len == 0 or self.offsets[0] != 0 or self.sources.len != self.coefficients.len or self.offsets[self.offsets.len - 1] != self.sources.len) return error.InvalidRemap;
        for (self.offsets[0..self.count()], self.offsets[1..]) |start, end| {
            if (end <= start or end > self.sources.len) return error.InvalidRemap;
            var total: f64 = 0;
            for (self.sources[start..end], self.coefficients[start..end]) |id, w| {
                if (id >= source_count or !std.math.isFinite(w) or (!self.allow_negative and w < 0)) return error.InvalidRemap;
                total += w;
            }
            if (@abs(total - 1) > 1e-6) return error.InvalidRemap;
        }
    }
    /// Coefficients are normalized by their f64 sum to retain affine invariance
    /// when fractions such as 1/3 are represented in f32. No position offsets
    /// are applied here: use this on relative shapes and other vector channels.
    pub fn vectors(self: Map, a: std.mem.Allocator, source: []const g.Vec3) ![]g.Vec3 {
        try self.validate(source.len);
        const result = try a.alloc(g.Vec3, self.count());
        errdefer a.free(result);
        for (result, 0..) |*out, i| {
            const start = self.offsets[i];
            const end = self.offsets[i + 1];
            var total: f64 = 0;
            var value: [3]f64 = .{ 0, 0, 0 };
            for (self.sources[start..end], self.coefficients[start..end]) |id, w| {
                total += w;
                for (0..3) |axis| {
                    if (!std.math.isFinite(source[id][axis])) return error.NonFinitePosition;
                    value[axis] += @as(f64, source[id][axis]) * w;
                }
            }
            for (0..3) |axis| out[axis] = try g.math.checkedFloat(value[axis] / total);
        }
        return result;
    }
    /// Propagate a source vertex selection to an output vertex if any positive
    /// contributor is selected. This policy is explicit; callers may implement
    /// a stricter all-contributors selection policy using the same map.
    pub fn selection(self: Map, a: std.mem.Allocator, source: []const bool) ![]bool {
        try self.validate(source.len);
        const result = try a.alloc(bool, self.count());
        @memset(result, false);
        for (result, 0..) |*flag, i| for (self.offsets[i]..self.offsets[i + 1]) |j| {
            flag.* = flag.* or (self.coefficients[j] > 0 and source[self.sources[j]]);
        };
        return result;
    }
};

test "variable-arity remap preserves constants, relative vectors and selection" {
    const a = std.testing.allocator;
    const map = Map{ .offsets = &.{ 0, 1, 4 }, .sources = &.{ 0, 0, 1, 2 }, .coefficients = &.{ 1, 1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0 } };
    const out = try map.vectors(a, &.{ .{ 3, 3, 3 }, .{ 3, 3, 3 }, .{ 3, 3, 3 } });
    defer a.free(out);
    try std.testing.expectEqual(g.Vec3{ 3, 3, 3 }, out[1]);
    const mask = try map.selection(a, &.{ false, true, false });
    defer a.free(mask);
    try std.testing.expectEqualSlices(bool, &.{ false, true }, mask);
    try std.testing.expectError(error.InvalidRemap, (Map{ .offsets = &.{ 0, 1 }, .sources = &.{9}, .coefficients = &.{1} }).validate(1));
    try std.testing.expectError(error.InvalidRemap, (Map{ .offsets = &.{ 0, 1 }, .sources = &.{0}, .coefficients = &.{0.5} }).validate(1));
}
