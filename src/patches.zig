//! An isolated point is a patch's stable scene ID and local origin.
//! Attachments translate group rest geometry when the lattice is edited.
//! Animation is evaluated afterward by the normal Stick Man rig.
const std = @import("std");
const d = @import("document.zig");
const geo = @import("geometry").patch;
const V = d.Vec3;
const s = @import("surface.zig");
const heap = @import("storage.zig").allocator;
const compose = @import("compose.zig");
pub const Attachment = struct { point: u32, uv: [2]f32, offset: f32 = 0, align_normal: ?bool = null };
pub const Key = struct { frame: u32, controls: []const V };
pub const Patch = struct {
    point: u32,
    columns: u16,
    rows: u16,
    steps: u16 = 32,
    controls: []const V,

    keys: ?[]const Key = null,

    pub fn clone(p: Patch) !Patch {
        var out = p;
        out.keys = null;
        out.controls = try heap.dupe(V, p.controls);
        errdefer out.deinit();
        if (p.keys) |keys| {
            const copy = try heap.alloc(Key, keys.len);
            for (copy) |*k| k.* = .{ .frame = 0, .controls = &.{} };
            out.keys = copy;
            for (copy, keys) |*k, src| k.* = .{ .frame = src.frame, .controls = try heap.dupe(V, src.controls) };
        }
        return out;
    }
    pub fn deinit(p: Patch) void {
        heap.free(p.controls);
        if (p.keys) |keys| {
            for (keys) |k| heap.free(k.controls);
            heap.free(keys);
        }
    }
    pub fn keysEqual(p: Patch, q: Patch) bool {
        const a = p.keys orelse &.{};
        const b = q.keys orelse &.{};
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (x.frame != y.frame or !@import("storage.zig").equal(V, x.controls, y.controls)) return false;
        return true;
    }
    // Absolute lattice keys hold outside the keyed interval.
    pub fn at(p: Patch, time: f64, buf: []V) []const V {
        const keys = p.keys orelse return p.controls;
        var lo: usize = 0;
        var hi = keys.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (@as(f64, @floatFromInt(keys[mid].frame)) <= time) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return keys[0].controls;
        const a = keys[lo - 1];
        if (lo == keys.len) return a.controls;
        const b = keys[lo];
        const t: f32 = @floatCast((time - @as(f64, @floatFromInt(a.frame))) / @as(f64, @floatFromInt(b.frame - a.frame)));
        const out = buf[0..p.controls.len];
        for (out, a.controls, b.controls) |*v, x, y| v.* = s.add(x, s.scale(s.sub(y, x), t));
        return out;
    }

    pub fn grid(p: Patch) !geo.Grid {
        if (p.columns > 64 or p.rows > 64 or p.steps < 1 or p.steps > 256) return error.InvalidSurfaceSize;
        for (p.controls) |v| for (v) |x| if (@abs(x) > 200) return error.InvalidPosition;
        return geo.Grid.init(p.columns, p.rows, p.controls);
    }
};
pub fn find(doc: *const d.Document, id: u32) ?*Patch {
    for (doc.patches) |*p| if (p.point == id) return p;
    return null;
}
fn updateClock(doc: *d.Document) void {
    const data = &doc.anim.data;
    data.surface_end = 0;
    for (doc.patches) |p| if (p.keys) |keys| {
        data.surface_end = @max(data.surface_end, keys[keys.len - 1].frame);
    };
    data.fixup();
}
pub fn put(doc: *d.Document, p: Patch) !void {
    const grid = try p.grid();
    // Reject singular samples before committing a project that cannot render.
    const divisions: usize = p.steps;
    const steps: f64 = @floatFromInt(divisions);
    for (0..divisions + 1) |v| for (0..divisions + 1) |u| {
        _ = try grid.sample(@as(f64, @floatFromInt(u)) / steps, @as(f64, @floatFromInt(v)) / steps);
    };
    if (p.keys) |keys| {
        if (keys.len == 0 or keys.len > 4096) return error.InvalidSurfaceKeys;
        var prev: u32 = 0;
        for (keys) |k| {
            if (k.frame <= prev) return error.InvalidSurfaceKeys;
            var keyed = p;
            keyed.controls = k.controls;
            _ = try keyed.grid();
            prev = k.frame;
        }
    }
    const copy = try p.clone();
    errdefer copy.deinit();
    if (find(doc, p.point)) |old| {
        old.deinit();
        old.* = copy;
    } else {
        const n = doc.patches.len;
        doc.patches = try heap.realloc(doc.patches, n + 1);
        doc.patches[n] = copy;
    }
    updateClock(doc);
}
pub fn remove(doc: *d.Document, id: u32) !void {
    for (doc.patches, 0..) |p, i| if (p.point == id) {
        const out = try heap.alloc(Patch, doc.patches.len - 1);
        @memcpy(out[0..i], doc.patches[0..i]);
        @memcpy(out[i..], doc.patches[i + 1 ..]);
        p.deinit();
        heap.free(doc.patches);
        doc.patches = out;
        updateClock(doc);
        const scene = &doc.anim.data.scene;
        for (scene.items[0..scene.count]) |*g| if (g.attachment) |link| {
            if (link.point == id) g.attachment = null;
        };
        return;
    };
}
pub fn animated(doc: *const d.Document) bool {
    for (doc.patches) |p| if (p.keys != null) return true;
    return false;
}
pub fn advanced(doc: *const d.Document) bool {
    if (animated(doc)) return true;
    const scene = &doc.anim.data.scene;
    for (scene.items[0..scene.count]) |g| if (g.attachment) |link| if (link.align_normal orelse false) return true;
    return false;
}
pub fn setKey(doc: *d.Document, id: u32, frame: u32, controls: ?[]const V) !void {
    if (frame == 0) return error.InvalidKey;
    var p = (find(doc, id) orelse return error.UnknownSurface).*;
    const scene = &doc.anim.data.scene;
    try scene.editable(scene.links[doc.index(id).?].parent);
    const keys = p.keys orelse &.{};
    var i: usize = 0;
    while (i < keys.len and keys[i].frame < frame) i += 1;
    const hit = i < keys.len and keys[i].frame == frame;
    if (!hit and controls == null) return error.UnknownKey;
    const out = try heap.alloc(Key, keys.len - @as(usize, @intFromBool(hit)) + @as(usize, @intFromBool(controls != null)));
    defer heap.free(out);
    @memcpy(out[0..i], keys[0..i]);
    if (controls) |net| out[i] = .{ .frame = frame, .controls = net };
    @memcpy(out[i + @as(usize, @intFromBool(controls != null)) ..], keys[i + @as(usize, @intFromBool(hit)) ..]);
    p.keys = if (out.len == 0) null else out;
    try put(doc, p);
}
pub fn sample(doc: *const d.Document, link: Attachment) !geo.Sample {
    return sampleAt(doc, link, null);
}
pub fn sampleAt(doc: *const d.Document, link: Attachment, time: ?f64) !geo.Sample {
    const patch = find(doc, link.point) orelse return error.UnknownSurface;
    const anchor = doc.points[doc.index(link.point) orelse return error.UnknownSurface];
    var buf: [4096]V = undefined;
    // Stored patches have already passed put(). A binding only reads 16 controls.
    var grid = geo.Grid{ .columns = patch.columns, .rows = patch.rows, .controls = patch.controls };
    if (time) |t| grid.controls = patch.at(t, &buf);
    var value = try grid.sample(link.uv[0], link.uv[1]);
    if (!std.math.isFinite(link.offset)) return error.InvalidOffset;
    value.position = s.add(anchor.position, s.add(value.position, s.scale(value.normal, link.offset)));
    return value;
}
pub fn validate(doc: *const d.Document) !void {
    for (doc.patches) |p| {
        if (doc.generation.mode != .ordinary) return error.SurfaceRequiresRegularMode;
        const i = doc.index(p.point) orelse return error.UnknownSurface;
        if (doc.points[i].mirror != null) return error.MirroredSurface;
        for (doc.edgeSlice()) |e| if (e.a == p.point or e.b == p.point) return error.ConnectedSurface;
        _ = try p.grid();
    }
    const scene = &doc.anim.data.scene;
    for (scene.items[0..scene.count]) |g| if (g.attachment) |link| {
        _ = try sample(doc, link);
        var ancestor = g.link.parent;
        while (ancestor) |id| {
            const parent = scene.get(id) orelse return error.InvalidGroup;
            if (parent.attachment != null) return error.NestedAttachment;
            ancestor = parent.link.parent;
        }
        for (doc.patches) |p| if (compose.descendant(scene, scene.links[doc.index(p.point).?].parent, g.id)) return error.SurfaceCycle;
    };
}
pub fn attach(doc: *d.Document, group: u32, link: ?Attachment) !void {
    const scene = &doc.anim.data.scene;
    try scene.editable(group);
    const g = &scene.items[scene.index(group) orelse return error.InvalidGroup];
    g.attachment = link;
    if (link) |binding| try translate(doc, group, s.sub((try sample(doc, binding)).position, g.pivot));
}
pub fn refresh(doc: *d.Document, id: u32) !void {
    const scene = &doc.anim.data.scene;
    for (scene.items[0..scene.count]) |g| if (g.attachment) |link| {
        if (link.point == id) try attach(doc, g.id, link);
    };
}
fn translate(doc: *d.Document, id: u32, delta: V) !void {
    const scene = &doc.anim.data.scene;
    for (scene.items[0..scene.count]) |*g| {
        if (!compose.descendant(scene, g.id, id)) continue;
        try scene.editable(g.id);
        g.pivot = s.add(g.pivot, delta);
        try compose.translateBind(&g.link, delta);
    }
    for (doc.points[0..doc.point_count], 0..) |*p, i| {
        const link = &scene.links[i];
        if (!compose.descendant(scene, link.parent, id)) continue;
        if (p.mirror != null or find(doc, p.id) != null) return error.InvalidAttachment;
        p.position = s.add(p.position, delta);
        try compose.translateBind(&scene.links[i], delta);
        for (doc.anim.shapes[0..doc.anim.shape_count]) |*shape| {
            const q = &shape.target.points[i];
            q.position = s.add(q.position, delta);
        }
    }
    for (doc.anim.shapes[0..doc.anim.shape_count]) |*shape| shape.digest = d.shapeDigest(&shape.target);
}
