//! Headless geometry operations.
const std = @import("std");
pub const math = @import("math.zig");
pub const patch = @import("patch.zig");
pub const Vec3 = math.Vec3;
pub const Vec2 = math.Vec2;
pub const gltf = @import("gltf.zig");
pub const animation = @import("animation.zig");
pub const coordinate = @import("coordinate.zig");
pub const corrective = @import("corrective.zig");
pub const diagnostics = @import("diagnostics.zig");
pub const brush = @import("brush.zig");
pub const render = @import("render.zig");
pub const attributes = @import("attributes.zig");
pub const mesh_io = @import("mesh_io.zig");
pub const topology = @import("topology.zig");
pub const uv_ops = @import("uv.zig");
pub const mesh_ops = @import("mesh_ops.zig");
pub const deform = @import("deform.zig");
pub const morph = @import("morph.zig");
pub const weights = @import("weights.zig");
pub const mesh_split = @import("mesh_split.zig");
pub const remap = @import("remap.zig");
pub const mesh_edit = @import("mesh_edit.zig");
const DVec3 = [3]f64;
pub const Falloff = enum { smooth, linear };
pub const Influence = extern struct { vertex: u32, group: u32, weight: f32 };
pub const Operation = struct {
    selected: []const u32,
    translation: Vec3,
    radius: f32,
    falloff: Falloff = .smooth,
};

/// Borrowed view: all buffers and strings belong to the caller. Face corners
/// are delimited by offsets [0, ..., corner_vertices.len]. No implicit welding.
pub const Mesh = struct {
    positions: []const Vec3,
    face_offsets: []const u32,
    corner_vertices: []const u32,
    uv_coordinates: []const Vec2 = &.{},
    corner_uvs: []const ?u32 = &.{},
    normal_coordinates: []const Vec3 = &.{},
    corner_normals: []const ?u32 = &.{},
    material_names: []const []const u8 = &.{},
    material_libraries: []const []const u8 = &.{},
    face_materials: []const ?u32 = &.{},
    face_smooth: []const bool = &.{},
    face_set_names: []const []const u8 = &.{},
    face_sets: []const ?u32 = &.{},
    object_names: []const []const u8 = &.{},
    face_objects: []const ?u32 = &.{},
    group_names: []const []const u8 = &.{},
    weights: []const Influence = &.{},
    attributes: []const @import("attributes.zig").Layer = &.{},

    pub fn faceCount(self: Mesh) usize {
        return self.face_offsets.len -| 1;
    }

    pub fn validate(self: Mesh) !void {
        if (self.positions.len > std.math.maxInt(u32) or self.corner_vertices.len > std.math.maxInt(u32)) return error.MeshTooLarge;
        for (self.positions) |v| if (!finite(v)) return error.NonFinitePosition;
        if (self.face_offsets.len == 0 or self.face_offsets[0] != 0 or self.face_offsets[self.face_offsets.len - 1] != self.corner_vertices.len) return error.InvalidOffsets;
        for (self.face_offsets[0..self.faceCount()], self.face_offsets[1..]) |a, b| {
            if (b < a or b > self.corner_vertices.len) return error.InvalidOffsets;
            if (b - a < 3) return error.FaceTooSmall;
            for (self.corner_vertices[a..b], 0..) |v, j| {
                if (v >= self.positions.len) return error.InvalidVertexIndex;
                for (self.corner_vertices[a .. a + j]) |other| if (other == v) return error.RepeatedFaceVertex;
            }
        }
        if (self.corner_uvs.len != 0 and self.corner_uvs.len != self.corner_vertices.len) return error.InvalidUvCount;
        for (self.uv_coordinates) |uv| for (uv) |x| if (!std.math.isFinite(x)) return error.NonFiniteUv;
        for (self.corner_uvs) |maybe| if (maybe) |index| {
            if (index >= self.uv_coordinates.len) return error.InvalidUvIndex;
        };
        if (self.corner_normals.len != 0 and self.corner_normals.len != self.corner_vertices.len) return error.InvalidNormalCount;
        for (self.normal_coordinates) |n| if (!finite(n)) return error.NonFiniteNormal;
        for (self.corner_normals) |maybe| if (maybe) |index| {
            if (index >= self.normal_coordinates.len) return error.InvalidNormalIndex;
        };
        try validateFaceAttributes(self.faceCount(), self.face_materials, self.material_names.len);
        if (self.face_smooth.len != 0 and self.face_smooth.len != self.faceCount()) return error.InvalidFaceAttributeCount;
        try validateFaceAttributes(self.faceCount(), self.face_sets, self.face_set_names.len);
        try validateFaceAttributes(self.faceCount(), self.face_objects, self.object_names.len);
        try @import("attributes.zig").validate(self.attributes, .{ .point = self.positions.len, .corner = self.corner_vertices.len, .face = self.faceCount() });
        for (self.weights) |w| {
            if (w.vertex >= self.positions.len or w.group >= self.group_names.len) return error.InvalidWeightIndex;
            if (!std.math.isFinite(w.weight) or w.weight < 0 or w.weight > 1) return error.InvalidWeight;
        }
    }
};

fn validateFaceAttributes(count: usize, values: []const ?u32, name_count: usize) !void {
    if (values.len != 0 and values.len != count) return error.InvalidFaceAttributeCount;
    for (values) |maybe| if (maybe) |index| {
        if (index >= name_count) return error.InvalidFaceAttributeIndex;
    };
}

fn finite(v: Vec3) bool {
    for (v) |x| if (!std.math.isFinite(x)) return false;
    return true;
}
fn sub(a: Vec3, b: Vec3) DVec3 {
    return .{ @as(f64, a[0]) - b[0], @as(f64, a[1]) - b[1], @as(f64, a[2]) - b[2] };
}
fn cross(a: DVec3, b: DVec3) DVec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn dot(a: DVec3, b: DVec3) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn unit(v: DVec3) Vec3 {
    const len = @sqrt(dot(v, v));
    if (len == 0) return .{ 0, 0, 0 };
    return .{ @floatCast(v[0] / len), @floatCast(v[1] / len), @floatCast(v[2] / len) };
}

fn validateOperation(positions: []const Vec3, op: Operation) !void {
    if (!std.math.isFinite(op.radius) or op.radius <= 0.00001) return error.InvalidRadius;
    if (!finite(op.translation)) return error.NonFiniteTranslation;
    if (op.selected.len == 0) return error.EmptySelection;
    for (op.selected) |index| if (index >= positions.len) return error.InvalidSelection;
    for (positions) |p| if (!finite(p)) return error.NonFinitePosition;
}

fn translated(positions: []const Vec3, index: usize, op: Operation) !Vec3 {
    var nearest: f64 = std.math.inf(f64);
    for (op.selected) |s| {
        const d = sub(positions[index], positions[s]);
        nearest = @min(nearest, @sqrt(dot(d, d)));
    }
    const w = try falloffWeight(nearest, op.radius, op.falloff);
    var result: Vec3 = undefined;
    for (0..3) |axis| {
        const value = @as(f64, positions[index][axis]) + @as(f64, op.translation[axis]) * w;
        if (@abs(value) > std.math.floatMax(f32)) return error.NumericalOverflow;
        result[axis] = @floatCast(value);
    }
    return result;
}

/// Shared numerical falloff for positional edits and weight brush hits.
pub fn falloffWeight(distance: f64, radius: f32, mode: Falloff) !f64 {
    if (!std.math.isFinite(radius) or radius <= 0) return error.InvalidRadius;
    if (!std.math.isFinite(distance) or distance < 0) return error.InvalidDistance;
    const t = @max(0, 1 - distance / radius);
    return switch (mode) {
        .linear => t,
        .smooth => t * t * (3 - 2 * t),
    };
}

/// Batch operation. Sources remain unchanged, including on allocation failure.
/// Caller owns the returned buffer and must free it with the same allocator.
pub fn proportionalTranslate(allocator: std.mem.Allocator, positions: []const Vec3, op: Operation) ![]Vec3 {
    try validateOperation(positions, op);
    const output = try allocator.alloc(Vec3, positions.len);
    errdefer allocator.free(output);
    for (output, 0..) |*v, i| v.* = try translated(positions, i, op);
    return output;
}

/// Allocation-free C/batch seam. Output must have equal length and MUST NOT
/// overlap input or selection memory. Preflight guarantees no partial writes.
pub fn proportionalTranslateInto(positions: []const Vec3, op: Operation, output: []Vec3) !void {
    if (output.len != positions.len) return error.InvalidOutputCount;
    if (overlaps(std.mem.sliceAsBytes(positions), std.mem.sliceAsBytes(output)) or overlaps(std.mem.sliceAsBytes(op.selected), std.mem.sliceAsBytes(output))) return error.AliasedBuffers;
    try validateOperation(positions, op);
    for (positions, 0..) |_, i| _ = try translated(positions, i, op);
    for (output, 0..) |*v, i| v.* = try translated(positions, i, op);
}

fn overlaps(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const aa = @intFromPtr(a.ptr);
    const bb = @intFromPtr(b.ptr);
    return if (aa <= bb) bb - aa < a.len else aa - bb < b.len;
}

pub const Bounds = struct { min: Vec3, max: Vec3 };
pub fn bounds(positions: []const Vec3) !?Bounds {
    if (positions.len == 0) return null;
    var result = Bounds{ .min = positions[0], .max = positions[0] };
    for (positions) |p| {
        if (!finite(p)) return error.NonFinitePosition;
        for (0..3) |axis| {
            result.min[axis] = @min(result.min[axis], p[axis]);
            result.max[axis] = @max(result.max[axis], p[axis]);
        }
    }
    return result;
}

pub const Normals = struct {
    faces: []Vec3,
    vertices: []Vec3,
    degenerate_faces: usize,
    pub fn deinit(self: Normals, allocator: std.mem.Allocator) void {
        allocator.free(self.faces);
        allocator.free(self.vertices);
    }
};

/// Newell polygon normals and angle-weighted vertex normals. This is an
/// explicit smooth shading convention; corner split/custom normals are deferred.
/// Zero-area polygons have zero normals and are counted, never hidden.
pub fn recalculateNormals(allocator: std.mem.Allocator, mesh: Mesh) !Normals {
    try mesh.validate();
    const faces = try allocator.alloc(Vec3, mesh.faceCount());
    errdefer allocator.free(faces);
    const vertices = try allocator.alloc(Vec3, mesh.positions.len);
    errdefer allocator.free(vertices);
    const sums = try allocator.alloc(DVec3, mesh.positions.len);
    defer allocator.free(sums);
    @memset(sums, .{ 0, 0, 0 });
    var degenerate: usize = 0;
    for (faces, 0..) |*normal, fi| {
        const ids = mesh.corner_vertices[mesh.face_offsets[fi]..mesh.face_offsets[fi + 1]];
        // Sum cross products relative to the first point for translation stability.
        var sum: DVec3 = .{ 0, 0, 0 };
        const origin = mesh.positions[ids[0]];
        for (ids, 0..) |id, j| {
            const c = cross(sub(mesh.positions[id], origin), sub(mesh.positions[ids[(j + 1) % ids.len]], origin));
            for (0..3) |axis| sum[axis] += c[axis];
        }
        normal.* = unit(sum);
        if (dot(sum, sum) == 0) degenerate += 1;
        for (ids, 0..) |id, j| {
            const p = mesh.positions[id];
            const a = sub(mesh.positions[ids[(j + ids.len - 1) % ids.len]], p);
            const b = sub(mesh.positions[ids[(j + 1) % ids.len]], p);
            const c = cross(a, b);
            const angle = std.math.atan2(@sqrt(dot(c, c)), dot(a, b));
            for (0..3) |axis| sums[id][axis] += @as(f64, normal[axis]) * angle;
        }
    }
    for (vertices, sums) |*v, sum| v.* = unit(sum);
    return .{ .faces = faces, .vertices = vertices, .degenerate_faces = degenerate };
}

/// OBJ is a geometry preview. Full attributes, weights and names live in JSON.
/// Caller owns bytes. Face IDs, UV seams and n-gons retain their input order.
pub fn exportObj(allocator: std.mem.Allocator, mesh: Mesh, normals: Normals) ![]u8 {
    return exportObjInternal(allocator, mesh, normals) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => return err,
    };
}

fn exportObjInternal(allocator: std.mem.Allocator, mesh: Mesh, normals: Normals) ![]u8 {
    try mesh.validate();
    if (mesh.attributes.len != 0) return error.UnsupportedObjAttributes;
    if (normals.faces.len != mesh.faceCount() or normals.vertices.len != mesh.positions.len) return error.InvalidNormalCount;
    var writer = std.Io.Writer.Allocating.init(allocator);
    errdefer writer.deinit();
    const w = &writer.writer;
    try w.writeAll("# Scoundrill geometry preview; full attributes in companion JSON\ns 1\n");
    for (mesh.material_libraries) |name| {
        try validateObjName(name);
        try w.print("mtllib {s}\n", .{name});
    }
    for (mesh.positions) |p| try w.print("v {d} {d} {d}\n", .{ p[0], p[1], p[2] });
    for (mesh.uv_coordinates) |uv| try w.print("vt {d} {d}\n", .{ uv[0], uv[1] });
    for (mesh.normal_coordinates) |n| try w.print("vn {d} {d} {d}\n", .{ n[0], n[1], n[2] });
    for (normals.vertices) |n| try w.print("vn {d} {d} {d}\n", .{ n[0], n[1], n[2] });
    for (normals.faces) |n| try w.print("vn {d} {d} {d}\n", .{ n[0], n[1], n[2] });
    for (0..mesh.faceCount()) |fi| {
        const smooth = if (mesh.face_smooth.len != 0) mesh.face_smooth[fi] else true;
        try w.writeAll(if (smooth) "s 1\n" else "s off\n");
        if (mesh.face_sets.len != 0) {
            if (mesh.face_sets[fi]) |s| {
                try validateObjName(mesh.face_set_names[s]);
                try w.print("g {s}\n", .{mesh.face_set_names[s]});
            } else try w.writeAll("g\n");
        }
        if (mesh.face_objects.len != 0) {
            if (mesh.face_objects[fi]) |s| {
                try validateObjName(mesh.object_names[s]);
                try w.print("o {s}\n", .{mesh.object_names[s]});
            } else try w.writeAll("o\n");
        }
        if (mesh.face_materials.len != 0) {
            if (mesh.face_materials[fi]) |m| {
                try validateObjName(mesh.material_names[m]);
                try w.print("usemtl {s}\n", .{mesh.material_names[m]});
            } else try w.writeAll("usemtl off\n");
        }
        try w.writeAll("f");
        for (mesh.face_offsets[fi]..mesh.face_offsets[fi + 1]) |ci| {
            const vertex = @as(u64, mesh.corner_vertices[ci]) + 1;
            const source_normal = if (mesh.corner_normals.len != 0) mesh.corner_normals[ci] else null;
            const normal = if (source_normal) |index| @as(u64, index) + 1 else mesh.normal_coordinates.len + (if (smooth) vertex else mesh.positions.len + fi + 1);
            const uv = if (mesh.corner_uvs.len != 0) mesh.corner_uvs[ci] else null;
            if (uv) |u| try w.print(" {d}/{d}/{d}", .{ vertex, @as(u64, u) + 1, normal }) else try w.print(" {d}//{d}", .{ vertex, normal });
        }
        try w.writeByte('\n');
    }
    return writer.toOwnedSlice();
}

fn validateObjName(name: []const u8) !void {
    if (std.mem.trim(u8, name, " \t").len == 0) return error.InvalidObjName;
    for (name) |byte| if (byte < 32 or byte == '#' or byte == 127) return error.InvalidObjName;
}

test {
    _ = @import("tests.zig");
    _ = mesh_io;
    _ = math;
    _ = topology;
    _ = mesh_ops;
    _ = deform;
    _ = morph;
    _ = weights;
    _ = mesh_split;
    _ = remap;
    _ = mesh_edit;
    std.testing.refAllDecls(uv_ops);
    std.testing.refAllDecls(patch);
    std.testing.refAllDecls(attributes);
    std.testing.refAllDecls(render);
    std.testing.refAllDecls(brush);
    std.testing.refAllDecls(diagnostics);
    std.testing.refAllDecls(corrective);
    std.testing.refAllDecls(animation);
    std.testing.refAllDecls(gltf);
    std.testing.refAllDecls(coordinate);
}
