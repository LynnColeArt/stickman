//! Closed native glTF2 triangle/skin/morph interchange profile. Embedded buffers
//! only. Unknown semantics are rejected by the typed reader, never discarded.
const std = @import("std");
const g = @import("root.zig");
const A = std.mem.Allocator;
const V = std.json.Value;
pub const Shape = struct { first_vertex: ?usize = null, name: []const u8, deltas: []const g.Vec3, normal_deltas: ?[]const g.Vec3 = null, context: ?g.corrective.Context = null, revision: ?u64 = null };
const ShapeContext = struct { context: g.corrective.Context, revision: u64 };
pub const Skeleton = struct { parents: []const ?u32, rest_local: []const g.math.Mat4, inverse_bind: ?[]const g.math.Mat4 = null, root: ?u32 = null, name: ?[]const u8 = null };
/// LINEAR animation. Translation keys are absolute local offsets. Rotation keys replace the joint's local rest rotation
/// (glTF XYZW). Weight tracks address one shape slot in native assets. Export
/// combines them into one glTF channel, sampling every slot at the union of
/// their key times. Untracked slots retain their default mesh weight.
pub const ChannelKind = enum { rotation, translation, scale, weights };
pub const ChannelKey = struct { seconds: f64, rotation: ?[4]f64 = null, translation: ?g.Vec3 = null, scale: ?g.Vec3 = null, weight: ?f32 = null };
pub const Channel = struct { target: u32, kind: ChannelKind, keys: []const ChannelKey, slot: u32 = 0 };
pub const Animation = struct { name: ?[]const u8 = null, channels: []const Channel = &.{} };
pub const Asset = struct { schema_version: u32 = 1, mesh: g.Mesh, shapes: []const Shape = &.{}, skeleton: ?Skeleton = null, name: []const u8 = "mesh", node_name: ?[]const u8 = null, scene_name: ?[]const u8 = null, shape_weights: []const f32 = &.{}, color_attribute: ?[]const u8 = null, tangent_attribute: ?[]const u8 = null, animations: []const Animation = &.{} };
pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    asset: Asset,
    pub fn deinit(self: *Owned) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
const Buffer = struct { byteLength: usize, uri: ?[]const u8 = null };
const View = struct { buffer: usize, byteOffset: usize = 0, byteLength: usize, byteStride: ?usize = null, target: ?u32 = null };
const Sparse = struct {
    count: usize,
    indices: struct { bufferView: usize, componentType: u32, byteOffset: usize = 0 },
    values: struct { bufferView: usize, byteOffset: usize = 0 },
};
const Accessor = struct { bufferView: ?usize = null, sparse: ?Sparse = null, byteOffset: usize = 0, componentType: u32, count: usize, type: []const u8, normalized: bool = false, min: ?[]const f64 = null, max: ?[]const f64 = null };
const Attributes = struct { POSITION: usize, NORMAL: ?usize = null, TANGENT: ?usize = null, TEXCOORD_0: ?usize = null, COLOR_0: ?usize = null, JOINTS_0: ?usize = null, WEIGHTS_0: ?usize = null };
const Target = struct { POSITION: usize, NORMAL: ?usize = null };
const Primitive = struct { attributes: Attributes, indices: ?usize = null, material: ?u32 = null, mode: u32 = 4, targets: []const Target = &.{} };
const TriangleMeta = struct { face_sets: []const ?u32, face_set_names: []const []const u8, face_objects: []const ?u32, object_names: []const []const u8, face_smooth: []const bool };
const Extras = struct { SCG_attributes: []const g.attributes.Layer = &.{}, SCG_shape_contexts: []const ?ShapeContext = &.{}, SCG_color_attribute: ?[]const u8 = null, SCG_tangent_attribute: ?[]const u8 = null, SCG_triangle_meta: ?TriangleMeta = null, targetNames: []const []const u8 = &.{} };
const Mesh = struct { name: ?[]const u8 = null, primitives: []const Primitive, weights: []const f32 = &.{}, extras: Extras = .{} };
const Node = struct { name: ?[]const u8 = null, mesh: ?usize = null, skin: ?usize = null, children: []const usize = &.{}, matrix: ?[16]f64 = null, translation: ?[3]f64 = null, rotation: ?[4]f64 = null, scale: ?[3]f64 = null };
const Skin = struct { joints: []const usize, inverseBindMatrices: ?usize = null, skeleton: ?usize = null, name: ?[]const u8 = null };
const Scene = struct { nodes: []const usize, name: ?[]const u8 = null };
const SamplerDecoded = struct { input: usize, output: usize, interpolation: ?[]const u8 = null };
const AnimTarget = struct { node: usize, path: []const u8 };
const DecodedChannel = struct { sampler: usize, target: AnimTarget };
const DecodedAnimation = struct { name: ?[]const u8 = null, channels: []const DecodedChannel, samplers: []const SamplerDecoded };
const Document = struct { asset: struct { version: []const u8, generator: ?[]const u8 = null, minVersion: ?[]const u8 = null }, buffers: []const Buffer, bufferViews: []const View, accessors: []const Accessor, meshes: []const Mesh, nodes: []const Node, scenes: []const Scene, scene: usize = 0, skins: []const Skin = &.{}, materials: []const struct { name: []const u8 } = &.{}, animations: []const DecodedAnimation = &.{} };
fn value(a: A, x: anytype) !V {
    const bytes = try std.json.Stringify.valueAlloc(a, x, .{});
    return std.json.parseFromSliceLeaky(V, a, bytes, .{ .allocate = .alloc_always });
}
fn object(_: A) V {
    return .{ .object = .{} };
}
fn array(a: A) V {
    return .{ .array = std.json.Array.init(a) };
}
fn set(a: A, o: *V, key: []const u8, x: anytype) !void {
    try o.object.put(a, key, try value(a, x));
}
fn append(a: A, o: *V, x: anytype) !void {
    try o.array.append(try value(a, x));
}
const Writer = struct {
    a: A,
    sink: ?*std.Io.Writer,
    len: usize = 0,
    views: V,
    accessors: V,
    fn init(a: A, sink: ?*std.Io.Writer) Writer {
        return .{ .a = a, .sink = sink, .views = array(a), .accessors = array(a) };
    }
    fn word(self: *Writer, x: u32) !void {
        if (self.sink) |sink| try sink.writeInt(u32, x, .little);
        self.len += 4;
    }
    fn floats(self: *Writer, flat: []const f32, components: usize, kind: []const u8, bounds: bool) !usize {
        return self.floatAccessor(flat, components, kind, bounds, if (std.mem.eql(u8, kind, "MAT4")) null else 34962);
    }
    fn floatAccessor(self: *Writer, flat: []const f32, components: usize, kind: []const u8, bounds: bool, target: ?u32) !usize {
        if (flat.len == 0 or flat.len % components != 0) return error.InvalidGltfAccessor;
        const offset = self.len;
        for (flat) |x| {
            if (!std.math.isFinite(x)) return error.NonFiniteGltf;
            try self.word(@bitCast(x));
        }
        return self.finish(offset, flat.len * 4, flat.len / components, 5126, kind, if (bounds) flat else null, components, target);
    }
    // A morph often touches just one island of a much larger skinned mesh.
    fn morph(self: *Writer, backing: A, rows: MorphRows, bounds: bool) !usize {
        const zero: g.Vec3 = @splat(0);
        var count: usize = 0;
        var low = zero;
        var high = zero;
        for (rows.sources) |id| {
            const v = rows.at(id);
            if (!std.meta.eql(v, zero)) count += 1;
            for (v, 0..) |x, j| {
                if (!std.math.isFinite(x)) return error.NonFiniteGltf;
                low[j] = @min(x, low[j]);
                high[j] = @max(x, high[j]);
            }
        }
        const n = rows.sources.len;
        if (n < 64 or count * 4 >= n * 3) {
            const dense = try backing.alloc(g.Vec3, n);
            defer backing.free(dense);
            for (dense, rows.sources) |*v, id| v.* = rows.at(id);
            return self.floats(try flatten(self.a, dense), 3, "VEC3", bounds);
        }
        const offset = self.len;
        for (rows.sources, 0..) |id, i| if (!std.meta.eql(rows.at(id), zero)) {
            try self.word(@intCast(i));
        };
        // Even a completely stationary target needs a positive sparse count.
        if (count == 0) try self.word(0);
        const start = self.len;
        for (rows.sources) |id| {
            const v = rows.at(id);
            if (!std.meta.eql(v, zero)) for (v) |x| try self.word(@bitCast(x));
        }
        if (count == 0) for (0..3) |_| try self.word(0);
        const index = self.views.array.items.len;
        try append(self.a, &self.views, .{ .buffer = 0, .byteOffset = offset, .byteLength = start - offset });
        try append(self.a, &self.views, .{ .buffer = 0, .byteOffset = start, .byteLength = self.len - start });
        var accessor = object(self.a);
        try set(self.a, &accessor, "type", "VEC3");
        try set(self.a, &accessor, "componentType", 5126);
        try set(self.a, &accessor, "count", n);
        try set(self.a, &accessor, "sparse", Sparse{ .count = @max(count, 1), .indices = .{ .bufferView = index, .componentType = 5125 }, .values = .{ .bufferView = index + 1 } });
        if (bounds) {
            try set(self.a, &accessor, "min", low);
            try set(self.a, &accessor, "max", high);
        }
        try self.accessors.array.append(accessor);
        return self.accessors.array.items.len - 1;
    }
    fn indices(self: *Writer, ids: []const u32, remap: ?[]const u32) !usize {
        const offset = self.len;
        // First-use ordering needs only a vertex map, even for large index buffers.
        if (self.sink) |sink| {
            for (ids) |id| try sink.writeInt(u32, if (remap) |map| map[id] else id, .little);
        }
        self.len += ids.len * 4;
        return self.finish(offset, ids.len * 4, ids.len, 5125, "SCALAR", null, 1, 34963);
    }
    fn finish(self: *Writer, offset: usize, length: usize, count: usize, component: u32, kind: []const u8, bounds: ?[]const f32, components: usize, target: ?u32) !usize {
        const view_id = self.views.array.items.len;
        var view = object(self.a);
        try set(self.a, &view, "buffer", @as(u32, 0));
        try set(self.a, &view, "byteOffset", offset);
        try set(self.a, &view, "byteLength", length);
        if (target) |id| try set(self.a, &view, "target", id);
        try self.views.array.append(view);
        var accessor = object(self.a);
        try set(self.a, &accessor, "bufferView", view_id);
        try set(self.a, &accessor, "componentType", component);
        try set(self.a, &accessor, "count", count);
        try set(self.a, &accessor, "type", kind);
        if (bounds) |flat| {
            const low = try self.a.alloc(f64, components);
            const high = try self.a.alloc(f64, components);
            @memset(low, std.math.inf(f64));
            @memset(high, -std.math.inf(f64));
            for (flat, 0..) |x, i| {
                low[i % components] = @min(low[i % components], x);
                high[i % components] = @max(high[i % components], x);
            }
            try set(self.a, &accessor, "min", low);
            try set(self.a, &accessor, "max", high);
        }
        const result = self.accessors.array.items.len;
        try self.accessors.array.append(accessor);
        return result;
    }
};
fn flatten(a: A, rows: anytype) ![]const f32 {
    if (comptime std.meta.Child(std.meta.Child(@TypeOf(rows))) == f32) return std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(rows));
    const n = @typeInfo(std.meta.Child(@TypeOf(rows))).array.len;
    const out = try a.alloc(f32, rows.len * n);
    for (rows, 0..) |row, i| for (row, 0..) |x, j| {
        out[i * n + j] = @floatCast(x);
    };
    return out;
}
fn columnMajor(matrix: g.math.Mat4) [16]f64 {
    var out: [16]f64 = undefined;
    for (0..4) |row| for (0..4) |column| {
        out[column * 4 + row] = matrix[row][column];
    };
    return out;
}
fn fromColumns(matrix: [16]f64) !g.math.Mat4 {
    var out: g.math.Mat4 = undefined;
    for (0..4) |row| for (0..4) |column| {
        out[row][column] = matrix[column * 4 + row];
    };
    try g.math.validateAffine(out);
    return out;
}
fn jointTrs(matrix: g.math.Mat4) !g.animation.Trs {
    var rotation = g.math.identity;
    var scale: [3]f64 = undefined;
    for (0..3) |axis| {
        const column: @Vector(3, f64) = .{ matrix[0][axis], matrix[1][axis], matrix[2][axis] };
        scale[axis] = @sqrt(@reduce(.Add, column * column));
        if (scale[axis] == 0 or !std.math.isFinite(scale[axis])) return error.UnsupportedGltfNode;
        for (0..3) |row| rotation[row][axis] = matrix[row][axis] / scale[axis];
    }
    if (rotation[0][0] * (rotation[1][1] * rotation[2][2] - rotation[1][2] * rotation[2][1]) +
        rotation[0][1] * (rotation[1][2] * rotation[2][0] - rotation[1][0] * rotation[2][2]) +
        rotation[0][2] * (rotation[1][0] * rotation[2][1] - rotation[1][1] * rotation[2][0]) < 0)
    {
        scale[0] = -scale[0];
        for (0..3) |row| rotation[row][0] = -rotation[row][0];
    }
    const trs: g.animation.Trs = .{
        .translation = .{ matrix[0][3], matrix[1][3], matrix[2][3] },
        .rotation = try g.animation.quaternion(g.math.rotationQuaternion(rotation)),
        .scale = scale,
    };
    const rebuilt = try g.animation.matrix(trs);
    for (0..3) |row| for (0..3) |axis| {
        if (@abs((rebuilt[row][axis] - matrix[row][axis]) / scale[axis]) > 1e-8) return error.UnsupportedGltfNode;
    };
    return trs;
}

fn animatedTargets(a: A, animations: []const Animation, joint_count: usize) ![]bool {
    const targets = try a.alloc(bool, joint_count);
    @memset(targets, false);
    for (animations) |animation| for (animation.channels) |channel| {
        if (channel.kind == .weights) continue;
        if (channel.target >= joint_count) return error.InvalidGltfAnimation;
        targets[channel.target] = true;
    };
    return targets;
}

fn animationTimes(a: A, keys: []const ChannelKey) ![]f32 {
    if (keys.len == 0) return error.EmptyGltfAnimation;
    const times = try a.alloc(f32, keys.len);
    for (keys, times, 0..) |key, *time, i| {
        if (key.seconds < 0) return error.InvalidGltfAnimation;
        time.* = g.math.checkedFloat(key.seconds) catch return error.InvalidGltfAnimation;
        if (i != 0 and time.* <= times[i - 1]) return error.InvalidGltfAnimation;
    }
    return times;
}

fn validateQuaternion(quat: [4]f64) !void {
    var squared: f64 = 0;
    for (quat) |x| squared += x * x;
    if (!std.math.isFinite(squared) or @abs(squared - 1) > 1e-5) return error.InvalidGltfQuaternion;
}

fn appendAnimationChannel(writer: *Writer, channels: *V, samplers: *V, target: AnimTarget, times: []const f32, values: []const f32, components: usize, kind: []const u8) !void {
    const a = writer.a;
    const input = try writer.floatAccessor(times, 1, "SCALAR", true, null);
    const output = try writer.floatAccessor(values, components, kind, false, null);
    try append(a, channels, .{ .sampler = samplers.array.items.len, .target = target });
    try append(a, samplers, .{ .input = input, .output = output, .interpolation = "LINEAR" });
}

const WeightTrack = struct {
    times: []const f32 = &.{},
    keys: []const ChannelKey = &.{},
};

fn appendWeightChannel(writer: *Writer, channels: *V, samplers: *V, joined: []f32, tracks: []const WeightTrack, defaults: []const f32) !void {
    std.mem.sort(f32, joined, {}, std.sort.asc(f32));
    var count: usize = 0;
    for (joined) |time| {
        if (count != 0 and joined[count - 1] == time) continue;
        joined[count] = time;
        count += 1;
    }
    const times = joined[0..count];
    const weights = try writer.a.alloc(f32, try mul(count, tracks.len));
    for (tracks, 0..) |track, slot| {
        var right: usize = 0;
        for (times, 0..) |time, i| {
            while (right < track.times.len and track.times[right] < time) right += 1;
            const weight: f32 = if (track.keys.len == 0)
                if (defaults.len == 0) 0 else defaults[slot]
            else if (right == 0)
                track.keys[0].weight.?
            else if (right == track.times.len)
                track.keys[right - 1].weight.?
            else blk: {
                const from: f64 = track.keys[right - 1].weight.?;
                const to: f64 = track.keys[right].weight.?;
                const elapsed = @as(f64, time) - track.times[right - 1];
                const duration = @as(f64, track.times[right]) - track.times[right - 1];
                break :blk @floatCast(from + (to - from) * (elapsed / duration));
            };
            weights[i * tracks.len + slot] = weight;
        }
    }
    try appendAnimationChannel(writer, channels, samplers, .{ .node = 0, .path = "weights" }, times, weights, 1, "SCALAR");
}

fn encodeAnimations(writer: *Writer, asset: Asset) !V {
    const a = writer.a;
    var animations = array(a);
    if (asset.animations.len == 0) return animations;
    if (asset.shape_weights.len != 0 and asset.shape_weights.len != asset.shapes.len) return error.InvalidShapeSize;
    const rotations = try a.alloc(bool, if (asset.skeleton) |sk| sk.parents.len else 0);
    const scales = try a.alloc(bool, rotations.len);
    const translations = try a.alloc(bool, rotations.len);
    const weights = try a.alloc(WeightTrack, asset.shapes.len);
    for (asset.animations) |animation| {
        if (animation.channels.len == 0) return error.EmptyGltfAnimation;
        @memset(rotations, false);
        @memset(translations, false);
        @memset(scales, false);
        @memset(weights, .{});
        var joined: std.ArrayList(f32) = .empty;
        var samplers = array(a);
        var channels = array(a);
        for (animation.channels) |channel| {
            const times = try animationTimes(a, channel.keys);
            switch (channel.kind) {
                .rotation => {
                    if (channel.target >= rotations.len or rotations[channel.target]) return error.InvalidGltfAnimation;
                    rotations[channel.target] = true;
                    const quats = try a.alloc(f32, try mul(times.len, 4));
                    for (channel.keys, 0..) |key, i| {
                        if (key.weight != null or key.translation != null or key.scale != null) return error.InvalidGltfAnimation;
                        const quat = key.rotation orelse return error.InvalidGltfAnimation;
                        try validateQuaternion(quat);
                        const normalized = try g.animation.quaternion(quat);
                        var dot: f64 = 0;
                        if (i != 0) for (normalized, quats[(i - 1) * 4 ..][0..4]) |current, previous| {
                            dot += current * previous;
                        };
                        for (normalized, 0..) |x, j| quats[i * 4 + j] = @floatCast(if (dot < 0) -x else x);
                    }
                    try appendAnimationChannel(writer, &channels, &samplers, .{ .node = channel.target + 1, .path = "rotation" }, times, quats, 4, "VEC4");
                },
                .translation, .scale => {
                    const scaling = channel.kind == .scale;
                    const used = if (scaling) scales else translations;
                    if (channel.target >= translations.len or used[channel.target]) return error.InvalidGltfAnimation;
                    used[channel.target] = true;
                    const values = try a.alloc(f32, try mul(times.len, 3));
                    for (channel.keys, 0..) |key, i| {
                        if (key.rotation != null or key.weight != null) return error.InvalidGltfAnimation;
                        if (key.scale != null and key.translation != null) return error.InvalidGltfAnimation;
                        const position = (if (scaling) key.scale else key.translation) orelse return error.InvalidGltfAnimation;
                        @memcpy(values[i * 3 ..][0..3], &position);
                    }
                    try appendAnimationChannel(writer, &channels, &samplers, .{ .node = channel.target + 1, .path = @tagName(channel.kind) }, times, values, 3, "VEC3");
                },
                .weights => {
                    if (channel.target != 0 or channel.slot >= weights.len or weights[channel.slot].keys.len != 0) return error.InvalidGltfAnimation;
                    for (channel.keys) |key| {
                        if (key.rotation != null or key.translation != null or key.scale != null) return error.InvalidGltfAnimation;
                        const weight = key.weight orelse return error.InvalidGltfAnimation;
                        if (!std.math.isFinite(weight)) return error.NonFiniteGltf;
                    }
                    weights[channel.slot] = .{ .times = times, .keys = channel.keys };
                    try joined.appendSlice(a, times);
                },
            }
        }
        if (joined.items.len != 0) try appendWeightChannel(writer, &channels, &samplers, joined.items, weights, asset.shape_weights);
        var encoded = object(a);
        if (animation.name) |name| try set(a, &encoded, "name", name);
        try encoded.object.put(a, "channels", channels);
        try encoded.object.put(a, "samplers", samplers);
        try animations.array.append(encoded);
    }
    return animations;
}

pub fn encode(backing: A, asset: Asset) ![]u8 {
    var bin = std.Io.Writer.Allocating.init(backing);
    defer bin.deinit();
    var json = std.Io.Writer.Allocating.init(backing);
    defer json.deinit();
    _ = encodeAsset(backing, asset, false, .text, &json.writer, &bin) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    if (json.written().len > 128 * 1024 * 1024) return error.GltfTooLarge;
    return json.toOwnedSlice();
}

const MorphRows = struct {
    sources: []const u32,
    first: usize,
    deltas: []const g.Vec3,

    fn at(self: MorphRows, id: u32) g.Vec3 {
        if (id < self.first or id - self.first >= self.deltas.len) return @splat(0);
        return self.deltas[id - self.first];
    }
};

/// A single-index triangle mesh already identifies all attribute seams.
/// Keep the first-use permutation and borrow the source data. More general
/// meshes use the renderer to triangulate, split seams and derive tangents.
const Layout = struct {
    vertex_sources: []const u32,
    indices: []const u32,
    draws: []const g.render.Draw,
    attributes: []const g.attributes.Layer,
    weights: []const g.Influence,
    remap: ?[]const u32 = null,
    vertices: []const g.render.Vertex = &.{},
    triangle_faces: []const u32 = &.{},

    // Mesh.validate limits vertex count to maxInt(u32), leaving this ID free.
    const unused = std.math.maxInt(u32);

    fn indexed(mesh: g.Mesh, implicit: bool) bool {
        if (mesh.corner_uvs.len != 0 or mesh.face_materials.len != 0 or mesh.corner_vertices.len != mesh.faceCount() * 3) return false;
        for (mesh.attributes) |layer| if (layer.domain != .point) return false;
        if (!implicit) {
            if (mesh.corner_normals.len != mesh.corner_vertices.len) return false;
            for (mesh.corner_vertices, mesh.corner_normals) |v, n| if (n != v) return false;
        }
        return true;
    }
    fn init(a: A, temp: A, asset: Asset, implicit: bool) !Layout {
        const mesh = asset.mesh;
        try mesh.validate();
        if (!indexed(mesh, implicit)) {
            if (implicit) return error.UnsupportedGltfProfile;
            const r = try g.render.build(temp, mesh, .{ .color_attribute = asset.color_attribute });
            // The parent scratch arena owns all render buffers.
            return .{ .vertex_sources = r.vertex_sources, .indices = r.indices, .draws = r.draws, .attributes = try g.attributes.clone(a, r.attributes), .weights = r.weights, .vertices = r.vertices, .triangle_faces = r.triangle_faces };
        }
        if (implicit and (mesh.corner_normals.len != 0 or mesh.normal_coordinates.len != mesh.positions.len)) return error.InvalidNormalCount;
        const ids = try temp.alloc(u32, mesh.positions.len);
        @memset(ids, unused);
        const order = try a.alloc(u32, mesh.positions.len);
        const indices = mesh.corner_vertices;
        var count: usize = 0;
        for (indices) |source| {
            if (ids[source] == unused) {
                ids[source] = @intCast(count);
                order[count] = source;
                count += 1;
            }
        }
        const draws = try temp.alloc(g.render.Draw, 1);
        draws[0] = .{ .material = null, .first_index = 0, .index_count = @intCast(indices.len) };
        return .{ .vertex_sources = order[0..count], .indices = indices, .draws = draws, .attributes = mesh.attributes, .weights = mesh.weights, .remap = ids };
    }
};

// Indexed layers stay in source order. Use the same permutation for the
// binary vertex attributes and their lossless JSON counterparts.
const AttributeLayers = struct {
    layers: []const g.attributes.Layer,
    order: ?[]const u32,

    pub fn jsonStringify(self: AttributeLayers, json: *std.json.Stringify) !void {
        const order = self.order orelse return json.write(self.layers);
        try json.beginArray();
        for (self.layers) |layer| {
            try json.beginObject();
            inline for (.{ "name", "domain", "interpolation" }) |field| {
                try json.objectField(field);
                try json.write(@field(layer, field));
            }
            try json.objectField("data");
            try json.beginObject();
            try json.objectField(@tagName(layer.data));
            try json.beginArray();
            switch (layer.data) {
                inline else => |values| for (order) |id| try json.write(values[id]),
            }
            try json.endArray();
            try json.endObject();
            try json.endObject();
        }
        try json.endArray();
    }
};

// Missing face metadata is common. Emit its defaults directly instead of
// materializing three triangle-sized arrays. Only a fan needs a face map.
fn FaceColumn(comptime T: type) type {
    return struct {
        values: []const T,
        fallback: T,
        count: usize,
        faces: []const u32,
        pub fn jsonStringify(column: @This(), json: *std.json.Stringify) !void {
            try json.beginArray();
            for (0..column.count) |i| {
                const face = if (column.faces.len == 0) i else column.faces[i];
                try json.write(if (column.values.len == 0) column.fallback else column.values[face]);
            }
            try json.endArray();
        }
    };
}

// Release gathered geometry before allocating joint and morph buffers.
fn packAttributes(writer: *Writer, backing: A, temp: A, asset: Asset, rendered: Layout) !V {
    const a = writer.a;
    const n = rendered.vertex_sources.len;
    var attributes = object(a);
    const column = try backing.alloc(g.Vec3, n);
    defer backing.free(column);
    if (rendered.remap != null) {
        for (rendered.vertex_sources, column) |source, *pos| pos.* = asset.mesh.positions[source];
    } else for (rendered.vertices, column) |v, *pos| {
        if (v.flags & g.render.has_normal == 0) return error.InvalidGltfNormal;
        pos.* = v.position;
    }
    try set(a, &attributes, "POSITION", try writer.floats(try flatten(temp, column), 3, "VEC3", true));
    if (rendered.remap != null) {
        for (rendered.vertex_sources, column) |source, *normal| {
            const v = asset.mesh.normal_coordinates[source];
            const unit = g.render.normalized(.{ v[0], v[1], v[2] });
            normal.* = .{ @floatCast(unit[0]), @floatCast(unit[1]), @floatCast(unit[2]) };
            if (std.meta.eql(normal.*, g.Vec3{ 0, 0, 0 })) return error.InvalidGltfNormal;
        }
    } else for (rendered.vertices, column) |v, *normal| normal.* = v.normal;
    try set(a, &attributes, "NORMAL", try writer.floats(try flatten(temp, column), 3, "VEC3", false));
    var uv_count: usize = 0;
    var all_tangent = true;
    for (rendered.vertices) |v| {
        if (v.flags & g.render.has_uv != 0) uv_count += 1;
        all_tangent = all_tangent and v.flags & g.render.has_tangent != 0;
    }
    if (uv_count != 0) {
        if (uv_count != n) return error.PartialGltfUv;
        const uvs = try temp.alloc(g.Vec2, n);
        for (uvs, rendered.vertices) |*uv, v| uv.* = v.uv;
        try set(a, &attributes, "TEXCOORD_0", try writer.floats(try flatten(temp, uvs), 2, "VEC2", false));
    }
    if (asset.tangent_attribute) |name| {
        var found = false;
        for (rendered.attributes) |layer| if (std.mem.eql(u8, layer.name, name)) {
            if (layer.data != .color4) return error.InvalidGltfTangent;
            const offset = writer.len;
            for (rendered.vertex_sources, 0..) |source, i| {
                const t = layer.data.color4[if (rendered.remap != null) source else i];
                if (t[3] != 1 and t[3] != -1) return error.InvalidGltfTangent;
                var length: f64 = 0;
                var dot: f64 = 0;
                for (0..3) |axis| {
                    length += @as(f64, t[axis]) * t[axis];
                    dot += @as(f64, t[axis]) * column[i][axis];
                }
                if (@abs(length - 1) > 1e-5 or @abs(dot) > 1e-5) return error.InvalidGltfTangent;
                for (t) |x| try writer.word(@bitCast(x));
            }
            try set(a, &attributes, "TANGENT", try writer.finish(offset, n * 16, n, 5126, "VEC4", null, 4, 34962));
            found = true;
        };
        if (!found) return error.InvalidGltfTangent;
    } else if (uv_count != 0 and all_tangent and rendered.attributes.len < 64) {
        const tangents = try temp.alloc([4]f32, n);
        for (tangents, rendered.vertices) |*t, v| t.* = v.tangent;
        try set(a, &attributes, "TANGENT", try writer.floats(try flatten(temp, tangents), 4, "VEC4", false));
    }
    if (asset.color_attribute) |name| {
        const colors = for (rendered.attributes) |layer| {
            if (std.mem.eql(u8, layer.name, name)) {
                if (layer.data != .color4) return error.InvalidRenderColor;
                break layer.data.color4;
            }
        } else return error.UnknownRenderColor;
        const offset = writer.len;
        for (rendered.vertex_sources, 0..) |source, i| {
            const color = colors[if (rendered.remap != null) source else i];
            for (color) |x| {
                if (x < 0 or x > 1) return error.InvalidGltfColor;
                try writer.word(@bitCast(x));
            }
        }
        try set(a, &attributes, "COLOR_0", try writer.finish(offset, n * 16, n, 5126, "VEC4", null, 4, 34962));
    }
    return attributes;
}

// Keep transforms typed through serialization instead of building a JSON
// object tree for every bone. Field order is part of our deterministic output.
const OutputNode = struct {
    mesh: ?u32 = null,
    name: []const u8,
    skin: ?u32 = null,
    matrix: ?[16]f64 = null,
    translation: ?[3]f64 = null,
    rotation: ?[4]f64 = null,
    scale: ?[3]f64 = null,
    children: ?[]const u32 = null,
};

// Link influences in input order. GLB separates joints and weights, so walk
// the chains twice and keep just one padded VEC4 row live at a time.
fn packSkin(writer: *Writer, backing: A, rendered: Layout, attributes: *V) !void {
    const n = rendered.vertex_sources.len;
    const end = std.math.maxInt(u32);
    if (rendered.weights.len > end) return error.GltfTooLarge;
    const heads = try backing.alloc(u32, n);
    defer backing.free(heads);
    @memset(heads, end);
    const next = try backing.alloc(u32, rendered.weights.len);
    defer backing.free(next);
    var i = rendered.weights.len;
    while (i != 0) {
        i -= 1;
        const w = rendered.weights[i];
        if (w.weight == 0) continue;
        const vertex = if (rendered.remap) |map| map[w.vertex] else w.vertex;
        if (vertex == Layout.unused) continue;
        next[i] = heads[vertex];
        heads[vertex] = @intCast(i);
    }

    const joints = writer.len;
    for (heads) |head| {
        var ids: [4]u16 = @splat(0);
        var count: usize = 0;
        var sum: f64 = 0;
        var link = head;
        while (link != end) : (link = next[link]) {
            const w = rendered.weights[link];
            if (count == 4) return error.TooManyGltfInfluences;
            for (ids[0..count]) |id| if (id == w.group) return error.DuplicateInfluence;
            ids[count] = @intCast(w.group);
            count += 1;
            sum += w.weight;
        }
        if (count == 0) return error.UnweightedGltfVertex;
        if (@abs(sum - 1) > 2e-7 * @as(f64, @floatFromInt(count))) return error.UnnormalizedGltfWeights;
        if (writer.sink) |out| for (ids) |id| try out.writeInt(u16, id, .little);
    }
    writer.len += n * 8;
    try set(writer.a, attributes, "JOINTS_0", try writer.finish(joints, n * 8, n, 5123, "VEC4", null, 4, 34962));

    const weights = writer.len;
    if (writer.sink) |out| {
        for (heads) |head| {
            var link = head;
            for (0..4) |_| {
                const weight: f32 = if (link == end) 0 else rendered.weights[link].weight;
                try out.writeInt(u32, @bitCast(weight), .little);
                if (link != end) link = next[link];
            }
        }
    }
    writer.len += n * 16;
    try set(writer.a, attributes, "WEIGHTS_0", try writer.finish(weights, n * 16, n, 5126, "VEC4", null, 4, 34962));
}

// GLB orders the JSON before the data it describes. Plan the accessors
// without storing BIN, then replay the same packing order into the sink.
const Pass = enum { text, header, payload };
fn encodeAsset(backing: A, asset: Asset, implicit: bool, comptime pass: Pass, out: *std.Io.Writer, buffer: ?*std.Io.Writer.Allocating) !usize {
    if (asset.schema_version != 1) return error.UnsupportedSchema;
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    const a = arena.allocator();
    // Retire the render buffers and attribute packing scratch before writing
    // the JSON metadata.
    var scratch = std.heap.ArenaAllocator.init(backing);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const rendered = try Layout.init(a, temp, asset, implicit);
    if (rendered.indices.len == 0) return error.EmptyGltfMesh;
    var writer = Writer.init(a, switch (pass) {
        .text => &buffer.?.writer,
        .header => null,
        .payload => out,
    });
    var attributes = try packAttributes(&writer, backing, temp, asset, rendered);
    const joint_count = if (asset.skeleton) |sk| sk.parents.len else 0;
    if (joint_count > 65535) return error.InvalidGltfSkin;
    const nodes = try a.alloc(OutputNode, 1 + joint_count);
    nodes[0] = .{ .mesh = 0, .name = asset.node_name orelse asset.name };
    var skins = array(a);
    var scene_nodes = array(a);
    try append(a, &scene_nodes, @as(u32, 0));
    if (asset.skeleton) |skeleton| {
        if (skeleton.parents.len != asset.mesh.group_names.len or skeleton.rest_local.len != skeleton.parents.len or skeleton.parents.len == 0 or skeleton.parents.len > 65535) return error.InvalidGltfSkin;
        const world = try g.deform.worldTransforms(a, skeleton.parents, skeleton.rest_local);
        const inverse = try temp.alloc([16]f64, world.len);
        if (skeleton.inverse_bind) |binds| if (binds.len != world.len) return error.InvalidGltfSkin;
        for (world, 0..) |matrix, i| {
            const bind = if (skeleton.inverse_bind) |binds| binds[i] else try g.math.inverse(matrix);
            try g.math.validateAffine(bind);
            _ = try g.math.inverse(bind);
            inverse[i] = columnMajor(bind);
        }
        try packSkin(&writer, backing, rendered, &attributes);
        nodes[0].skin = 0;
        const animated_joints = try animatedTargets(temp, asset.animations, joint_count);
        const joints = try a.alloc(u32, joint_count);
        const children = try temp.alloc(std.ArrayList(u32), joint_count);
        @memset(children, .empty);
        // worldTransforms already checked the hierarchy. Append in node
        // order so sibling ordering is stable, including forward references.
        for (skeleton.parents, 0..) |parent, i| {
            joints[i] = @intCast(i + 1);
            if (parent) |id| try children[id].append(a, joints[i]) else try append(a, &scene_nodes, joints[i]);
        }
        for (skeleton.rest_local, nodes[1..], 0..) |matrix, *node, i| {
            try g.math.validateAffine(matrix);
            node.* = .{ .name = asset.mesh.group_names[i] };
            if (animated_joints[i]) {
                const trs = try jointTrs(matrix);
                node.translation = trs.translation;
                node.rotation = trs.rotation;
                node.scale = trs.scale;
            } else node.matrix = columnMajor(matrix);
            if (children[i].items.len != 0) node.children = children[i].items;
        }
        var skin = object(a);
        try set(a, &skin, "joints", joints);
        if (skeleton.root) |root_joint| {
            if (root_joint >= skeleton.parents.len or skeleton.parents[root_joint] != null) return error.InvalidGltfSkin;
            for (skeleton.parents, 0..) |parent, i| if (parent == null and i != root_joint) return error.InvalidGltfSkin;
            try set(a, &skin, "skeleton", root_joint + 1);
        }
        if (skeleton.name) |name| try set(a, &skin, "name", name);
        try set(a, &skin, "inverseBindMatrices", try writer.floats(try flatten(temp, inverse), 16, "MAT4", false));
        try skins.array.append(skin);
    } else {
        if (asset.mesh.weights.len != 0 or asset.mesh.group_names.len != 0) return error.MissingGltfSkin;
    }
    const animations = try encodeAnimations(&writer, asset);
    var targets = array(a);
    var target_names = array(a);
    var shape_contexts = array(a);
    var has_contexts = false;
    for (asset.shapes) |shape| {
        try g.morph.validateRange(asset.mesh.positions.len, shape.first_vertex, shape.deltas.len);

        var rows = MorphRows{ .sources = rendered.vertex_sources, .first = shape.first_vertex orelse 0, .deltas = shape.deltas };
        var target = object(a);
        try set(a, &target, "POSITION", try writer.morph(backing, rows, true));
        if (shape.normal_deltas) |delta| {
            if (delta.len != shape.deltas.len) return error.InvalidShapeSize;
            rows.deltas = delta;
            try set(a, &target, "NORMAL", try writer.morph(backing, rows, false));
        }
        try targets.array.append(target);
        try append(a, &target_names, shape.name);
        if (shape.context) |context| {
            try g.corrective.validateContext(context);
            const revision = shape.revision orelse return error.InvalidCorrectiveContext;
            try g.corrective.validateRevision(revision);
            try append(a, &shape_contexts, ShapeContext{ .context = context, .revision = revision });
            has_contexts = true;
        } else {
            if (shape.revision != null) return error.InvalidCorrectiveContext;
            try shape_contexts.array.append(.null);
        }
    }
    var primitives = array(a);
    for (rendered.draws) |draw| {
        var primitive = object(a);
        try primitive.object.put(a, "attributes", attributes);
        try set(a, &primitive, "indices", try writer.indices(rendered.indices[draw.first_index..][0..draw.index_count], rendered.remap));
        if (draw.material) |material| try set(a, &primitive, "material", material);
        try set(a, &primitive, "mode", @as(u32, 4));
        if (asset.shapes.len != 0) try primitive.object.put(a, "targets", targets);
        try primitives.array.append(primitive);
    }
    if (pass == .payload) return writer.len;
    const triangle_count = rendered.indices.len / 3;
    const faces = try a.dupe(u32, rendered.triangle_faces);
    const meta = .{
        .face_sets = FaceColumn(?u32){ .values = asset.mesh.face_sets, .fallback = null, .count = triangle_count, .faces = faces },
        .face_set_names = asset.mesh.face_set_names,
        .face_objects = FaceColumn(?u32){ .values = asset.mesh.face_objects, .fallback = null, .count = triangle_count, .faces = faces },
        .object_names = asset.mesh.object_names,
        .face_smooth = FaceColumn(bool){ .values = asset.mesh.face_smooth, .fallback = true, .count = triangle_count, .faces = faces },
    };
    // Keep mesh-sized arrays typed until the final JSON write. Boxing every
    // color component and triangle flag as a JSON value dominates large exports.
    const extras = .{
        .SCG_color_attribute = asset.color_attribute,
        .SCG_tangent_attribute = asset.tangent_attribute,
        .SCG_attributes = if (rendered.attributes.len != 0) AttributeLayers{ .layers = rendered.attributes, .order = if (rendered.remap != null) rendered.vertex_sources else null } else null,
        .targetNames = if (asset.shapes.len != 0) target_names else null,
        .SCG_shape_contexts = if (has_contexts) shape_contexts else null,
        .SCG_triangle_meta = meta,
    };
    _ = scratch.reset(.free_all);
    if (asset.shape_weights.len != 0 and asset.shape_weights.len != asset.shapes.len) return error.InvalidShapeSize;
    for (asset.shape_weights) |weight| if (!std.math.isFinite(weight)) return error.NonFiniteGltf;
    const mesh = .{ .name = asset.name, .primitives = primitives, .extras = extras, .weights = if (asset.shape_weights.len != 0) asset.shape_weights else null };
    var materials = array(a);
    for (asset.mesh.material_names) |name| try append(a, &materials, .{ .name = name });
    var scene = object(a);
    if (asset.scene_name) |name| try set(a, &scene, "name", name);
    try scene.object.put(a, "nodes", scene_nodes);
    var scenes = array(a);
    try scenes.array.append(scene);
    const uri: ?[]const u8 = if (pass != .text) null else blk: {
        const prefix = "data:application/octet-stream;base64,";
        const data = try a.alloc(u8, prefix.len + std.base64.standard.Encoder.calcSize(writer.len));
        @memcpy(data[0..prefix.len], prefix);
        _ = std.base64.standard.Encoder.encode(data[prefix.len..], buffer.?.written());
        break :blk data;
    };
    const root = .{
        .asset = .{ .version = "2.0", .generator = "Scoundrill native interchange v1" },
        .meshes = .{mesh},
        .nodes = nodes,
        .skins = if (skins.array.items.len != 0) skins else null,
        .materials = if (materials.array.items.len != 0) materials else null,
        .scenes = scenes,
        .scene = 0,
        .buffers = .{.{ .byteLength = writer.len, .uri = uri }},
        .bufferViews = writer.views,
        .accessors = writer.accessors,
        .animations = if (animations.array.items.len != 0) animations else null,
    };
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    if (pass == .text) {
        try std.json.Stringify.value(root, options, out);
        return writer.len;
    }
    var scratch_bytes: [8192]u8 = undefined;
    var counter = std.Io.Writer.Discarding.init(&scratch_bytes);
    try std.json.Stringify.value(root, options, &counter.writer);
    const size = std.math.cast(usize, counter.fullCount()) orelse return error.GltfTooLarge;
    const json_len = (try add(size, 3)) & ~@as(usize, 3);
    // All accessors use 32-bit words or complete VEC4 sets of u16.
    std.debug.assert(writer.len % 4 == 0);
    const total = try add(28, try add(json_len, writer.len));
    if (total > 128 * 1024 * 1024) return error.GltfTooLarge;
    if (buffer) |dest| try dest.ensureTotalCapacityPrecise(total);
    try out.writeAll("glTF");
    try out.writeInt(u32, 2, .little);
    try out.writeInt(u32, @intCast(total), .little);
    try out.writeInt(u32, @intCast(json_len), .little);
    try out.writeAll("JSON");
    try std.json.Stringify.value(root, options, out);
    try out.splatByteAll(' ', json_len - size);
    try out.writeInt(u32, @intCast(writer.len), .little);
    try out.writeAll("BIN\x00");
    return writer.len;
}
fn add(x: usize, y: usize) !usize {
    return std.math.add(usize, x, y) catch error.InvalidGltfBounds;
}
fn mul(x: usize, y: usize) !usize {
    return std.math.mul(usize, x, y) catch error.InvalidGltfBounds;
}
const Reader = struct {
    a: A,
    doc: Document,
    bytes: []const u8,
    const Span = struct { offset: usize, stride: usize, count: usize, component: u32 };
    fn span(self: Reader, index: usize, components: usize, kind: []const u8) !Span {
        if (index >= self.doc.accessors.len) return error.InvalidGltfAccessor;
        const accessor = self.doc.accessors[index];
        if (!std.mem.eql(u8, accessor.type, kind) or accessor.normalized or accessor.count == 0 or accessor.count > 10000000 or accessor.sparse != null or accessor.bufferView == null or accessor.bufferView.? >= self.doc.bufferViews.len) return error.UnsupportedGltfAccessor;
        const size: usize = switch (accessor.componentType) {
            5121 => 1,
            5123 => 2,
            5125, 5126 => 4,
            else => return error.UnsupportedGltfAccessor,
        };
        const view = self.doc.bufferViews[accessor.bufferView.?];
        if (view.buffer != 0) return error.UnsupportedGltfBuffer;
        const element = try mul(size, components);
        const stride = view.byteStride orelse element;
        if (stride < element or (view.byteStride != null and (stride < 4 or stride > 252 or stride % 4 != 0)) or accessor.byteOffset % size != 0 or view.byteOffset % size != 0) return error.InvalidGltfBounds;
        if (try add(view.byteOffset, view.byteLength) > self.bytes.len or try add(accessor.byteOffset, try add(try mul(accessor.count - 1, stride), element)) > view.byteLength) return error.InvalidGltfBounds;
        return .{ .offset = try add(view.byteOffset, accessor.byteOffset), .stride = stride, .count = accessor.count, .component = accessor.componentType };
    }
    fn packedView(self: Reader, id: usize, offset: usize, length: usize) ![]const u8 {
        if (id >= self.doc.bufferViews.len) return error.InvalidGltfBounds;
        const v = self.doc.bufferViews[id];
        if (v.byteStride != null or v.target != null or offset % 4 != 0 or v.byteOffset % 4 != 0 or try add(offset, length) > v.byteLength) return error.InvalidGltfBounds;
        return self.bytes[v.byteOffset + offset ..][0..length];
    }
    // Closed sparse profile: zero base, packed u32 indices and float triples.
    fn sparseRows(self: Reader, acc: Accessor, out: ?[]g.Vec3) !void {
        const sp = acc.sparse.?;
        if (acc.bufferView != null or acc.byteOffset != 0 or acc.normalized or acc.componentType != 5126 or !std.mem.eql(u8, acc.type, "VEC3") or acc.count > 10000000 or sp.indices.componentType != 5125 or sp.count == 0 or sp.count > acc.count) return error.UnsupportedGltfAccessor;
        const ids = try self.packedView(sp.indices.bufferView, sp.indices.byteOffset, sp.count * 4);
        const data = try self.packedView(sp.values.bufferView, sp.values.byteOffset, sp.count * 12);
        var prev: u32 = 0;
        for (0..sp.count) |i| {
            const id = std.mem.readInt(u32, ids[i * 4 ..][0..4], .little);
            if (id >= acc.count or (i != 0 and id <= prev)) return error.InvalidGltfAccessor;
            prev = id;
            for (0..3) |j| {
                const x: f32 = @bitCast(std.mem.readInt(u32, data[i * 12 + j * 4 ..][0..4], .little));
                if (!std.math.isFinite(x)) return error.NonFiniteGltf;
                if (out) |rows| rows[id][j] = x;
            }
        }
    }
    fn morph(self: Reader, id: usize, n: usize) ![]g.Vec3 {
        if (id >= self.doc.accessors.len) return error.InvalidGltfAccessor;
        const acc = self.doc.accessors[id];
        if (acc.count != n) return error.InvalidShapeSize;
        if (acc.sparse == null) return unflatten(3, self.a, try self.floats(id, 3, "VEC3"));
        const rows = try self.a.alloc(g.Vec3, n);
        @memset(rows, @splat(0));
        try self.sparseRows(acc, rows);
        return rows;
    }
    fn floats(self: Reader, index: usize, components: usize, kind: []const u8) ![]f32 {
        const s = try self.span(index, components, kind);
        if (s.component != 5126) return error.UnsupportedGltfAccessor;
        const out = try self.a.alloc(f32, try mul(s.count, components));
        for (0..s.count) |i| for (0..components) |j| {
            const offset = s.offset + i * s.stride + j * 4;
            const x: f32 = @bitCast(std.mem.readInt(u32, self.bytes[offset..][0..4], .little));
            if (!std.math.isFinite(x)) return error.NonFiniteGltf;
            out[i * components + j] = x;
        };
        return out;
    }
    fn uints(self: Reader, index: usize, components: usize, kind: []const u8) ![]u32 {
        const s = try self.span(index, components, kind);
        const size: usize = switch (s.component) {
            5121 => 1,
            5123 => 2,
            5125 => 4,
            else => return error.UnsupportedGltfAccessor,
        };
        const out = try self.a.alloc(u32, try mul(s.count, components));
        for (0..s.count) |i| for (0..components) |j| {
            const offset = s.offset + i * s.stride + j * size;
            out[i * components + j] = switch (size) {
                1 => self.bytes[offset],
                2 => std.mem.readInt(u16, self.bytes[offset..][0..2], .little),
                4 => std.mem.readInt(u32, self.bytes[offset..][0..4], .little),
                else => unreachable,
            };
        };
        return out;
    }
};
fn unflatten(comptime n: usize, a: A, flat: []const f32) ![][n]f32 {
    if (flat.len % n != 0) return error.InvalidGltfAccessor;
    const out = try a.alloc([n]f32, flat.len / n);
    for (out, 0..) |*row, i| @memcpy(row, flat[i * n ..][0..n]);
    return out;
}
fn nodeMatrix(node: Node) !g.math.Mat4 {
    if (node.matrix) |matrix| {
        if (node.translation != null or node.rotation != null or node.scale != null) return error.UnsupportedGltfNode;
        return fromColumns(matrix);
    }
    const input_rotation = node.rotation orelse .{ 0, 0, 0, 1 };
    var squared: f64 = 0;
    for (input_rotation) |x| squared += x * x;
    if (!std.math.isFinite(squared) or @abs(squared - 1) > 1e-5) return error.InvalidGltfQuaternion;
    return g.animation.matrix(.{ .rotation = input_rotation, .translation = node.translation orelse .{ 0, 0, 0 }, .scale = node.scale orelse .{ 1, 1, 1 } });
}
fn positionBounds(reader: Reader, index: usize, points: []const g.Vec3) !void {
    const accessor = reader.doc.accessors[index];
    const low = accessor.min orelse return error.InvalidGltfBounds;
    const high = accessor.max orelse return error.InvalidGltfBounds;
    if (low.len != 3 or high.len != 3) return error.InvalidGltfBounds;
    for (0..3) |axis| {
        var minimum: f32 = std.math.inf(f32);
        var maximum: f32 = -std.math.inf(f32);
        for (points) |point| {
            minimum = @min(minimum, point[axis]);
            maximum = @max(maximum, point[axis]);
        }
        if (!std.math.isFinite(low[axis]) or !std.math.isFinite(high[axis]) or @as(f32, @floatCast(low[axis])) != minimum or @as(f32, @floatCast(high[axis])) != maximum) return error.InvalidGltfBounds;
    }
}
fn channelName(a: A, layers: []const g.attributes.Layer, base: []const u8) ![]const u8 {
    var candidate = base;
    var index: usize = 0;
    while (true) {
        var found = false;
        for (layers) |layer| if (std.mem.eql(u8, layer.name, candidate)) {
            found = true;
            break;
        };
        if (!found) return candidate;
        index += 1;
        candidate = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, index });
    }
}
fn standardLayer(a: A, layers: *std.ArrayList(g.attributes.Layer), name: []const u8, data: []const [4]f32) !void {
    for (layers.items) |layer| if (std.mem.eql(u8, layer.name, name)) {
        if (layer.domain != .point or layer.data != .color4 or !std.mem.eql(u8, std.mem.sliceAsBytes(layer.data.color4), std.mem.sliceAsBytes(data))) return error.InvalidGltfMetadata;
        return;
    };
    try layers.append(a, .{ .name = name, .domain = .point, .data = .{ .color4 = data } });
}
pub fn decode(backing: A, input: []const u8) !Owned {
    if (input.len > 128 * 1024 * 1024) return error.GltfTooLarge;
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    var json = input;
    var bin: ?[]const u8 = null;
    if (input.len >= 4 and std.mem.eql(u8, input[0..4], "glTF")) {
        if (input.len < 20 or std.mem.readInt(u32, input[4..8], .little) != 2 or std.mem.readInt(u32, input[8..12], .little) != input.len) return error.InvalidGlb;
        const length = std.mem.readInt(u32, input[12..16], .little);
        const end = try add(20, length);
        if (end > input.len or length % 4 != 0 or !std.mem.eql(u8, input[16..20], "JSON")) return error.InvalidGlb;
        json = input[20..end];
        if (end < input.len) {
            if (input.len - end < 8 or !std.mem.eql(u8, input[end + 4 .. end + 8], "BIN\x00")) return error.InvalidGlb;
            const size = std.mem.readInt(u32, input[end..][0..4], .little);
            if (size % 4 != 0 or try add(end + 8, size) != input.len) return error.InvalidGlb;
            bin = input[end + 8 ..];
        }
    }
    const doc = try std.json.parseFromSliceLeaky(Document, a, json, .{ .allocate = .alloc_always });
    var mesh_node_id: ?usize = null;
    for (doc.nodes, 0..) |node, i| if (node.mesh != null) {
        if (mesh_node_id != null or node.mesh.? != 0) return error.UnsupportedGltfProfile;
        mesh_node_id = i;
    };
    const mesh_index = mesh_node_id orelse return error.UnsupportedGltfProfile;
    if (!std.mem.eql(u8, doc.asset.version, "2.0") or doc.buffers.len != 1 or doc.meshes.len != 1 or doc.scenes.len != 1 or doc.scene != 0 or doc.nodes.len == 0 or doc.nodes[mesh_index].mesh != 0 or !std.meta.eql(try nodeMatrix(doc.nodes[mesh_index]), g.math.identity) or doc.nodes[mesh_index].children.len != 0) return error.UnsupportedGltfProfile;
    if (doc.asset.minVersion) |version| if (!std.mem.eql(u8, version, "2.0")) return error.UnsupportedGltfProfile;
    const buffer = doc.buffers[0];
    var bytes: []const u8 = undefined;
    if (buffer.uri) |uri| {
        if (bin != null) return error.UnsupportedGltfBuffer;
        const prefix = "data:application/octet-stream;base64,";
        if (!std.mem.startsWith(u8, uri, prefix)) return error.UnsupportedGltfBuffer;
        const encoded = uri[prefix.len..];
        const size = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
        if (size > 128 * 1024 * 1024) return error.GltfTooLarge;
        const decoded = try a.alloc(u8, size);
        try std.base64.standard.Decoder.decode(decoded, encoded);
        bytes = decoded;
    } else {
        bytes = bin orelse return error.UnsupportedGltfBuffer;
    }
    if (buffer.byteLength > bytes.len or bytes.len - buffer.byteLength > 3) return error.InvalidGltfBounds;
    bytes = bytes[0..buffer.byteLength];
    const reader = Reader{ .a = a, .doc = doc, .bytes = bytes };
    for (doc.bufferViews) |view| {
        if (view.buffer != 0 or try add(view.byteOffset, view.byteLength) > bytes.len) return error.InvalidGltfBounds;
        if (view.target) |target| if (target != 34962 and target != 34963) return error.UnsupportedGltfProfile;
    }
    for (doc.accessors, 0..) |accessor, i| {
        const components: usize = if (std.mem.eql(u8, accessor.type, "SCALAR")) 1 else if (std.mem.eql(u8, accessor.type, "VEC2")) 2 else if (std.mem.eql(u8, accessor.type, "VEC3")) 3 else if (std.mem.eql(u8, accessor.type, "VEC4")) 4 else if (std.mem.eql(u8, accessor.type, "MAT4")) 16 else return error.UnsupportedGltfAccessor;
        if (accessor.sparse != null) try reader.sparseRows(accessor, null) else _ = try reader.span(i, components, accessor.type);
    }
    const model = doc.meshes[0];
    if (model.primitives.len == 0) return error.UnsupportedGltfProfile;
    const first = model.primitives[0];
    const attr = first.attributes;
    if (model.weights.len != 0 and model.weights.len != first.targets.len) return error.InvalidShapeSize;
    for (model.weights) |weight| if (!std.math.isFinite(weight)) return error.NonFiniteGltf;
    const positions = try unflatten(3, a, try reader.floats(attr.POSITION, 3, "VEC3"));
    const n = positions.len;
    try positionBounds(reader, attr.POSITION, positions);
    const normals: []const g.Vec3 = if (attr.NORMAL) |id| try unflatten(3, a, try reader.floats(id, 3, "VEC3")) else &.{};
    if (normals.len != 0 and normals.len != n) return error.InvalidGltfAccessor;
    const uvs: []const g.Vec2 = if (attr.TEXCOORD_0) |id| try unflatten(2, a, try reader.floats(id, 2, "VEC2")) else &.{};
    if (uvs.len != 0 and uvs.len != n) return error.InvalidGltfAccessor;
    var layers: std.ArrayList(g.attributes.Layer) = .empty;
    try layers.appendSlice(a, model.extras.SCG_attributes);
    for (layers.items) |layer| if (layer.domain != .point) return error.UnsupportedGltfProfile;
    for (normals) |normal| {
        var length: f64 = 0;
        for (normal) |x| length += @as(f64, x) * x;
        if (@abs(length - 1) > 1e-5) return error.InvalidGltfNormal;
    }
    if (attr.TANGENT != null and attr.NORMAL == null) return error.InvalidGltfTangent;
    var tangent_name: ?[]const u8 = null;
    if (attr.TANGENT) |id| {
        const data = try unflatten(4, a, try reader.floats(id, 4, "VEC4"));
        if (data.len != n) return error.InvalidGltfAccessor;
        for (data, 0..) |t, i| {
            if (t[3] != 1 and t[3] != -1) return error.InvalidGltfTangent;
            var length: f64 = 0;
            var dot: f64 = 0;
            for (0..3) |axis| {
                length += @as(f64, t[axis]) * t[axis];
                if (normals.len != 0) dot += @as(f64, t[axis]) * normals[i][axis];
            }
            if (@abs(length - 1) > 1e-5 or @abs(dot) > 1e-5) return error.InvalidGltfTangent;
        }
        tangent_name = model.extras.SCG_tangent_attribute orelse try channelName(a, layers.items, "gltf-tangent");
        try standardLayer(a, &layers, tangent_name.?, data);
    } else if (model.extras.SCG_tangent_attribute != null) return error.InvalidGltfTangent;
    var color_name: ?[]const u8 = null;
    if (attr.COLOR_0) |id| {
        const colors = try unflatten(4, a, try reader.floats(id, 4, "VEC4"));
        if (colors.len != n) return error.InvalidGltfAccessor;
        for (colors) |color| for (color) |x| {
            if (x < 0 or x > 1) return error.InvalidGltfColor;
        };
        color_name = model.extras.SCG_color_attribute orelse try channelName(a, layers.items, "gltf-color");
        try standardLayer(a, &layers, color_name.?, colors);
    }
    if (attr.COLOR_0 == null and model.extras.SCG_color_attribute != null) return error.InvalidGltfColor;
    var corners: std.ArrayList(u32) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    var materials: std.ArrayList(?u32) = .empty;
    try offsets.append(a, 0);
    for (model.primitives) |primitive| {
        if (primitive.mode != 4 or !std.meta.eql(primitive.attributes, attr) or primitive.targets.len != first.targets.len) return error.UnsupportedGltfProfile;
        for (primitive.targets, first.targets) |x, y| if (!std.meta.eql(x, y)) return error.UnsupportedGltfProfile;
        if (primitive.material) |id| if (id >= doc.materials.len) return error.InvalidFaceAttributeIndex;
        if (primitive.indices) |id| {
            const indices = try reader.uints(id, 1, "SCALAR");
            try corners.appendSlice(a, indices);
        } else {
            for (0..n) |i| try corners.append(a, @intCast(i));
        }
        const count = corners.items.len - offsets.items[offsets.items.len - 1];
        if (count == 0 or count % 3 != 0) return error.InvalidGltfTriangles;
        for (0..count / 3) |_| {
            try offsets.append(a, @intCast(offsets.items[offsets.items.len - 1] + 3));
            try materials.append(a, primitive.material);
        }
    }
    const material_names = try a.alloc([]const u8, doc.materials.len);
    for (doc.materials, material_names) |material, *name| name.* = material.name;
    const cuvs = try a.alloc(?u32, if (uvs.len == 0) 0 else corners.items.len);
    const cnormals = try a.alloc(?u32, if (normals.len == 0) 0 else corners.items.len);
    for (corners.items) |id| if (id >= n) return error.InvalidVertexIndex;
    for (cuvs, corners.items[0..cuvs.len]) |*id, vertex| id.* = vertex;
    for (cnormals, corners.items[0..cnormals.len]) |*id, vertex| id.* = vertex;
    var skeleton: ?Skeleton = null;
    var group_names: []const []const u8 = &.{};
    var weights: std.ArrayList(g.Influence) = .empty;
    if (doc.nodes[mesh_index].skin) |skin_id| {
        if (skin_id != 0 or doc.skins.len != 1 or attr.JOINTS_0 == null or attr.WEIGHTS_0 == null) return error.InvalidGltfSkin;
        const skin = doc.skins[0];

        if (skin.joints.len == 0 or skin.joints.len > 65535 or doc.nodes.len != skin.joints.len + 1) return error.InvalidGltfSkin;
        const lookup = try a.alloc(?u32, doc.nodes.len);
        @memset(lookup, null);
        const names = try a.alloc([]const u8, skin.joints.len);
        const parents = try a.alloc(?u32, names.len);
        @memset(parents, null);
        const rest = try a.alloc(g.math.Mat4, names.len);
        for (skin.joints, 0..) |node_id, i| {
            if (node_id == mesh_index or node_id >= lookup.len or lookup[node_id] != null or doc.nodes[node_id].mesh != null or doc.nodes[node_id].skin != null) return error.InvalidGltfSkin;
            lookup[node_id] = @intCast(i);
            names[i] = doc.nodes[node_id].name orelse return error.InvalidGltfSkin;
            rest[i] = try nodeMatrix(doc.nodes[node_id]);
        }
        for (skin.joints, 0..) |node_id, i| for (doc.nodes[node_id].children) |child| {
            if (child >= lookup.len or lookup[child] == null) return error.InvalidGltfSkin;
            const child_id = lookup[child].?;
            if (parents[child_id] != null) return error.InvalidGltfSkin;
            parents[child_id] = @intCast(i);
        };
        _ = try g.deform.worldTransforms(a, parents, rest);
        var root_joint: ?u32 = null;
        if (skin.skeleton) |root_node| {
            if (root_node >= lookup.len or lookup[root_node] == null) return error.InvalidGltfSkin;
            root_joint = lookup[root_node].?;
            if (parents[root_joint.?] != null) return error.InvalidGltfSkin;
            for (parents, 0..) |parent, i| if (parent == null and i != root_joint.?) return error.InvalidGltfSkin;
        }
        var inverse: ?[]const g.math.Mat4 = null;
        if (skin.inverseBindMatrices) |id| {
            const flat = try reader.floats(id, 16, "MAT4");
            if (flat.len != names.len * 16) return error.InvalidGltfSkin;
            const matrices = try a.alloc(g.math.Mat4, names.len);
            for (matrices, 0..) |*matrix, i| {
                var columns: [16]f64 = undefined;
                for (&columns, 0..) |*x, j| x.* = flat[i * 16 + j];
                matrix.* = try fromColumns(columns);
                _ = try g.math.inverse(matrix.*);
            }
            inverse = matrices;
        }
        if ((try reader.span(attr.JOINTS_0.?, 4, "VEC4")).component == 5125) return error.UnsupportedGltfAccessor;
        if (inverse == null) {
            const identities = try a.alloc(g.math.Mat4, names.len);
            @memset(identities, g.math.identity);
            inverse = identities;
        }
        const joint_values = try reader.uints(attr.JOINTS_0.?, 4, "VEC4");
        const weight_values = try reader.floats(attr.WEIGHTS_0.?, 4, "VEC4");
        if (joint_values.len != n * 4 or weight_values.len != n * 4) return error.InvalidGltfSkin;
        for (0..n) |i| {
            var sum: f64 = 0;
            var positive: u32 = 0;
            for (0..4) |j| {
                const w = weight_values[i * 4 + j];
                const joint = joint_values[i * 4 + j];
                if (joint >= names.len or w < 0 or w > 1) return error.InvalidWeight;
                sum += w;
                if (w > 0) {
                    positive += 1;
                    for (0..j) |k| if (joint_values[i * 4 + k] == joint and weight_values[i * 4 + k] > 0) return error.DuplicateInfluence;
                    try weights.append(a, .{ .vertex = @intCast(i), .group = joint, .weight = w });
                }
            }
            if (positive == 0) return error.UnweightedGltfVertex;
            if (@abs(sum - 1) > 2e-7 * @as(f64, @floatFromInt(positive))) return error.UnnormalizedGltfWeights;
        }
        skeleton = .{ .parents = parents, .rest_local = rest, .inverse_bind = inverse, .root = root_joint, .name = skin.name };
        group_names = names;
    } else if (doc.skins.len != 0 or doc.nodes.len != 1 or attr.JOINTS_0 != null or attr.WEIGHTS_0 != null) return error.InvalidGltfSkin;
    const visited = try a.alloc(bool, doc.nodes.len);
    @memset(visited, false);
    for (doc.scenes[0].nodes) |root| {
        if (root >= visited.len or visited[root]) return error.InvalidGltfScene;
        if (root != mesh_index) {
            const sk = skeleton orelse return error.InvalidGltfScene;
            const joints = doc.skins[0].joints;
            var found = false;
            for (joints, 0..) |id, i| if (id == root) {
                if (sk.parents[i] != null) return error.InvalidGltfScene;
                found = true;
            };
            if (!found) return error.InvalidGltfScene;
        }
        visited[root] = true;
    }
    if (!visited[mesh_index]) return error.InvalidGltfScene;
    if (skeleton) |sk| for (sk.parents, 0..) |parent, i| if (parent == null and !visited[doc.skins[0].joints[i]]) return error.InvalidGltfScene;
    var mesh = g.Mesh{ .positions = positions, .face_offsets = offsets.items, .corner_vertices = corners.items, .uv_coordinates = uvs, .corner_uvs = cuvs, .normal_coordinates = normals, .corner_normals = cnormals, .material_names = material_names, .face_materials = materials.items, .group_names = group_names, .weights = weights.items, .attributes = layers.items };
    if (normals.len == 0) {
        const flat = try a.alloc(bool, mesh.faceCount());
        @memset(flat, false);
        mesh.face_smooth = flat;
    }
    if (model.extras.SCG_triangle_meta) |meta| {
        if (normals.len == 0) for (meta.face_smooth) |flag| {
            if (flag) return error.InvalidGltfMetadata;
        };
        mesh.face_sets = meta.face_sets;
        mesh.face_set_names = meta.face_set_names;
        mesh.face_objects = meta.face_objects;
        mesh.object_names = meta.object_names;
        mesh.face_smooth = meta.face_smooth;
    }
    try mesh.validate();
    const shapes = try a.alloc(Shape, first.targets.len);
    if (model.extras.targetNames.len != 0 and model.extras.targetNames.len != shapes.len) return error.InvalidShapeSize;
    if (model.extras.SCG_shape_contexts.len != 0 and model.extras.SCG_shape_contexts.len != shapes.len) return error.InvalidShapeSize;
    for (first.targets, shapes, 0..) |target, *shape, i| {
        const deltas = try reader.morph(target.POSITION, n);
        if (target.NORMAL != null and attr.NORMAL == null) return error.InvalidGltfNormal;
        if (deltas.len != n) return error.InvalidShapeSize;
        try positionBounds(reader, target.POSITION, deltas);
        const metadata = if (model.extras.SCG_shape_contexts.len == 0) null else model.extras.SCG_shape_contexts[i];
        if (metadata) |data| {
            try g.corrective.validateContext(data.context);
            try g.corrective.validateRevision(data.revision);
        }
        shape.* = .{ .context = if (metadata) |data| data.context else null, .revision = if (metadata) |data| data.revision else null, .name = if (model.extras.targetNames.len != 0) model.extras.targetNames[i] else try std.fmt.allocPrint(a, "target-{d}", .{i}), .deltas = deltas, .normal_deltas = if (target.NORMAL) |id| try reader.morph(id, n) else null };
    }
    const animations = try decodeAnimations(reader, mesh_index, shapes.len);
    return .{ .arena = arena, .asset = .{ .mesh = mesh, .shapes = shapes, .skeleton = skeleton, .name = model.name orelse doc.nodes[mesh_index].name orelse "mesh", .node_name = doc.nodes[mesh_index].name, .scene_name = doc.scenes[0].name, .shape_weights = model.weights, .color_attribute = color_name, .tangent_attribute = tangent_name, .animations = animations } };
}
fn animationAccessor(reader: Reader, index: usize, components: usize, kind: []const u8) ![]f32 {
    const values = try reader.floats(index, components, kind);
    const view = reader.doc.bufferViews[reader.doc.accessors[index].bufferView.?];
    if (view.target != null or view.byteStride != null) return error.InvalidGltfAnimation;
    return values;
}

fn jointForNode(joints: []const usize, node: usize) !u32 {
    for (joints, 0..) |id, i| if (id == node) return @intCast(i);
    return error.InvalidGltfAnimation;
}

fn decodeAnimations(reader: Reader, mesh_index: usize, shape_count: usize) ![]const Animation {
    const a = reader.a;
    const doc = reader.doc;
    const joints: []const usize = if (doc.skins.len == 0) &.{} else doc.skins[0].joints;
    const result = try a.alloc(Animation, doc.animations.len);
    const rotations = try a.alloc(bool, joints.len);
    const scales = try a.alloc(bool, rotations.len);
    const translations = try a.alloc(bool, joints.len);
    for (doc.animations, result) |animation, *output| {
        if (animation.channels.len == 0 or animation.samplers.len == 0) return error.EmptyGltfAnimation;
        @memset(rotations, false);
        @memset(translations, false);
        @memset(scales, false);
        var weights_seen = false;
        var channels: std.ArrayList(Channel) = .empty;
        for (animation.channels) |channel| {
            if (channel.sampler >= animation.samplers.len or channel.target.node >= doc.nodes.len) return error.InvalidGltfAnimation;
            if (doc.nodes[channel.target.node].matrix != null) return error.InvalidGltfAnimation;
            const sampler = animation.samplers[channel.sampler];
            if (!std.mem.eql(u8, sampler.interpolation orelse "LINEAR", "LINEAR")) return error.UnsupportedGltfProfile;
            const times = try animationAccessor(reader, sampler.input, 1, "SCALAR");
            const accessor = doc.accessors[sampler.input];
            const low = accessor.min orelse return error.InvalidGltfAnimation;
            const high = accessor.max orelse return error.InvalidGltfAnimation;
            if (low.len != 1 or high.len != 1 or @as(f32, @floatCast(low[0])) != times[0] or
                @as(f32, @floatCast(high[0])) != times[times.len - 1] or times[0] < 0) return error.InvalidGltfAnimation;
            for (times[1..], times[0 .. times.len - 1]) |time, previous| {
                if (time <= previous) return error.InvalidGltfAnimation;
            }
            if (std.mem.eql(u8, channel.target.path, "rotation")) {
                const joint = try jointForNode(joints, channel.target.node);
                if (rotations[joint]) return error.InvalidGltfAnimation;
                rotations[joint] = true;
                const values = try animationAccessor(reader, sampler.output, 4, "VEC4");
                if (values.len != try mul(times.len, 4)) return error.InvalidGltfAnimation;
                const keys = try a.alloc(ChannelKey, times.len);
                for (times, keys, 0..) |seconds, *key, i| {
                    const v = values[i * 4 ..][0..4];
                    const quat: [4]f64 = .{ v[0], v[1], v[2], v[3] };
                    try validateQuaternion(quat);
                    key.* = .{ .seconds = seconds, .rotation = quat };
                }
                try channels.append(a, .{ .target = joint, .kind = .rotation, .keys = keys });
            } else if (std.mem.eql(u8, channel.target.path, "translation") or std.mem.eql(u8, channel.target.path, "scale")) {
                const scaling = std.mem.eql(u8, channel.target.path, "scale");
                const used = if (scaling) scales else translations;
                const joint = try jointForNode(joints, channel.target.node);
                if (used[joint]) return error.InvalidGltfAnimation;
                used[joint] = true;
                const values = try animationAccessor(reader, sampler.output, 3, "VEC3");
                if (values.len != try mul(times.len, 3)) return error.InvalidGltfAnimation;
                const keys = try a.alloc(ChannelKey, times.len);
                for (times, keys, 0..) |seconds, *key, i| {
                    key.* = .{ .seconds = seconds };
                    const v = values[i * 3 ..][0..3].*;
                    if (scaling) key.scale = v else key.translation = v;
                }
                try channels.append(a, .{ .target = joint, .kind = if (scaling) .scale else .translation, .keys = keys });
            } else if (std.mem.eql(u8, channel.target.path, "weights")) {
                if (channel.target.node != mesh_index or weights_seen or shape_count == 0) return error.InvalidGltfAnimation;
                weights_seen = true;
                const values = try animationAccessor(reader, sampler.output, 1, "SCALAR");
                if (values.len != try mul(times.len, shape_count)) return error.InvalidGltfAnimation;
                for (0..shape_count) |slot| {
                    const keys = try a.alloc(ChannelKey, times.len);
                    for (times, keys, 0..) |seconds, *key, i| {
                        key.* = .{ .seconds = seconds, .weight = values[i * shape_count + slot] };
                    }
                    try channels.append(a, .{ .target = 0, .kind = .weights, .slot = @intCast(slot), .keys = keys });
                }
            } else return error.UnsupportedGltfProfile;
        }
        output.* = .{ .name = animation.name, .channels = channels.items };
    }
    return result;
}

/// Serialize the same profile as GLB2 with JSON/BIN chunks and four-byte padding.
pub fn encodeGlb(a: A, asset: Asset) ![]u8 {
    return ownedGlb(a, asset, false);
}

/// Single-index triangles with one normal per point and no UV or material seams.
/// Normal indices are implicitly identical to corner_vertices.
pub fn encodeIndexedGlb(a: A, asset: Asset) ![]u8 {
    return ownedGlb(a, asset, true);
}

fn ownedGlb(a: A, asset: Asset, implicit: bool) ![]u8 {
    var dest = std.Io.Writer.Allocating.init(a);
    defer dest.deinit();
    streamGlb(a, asset, implicit, &dest.writer, &dest) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return dest.toOwnedSlice();
}

/// Forward-only GLB output. The caller flushes and discards partial output on error.
pub fn writeGlb(a: A, asset: Asset, out: *std.Io.Writer) !void {
    try streamGlb(a, asset, false, out, null);
}

/// Same input contract as encodeIndexedGlb, with caller-owned output.
pub fn writeIndexedGlb(a: A, asset: Asset, out: *std.Io.Writer) !void {
    try streamGlb(a, asset, true, out, null);
}

fn streamGlb(a: A, asset: Asset, implicit: bool, out: *std.Io.Writer, dest: ?*std.Io.Writer.Allocating) !void {
    const expected = try encodeAsset(a, asset, implicit, .header, out, dest);
    const actual = try encodeAsset(a, asset, implicit, .payload, out, null);
    if (expected != actual) return error.InvalidGltfBounds;
}

const fixture = Asset{ .mesh = .{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, .face_offsets = &.{ 0, 3 }, .corner_vertices = &.{ 0, 1, 2 }, .uv_coordinates = &.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } }, .corner_uvs = &.{ 0, 1, 2 }, .group_names = &.{"root"}, .weights = &.{ .{ .vertex = 0, .group = 0, .weight = 1 }, .{ .vertex = 1, .group = 0, .weight = 1 }, .{ .vertex = 2, .group = 0, .weight = 1 } }, .attributes = &.{.{ .name = "paint", .domain = .point, .data = .{ .color4 = &.{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } } } }} }, .color_attribute = "paint", .skeleton = .{ .parents = &.{null}, .rest_local = &.{g.math.identity}, .root = 0, .name = "test-skin" }, .shapes = &.{.{ .name = "raise", .context = .{ .identity = "A", .pose = "bend" }, .revision = 3, .deltas = &.{ .{ 0, 0, 0.2 }, .{ 0, 0, 0.2 }, .{ 0, 0, 0.2 } } }} };
fn allocationExercise(a: A) !void {
    const encoded = try encode(a, fixture);
    defer a.free(encoded);
    var imported = try decode(a, encoded);
    defer imported.deinit();
    try std.testing.expectEqual(@as(usize, 3), imported.asset.mesh.positions.len);
    try std.testing.expectEqual(@as(usize, 3), imported.asset.mesh.weights.len);
    try std.testing.expectEqual(@as(usize, 1), imported.asset.shapes.len);
    try std.testing.expectEqualStrings("paint", imported.asset.color_attribute.?);
    const glb = try encodeGlb(a, imported.asset);
    defer a.free(glb);
    var roundtrip = try decode(a, glb);
    defer roundtrip.deinit();
    try std.testing.expectEqualSlices(g.Vec3, fixture.mesh.positions, roundtrip.asset.mesh.positions);
    try std.testing.expectEqual(@as(usize, 2), roundtrip.asset.mesh.attributes.len);
    var converted = try convertCoordinates(a, roundtrip.asset, .{ .axes = .{ -1, 2, 3 }, .units = 0.1 });
    defer converted.deinit();
    const posed = try evaluate(a, roundtrip.asset, &.{}, &.{0.5});
    defer a.free(posed);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), posed[0][2], 1e-6);
    const converted_bytes = try encode(a, converted.asset);
    defer a.free(converted_bytes);
}
test "native glTF and GLB skin morph color tangent round trips own all data" {
    try allocationExercise(std.testing.allocator);
}
test "animated GLB preserves clips, local rotations and the union of eight shape tracks" {
    const a = std.testing.allocator;
    var asset = fixture;
    var shapes: [8]Shape = @splat(fixture.shapes[0]);
    for (&shapes, [_][]const u8{ "zero", "one", "two", "three", "four", "five", "six", "seven" }) |*shape, name| shape.name = name;
    asset.shapes = &shapes;
    asset.shape_weights = &.{ 0, 0, 0.25, 0, 0, 0, 0, 0 };
    const rest = g.math.mul(try g.math.translation(.{ 2, 3, 4 }), try g.math.rotation(.{ 1, 1, 1 }, 2.2));
    asset.skeleton.?.rest_local = &.{rest};
    const rotation = Channel{ .target = 0, .kind = .rotation, .keys = &.{
        .{ .seconds = 0, .rotation = g.math.rotationQuaternion(rest) },
        .{ .seconds = 1, .rotation = .{ 0, 0, 1, 0 } },
    } };
    asset.animations = &.{
        .{ .name = "mixed", .channels = &.{
            rotation,
            .{ .target = 0, .slot = 0, .kind = .weights, .keys = &.{ .{ .seconds = 0, .weight = 0 }, .{ .seconds = 1, .weight = 1 } } },
            .{ .target = 0, .slot = 7, .kind = .weights, .keys = &.{ .{ .seconds = 0.5, .weight = 0.5 }, .{ .seconds = 1, .weight = 0 } } },
        } },
        .{ .name = "joint transform", .channels = &.{
            rotation,
            .{ .target = 0, .kind = .translation, .keys = &.{
                .{ .seconds = 0, .translation = .{ 2, 3, 4 } },
                .{ .seconds = 1, .translation = .{ 2, 4, 4 } },
            } },
            .{ .target = 0, .kind = .scale, .keys = &.{
                .{ .seconds = 0, .scale = .{ 1, 1, 1 } },
                .{ .seconds = 1, .scale = .{ 2, 2, 2 } },
            } },
        } },
    };
    const glb = try encodeGlb(a, asset);
    defer a.free(glb);
    var imported = try decode(a, glb);
    defer imported.deinit();
    for (rest, imported.asset.skeleton.?.rest_local[0]) |expected, actual| {
        for (expected, actual) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-12);
    }
    const clips = imported.asset.animations;
    try std.testing.expectEqual(@as(usize, 2), clips.len);
    try std.testing.expectEqualStrings("mixed", clips[0].name.?);
    try std.testing.expectEqual(@as(usize, 9), clips[0].channels.len);
    const at_half = clips[0].channels[1].keys[1];
    try std.testing.expectEqual(@as(f64, 0.5), at_half.seconds);
    try std.testing.expectEqual(@as(f32, 0.5), at_half.weight.?);
    try std.testing.expectEqual(@as(f32, 0.25), clips[0].channels[3].keys[1].weight.?);
    try std.testing.expectEqual(@as(f32, 0.5), clips[0].channels[8].keys[0].weight.?);
    try std.testing.expectEqual(@as(f64, 1), clips[1].channels[0].keys[1].seconds);
    try std.testing.expectEqual([4]f64{ 0, 0, 1, 0 }, clips[1].channels[0].keys[1].rotation.?);
    try std.testing.expectEqual([3]f32{ 2, 4, 4 }, clips[1].channels[1].keys[1].translation.?);
    try std.testing.expectEqual([3]f32{ 2, 2, 2 }, clips[1].channels[2].keys[1].scale.?);
    const second = try encodeGlb(a, imported.asset);
    defer a.free(second);
    var roundtrip = try decode(a, second);
    defer roundtrip.deinit();
    try std.testing.expectEqualDeep(clips[0].channels[8].keys, roundtrip.asset.animations[0].channels[8].keys);
}

test "animated profile rejects duplicate targets, unsupported joint shear and collapsed timestamps" {
    const a = std.testing.allocator;
    var asset = fixture;
    var track = Channel{ .target = 0, .kind = .rotation, .keys = &.{.{ .seconds = 0, .rotation = .{ 0, 0, 0, 1 } }} };
    asset.animations = &.{.{ .channels = &.{ track, track } }};
    try std.testing.expectError(error.InvalidGltfAnimation, encode(a, asset));
    asset.animations = &.{.{ .channels = &.{track} }};
    var shear = g.math.identity;
    shear[0][1] = 0.3;
    asset.skeleton.?.rest_local = &.{shear};
    try std.testing.expectError(error.UnsupportedGltfNode, encode(a, asset));
    asset.skeleton = fixture.skeleton;
    track.keys = &.{ .{ .seconds = 1, .rotation = .{ 0, 0, 0, 1 } }, .{ .seconds = 1 + 1e-10, .rotation = .{ 0, 0, 1, 0 } } };
    asset.animations = &.{.{ .channels = &.{track} }};
    try std.testing.expectError(error.InvalidGltfAnimation, encode(a, asset));
    try std.testing.expectError(error.UnsupportedGltfProfile, convertCoordinates(a, asset, .{ .axes = .{ 1, 2, 3 } }));
}
test "asset encoder reader and GLB allocation failures release all owners" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationExercise, .{});
}

/// Convert an entire asset consistently: mesh/corner winding, morph vectors,
/// joint local and inverse-bind matrices, and the explicit tangent channel.
pub fn convertCoordinates(backing: A, source: Asset, basis: g.coordinate.Basis) !Owned {
    if (source.schema_version != 1) return error.UnsupportedSchema;
    if (source.animations.len != 0) return error.UnsupportedGltfProfile;
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    // Nested arena allocations use the result arena as their backing owner.
    // The outer arena releases all chunks, including nested ownership metadata.
    const converted = try g.coordinate.mesh(a, source.mesh, basis);
    const mesh = converted.mesh;
    if (source.tangent_attribute) |name| {
        var found = false;
        for (@constCast(mesh.attributes)) |*layer| if (std.mem.eql(u8, layer.name, name)) {
            if (layer.data != .color4) return error.InvalidGltfTangent;
            layer.data = .{ .color4 = try g.coordinate.tangents(a, layer.data.color4, basis) };
            found = true;
        };
        if (!found) return error.InvalidGltfTangent;
    }
    const shapes = try a.alloc(Shape, source.shapes.len);
    for (source.shapes, shapes) |shape, *out| {
        try g.morph.validateRange(mesh.positions.len, shape.first_vertex, shape.deltas.len);
        if (shape.normal_deltas) |normals| if (normals.len != shape.deltas.len) return error.InvalidShapeSize;
        out.* = .{ .first_vertex = shape.first_vertex, .normal_deltas = if (shape.normal_deltas) |normals| try g.coordinate.vectors(a, normals, .{ .axes = basis.axes }) else null, .name = try a.dupe(u8, shape.name), .deltas = try g.coordinate.vectors(a, shape.deltas, basis), .revision = shape.revision, .context = if (shape.context) |context| .{ .identity = try a.dupe(u8, context.identity), .pose = try a.dupe(u8, context.pose) } else null };
    }
    var skeleton: ?Skeleton = null;
    if (source.skeleton) |s| {
        if (s.parents.len != s.rest_local.len or s.parents.len != mesh.group_names.len) return error.InvalidGltfSkin;
        _ = try g.deform.worldTransforms(a, s.parents, s.rest_local);
        const local = try a.alloc(g.math.Mat4, s.rest_local.len);
        for (s.rest_local, local) |matrix, *out| out.* = try g.coordinate.transform(matrix, basis);
        var binds: ?[]const g.math.Mat4 = null;
        if (s.inverse_bind) |input| {
            if (input.len != local.len) return error.InvalidGltfSkin;
            const converted_binds = try a.alloc(g.math.Mat4, input.len);
            for (input, converted_binds) |matrix, *out| out.* = try g.coordinate.transform(matrix, basis);
            binds = converted_binds;
        }
        skeleton = .{ .parents = try a.dupe(?u32, s.parents), .rest_local = local, .inverse_bind = binds, .root = s.root, .name = if (s.name) |name| try a.dupe(u8, name) else null };
    }
    return .{ .arena = arena, .asset = .{ .mesh = mesh, .skeleton = skeleton, .shapes = shapes, .shape_weights = try a.dupe(f32, source.shape_weights), .name = try a.dupe(u8, source.name), .node_name = if (source.node_name) |name| try a.dupe(u8, name) else null, .scene_name = if (source.scene_name) |name| try a.dupe(u8, name) else null, .color_attribute = if (source.color_attribute) |name| try a.dupe(u8, name) else null, .tangent_attribute = if (source.tangent_attribute) |name| try a.dupe(u8, name) else null } };
}

/// Sample a decoded/native asset using explicit local pose deltas and shape
/// weights. Null weights select file defaults. Imported inverse binds retain
/// their actual glTF meaning, including the standard identity default.
pub fn evaluate(a: A, asset: Asset, pose_delta: []const g.math.Mat4, shape_weights: ?[]const f64) ![]g.Vec3 {
    if (asset.schema_version != 1) return error.UnsupportedSchema;
    try asset.mesh.validate();
    if (shape_weights) |weights| {
        if (weights.len != asset.shapes.len) return error.InvalidShapeSize;
    }
    if (asset.shape_weights.len != 0 and asset.shape_weights.len != asset.shapes.len) return error.InvalidShapeSize;
    const layers = try a.alloc(g.morph.Layer, asset.shapes.len);
    defer a.free(layers);
    for (asset.shapes, layers, 0..) |shape, *layer, i| layer.* = .{ .first_vertex = shape.first_vertex, .deltas = shape.deltas, .weight = if (shape_weights) |weights| weights[i] else if (asset.shape_weights.len != 0) asset.shape_weights[i] else 0 };
    const composed = try g.morph.compose(a, asset.mesh.positions, layers);
    if (asset.skeleton) |skeleton| {
        defer a.free(composed);
        if (skeleton.parents.len != asset.mesh.group_names.len) return error.InvalidGltfSkin;
        var identities: []g.math.Mat4 = &.{};
        defer if (identities.len != 0) a.free(identities);
        const delta = if (pose_delta.len != 0) pose_delta else blk: {
            identities = try a.alloc(g.math.Mat4, skeleton.parents.len);
            @memset(identities, g.math.identity);
            break :blk identities;
        };
        const palette = try g.deform.evaluatePaletteWithBind(a, skeleton.parents, skeleton.rest_local, delta, skeleton.inverse_bind);
        defer palette.deinit(a);
        return g.deform.linearBlendSkinning(a, composed, asset.mesh.weights, palette.skin);
    }
    if (pose_delta.len != 0 or asset.mesh.weights.len != 0) {
        a.free(composed);
        return error.MissingGltfSkin;
    }
    return composed;
}

test "GLB carries point-domain morph normals and validates their count" {
    const a = std.testing.allocator;
    var asset = fixture;
    var shape = asset.shapes[0];
    asset.shapes = &.{shape};
    shape.normal_deltas = &.{ .{ 0, 1, -1 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } };
    asset.shapes = &.{shape};
    const bytes = try encodeGlb(a, asset);
    defer a.free(bytes);
    var decoded = try decode(a, bytes);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(g.Vec3, shape.normal_deltas.?, decoded.asset.shapes[0].normal_deltas.?);
    shape.normal_deltas = &.{};
    asset.shapes = &.{shape};
    try std.testing.expectError(error.InvalidShapeSize, encodeGlb(a, asset));
}

test "sparse GLB morph reconstitutes omitted vertices and rejects repeated indices" {
    const a = std.testing.allocator;
    var vertices: [66]g.Vec3 = undefined;
    var corners: [66]u32 = undefined;
    var offsets: [23]u32 = undefined;
    for (&vertices, &corners, 0..) |*v, *id, i| {
        id.* = @intCast(i);
        v.* = .{ @floatFromInt(2 * (i / 3) + @as(usize, @intFromBool(i % 3 == 1))), @floatFromInt(@intFromBool(i % 3 == 2)), 0 };
    }
    for (&offsets, 0..) |*o, i| o.* = @intCast(i * 3);
    var delta: [66]g.Vec3 = @splat(@splat(0));
    delta[4][2] = 1;
    delta[65][2] = -1;
    const bytes = try encodeGlb(a, .{ .mesh = .{ .positions = &vertices, .corner_vertices = &corners, .face_offsets = &offsets }, .shapes = &.{.{ .name = "wave", .deltas = &delta, .normal_deltas = &delta }} });
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"sparse\"") != null);
    var decoded = try decode(a, bytes);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(g.Vec3, &delta, decoded.asset.shapes[0].deltas);
    try std.testing.expectEqualSlices(g.Vec3, &delta, decoded.asset.shapes[0].normal_deltas.?);
    const bin = 20 + std.mem.readInt(u32, bytes[12..16], .little) + 8;
    const at = std.mem.indexOf(u8, bytes[bin..], &.{ 4, 0, 0, 0, 65, 0, 0, 0 }).?;
    bytes[bin + at + 4] = 4;
    try std.testing.expectError(error.InvalidGltfAccessor, decode(a, bytes));
}

test "windowed morph encodes identically to zero padding and evaluates in point space" {
    const a = std.testing.allocator;
    var asset = fixture;
    const zeros = g.Vec3{ 0, 0, 0 };
    const d = g.Vec3{ 0, 0, 1 };
    const dn = g.Vec3{ 0, 1, -1 };
    asset.shapes = &.{.{ .name = "tip", .deltas = &.{ zeros, d, zeros }, .normal_deltas = &.{ zeros, dn, zeros } }};
    const dense = try encodeGlb(a, asset);
    defer a.free(dense);
    asset.shapes = &.{.{ .name = "tip", .first_vertex = 1, .deltas = &.{d}, .normal_deltas = &.{dn} }};
    const partial = try encodeGlb(a, asset);
    defer a.free(partial);
    try std.testing.expectEqualSlices(u8, dense, partial);
    const points = try evaluate(a, asset, &.{}, &.{0.5});
    defer a.free(points);
    try std.testing.expectEqualSlices(g.Vec3, &.{ zeros, .{ 1, 0, 0.5 }, .{ 0, 1, 0 } }, points);
    asset.shapes = &.{.{ .name = "bad", .first_vertex = 3, .deltas = &.{d} }};
    try std.testing.expectError(error.InvalidShapeSize, encodeGlb(a, asset));
    try std.testing.expectError(error.InvalidShapeSize, evaluate(a, asset, &.{}, null));
}

test "implicit normal indices require point normals and preserve explicit GLB output" {
    const a = std.testing.allocator;
    var asset = fixture;
    asset.mesh.corner_uvs = &.{};
    asset.mesh.uv_coordinates = &.{};
    try std.testing.expectError(error.InvalidNormalCount, encodeIndexedGlb(a, asset));
    asset.mesh.normal_coordinates = &.{ .{ 0, 0, 1 }, .{ 0, 0, 1 }, .{ 0, 0, 1 } };
    const compact = try encodeIndexedGlb(a, asset);
    defer a.free(compact);
    const storage = try a.alloc(u8, compact.len);
    defer a.free(storage);
    var sink = std.Io.Writer.fixed(storage);
    try writeIndexedGlb(a, asset, &sink);
    try std.testing.expectEqualSlices(u8, compact, sink.buffered());
    asset.mesh.corner_normals = &.{ 0, 1, 2 };
    const explicit = try encodeGlb(a, asset);
    defer a.free(explicit);
    try std.testing.expectEqualSlices(u8, explicit, compact);
    try std.testing.expectError(error.InvalidNormalCount, encodeIndexedGlb(a, asset));
    try std.testing.expectError(error.UnsupportedGltfProfile, encodeIndexedGlb(a, fixture));
}

test "forward GLB propagates header and payload failures" {
    const a = std.testing.allocator;
    const bytes = try encodeGlb(a, fixture);
    defer a.free(bytes);
    const storage = try a.alloc(u8, bytes.len);
    defer a.free(storage);
    for ([_]usize{ 12, bytes.len - 1 }) |size| {
        var short = std.Io.Writer.fixed(storage[0..size]);
        try std.testing.expectError(error.WriteFailed, writeGlb(a, fixture, &short));
    }
    var sink = std.Io.Writer.fixed(storage);
    try writeGlb(a, fixture, &sink);
    try std.testing.expectEqualSlices(u8, bytes, sink.buffered());
}

test "indexed packing skips unused points and remaps repeated corners in first-use order" {
    const a = std.testing.allocator;
    const normals = [_]g.Vec3{.{ 0, 0, 1 }} ** 5;
    const asset = Asset{ .mesh = .{
        .positions = &.{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 9, 9, 9 }, .{ 0, 0, 0 }, .{ 1, 1, 0 } },
        .normal_coordinates = &normals,
        .face_offsets = &.{ 0, 3, 6 },
        .corner_vertices = &.{ 3, 0, 1, 1, 0, 4 },
    } };
    const bytes = try encodeIndexedGlb(a, asset);
    defer a.free(bytes);
    var decoded = try decode(a, bytes);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 2, 1, 3 }, decoded.asset.mesh.corner_vertices);
    try std.testing.expectEqualSlices(g.Vec3, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 } }, decoded.asset.mesh.positions);
}

test "indexed skin preserves interleaved influences and permutes point layers with geometry" {
    const a = std.testing.allocator;
    var asset = fixture;
    asset.mesh.corner_uvs = &.{};
    asset.mesh.uv_coordinates = &.{};
    asset.mesh.normal_coordinates = &.{ .{ 0, 0, 1 }, .{ 0, 0, 1 }, .{ 0, 0, 1 } };
    asset.mesh.corner_vertices = &.{ 2, 0, 1 };
    asset.mesh.attributes = &.{
        fixture.mesh.attributes[0],
        .{ .name = "labels", .domain = .point, .interpolation = .nearest, .data = .{ .integer = &.{ 5, 8, 13 } } },
    };
    asset.mesh.group_names = &.{ "root", "child" };
    asset.skeleton = .{ .parents = &.{ null, 0 }, .rest_local = &.{ g.math.identity, g.math.identity }, .root = 0 };
    var influences = [_]g.Influence{
        .{ .vertex = 2, .group = 1, .weight = 0.25 },
        .{ .vertex = 1, .group = 0, .weight = 1 },
        .{ .vertex = 2, .group = 0, .weight = 0 },
        .{ .vertex = 0, .group = 1, .weight = 1 },
        .{ .vertex = 2, .group = 0, .weight = 0.75 },
    };
    asset.mesh.weights = &influences;
    const bytes = try encodeIndexedGlb(a, asset);
    defer a.free(bytes);
    var decoded = try decode(a, bytes);
    defer decoded.deinit();
    const mesh = decoded.asset.mesh;
    try std.testing.expectEqualSlices(i32, &.{ 13, 5, 8 }, mesh.attributes[1].data.integer);
    try std.testing.expectEqual(asset.mesh.attributes[0].data.color4[2], mesh.attributes[0].data.color4[0]);
    try std.testing.expectEqualSlices(g.Influence, &.{
        .{ .vertex = 0, .group = 1, .weight = 0.25 },
        .{ .vertex = 0, .group = 0, .weight = 0.75 },
        .{ .vertex = 1, .group = 1, .weight = 1 },
        .{ .vertex = 2, .group = 0, .weight = 1 },
    }, mesh.weights);
    influences[4].group = 1;
    try std.testing.expectError(error.DuplicateInfluence, encodeIndexedGlb(a, asset));
    influences[4].group = 0;
    influences[4].weight = 0.25;
    try std.testing.expectError(error.UnnormalizedGltfWeights, encodeIndexedGlb(a, asset));
    influences[3].weight = 0;
    influences[4].weight = 0.75;
    try std.testing.expectError(error.UnweightedGltfVertex, encodeIndexedGlb(a, asset));
}
