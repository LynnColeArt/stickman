const std = @import("std");
const color = @import("color.zig");
pub const anim = @import("anim.zig");
pub const Vec3 = [3]f32;
pub const MirrorAxis = enum { x, y };
pub const format = @import("project_format.zig");
pub const file_limit = format.decoded_limit;
const storage = @import("storage.zig");
const heap = storage.allocator;
pub const Mode = enum { ordinary, fused };
pub const Generation = struct { mode: Mode = .ordinary, cell_size: f32 = 0.05, blend: f32 = 0.08, refine: bool = true };
pub const Point = struct {
    id: u32,
    position: Vec3,
    radius: f32,
    mirror: ?u32 = null,
    width: ?f32 = null,
    depth: ?f32 = null,
    negative: bool = false,
    color: color.RGB = color.default_srgb,
    blend: ?f32 = null,
    pub fn size(self: Point) Vec3 {
        return .{ self.width orelse self.radius * 2, self.radius * 2, self.depth orelse self.radius * 2 };
    }
};
pub const Edge = struct { a: u32, b: u32, width_scale: f32 = 1, depth_scale: f32 = 1, negative: bool = false, blend: ?f32 = null };
const V5Edge = struct { a: u32, b: u32, width_scale: f32 = 1, depth_scale: f32 = 1, negative: bool = false };
const LegacyPoint = struct { id: u32, position: Vec3, radius: f32, mirror: ?u32 = null };
const LegacyEdge = struct { a: u32, b: u32 };
const LegacyDisk = struct { version: u32, next_id: u32, symmetry: bool, segments: u32, rings: u32, points: []const LegacyPoint, edges: []const LegacyEdge };
const V2Point = struct { id: u32, position: Vec3, radius: f32, mirror: ?u32 = null, width: ?f32 = null, depth: ?f32 = null, negative: bool = false };
const LegacyGeneration = struct { mode: Mode = .ordinary, cell_size: f32 = 0.05, blend: f32 = 0.08 };
const V2Disk = struct { version: u32, next_id: u32, symmetry: bool, segments: u32, rings: u32, generation: LegacyGeneration, points: []const V2Point, edges: []const V5Edge };
const V4Point = struct { id: u32, position: Vec3, radius: f32, mirror: ?u32 = null, width: ?f32 = null, depth: ?f32 = null, negative: bool = false, color: color.RGB = color.default_srgb };
const V3Disk = struct { version: u32, next_id: u32, symmetry: bool, segments: u32, rings: u32, generation: LegacyGeneration, points: []const V4Point, edges: []const V5Edge };
const V4Disk = struct { version: u32, next_id: u32, symmetry: bool, segments: u32, rings: u32, generation: Generation, points: []const V4Point, edges: []const V5Edge };
const V5Disk = struct { version: u32, next_id: u32, symmetry: bool, segments: u32, rings: u32, generation: Generation, points: []const Point, edges: []const V5Edge };
pub const max_shape_name: usize = 48;

/// A captured control-structure target for a shape. Only the
/// used prefixes are meaningful and compared.
pub const ShapeTarget = struct {
    point_count: usize = 0,
    edge_count: usize = 0,
    points: []Point = &.{},
    edges: []Edge = &.{},

    fn init(points: []const Point, edges: []const Edge) !ShapeTarget {
        const owned = try heap.dupe(Point, points);
        errdefer heap.free(owned);
        return .{ .points = owned, .edges = try heap.dupe(Edge, edges), .point_count = points.len, .edge_count = edges.len };
    }

    fn deinit(self: *const ShapeTarget) void {
        heap.free(self.points);
        heap.free(self.edges);
    }

    pub fn eql(self: *const ShapeTarget, other: *const ShapeTarget) bool {
        if (self.point_count != other.point_count or self.edge_count != other.edge_count) return false;
        for (self.points[0..self.point_count], other.points[0..other.point_count]) |a, b| if (!std.meta.eql(a, b)) return false;
        for (self.edges[0..self.edge_count], other.edges[0..other.edge_count]) |a, b| if (!std.meta.eql(a, b)) return false;
        return true;
    }
};

pub const Shape = struct {
    name_len: usize = 0,
    name: [max_shape_name]u8 = @splat(0),
    digest: u64 = 0,
    target: ShapeTarget = .{},
};

/// Animation lives inside the document so history snapshots and saves carry
/// it. Equality only inspects used prefixes.
pub const AnimState = struct {
    data: anim.Data = .{},
    // Object rows exist before the first position key. Keep their labels
    // alongside point slots and serialize them by stable point ID.
    object_names: []anim.LayerName = &.{},
    shape_count: usize = 0,
    shapes: []Shape = &.{},

    pub fn eql(self: *const AnimState, other: *const AnimState, points: usize) bool {
        if (!storage.equal(anim.LayerName, self.object_names[0..points], other.object_names[0..points])) return false;
        if (!self.data.eql(&other.data, points) or self.shape_count != other.shape_count) return false;
        for (self.shapes[0..self.shape_count], other.shapes[0..other.shape_count]) |a, b| {
            if (a.name_len != b.name_len or a.digest != b.digest) return false;
            if (!std.mem.eql(u8, a.name[0..a.name_len], b.name[0..b.name_len])) return false;
            if (!a.target.eql(&b.target)) return false;
        }
        return true;
    }

    pub fn shapeIndex(self: *const AnimState, name: []const u8) ?usize {
        for (self.shapes[0..self.shape_count], 0..) |shape, i| {
            if (std.mem.eql(u8, shape.name[0..shape.name_len], name)) return i;
        }
        return null;
    }
};

/// Wyhash over an explicit, option-tagged field ordering of the target —
/// stable across compilers, unlike hashing raw memory.
pub fn shapeDigest(target: *const ShapeTarget) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (target.points[0..target.point_count]) |p| {
        hasher.update(memBytes(&p.id));
        for (p.position) |v| hasher.update(memBytes(&v));
        hasher.update(&.{@intFromBool(p.mirror != null)});
        if (p.mirror) |value| hasher.update(memBytes(&value));
        hasher.update(&.{@intFromBool(p.width != null)});
        if (p.width) |value| hasher.update(memBytes(&value));
        hasher.update(&.{@intFromBool(p.depth != null)});
        if (p.depth) |value| hasher.update(memBytes(&value));
        hasher.update(memBytes(&p.radius));
        hasher.update(&.{@intFromBool(p.negative)});
        for (p.color) |v| hasher.update(memBytes(&v));
        hasher.update(&.{@intFromBool(p.blend != null)});
        if (p.blend) |value| hasher.update(memBytes(&value));
    }
    for (target.edges[0..target.edge_count]) |e| {
        hasher.update(memBytes(&e.a));
        hasher.update(memBytes(&e.b));
        hasher.update(memBytes(&e.width_scale));
        hasher.update(memBytes(&e.depth_scale));
        hasher.update(&.{@intFromBool(e.negative)});
        hasher.update(&.{@intFromBool(e.blend != null)});
        if (e.blend) |value| hasher.update(memBytes(&value));
    }
    return hasher.final();
}

fn memBytes(value: anytype) []const u8 {
    return std.mem.asBytes(value);
}

const LoopDisk = struct { first: u32 = 1, last: u32 = 1 };
const TrackKindDisk = enum { bend, weight, position };
const InterpDisk = enum { step, linear, cubic };
const TargetDisk = struct { points: []const Point = &.{}, edges: []const Edge = &.{} };
const ShapeDisk = struct { name: []const u8 = "", digest: []const u8 = "", target: TargetDisk = .{} };
const KeyDisk = struct { frame: u32 = 0, radians: ?[3]f32 = null, weight: ?f32 = null, position: ?Vec3 = null };
const ObjectNameDisk = struct { point: u32, name: []const u8 };
const TrackDisk = struct { kind: TrackKindDisk = .bend, label: ?[]const u8 = null, edge: [2]u32 = .{ 0, 0 }, shape: []const u8 = "", point: ?u32 = null, interp: InterpDisk = .linear, keys: []const KeyDisk = &.{} };
const AnimDisk = struct { hierarchy: ?anim.groups.Disk = null, fps: u32 = 30, loop: ?LoopDisk = null, export_range: ?LoopDisk = null, export_full: ?bool = null, root: ?u32 = null, object_names: ?[]const ObjectNameDisk = null, shapes: []const ShapeDisk = &.{}, tracks: []const TrackDisk = &.{} };

const AnimDiskOwned = struct {
    disk: AnimDisk,
    shapes: []ShapeDisk,
    keys: []KeyDisk,
    digests: []u8,
};

fn freeAnimDiskOwned(a: std.mem.Allocator, owned: *AnimDiskOwned) void {
    if (owned.disk.hierarchy) |h| a.free(h.members);
    if (owned.disk.object_names) |names| a.free(names);
    a.free(owned.shapes);
    a.free(owned.keys);
    a.free(owned.digests);
    a.free(owned.disk.tracks);
}

pub const patches_api = @import("patches.zig");
pub const Disk = struct { surfaces: ?[]const patches_api.Patch = null, version: u32, next_id: u32, symmetry: bool, segments: u32, rings: u32, generation: Generation, points: []const Point, edges: []const Edge, animation: ?AnimDisk = null };
pub const Document = struct {
    patches: []patches_api.Patch = &.{},
    points: []Point = &.{},
    edges: []Edge = &.{},
    point_count: usize = 0,
    edge_count: usize = 0,
    next_id: u32 = 1,
    symmetry: bool = true,
    segments: u32 = 32,
    rings: u32 = 24,
    generation: Generation = .{},
    anim: AnimState = .{},

    /// A plain assignment borrows the buffers for read-only use. Clone for
    /// edits, history, and any snapshot that can outlive this owner.
    pub fn clone(self: *const Document) !Document {
        var result = self.*;
        result.patches = &.{};
        result.points = &.{};
        result.edges = &.{};
        result.anim.object_names = &.{};
        result.anim.data.scene.links = &.{};
        result.anim.data.tracks = &.{};
        result.anim.data.pool = &.{};
        result.anim.data.scene.items = &.{};
        result.anim.data.scene.keys = &.{};
        result.anim.shapes = &.{};
        result.anim.shape_count = 0;
        errdefer result.deinit();
        // Already validated. Clone the lattice without re-evaluating the mesh.
        if (self.patches.len > 0) {
            result.patches = try heap.dupe(patches_api.Patch, self.patches);
            for (result.patches) |*patch| {
                patch.controls = &.{};
                patch.keys = null;
            }
            for (result.patches, self.patches) |*patch, source| patch.* = try source.clone();
        }
        result.points = try heap.dupe(Point, self.pointSlice());
        result.edges = try heap.dupe(Edge, self.edgeSlice());
        result.anim.object_names = try heap.dupe(anim.LayerName, self.anim.object_names[0..self.point_count]);
        result.anim.data.scene.links = try heap.dupe(anim.groups.Link, self.anim.data.scene.links[0..self.point_count]);
        result.anim.data.tracks = try heap.dupe(anim.Track, self.anim.data.tracks[0..self.anim.data.track_count]);
        const data = &self.anim.data;
        result.anim.data.pool = try heap.dupe(anim.Key, data.pool[0..data.used]);
        result.anim.data.scene.items = try heap.dupe(anim.groups.Group, data.scene.items[0..data.scene.count]);
        result.anim.data.scene.keys = try heap.dupe(anim.groups.Key, data.scene.keys[0..data.scene.key_count]);
        result.anim.shapes = try heap.dupe(Shape, self.anim.shapes[0..self.anim.shape_count]);
        for (self.anim.shapes[0..self.anim.shape_count], 0..) |*shape, i| {
            const t = &shape.target;
            result.anim.shapes[i].target = try ShapeTarget.init(t.points[0..t.point_count], t.edges[0..t.edge_count]);
            result.anim.shape_count += 1;
        }
        return result;
    }

    pub fn deinit(self: *const Document) void {
        for (self.patches) |p| p.deinit();
        heap.free(self.patches);
        heap.free(self.points);
        heap.free(self.edges);
        heap.free(self.anim.object_names);
        self.anim.data.deinit();
        for (self.anim.shapes[0..self.anim.shape_count]) |*shape| shape.target.deinit();
        heap.free(self.anim.shapes);
    }

    pub fn replace(self: *Document, owned: Document) void {
        self.deinit();
        self.* = owned;
    }

    pub fn reservePoints(self: *Document, count: usize) !void {
        try storage.reserve(Point, &self.points, count);
        const names = self.anim.object_names.len;
        try storage.reserve(anim.LayerName, &self.anim.object_names, count);
        @memset(self.anim.object_names[names..], .{});
        const links = self.anim.data.scene.links.len;
        try storage.reserve(anim.groups.Link, &self.anim.data.scene.links, count);
        @memset(self.anim.data.scene.links[links..], .{});
        for (self.anim.shapes[0..self.anim.shape_count]) |*shape| try storage.reserve(Point, &shape.target.points, count);
    }

    pub fn reserveEdges(self: *Document, count: usize) !void {
        try storage.reserve(Edge, &self.edges, count);
        for (self.anim.shapes[0..self.anim.shape_count]) |*shape| try storage.reserve(Edge, &shape.target.edges, count);
    }

    /// Newly added controls are neutral in every captured shape. Composite
    /// edits call this again after setting sizes, mirrors, and branch scales.
    pub fn syncAdded(self: *Document, first_point: usize, first_edge: usize) void {
        for (self.anim.shapes[0..self.anim.shape_count]) |*shape| {
            const t = &shape.target;
            for (t.points[0..first_point]) |*old| old.mirror = self.points[self.index(old.id).?].mirror;
            @memcpy(t.points[first_point..self.point_count], self.pointSlice()[first_point..]);
            @memcpy(t.edges[first_edge..self.edge_count], self.edgeSlice()[first_edge..]);
            t.point_count = self.point_count;
            t.edge_count = self.edge_count;
            shape.digest = shapeDigest(t);
        }
    }

    pub fn hidden(self: *const Document, id: u32) bool {
        const scene = &self.anim.data.scene;
        return scene.flag(scene.links[self.index(id) orelse return false].parent, "hidden");
    }

    pub fn pointSlice(self: *const Document) []const Point {
        return self.points[0..self.point_count];
    }
    pub fn edgeSlice(self: *const Document) []const Edge {
        return self.edges[0..self.edge_count];
    }
    pub fn index(self: *const Document, id: u32) ?usize {
        // New projects normally use consecutive IDs. Deleted and imported
        // points can leave holes or arrive in a different order.
        if (id != 0 and id <= self.point_count and self.points[id - 1].id == id) return id - 1;
        for (self.pointSlice(), 0..) |p, i| if (p.id == id) return i;
        return null;
    }
    pub fn add(self: *Document, position: Vec3, r: f32) !u32 {
        if (!std.math.isFinite(r) or r < 0.02 or r > 3) return error.InvalidRadius;
        return self.addSized(position, @splat(2 * r), color.default_srgb);
    }

    pub fn addSized(self: *Document, position: Vec3, size: Vec3, rgb: color.RGB) !u32 {
        if (self.next_id == std.math.maxInt(u32)) return error.PointLimit;
        for (position) |v| if (!std.math.isFinite(v) or @abs(v) > 100) return error.InvalidPosition;
        for (size) |v| if (!std.math.isFinite(v) or v < 0.04 or v > 6) return error.InvalidDimensions;
        for (rgb) |v| if (!std.math.isFinite(v) or v < 0 or v > 1) return error.InvalidColor;
        try self.reservePoints(self.point_count + 1);
        const id = self.next_id;
        self.next_id += 1;
        self.points[self.point_count] = .{
            .id = id,
            .position = position,
            .radius = size[1] / 2,
            .width = if (size[0] == size[1]) null else size[0],
            .depth = if (size[2] == size[1]) null else size[2],
            .color = rgb,
        };
        self.point_count += 1;
        self.syncAdded(self.point_count - 1, self.edge_count);
        return id;
    }

    pub fn edgeBetween(self: *const Document, a: u32, b: u32) ?usize {
        for (self.edgeSlice(), 0..) |e, i| if ((e.a == a and e.b == b) or (e.a == b and e.b == a)) return i;
        return null;
    }
    pub fn connect(self: *Document, a: u32, b: u32) !void {
        if (a == b or self.index(a) == null or self.index(b) == null) return error.InvalidEdge;
        if (self.edgeBetween(a, b) != null) return error.DuplicateEdge;
        try self.reserveEdges(self.edge_count + 1);
        const links = self.anim.data.scene.links;
        const ai = self.index(a).?;
        const bi = self.index(b).?;
        if (!std.meta.eql(links[ai], links[bi])) {
            // A new endpoint inherits its object's attachment. Joining two
            // independently placed objects requires explicit reparenting.
            const fresh = if (!links[bi].active()) bi else if (!links[ai].active()) ai else return error.ConflictingGroups;
            for (self.edgeSlice()) |e| if (e.a == self.points[fresh].id or e.b == self.points[fresh].id) return error.ConflictingGroups;
            links[fresh] = links[if (fresh == ai) bi else ai];
        }
        self.edges[self.edge_count] = .{ .a = a, .b = b };
        self.edge_count += 1;
        self.syncAdded(self.point_count, self.edge_count - 1);
    }
    pub fn figure() Document {
        @setEvalBranchQuota(10000);
        var d: Document = .{};
        const positions = [_]Vec3{ .{ 0, 0, 0 }, .{ 0, 0.65, 0 }, .{ 0, 1.12, 0 }, .{ 0, 1.62, 0 }, .{ -0.55, 0.88, 0 }, .{ -1, 0.48, 0 }, .{ -1.3, 0.22, 0 }, .{ 0.55, 0.88, 0 }, .{ 1, 0.48, 0 }, .{ 1.3, 0.22, 0 }, .{ -0.32, -0.65, 0 }, .{ -0.4, -1.3, 0 }, .{ -0.4, -1.38, 0.25 }, .{ 0.32, -0.65, 0 }, .{ 0.4, -1.3, 0 }, .{ 0.4, -1.38, 0.25 } };
        const radii = [_]f32{ 0.28, 0.32, 0.15, 0.34, 0.2, 0.14, 0.16, 0.2, 0.14, 0.16, 0.23, 0.15, 0.18, 0.23, 0.15, 0.18 };
        for (positions, radii) |p, r| _ = d.add(p, r) catch unreachable;
        const links = [_][2]u32{ .{ 1, 2 }, .{ 2, 3 }, .{ 3, 4 }, .{ 2, 5 }, .{ 5, 6 }, .{ 6, 7 }, .{ 2, 8 }, .{ 8, 9 }, .{ 9, 10 }, .{ 1, 11 }, .{ 11, 12 }, .{ 12, 13 }, .{ 1, 14 }, .{ 14, 15 }, .{ 15, 16 } };
        for (links) |e| d.connect(e[0], e[1]) catch unreachable;
        for ([_][2]u32{ .{ 5, 8 }, .{ 6, 9 }, .{ 7, 10 }, .{ 11, 14 }, .{ 12, 15 }, .{ 13, 16 } }) |pair| {
            d.points[pair[0] - 1].mirror = pair[1];
            d.points[pair[1] - 1].mirror = pair[0];
        }
        return d;
    }
    pub fn setQuality(self: *Document, fine: bool) void {
        self.generation.refine = true;
        self.segments = if (fine) 64 else 32;
        self.rings = if (fine) 48 else 24;
        self.generation.cell_size = if (fine) 0.025 else 0.05;
    }
    pub fn carvedDemo() Document {
        var doc: Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .cell_size = 0.06, .blend = 0.05 } };
        const body = doc.add(.{ 0, 0, 0 }, 0.8) catch unreachable;
        doc.dimensions(body, .{ 1.8, 1.6, 1.0 }) catch unreachable;
        const left = doc.add(.{ -1.1, 0.6, 0 }, 0.3) catch unreachable;
        doc.dimensions(left, .{ 0.5, 0.6, 0.4 }) catch unreachable;
        const right = doc.add(.{ 1.1, 0.6, 0 }, 0.3) catch unreachable;
        doc.dimensions(right, .{ 0.5, 0.6, 0.4 }) catch unreachable;
        doc.connect(body, left) catch unreachable;
        doc.connect(body, right) catch unreachable;
        doc.branchScale(0, 0.8, 0.65) catch unreachable;
        doc.branchScale(1, 0.8, 0.65) catch unreachable;
        const cut = doc.add(.{ 0, 0.15, -0.8 }, 0.28) catch unreachable;
        doc.setNegative(cut, true, false) catch unreachable;
        _ = doc.extend(cut, .{ 0, 0, 1.6 }) catch unreachable;
        return doc;
    }
    pub fn coloredDemo() Document {
        var doc: Document = .{ .symmetry = false, .generation = .{ .mode = .fused, .cell_size = 0.06, .blend = 0.04 } };
        const first = doc.add(.{ -0.9, 0, 0 }, 0.45) catch unreachable;
        _ = doc.extend(first, .{ 0, 0.8, 0 }) catch unreachable;
        doc.setObjectColor(first, .{ 0.15, 0.55, 0.95 }) catch unreachable;
        const second = doc.add(.{ 0.9, 0.1, 0 }, 0.55) catch unreachable;
        doc.setObjectColor(second, .{ 0.95, 0.68, 0.15 }) catch unreachable;
        const cut = doc.add(.{ -0.9, 0.1, 0 }, 0.18) catch unreachable;
        doc.dimensions(cut, .{ 0.36, 0.36, 1.2 }) catch unreachable;
        doc.setNegative(cut, true, false) catch unreachable;
        doc.setObjectColor(cut, .{ 0.1, 0.9, 0.2 }) catch unreachable;
        return doc;
    }
    pub fn setPointBlend(self: *Document, id: u32, blend: ?f32) !void {
        if (blend) |value| if (!std.math.isFinite(value) or value < 0 or value > 0.5) return error.InvalidPointBlend;
        const index_ = self.index(id) orelse return error.InvalidSelection;
        var next = try self.clone();
        errdefer next.deinit();
        next.points[index_].blend = blend;
        if (next.symmetry) if (next.points[index_].mirror) |m| {
            next.points[next.index(m) orelse return error.InvalidMirror].blend = blend;
        };
        try next.validate();
        self.replace(next);
    }
    fn connectedPoints(self: *const Document, id: u32) ![]bool {
        const selected = try heap.alloc(bool, self.point_count);
        errdefer heap.free(selected);
        @memset(selected, false);
        selected[self.index(id) orelse return error.InvalidSelection] = true;
        var changed = true;
        while (changed) {
            changed = false;
            for (self.edgeSlice()) |e| {
                const a = self.index(e.a).?;
                const b = self.index(e.b).?;
                if (selected[a] != selected[b]) {
                    selected[a] = true;
                    selected[b] = true;
                    changed = true;
                }
            }
        }
        return selected;
    }
    /// Assign the oldest point ID to each connected object.
    pub fn objectRoots(self: *const Document, allocator: std.mem.Allocator) ![]u32 {
        const roots = try allocator.alloc(u32, self.point_count);
        errdefer allocator.free(roots);
        if (self.edge_count == 0) {
            for (self.pointSlice(), roots) |point, *root| root.* = point.id;
            return roots;
        }
        const parent = try allocator.alloc(usize, self.point_count);
        defer allocator.free(parent);
        for (0..self.point_count) |i| parent[i] = i;
        for (self.edgeSlice()) |edge| {
            var a = self.index(edge.a) orelse continue;
            var b = self.index(edge.b) orelse continue;
            while (parent[a] != a) a = parent[a];
            while (parent[b] != b) b = parent[b];
            if (self.points[a].id < self.points[b].id) {
                parent[b] = a;
            } else {
                parent[a] = b;
            }
        }
        for (0..self.point_count) |i| {
            var root = i;
            while (parent[root] != root) root = parent[root];
            roots[i] = self.points[root].id;
        }
        return roots;
    }

    pub fn motionAnchor(self: *const Document, point: u32) ?u32 {
        const index_of_point = self.index(point) orelse return null;
        const roots = self.objectRoots(heap) catch return null;
        defer heap.free(roots);
        const root = roots[index_of_point];
        for (self.anim.data.tracks[0..self.anim.data.track_count]) |track| {
            if (track.kind != .position) continue;
            if (self.index(track.point)) |i| if (roots[i] == root) return track.point;
        }
        return root;
    }

    pub fn translateObject(self: *Document, id: u32, delta: Vec3) !void {
        const selected = try self.connectedPoints(id);
        defer heap.free(selected);
        var next = try self.clone();
        errdefer next.deinit();
        for (next.points[0..next.point_count], 0..) |*p, i| {
            if (selected[i]) for (0..3) |k| {
                p.position[k] += delta[k];
            };
        }
        if (patches_api.find(&next, id) != null) try patches_api.refresh(&next, id);
        try next.validate();
        self.replace(next);
    }
    pub fn setObjectColor(self: *Document, id: u32, rgb: color.RGB) !void {
        for (rgb) |v| if (!std.math.isFinite(v) or v < 0 or v > 1) return error.InvalidColor;
        const selected = try self.connectedPoints(id);
        defer heap.free(selected);
        for (self.points[0..self.point_count], 0..) |*p, i| if (selected[i]) {
            p.color = rgb;
        };
    }
    pub fn move(self: *Document, id: u32, position: Vec3) !void {
        for (position) |v| if (!std.math.isFinite(v) or @abs(v) > 100) return error.InvalidPosition;
        const i = self.index(id) orelse return error.InvalidSelection;
        var next = try self.clone();
        errdefer next.deinit();
        var adjusted = position;
        if (next.symmetry and next.points[i].mirror == null and @abs(next.points[i].position[0]) < 0.0001) adjusted[0] = 0;
        next.points[i].position = adjusted;
        if (patches_api.find(&next, id) != null) try patches_api.refresh(&next, id);
        if (next.symmetry) if (next.points[i].mirror) |mirror| {
            const j = next.index(mirror) orelse return error.InvalidMirror;
            next.points[j].position = .{ -adjusted[0], adjusted[1], adjusted[2] };
        };
        try next.validate();
        self.replace(next);
    }
    pub fn translateBranch(self: *Document, edge: usize, delta: Vec3) !void {
        if (edge >= self.edge_count) return error.InvalidEdge;
        for (delta) |v| if (!std.math.isFinite(v)) return error.InvalidPosition;
        var next = try self.clone();
        errdefer next.deinit();
        const e = self.edges[edge];
        const indices = [_]usize{ self.index(e.a) orelse return error.InvalidEdge, self.index(e.b) orelse return error.InvalidEdge };
        var adjusted = delta;
        // A rigid symmetric translation must keep centerline points on X=0.
        // A branch joining a mirror pair likewise cannot translate across X.
        if (self.symmetry) for (indices) |i| {
            const p = self.points[i];
            if ((p.mirror == null and @abs(p.position[0]) < 0.0001) or p.mirror == e.a or p.mirror == e.b) adjusted[0] = 0;
        };
        for (indices) |i| for (0..3) |k| {
            next.points[i].position[k] = self.points[i].position[k] + adjusted[k];
        };
        if (self.symmetry) for (indices) |i| {
            if (self.points[i].mirror) |id| {
                if (id == e.a or id == e.b) continue;
                const j = self.index(id) orelse return error.InvalidMirror;
                const position = next.points[i].position;
                next.points[j].position = .{ -position[0], position[1], position[2] };
            }
        };
        // Validate once after the complete batch, never between endpoint moves.
        try next.validate();
        self.replace(next);
    }
    pub fn radius(self: *Document, id: u32, r: f32) !void {
        if (!std.math.isFinite(r) or r < 0.02 or r > 3) return error.InvalidRadius;
        const i = self.index(id) orelse return error.InvalidSelection;
        var next = try self.clone();
        errdefer next.deinit();
        const ratio = r / next.points[i].radius;
        if (next.points[i].width) |w| next.points[i].width = w * ratio;
        if (next.points[i].depth) |z| next.points[i].depth = z * ratio;
        next.points[i].radius = r;
        if (next.symmetry) if (next.points[i].mirror) |mirror| {
            const j = next.index(mirror) orelse return error.InvalidMirror;
            next.points[j].radius = r;
            next.points[j].width = next.points[i].width;
            next.points[j].depth = next.points[i].depth;
        };
        try next.validate();
        self.replace(next);
    }
    pub fn dimensions(self: *Document, id: u32, size: Vec3) !void {
        for (size) |v| if (!std.math.isFinite(v) or v < 0.04 or v > 6) return error.InvalidDimensions;
        var next = try self.clone();
        errdefer next.deinit();
        const i = next.index(id) orelse return error.InvalidSelection;
        next.points[i].radius = size[1] / 2;
        next.points[i].width = if (size[0] == size[1]) null else size[0];
        next.points[i].depth = if (size[2] == size[1]) null else size[2];
        if (next.symmetry) if (next.points[i].mirror) |m| {
            const j = next.index(m) orelse return error.InvalidMirror;
            next.points[j].radius = next.points[i].radius;
            next.points[j].width = next.points[i].width;
            next.points[j].depth = next.points[i].depth;
        };
        try next.validate();
        self.replace(next);
    }
    pub fn branchScale(self: *Document, edge: usize, width: f32, depth: f32) !void {
        if (edge >= self.edge_count) return error.InvalidEdge;
        var next = try self.clone();
        errdefer next.deinit();
        next.edges[edge].width_scale = width;
        next.edges[edge].depth_scale = depth;
        const e = next.edges[edge];
        const pa = next.points[next.index(e.a).?];
        const pb = next.points[next.index(e.b).?];
        if (next.symmetry) {
            const ma = pa.mirror orelse if (@abs(pa.position[0]) < 0.0001) pa.id else 0;
            const mb = pb.mirror orelse if (@abs(pb.position[0]) < 0.0001) pb.id else 0;
            for (next.edges[0..next.edge_count]) |*q| if ((q.a == ma and q.b == mb) or (q.a == mb and q.b == ma)) {
                q.width_scale = width;
                q.depth_scale = depth;
            };
        }
        try next.validate();
        self.replace(next);
    }
    pub fn branchBlend(self: *Document, edge: usize, blend: ?f32) !void {
        if (edge >= self.edge_count) return error.InvalidEdge;
        if (blend) |value| if (!std.math.isFinite(value) or value < 0 or value > 0.5) return error.InvalidBranchBlend;
        var next = try self.clone();
        errdefer next.deinit();
        next.edges[edge].blend = blend;
        const e = next.edges[edge];
        const a = next.points[next.index(e.a).?];
        const b = next.points[next.index(e.b).?];
        if (next.symmetry) {
            const ma = a.mirror orelse if (@abs(a.position[0]) < 0.0001) a.id else 0;
            const mb = b.mirror orelse if (@abs(b.position[0]) < 0.0001) b.id else 0;
            for (next.edges[0..next.edge_count]) |*other| if ((other.a == ma and other.b == mb) or (other.a == mb and other.b == ma)) {
                other.blend = blend;
            };
        }
        try next.validate();
        self.replace(next);
    }
    pub fn branchNegative(self: *Document, edge: usize, negative: bool) !void {
        if (edge >= self.edge_count) return error.InvalidEdge;
        var next = try self.clone();
        errdefer next.deinit();
        next.edges[edge].negative = negative;
        const e = next.edges[edge];
        const a = next.points[next.index(e.a).?];
        const b = next.points[next.index(e.b).?];
        if (next.symmetry) {
            const ma = a.mirror orelse if (@abs(a.position[0]) < 0.0001) a.id else 0;
            const mb = b.mirror orelse if (@abs(b.position[0]) < 0.0001) b.id else 0;
            for (next.edges[0..next.edge_count]) |*other| if ((other.a == ma and other.b == mb) or (other.a == mb and other.b == ma)) {
                other.negative = negative;
            };
        }
        if (negative) next.generation.mode = .fused;
        try next.validate();
        self.replace(next);
    }
    pub fn setNegative(self: *Document, id: u32, negative: bool, structure: bool) !void {
        var next = try self.clone();
        errdefer next.deinit();
        const selected = try heap.alloc(bool, self.point_count);
        defer heap.free(selected);
        @memset(selected, false);
        selected[next.index(id) orelse return error.InvalidSelection] = true;
        var changed = true;
        while (changed) {
            changed = false;
            if (next.symmetry) for (next.pointSlice(), 0..) |p, i| {
                if (selected[i]) if (p.mirror) |m| {
                    const other = next.index(m).?;
                    if (!selected[other]) {
                        selected[other] = true;
                        changed = true;
                    }
                };
            };
            if (structure) for (next.edgeSlice()) |e| {
                const a = next.index(e.a).?;
                const b = next.index(e.b).?;
                if (selected[a] != selected[b]) {
                    selected[a] = true;
                    selected[b] = true;
                    changed = true;
                }
            };
        }
        for (next.points[0..next.point_count], 0..) |*p, i| if (selected[i]) {
            p.negative = negative;
        };
        if (structure) for (next.edges[0..next.edge_count]) |*e| {
            if (selected[next.index(e.a).?] and selected[next.index(e.b).?]) e.negative = negative;
        };
        if (negative) next.generation.mode = .fused;
        try next.validate();
        self.replace(next);
    }
    fn appendReflectedPoint(self: *Document, point: Point, axis: MirrorAxis) !usize {
        var copy = point;
        copy.position[@intFromEnum(axis)] *= -1;
        copy.mirror = null;
        copy.id = try self.add(copy.position, copy.radius);
        const index_ = self.point_count - 1;
        self.anim.data.scene.links[index_] = self.anim.data.scene.links[self.index(point.id).?];
        self.points[index_] = copy;
        return index_;
    }

    fn pairPoints(self: *Document, a: usize, b: usize) void {
        self.points[a].mirror = self.points[b].id;
        self.points[b].mirror = self.points[a].id;
    }

    fn copyEdge(self: *Document, edge: Edge, a: u32, b: u32) !usize {
        try self.connect(a, b);
        const i = self.edge_count - 1;
        self.edges[i] = edge;
        self.edges[i].a = a;
        self.edges[i].b = b;
        return i;
    }

    pub fn mirrorCopy(self: *Document, axis: MirrorAxis) !void {
        var next = try self.clone();
        errdefer next.deinit();
        const targets = try heap.alloc(usize, self.point_count);
        defer heap.free(targets);
        const coordinate = @intFromEnum(axis);
        for (self.pointSlice(), 0..) |p, i| {
            targets[i] = i;
            if (p.position[coordinate] == 0) continue;

            targets[i] = try next.appendReflectedPoint(p, axis);
            if (axis == .x and p.mirror == null) next.pairPoints(i, targets[i]);
        }
        // Keep an existing edit pair inside the copy when both partners are new.
        // A shared joint on the plane keeps its original partner.
        for (self.pointSlice(), 0..) |p, i| {
            if (targets[i] == i) continue;
            const partner = self.index(p.mirror orelse continue) orelse return error.InvalidMirror;
            if (targets[partner] != partner) next.points[targets[i]].mirror = next.points[targets[partner]].id;
        }
        for (self.edgeSlice()) |edge| {
            const a = self.index(edge.a) orelse return error.InvalidEdge;
            const b = self.index(edge.b) orelse return error.InvalidEdge;
            if (targets[a] == a and targets[b] == b) continue;
            _ = try next.copyEdge(edge, next.points[targets[a]].id, next.points[targets[b]].id);
        }
        next.syncAdded(self.point_count, self.edge_count);
        try next.validate();
        self.replace(next);
    }

    // Projects drawn with live symmetry off can have matching endpoints without
    // pair metadata. Prefer an explicit link, then a unique reflected control.
    fn splitMirrorEndpoint(self: *Document, id: u32) !u32 {
        const i = self.index(id) orelse return error.InvalidEdge;
        const p = self.points[i];
        if (p.mirror) |paired| return paired;
        if (@abs(p.position[0]) < 0.0001) return id;
        const reflected: Vec3 = .{ -p.position[0], p.position[1], p.position[2] };
        var match: ?usize = null;
        for (self.pointSlice(), 0..) |other, j| {
            if (other.mirror != null or other.negative != p.negative or !std.meta.eql(other.position, reflected)) continue;
            if (match != null) return error.AmbiguousMirrorPoint;
            match = j;
        }
        const j = match orelse try self.appendReflectedPoint(p, .x);
        self.pairPoints(i, j);
        return self.points[j].id;
    }

    pub fn splitBranch(self: *Document, edge: usize) !u32 {
        if (edge >= self.edge_count) return error.InvalidEdge;
        var next = try self.clone();
        errdefer next.deinit();
        const counterpart = if (self.symmetry) blk: {
            const e = self.edges[edge];
            const a = try next.splitMirrorEndpoint(e.a);
            const b = try next.splitMirrorEndpoint(e.b);
            break :blk next.edgeBetween(a, b) orelse try next.copyEdge(e, a, b);
        } else edge;
        const fresh = try next.insertMidpoint(edge);
        if (counterpart != edge) {
            const paired = try next.insertMidpoint(counterpart);
            next.pairPoints(next.index(fresh).?, next.index(paired).?);
        }
        next.syncAdded(self.point_count, self.edge_count);
        try next.validate();
        self.replace(next);
        return fresh;
    }

    fn insertMidpoint(self: *Document, edge: usize) !u32 {
        try self.reserveEdges(self.edge_count + 1);
        const e = self.edges[edge];
        const a = self.points[self.index(e.a).?];
        const b = self.points[self.index(e.b).?];
        var position: Vec3 = undefined;
        var size: Vec3 = undefined;
        for (0..3) |i| {
            position[i] = (a.position[i] + b.position[i]) * 0.5;
            size[i] = (a.size()[i] + b.size()[i]) * 0.5;
        }
        const id = try self.add(position, size[1] * 0.5);
        const joint = &self.points[self.point_count - 1];
        joint.width = if (size[0] == size[1]) null else size[0];
        joint.depth = if (size[2] == size[1]) null else size[2];
        joint.negative = e.negative;
        for (0..3) |i| joint.color[i] = (a.color[i] + b.color[i]) * 0.5;
        joint.blend = e.blend orelse if (a.blend != null or b.blend != null)
            ((a.blend orelse self.generation.blend) + (b.blend orelse self.generation.blend)) * 0.5
        else
            null;
        self.anim.data.scene.links[self.point_count - 1] = self.anim.data.scene.links[self.index(e.a).?];
        self.edges[edge].b = id;
        for (self.anim.shapes[0..self.anim.shape_count]) |*shape| {
            for (shape.target.edges[0..shape.target.edge_count]) |*branch| {
                if (!anim.Track.sameEdge(.{ branch.a, branch.b }, .{ e.a, e.b })) continue;
                branch.a = e.a;
                branch.b = id;
                break;
            }
        }
        self.edges[self.edge_count] = e;
        self.edges[self.edge_count].a = id;
        self.edge_count += 1;
        return id;
    }

    pub fn extend(self: *Document, id: u32, delta: Vec3) !u32 {
        // Work on a copy: capacity errors never leave half an edit.
        var next = try self.clone();
        errdefer next.deinit();
        const p = next.points[next.index(id) orelse return error.InvalidSelection];
        var position = p.position;
        for (0..3) |k| position[k] += delta[k];
        const fresh = try next.add(position, p.radius);
        next.points[next.index(fresh).?].width = p.width;
        next.points[next.index(fresh).?].depth = p.depth;
        next.points[next.index(fresh).?].negative = p.negative;
        next.points[next.index(fresh).?].color = p.color;
        try next.connect(id, fresh);
        next.edges[next.edge_count - 1].negative = p.negative;
        if (next.symmetry and (p.mirror != null or @abs(position[0]) > 0.0001)) {
            const mirror_parent = p.mirror orelse id;
            const other = try next.add(.{ -position[0], position[1], position[2] }, p.radius);
            next.points[next.index(other).?].width = next.points[next.index(fresh).?].width;
            next.points[next.index(other).?].depth = next.points[next.index(fresh).?].depth;
            next.points[next.index(other).?].negative = p.negative;
            next.points[next.index(other).?].color = next.points[next.index(mirror_parent).?].color;
            try next.connect(mirror_parent, other);
            next.edges[next.edge_count - 1].negative = p.negative;
            next.points[next.index(fresh).?].mirror = other;
            next.points[next.index(other).?].mirror = fresh;
        }
        next.syncAdded(self.point_count, self.edge_count);
        try next.validate();
        self.replace(next);
        return fresh;
    }
    pub fn disconnect(self: *Document, edge: usize) void {
        const removed = self.edges[edge];
        self.edge_count -= 1;
        @memmove(self.edges[edge..self.edge_count], self.edges[edge + 1 .. self.edge_count + 1]);
        for (self.anim.shapes[0..self.anim.shape_count]) |*shape| {
            const t = &shape.target;
            for (t.edges[0..t.edge_count], 0..) |branch, i| {
                if (!anim.Track.sameEdge(.{ branch.a, branch.b }, .{ removed.a, removed.b })) continue;
                t.edge_count -= 1;
                @memmove(t.edges[i..t.edge_count], t.edges[i + 1 .. t.edge_count + 1]);
                break;
            }
            shape.digest = shapeDigest(t);
        }
        self.pruneAnimation();
    }

    pub fn delete(self: *Document, id: u32) !void {
        const i = self.index(id) orelse return error.InvalidSelection;
        const other = if (self.symmetry) self.points[i].mirror else null;
        try patches_api.remove(self, id);
        var n: usize = 0;
        for (self.pointSlice(), 0..) |p, slot| if (p.id != id and p.id != (other orelse id)) {
            self.points[n] = p;
            self.anim.data.scene.links[n] = self.anim.data.scene.links[slot];
            self.anim.object_names[n] = self.anim.object_names[slot];
            n += 1;
        };
        @memset(self.anim.data.scene.links[n..self.point_count], .{});
        @memset(self.anim.object_names[n..self.point_count], .{});
        self.point_count = n;
        n = 0;
        for (self.edgeSlice()) |e| if (self.index(e.a) != null and self.index(e.b) != null) {
            self.edges[n] = e;
            n += 1;
        };
        self.edge_count = n;
        for (self.points[0..self.point_count]) |*p| if (p.mirror == id or p.mirror == other) {
            p.mirror = null;
        };
        if (self.anim.data.root) |root| if (root == id) {
            self.anim.data.root = null;
        };
        for (self.anim.shapes[0..self.anim.shape_count]) |*shape| {
            const t = &shape.target;
            n = 0;
            for (t.points[0..t.point_count]) |p| if (self.index(p.id)) |slot| {
                t.points[n] = p;
                t.points[n].mirror = self.points[slot].mirror;
                n += 1;
            };
            t.point_count = n;
            n = 0;
            for (t.edges[0..t.edge_count]) |e| if (self.index(e.a) != null and self.index(e.b) != null) {
                t.edges[n] = e;
                n += 1;
            };
            t.edge_count = n;
            shape.digest = shapeDigest(t);
        }
        self.pruneAnimation();
    }

    /// Drop animation state that references surfaces the document no longer
    /// has: bend tracks on deleted branches, an override on a deleted root.
    pub fn pruneAnimation(self: *Document) void {
        var n: usize = 0;
        const data = &self.anim.data;
        var used: usize = 0;
        for (data.tracks[0..data.track_count]) |track| {
            const keep = switch (track.kind) {
                .bend => self.edgeBetween(track.edge[0], track.edge[1]) != null,
                .weight => track.shape < self.anim.shape_count,
                .position => self.index(track.point) != null,
            };
            if (keep) {
                const items = track.keys(data);
                std.mem.copyForwards(anim.Key, data.pool[used..][0..items.len], items);
                data.tracks[n] = track;
                if (items.len > 0) data.tracks[n].first = used;
                used += items.len;
                n += 1;
            }
        }
        @memset(data.pool[used..data.used], .{ .frame = 0, .value = .{ .weight = 0 } });
        @memset(data.tracks[n..data.track_count], .{ .kind = .bend });
        data.used = used;
        self.anim.data.track_count = n;
        self.anim.data.fixup();
    }

    /// Capture a named target. The timeline shows an unkeyed row until
    /// a weight is animated. Baking checks exact mesh correspondence.
    pub fn captureShape(self: *Document, name: []const u8) !usize {
        if (name.len == 0 or name.len > max_shape_name) return error.ShapeNameTooLong;
        if (self.anim.shapeIndex(name) != null) return error.DuplicateShapeName;
        try storage.reserve(Shape, &self.anim.shapes, self.anim.shape_count + 1);
        const shape_at = self.anim.shape_count;
        const target = try ShapeTarget.init(self.pointSlice(), self.edgeSlice());
        self.anim.shapes[shape_at] = .{ .name_len = name.len, .name = @splat(0), .digest = shapeDigest(&target), .target = target };
        @memcpy(self.anim.shapes[shape_at].name[0..name.len], name);
        self.anim.shape_count = shape_at + 1;
        try self.validate();
        return shape_at;
    }

    /// Remove a shape and its weight track; remaining weight tracks re-point.
    pub fn deleteShape(self: *Document, shape_at: usize) !void {
        if (shape_at >= self.anim.shape_count) return error.InvalidShape;
        self.anim.shapes[shape_at].target.deinit();
        var n: usize = 0;
        for (self.anim.shapes[0..self.anim.shape_count], 0..) |shape, i| {
            if (i == shape_at) continue;
            self.anim.shapes[n] = shape;
            n += 1;
        }
        self.anim.shape_count = n;
        // Re-point survivors and push the removed row out of range so the
        // prune drops it; then remap and prune happen in the honest order.
        for (self.anim.data.tracks[0..self.anim.data.track_count]) |*track| {
            if (track.kind != .weight) continue;
            if (track.shape == shape_at) {
                track.shape = self.anim.shape_count;
            } else if (track.shape > shape_at) {
                track.shape -= 1;
            }
        }
        self.pruneAnimation();
        self.anim.data.fixup();
        try self.validate();
    }

    /// Recompute derived animation bookkeeping after any direct mutation.
    pub fn fixupAnimation(self: *Document) void {
        self.pruneAnimation();
    }

    fn validateAnimation(self: *const Document) !void {
        const roots = try self.objectRoots(heap);
        defer heap.free(roots);
        try self.anim.data.scene.validate(self, roots);
        try anim.validate(&self.anim.data, self.anim.shape_count);
        if (self.anim.data.root) |root| if (self.index(root) == null) return error.InvalidRoot;
        const motion_roots = try heap.alloc(bool, self.point_count);
        defer heap.free(motion_roots);
        @memset(motion_roots, false);
        for (self.anim.data.tracks[0..self.anim.data.track_count]) |*track| switch (track.kind) {
            .bend => if (self.edgeBetween(track.edge[0], track.edge[1]) == null) return error.InvalidTrack,
            .weight => {},
            .position => {
                const point = self.index(track.point) orelse return error.InvalidTrack;
                const root = self.index(roots[point]).?;
                if (motion_roots[root]) return error.ConflictingObjectAnimation;
                motion_roots[root] = true;
            },
        };
        for (self.anim.shapes[0..self.anim.shape_count]) |*shape| {
            if (shape.name_len == 0 or shape.name_len > max_shape_name) return error.InvalidAnimation;
            if (shapeDigest(&shape.target) != shape.digest) return error.InvalidAnimation;
            if (shape.target.point_count != self.point_count or shape.target.edge_count != self.edge_count) return error.ShapeTargetTopology;
            for (shape.target.points[0..shape.target.point_count]) |p| {
                if (self.index(p.id) == null) return error.ShapeTargetTopology;
                for (p.position) |v| if (!std.math.isFinite(v) or @abs(v) > 100) return error.ShapeTargetTopology;
                if (!std.math.isFinite(p.radius) or p.radius < 0.02 or p.radius > 3) return error.ShapeTargetTopology;
                if (p.negative and self.generation.mode != .fused) return error.SubtractionRequiresFused;
                for (p.color) |v| if (!std.math.isFinite(v) or v < 0 or v > 1) return error.ShapeTargetTopology;
            }
            for (shape.target.points[0..shape.target.point_count], 0..) |p, i| {
                for (shape.target.points[0..i]) |q| if (p.id == q.id) return error.ShapeTargetTopology;
                const live = self.points[self.index(p.id).?];
                if (live.width == null) if (p.width != null) return error.ShapeTargetTopology;
                if (live.depth == null) if (p.depth != null) return error.ShapeTargetTopology;
                if (live.blend == null) if (p.blend != null) return error.ShapeTargetTopology;
            }
            for (shape.target.edges[0..shape.target.edge_count], 0..) |e, i| {
                if (self.edgeBetween(e.a, e.b) == null) return error.ShapeTargetTopology;
                for (shape.target.edges[0..i]) |q| if ((e.a == q.a and e.b == q.b) or (e.a == q.b and e.b == q.a)) return error.ShapeTargetTopology;
                if (e.negative and self.generation.mode != .fused) return error.SubtractionRequiresFused;
            }
        }
    }
    pub fn validate(self: *const Document) !void {
        if (!std.math.isFinite(self.generation.cell_size) or self.generation.cell_size < 0.005 or self.generation.cell_size > 0.5 or !std.math.isFinite(self.generation.blend) or self.generation.blend < 0 or self.generation.blend > 0.5) return error.InvalidGenerationSettings;
        if (self.segments < 6 or self.segments > 64 or self.rings < 4 or self.rings > 48) return error.InvalidLimits;
        var highest_id: u32 = 0;
        for (self.pointSlice(), 0..) |p, i| {
            if (p.id == 0 or p.id >= self.next_id) return error.InvalidIdentity;
            if (p.id <= highest_id) {
                for (self.points[0..i]) |q| if (p.id == q.id) return error.DuplicateIdentity;
            }
            highest_id = @max(highest_id, p.id);
            for (p.position) |v| if (!std.math.isFinite(v) or @abs(v) > 100) return error.InvalidPosition;
            if (!std.math.isFinite(p.radius) or p.radius < 0.02 or p.radius > 3) return error.InvalidRadius;
            if (p.blend) |value| if (!std.math.isFinite(value) or value < 0 or value > 0.5) return error.InvalidPointBlend;
            for (p.color) |v| if (!std.math.isFinite(v) or v < 0 or v > 1) return error.InvalidColor;
            for (p.size()) |v| if (!std.math.isFinite(v) or v < 0.04 or v > 6) return error.InvalidDimensions;
            if (p.negative and self.generation.mode != .fused) return error.SubtractionRequiresFused;
            if (p.mirror) |m| {
                const j = self.index(m) orelse return error.InvalidMirror;
                if (m == p.id or self.points[j].mirror != p.id) return error.InvalidMirror;
            }
        }
        for (self.edgeSlice(), 0..) |e, i| {
            if (!std.math.isFinite(e.width_scale) or !std.math.isFinite(e.depth_scale) or e.width_scale < 0.1 or e.width_scale > 3 or e.depth_scale < 0.1 or e.depth_scale > 3) return error.InvalidBranchScale;
            if (e.blend) |value| if (!std.math.isFinite(value) or value < 0 or value > 0.5) return error.InvalidBranchBlend;
            if (e.negative and self.generation.mode != .fused) return error.SubtractionRequiresFused;
            if (e.a == e.b or self.index(e.a) == null or self.index(e.b) == null) return error.InvalidEdge;
            const a = self.points[self.index(e.a).?].position;
            const b = self.points[self.index(e.b).?].position;
            var length: f32 = 0;
            for (0..3) |k| length += (a[k] - b[k]) * (a[k] - b[k]);
            if (length < 0.000001) return error.CollapsedEdge;
            for (self.edges[0..i]) |q| if ((e.a == q.a and e.b == q.b) or (e.a == q.b and e.b == q.a)) return error.DuplicateEdge;
        }
        try self.validateAnimation();
        try patches_api.validate(self);
    }
    /// Control-structure equality: everything but animation state. Feeds the
    /// two-revision commit classification.
    pub fn controlEql(self: *const Document, other: *const Document) bool {
        if (self.patches.len != other.patches.len) return false;
        for (self.patches, other.patches) |a, b| if (a.point != b.point or a.columns != b.columns or a.rows != b.rows or a.steps != b.steps or !a.keysEqual(b) or !storage.equal(Vec3, a.controls, b.controls)) return false;
        if (self.point_count != other.point_count or self.edge_count != other.edge_count or self.next_id != other.next_id or self.symmetry != other.symmetry or self.segments != other.segments or self.rings != other.rings or !std.meta.eql(self.generation, other.generation)) return false;
        for (self.pointSlice(), other.pointSlice()) |a, b| if (!std.meta.eql(a, b)) return false;
        for (self.edgeSlice(), other.edgeSlice()) |a, b| if (!std.meta.eql(a, b)) return false;
        return true;
    }
    pub fn eql(self: *const Document, other: *const Document) bool {
        return self.controlEql(other) and self.anim.eql(&other.anim, self.point_count);
    }
    pub fn encode(self: *const Document, a: std.mem.Allocator) ![]u8 {
        try self.validate();
        var animation = try self.animDiskOwned(a);
        defer if (animation) |*owned| freeAnimDiskOwned(a, owned);
        const encoded = try std.json.Stringify.valueAlloc(a, Disk{
            // Older v6 readers have fixed geometry arrays.
            .surfaces = if (self.patches.len > 0) self.patches else null,
            .version = if (patches_api.advanced(self)) 9 else if (self.patches.len > 0) 8 else if (animation == null and self.point_count <= 128 and self.edge_count <= 256) 6 else 7,
            .next_id = self.next_id,
            .symmetry = self.symmetry,
            .segments = self.segments,
            .rings = self.rings,
            .generation = self.generation,
            .points = self.pointSlice(),
            .edges = self.edgeSlice(),
            .animation = if (animation) |owned| owned.disk else null,
        }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
        errdefer a.free(encoded);
        if (encoded.len > file_limit) return error.ProjectTooLarge;
        return encoded;
    }

    /// Serialized animation, allocations owned together; null when the state
    /// is exactly the default, so static models keep their clean file diffs.
    fn animDiskOwned(self: *const Document, a: std.mem.Allocator) !?AnimDiskOwned {
        const state = &self.anim;
        var names: std.ArrayList(ObjectNameDisk) = .empty;
        defer names.deinit(a);
        for (self.pointSlice(), 0..) |p, i| {
            const name = state.object_names[i].text();
            if (name.len > 0) try names.append(a, .{ .point = p.id, .name = name });
        }
        if (!state.data.scene.active() and names.items.len == 0 and state.data.track_count == 0 and state.shape_count == 0 and state.data.root == null and state.data.clock.fps == 30 and state.data.clock.loop == null and state.data.export_range == null and !state.data.export_full) return null;
        var owned: AnimDiskOwned = .{ .disk = .{}, .shapes = &.{}, .keys = &.{}, .digests = &.{} };
        errdefer freeAnimDiskOwned(a, &owned);
        if (state.data.scene.active()) owned.disk.hierarchy = try state.data.scene.disk(self, a);
        if (names.items.len != 0) owned.disk.object_names = try names.toOwnedSlice(a);
        owned.digests = try a.alloc(u8, 16 * state.shape_count);
        const shapes = try a.alloc(ShapeDisk, state.shape_count);
        owned.shapes = shapes;
        for (shapes, 0..) |*sd, i| {
            const shape = &state.shapes[i];
            sd.* = .{ .name = shape.name[0..shape.name_len], .target = .{ .points = shape.target.points[0..shape.target.point_count], .edges = shape.target.edges[0..shape.target.edge_count] } };
            sd.digest = std.fmt.bufPrint(owned.digests[16 * i .. 16 * i + 16], "{x:0>16}", .{shape.digest}) catch unreachable;
        }
        owned.disk.shapes = shapes;
        var total_keys: usize = 0;
        for (state.data.tracks[0..state.data.track_count]) |*t| total_keys += t.key_count;
        const keys = try a.alloc(KeyDisk, total_keys);
        owned.keys = keys;
        const tracks = try a.alloc(TrackDisk, state.data.track_count);
        var used: usize = 0;
        for (tracks, 0..) |*td, i| {
            const track = &state.data.tracks[i];
            td.* = .{ .kind = switch (track.kind) {
                .bend => .bend,
                .weight => .weight,
                .position => .position,
            }, .edge = track.edge, .interp = switch (track.interp) {
                .step => .step,
                .linear => .linear,
                .cubic => .cubic,
            } };
            const start = used;
            used += track.key_count;
            td.keys = keys[start..used];
            for (track.keys(&state.data), 0..) |key, k| {
                keys[start + k] = .{ .frame = key.frame };
                switch (key.value) {
                    .bend => |r| keys[start + k].radians = r,
                    .weight => |w| keys[start + k].weight = w,
                    .position => |position| keys[start + k].position = position,
                }
            }
            if (track.kind == .weight) td.shape = state.shapes[track.shape].name[0..state.shapes[track.shape].name_len];
            if (track.kind == .position) td.point = track.point;
            if (track.label.text().len != 0) td.label = track.label.text();
        }
        owned.disk.tracks = tracks;
        owned.disk.fps = state.data.clock.fps;
        owned.disk.root = state.data.root;
        if (state.data.clock.loop) |l| owned.disk.loop = .{ .first = l.first, .last = l.last };
        if (state.data.export_range) |r| owned.disk.export_range = .{ .first = r.first, .last = r.last };
        if (state.data.export_full) owned.disk.export_full = true;
        return owned;
    }

    /// Fill runtime animation state from the parsed disk form.
    fn applyAnim(self: *Document, disk: AnimDisk) !void {
        const data = &self.anim.data;
        if (disk.hierarchy) |h| try data.scene.load(self, h);
        data.clock.fps = disk.fps;
        data.clock.loop = if (disk.loop) |l| anim.Loop{ .first = l.first, .last = l.last } else null;
        data.root = disk.root;
        if (disk.export_range) |r| data.export_range = .{ .first = r.first, .last = r.last };
        data.export_full = disk.export_full orelse false;
        for (disk.object_names orelse &.{}) |entry| {
            const i = self.index(entry.point) orelse return error.InvalidSelection;
            const name = try anim.LayerName.init(entry.name);
            if (name.text().len == 0 or self.anim.object_names[i].text().len != 0) return error.InvalidLayerName;
            self.anim.object_names[i] = name;
        }
        try storage.reserve(Shape, &self.anim.shapes, disk.shapes.len);
        for (disk.shapes, 0..) |sd, i| {
            if (sd.name.len == 0 or sd.name.len > max_shape_name) return error.InvalidAnimation;
            for (self.anim.shapes[0..i]) |other| {
                if (std.mem.eql(u8, other.name[0..other.name_len], sd.name)) return error.InvalidAnimation;
            }
            if (sd.digest.len != 16) return error.InvalidAnimation;
            const digest = std.fmt.parseInt(u64, sd.digest, 16) catch return error.InvalidAnimation;
            const target = try ShapeTarget.init(sd.target.points, sd.target.edges);
            errdefer target.deinit();
            if (shapeDigest(&target) != digest) return error.InvalidAnimation;
            self.anim.shapes[i] = .{ .name_len = sd.name.len, .name = @splat(0), .digest = digest, .target = target };
            self.anim.shape_count += 1;
            @memcpy(self.anim.shapes[i].name[0..sd.name.len], sd.name);
        }
        if (disk.tracks.len > self.point_count + self.edge_count + self.anim.shape_count) return error.InvalidTrack;
        try data.reserveTracks(disk.tracks.len);
        for (disk.tracks, 0..) |td, i| {
            var track = switch (td.kind) {
                .position => anim.Track{ .kind = .position, .point = td.point orelse return error.InvalidTrack },
                .bend => anim.Track.bendTrack(td.edge),
                .weight => blk: {
                    const shape_at = self.anim.shapeIndex(td.shape) orelse return error.InvalidAnimation;
                    break :blk anim.Track.weightTrack(shape_at);
                },
            };
            if (td.label) |label| {
                if (track.kind == .position) return error.InvalidLayerName;
                track.label = try anim.LayerName.init(label);
            }
            track.interp = switch (td.interp) {
                .step => .step,
                .linear => .linear,
                .cubic => .cubic,
            };
            for (td.keys) |key| {
                const fields = @as(u8, @intFromBool(key.radians != null)) + @as(u8, @intFromBool(key.weight != null)) + @as(u8, @intFromBool(key.position != null));
                if (fields != 1) return error.InvalidAnimation;
                const value: anim.Value = if (key.radians) |r| .{ .bend = r } else if (key.weight) |w| .{ .weight = w } else .{ .position = key.position.? };
                try track.setKey(data, .{ .frame = key.frame, .value = value });
            }
            self.anim.data.tracks[i] = track;
        }
        self.anim.data.track_count = disk.tracks.len;
        data.fixup();
        try anim.validate(data, self.anim.shape_count);
    }
    pub fn decode(a: std.mem.Allocator, input: []const u8) !Document {
        const json = if (format.isCompressed(input)) try format.unpack(a, input) else null;
        defer if (json) |buf| a.free(buf);
        const bytes = json orelse input;
        if (bytes.len > file_limit) return error.ProjectTooLarge;
        const header = try std.json.parseFromSlice(struct { version: u32 }, a, bytes, .{ .ignore_unknown_fields = true });
        defer header.deinit();
        var doc: Document = .{};
        errdefer doc.deinit();
        switch (header.value.version) {
            1 => {
                const parsed = try std.json.parseFromSlice(LegacyDisk, a, bytes, .{});
                defer parsed.deinit();
                const disk = parsed.value;
                try doc.reservePoints(disk.points.len);
                try doc.reserveEdges(disk.edges.len);
                doc.next_id = disk.next_id;
                doc.symmetry = disk.symmetry;
                doc.segments = disk.segments;
                doc.rings = disk.rings;
                for (disk.points, 0..) |p, i| doc.points[i] = .{ .id = p.id, .position = p.position, .radius = p.radius, .mirror = p.mirror };
                for (disk.edges, 0..) |e, i| doc.edges[i] = .{ .a = e.a, .b = e.b };
                doc.point_count = disk.points.len;
                doc.edge_count = disk.edges.len;
            },
            2 => {
                const parsed = try std.json.parseFromSlice(V2Disk, a, bytes, .{});
                defer parsed.deinit();
                const disk = parsed.value;
                doc = .{ .next_id = disk.next_id, .symmetry = disk.symmetry, .segments = disk.segments, .rings = disk.rings, .generation = .{ .mode = disk.generation.mode, .cell_size = disk.generation.cell_size, .blend = disk.generation.blend }, .point_count = disk.points.len, .edge_count = disk.edges.len };
                try doc.reservePoints(disk.points.len);
                try doc.reserveEdges(disk.edges.len);
                for (disk.points, 0..) |p, i| doc.points[i] = .{ .id = p.id, .position = p.position, .radius = p.radius, .mirror = p.mirror, .width = p.width, .depth = p.depth, .negative = p.negative };
                for (disk.edges, 0..) |e, i| doc.edges[i] = .{ .a = e.a, .b = e.b, .width_scale = e.width_scale, .depth_scale = e.depth_scale, .negative = e.negative };
            },
            3 => {
                const parsed = try std.json.parseFromSlice(V3Disk, a, bytes, .{});
                defer parsed.deinit();
                const disk = parsed.value;
                doc = .{ .next_id = disk.next_id, .symmetry = disk.symmetry, .segments = disk.segments, .rings = disk.rings, .generation = .{ .mode = disk.generation.mode, .cell_size = disk.generation.cell_size, .blend = disk.generation.blend }, .point_count = disk.points.len, .edge_count = disk.edges.len };
                try doc.reservePoints(disk.points.len);
                try doc.reserveEdges(disk.edges.len);
                for (disk.points, 0..) |p, i| doc.points[i] = .{ .id = p.id, .position = p.position, .radius = p.radius, .mirror = p.mirror, .width = p.width, .depth = p.depth, .negative = p.negative, .color = p.color };
                for (disk.edges, 0..) |e, i| doc.edges[i] = .{ .a = e.a, .b = e.b, .width_scale = e.width_scale, .depth_scale = e.depth_scale, .negative = e.negative };
            },
            4 => {
                const parsed = try std.json.parseFromSlice(V4Disk, a, bytes, .{});
                defer parsed.deinit();
                const disk = parsed.value;
                doc = .{ .next_id = disk.next_id, .symmetry = disk.symmetry, .segments = disk.segments, .rings = disk.rings, .generation = disk.generation, .point_count = disk.points.len, .edge_count = disk.edges.len };
                try doc.reservePoints(disk.points.len);
                try doc.reserveEdges(disk.edges.len);
                for (disk.points, 0..) |p, i| doc.points[i] = .{ .id = p.id, .position = p.position, .radius = p.radius, .mirror = p.mirror, .width = p.width, .depth = p.depth, .negative = p.negative, .color = p.color };
                for (disk.edges, 0..) |e, i| doc.edges[i] = .{ .a = e.a, .b = e.b, .width_scale = e.width_scale, .depth_scale = e.depth_scale, .negative = e.negative };
            },
            5 => {
                const parsed = try std.json.parseFromSlice(V5Disk, a, bytes, .{});
                defer parsed.deinit();
                const disk = parsed.value;
                doc = .{ .next_id = disk.next_id, .symmetry = disk.symmetry, .segments = disk.segments, .rings = disk.rings, .generation = disk.generation, .point_count = disk.points.len, .edge_count = disk.edges.len };
                try doc.reservePoints(disk.points.len);
                try doc.reserveEdges(disk.edges.len);
                @memcpy(doc.points[0..doc.point_count], disk.points);
                for (disk.edges, 0..) |e, i| doc.edges[i] = .{ .a = e.a, .b = e.b, .width_scale = e.width_scale, .depth_scale = e.depth_scale, .negative = e.negative };
            },
            6, 7, 8, 9 => {
                const parsed = try std.json.parseFromSlice(Disk, a, bytes, .{});
                defer parsed.deinit();
                const disk = parsed.value;
                doc = .{ .next_id = disk.next_id, .symmetry = disk.symmetry, .segments = disk.segments, .rings = disk.rings, .generation = disk.generation, .point_count = disk.points.len, .edge_count = disk.edges.len };
                try doc.reservePoints(disk.points.len);
                try doc.reserveEdges(disk.edges.len);
                @memcpy(doc.points[0..doc.point_count], disk.points);
                @memcpy(doc.edges[0..doc.edge_count], disk.edges);
                for (disk.surfaces orelse &.{}) |patch| {
                    if (disk.version < 8 or patches_api.find(&doc, patch.point) != null) return error.InvalidSurface;
                    try patches_api.put(&doc, patch);
                }
                if (disk.animation) |animation| try doc.applyAnim(animation);
                if (disk.version < 9 and patches_api.advanced(&doc)) return error.InvalidSurface;
                // Recompute derived clock state without pruning: a file with
                // a dangling track is rejected by validate(), not repaired.
                doc.anim.data.fixup();
            },
            else => return error.UnsupportedVersion,
        }
        try doc.validate();
        return doc;
    }
};
/// Snapshots on either side of the cursor share a memory budget. Undo and
/// redo exchange ownership with the active document without allocating.
pub const History = struct {
    a: std.mem.Allocator,
    snapshots: std.Deque(*Document) = .empty,
    undo_count: usize = 0,
    bytes: usize = 0,
    budget: usize = 128 * 1024 * 1024,

    pub fn init(a: std.mem.Allocator) History {
        return .{ .a = a };
    }

    pub fn redoCount(self: *const History) usize {
        return self.snapshots.len - self.undo_count;
    }

    fn size(doc: *const Document) usize {
        const data = &doc.anim.data;
        var total: usize = @sizeOf(Document) + @sizeOf(*Document);
        for (doc.patches) |patch| {
            total += std.mem.sliceAsBytes(patch.controls).len;
            if (patch.keys) |keys| total += keys.len * (@sizeOf(patches_api.Key) + std.mem.sliceAsBytes(patch.controls).len);
        }
        inline for (.{ doc.patches, doc.points, doc.edges, doc.anim.object_names, doc.anim.shapes, data.pool, data.tracks, data.scene.items, data.scene.links, data.scene.keys }) |buf| {
            total += std.mem.sliceAsBytes(buf).len;
        }
        for (doc.anim.shapes[0..doc.anim.shape_count]) |*shape| {
            total += std.mem.sliceAsBytes(shape.target.points).len + std.mem.sliceAsBytes(shape.target.edges).len;
        }
        return total;
    }

    fn release(self: *History, snapshot: *Document) void {
        self.bytes -= size(snapshot);
        snapshot.deinit();
        self.a.destroy(snapshot);
    }

    fn trim(self: *History) void {
        while (self.bytes > self.budget) {
            if (self.undo_count > self.redoCount()) {
                self.release(self.snapshots.popFront().?);
                self.undo_count -= 1;
            } else self.release(self.snapshots.popBack().?);
        }
    }

    pub fn deinit(self: *History) void {
        while (self.snapshots.popBack()) |doc| self.release(doc);
        self.snapshots.deinit(self.a);
    }

    fn append(self: *History, before: *const Document) !void {
        const snapshot = try self.a.create(Document);
        errdefer self.a.destroy(snapshot);
        snapshot.* = try before.clone();
        errdefer snapshot.deinit();
        try self.snapshots.pushBack(self.a, snapshot);
        self.bytes += size(snapshot);
        self.undo_count += 1;
        self.trim();
    }

    pub fn record(self: *History, before: *const Document) void {
        while (self.redoCount() > 0) self.release(self.snapshots.popBack().?);
        self.append(before) catch {
            // Never undo across an edit whose snapshot could not be kept.
            while (self.snapshots.popBack()) |doc| self.release(doc);
            self.undo_count = 0;
        };
    }

    fn exchange(self: *History, doc: *Document, index: usize) void {
        const other = self.snapshots.at(index);
        self.bytes -= size(other);
        std.mem.swap(Document, other, doc);
        self.bytes += size(other);
        self.trim();
    }

    pub fn undo(self: *History, doc: *Document) bool {
        if (self.undo_count == 0) return false;
        self.undo_count -= 1;
        self.exchange(doc, self.undo_count);
        return true;
    }

    pub fn redo(self: *History, doc: *Document) bool {
        if (self.redoCount() == 0) return false;
        self.undo_count += 1;
        self.exchange(doc, self.undo_count - 1);
        return true;
    }
};

test "symmetry, branching, delete and history survive project roundtrip" {
    const a = std.testing.allocator;
    var d = Document.figure();
    defer d.deinit();
    const original = try d.encode(a);
    defer a.free(original);
    var h = try a.create(History);
    defer a.destroy(h);
    h.* = History.init(a);
    defer h.deinit();
    h.record(&d);
    const id = try d.extend(7, .{ -0.3, 0.2, 0 });
    try d.move(id, .{ -1.6, 0.5, 0.2 });
    try d.radius(id, 0.24);
    try d.validate();
    const bytes = try d.encode(a);
    defer a.free(bytes);
    var reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expectEqual(d.point_count, reopened.point_count);
    try reopened.delete(id);
    try reopened.validate();
    try std.testing.expectEqual(@as(usize, 16), reopened.point_count);
    try std.testing.expect(h.undo(&d));
    const restored = try d.encode(a);
    defer a.free(restored);
    try std.testing.expectEqualStrings(original, restored);
    try std.testing.expect(h.redo(&d));
    try std.testing.expectEqual(@as(usize, 18), d.point_count);
}
test "malformed project and failed edits preserve document" {
    const a = std.testing.allocator;
    var d = Document.figure();
    defer d.deinit();
    try std.testing.expectError(error.InvalidRadius, d.radius(1, std.math.nan(f32)));
    d.edges[0].b = 999;
    try std.testing.expectError(error.InvalidEdge, d.validate());
    try std.testing.expectError(error.MissingField, Document.decode(a, "{\"oops\":1}"));
}

test "capacity and collapsed-edge failures are atomic" {
    var d = Document.figure();
    defer d.deinit();
    const before = try d.clone();
    defer before.deinit();
    try std.testing.expectError(error.CollapsedEdge, d.move(4, d.points[2].position));
    try std.testing.expect(d.eql(&before));
    d.next_id = std.math.maxInt(u32) - 1;
    const full = try d.clone();
    defer full.deinit();
    try std.testing.expectError(error.PointLimit, d.extend(7, .{ -0.4, 0, 0 }));
    try std.testing.expect(d.eql(&full));
}

test "version migration, anisotropic profiles and subtractive structures roundtrip" {
    const a = std.testing.allocator;
    const legacy = "{\"version\":1,\"next_id\":2,\"symmetry\":false,\"segments\":12,\"rings\":8,\"points\":[{\"id\":1,\"position\":[0,0,0],\"radius\":0.5}],\"edges\":[]}";
    var doc = try Document.decode(a, legacy);
    defer doc.deinit();
    try std.testing.expectEqual(Mode.ordinary, doc.generation.mode);
    try std.testing.expectEqual(@as(f32, 1), doc.points[0].size()[0]);
    try doc.dimensions(1, .{ 1.8, 1.2, 0.4 });
    const next = try doc.extend(1, .{ 0, 1, 0 });
    try doc.branchScale(0, 1.3, 0.6);
    try doc.setNegative(next, true, true);
    try std.testing.expect(doc.points[0].negative and doc.points[1].negative and doc.edges[0].negative);
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
    const before = try doc.clone();
    defer before.deinit();
    try std.testing.expectError(error.InvalidDimensions, doc.dimensions(1, .{ 0, 1, 1 }));
    try std.testing.expect(doc.eql(&before));
    try std.testing.expectError(error.UnsupportedVersion, Document.decode(a, "{\"version\":10,\"points\":[],\"edges\":[]}"));
}

test "object colors isolate disconnected structures and survive history and format migration" {
    const a = std.testing.allocator;
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    const one = try doc.add(.{ -1, 0, 0 }, 0.3);
    const two = try doc.extend(one, .{ 0, 1, 0 });
    const other = try doc.add(.{ 1, 0, 0 }, 0.3);
    const before = try doc.clone();
    defer before.deinit();
    try doc.setObjectColor(two, .{ 0.1, 0.6, 1 });
    try std.testing.expectEqual(@as(f32, 0.1), doc.points[doc.index(one).?].color[0]);
    try std.testing.expectEqual(color.default_srgb, doc.points[doc.index(other).?].color);
    const child = try doc.extend(two, .{ 0, 1, 0 });
    try std.testing.expectEqual(doc.points[0].color, doc.points[doc.index(child).?].color);
    const encoded = try doc.encode(a);
    defer a.free(encoded);
    const reopened = try Document.decode(a, encoded);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
    const stable = try doc.clone();
    defer stable.deinit();
    try std.testing.expectError(error.InvalidColor, doc.setObjectColor(one, .{ 1.1, 0, 0 }));
    try std.testing.expect(doc.eql(&stable));
    try std.testing.expect(!doc.eql(&before));
}

test "mirrored branch children inherit their own parent object's color" {
    var doc: Document = .{};
    defer doc.deinit();
    const one = try doc.add(.{ -1, 0, 0 }, 0.3);
    const two = try doc.add(.{ 1, 0, 0 }, 0.3);
    doc.points[0].mirror = two;
    doc.points[1].mirror = one;
    try doc.setObjectColor(one, .{ 0.1, 0.5, 0.9 });
    try doc.setObjectColor(two, .{ 0.9, 0.7, 0.1 });
    const fresh = try doc.extend(one, .{ 0, 0.6, 0 });
    const counterpart = doc.points[doc.index(fresh).?].mirror.?;
    try std.testing.expectEqual(doc.points[0].color, doc.points[doc.index(fresh).?].color);
    try std.testing.expectEqual(doc.points[1].color, doc.points[doc.index(counterpart).?].color);
}
test "version 2 projects migrate with the previous warm object color" {
    const a = std.testing.allocator;
    const bytes = "{\"version\":2,\"next_id\":2,\"symmetry\":false,\"segments\":16,\"rings\":12,\"generation\":{},\"points\":[{\"id\":1,\"position\":[0,0,0],\"radius\":0.4}],\"edges\":[]}";
    const doc = try Document.decode(a, bytes);
    defer doc.deinit();
    try std.testing.expectEqual(color.default_srgb, doc.points[0].color);
}

test "point blend overrides are local, mirrored deliberately, resettable and persistent" {
    const a = std.testing.allocator;
    var doc = Document.figure();
    defer doc.deinit();
    const global = doc.generation.blend;
    try doc.setPointBlend(7, 0.25);
    try std.testing.expectEqual(@as(?f32, 0.25), doc.points[6].blend);
    try std.testing.expectEqual(@as(?f32, 0.25), doc.points[9].blend);
    try std.testing.expectEqual(@as(?f32, null), doc.points[0].blend);
    try std.testing.expectEqual(global, doc.generation.blend);
    doc.symmetry = false;
    try doc.setPointBlend(7, 0);
    try std.testing.expectEqual(@as(?f32, 0), doc.points[6].blend);
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
    const before = try doc.clone();
    defer before.deinit();
    try std.testing.expectError(error.InvalidPointBlend, doc.setPointBlend(7, std.math.nan(f32)));
    try std.testing.expect(doc.eql(&before));
    try doc.setPointBlend(7, null);
    try std.testing.expectEqual(@as(?f32, null), doc.points[6].blend);
}

test "branch blends preserve point settings, mirror, reset, history and roundtrip" {
    const a = std.testing.allocator;
    var doc = Document.figure();
    defer doc.deinit();
    try doc.setPointBlend(5, 0.12);
    const before = try doc.clone();
    defer before.deinit();
    try doc.branchBlend(3, 0.3); // 2->5 mirrors 2->8.
    try std.testing.expectEqual(@as(?f32, 0.3), doc.edges[3].blend);
    try std.testing.expectEqual(@as(?f32, 0.3), doc.edges[6].blend);
    try std.testing.expectEqual(@as(?f32, null), doc.edges[4].blend);
    try std.testing.expectEqual(before.points[4].blend, doc.points[4].blend);
    try std.testing.expectEqual(before.generation.blend, doc.generation.blend);
    var history = History.init(a);
    defer history.deinit();
    history.record(&before);
    const edited = try doc.clone();
    defer edited.deinit();
    try std.testing.expect(history.undo(&doc));
    try std.testing.expect(doc.eql(&before));
    try std.testing.expect(history.redo(&doc));
    try std.testing.expect(doc.eql(&edited));
    doc.symmetry = false;
    try doc.branchBlend(3, 0);
    try std.testing.expectEqual(@as(?f32, 0), doc.edges[3].blend);
    try std.testing.expectEqual(@as(?f32, 0.3), doc.edges[6].blend);
    const encoded = try doc.encode(a);
    defer a.free(encoded);
    const decoded = try Document.decode(a, encoded);
    defer decoded.deinit();
    try std.testing.expect(doc.eql(&decoded));
    const valid = try doc.clone();
    defer valid.deinit();
    try std.testing.expectError(error.InvalidBranchBlend, doc.branchBlend(3, std.math.nan(f32)));
    try std.testing.expectError(error.InvalidBranchBlend, doc.branchBlend(3, 0.51));
    try std.testing.expectError(error.InvalidEdge, doc.branchBlend(doc.edge_count, 0.1));
    try std.testing.expect(doc.eql(&valid));
    try doc.branchBlend(3, null);
    try std.testing.expectEqual(@as(?f32, null), doc.edges[3].blend);
}

test "branch translation is atomic, rigid and preserves settings and neighbors" {
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    const a = try doc.add(.{ 0, 0, 0 }, 0.2);
    const b = try doc.add(.{ 1, 0, 0 }, 0.3);
    try doc.connect(a, b);
    try doc.branchBlend(0, 0.2);
    const before = try doc.clone();
    defer before.deinit();
    try doc.translateBranch(0, .{ 1, 0, 0 }); // First endpoint passes through the old second position.
    try std.testing.expectEqual(Vec3{ 1, 0, 0 }, doc.points[0].position);
    try std.testing.expectEqual(Vec3{ 2, 0, 0 }, doc.points[1].position);
    try std.testing.expectEqual(before.edges[0], doc.edges[0]);
    const neighbor = try doc.add(.{ 0, 0, 0 }, 0.2);
    try doc.connect(a, neighbor);
    const valid = try doc.clone();
    defer valid.deinit();
    try std.testing.expectError(error.CollapsedEdge, doc.translateBranch(0, .{ -1, 0, 0 }));
    try std.testing.expectError(error.InvalidPosition, doc.translateBranch(0, .{ 100, 0, 0 }));
    try std.testing.expectError(error.InvalidPosition, doc.translateBranch(0, .{ std.math.nan(f32), 0, 0 }));
    try std.testing.expectError(error.InvalidEdge, doc.translateBranch(doc.edge_count, .{ 0, 0, 0 }));
    try std.testing.expect(doc.eql(&valid));
    try doc.translateBranch(0, .{ 0, 0.5, 0.25 });
    try std.testing.expectEqual(valid.points[2], doc.points[2]);
    const bytes = try doc.encode(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    const reopened = try Document.decode(std.testing.allocator, bytes);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
}
test "placing a whole object translates its graph atomically and leaves other objects alone" {
    var doc = Document.figure();
    defer doc.deinit();
    const loose = try doc.add(.{ 0, 0, 0 }, 0.3);
    const before = try doc.clone();
    defer before.deinit();
    const delta: Vec3 = .{ 0.5, -0.25, 1.25 };
    try doc.translateObject(7, delta);
    var expected = try before.clone();
    defer expected.deinit();
    for (expected.points[0 .. expected.point_count - 1]) |*p| {
        for (0..3) |axis| p.position[axis] += delta[axis];
    }
    try std.testing.expect(doc.eql(&expected));
    try std.testing.expectError(error.InvalidPosition, doc.translateObject(7, .{ 100, 0, 0 }));
    try std.testing.expectError(error.InvalidSelection, doc.translateObject(999, delta));
    try std.testing.expect(doc.eql(&expected));
    try doc.translateObject(loose, delta);
    try std.testing.expectEqual(delta, doc.points[doc.index(loose).?].position);
}

test "branch translation mirrors once and preserves rigid centerline and mirror-pair links" {
    var doc = Document.figure();
    defer doc.deinit();
    const before = try doc.clone();
    defer before.deinit();
    try doc.translateBranch(4, .{ -0.2, 0.3, 0.1 }); // 5->6 mirrors 8->9.
    for ([_]usize{ 4, 5 }) |i| {
        const p = doc.points[i];
        for ([_]f32{ -0.2, 0.3, 0.1 }, 0..) |delta, k| try std.testing.expectApproxEqAbs(before.points[i].position[k] + delta, p.position[k], 1e-6);
        const q = doc.points[doc.index(p.mirror.?).?];
        try std.testing.expectEqual(Vec3{ -p.position[0], p.position[1], p.position[2] }, q.position);
    }
    doc.replace(try before.clone());
    try doc.translateBranch(3, .{ 0.4, 0.2, 0 }); // 2->5 includes the centerline.
    try std.testing.expectEqual(before.points[1].position[0], doc.points[1].position[0]);
    try std.testing.expectEqual(before.points[4].position[0], doc.points[4].position[0]);
    var pair: Document = .{ .symmetry = false };
    defer pair.deinit();
    _ = try pair.add(.{ -1, 0, 0 }, 0.2);
    _ = try pair.add(.{ 1, 0, 0 }, 0.2);
    try pair.connect(1, 2);
    pair.points[0].mirror = 2;
    pair.points[1].mirror = 1;
    pair.symmetry = true;
    try pair.translateBranch(0, .{ 0.5, 0.3, 0 });
    try std.testing.expectEqual(Vec3{ -1, 0.3, 0 }, pair.points[0].position);
    try std.testing.expectEqual(Vec3{ 1, 0.3, 0 }, pair.points[1].position);
}

test "split a tapered cutter and its mirrored branch as one topology edit" {
    var doc = Document.figure();
    defer doc.deinit();
    try doc.dimensions(5, .{ 0.7, 0.4, 0.2 });
    try doc.branchScale(3, 0.7, 1.3);
    try doc.branchBlend(3, 0.12);
    try doc.branchNegative(3, true);
    const before = try doc.clone();
    defer before.deinit();
    const id = try doc.splitBranch(3);
    const joint = doc.points[doc.index(id).?];
    const other = doc.points[doc.index(joint.mirror.?).?];
    try std.testing.expectEqual(before.point_count + 2, doc.point_count);
    try std.testing.expectEqual(before.edge_count + 2, doc.edge_count);
    try std.testing.expectEqual(id, other.mirror.?);
    try std.testing.expectEqual(-joint.position[0], other.position[0]);
    try std.testing.expectEqual(before.points[4].position[0] * 0.5, joint.position[0]);
    try std.testing.expectEqual(@as(?f32, 0.12), joint.blend);
    try std.testing.expect(joint.negative and other.negative);
    for (joint.size(), before.points[1].size(), before.points[4].size()) |d, a, b| try std.testing.expectEqual((a + b) * 0.5, d);
    for ([_]usize{ 3, 6, before.edge_count, before.edge_count + 1 }) |i| {
        const e = doc.edges[i];
        try std.testing.expect(e.negative and e.blend == 0.12 and e.width_scale == 0.7 and e.depth_scale == 1.3);
    }
    const original = before.edges[3];
    try std.testing.expectEqual(original.a, doc.edges[3].a);
    try std.testing.expectEqual(id, doc.edges[3].b);
    try std.testing.expectEqual(id, doc.edges[before.edge_count].a);
    try std.testing.expectEqual(original.b, doc.edges[before.edge_count].b);
    const saved = try doc.encode(std.testing.allocator);
    defer std.testing.allocator.free(saved);
    const reopened = try Document.decode(std.testing.allocator, saved);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
}

test "branch split keeps centerline single and rejects partial and collapsed splits" {
    var doc = Document.figure();
    defer doc.deinit();
    const middle = try doc.splitBranch(0);
    try std.testing.expectEqual(@as(usize, 17), doc.point_count);
    try std.testing.expectEqual(@as(?u32, null), doc.points[doc.index(middle).?].mirror);
    try std.testing.expectEqual(@as(?f32, null), doc.points[doc.index(middle).?].blend);
    doc.next_id = std.math.maxInt(u32) - 1;
    const full = try doc.clone();
    defer full.deinit();
    try std.testing.expectError(error.PointLimit, doc.splitBranch(3));
    try std.testing.expect(doc.eql(&full));
    doc.replace(.{});
    _ = try doc.add(.{ 0, 0, 0 }, 0.2);
    _ = try doc.add(.{ 0, 0.0015, 0 }, 0.2);
    try doc.connect(1, 2);
    const short = try doc.clone();
    defer short.deinit();
    try std.testing.expectError(error.CollapsedEdge, doc.splitBranch(0));
    try std.testing.expect(doc.eql(&short));
}

test "whole-model mirror copies share plane joints and preserve point and edge properties" {
    for ([_]MirrorAxis{ .x, .y }) |axis| {
        var doc: Document = .{ .symmetry = false };
        defer doc.deinit();
        const root = try doc.add(.{ 0, 0, 0 }, 0.3);
        const tip = try doc.add(.{ -1, 2, 0.4 }, 0.2);
        const seam = try doc.add(.{ 0, 0, 1 }, 0.12);
        const cutter = try doc.add(.{ 2, -0.5, 0.1 }, 0.4);
        try doc.connect(root, tip);
        try doc.connect(root, seam);
        try doc.setNegative(cutter, true, false);
        try doc.dimensions(tip, .{ 0.8, 0.4, 0.6 });
        try doc.setObjectColor(root, .{ 0.3, 0.4, 0.7 });
        try doc.setPointBlend(tip, 0.17);
        try doc.branchNegative(0, true);
        try doc.branchScale(0, 1.3, 0.8);
        try doc.branchBlend(0, 0.15);
        const before = try doc.clone();
        defer before.deinit();
        try doc.mirrorCopy(axis);
        try std.testing.expectEqual(@as(usize, 6), doc.point_count);
        try std.testing.expectEqual(@as(usize, 3), doc.edge_count);
        for (before.pointSlice(), doc.pointSlice()[0..4], 0..) |p, actual, i| {
            var expected = p;
            if (axis == .x and (i == 1 or i == 3)) expected.mirror = doc.points[if (i == 1) @as(usize, 4) else 5].id;
            try std.testing.expectEqual(expected, actual);
        }
        try std.testing.expectEqualSlices(Edge, before.edgeSlice(), doc.edgeSlice()[0..2]);
        for ([_]usize{ 1, 3 }, doc.pointSlice()[4..], 0..) |i, actual, offset| {
            var expected = before.points[i];
            expected.id = before.next_id + @as(u32, @intCast(offset));
            expected.position[@intFromEnum(axis)] *= -1;
            if (axis == .x) expected.mirror = before.points[i].id;
            try std.testing.expectEqual(expected, actual);
        }
        var edge = before.edges[0];
        edge.b = doc.points[4].id;
        try std.testing.expectEqual(edge, doc.edges[2]);
        const bytes = try doc.encode(std.testing.allocator);
        defer std.testing.allocator.free(bytes);
        const reopened = try Document.decode(std.testing.allocator, bytes);
        defer reopened.deinit();
        try std.testing.expect(doc.eql(&reopened));
    }
}

test "mirror copies remap internal X edit pairs without reassigning shared joints" {
    var doc: Document = .{};
    defer doc.deinit();
    const a = try doc.add(.{ 0, 1, 0 }, 0.2);
    const arm = try doc.extend(a, .{ 1, 0, 0 });
    const original_partner = doc.points[doc.index(arm).?].mirror.?;
    try doc.mirrorCopy(.y);
    try std.testing.expectEqual(original_partner, doc.points[doc.index(arm).?].mirror.?);
    const left = doc.points[4];
    const right = doc.points[5];
    try std.testing.expectEqual(right.id, left.mirror.?);
    try doc.move(left.id, .{ 0.75, -1.5, 0 });
    try std.testing.expectEqual(Vec3{ -0.75, -1.5, 0 }, doc.points[5].position);
    try std.testing.expectEqual(Vec3{ 1, 1, 0 }, doc.points[doc.index(arm).?].position);

    doc.replace(.{ .symmetry = false });
    _ = try doc.add(.{ 1, 0, 0 }, 0.2);
    _ = try doc.add(.{ -1, 1, 0 }, 0.2);
    doc.points[0].mirror = 2;
    doc.points[1].mirror = 1;
    try doc.mirrorCopy(.y);
    try std.testing.expectEqual(@as(?u32, 2), doc.points[0].mirror);
    try std.testing.expectEqual(@as(?u32, 1), doc.points[1].mirror);
    try std.testing.expectEqual(@as(?u32, null), doc.points[2].mirror);
}

test "plane-only reflection is a no-op and mirror-copy capacity failures are atomic" {
    var doc: Document = .{};
    defer doc.deinit();
    for (0..140) |i| _ = try doc.add(.{ 0, @as(f32, @floatFromInt(i)) * 0.1, 0 }, 0.2);
    doc.next_id = std.math.maxInt(u32) - 1;
    const full = try doc.clone();
    defer full.deinit();
    try doc.mirrorCopy(.x);
    try std.testing.expect(doc.eql(&full));
    try std.testing.expectError(error.PointLimit, doc.mirrorCopy(.y));
    try std.testing.expect(doc.eql(&full));

    doc.replace(.{});
    for (0..24) |i| _ = try doc.add(.{ @floatFromInt(i + 1), 0, 0 }, 0.2);
    outer: for (doc.pointSlice(), 0..) |a, i| {
        for (doc.pointSlice()[i + 1 ..]) |b| {
            try doc.connect(a.id, b.id);
            if (doc.edge_count == 256) break :outer;
        }
    }
    try doc.mirrorCopy(.x);
    try std.testing.expectEqual(512, doc.edge_count);
}

test "live split finds an unlinked reversed branch or adds its missing reflection" {
    for ([_]bool{ true, false }) |has_reflection| {
        var doc: Document = .{};
        defer doc.deinit();
        const origin = try doc.add(.{ 0, 0, 0 }, 0.3);
        const tip = try doc.add(.{ 1, 2, 0.5 }, 0.2);
        try doc.connect(origin, tip);
        try doc.branchScale(0, 0.6, 1.2);
        if (has_reflection) {
            const opposite = try doc.add(.{ -1, 2, 0.5 }, 0.2);
            try doc.connect(opposite, origin);
        }
        const joint_id = try doc.splitBranch(0);
        const joint = doc.points[doc.index(joint_id).?];
        try std.testing.expectEqual(@as(usize, 5), doc.point_count);
        try std.testing.expectEqual(@as(usize, 4), doc.edge_count);
        const opposite = doc.points[doc.index(doc.points[1].mirror.?).?];
        const paired_joint = doc.points[doc.index(joint.mirror.?).?];
        try std.testing.expectEqual(Vec3{ -1, 2, 0.5 }, opposite.position);
        try std.testing.expectEqual(Vec3{ -0.5, 1, 0.25 }, paired_joint.position);
        try std.testing.expect(doc.edgeBetween(origin, paired_joint.id) != null);
        try std.testing.expect(doc.edgeBetween(paired_joint.id, opposite.id) != null);
        const reflected_edge = doc.edges[doc.edgeBetween(origin, paired_joint.id).?];
        try std.testing.expectEqual(if (has_reflection) @as(f32, 1) else @as(f32, 0.6), reflected_edge.width_scale);
        try doc.move(joint.id, .{ 0.7, 1, 0 });
        try std.testing.expectEqual(Vec3{ -0.7, 1, 0 }, doc.points[doc.index(paired_joint.id).?].position);
    }
}

test "split of a self-reflecting span inserts one center joint and ambiguity rolls back" {
    var doc: Document = .{};
    defer doc.deinit();
    const a = try doc.add(.{ -1, 1, 0 }, 0.2);
    const b = try doc.add(.{ 1, 1, 0 }, 0.2);
    try doc.connect(a, b);
    const id = try doc.splitBranch(0);
    try std.testing.expectEqual(@as(usize, 3), doc.point_count);
    try std.testing.expectEqual(@as(usize, 2), doc.edge_count);
    try std.testing.expectEqual(Vec3{ 0, 1, 0 }, doc.points[doc.index(id).?].position);
    try std.testing.expectEqual(@as(?u32, null), doc.points[doc.index(id).?].mirror);
    doc.replace(.{});
    _ = try doc.add(.{ 1, 0, 0 }, 0.2);
    _ = try doc.add(.{ 2, 0, 0 }, 0.2);
    _ = try doc.add(.{ -2, 0, 0 }, 0.2);
    _ = try doc.add(.{ -2, 0, 0 }, 0.2);
    try doc.connect(1, 2);
    const before = try doc.clone();
    defer before.deinit();
    try std.testing.expectError(error.AmbiguousMirrorPoint, doc.splitBranch(0));
    try std.testing.expect(doc.eql(&before));
    doc.symmetry = false;
    _ = try doc.splitBranch(0);
    try std.testing.expectEqual(@as(usize, 5), doc.point_count);
    try std.testing.expectEqual(@as(usize, 2), doc.edge_count);
}

test "extending a mirrored limb preserves its profile until a point is resized" {
    var doc: Document = .{};
    defer doc.deinit();
    try std.testing.expectEqual(Mode.ordinary, doc.generation.mode);
    const root = try doc.add(.{ 0, 0, 0 }, 0.2);
    const profile: Vec3 = .{ 0.58, 0.4, 0.24 };
    try doc.dimensions(root, profile);
    const elbow = try doc.extend(root, .{ 0.5, 0.5, 0 });
    const wrist = try doc.extend(elbow, .{ 0.2, -0.3, 0.2 });
    for (doc.pointSlice()) |p| try std.testing.expectEqual(profile, p.size());
    const pointed: Vec3 = .{ 0.06, 0.05, 0.04 };
    try doc.dimensions(wrist, pointed);
    const tip = try doc.extend(wrist, .{ 0, 0, 0.3 });
    const endpoint = doc.points[doc.index(tip).?];
    try std.testing.expectEqual(pointed, endpoint.size());
    try std.testing.expectEqual(pointed, doc.points[doc.index(endpoint.mirror.?).?].size());
    try std.testing.expectEqual(profile, doc.points[doc.index(elbow).?].size());
    const json = try doc.encode(std.testing.allocator);
    defer std.testing.allocator.free(json);
    const reopened = try Document.decode(std.testing.allocator, json);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
}

test "animation rides the project file and history" {
    const a = std.testing.allocator;
    var doc = Document.figure();
    defer doc.deinit();
    const edge = doc.edges[0];
    _ = try doc.anim.data.setBendKey(.{ edge.a, edge.b }, 12, .{ 0, 0.25, -0.1 });
    doc.anim.data.clock.fps = 24;
    doc.anim.data.clock.loop = .{ .first = 1, .last = 60 };
    doc.anim.data.root = doc.points[0].id;
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
    try std.testing.expectEqual(@as(u32, 24), reopened.anim.data.clock.fps);
    try std.testing.expectEqual(@as(u32, 60), reopened.anim.data.clock.loop.?.last);
    try std.testing.expectEqual(@as(u32, 12), reopened.anim.data.tracks[0].keys(&reopened.anim.data)[0].frame);
    try std.testing.expectEqual(@as(f32, 0.25), reopened.anim.data.tracks[0].keys(&reopened.anim.data)[0].value.bend[1]);
    const before = try doc.clone();
    defer before.deinit();
    var history = History.init(a);
    defer history.deinit();
    _ = try doc.anim.data.setBendKey(.{ edge.a, edge.b }, 30, .{ 0, 0.5, 0 });
    history.record(&before);
    try std.testing.expect(history.undo(&doc));
    try std.testing.expect(doc.eql(&before));
    try std.testing.expect(history.redo(&doc));
    try std.testing.expectEqual(@as(usize, 2), doc.anim.data.tracks[0].key_count);
}

test "a static version 7 project saves as version 6 without losing controls" {
    const a = std.testing.allocator;
    const previous =
        \\{
        \\  "version":7,"next_id":3,"symmetry":false,"segments":16,"rings":12,
        \\  "generation":{"mode":"fused","refine":false},
        \\  "points":[
        \\    {"id":1,"position":[0,0,0],"radius":0.3,"color":[0.1,0.2,0.3],"blend":0.2},
        \\    {"id":2,"position":[0,1,0],"radius":0.2}
        \\  ],
        \\  "edges":[{"a":1,"b":2,"depth_scale":1.3,"blend":0.1}]
        \\}
    ;
    const doc = try Document.decode(a, previous);
    defer doc.deinit();
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"animation\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"version\": 6") != null);
    const reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
}

test "each kind of animation state independently requires version 7" {
    const a = std.testing.allocator;
    const State = enum { bend, shape, fps, loop, root };
    for (std.enums.values(State)) |state| {
        var doc = Document.figure();
        defer doc.deinit();
        const edge = doc.edges[0];
        switch (state) {
            .bend => _ = try doc.anim.data.setBendKey(.{ edge.a, edge.b }, 10, .{ 0, 0, 0.5 }),
            .shape => {
                _ = try doc.captureShape("target");
                try std.testing.expectEqual(0, doc.anim.data.track_count);
            },
            .fps => doc.anim.data.clock.fps = 24,
            .loop => doc.anim.data.clock.loop = .{ .first = 1, .last = 12 },
            .root => doc.anim.data.root = edge.a,
        }
        const bytes = try doc.encode(a);
        defer a.free(bytes);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "\"version\": 7") != null);
        const reopened = try Document.decode(a, bytes);
        defer reopened.deinit();
        try std.testing.expect(doc.eql(&reopened));

        doc.replace(Document.figure());
        const static = try doc.encode(a);
        defer a.free(static);
        try std.testing.expect(std.mem.indexOf(u8, static, "\"version\": 6") != null);
        try std.testing.expect(std.mem.indexOf(u8, static, "\"animation\"") == null);
    }
}

test "shapes roundtrip with digest verification" {
    const a = std.testing.allocator;
    var doc = Document.figure();
    defer doc.deinit();
    const target = try ShapeTarget.init(doc.pointSlice(), doc.edgeSlice());
    target.points[1].radius *= 1.5;
    try storage.reserve(Shape, &doc.anim.shapes, 1);
    doc.anim.shapes[0] = .{ .name_len = 6, .name = @splat(0), .digest = shapeDigest(&target), .target = target };
    @memcpy(doc.anim.shapes[0].name[0..6], "flared");
    doc.anim.shape_count = 1;
    try doc.anim.data.reserveTracks(1);
    doc.anim.data.tracks[0] = anim.Track.weightTrack(0);
    try doc.anim.data.tracks[0].setKey(&doc.anim.data, .{ .frame = 15, .value = .{ .weight = 0.5 } });
    doc.anim.data.track_count = 1;
    doc.anim.data.fixup();
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
    try std.testing.expect(reopened.anim.data.clock.end >= 15);
    var tampered = reopened;
    tampered.anim.shapes[0].digest = 0;
    try std.testing.expectError(error.InvalidAnimation, tampered.validate());
}

test "decode rejects tracks on absent branches and unknown shapes" {
    const a = std.testing.allocator;
    const without_edge = "{\"version\":7,\"next_id\":2,\"symmetry\":false,\"segments\":12,\"rings\":8,\"generation\":{},\"points\":[{\"id\":1,\"position\":[0,0,0],\"radius\":0.3}],\"edges\":[],\"animation\":{\"tracks\":[{\"kind\":\"bend\",\"edge\":[1,2],\"keys\":[{\"frame\":1,\"radians\":[0,0,0]}]}]}}";
    try std.testing.expectError(error.InvalidTrack, Document.decode(a, without_edge));
    const unknown_shape = "{\"version\":7,\"next_id\":2,\"symmetry\":false,\"segments\":12,\"rings\":8,\"generation\":{},\"points\":[{\"id\":1,\"position\":[0,0,0],\"radius\":0.3}],\"edges\":[],\"animation\":{\"tracks\":[{\"kind\":\"weight\",\"shape\":\"ghost\",\"keys\":[{\"frame\":1,\"weight\":0.5}]}]}}";
    try std.testing.expectError(error.InvalidAnimation, Document.decode(a, unknown_shape));
}

test "capture and delete shapes ride the file and history" {
    const a = std.testing.allocator;
    var doc = Document.figure();
    defer doc.deinit();
    _ = try doc.captureShape("flared");
    try std.testing.expectEqual(@as(usize, 1), doc.anim.shape_count);
    try std.testing.expectEqual(@as(usize, 0), doc.anim.data.track_count);
    try std.testing.expectError(error.DuplicateShapeName, doc.captureShape("flared"));
    const shape_total = 20;
    var name_bufs: [shape_total - 1][24]u8 = undefined;
    for (1..shape_total, 0..) |i, slot| {
        _ = try doc.captureShape(std.fmt.bufPrintSentinel(&name_bufs[slot], "shape-{d}", .{i}, 0) catch unreachable);
    }
    try std.testing.expectEqual(shape_total, doc.anim.shape_count);
    try doc.anim.data.setWeightKey(19, 5, 0.75);
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    var reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expect(doc.eql(&reopened));
    try std.testing.expect(haveShape(reopened, "flared"));
    try reopened.deleteShape(0);
    try std.testing.expectEqual(shape_total - 1, reopened.anim.shape_count);
    try std.testing.expectEqual(18, reopened.anim.data.tracks[0].shape);
}

fn haveShape(doc: Document, name: []const u8) bool {
    return doc.anim.shapeIndex(name) != null;
}

test "all object layers can animate and borrow keys from the shared pool" {
    const a = std.testing.allocator;
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    const layers = 512;
    for (0..layers) |i| {
        const id = try doc.add(.{ @as(f32, @floatFromInt(i)) * 0.125, 0, 0 }, 0.1);
        try doc.anim.data.setPositionKey(id, 10, .{ 0, @floatFromInt(i), 0 });
    }
    const data = &doc.anim.data;
    for (11..411) |frame| try data.setPositionKey(1, @intCast(frame), .{ @floatFromInt(frame), 0, 0 });
    try std.testing.expectEqual(layers, data.track_count);
    try std.testing.expectEqual(402, data.tracks[0].key_count);
    try std.testing.expectEqual(2 * layers + 400, data.used);
    try std.testing.expect(data.removeTrackKey(5, 10));
    try std.testing.expect(data.removeTrackKey(5, 1));
    try std.testing.expect(data.positionTrackIndex(6) == null);
    try doc.delete(2);
    try std.testing.expectEqual(2 * layers + 396, data.used);
    try std.testing.expectEqual(127, (try data.tracks[data.positionTrackIndex(128).?].samplePosition(data, 10))[1]);
    try std.testing.expectEqual(410, (try data.tracks[0].samplePosition(data, 410))[0]);
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const reopened = try Document.decode(a, bytes);
    defer reopened.deinit();
    try std.testing.expect(reopened.eql(&doc));
}

test "static saves cross the legacy point boundary in both directions" {
    const a = std.testing.allocator;
    var doc: Document = .{};
    defer doc.deinit();
    for (0..128) |i| _ = try doc.add(.{ @floatFromInt(i % 16), @floatFromInt(i / 16), 0 }, 0.1);
    for ([_]u32{ 6, 7, 6 }) |version| {
        const bytes = try doc.encode(a);
        defer a.free(bytes);
        const disk = try std.json.parseFromSlice(Disk, a, bytes, .{});
        defer disk.deinit();
        try std.testing.expectEqual(version, disk.value.version);
        try std.testing.expect(disk.value.animation == null);
        const saved = try Document.decode(a, bytes);
        defer saved.deinit();
        try std.testing.expect(doc.eql(&saved));
        if (version == 6) {
            _ = try doc.add(.{ 0, 0, 1 }, 0.1);
        } else {
            try doc.delete(129);
        }
    }
}

test "shape snapshots and history stay independent as points and edges grow" {
    const a = std.testing.allocator;
    var doc: Document = .{ .symmetry = false };
    defer doc.deinit();
    _ = try doc.add(.{ 0, 0, 0 }, 0.1);
    _ = try doc.captureShape("blink");
    try doc.move(1, .{ 0, 1, 0 });
    try doc.anim.data.setWeightKey(0, 5, 1);
    var history = History.init(a);
    defer history.deinit();
    history.record(&doc);
    for (1..260) |i| {
        const id = try doc.addSized(.{ @as(f32, @floatFromInt(i)) / 4, 1, 0 }, .{ 0.1, 0.2, 0.15 }, color.default_srgb);
        try doc.connect(id - 1, id);
    }
    const joint = try doc.splitBranch(257);
    doc.disconnect(258);
    try doc.delete(130);
    try doc.validate();
    const shape = &doc.anim.shapes[0];
    try std.testing.expectEqual(Vec3{ 0, 0, 0 }, shape.target.points[0].position);
    try std.testing.expectEqual(Vec3{ 0, 1, 0 }, doc.points[0].position);
    try std.testing.expectEqual(joint, shape.target.points[doc.point_count - 1].id);
    try std.testing.expect(storage.equal(Point, doc.pointSlice()[1..], shape.target.points[1..doc.point_count]));
    try std.testing.expect(storage.equal(Edge, doc.edgeSlice(), shape.target.edges[0..doc.edge_count]));
    const bytes = try doc.encode(a);
    defer a.free(bytes);
    const saved = try Document.decode(a, bytes);
    defer saved.deinit();
    try std.testing.expect(history.undo(&doc));
    try std.testing.expectEqual(1, doc.anim.shapes[0].target.point_count);
    try doc.validate();
    try std.testing.expect(history.redo(&doc));
    try std.testing.expect(doc.eql(&saved));
}

test "undo and redo share a byte budget and drop the farthest snapshots" {
    var doc: Document = .{};
    defer doc.deinit();
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    for (0..100) |i| {
        h.record(&doc);
        doc.next_id += 1;
        try std.testing.expectEqual(i + 1, h.undo_count);
    }
    for (0..100) |_| try std.testing.expect(h.undo(&doc));
    try std.testing.expectEqual(1, doc.next_id);
    for (0..100) |_| try std.testing.expect(h.redo(&doc));
    try std.testing.expectEqual(101, doc.next_id);
    h.budget = 3 * History.size(&doc);
    h.record(&doc);
    doc.next_id += 1;
    try std.testing.expectEqual(3, h.undo_count);
    for (0..3) |_| try std.testing.expect(h.undo(&doc));
    try std.testing.expectEqual(99, doc.next_id);
    try std.testing.expect(!h.undo(&doc));
    try std.testing.expect(h.redo(&doc));
    h.record(&doc);
    try std.testing.expect(!h.redo(&doc));
    try std.testing.expectEqual(2, h.undo_count);
    try std.testing.expect(h.bytes <= h.budget);
}

test "compressed and JSON projects preserve dynamic animation and independent undo snapshots" {
    const a = std.testing.allocator;
    var doc: Document = .{};
    defer doc.deinit();
    const point = try doc.add(.{ 0, 0, 0 }, 0.2);
    const data = &doc.anim.data;
    const scene = &data.scene;
    const Op = struct { name: []const u8, parent: ?u32, groups: []const u32 = &.{}, points: []const u32 = &.{}, pivot: ?Vec3 = null, frame: u32 = 1 };
    var parent: ?u32 = null;
    for (0..48) |_| parent = try scene.create(&doc, Op{ .name = "Parent", .parent = parent });
    try scene.reparent(&doc, &.{point}, &.{}, parent, 1);
    for (1..651) |frame| try scene.set(.{ .group = parent.?, .frame = @intCast(frame) });
    for (1..8501) |frame| try data.setPositionKey(point, @intCast(frame), .{ 0, 1, 0 });
    for (0..12) |i| {
        var name: [24]u8 = undefined;
        _ = try doc.captureShape(try std.fmt.bufPrint(&name, "test-{d}", .{i}));
    }
    try data.setWeightKey(11, 5, 0.5);
    const json = try doc.encode(a);
    defer a.free(json);
    const compressed = try format.pack(a, json);
    defer a.free(compressed);
    try std.testing.expect(compressed.len < json.len);
    const restored = try Document.decode(a, compressed);
    defer restored.deinit();
    try std.testing.expect(doc.eql(&restored));
    const plain = try restored.encode(a);
    defer a.free(plain);
    try std.testing.expectEqualStrings(json, plain);
    var history = History.init(a);
    defer history.deinit();
    history.record(&doc);
    try doc.deleteShape(0);
    try scene.remove(parent.?, 500);
    try data.setPositionKey(point, 8500, .{ 1, 0, 0 });
    try std.testing.expect(history.undo(&doc));
    try std.testing.expect(doc.eql(&restored));
    try std.testing.expect(history.redo(&doc));
    try std.testing.expectEqual(649, scene.key_count);
    try std.testing.expectEqual(11, doc.anim.shape_count);
    try std.testing.expectEqual(1, (try data.tracks[0].samplePosition(data, 8500))[0]);
}
