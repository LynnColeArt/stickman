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
pub const Attachment = struct { point: u32, uv: [2]f32, offset: f32 = 0 };
pub const Patch = struct {
    point: u32,
    columns: u16,
    rows: u16,
    steps: u16 = 32,
    controls: []const V,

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
pub fn put(doc: *d.Document, p: Patch) !void {
    const grid = try p.grid();
    // Reject singular samples before committing a project that cannot render.
    const divisions: usize = p.steps;
    const steps: f64 = @floatFromInt(divisions);
    for (0..divisions + 1) |v| for (0..divisions + 1) |u| {
        _ = try grid.sample(@as(f64, @floatFromInt(u)) / steps, @as(f64, @floatFromInt(v)) / steps);
    };
    const copy = try heap.dupe(V, p.controls);
    errdefer heap.free(copy);
    if (find(doc, p.point)) |old| {
        heap.free(old.controls);
        old.* = p;
        old.controls = copy;
    } else {
        const n = doc.patches.len;
        doc.patches = try heap.realloc(doc.patches, n + 1);
        doc.patches[n] = p;
        doc.patches[n].controls = copy;
    }
}
pub fn remove(doc: *d.Document, id: u32) !void {
    for (doc.patches, 0..) |p, i| if (p.point == id) {
        const out = try heap.alloc(Patch, doc.patches.len - 1);
        @memcpy(out[0..i], doc.patches[0..i]);
        @memcpy(out[i..], doc.patches[i + 1 ..]);
        heap.free(p.controls);
        heap.free(doc.patches);
        doc.patches = out;
        const scene = &doc.anim.data.scene;
        for (scene.items[0..scene.count]) |*g| if (g.attachment) |link| {
            if (link.point == id) g.attachment = null;
        };
        return;
    };
}
pub fn sample(doc: *const d.Document, link: Attachment) !geo.Sample {
    const patch = find(doc, link.point) orelse return error.UnknownSurface;
    const anchor = doc.points[doc.index(link.point) orelse return error.UnknownSurface];
    const grid = try patch.grid();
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
