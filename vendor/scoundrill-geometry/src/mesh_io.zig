//! Native OBJ and MakeHuman weight-file adapters. No source-engine dependency.
const std = @import("std");
const g = @import("root.zig");
const Allocator = std.mem.Allocator;

pub const OwnedMesh = struct {
    arena: std.heap.ArenaAllocator,
    mesh: g.Mesh,

    pub fn deinit(self: *OwnedMesh) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

// Arena-only helper. Public callers use clone(), whose owner releases partial
// allocations on failure and whose deinit() owns all resulting channels.
fn copyView(a: Allocator, source: g.Mesh) !g.Mesh {
    var result = source;
    inline for (std.meta.fields(g.Mesh)) |field| {
        const Elem = std.meta.Child(field.type);
        if (comptime std.mem.eql(u8, field.name, "attributes")) {
            result.attributes = try g.attributes.clone(a, source.attributes);
        } else if (Elem == []const u8) {
            const strings = try a.alloc([]const u8, @field(source, field.name).len);
            for (strings, @field(source, field.name)) |*out, value| out.* = try a.dupe(u8, value);
            @field(result, field.name) = strings;
        } else {
            @field(result, field.name) = try a.dupe(Elem, @field(source, field.name));
        }
    }
    return result;
}

pub fn clone(a: Allocator, source: g.Mesh) !OwnedMesh {
    try source.validate();
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    return .{ .mesh = try copyView(arena.allocator(), source), .arena = arena };
}

fn indexOf(a: Allocator, list: *std.ArrayList([]const u8), name: []const u8) !u32 {
    for (list.items, 0..) |s, i| if (std.mem.eql(u8, s, name)) return std.math.cast(u32, i) orelse error.MeshTooLarge;
    const id = std.math.cast(u32, list.items.len) orelse return error.MeshTooLarge;
    try list.append(a, try a.dupe(u8, name));
    return id;
}

fn float(text: ?[]const u8) !f32 {
    const value = std.fmt.parseFloat(f32, text orelse return error.MalformedObj) catch return error.MalformedObj;
    if (!std.math.isFinite(value)) return error.NonFiniteObjValue;
    return value;
}

fn objIndex(text: []const u8, count: usize) !u32 {
    const value = std.fmt.parseInt(i64, text, 10) catch return error.InvalidObjIndex;
    if (value == 0) return error.InvalidObjIndex;
    const resolved = if (value > 0) value - 1 else @as(i64, @intCast(count)) + value;
    if (resolved < 0 or resolved >= count) return error.InvalidObjIndex;
    return std.math.cast(u32, resolved) orelse error.MeshTooLarge;
}

/// Polygon OBJ subset: v/vt/vn/f, g/o, usemtl/mtllib, s off/0/on/1.
/// Negative indices and mixed missing UV/normal corners are supported. Metadata
/// references are retained; this parser never opens an MTL or texture file.
/// Unsupported directives/groups fail instead of silently dropping geometry.
pub fn parseObj(backing: Allocator, bytes: []const u8) !OwnedMesh {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    var positions: std.ArrayList(g.Vec3) = .empty;
    var uvs: std.ArrayList(g.Vec2) = .empty;
    var normals: std.ArrayList(g.Vec3) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    var vertices: std.ArrayList(u32) = .empty;
    var corner_uvs: std.ArrayList(?u32) = .empty;
    var corner_normals: std.ArrayList(?u32) = .empty;
    var sets: std.ArrayList([]const u8) = .empty;
    var objects: std.ArrayList([]const u8) = .empty;
    var materials: std.ArrayList([]const u8) = .empty;
    var libraries: std.ArrayList([]const u8) = .empty;
    var face_sets: std.ArrayList(?u32) = .empty;
    var face_objects: std.ArrayList(?u32) = .empty;
    var face_materials: std.ArrayList(?u32) = .empty;
    var smooth_flags: std.ArrayList(bool) = .empty;
    var set: ?u32 = null;
    var object: ?u32 = null;
    var material: ?u32 = null;
    var smooth = false;
    var has_uv = false;
    var has_normal = false;
    try offsets.append(a, 0);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
        const tag = tokens.next() orelse continue;
        if (std.mem.eql(u8, tag, "v") or std.mem.eql(u8, tag, "vn")) {
            const p: g.Vec3 = .{ try float(tokens.next()), try float(tokens.next()), try float(tokens.next()) };
            if (tokens.next() != null) return error.UnsupportedObjVertex;
            if (tag.len == 1) try positions.append(a, p) else try normals.append(a, p);
        } else if (std.mem.eql(u8, tag, "vt")) {
            const uv: g.Vec2 = .{ try float(tokens.next()), try float(tokens.next()) };
            if (tokens.next() != null) return error.UnsupportedObjUv;
            try uvs.append(a, uv);
        } else if (std.mem.eql(u8, tag, "g") or std.mem.eql(u8, tag, "o") or std.mem.eql(u8, tag, "usemtl") or std.mem.eql(u8, tag, "mtllib")) {
            const name = std.mem.trim(u8, line[tag.len..], " \t\r");
            if (std.mem.eql(u8, tag, "g")) {
                set = if (name.len == 0) null else try indexOf(a, &sets, name);
            } else if (std.mem.eql(u8, tag, "o")) {
                object = if (name.len == 0) null else try indexOf(a, &objects, name);
            } else if (std.mem.eql(u8, tag, "usemtl")) {
                material = if (name.len == 0 or std.mem.eql(u8, name, "off")) null else try indexOf(a, &materials, name);
            } else {
                if (name.len == 0) return error.MalformedObj;
                try libraries.append(a, try a.dupe(u8, name));
            }
        } else if (std.mem.eql(u8, tag, "s")) {
            const value = tokens.next() orelse return error.MalformedObj;
            if (std.mem.eql(u8, value, "off") or std.mem.eql(u8, value, "0")) smooth = false else if (std.mem.eql(u8, value, "on") or std.mem.eql(u8, value, "1")) smooth = true else return error.UnsupportedSmoothingGroup;
            if (tokens.next() != null) return error.MalformedObj;
        } else if (std.mem.eql(u8, tag, "f")) {
            while (tokens.next()) |corner| {
                var parts = std.mem.splitScalar(u8, corner, '/');
                try vertices.append(a, try objIndex(parts.next().?, positions.items.len));
                const uv_part = parts.next();
                const normal_part = parts.next();
                if (parts.next() != null) return error.MalformedObj;
                const uv = if (uv_part) |s| (if (s.len == 0) null else try objIndex(s, uvs.items.len)) else null;
                const normal = if (normal_part) |s| (if (s.len == 0) null else try objIndex(s, normals.items.len)) else null;
                try corner_uvs.append(a, uv);
                try corner_normals.append(a, normal);
                has_uv = has_uv or uv != null;
                has_normal = has_normal or normal != null;
            }
            try offsets.append(a, std.math.cast(u32, vertices.items.len) orelse return error.MeshTooLarge);
            try face_sets.append(a, set);
            try face_objects.append(a, object);
            try face_materials.append(a, material);
            try smooth_flags.append(a, smooth);
        } else return error.UnsupportedObjDirective;
    }
    const mesh = g.Mesh{
        .positions = positions.items,
        .face_offsets = offsets.items,
        .corner_vertices = vertices.items,
        .uv_coordinates = uvs.items,
        .corner_uvs = if (has_uv) corner_uvs.items else &.{},
        .normal_coordinates = normals.items,
        .corner_normals = if (has_normal) corner_normals.items else &.{},
        .face_set_names = sets.items,
        .face_sets = face_sets.items,
        .object_names = objects.items,
        .face_objects = face_objects.items,
        .material_names = materials.items,
        .material_libraries = libraries.items,
        .face_materials = face_materials.items,
        .face_smooth = smooth_flags.items,
    };
    try mesh.validate();
    return .{ .mesh = mesh, .arena = arena };
}

/// Load sparse group weights atomically into an owned mesh. Existing weights
/// are rejected. All strings/numbers become owned independently of JSON bytes.
pub fn attachMakeHumanWeights(owned: *OwnedMesh, bytes: []const u8) !void {
    if (owned.mesh.group_names.len != 0 or owned.mesh.weights.len != 0) return error.ExistingWeights;
    const a = owned.arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
    if (value != .object) return error.MalformedWeights;
    const groups = value.object.get("weights") orelse return error.MalformedWeights;
    if (groups != .object) return error.MalformedWeights;
    var names: std.ArrayList([]const u8) = .empty;
    var weights: std.ArrayList(g.Influence) = .empty;
    var iter = groups.object.iterator();
    while (iter.next()) |entry| {
        const group = std.math.cast(u32, names.items.len) orelse return error.MeshTooLarge;
        try names.append(a, entry.key_ptr.*);
        if (entry.value_ptr.* != .array) return error.MalformedWeights;
        for (entry.value_ptr.array.items) |pair| {
            if (pair != .array or pair.array.items.len != 2) return error.MalformedWeights;
            const index = pair.array.items[0];
            const weight = pair.array.items[1];
            if (index != .integer) return error.MalformedWeights;
            const w: f32 = switch (weight) {
                .integer => @floatFromInt(weight.integer),
                .float => @floatCast(weight.float),
                else => return error.MalformedWeights,
            };
            try weights.append(a, .{ .vertex = std.math.cast(u32, index.integer) orelse return error.InvalidWeightIndex, .group = group, .weight = w });
        }
    }
    var candidate = owned.mesh;
    candidate.group_names = names.items;
    candidate.weights = weights.items;
    try candidate.validate();
    owned.mesh = candidate;
}

const sample = "mtllib body.mtl\no body\ng front\nv 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 1 0\nvn 0 0 1\nusemtl Skin\ns off\nf -3/1/1 -2/2/1 -1//1\n";
test "native OBJ negative indices, seams, normals and independent ownership" {
    const a = std.testing.allocator;
    var obj = try parseObj(a, sample);
    defer obj.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, obj.mesh.corner_vertices);
    try std.testing.expectEqualSlices(?u32, &.{ 0, 1, null }, obj.mesh.corner_uvs);
    try attachMakeHumanWeights(&obj, "{\"weights\":{\"root\":[[0,1],[1,0.5]],\"tip\":[[1,0.5]]}}");
    try std.testing.expectEqual(@as(usize, 3), obj.mesh.weights.len);
    var copy = try clone(a, obj.mesh);
    defer copy.deinit();
    try std.testing.expect(copy.mesh.positions.ptr != obj.mesh.positions.ptr);
    try std.testing.expect(copy.mesh.group_names[0].ptr != obj.mesh.group_names[0].ptr);
    const n = try g.recalculateNormals(a, obj.mesh);
    defer n.deinit(a);
    const bytes = try g.exportObj(a, obj.mesh, n);
    defer a.free(bytes);
    var round = try parseObj(a, bytes);
    defer round.deinit();
    try std.testing.expectEqualSlices(g.Vec3, obj.mesh.positions, round.mesh.positions);
    try std.testing.expectEqualSlices(?u32, obj.mesh.corner_uvs, round.mesh.corner_uvs);
    try std.testing.expectEqualStrings("Skin", round.mesh.material_names[0]);
    try std.testing.expectEqualStrings("front", round.mesh.face_set_names[0]);
}

test "native import rejects malformed and unsupported source data" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidObjIndex, parseObj(a, "v 0 0 0\nf 0 1 1\n"));
    try std.testing.expectError(error.NonFiniteObjValue, parseObj(a, "v nan 0 0\n"));
    try std.testing.expectError(error.UnsupportedObjDirective, parseObj(a, "curv 0 1 1 2\n"));
    try std.testing.expectError(error.UnsupportedSmoothingGroup, parseObj(a, "s 12\n"));
    var obj = try parseObj(a, sample);
    defer obj.deinit();
    try std.testing.expectError(error.InvalidWeightIndex, attachMakeHumanWeights(&obj, "{\"weights\":{\"root\":[[99,1]]}}"));
    try std.testing.expectEqual(@as(usize, 0), obj.mesh.weights.len);
}

fn allocationExercise(a: Allocator) !void {
    var obj = try parseObj(a, sample);
    defer obj.deinit();
    try attachMakeHumanWeights(&obj, "{\"weights\":{\"root\":[[0,1]]}}");
    var copy = try clone(a, obj.mesh);
    defer copy.deinit();
}
test "import, weight parsing and clone allocation failures release all memory" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}
