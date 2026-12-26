//! Copy connected components between documents. The caller stages edits on
//! a candidate document so validation failures never publish a partial copy.
const std = @import("std");
const d = @import("document.zig");
const storage = @import("storage.zig");
const anim = d.anim;
const Document = d.Document;
const Scene = anim.groups.Scene;
const Ids = std.AutoHashMapUnmanaged(u32, u32);
const V = d.Vec3;

pub const Duplicate = struct {
    point: ?u32 = null,
    group: ?u32 = null,
    offset: V = .{ 0.5, 0, 0 },
};
pub const Mode = enum { mesh_only, mesh_and_timeline };

pub fn descendant(scene: *const Scene, from: ?u32, ancestor: u32) bool {
    var at = from;
    while (at) |id| {
        if (id == ancestor) return true;
        at = scene.get(id).?.link.parent;
    }
    return false;
}

fn unique(doc: *const Document, raw: []const u8, shape: bool) !anim.LayerName {
    const limit: usize = if (shape) d.max_shape_name else 64;
    var buf: [64]u8 = undefined;
    var n: usize = 1;
    while (true) : (n += 1) {
        var suffix_buf: [24]u8 = undefined;
        const suffix = if (n == 1) "" else try std.fmt.bufPrint(&suffix_buf, " {d}", .{n});
        var len = @min(raw.len, limit - suffix.len);
        while (len > 0 and !std.unicode.utf8ValidateSlice(raw[0..len])) len -= 1;
        const name = try anim.LayerName.init(try std.fmt.bufPrint(&buf, "{s}{s}", .{ raw[0..len], suffix }));
        if (name.text().len == 0) return error.InvalidLayerName;
        if (shape) {
            if (doc.anim.shapeIndex(name.text()) == null) return name;
            continue;
        }
        const scene = &doc.anim.data.scene;
        for (scene.items[0..scene.count]) |g| {
            if (std.mem.eql(u8, g.name.text(), name.text())) break;
        } else {
            for (doc.anim.object_names[0..doc.point_count]) |label| {
                if (std.mem.eql(u8, label.text(), name.text())) break;
            } else return name;
        }
    }
}

fn appendGroup(scene: *Scene, group: anim.groups.Group) !u32 {
    if (scene.next_id == std.math.maxInt(u32)) return error.GroupLimit;
    try storage.reserve(anim.groups.Group, &scene.items, scene.count + 1);
    const id = scene.next_id;
    scene.next_id += 1;
    scene.items[scene.count] = group;
    scene.items[scene.count].id = id;
    scene.count += 1;
    return id;
}

fn translate(v: *V, offset: V) void {
    for (v, offset) |*x, delta| x.* += delta;
}

// Move the rest geometry, so the copy is also distinct during rest editing,
// surface generation and previews. Conjugate existing binds by the same
// translation so rotated and scaled parents retain the original local motion.
pub fn translateBind(link: *anim.groups.Link, offset: V) !void {
    if (link.bind) |*bind| {
        const matrix = try link.matrix();
        for (&bind.translation, 0..) |*x, row| {
            x.* += offset[row];
            for (offset, 0..) |delta, col| x.* -= matrix[row][col] * delta;
        }
    }
}

fn place(dst: *Document, first: usize, first_group: usize, offset: V) !void {
    if (std.meta.eql(offset, V{ 0, 0, 0 })) return;
    const scene = &dst.anim.data.scene;
    for (scene.items[first_group..scene.count]) |*g| {
        translate(&g.pivot, offset);
        try translateBind(&g.link, offset);
    }
    for (dst.points[first..dst.point_count], scene.links[first..dst.point_count]) |*p, *link| {
        translate(&p.position, offset);
        try translateBind(link, offset);
    }
    for (dst.anim.shapes[0..dst.anim.shape_count]) |*shape| {
        for (shape.target.points[first..dst.point_count]) |*p| translate(&p.position, offset);
        shape.digest = d.shapeDigest(&shape.target);
    }
}

fn remapPoint(p: d.Point, ids: *const Ids) d.Point {
    var copy = p;
    copy.id = ids.get(p.id).?;
    copy.mirror = if (p.mirror) |id| ids.get(id) else null;
    return copy;
}

fn remapEdge(e: d.Edge, ids: *const Ids) d.Edge {
    var copy = e;
    copy.a = ids.get(e.a).?;
    copy.b = ids.get(e.b).?;
    return copy;
}

pub fn duplicate(dst: *Document, op: Duplicate) !void {
    if ((op.point == null) == (op.group == null)) return error.InvalidSelection;
    const src = try dst.clone();
    defer src.deinit();
    try transfer(dst, &src, op, null, true, op.offset);
}

pub fn importProject(dst: *Document, src: *const Document, name: []const u8, mode: Mode, offset: V) !void {
    if (src.point_count == 0) return error.EmptySkeleton;
    try transfer(dst, src, .{}, name, mode == .mesh_and_timeline, offset);
}

fn transfer(dst: *Document, src: *const Document, pick: Duplicate, wrapper: ?[]const u8, animated: bool, offset: V) !void {
    var arena = std.heap.ArenaAllocator.init(storage.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = &dst.anim.data.scene;
    const old = &src.anim.data.scene;
    const roots = try src.objectRoots(a);
    const root = if (pick.point) |p| roots[src.index(p) orelse return error.InvalidSelection] else null;
    var groups: Ids = .empty;
    var ids: Ids = .empty;
    var parent: ?u32 = null;
    const first_group = scene.count;
    if (wrapper) |name| {
        parent = try appendGroup(scene, .{ .name = try unique(dst, name, false) });
    } else if (pick.group) |id| {
        var g = (old.get(id) orelse return error.InvalidGroup).*;
        try old.editable(id);
        g.name = try unique(dst, g.name.text(), false);
        try groups.put(a, id, try appendGroup(scene, g));
    } else try old.editable(old.links[src.index(root.?).?].parent);

    // Parents can follow children on disk. Allocate all IDs before relinking.
    if (root == null) {
        const start = scene.count;
        for (old.items[0..old.count]) |g| {
            if (pick.group) |id| if (!descendant(old, g.link.parent, id)) continue;
            try groups.put(a, g.id, try appendGroup(scene, g));
        }
        for (scene.items[start..scene.count]) |*g| g.link.parent = if (g.link.parent) |id| groups.get(id).? else parent;
    }
    const first = dst.point_count;
    const edge_start = dst.edge_count;
    for (src.pointSlice(), roots, 0..) |p, r, i| {
        if (root) |id| if (r != id) continue;
        if (pick.group != null and !groups.contains(old.links[i].parent orelse continue)) continue;
        if (dst.next_id == std.math.maxInt(u32)) return error.PointLimit;
        try ids.put(a, p.id, dst.next_id);
        dst.next_id += 1;
    }
    // The smallest ID seeds each bone tree. Preserve the source's explicit
    // animation root without replacing the destination's global override.
    const override = src.anim.data.root;
    const seed_root = if (override) |id| roots[src.index(id).?] else null;
    var seeds: Ids = .empty;
    for (src.pointSlice(), roots) |p, r| {
        const mapped = ids.get(p.id) orelse continue;
        const seed = if (seed_root == r) override.? else r;
        if (!seeds.contains(seed)) {
            try seeds.put(a, seed, mapped);
            if (seed != p.id) {
                ids.getPtr(p.id).?.* = ids.get(seed).?;
                ids.getPtr(seed).?.* = mapped;
            }
        }
    }
    try dst.reservePoints(first + ids.count());
    var center: V = @splat(0);
    for (src.pointSlice(), 0..) |p, i| {
        if (!ids.contains(p.id)) continue;
        const j = dst.point_count;
        dst.points[j] = remapPoint(p, &ids);
        var link = old.links[i];
        const r = roots[i];
        const seed = if (seed_root == r) override.? else r;
        var label = if (p.id == seed) src.anim.object_names[src.index(r).?] else anim.LayerName{};
        if (root != null) {
            if (label.text().len != 0) label = try unique(dst, label.text(), false);
        } else link.parent = if (link.parent) |id| groups.get(id).? else parent;
        scene.links[j] = link;
        dst.anim.object_names[j] = label;
        dst.point_count += 1;
        for (&center, p.position) |*x, v| x.* += v;
    }
    if (wrapper != null) {
        for (&center) |*x| x.* /= @floatFromInt(ids.count());
        scene.items[first_group].pivot = center;
        if (src.generation.mode == .fused and dst.generation.mode != .fused) dst.generation = src.generation;
    }
    for (src.edgeSlice()) |e| {
        if (!ids.contains(e.a)) continue;
        try dst.reserveEdges(dst.edge_count + 1);
        dst.edges[dst.edge_count] = remapEdge(e, &ids);
        dst.edge_count += 1;
    }
    for (src.patches) |p| if (ids.get(p.point)) |mapped| {
        var patch = p;
        patch.point = mapped;
        if (!animated) patch.keys = null;
        try d.patches_api.put(dst, patch);
    };
    for (scene.items[first_group..scene.count]) |*g| if (g.attachment) |*link| {
        if (ids.get(link.point)) |mapped| link.point = mapped else g.attachment = null;
    };
    dst.syncAdded(first, edge_start);
    if (animated) try copyAnimation(a, dst, src, &ids, &groups, wrapper != null);
    try place(dst, first, first_group, offset);
    dst.anim.data.fixup();
    try dst.validate();
}

fn copyAnimation(a: std.mem.Allocator, dst: *Document, src: *const Document, ids: *const Ids, groups: *const Ids, all: bool) !void {
    const data = &dst.anim.data;
    const old = &src.anim.data;
    for (old.scene.keys[0..old.scene.key_count]) |key| {
        var copy = key;
        copy.group = groups.get(key.group) orelse continue;
        // Preserve sparse keys verbatim, including keys in locked subgroups.
        try storage.reserve(anim.groups.Key, &data.scene.keys, data.scene.key_count + 1);
        data.scene.keys[data.scene.key_count] = copy;
        data.scene.key_count += 1;
    }
    // Targets span the entire document. Leave all unrelated controls neutral
    // on both sides so a weight key can only animate its own copy.
    const shapes = try a.alloc(?usize, src.anim.shape_count);
    @memset(shapes, null);
    for (src.anim.shapes[0..src.anim.shape_count], 0..) |*shape, index| {
        const t = &shape.target;
        if (!all) {
            var changed = false;
            for (t.points[0..t.point_count]) |p| {
                if (ids.contains(p.id) and !std.meta.eql(p, src.points[src.index(p.id).?])) {
                    changed = true;
                    break;
                }
            }
            if (!changed) for (t.edges[0..t.edge_count]) |e| {
                if (ids.contains(e.a) and !std.meta.eql(e, src.edges[src.edgeBetween(e.a, e.b).?])) {
                    changed = true;
                    break;
                }
            };
            if (!changed) continue;
        }
        const name = try unique(dst, shape.name[0..shape.name_len], true);
        const n = try dst.captureShape(name.text());
        shapes[index] = n;
        const target = &dst.anim.shapes[n].target;
        for (t.points[0..t.point_count]) |p| {
            if (ids.get(p.id)) |id| target.points[dst.index(id).?] = remapPoint(p, ids);
        }
        for (t.edges[0..t.edge_count]) |e| {
            if (!ids.contains(e.a)) continue;
            const edge = remapEdge(e, ids);
            target.edges[dst.edgeBetween(edge.a, edge.b).?] = edge;
        }
        dst.anim.shapes[n].digest = d.shapeDigest(target);
    }
    for (old.tracks[0..old.track_count]) |*track| {
        var copy = track.*;
        switch (track.kind) {
            .position => copy.point = ids.get(track.point) orelse continue,
            .bend => copy.edge = .{ ids.get(track.edge[0]) orelse continue, ids.get(track.edge[1]).? },
            .weight => copy.shape = shapes[track.shape] orelse continue,
        }
        try data.reserveTracks(data.track_count + 1);
        copy.first = data.used;
        try storage.reserve(anim.Key, &data.pool, data.used + copy.key_count);
        @memcpy(data.pool[data.used..][0..copy.key_count], track.keys(old));
        data.used += copy.key_count;
        data.tracks[data.track_count] = copy;
        data.track_count += 1;
    }
}
