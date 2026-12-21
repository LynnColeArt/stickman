//! Persistent model storage outlives parse arenas and crosses worker threads.
const std = @import("std");
pub const allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;

/// Keep the allocated length in the slice, with a separate logical count.
/// Reallocation preserves live entries. Callers initialize newly used slots.
pub fn reserve(comptime T: type, buffer: *[]T, need: usize) !void {
    if (need <= buffer.len) return;
    const capacity = @max(need, buffer.len +| (buffer.len / 2 + 8));
    buffer.* = try allocator.realloc(buffer.*, capacity);
}

pub fn equal(comptime T: type, lhs: []const T, rhs: []const T) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}
