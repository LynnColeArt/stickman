//! A group's animation is relative to its own pivot in the rest drawing.
//! A separate attachment transform preserves the pose at the frame of a
//! hierarchy change without rewriting any of the child's keys.
const std = @import("std");
const geometry = @import("geometry");
const m = geometry.math;
const V = m.Vec3;
const Name = @import("anim.zig").LayerName;
const storage = @import("storage.zig");
pub const Transform = struct {
    position: V = @splat(0),
    radians: V = @splat(0),
    scale: f32 = 1,

    pub fn matrix(t: Transform) !m.Mat4 {
        const x = try m.rotation(.{ 1, 0, 0 }, t.radians[0]);
        const y = try m.rotation(.{ 0, 1, 0 }, t.radians[1]);
        const z = try m.rotation(.{ 0, 0, 1 }, t.radians[2]);
        return m.mul(try m.translation(t.position), m.mul(m.mul(z, m.mul(y, x)), try m.scaling(@splat(t.scale))));
    }
};
pub const Key = struct { group: u32 = 0, frame: u32 = 0, value: Transform = .{} };

pub fn split(mat: m.Mat4) !geometry.animation.Trs {
    var rot = mat;
    var out: geometry.animation.Trs = .{};
    const s = @sqrt(mat[0][0] * mat[0][0] + mat[1][0] * mat[1][0] + mat[2][0] * mat[2][0]);
    if (!std.math.isFinite(s) or s <= 0) return error.InvalidScale;
    for (0..3) |i| {
        out.translation[i] = mat[i][3];
        out.scale[i] = s;
        for (0..3) |j| rot[i][j] /= s;
    }
    out.rotation = m.rotationQuaternion(rot);
    return out;
}

pub const Link = struct {
    parent: ?u32 = null,
    bind: ?geometry.animation.Trs = null,

    pub fn matrix(self: Link) !m.Mat4 {
        return if (self.bind) |b| try geometry.animation.matrix(b) else m.identity;
    }
    fn validate(self: Link) !void {
        if (self.bind) |b| {
            if (b.scale[0] <= 0 or b.scale[0] != b.scale[1] or b.scale[1] != b.scale[2]) return error.InvalidScale;
            _ = try self.matrix();
        }
    }
    pub fn active(self: Link) bool {
        return self.parent != null or self.bind != null;
    }
};

pub const Group = struct {
    attachment: ?@import("patches.zig").Attachment = null,
    id: u32 = 0,
    name: Name = .{},
    link: Link = .{},
    pivot: V = @splat(0),
    hidden: bool = false,
    locked: bool = false,
};
pub const Member = struct { point: u32, link: Link };
pub const Disk = struct { next_id: u32, groups: []const Group, members: []const Member, keys: []const Key };
pub const Scene = struct {
    next_id: u32 = 1,
    count: usize = 0,
    items: []Group = &.{},
    links: []Link = &.{},
    key_count: usize = 0,
    keys: []Key = &.{},

    pub fn eql(self: *const Scene, other: *const Scene, points: usize) bool {
        return self.next_id == other.next_id and
            storage.equal(Group, self.items[0..self.count], other.items[0..other.count]) and
            storage.equal(Key, self.keys[0..self.key_count], other.keys[0..other.key_count]) and
            storage.equal(Link, self.links[0..points], other.links[0..points]);
    }

    pub fn active(self: *const Scene) bool {
        if (self.count > 0) return true;
        for (self.links) |link| if (link.active()) return true;
        return false;
    }
    pub fn disk(self: *const Scene, doc: anytype, a: std.mem.Allocator) !Disk {
        var members: std.ArrayList(Member) = .empty;
        defer members.deinit(a);
        const roots = try doc.objectRoots(storage.allocator);
        defer storage.allocator.free(roots);
        for (doc.pointSlice(), 0..) |p, i| if (roots[i] == p.id and self.links[i].active()) try members.append(a, .{ .point = p.id, .link = self.links[i] });
        return .{ .next_id = self.next_id, .groups = self.items[0..self.count], .members = try members.toOwnedSlice(a), .keys = self.keys[0..self.key_count] };
    }
    pub fn load(self: *Scene, doc: anytype, data: Disk) !void {
        if (data.members.len > doc.point_count) return error.InvalidGroup;
        try storage.reserve(Group, &self.items, data.groups.len);
        try storage.reserve(Key, &self.keys, data.keys.len);
        self.next_id = data.next_id;
        self.count = data.groups.len;
        self.key_count = data.keys.len;
        @memcpy(self.items[0..self.count], data.groups);
        @memcpy(self.keys[0..self.key_count], data.keys);
        const roots = try doc.objectRoots(storage.allocator);
        defer storage.allocator.free(roots);
        for (data.members) |member| {
            const i = doc.index(member.point) orelse return error.InvalidSelection;
            if (!member.link.active() or roots[i] != member.point or self.links[i].active()) return error.InvalidGroup;
            for (roots[0..doc.point_count], 0..) |root, j| if (root == member.point) {
                self.links[j] = member.link;
            };
        }
    }
    pub fn index(self: *const Scene, id: u32) ?usize {
        if (id != 0 and id <= self.count and self.items[id - 1].id == id) return id - 1;
        for (self.items[0..self.count], 0..) |g, i| if (g.id == id) return i;
        return null;
    }
    pub fn get(self: *const Scene, id: u32) ?*const Group {
        return &self.items[self.index(id) orelse return null];
    }
    pub fn depth(self: *const Scene, parent: ?u32) !usize {
        var at = parent;
        var n: usize = 0;
        while (at) |id| {
            if (n >= self.count) return error.GroupCycle;
            at = (self.get(id) orelse return error.InvalidGroup).link.parent;
            n += 1;
        }
        return n;
    }
    pub fn flag(self: *const Scene, parent: ?u32, comptime field: []const u8) bool {
        var at = parent;
        for (0..self.count) |_| {
            const g = self.get(at orelse break) orelse break;
            if (@field(g, field)) return true;
            at = g.link.parent;
        }
        return false;
    }
    pub fn editable(self: *const Scene, id: ?u32) !void {
        _ = try self.depth(id);
        if (self.flag(id, "locked")) return error.GroupLocked;
    }
    pub fn validate(self: *const Scene, doc: anytype, roots: []const u32) !void {
        if (self.next_id == 0) return error.InvalidGroup;
        for (self.items[0..self.count], 0..) |g, i| {
            if (g.id == 0 or g.id >= self.next_id or self.index(g.id) != i or g.name.text().len == 0) return error.InvalidGroup;
            for (g.pivot) |x| if (!std.math.isFinite(x)) return error.InvalidGroup;
            _ = try self.depth(g.id);
            try g.link.validate();
        }
        for (self.links[0..doc.point_count], 0..) |link, i| {
            if (!std.meta.eql(link, self.links[doc.index(roots[i]).?])) return error.ConflictingGroups;
            _ = try self.depth(link.parent);
            try link.validate();
        }
        var seen: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
        defer seen.deinit(storage.allocator);
        try seen.ensureTotalCapacity(storage.allocator, @intCast(self.key_count));
        for (self.keys[0..self.key_count]) |k| {
            if (k.frame == 0 or self.index(k.group) == null or seen.getOrPutAssumeCapacity(.{ k.group, k.frame }).found_existing) return error.InvalidGroupKey;
            if (!std.math.isFinite(k.value.scale) or k.value.scale < 0.001 or k.value.scale > 1000) return error.InvalidScale;
            for (k.value.radians) |r| if (!std.math.isFinite(r) or @abs(r) > 100) return error.InvalidGroupKey;
            for (k.value.position) |x| if (!std.math.isFinite(x)) return error.InvalidGroupKey;
        }
    }
    pub fn find(self: *const Scene, id: u32, frame: u32) ?usize {
        for (self.keys[0..self.key_count], 0..) |k, i| if (k.group == id and k.frame == frame) return i;
        return null;
    }
    pub fn sample(self: *const Scene, id: u32, frame: f64) Transform {
        var lo: ?Key = null;
        var hi: ?Key = null;
        for (self.keys[0..self.key_count]) |k| {
            if (k.group != id) continue;
            if (@as(f64, @floatFromInt(k.frame)) <= frame) {
                if (lo == null or k.frame > lo.?.frame) lo = k;
            } else if (hi == null or k.frame < hi.?.frame) hi = k;
        }
        const a = lo orelse return if (hi) |k| k.value else .{};
        const b = hi orelse return a.value;
        const t: f32 = @floatCast((frame - @as(f64, @floatFromInt(a.frame))) / @as(f64, @floatFromInt(b.frame - a.frame)));
        var out = Transform{ .scale = a.value.scale * (1 - t) + b.value.scale * t };
        for (0..3) |i| {
            out.radians[i] = a.value.radians[i] * (1 - t) + b.value.radians[i] * t;
            out.position[i] = a.value.position[i] * (1 - t) + b.value.position[i] * t;
        }
        return out;
    }
    pub fn set(self: *Scene, key: Key) !void {
        try self.editable(key.group);
        if (self.find(key.group, key.frame)) |i| {
            self.keys[i] = key;
            return;
        }
        const anchor = key.frame > 1 and for (self.keys[0..self.key_count]) |k| {
            if (k.group == key.group) break false;
        } else true;
        try storage.reserve(Key, &self.keys, self.key_count + 1 + @as(usize, @intFromBool(anchor)));
        if (anchor) {
            self.keys[self.key_count] = .{ .group = key.group, .frame = 1 };
            self.key_count += 1;
        }
        self.keys[self.key_count] = key;
        self.key_count += 1;
    }
    pub fn remove(self: *Scene, id: u32, frame: ?u32) !void {
        try self.editable(id);
        var n: usize = 0;
        for (self.keys[0..self.key_count]) |k| {
            if (k.group == id and (frame == null or frame == k.frame)) continue;
            self.keys[n] = k;
            n += 1;
        }
        @memset(self.keys[n..self.key_count], .{});
        self.key_count = n;
    }
    pub fn world(self: *const Scene, parent: ?u32, frame: u32) !m.Mat4 {
        var result = m.identity;
        var at = parent;
        for (0..try self.depth(parent)) |_| {
            const g = self.get(at.?).?;
            const local = try m.around(try self.sample(g.id, @floatFromInt(frame)).matrix(), g.pivot);
            result = m.mul(try g.link.matrix(), m.mul(local, result));
            at = g.link.parent;
        }
        return result;
    }
    pub fn localDelta(self: *const Scene, link: Link, frame: u32, delta: V) !V {
        var inv = try m.inverse(m.mul(try self.world(link.parent, frame), try link.matrix()));
        for (0..3) |i| inv[i][3] = 0;
        return m.point(inv, delta);
    }
    fn relocate(self: *const Scene, link: Link, parent: ?u32, frame: u32) !Link {
        try self.editable(link.parent);
        try self.editable(parent);
        if (link.parent == parent) return link;
        const change = m.mul(try m.inverse(try self.world(parent, frame)), try self.world(link.parent, frame));
        const bind = m.mul(change, try link.matrix());
        return .{ .parent = parent, .bind = if (std.meta.eql(bind, m.identity)) null else try split(bind) };
    }
    pub fn reparent(self: *Scene, doc: anytype, points: []const u32, groups: []const u32, parent: ?u32, frame: u32) !void {
        if (frame == 0) return error.InvalidKey;
        try self.editable(parent);
        const roots = try doc.objectRoots(storage.allocator);
        defer storage.allocator.free(roots);
        for (points) |id| {
            const i = doc.index(id) orelse return error.InvalidSelection;
            const link = try self.relocate(self.links[i], parent, frame);
            for (roots[0..doc.point_count], 0..) |root, j| if (root == roots[i]) {
                self.links[j] = link;
            };
        }
        for (groups) |id| {
            try self.editable(id);
            const g = &self.items[self.index(id).?];
            g.link = try self.relocate(g.link, parent, frame);
            _ = try self.depth(id);
        }
    }
    pub fn create(self: *Scene, doc: anytype, op: anytype) !u32 {
        try self.editable(op.parent);
        if (self.next_id == std.math.maxInt(u32)) return error.GroupLimit;
        const id = self.next_id;
        const name = try Name.init(op.name);
        if (name.text().len == 0) return error.InvalidLayerName;
        var center: V = @splat(0);
        var n: usize = 0;
        for (op.points) |p| {
            const pos = doc.points[doc.index(p) orelse return error.InvalidSelection].position;
            for (0..3) |j| center[j] += pos[j];
            n += 1;
        }
        for (op.groups) |child| {
            const g = self.get(child) orelse return error.InvalidGroup;
            for (0..3) |j| center[j] += g.pivot[j];
            n += 1;
        }
        if (n > 0) for (&center) |*x| {
            x.* /= @floatFromInt(n);
        };
        try storage.reserve(Group, &self.items, self.count + 1);
        self.items[self.count] = .{ .id = id, .link = .{ .parent = op.parent }, .name = name, .pivot = op.pivot orelse center };
        self.count += 1;
        self.next_id += 1;
        try self.reparent(doc, op.points, op.groups, id, op.frame);
        return id;
    }
    pub fn dissolve(self: *Scene, id: u32, frame: u32) !void {
        if (frame == 0) return error.InvalidKey;
        try self.editable(id);
        const i = self.index(id).?;
        const parent = self.items[i].link.parent;
        for (self.links) |*link| if (link.parent == id) {
            link.* = try self.relocate(link.*, parent, frame);
        };
        for (self.items[0..self.count]) |*g| if (g.link.parent == id) {
            try self.editable(g.id);
            g.link = try self.relocate(g.link, parent, frame);
        };
        try self.remove(id, null);
        self.count -= 1;
        std.mem.copyForwards(Group, self.items[i..self.count], self.items[i + 1 .. self.count + 1]);
        self.items[self.count] = .{};
        if (!self.active()) self.next_id = 1;
    }
};
