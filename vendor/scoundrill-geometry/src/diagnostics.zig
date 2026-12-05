//! Non-mutating polygon health queries. Thresholds are explicit source units;
//! these observations are not a geometric intersection/automatic repair solver.
const std = @import("std");
const g = @import("root.zig");
const A = std.mem.Allocator;
pub const Options = struct { length_epsilon: f64 = 0, area_epsilon: f64 = 0 };
pub const Duplicate = struct { face: u32, original: u32 };
pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    face_areas: []const f64,
    degenerate_faces: []const u32,
    short_edges: []const u32,
    boundary_edges: []const u32,
    nonmanifold_edges: []const u32,
    inconsistent_edges: []const u32,
    isolated_vertices: []const u32,
    duplicate_faces: []const Duplicate,
    pub fn deinit(self: *Report) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
pub fn inspect(backing: A, mesh: g.Mesh, options: Options) !Report {
    try mesh.validate();
    if (!std.math.isFinite(options.length_epsilon) or options.length_epsilon < 0 or !std.math.isFinite(options.area_epsilon) or options.area_epsilon < 0) return error.InvalidDiagnosticThreshold;
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    var graph = try g.topology.adjacency(backing, mesh);
    defer graph.deinit();
    var degenerate: std.ArrayList(u32) = .empty;
    var short: std.ArrayList(u32) = .empty;
    var boundary: std.ArrayList(u32) = .empty;
    var nonmanifold: std.ArrayList(u32) = .empty;
    var inconsistent: std.ArrayList(u32) = .empty;
    var isolated: std.ArrayList(u32) = .empty;
    var duplicates: std.ArrayList(Duplicate) = .empty;
    var cycles = std.StringHashMap(u32).init(a);
    const areas = try a.alloc(f64, mesh.faceCount());
    const signs = try a.alloc(i64, graph.edges.len);
    @memset(signs, 0);
    for (areas, 0..) |*area, face| {
        const start = mesh.face_offsets[face];
        const ids = mesh.corner_vertices[start..mesh.face_offsets[face + 1]];
        var sum = [3]f64{ 0, 0, 0 };
        const origin = mesh.positions[ids[0]];
        var first: usize = 0;
        for (ids, 0..) |id, i| {
            if (id < ids[first]) first = i;
            const next = ids[(i + 1) % ids.len];
            signs[graph.corner_edges[start + i]] += if (id < next) @as(i64, 1) else -1;
            var p: [3]f64 = undefined;
            var q: [3]f64 = undefined;
            for (0..3) |axis| {
                p[axis] = @as(f64, mesh.positions[id][axis]) - origin[axis];
                q[axis] = @as(f64, mesh.positions[next][axis]) - origin[axis];
            }
            sum[0] += p[1] * q[2] - p[2] * q[1];
            sum[1] += p[2] * q[0] - p[0] * q[2];
            sum[2] += p[0] * q[1] - p[1] * q[0];
        }
        area.* = @sqrt(sum[0] * sum[0] + sum[1] * sum[1] + sum[2] * sum[2]) * 0.5;
        if (area.* <= options.area_epsilon) try degenerate.append(a, @intCast(face));
        const reversed = ids[(first + ids.len - 1) % ids.len] < ids[(first + 1) % ids.len];
        const key_ids = try a.alloc(u32, ids.len);
        for (key_ids, 0..) |*id, i| id.* = ids[(first + (if (reversed) ids.len - i else i)) % ids.len];
        const entry = try cycles.getOrPut(std.mem.sliceAsBytes(key_ids));
        if (entry.found_existing) try duplicates.append(a, .{ .face = @intCast(face), .original = entry.value_ptr.* }) else entry.value_ptr.* = @intCast(face);
    }
    for (graph.edges, 0..) |edge, id| {
        var distance: f64 = 0;
        for (mesh.positions[edge.vertices[0]], mesh.positions[edge.vertices[1]]) |p, q| {
            const d = @as(f64, p) - q;
            distance += d * d;
        }
        if (@sqrt(distance) <= options.length_epsilon) try short.append(a, @intCast(id));
        if (edge.face_count == 1) try boundary.append(a, @intCast(id));
        if (edge.face_count > 2) try nonmanifold.append(a, @intCast(id));
        if (edge.face_count == 2 and signs[id] != 0) try inconsistent.append(a, @intCast(id));
    }
    for (0..mesh.positions.len) |id| if (graph.vertex_offsets[id] == graph.vertex_offsets[id + 1]) {
        try isolated.append(a, @intCast(id));
    };
    return .{ .arena = arena, .face_areas = areas, .degenerate_faces = degenerate.items, .short_edges = short.items, .boundary_edges = boundary.items, .nonmanifold_edges = nonmanifold.items, .inconsistent_edges = inconsistent.items, .isolated_vertices = isolated.items, .duplicate_faces = duplicates.items };
}
const fixture = g.Mesh{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 0 }, .{ 8, 9, 10 } }, .face_offsets = &.{ 0, 3, 6, 9 }, .corner_vertices = &.{ 0, 1, 2, 2, 1, 0, 0, 3, 1 } };
test "diagnostics observe duplicate cycles area short edges and isolated points" {
    var report = try inspect(std.testing.allocator, fixture, .{});
    defer report.deinit();
    try std.testing.expectEqualSlices(u32, &.{2}, report.degenerate_faces);
    try std.testing.expectEqualSlices(u32, &.{4}, report.isolated_vertices);
    try std.testing.expectEqual(@as(usize, 1), report.short_edges.len);
    try std.testing.expectEqual(@as(usize, 1), report.nonmanifold_edges.len);
    try std.testing.expectEqual(Duplicate{ .face = 1, .original = 0 }, report.duplicate_faces[0]);
}
fn allocationExercise(a: A) !void {
    var report = try inspect(a, fixture, .{});
    defer report.deinit();
}
test "diagnostic allocation failures release all observations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

pub const RepairOptions = struct { thresholds: Options = .{}, remove_degenerate_faces: bool = true, remove_duplicate_faces: bool = true };
/// Opt-in face repair. Retains vertex identities, even isolated points; never
/// changes nonmanifold incidence or winding by guessing an intended surface.
pub fn repair(backing: A, mesh: g.Mesh, options: RepairOptions) !g.topology.Edit {
    var report = try inspect(backing, mesh, options.thresholds);
    defer report.deinit();
    var selected: std.ArrayList(u32) = .empty;
    defer selected.deinit(backing);
    if (options.remove_degenerate_faces) try selected.appendSlice(backing, report.degenerate_faces);
    if (options.remove_duplicate_faces) for (report.duplicate_faces) |duplicate| try selected.append(backing, duplicate.face);
    return g.topology.deleteFaces(backing, mesh, selected.items);
}
fn repairExercise(a: A) !void {
    var result = try repair(a, fixture, .{});
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.owned.mesh.faceCount());
    try std.testing.expectEqual(@as(usize, 5), result.owned.mesh.positions.len);
}
test "explicit repair face provenance and allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, repairExercise, .{});
}
