const std = @import("std");
const document = @import("document.zig");
pub const Limits = struct { max_grid_points: usize = 4_000_000, max_triangles: usize = 1_000_000, max_field_evaluations: usize = 200_000_000 };
pub const Request = struct {
    document: document.Document,
    revision: u64 = 0,
    limits: Limits = .{},
    cancel: ?*const std.atomic.Value(bool) = null,
    pub fn checkCancelled(self: *const Request) !void {
        if (self.cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
    }
};
